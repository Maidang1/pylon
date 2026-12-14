const std = @import("std");
const pending = @import("../../core/protocol/pending.zig");
const fs = @import("../../core/fs.zig");
const Allocator = std.mem.Allocator;
const S = []const u8;

pub const Lane = enum { steer, follow_up };
pub const Input = struct {
    text: []u8 = &.{},
    steer: bool,
    images: []const S = &.{},
    inbox: ?Lane = null,

    pub fn own(a: Allocator, text: S, steer: bool, images: []const S) !Input {
        const body = try a.dupe(u8, text);
        errdefer a.free(body);
        return .{ .text = body, .steer = steer, .images = try copyImages(a, images) };
    }

    pub fn freeImages(self: Input, a: Allocator) void {
        for (self.images) |url| a.free(url);
        a.free(self.images);
    }

    pub fn deinit(self: Input, a: Allocator) void {
        a.free(self.text);
        self.freeImages(a);
    }
};

fn copyImages(a: Allocator, urls: []const S) ![]const S {
    const owned = try a.alloc(S, urls.len);
    var n: usize = 0;
    errdefer {
        for (owned[0..n]) |url| a.free(url);
        a.free(owned);
    }
    for (urls) |url| {
        _ = try @import("../../core/image_url.zig").Image.parse(url);
        owned[n] = try a.dupe(u8, url);
        n += 1;
    }
    return owned;
}

/// Guarded by Session.mutex, including the transition from busy to idle.
pub const Queue = struct {
    items: std.ArrayList(Input) = .empty,
    accepts_steer: bool = false,
    suspended: bool = false,
    // Only accessed by the current turn. A notice is acknowledged once
    // the model has actually accepted its input.
    announcing: std.ArrayList([32]u8) = .empty,

    pub fn clear(self: *Queue, a: std.mem.Allocator) void {
        for (self.items.items) |msg| msg.deinit(a);
        self.items.clearAndFree(a);
        self.suspended = false;
    }

    pub fn next(self: *Queue) ?Input {
        for (self.items.items, 0..) |item, i| {
            if (self.suspended and item.inbox == null) continue;
            return self.items.orderedRemove(i);
        }
        return null;
    }

    pub fn preview(self: *const Queue, a: Allocator) !pending.Snapshot {
        var rows: std.ArrayList(pending.Row) = .empty;
        var counts = [_]usize{ 0, 0 };
        for (self.items.items) |item| {
            if (item.inbox != null) continue;
            const i = @intFromBool(item.steer);
            try rows.append(a, .{ .lane = if (item.steer) .steering else .followUp, .index = counts[i], .text = item.text, .images = if (item.images.len > 0) item.images else null });
            counts[i] += 1;
        }
        return .{ .items = rows.items, .internal = self.items.items.len - rows.items.len, .suspended = self.suspended };
    }

    fn position(self: *const Queue, lane: pending.Lane, index: usize) ?usize {
        var n: usize = 0;
        for (self.items.items, 0..) |item, i| {
            if (item.inbox != null or item.steer != (lane == .steering)) continue;
            if (n == index) return i;
            n += 1;
        }
        return null;
    }

    pub fn change(self: *Queue, a: Allocator, request: pending.Change) !bool {
        const at = self.position(request.lane, request.index) orelse return false;
        const row = &self.items.items[at];
        if (!std.mem.eql(u8, row.text, request.expectedText)) return false;
        const op = request.mutation;
        switch (op.type) {
            .delete => {
                self.items.orderedRemove(at).deinit(a);
                if (self.suspended) {
                    for (self.items.items) |msg| {
                        if (msg.inbox == null) break;
                    } else self.suspended = false;
                }
            },
            .move => {
                if (op.direction == 0) return false;
                const target = @as(i64, @intCast(request.index)) +| op.direction;
                if (target < 0) return false;
                const other = self.position(request.lane, @intCast(target)) orelse return false;
                std.mem.swap(Input, row, &self.items.items[other]);
            },
            .replace => {
                const text = op.text orelse return false;
                if (std.mem.trim(u8, text, " \r\t\n").len == 0 and (op.images orelse row.images).len == 0) return false;
                const lane = op.lane orelse request.lane;
                if (lane != request.lane and lane == .steering and !self.accepts_steer and !self.suspended) return false;
                const replacement = try a.dupe(u8, text);
                errdefer a.free(replacement);
                if (op.images) |images| {
                    const owned = try copyImages(a, images);
                    row.freeImages(a);
                    row.images = owned;
                }
                a.free(row.text);
                row.text = replacement;
                if (lane != request.lane) {
                    var item = self.items.orderedRemove(at);
                    item.steer = lane == .steering;
                    // A lane change appends after other user prompts but before its internal wake.
                    const end = for (self.items.items, 0..) |queued, i| {
                        if (queued.inbox != null and queued.steer == item.steer) break i;
                    } else self.items.items.len;
                    self.items.insertAssumeCapacity(end, item);
                }
            },
        }
        return true;
    }

    // Only queued human input is checkpointed here. Agent messages are owned by the durable inbox.
    pub fn checkpoint(self: *const Queue, a: Allocator, io: std.Io, dir: S) !void {
        const path = try a.print("{s}/queued-prompts.json", .{dir});
        const snap = try self.preview(a);
        if (snap.items.len == 0) {
            std.Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
            return;
        }
        try fs.atomicWriteFile(a, io, path, try std.json.Stringify.valueAlloc(a, snap.items, .{ .emit_null_optional_fields = false }), .fromMode(0o600));
    }

    pub fn restore(self: *Queue, a: Allocator, io: std.Io, dir: S) !void {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const tmp = arena.allocator();
        const path = try tmp.print("{s}/queued-prompts.json", .{dir});
        const raw = std.Io.Dir.cwd().readFileAlloc(io, path, tmp, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        const rows = try std.json.parseFromSliceLeaky([]pending.Row, tmp, raw, .{});
        try self.items.ensureUnusedCapacity(a, rows.len);
        errdefer self.clear(a);
        for (rows) |row| self.items.appendAssumeCapacity(try Input.own(a, row.text, row.lane == .steering, row.images orelse &.{}));
        self.suspended = rows.len != 0;
    }
};

test "queue lane edits never select or discard the internal inbox wake" {
    const a = std.testing.allocator;
    var q = Queue{ .accepts_steer = true };
    defer q.clear(a);
    try q.items.append(a, .{ .text = try a.dupe(u8, "alpha"), .steer = true });
    try q.items.append(a, .{ .steer = true, .inbox = .steer });
    try q.items.append(a, .{ .text = try a.dupe(u8, "beta"), .steer = false });
    try std.testing.expect(!try q.change(a, .{ .lane = .steering, .index = 1, .expectedText = "", .mutation = .{ .type = .delete } }));
    try std.testing.expect(try q.change(a, .{ .lane = .followUp, .index = 0, .expectedText = "beta", .mutation = .{ .type = .replace, .lane = .steering, .text = "second" } }));
    try std.testing.expect(try q.change(a, .{ .lane = .steering, .index = 1, .expectedText = "second", .mutation = .{ .type = .move, .direction = -1 } }));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const snap = try q.preview(arena.allocator());
    try std.testing.expectEqual(1, snap.internal);
    try std.testing.expectEqual(2, snap.items.len);
    try std.testing.expectEqualStrings("second", snap.items[0].text);
    q.suspended = true;
    for ([_]S{ "second", "alpha" }) |name| {
        try std.testing.expect(try q.change(a, .{ .lane = .steering, .index = 0, .expectedText = name, .mutation = .{ .type = .delete } }));
    }
    try std.testing.expect(!q.suspended);
    try std.testing.expectEqual(Lane.steer, q.next().?.inbox.?);
}
