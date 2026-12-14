const core = @import("../shared/client.zig");

pub const Method = enum { get_semantic_edges };

pub fn handle(b: anytype, p: core.Value, _: Method) !void {
    const id = core.text(p, "activeSessionId");
    if (core.field(p, "activeSessionId") != .null and id.len == 0) return b.fail("Invalid activeSessionId");
    try b.conn.sendCommand(.{ .@"session.semantic_edges" = .{ .session_id = if (id.len == 0) null else id } });
    const result = try b.wait("session.semantic_edges_result");
    if (core.field(result, "edges") != .array) return b.fail("Missing semantic edges from pylond");
    try b.send(result);
}
