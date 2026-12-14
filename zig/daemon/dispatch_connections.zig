const std = @import("std");
const daemon = @import("server.zig");
const wire = @import("../core/protocol/wire.zig");
const connections = @import("../engine/mcp/connections.zig");

pub fn handle(self: *daemon.DaemonServer, conn: *daemon.ClientConn, comptime tag: wire.Command, p: @FieldType(wire.CommandPayload, @tagName(tag))) !void {
    const s = self.targetSession(conn) orelse return error.NoSession;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    switch (tag) {
        .@"mcp.set_static_token" => {
            const result = try connections.install(s.workspace.mcp, arena.allocator(), p.server, p.token);
            self.replyTyped(conn, s.id, .{ .@"mcp.token_result" = result });
        },
        .@"mcp.remove_connection" => {
            const removed = try connections.remove(s.workspace.mcp, p.server);
            self.replyTyped(conn, s.id, .{ .@"mcp.removed" = .{ .server = p.server, .removed = removed } });
        },
        .@"mcp.replace_acp_servers" => {
            s.mutex.lockUncancelable(s.rt.io);
            defer s.mutex.unlock(s.rt.io);
            if (s.turn.busy and p.servers.len != 0)
                return self.replyError(conn, s.id, "Cannot replace ACP MCP servers while the agent is running", .{});
            s.mcp.replaceAcp(p.owner_id, p.servers) catch |err| switch (err) {
                error.OtherAcpOwner => return self.replyError(conn, s.id, "ACP MCP configuration is owned by another client", .{}),
                error.DuplicateAcpServer => return self.replyError(conn, s.id, "Duplicate ACP MCP server", .{}),
                else => return err,
            };
            self.replyTyped(conn, s.id, .{ .@"mcp.acp_replaced" = .{} });
        },
        else => unreachable,
    }
}
