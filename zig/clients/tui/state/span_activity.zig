//! Foreground activity in the attached session. Each open label is composed
//! from its actual parent; concurrent siblings can finish in either order.
const std = @import("std");
const spans = @import("../../../core/protocol/spans.zig");
const Allocator = std.mem.Allocator;

pub const Activity = struct {
    // Keep closed parent labels for Python tasks that outlive their cell.
    labels: std.AutoHashMapUnmanaged(spans.Id, []const u8) = .empty,
    open: std.ArrayList(spans.Id) = .empty,

    /// The caller resets the entire projection with the session arena on attach.
    pub fn apply(self: *Activity, arena: Allocator, event: []const u8, payload: std.json.Value) !bool {
        if (std.mem.eql(u8, event, "trace.span_start")) {
            const p = std.json.parseFromValueLeaky(spans.Start, arena, payload, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return false,
            };
            if (p.span_id == 0) return false;
            const description = if (p.kind == .Turn) blk: {
                self.open.clearRetainingCapacity();
                self.labels.clearRetainingCapacity();
                break :blk try arena.dupe(u8, p.name);
            } else blk: {
                const parent = self.labels.get(p.parent_span_id orelse return false) orelse return false;
                break :blk try arena.print("{s} › {s}", .{ parent, p.name });
            };
            try self.labels.put(arena, p.span_id, description);
            try self.open.append(arena, p.span_id);
            return true;
        }
        if (std.mem.eql(u8, event, "trace.span_end")) {
            const p = std.json.parseFromValueLeaky(spans.End, arena, payload, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return false,
            };
            const index = std.mem.indexOfScalar(spans.Id, self.open.items, p.span_id) orelse return false;
            if (index == 0) {
                self.open.clearRetainingCapacity();
                self.labels.clearRetainingCapacity();
            } else _ = self.open.orderedRemove(index);
            return true;
        }
        return false;
    }

    pub fn label(self: *const Activity) ?[]const u8 {
        return self.labels.get(self.open.getLastOrNull() orelse return null);
    }
};

test "foreground label follows span parents through overlapping calls and reverts on completion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var activity: Activity = .{};
    const events = .{
        .{ "trace.span_start", .{ .span_id = 1, .kind = "Turn", .name = "Prompt", .ts_ms = 0 }, "Prompt" },
        .{ "trace.span_start", .{ .span_id = 2, .parent_span_id = 1, .kind = "ToolExecution", .name = "Python", .ts_ms = 1 }, "Prompt › Python" },
        .{ "trace.span_start", .{ .span_id = 3, .parent_span_id = 2, .kind = "HostCall", .name = "Read", .ts_ms = 2 }, "Prompt › Python › Read" },
        .{ "trace.span_start", .{ .span_id = 4, .parent_span_id = 2, .kind = "HostCall", .name = "List", .ts_ms = 2 }, "Prompt › Python › List" },
        .{ "trace.span_end", .{ .span_id = 3, .status = "failed", .duration_ms = 1, .ts_ms = 3 }, "Prompt › Python › List" },
        .{ "trace.span_end", .{ .span_id = 4, .status = "completed", .duration_ms = 1, .ts_ms = 3 }, "Prompt › Python" },
        .{ "trace.span_end", .{ .span_id = 2, .status = "completed", .duration_ms = 2, .ts_ms = 3 }, "Prompt" },
        .{ "trace.span_start", .{ .span_id = 5, .parent_span_id = 2, .kind = "HostCall", .name = "Later", .ts_ms = 4 }, "Prompt › Python › Later" },
        .{ "trace.span_end", .{ .span_id = 1, .status = "interrupted", .duration_ms = 4, .ts_ms = 4 }, "" },
    };
    inline for (events) |ev| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, try std.json.Stringify.valueAlloc(a, ev[1], .{}), .{ .allocate = .alloc_always });
        const changed = try activity.apply(a, ev[0], parsed.value);
        parsed.deinit();
        try std.testing.expect(changed);
        try std.testing.expectEqualStrings(ev[2], activity.label() orelse "");
    }
}
