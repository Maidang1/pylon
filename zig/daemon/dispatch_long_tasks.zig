const std = @import("std");
const server = @import("server.zig");
const wire = @import("../core/protocol/wire.zig");

pub fn handle(self: *server.DaemonServer, conn: *server.ClientConn, comptime tag: wire.Command, p: @FieldType(wire.CommandPayload, @tagName(tag)), raw: std.json.ObjectMap) !void {
    switch (tag) {
        .@"schedule.list", .@"schedule.cancel" => {
            const tasks = @import("../engine/agent/long_tasks.zig");
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const owner = if (p.session_id) |selector| blk: {
                const s = if (std.mem.eql(u8, selector, "latest"))
                    (try self.rt.sessions.latestExisting(conn.workspace)) orelse return error.UnknownSession
                else
                    try self.rt.sessions.bySelector(conn.workspace, selector);
                if (s.parent != null) return error.RootSessionRequired;
                break :blk s;
            } else null;
            if (tag == .@"schedule.cancel") {
                const job = tasks.cancelSchedule(self.rt, a, owner, p.id) catch |err| switch (err) {
                    error.AmbiguousSchedule => return self.replyError(conn, null, "AmbiguousSchedule: use schedule cancel AGENT JOB_ID to choose an owner.", .{}),
                    else => return err,
                };
                return self.replyTyped(conn, null, .{ .@"schedule.cancelled" = .{ .job = job } });
            }
            const jobs = try tasks.scheduleList(self.rt, a, owner, p.include_inactive);
            const result: @FieldType(wire.EventPayload, "schedule.list_result") = .{ .jobs = jobs };
            return self.reply(conn, null, "schedule.list_result", try std.json.Stringify.valueAlloc(a, result, .{}));
        },
        .@"goal.set", .@"goal.resume", .@"goal.pause", .@"goal.complete", .@"goal.clear", .@"schedule.add", .@"schedule.heartbeat", .@"schedule.pause", .@"schedule.remove", .@"schedule.resume", .@"loop.add", .@"long_tasks.get" => {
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
