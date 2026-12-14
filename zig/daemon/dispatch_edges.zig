const std = @import("std");
const semantic = @import("../engine/agent/semantic_edges.zig");

pub fn handle(server: anytype, conn: anytype, id: ?[]const u8) !void {
    const session = if (id) |sid| server.rt.sessions.get(sid) orelse return error.UnknownSession else server.attachedSession(conn) orelse return error.NoSession;
    if (session.workspace != conn.workspace) return error.UnknownSession;
    var arena = std.heap.ArenaAllocator.init(server.allocator);
    defer arena.deinit();
    const edges = try semantic.exportEdges(arena.allocator(), session.root());
    server.replyTyped(conn, session.id, .{ .@"session.semantic_edges_result" = .{ .edges = edges } });
}
