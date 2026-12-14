//! The custom event is both the replay row and the model history source.
//! Parked batches are metadata. A restored event consumes one row from the
//! oldest batch, so reopening after delivery cannot re-inject that prefix.
const std = @import("std");
const v = @import("../../core/values.zig");
const journal = @import("journal.zig");
const Session = @import("session.zig").Session;
const V = v.Value;
const A = std.mem.Allocator;
const List = std.ArrayList([]u8);

pub const State = struct {
    pending: List = .empty,
    // Only the owner of a running turn may change its borrowed history.
    deferred: List = .empty,
    warning_shown: bool = false,

    pub fn deinit(self: *State, a: A) void {
        for (self.pending.items) |row| a.free(row);
        self.pending.deinit(a);
        for (self.deferred.items) |item| a.free(item);
        self.deferred.deinit(a);
    }

    fn stage(self: *State, a: A, rows: []const V) !void {
        try self.pending.ensureUnusedCapacity(a, rows.len);
        for (rows) |row| self.pending.appendAssumeCapacity(try std.json.Stringify.valueAlloc(a, row, .{}));
    }

    fn flush(self: *State, a: A, history: *List) !void {
        try history.appendSlice(a, self.deferred.items);
        self.deferred.clearRetainingCapacity();
    }

    pub fn replay(self: *State, a: A, history: *List, obj: std.json.ObjectMap) !void {
        if (obj.get("custom_next_turn")) |rows| {
            if (rows == .array) try self.stage(a, rows.array.items);
            return;
        }
        const entry = V{ .object = obj };
        const name = v.text(entry, "event");
        if (v.eq(name, "session.anthropic_warning_shown")) {
            self.warning_shown = true;
            return;
        }
        if (v.eq(name, "user.message")) return self.flush(a, history);
        if (!v.eq(name, "session.custom_message")) return;
        const payload = v.field(entry, "payload");
        if (v.boolean(payload, "primary") or v.boolean(payload, "restored")) try self.flush(a, history);
        if (v.boolean(payload, "restored")) {
            if (self.pending.items.len != 0) a.free(self.pending.orderedRemove(0));
        }
        const target = if (v.boolean(payload, "deferred")) &self.deferred else history;
        try target.ensureUnusedCapacity(a, 1);
        target.appendAssumeCapacity(try modelItem(a, v.field(payload, "message")));
    }
};

// Never promote a caller-supplied role or arbitrary tool blocks to model
// instructions. Custom content is user-level input, even when display=false.
fn modelItem(a: A, row: V) ![]u8 {
    const content = v.field(row, "content");
    if (content != .array) return journal.messageItem(a, "user", v.text(row, "content"));
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"role\":\"user\",\"content\":[");
    var first = true;
    for (content.array.items) |block| {
        const kind = v.text(block, "type");
        if (v.eq(kind, "image")) {
            const url = try a.print("data:{s};base64,{s}", .{ v.text(block, "mimeType"), v.text(block, "data") });
            defer a.free(url);
            _ = @import("../../core/image_url.zig").Image.parse(url) catch continue;
            if (!first) try w.writeByte(',');
            try std.json.Stringify.value(.{ .type = "input_image", .image_url = url }, .{}, w);
        } else {
            const text = if (block == .string) block.string else if (v.eq(kind, "text") or v.eq(kind, "input_text")) v.text(block, "text") else continue;
            if (!first) try w.writeByte(',');
            try std.json.Stringify.value(.{ .type = "input_text", .text = text }, .{}, w);
        }
        first = false;
    }
    if (first) return journal.messageItem(a, "user", "");
    try w.writeAll("]}");
    return out.toOwnedSlice();
}

pub fn markWarning(s: *Session) !void {
    s.mutex.lockUncancelable(s.rt.io);
    defer s.mutex.unlock(s.rt.io);
    if (s.context.custom.warning_shown) return;
    try s.event_log.commitEvent(s, "session.anthropic_warning_shown", "{}");
    s.context.custom.warning_shown = true;
}

pub fn park(s: *Session, rows: []const V) !void {
    if (rows.len == 0) return;
    const a = s.allocator;
    const json = try v.stringify(a, .{ .custom_next_turn = rows });
    defer a.free(json);
    var staged: State = .{};
    defer staged.deinit(a);
    try staged.stage(a, rows);
    s.mutex.lockUncancelable(s.rt.io);
    defer s.mutex.unlock(s.rt.io);
    const pending = &s.context.custom.pending;
    try pending.ensureUnusedCapacity(a, rows.len);
    _ = try s.appendEntry(.{ .kind = .session_info }, json, .leaf);
    pending.appendSliceAssumeCapacity(staged.pending.items);
    staged.pending.clearRetainingCapacity();
}

pub fn append(s: *Session, row: V) !void {
    s.mutex.lockUncancelable(s.rt.io);
    defer s.mutex.unlock(s.rt.io);
    try commit(s, row, .append);
}

// A queued custom action is the turn's primary input. It must be in the
// model context now, without consuming a staged next-turn record on replay.
pub fn primary(s: *Session, bytes: []const u8) !void {
    const row = try std.json.parseFromSlice(V, s.allocator, bytes, .{});
    defer row.deinit();
    s.mutex.lockUncancelable(s.rt.io);
    defer s.mutex.unlock(s.rt.io);
    try commit(s, row.value, .primary);
}

fn commit(s: *Session, row: V, kind: enum { append, restored, primary }) !void {
    const a = s.allocator;
    const ctx = &s.context;
    const delayed = kind == .append and (s.turn.busy or ctx.custom.deferred.items.len != 0);
    const target = if (delayed) &ctx.custom.deferred else &ctx.history;
    try target.ensureUnusedCapacity(a, 1);
    const item = try modelItem(a, row);
    errdefer a.free(item);
    const payload = try v.stringify(a, .{ .message = row, .restored = kind == .restored, .primary = kind == .primary, .deferred = delayed });
    defer a.free(payload);
    try s.event_log.commitEvent(s, "session.custom_message", payload);
    target.appendAssumeCapacity(item);
    if (!delayed) ctx.history_bytes += journal.contextBytes(item);
}

pub fn deliver(s: *Session) !void {
    s.mutex.lockUncancelable(s.rt.io);
    defer s.mutex.unlock(s.rt.io);
    const ctx = &s.context;
    const start = ctx.history.items.len;
    try ctx.custom.flush(s.allocator, &ctx.history);
    for (ctx.history.items[start..]) |item| ctx.history_bytes += journal.contextBytes(item);
    const pending = &ctx.custom.pending;
    while (pending.items.len != 0) {
        const row = try std.json.parseFromSlice(V, s.allocator, pending.items[0], .{});
        defer row.deinit();
        try commit(s, row.value, .restored);
        s.allocator.free(pending.orderedRemove(0));
    }
}
