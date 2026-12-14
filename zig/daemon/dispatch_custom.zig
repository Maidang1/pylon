//! Validate at the native intake, including requests that bypass Prime RPC.
const std = @import("std");
const v = @import("../core/values.zig");
const custom = @import("../engine/session/custom.zig");
const V = v.Value;

const invalid = @import("../core/custom_message.zig").invalid;

pub fn normalizedBytes(a: std.mem.Allocator, row: V, now: i64) ![]const u8 {
    const display = v.field(row, "display");
    const details = v.field(row, "details");
    return v.stringify(a, .{
        .role = "custom",
        .customType = v.text(row, "customType"),
        .content = v.field(row, "content"),
        .display = display != .bool or display.bool,
        .timestamp = now,
        .details = if (details == .null) null else @as(?V, details),
    });
}

fn normalize(a: std.mem.Allocator, row: V, now: i64) !V {
    return std.json.parseFromSliceLeaky(V, a, try normalizedBytes(a, row, now), .{});
}

pub fn handle(server: anytype, conn: anytype, p: anytype) !void {
    const s = server.attachedSession(conn) orelse return server.replyError(conn, null, "No attached session", .{});
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    switch (p.action) {
        .append_custom_message => {
            const row = p.message orelse V.null;
            if (invalid(row, "append_custom_message requires a custom message")) |msg| return server.replyError(conn, s.id, "{s}", .{msg});
            try custom.append(s, try normalize(a, row, s.rt.nowMs()));
        },
        .restore_next_turn => {
            const input = p.messages orelse return server.replyError(conn, s.id, "restore_next_turn requires a messages array", .{});
            const rows = try a.alloc(V, input.len);
            for (input, rows) |row, *out| {
                if (invalid(row, "restore_next_turn requires custom messages")) |msg| return server.replyError(conn, s.id, "{s}", .{msg});
                out.* = try normalize(a, row, s.rt.nowMs());
            }
            try custom.park(s, rows);
        },
        .mark_anthropic_warning_shown => try custom.markWarning(s),
    }
    server.replyTyped(conn, s.id, .{ .@"session.custom_result" = .{} });
}
