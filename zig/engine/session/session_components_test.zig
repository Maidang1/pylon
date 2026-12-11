const std = @import("std");
const Runtime = @import("../runtime.zig").Runtime;
const Session = @import("session.zig").Session;
const CancelToken = @import("../../core/process.zig").CancelToken;

test "a child approval is pending on the root and only its decision enters replay" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var rt: Runtime = undefined;
    try @import("../composition.zig").init(&rt, a, io, .{ .home_dir = path, .workspace = path, .python_script = "" }, .{ .base_url = "", .api_key = "", .model = "" });
    defer rt.deinit();
    const root = try rt.sessions.create(try rt.workspace(path), "root", "", .ask);
    const child = try rt.sessions.createChild(root, "worker");

    const Request = struct {
        child: *Session,
        token: CancelToken = .{},
        published: std.Io.Event = .unset,
        pending: ?[]u8 = null,
        resolved: ?[]u8 = null,
        allowed: bool = false,

        fn ask(self: *@This()) void {
            const result = self.child.requestApproval(.{ .effect = .write, .inside = true, .kind = "fs.write", .token = &self.token }) catch return;
            switch (result) {
                .allowed => self.allowed = true,
                .rejected => |why| std.testing.allocator.free(why),
            }
        }

        fn publish(ctx: ?*anyopaque, session_id: []const u8, frame: []const u8) void {
            if (!std.mem.eql(u8, session_id, "root")) return;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const envelope = std.json.parseFromSlice(struct { type: []const u8 }, std.testing.allocator, frame, .{ .ignore_unknown_fields = true }) catch unreachable;
            defer envelope.deinit();
            if (std.mem.eql(u8, envelope.value.type, "approval.request")) self.published.set(std.testing.io);
            if (std.mem.eql(u8, envelope.value.type, "approval.resolved")) self.resolved = std.testing.allocator.dupe(u8, frame) catch unreachable;
        }

        fn capture(self: *@This(), payload: []const u8) void {
            self.pending = std.testing.allocator.dupe(u8, payload) catch unreachable;
        }
    };
    var request = Request{ .child = child };
    rt.publish_ctx = &request;
    rt.publish_fn = Request.publish;
    defer rt.publish_fn = null;
    defer if (request.pending) |payload| a.free(payload);
    defer if (request.resolved) |frame| a.free(frame);

    {
        const worker = try std.Thread.spawn(.{}, Request.ask, .{&request});
        defer worker.join();
        errdefer {
            request.token.cancel();
            child.wakeApprovals();
        }
        try request.published.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
        root.forEachPendingApproval(&request, Request.capture);
        const payload = request.pending orelse return error.MissingRootApproval;
        const fields = try std.json.parseFromSlice(struct { call_id: []const u8, session_id: []const u8 }, a, payload, .{ .ignore_unknown_fields = true });
        defer fields.deinit();
        try std.testing.expectEqualStrings(child.id, fields.value.session_id);
        try std.testing.expect(root.resolveApproval(fields.value.call_id, .allow, null));
    }
    try std.testing.expect(request.allowed);
    try std.testing.expectEqual(null, child.leafId());
    var replay = blk: {
        root.event_log.mutex.lockUncancelable(io);
        defer root.event_log.mutex.unlock(io);
        break :blk try root.beginReplayLocked();
    };
    defer replay.deinit(a);
    var frames: std.ArrayList([]u8) = .empty;
    defer {
        for (frames.items) |frame| a.free(frame);
        frames.deinit(a);
    }
    while (try root.replayBatch(&replay, &frames, 1)) {}
    try std.testing.expectEqual(1, frames.items.len);
    try std.testing.expectEqualStrings(request.resolved orelse return error.MissingRootDecision, frames.items[0]);
}

test "transient and durable events share a sequence and a replay boundary" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var rt: Runtime = undefined;
    try @import("../composition.zig").init(&rt, a, io, .{ .home_dir = path, .workspace = path, .python_script = "" }, .{ .base_url = "", .api_key = "", .model = "" });
    defer rt.deinit();
    const s = try rt.sessions.create(try rt.workspace(path), "seq", "", .ask);

    const Delivery = struct { seq: u64, leaf: ?u64, log_locked: bool };
    const Subscriber = struct {
        session: *Session,
        deliveries: std.ArrayList(Delivery) = .empty,

        fn publish(ctx: ?*anyopaque, _: []const u8, frame: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const log = &self.session.event_log;
            const acquired = log.mutex.tryLock();
            defer if (acquired) log.mutex.unlock(std.testing.io);
            const data = std.json.parseFromSlice(struct { seq: u64 }, std.testing.allocator, frame, .{ .ignore_unknown_fields = true }) catch unreachable;
            defer data.deinit();
            self.deliveries.append(std.testing.allocator, .{ .seq = data.value.seq, .leaf = log.journal.leaf(), .log_locked = !acquired }) catch unreachable;
        }
    };
    var subscriber = Subscriber{ .session = s };
    defer subscriber.deliveries.deinit(a);
    rt.publish_ctx = &subscriber;
    rt.publish_fn = Subscriber.publish;
    defer rt.publish_fn = null;

    s.emitJson(.@"system.notice", "{}", true);
    var replay = blk: {
        s.event_log.mutex.lockUncancelable(io);
        defer s.event_log.mutex.unlock(io);
        break :blk try s.beginReplayLocked();
    };
    defer replay.deinit(a);
    s.emitJson(.@"daemon.status", "{}", false);
    s.emitJson(.@"system.notice", "{}", true);
    try std.testing.expectEqualDeep(&[_]Delivery{
        .{ .seq = 1, .leaf = 1, .log_locked = true },
        .{ .seq = 2, .leaf = 1, .log_locked = true },
        .{ .seq = 3, .leaf = 3, .log_locked = true },
    }, subscriber.deliveries.items);

    var frames: std.ArrayList([]u8) = .empty;
    defer {
        for (frames.items) |frame| a.free(frame);
        frames.deinit(a);
    }
    while (try s.replayBatch(&replay, &frames, 1)) {}
    try std.testing.expectEqual(1, frames.items.len);
    const first = try @import("../../core/protocol/frames.zig").formatEnvelope(a, "system.notice", s.id, 1, "{}");
    defer a.free(first);
    try std.testing.expectEqualStrings(first, frames.items[0]);
}
