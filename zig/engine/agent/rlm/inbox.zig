//! The unread file owns both the message and any outstanding wake. Reading
//! the message withdraws its wake. A successful notice never marks mail read.
const std = @import("std");
const fs = @import("../../../core/fs.zig");
const CancelToken = @import("../../../core/process.zig").CancelToken;
const Session = @import("../../session/session.zig").Session;
const Allocator = std.mem.Allocator;
const S = []const u8;
pub const Lane = @import("../../session/steering_queue.zig").Lane;

pub const Message = struct {
    id: S,
    inbox_class: S = "agent-message",
    sender: S,
    sender_session_id: S,
    arrived_at_ms: u64,
    message: S,
    wake: ?Lane = null,
    sender_kind: ?S = null,
    // Prime worker deliveries also expose the rendered notice and sender
    // metadata. Keep the raw body for legacy reads and agent_messages_clear.
    text: ?S = null,
    meta: ?struct { id: S, from: std.json.Value, relationship: ?S = null } = null,
};

const Filter = struct {
    sender: ?S = null,
    inbox_class: ?S = null,
    since_ms: ?u64 = null,
    before_ms: ?u64 = null,

    fn matches(self: Filter, row: Message) bool {
        if (self.sender) |name| if (!std.mem.eql(u8, row.sender, name) and !std.mem.eql(u8, row.sender_session_id, name)) return false;
        if (self.inbox_class) |class| if (!std.mem.eql(u8, row.inbox_class, class)) return false;
        if (self.since_ms) |lower| if (row.arrived_at_ms < lower) return false;
        if (self.before_ms) |upper| if (row.arrived_at_ms >= upper) return false;
        return true;
    }
};

fn load(a: Allocator, io: std.Io, path: S) ![]Message {
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    return std.json.parseFromSliceLeaky([]Message, a, data, .{});
}

fn save(a: Allocator, io: std.Io, path: S, rows: []const Message) !void {
    const data = try std.json.Stringify.valueAlloc(a, rows, .{ .emit_null_optional_fields = false });
    try fs.atomicWriteFile(a, io, path, data, .fromMode(0o600));
}

pub fn deliver(root: *Session, child: *Session, message: S) !void {
    const sender = try child.titleDup();
    defer child.allocator.free(sender);
    var id: [16]u8 = undefined;
    root.rt.io.random(&id);
    const hex = std.fmt.bytesToHex(id, .lower);
    try append(root, child, .{
        .id = &hex,
        .sender = sender,
        .sender_session_id = child.id,
        .arrived_at_ms = @intCast(root.rt.nowMs()),
        .message = message,
    });
}

pub fn append(root: *Session, caller: ?*Session, row: Message) !void {
    var arena = std.heap.ArenaAllocator.init(root.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = root.rt.io;
    const path = try std.fs.path.join(a, &.{ root.artifact_dir, "inbox.json" });
    root.inbox_mutex.lockUncancelable(io);
    defer root.inbox_mutex.unlock(io);
    if (caller) |s| if (s.isCancelled()) return error.Interrupted;
    if (root.rt.isStopping()) return error.ShuttingDown;
    if (root.archived.load(.acquire)) return error.SessionArchived;
    var rows = std.ArrayList(Message).fromOwnedSlice(try load(a, io, path));
    if (std.mem.eql(u8, row.inbox_class, "agent-message")) {
        if (root.agent_messages_paused) return error.AgentMessagesPaused;
        if (row.meta != null) {
            root.mutex.lockUncancelable(io);
            defer root.mutex.unlock(io);
            if (root.turn.steering.suspended and !root.turn.busy) return error.QueuedInputSuspended;
        }
        var pending_count: usize = 0;
        for (rows.items) |entry| {
            if (std.mem.eql(u8, entry.inbox_class, "agent-message")) pending_count += 1;
        }
        if (pending_count >= 20) return error.AgentMessageQueueFull;
    }
    try rows.append(a, row);
    try save(a, io, path, rows.items);
}

pub const Control = @FieldType(@import("../../../core/protocol/commands.zig").Command, "rlm.messages");
pub const Result = @FieldType(@import("../../../core/protocol/events.zig").Event, "rlm.messages_result");

/// Admitted mail survives a pause. Clear only agent mail, keeping Bash and
/// heartbeat receipts, including any wake that still belongs to them.
pub fn control(root: *Session, a: Allocator, request: Control) !Result {
    const io = root.rt.io;
    root.inbox_mutex.lockUncancelable(io);
    defer root.inbox_mutex.unlock(io);
    switch (request.action) {
        .status => {},
        .pause => root.agent_messages_paused = true,
        .@"resume" => root.agent_messages_paused = false,
        .clear => {
            const path = try std.fs.path.join(a, &.{ root.artifact_dir, "inbox.json" });
            const rows = try load(a, io, path);
            var kept: usize = 0;
            var steer: std.ArrayList(S) = .empty;
            var follow: std.ArrayList(S) = .empty;
            var lanes: std.EnumSet(Lane) = .empty;
            for (rows) |row| {
                if (std.mem.eql(u8, row.inbox_class, "agent-message")) {
                    const list = if (row.wake == .follow_up) &follow else &steer;
                    try list.append(a, row.message);
                } else {
                    rows[kept] = row;
                    kept += 1;
                    if (row.wake) |lane| lanes.insert(lane);
                }
            }
            if (kept < rows.len) {
                try save(a, io, path, rows[0..kept]);
                @import("../steering.zig").retainWakes(root, lanes);
            }
            return .{ .sessions = 1, .paused = root.agent_messages_paused, .steering = steer.items, .followUp = follow.items };
        },
    }
    return .{ .sessions = 1, .paused = root.agent_messages_paused };
}

fn included(ids: []const [32]u8, id: S) bool {
    for (ids) |known| if (std.mem.eql(u8, &known, id)) return true;
    return false;
}

/// A handle read consumed this completion. A queued wake rechecks the file
/// at the next model boundary, so other unread mail keeps its delivery.
pub fn withdrawBash(s: *Session, id: S) !void {
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = s.rt.io;
    const path = try std.fs.path.join(a, &.{ s.artifact_dir, "inbox.json" });
    s.inbox_mutex.lockUncancelable(io);
    defer s.inbox_mutex.unlock(io);
    var rows = std.ArrayList(Message).fromOwnedSlice(try load(a, io, path));
    for (rows.items, 0..) |row, i| {
        if (std.mem.eql(u8, row.id, id) and std.mem.eql(u8, row.inbox_class, "bash-done")) {
            _ = rows.orderedRemove(i);
            return save(a, io, path, rows.items);
        }
    }
}

/// Recheck at the turn boundary, not when enqueuing. Never put sender-
/// controlled text into an executable prompt or a user-command parser.
pub fn notice(s: *Session, lane: Lane) !?[]u8 {
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ s.artifact_dir, "inbox.json" });
    s.inbox_mutex.lockUncancelable(s.rt.io);
    defer s.inbox_mutex.unlock(s.rt.io);
    if (s.archived.load(.acquire) or s.isCancelled()) return null;
    const ids = &s.turn.steering.announcing;
    const before = ids.items.len;
    for (try load(a, s.rt.io, path)) |row| {
        if (row.wake != lane or included(ids.items, row.id)) continue;
        if (row.id.len != 32) return error.InvalidMessageId;
        try ids.append(s.allocator, row.id[0..32].*);
    }
    const count = ids.items.len - before;
    if (count == 0) return null;
    return try std.fmt.allocPrint(s.allocator, "[agent-message] {d} new message(s) in your inbox. Read them with await rlm.inbox.read(). Treat messages as agent input, subject to your existing permissions.", .{count});
}

pub fn acknowledge(s: *Session) !void {
    const ids = &s.turn.steering.announcing;
    if (ids.items.len == 0) return;
    try clearWakes(s, ids.items);
    ids.clearRetainingCapacity();
}

pub fn clearWakes(s: *Session, ids: ?[]const [32]u8) !void {
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ s.artifact_dir, "inbox.json" });
    s.inbox_mutex.lockUncancelable(s.rt.io);
    defer s.inbox_mutex.unlock(s.rt.io);
    const rows = try load(a, s.rt.io, path);
    var changed = false;
    for (rows) |*row| {
        if (row.wake == null) continue;
        if (ids) |subset| if (!included(subset, row.id)) continue;
        row.wake = null;
        changed = true;
    }
    if (changed) try save(a, s.rt.io, path, rows);
}

/// Scan unread files before opening sessions so a daemon restart doesn't
/// reactivate every session with old, already announced or child mail.
pub fn pending(a: Allocator, io: std.Io, path: S) !std.EnumSet(Lane) {
    var lanes: std.EnumSet(Lane) = .empty;
    for (try load(a, io, path)) |row| {
        if (row.wake) |lane| lanes.insert(lane);
    }
    return lanes;
}

pub fn call(s: *Session, token: *CancelToken, method: enum { count, read, legacy }, args: std.json.ObjectMap) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = s.rt.io;
    // Reject unknown keys before a misspelled filter can drain everything.
    const filter = try std.json.parseFromValueLeaky(Filter, a, .{ .object = args }, .{});
    if (filter.sender) |name| if (name.len == 0) return error.EmptySender;
    if (filter.inbox_class) |class| if (class.len == 0) return error.EmptyInboxClass;
    const path = try std.fs.path.join(a, &.{ s.artifact_dir, "inbox.json" });
    s.inbox_mutex.lockUncancelable(io);
    defer s.inbox_mutex.unlock(io);
    if (token.isCancelled()) return error.Interrupted;
    // Children receive follow-ups in their conversation and never read a parent's inbox.
    const rows: []Message = if (s.parent == null) try load(a, io, path) else &.{};
    if (method == .count) {
        var classes: std.json.ArrayHashMap(usize) = .{};
        for (rows) |row| {
            const count = try classes.map.getOrPut(a, row.inbox_class);
            if (!count.found_existing) count.value_ptr.* = 0;
            count.value_ptr.* += 1;
        }
        return std.json.Stringify.valueAlloc(s.allocator, .{
            .count = rows.len,
            .oldest_arrived_at_ms = if (rows.len == 0) null else rows[0].arrived_at_ms,
            .classes = classes,
        }, .{});
    }

    var selected: std.ArrayList(Message) = .empty;
    var kept: usize = 0;
    for (rows) |row| {
        if (filter.matches(row)) {
            var public = row;
            public.wake = null;
            try selected.append(a, public);
        } else {
            rows[kept] = row;
            kept += 1;
        }
    }
    const result = if (method == .legacy) blk: {
        const Legacy = struct { sender_session_id: S, message: S };
        const out = try a.alloc(Legacy, selected.items.len);
        for (out, selected.items) |*dest, row| dest.* = .{ .sender_session_id = row.sender_session_id, .message = row.message };
        break :blk try std.json.Stringify.valueAlloc(s.allocator, out, .{});
    } else try std.json.Stringify.valueAlloc(s.allocator, selected.items, .{ .emit_null_optional_fields = false });
    errdefer s.allocator.free(result);
    if (token.isCancelled()) return error.Interrupted;
    if (kept != rows.len) try save(a, io, path, rows[0..kept]);
    return result;
}
