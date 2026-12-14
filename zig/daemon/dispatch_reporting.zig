//! Only the requesting client receives control results. Manual uploads can
//! run while the client continues to issue commands, including /traces off.
const std = @import("std");
const server = @import("server.zig");
const api = @import("../core/protocol/reporting.zig");
const settings = @import("../core/reporting/settings.zig");
const reporting = @import("../engine/agent/reporting.zig");

fn failure(request: api.Request, err: anyerror) api.Result {
    return .{ .channel = request.channel, .action = request.action, .ok = false, .message = settings.message(err) };
}

pub fn handle(self: *server.DaemonServer, conn: *server.ClientConn, request: api.Request) !void {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    if (request.action == .upload or request.action == .upload_all) {
        const job = reporting.Manual.prepare(self.rt, conn.workspace, self.attachedSession(conn), request, arena.allocator()) catch |err| {
            arena.deinit();
            return self.replyTyped(conn, null, .{ .@"telemetry.result" = failure(request, err) });
        };
        errdefer arena.deinit();
        return self.rt.tasks.spawn(upload, .{ self, conn.id, job, request, arena });
    }
    defer arena.deinit();
    const c = reporting.context(self.rt, conn.workspace);
    const message = c.control(arena.allocator(), request) catch |err|
        return self.replyTyped(conn, null, .{ .@"telemetry.result" = failure(request, err) });
    self.replyTyped(conn, null, .{ .@"telemetry.result" = .{ .channel = request.channel, .action = request.action, .ok = true, .message = message } });
}

fn upload(self: *server.DaemonServer, client_id: u64, job: reporting.Manual, request: api.Request, owned: std.heap.ArenaAllocator) void {
    var arena = owned;
    defer arena.deinit();
    const result = job.run(arena.allocator()) catch |err| failure(request, err);
    self.clients_mutex.lockUncancelable(self.rt.io);
    defer self.clients_mutex.unlock(self.rt.io);
    for (self.clients.items) |client| {
        if (client.id == client_id) return self.replyTyped(client, null, .{ .@"telemetry.result" = result });
    }
}
