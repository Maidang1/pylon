//! Project one session's selected branch or live subscription. Values borrow
//! their input strings; the input and projection share the caller's arena.
const std = @import("std");
const j = @import("trace_values.zig");

pub const Projection = struct {
    allocator: std.mem.Allocator,
    spans: j.Value,
    indices: std.AutoHashMapUnmanaged(i64, usize) = .empty,

    pub fn init(a: std.mem.Allocator) Projection {
        return .{ .allocator = a, .spans = j.array(a) };
    }

    /// A stored entry uses "event" for the event name. A live envelope uses
    /// "type". Only explicit span IDs participate in pairing.
    pub fn apply(self: *Projection, entry: j.Value) !void {
        const event = if (j.is(entry, "type", "event")) j.str(entry, "event") else j.str(entry, "type");
        const p = j.get(entry, "payload");
        const id = j.get(p, "span_id");
        if (id != .integer or id.integer <= 0) return;
        if (j.same(event, "trace.span_start")) {
            const slot = try self.indices.getOrPut(self.allocator, id.integer);
            if (slot.found_existing) return;
            slot.value_ptr.* = self.spans.array.items.len;
            var span = try j.object(self.allocator, .{
                .id = id,
                .parentId = j.get(p, "parent_span_id"),
                .kind = j.get(p, "kind"),
                .name = j.get(p, "name"),
                .startedAt = j.get(p, "ts_ms"),
                .status = j.s("open"),
            });
            try j.optional(self.allocator, &span, "callId", j.get(p, "call_id"));
            try self.spans.array.append(span);
        } else if (j.same(event, "trace.span_end")) {
            const index = self.indices.get(id.integer) orelse return;
            const span = &self.spans.array.items[index];
            try span.object.put(self.allocator, "status", j.get(p, "status"));
            try span.object.put(self.allocator, "endedAt", j.get(p, "ts_ms"));
            try span.object.put(self.allocator, "durationMs", j.get(p, "duration_ms"));
        }
    }
};

pub fn project(a: std.mem.Allocator, path: []const j.Value) !j.Value {
    var projection = Projection.init(a);
    for (path) |entry| try projection.apply(entry);
    return projection.spans;
}

test "live frames and selected journal ancestry yield the same spans for interleaved calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const start = "trace.span_start";
    const end = "trace.span_end";
    const records = .{
        .{ start, .{ .span_id = 1, .kind = "Turn", .name = "Prompt", .ts_ms = 100 } },
        .{ start, .{ .span_id = 2, .parent_span_id = 1, .kind = "ModelStep", .name = "Model step 1", .ts_ms = 101 } },
        .{ start, .{ .span_id = 3, .parent_span_id = 2, .kind = "ToolExecution", .name = "python_repl", .ts_ms = 102, .call_id = "provider-call" } },
        .{ start, .{ .span_id = 4, .parent_span_id = 3, .kind = "HostCall", .name = "first", .ts_ms = 104 } },
        .{ start, .{ .span_id = 5, .parent_span_id = 3, .kind = "HostCall", .name = "second", .ts_ms = 104 } },
        .{ start, .{ .span_id = 6, .parent_span_id = 4, .kind = "MCP", .name = "server.tool", .ts_ms = 104 } },
        .{ end, .{ .span_id = 5, .status = "failed", .ts_ms = 105, .duration_ms = 1 } },
        .{ end, .{ .span_id = 6, .status = "completed", .ts_ms = 107, .duration_ms = 3 } },
        .{ end, .{ .span_id = 4, .status = "completed", .ts_ms = 110, .duration_ms = 6 } },
    };
    var entries: std.ArrayList(j.Value) = .empty;
    var live = Projection.init(a);
    inline for (records, 0..) |record, i| {
        const p = try std.json.parseFromSliceLeaky(j.Value, a, try std.json.Stringify.valueAlloc(a, record[1], .{}), .{});
        try entries.append(a, try j.object(a, .{ .type = j.s("event"), .event = j.s(record[0]), .id = j.n(30 + i), .parent_id = j.n(29 + i), .payload = p }));
        try live.apply(try j.object(a, .{ .type = j.s(record[0]), .payload = p }));
    }
    const offline = try project(a, entries.items);
    try std.testing.expectEqualStrings(try std.json.Stringify.valueAlloc(a, offline, .{}), try std.json.Stringify.valueAlloc(a, live.spans, .{}));
    const rows = offline.array.items;
    try std.testing.expectEqual(@as(usize, 6), rows.len);
    try std.testing.expectEqualStrings("open", j.str(rows[0], "status"));
    try std.testing.expectEqualStrings("provider-call", j.str(rows[2], "callId"));
    try std.testing.expectEqual(@as(i64, 6), j.int(j.get(rows[3], "durationMs")));
    try std.testing.expectEqualStrings("failed", j.str(rows[4], "status"));
    try std.testing.expectEqual(@as(i64, 4), j.int(j.get(rows[5], "parentId")));
    try std.testing.expectEqualStrings("completed", j.str(rows[5], "status"));
}

test "legacy records and end events with no start on this branch invent no spans" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = try std.json.parseFromSliceLeaky(j.Value, a,
        \\[{"type":"event","event":"ptc.exec_start","payload":{"id":"exec-1"}},
        \\ {"type":"event","event":"trace.span_end","payload":{"span_id":7,"status":"failed"}}]
    , .{});
    try std.testing.expectEqual(@as(usize, 0), (try project(a, entries.array.items)).array.items.len);
}
