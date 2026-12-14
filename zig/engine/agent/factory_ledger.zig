//! Durable, ordered milestones and node events. A progress batch and its
//! checkpoint are written together in the owning Factory record.
const std = @import("std");
const S = []const u8;
const Value = std.json.Value;

const persisted_cap = 500;
const window_size = 200;
const Stage = enum { recorded, arrived, shown, delivered };

pub const Event = struct {
    seq: u64 = 0,
    kind: S,
    stage: Stage = .recorded,
    node: ?S = null,
    entry: ?u64 = null,
    instance: ?u64 = null,
    attempt: ?u64 = null,
    child_id: ?S = null,
    status: ?S = null,
    answer: ?S = null,
    @"error": ?S = null,
    detail: ?S = null,
    from: ?Value = null,
    to: ?S = null,
    when: ?Value = null,
    milestone: ?S = null,
};

pub const Ledger = struct {
    events: []Event = &.{},

    pub fn append(self: *Ledger, a: std.mem.Allocator, batch: []const Event) !void {
        if (batch.len == 0) return;
        const before = self.events;
        const last = if (before.len == 0) 0 else before[before.len - 1].seq;
        const all = try std.mem.concat(a, Event, &.{ before, batch });
        for (all[before.len..], 1..) |*row, offset| {
            row.seq = last + offset;
            if (std.mem.eql(u8, row.kind, "answer_captured")) row.stage = .arrived;
        }
        self.events = all[all.len -| persisted_cap..];
    }

    pub fn window(self: Ledger) []const Event {
        return self.events[self.events.len -| window_size..];
    }

    pub fn deliver(self: Ledger) bool {
        var changed = false;
        for (self.events) |*row| {
            if (row.stage == .recorded or row.stage == .arrived) {
                row.stage = .delivered;
                changed = true;
            }
        }
        return changed;
    }
};

test "factory event window retains sequence across persistence, status delivery and truncation" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var log = Ledger{};
    const many: [535]Event = @splat(.{ .kind = "settled" });
    try log.append(a, &many);
    try t.expectEqual(500, log.events.len);
    try t.expectEqual(36, log.events[0].seq);
    const raw = try @import("../../core/values.zig").stringify(a, log);
    var restored = try std.json.parseFromSliceLeaky(Ledger, a, raw, .{});
    try restored.append(a, &.{
        .{ .kind = "answer_captured", .answer = "result" },
        .{ .kind = "milestone", .stage = .shown, .milestone = "finished" },
    });
    const tail = restored.window();
    try t.expectEqual(200, tail.len);
    try t.expectEqual(338, tail[0].seq);
    try t.expectEqual(537, tail[199].seq);
    try t.expectEqual(Stage.arrived, tail[198].stage);
    try t.expect(restored.deliver());
    try t.expectEqual(Stage.delivered, tail[198].stage);
    try t.expectEqual(Stage.shown, tail[199].stage);
    try t.expect(!restored.deliver());
}
