//! Pending human input. The selection owns its expected text across broadcasts.
//! Rows can disappear while the user edits them. Restore the original draft only
//! on explicit cancellation or after the server accepts an edit.
const std = @import("std");
const wires = @import("../../../core/protocol/pending.zig");
const Action = @import("../keybindings.zig").Action;
const Prompt = @import("../prompt.zig").Prompt;
const S = []const u8;
const eq = std.mem.eql;

pub const Browser = struct {
    snapshot: ?std.json.Parsed(wires.Snapshot) = null,
    selected: ?wires.Row = null,
    draft: ?S = null,
    waiting: bool = false,
    submitting: bool = false,
    moving_to: ?usize = null,
    restore: bool = false,
    listing: bool = false,

    pub fn deinit(b: *Browser) void {
        if (b.snapshot) |previous| previous.deinit();
        b.* = .{};
    }

    pub fn cancelRequest(b: *Browser) void {
        b.listing = false;
        b.submitting = false;
        b.waiting = false;
        b.moving_to = null;
    }

    pub fn rows(b: *const Browser) []const wires.Row {
        return if (b.snapshot) |data| data.value.items else &.{};
    }

    pub fn suspended(b: *const Browser) bool {
        return if (b.snapshot) |data| data.value.suspended else false;
    }

    pub fn internal(b: *const Browser) usize {
        return if (b.snapshot) |data| data.value.internal else 0;
    }

    pub fn receive(b: *Browser, s: anytype, value: std.json.Value) !void {
        const bytes = try std.json.Stringify.valueAlloc(s.allocator, value, .{});
        defer s.allocator.free(bytes);
        const next = try std.json.parseFromSlice(wires.Snapshot, s.allocator, bytes, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
        if (b.snapshot) |old| old.deinit();
        b.snapshot = next;
        if (b.listing) {
            b.listing = false;
            try s.noticeFmt("Queue · {d} messages · {d} internal", .{ b.rows().len, b.internal() });
            for (b.rows()) |r| try s.noticeFmt("{s} {d} · {s}", .{ @tagName(r.lane), r.index + 1, r.text });
        }
    }

    pub fn result(b: *Browser, s: anytype, status: S) !void {
        if (!b.waiting) return;
        b.waiting = false;
        defer b.moving_to = null;
        if (!eq(u8, status, "applied")) {
            return s.notice("The queued message changed or was already delivered. Your edit is still in the editor. Esc restores the draft.");
        }
        if (b.moving_to) |index| {
            if (b.selected) |*row| row.index = index;
        } else b.restore = true;
    }

    pub fn sync(b: *Browser, p: *Prompt) !void {
        if (!b.restore) return;
        p.clearChips();
        try p.setText(b.draft orelse "");
        b.draft = null;
        b.selected = null;
        b.restore = false;
    }

    pub fn selectedAt(b: *const Browser) ?usize {
        const item = b.selected orelse return null;
        for (b.rows(), 0..) |row, i| {
            if (row.lane == item.lane and row.index == item.index and eq(u8, item.text, row.text)) return i;
        }
        return null;
    }

    fn hasClip(urls: []const S) bool {
        for (urls) |url| if (std.mem.startsWith(u8, url, "data:video/")) return true;
        return false;
    }

    pub fn submit(b: *Browser, s: anytype, p: *Prompt, steer: bool) !void {
        if (p.shell or p.pending != null or s.connection != .connected) return s.notice("Wait before sending this draft.");
        var arena = std.heap.ArenaAllocator.init(s.allocator);
        defer arena.deinit();
        const draft = try p.submission(arena.allocator());
        if (hasClip(draft.image_urls)) return s.notice("Wait for the turn to finish before sending a native video. Your draft was kept.");
        if (draft.text.len == 0 and draft.image_urls.len == 0) return;
        const request = wires.Prompt{ .text = draft.text, .images = if (draft.image_urls.len == 0) null else draft.image_urls };
        try p.markPending();
        errdefer p.rejected() catch {};
        if (steer) try s.request("prompt.steer", request) else try s.request("prompt.queue", request);
        b.submitting = true;
    }

    pub fn handle(b: *Browser, s: anytype, p: *Prompt, action: ?Action) !bool {
        if (b.selected != null and action == .interrupt) {
            b.cancelRequest();
            b.restore = true;
            try b.sync(p);
            return true;
        }
        if (b.waiting) return true;
        if (action == .navigateOlder or action == .navigateNewer) {
            if (p.shell or p.chips.items.len > 0 or p.pending != null) {
                try s.notice("Finish the current shell or attachment draft before browsing the queue.");
                return true;
            }
            const list = b.rows();
            const current = b.selectedAt() orelse list.len;
            const next = if (action == .navigateOlder) current -| 1 else current + 1;
            if (next >= list.len) {
                if (b.draft != null) {
                    b.restore = true;
                    try b.sync(p);
                }
                return true;
            }
            if (b.draft == null) b.draft = try s.str(p.text());
            const row = list[next];
            b.selected = .{ .text = try s.str(row.text), .lane = row.lane, .index = row.index };
            try p.setText(row.text);
            p.palette = .none;
            return true;
        }
        if (action == .followUp and b.selected == null) {
            try b.submit(s, p, false);
            return true;
        }
        const row = b.selected orelse return false;
        if (s.connection != .connected) return true;
        const moving = action == .moveEarlier or action == .moveLater;
        if (!moving and action != .submit and action != .followUp) return false;
        var arena = std.heap.ArenaAllocator.init(s.allocator);
        defer arena.deinit();
        const draft = try p.submission(arena.allocator());
        if (p.shell or hasClip(draft.image_urls)) {
            try s.notice("Queue edits accept text and images.");
            return true;
        }
        const text = draft.text;
        var change = wires.Change{ .lane = row.lane, .index = row.index, .expectedText = row.text, .mutation = .{ .type = .delete } };
        if (moving) {
            if (action == .moveEarlier and row.index == 0) return true;
            const target = if (action == .moveEarlier) row.index - 1 else row.index + 1;
            for (b.rows()) |other| {
                if (other.lane == row.lane and other.index == target) break;
            } else return true;
            b.moving_to = target;
            change.mutation = .{ .type = .move, .direction = if (action == .moveEarlier) -1 else 1 };
        } else if (text.len > 0 or draft.image_urls.len > 0) {
            change.mutation = .{ .type = .replace, .lane = if (action == .followUp) .followUp else .steering, .text = text, .images = if (draft.image_urls.len > 0) draft.image_urls else null };
        }
        try s.request("prompt.queue_mutate", change);
        b.waiting = true;
        return true;
    }
};

test "queue editor keeps unsent changes on a stale reply and restores the draft on Esc" {
    const a = std.testing.allocator;
    const ot = @import("opentui");
    const native = try ot.Context.init(a, std.testing.io, .{});
    defer native.deinit() catch unreachable;
    var p = try Prompt.init(a, native);
    defer p.deinit();
    var s = @import("state.zig").State.init(a);
    defer s.deinit();
    s.connection = .connected;
    s.io = std.testing.io;
    try p.setText("draft");
    _ = try s.applyLine(
        \\{"type":"prompt.queue_state","payload":{"items":[{"lane":"followUp","index":0,"text":"original"}]}}
    );
    try std.testing.expect(try s.queued.handle(&s, &p, .navigateOlder));
    try std.testing.expectEqualStrings("original", p.text());
    try p.setText("revision");
    try std.testing.expect(try s.queued.handle(&s, &p, .followUp));
    try std.testing.expect(std.mem.indexOf(u8, s.outbound.items, "\"expectedText\":\"original\"") != null);
    _ = try s.applyLine(
        \\{"type":"prompt.queue_state","payload":{"items":[]}}
    );
    _ = try s.applyLine(
        \\{"type":"prompt.queue_result","payload":{"status":"rejected"}}
    );
    try std.testing.expect(!s.queued.waiting);
    try s.queued.sync(&p);
    try std.testing.expectEqualStrings("revision", p.text());
    try std.testing.expect(try s.queued.handle(&s, &p, .interrupt));
    try std.testing.expectEqualStrings("draft", p.text());
}
