const std = @import("std");
const server = @import("server.zig");
const wire = @import("../core/protocol/wire.zig");

pub fn handle(self: *server.DaemonServer, conn: *server.ClientConn, comptime tag: wire.Command, p: @FieldType(wire.CommandPayload, @tagName(tag)), raw: std.json.ObjectMap) !void {
    switch (tag) {
        .@"goal.set", .@"goal.resume", .@"goal.pause", .@"goal.complete", .@"goal.clear", .@"schedule.add", .@"schedule.pause", .@"schedule.remove", .@"schedule.resume", .@"loop.add", .@"long_tasks.get" => {
            const session = self.targetSession(conn);
            const id = p.request_id;
            self.handleTaskRequest(conn, session, @tagName(tag), raw, id) catch |err| {
                const sid = if (session) |s| s.id else null;
                if (id) |request_id| {
                    const message = try std.fmt.allocPrint(self.allocator, "{s}: {s}", .{ @tagName(tag), @errorName(err) });
                    defer self.allocator.free(message);
                    return self.replyTyped(conn, sid, .{ .@"long_tasks.result" = .{ .request_id = request_id, .@"error" = message } });
                }
                self.replyError(conn, sid, "{s}: {s}", .{ @tagName(tag), @errorName(err) });
            };
            return;
        },
        else => @compileError("Unexpected long_tasks command " ++ @tagName(tag)),
    }
}
