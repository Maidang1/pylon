//! A Prime worker is one session tree. Leave the daemon and the other
//! workspaces alive, and wait for this tree's kernels before replying.
const std = @import("std");
const server = @import("server.zig");
const wire = @import("../core/protocol/wire.zig");
const tasks = @import("../engine/agent/long_tasks.zig");
const Session = @import("../engine/session/session.zig").Session;
const Request = @FieldType(wire.CommandPayload, "session.close");

fn retire(s: *Session, a: std.mem.Allocator, request: Request) !void {
    if (request.reason == .shutdown) return;
    s.long_tasks.mutex.lockUncancelable(s.rt.io);
    defer s.long_tasks.mutex.unlock(s.rt.io);
    var state = try tasks.load(s, a);
    var changed = false;
    if (state.goal) |*goal| {
        if (goal.status == .active) {
            goal.status = .paused;
            goal.reason = "Session closed";
            changed = true;
        }
    }
    if (request.reason == .killed and state.quota != null) {
        state.quota = null;
        changed = true;
    }
    for (state.schedules) |*job| {
        if (request.reason == .replaced and !(job.agent_owned and job.delivery_mode != null)) continue;
        if (job.status != .running and job.status != .scheduled and job.status != .paused) continue;
        job.status = .cancelled;
        job.next_at_ms = null;
        job.reason = "Session closed";
        job.updated_at_ms = s.rt.nowMs();
        changed = true;
    }
    if (changed) try tasks.save(s, a, state);
}

pub fn handle(self: *server.DaemonServer, conn: *server.ClientConn, request: Request) !void {
    const root = self.attachedSession(conn) orelse return error.NoSession;
    if (root.parent != null) return error.RootSessionRequired;
    if (!root.tryBeginClose()) return error.SessionBusy;
    const rt = self.rt;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scheduler = @import("../engine/agent/rlm/runtime_scheduler.zig").forRuntime(rt);
    scheduler.killTree(root);
    var sessions = rt.sessions.loadedSnapshot(a) catch |err| {
        root.cancelClose();
        return err;
    };
    defer sessions.deinit(a);
    var ok = false;
    defer if (!ok) {
        for (sessions.items) |s| {
            if (s.root() == root) s.cancelClose();
        }
    };
    for (sessions.items) |s| {
        if (s.root() != root) continue;
        if (s != root) s.beginClose();
        try retire(s, a, request);
        if (s != root and s.isBusy()) s.interrupt();
    }
    // A scheduler task can be terminal before its in-flight turn has
    // unwound. Never stop a kernel under a live turn.
    const until = rt.nowMs() + 10_000;
    for (sessions.items) |s| {
        if (s.root() != root) continue;
        while (s.isBusy()) {
            if (rt.nowMs() >= until) return error.SessionBusy;
            try std.Io.sleep(rt.io, .fromMilliseconds(10), .awake);
        }
        try s.clearAcpServers();
        s.kernel.stop();
        if (request.reason != .shutdown) try s.setArchived(true);
    }
    ok = true;
    for (sessions.items) |s| {
        if (s.root() == root) s.cancelClose();
    }
    self.replyTyped(conn, root.id, .{ .@"session.closed" = .{ .reason = @tagName(request.reason) } });
}
