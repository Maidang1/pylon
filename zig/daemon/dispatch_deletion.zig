const server = @import("server.zig");
const wire = @import("../core/protocol/wire.zig");

pub fn handle(self: *server.DaemonServer, conn: *server.ClientConn, p: @FieldType(wire.CommandPayload, "session.delete_saved")) !void {
    self.rt.sessions.deleteSaved(conn.workspace, p.session_path) catch |err| switch (err) {
        error.ActiveSession => return self.replyError(conn, null, "Cannot delete the currently active session", .{}),
        error.InvalidSessionPath => return self.replyError(conn, null, "Expected an exact persistent root sessionPath in this workspace", .{}),
        error.InvalidSessionJournal => return self.replyError(conn, null, "Invalid session journal or workspace mismatch", .{}),
        error.UnsafeSessionTree => return self.replyError(conn, null, "Cannot safely delete this session subtree", .{}),
        // Prime reports a failed removal inside a successful command reply.
        else => return self.replyTyped(conn, null, .{ .@"session.deleted" = .{ .ok = false, .@"error" = @errorName(err) } }),
    };
    self.replyTyped(conn, null, .{ .@"session.deleted" = .{ .ok = true, .method = "unlink" } });
}
