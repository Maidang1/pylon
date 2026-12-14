const std = @import("std");
const values = @import("../../core/values.zig");
const Row = @import("../../core/protocol/events.zig").SessionRow;

pub fn isPath(selector: []const u8) bool {
    const ext = std.fs.path.extension(selector);
    return std.mem.indexOfScalar(u8, selector, '/') != null or
        std.ascii.eqlIgnoreCase(ext, ".jsonl") or std.ascii.eqlIgnoreCase(ext, ".md") or std.ascii.eqlIgnoreCase(ext, ".markdown");
}

/// Session-list consumers display the root row even if an older daemon
/// supplied only part of a nested child record.
pub fn sessionSummary(a: std.mem.Allocator, value: std.json.Value) !Row {
    return std.json.parseFromValueLeaky(Row, a, value, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => .{
            .id = values.text(value, "id"),
            .title = values.text(value, "title"),
            .workspace = values.text(value, "workspace"),
            .first_prompt = values.text(value, "first_prompt"),
            .turn_count = values.integer(value, "turn_count"),
            .updated_at_ms = values.integer(value, "updated_at_ms"),
        },
    };
}

test "session summaries tolerate sparse historical child records" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"id":"root","title":"Project","workspace":"/work","turn_count":3,"children":[{"session_id":"child"}]}
    , .{});
    const row = try sessionSummary(a, raw);
    try std.testing.expectEqualStrings("root", row.id);
    try std.testing.expectEqualStrings("Project", row.title);
    try std.testing.expectEqualStrings("/work", row.workspace.?);
    try std.testing.expectEqual(3, row.turn_count.?);
    try std.testing.expectEqual(1, values.field(raw, "children").array.items.len);
}
