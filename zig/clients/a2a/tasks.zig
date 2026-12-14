//! All mutations, snapshots and subscriptions take the same lock. HTTP writes
//! and daemon I/O happen outside it. Each task owns the data that outlives POST.
const std = @import("std");
const core = @import("../shared/client.zig");
const wire = @import("protocol.zig");
const isoDate = @import("../acp/acp_protocol.zig").isoDate;
const S = []const u8;
const A = std.mem.Allocator;
const eq = core.eq;
pub const gpa = if (@import("builtin").is_test) std.testing.allocator else std.heap.smp_allocator;
const byte_limit = 64 * 1024 * 1024;

pub const Context = struct {
    client: S,
    id: S,
    session: S,
    created: bool = false,
    worker: bool = false,
};

pub const Stream = struct {
    task: *Task,
    request: wire.Request,
    first: S,
    frames: std.ArrayList(S) = .empty,
    lagged: bool = false,

    fn push(self: *Stream, item: anytype) !void {
        if (self.lagged or self.frames.items.len >= 1024) return error.StreamLag;
        try self.frames.ensureUnusedCapacity(gpa, 1);
        self.frames.appendAssumeCapacity(try self.request.result(item));
    }

    pub fn next(self: *Stream) !?S {
        const t = self.task;
        const table = t.table;
        table.lock();
        defer table.unlock();
        while (self.frames.items.len == 0 and !t.terminal() and !self.lagged)
            try t.changed.wait(table.io, &table.mutex);
        if (self.lagged) return error.StreamLag;
        if (self.frames.items.len == 0) return null;
        return self.frames.orderedRemove(0);
    }

    pub fn close(self: *Stream) void {
        const table = self.task.table;
        table.lock();
        defer table.unlock();
        const list = &self.task.streams;
        _ = list.swapRemove(std.mem.indexOfScalar(*Stream, list.items, self).?);
        self.task.release();
        for (self.frames.items) |frame| gpa.free(frame);
        self.frames.deinit(gpa);
    }
};

pub const Task = struct {
    table: *Table,
    context: *Context,
    arena: std.heap.ArenaAllocator = .init(gpa),
    refs: usize = 1, // The table, plus any worker, waiting request and subscribers.
    user: wire.Message,
    prompt: S,
    id: S,
    reply_id: S,
    artifact_id: S,
    request_bytes: usize,
    state: wire.State = .TASK_STATE_SUBMITTED,
    updated: i64,
    cancel_requested: std.atomic.Value(bool) = .init(false),
    failure: ?wire.Message = null,
    response: std.ArrayList(u8) = .empty,
    completed_len: usize = 0,
    streams: std.ArrayList(*Stream) = .empty,
    changed: std.Io.Condition = .init,

    pub fn release(t: *Task) void {
        t.refs -= 1;
        if (t.refs != 0) return;
        t.streams.deinit(gpa);
        t.response.deinit(gpa);
        t.arena.deinit();
        gpa.destroy(t);
    }

    pub fn terminal(t: *Task) bool {
        return t.state.terminal();
    }

    fn parts(a: A, text: S) ![]const wire.Part {
        return a.dupe(wire.Part, &.{.{ .text = text }});
    }

    fn agent(t: *Task, a: A, id: S, text: S) !wire.Message {
        return .{ .messageId = id, .taskId = t.id, .contextId = t.context.id, .role = "ROLE_AGENT", .parts = try parts(a, text) };
    }

    fn artifact(t: *Task, a: A, text: S) !wire.Artifact {
        return .{ .artifactId = t.artifact_id, .parts = try parts(a, text) };
    }

    fn status(t: *Task, a: A) !wire.Status {
        return .{ .state = t.state, .timestamp = try isoDate(a, t.updated), .message = t.failure };
    }

    pub fn snapshot(t: *Task, a: A, history_length: ?u32, include: bool) !wire.Snapshot {
        var history: std.ArrayList(wire.Message) = .empty;
        if ((history_length orelse 2) > 0) {
            if (history_length != 1 or t.completed_len == 0) try history.append(a, t.user);
            if (t.completed_len != 0) try history.append(a, try t.agent(a, t.reply_id, t.response.items[0..t.completed_len]));
        }
        var artifacts: std.ArrayList(wire.Artifact) = .empty;
        if (include and t.response.items.len != 0) try artifacts.append(a, try t.artifact(a, t.response.items));
        return .{
            .id = t.id,
            .contextId = t.context.id,
            .status = try t.status(a),
            .history = if (history.items.len != 0) history.items else null,
            .artifacts = if (include) artifacts.items else null,
        };
    }

    pub fn wait(t: *Task, r: wire.Request, history: ?u32, wrap: bool) !S {
        t.refs += 1;
        defer t.release();
        while (!t.terminal()) try t.changed.wait(t.table.io, &t.table.mutex);
        const item = try t.snapshot(r.a, history, true);
        return if (wrap) r.result(.{ .task = item }) else r.result(item);
    }

    pub fn subscribe(t: *Task, r: wire.Request, history: ?u32) !*Stream {
        const stream = try r.a.create(Stream);
        stream.* = .{
            .task = t,
            .request = .{ .a = gpa, .id = r.id },
            .first = try r.result(.{ .task = try t.snapshot(r.a, history, true) }),
        };
        try t.streams.append(gpa, stream);
        t.refs += 1;
        return stream;
    }

    fn emit(t: *Task, item: anytype) void {
        for (t.streams.items) |stream| stream.push(item) catch {
            stream.lagged = true;
        };
        t.changed.broadcast(t.table.io);
    }

    fn chunk(t: *Task, value: S, append: bool, last: bool) void {
        if (t.streams.items.len == 0) return;
        const part = [_]wire.Part{.{ .text = value }};
        const update = .{ .taskId = t.id, .contextId = t.context.id, .artifact = wire.Artifact{ .artifactId = t.artifact_id, .parts = &part }, .append = append, .lastChunk = last };
        t.emit(.{ .artifactUpdate = update });
    }

    pub fn delta(t: *Task, value: S) !void {
        if (value.len == 0) return;
        const offset = t.response.items.len;
        if (offset > 0 and offset == t.completed_len) try t.response.appendSlice(gpa, "\n\n");
        try t.response.appendSlice(gpa, value);
        t.chunk(t.response.items[offset..], offset > 0, false);
    }

    pub fn done(t: *Task, value: S) !void {
        // The provider's completed message replaces its tentative deltas.
        t.response.shrinkRetainingCapacity(t.completed_len);
        if (value.len == 0) return;
        if (t.completed_len > 0) try t.response.appendSlice(gpa, "\n\n");
        try t.response.appendSlice(gpa, value);
        t.completed_len = t.response.items.len;
    }

    pub fn change(t: *Task, state: wire.State) void {
        t.state = state;
        t.updated = t.table.now();
        const info = t.status(t.arena.allocator()) catch @panic("out of memory");
        t.emit(.{ .statusUpdate = .{ .taskId = t.id, .contextId = t.context.id, .status = info } });
    }

    pub fn settle(t: *Task, state: wire.State, failure: ?S) void {
        if (t.terminal()) return;
        std.debug.assert(state.terminal());
        const a = t.arena.allocator();
        if (failure) |msg| {
            const id = core.uuid(.{ .io = t.table.io, .allocator = a }) catch @panic("out of memory");
            const owned = a.dupe(u8, msg) catch @panic("out of memory");
            t.failure = t.agent(a, id, owned) catch @panic("out of memory");
        }
        t.completed_len = t.response.items.len;
        if (t.completed_len > 0) t.chunk(t.response.items, false, true);
        t.change(state);
        t.table.retain(t);
    }
};

pub const Table = struct {
    io: std.Io,
    max_contexts: usize,
    run_id: S,
    mutex: std.Io.Mutex = .init,
    closing: bool = false,
    contexts: std.ArrayList(*Context) = .empty,
    tasks: std.ArrayList(*Task) = .empty,
    settled: std.ArrayList(*Task) = .empty,
    terminal_bytes: usize = 0,

    pub fn lock(self: *Table) void {
        self.mutex.lockUncancelable(self.io);
    }
    pub fn unlock(self: *Table) void {
        self.mutex.unlock(self.io);
    }
    fn now(self: *Table) i64 {
        return @intCast(std.Io.Clock.real.now(self.io).toMilliseconds());
    }

    pub fn deinit(self: *Table) void {
        for (self.tasks.items) |task| task.release();
        self.tasks.deinit(gpa);
        self.settled.deinit(gpa);
        for (self.contexts.items) |ctx| {
            gpa.free(ctx.id);
            gpa.free(ctx.session);
            gpa.destroy(ctx);
        }
        self.contexts.deinit(gpa);
    }

    pub fn owned(self: *Table, client: S, id: S) ?*Task {
        for (self.tasks.items) |t| if (eq(t.id, id) and eq(t.context.client, client)) return t;
        return null;
    }

    fn retain(self: *Table, task: *Task) void {
        self.terminal_bytes += task.request_bytes;
        self.settled.appendAssumeCapacity(task);
        while (self.settled.items.len > 256 or self.terminal_bytes > byte_limit) {
            const old = self.settled.orderedRemove(0);
            self.terminal_bytes -= old.request_bytes;
            _ = self.tasks.orderedRemove(std.mem.indexOfScalar(*Task, self.tasks.items, old).?);
            old.release();
        }
    }

    pub fn next(self: *Table, context: *Context) ?*Task {
        for (self.tasks.items) |task| {
            if (task.context == context and task.state == .TASK_STATE_SUBMITTED) return task;
        }
        return null;
    }

    fn findContext(self: *Table, client: S, id: S) ?*Context {
        for (self.contexts.items) |c| if (eq(client, c.client) and eq(c.id, id)) return c;
        return null;
    }

    fn createContext(self: *Table, client: S, id: S) !*Context {
        const c = try gpa.create(Context);
        errdefer gpa.destroy(c);
        const name = try gpa.dupe(u8, id);
        errdefer gpa.free(name);
        const session = try core.uuid(.{ .io = self.io, .allocator = gpa });
        errdefer gpa.free(session);
        c.* = .{ .client = client, .id = name, .session = session };
        try self.contexts.append(gpa, c);
        return c;
    }

    pub fn admit(self: *Table, client: S, user: wire.Message, prompt: S) !*Task {
        if (self.closing) return error.ShuttingDown;
        const task = try gpa.create(Task);
        errdefer gpa.destroy(task);
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const identity = .{ .io = self.io, .allocator = a };
        const requested: S = user.contextId orelse "";
        const name = if (requested.len > 0) requested else try core.uuid(identity);
        const existing = self.findContext(client, name);
        if (existing == null and self.contexts.items.len >= self.max_contexts) return error.ContextLimit;
        var live: usize = 0;
        var queued: usize = 0;
        var bytes: usize = 0;
        for (self.tasks.items) |t| {
            if (t.terminal()) continue;
            live += 1;
            bytes += t.request_bytes;
            if (existing == t.context and t.state == .TASK_STATE_SUBMITTED) queued += 1;
        }
        if (live >= 512 or queued >= 32) return error.TaskLimit;
        var message = user;
        message.contextId = name;
        const id = try core.uuid(identity);
        message.taskId = id;
        const raw = try core.stringify(a, message);
        if (bytes + raw.len > byte_limit) return error.TaskLimit;
        const saved = try std.json.parseFromSliceLeaky(wire.Message, a, raw, .{});
        const text = try a.dupe(u8, prompt);
        const reply = try core.uuid(identity);
        const artifact_id = try std.fmt.allocPrint(a, "{s}-response", .{id});
        try self.tasks.ensureUnusedCapacity(gpa, 1);
        try self.settled.ensureTotalCapacity(gpa, 257);
        const context = existing orelse try self.createContext(client, name);
        task.* = .{ .table = self, .context = context, .arena = arena, .user = saved, .id = id, .prompt = text, .reply_id = reply, .artifact_id = artifact_id, .request_bytes = raw.len, .updated = self.now() };
        self.tasks.appendAssumeCapacity(task);
        return task;
    }

    fn newer(_: void, lhs: *Task, rhs: *Task) bool {
        if (lhs.updated == rhs.updated) return std.mem.order(u8, lhs.id, rhs.id) == .gt;
        return lhs.updated > rhs.updated;
    }

    pub fn list(self: *Table, client: S, r: wire.Request, params: wire.List) !S {
        const size = params.pageSize orelse 50;
        if (size == 0 or size > 100) return r.invalid("pageSize", "invalid value");
        const after = if (params.statusTimestampAfter) |s| wire.timestamp(s) orelse return r.invalid("statusTimestampAfter", "invalid value") else 0;
        const state = if (params.status) |s| std.meta.stringToEnum(wire.State, s) orelse return r.invalid("status", "invalid value") else null;
        const name = params.contextId orelse "";
        const token = params.pageToken orelse "";
        var boundary: i64 = std.math.maxInt(i64);
        var id: S = "";
        if (token.len != 0) {
            var parts = std.mem.splitScalar(u8, token, ':');
            if (!eq(parts.first(), self.run_id)) return r.invalid("pageToken", "invalid value");
            boundary = std.fmt.parseInt(i64, parts.next() orelse "", 10) catch return r.invalid("pageToken", "invalid value");
            id = parts.next() orelse return r.invalid("pageToken", "invalid value");
            if (boundary < 0 or id.len == 0 or parts.next() != null) return r.invalid("pageToken", "invalid value");
        }
        var rows: std.ArrayList(*Task) = .empty;
        var total: usize = 0;
        for (self.tasks.items) |t| {
            if (!eq(client, t.context.client) or t.updated < after) continue;
            if (name.len != 0 and !eq(name, t.context.id)) continue;
            if (state != null and state != t.state) continue;
            total += 1;
            if (t.updated > boundary or (t.updated == boundary and std.mem.order(u8, t.id, id) != .lt)) continue;
            try rows.append(r.a, t);
        }
        std.mem.sort(*Task, rows.items, {}, newer);
        var page: std.ArrayList(wire.Snapshot) = .empty;
        for (rows.items[0..@min(rows.items.len, size)]) |t| try page.append(r.a, try t.snapshot(r.a, params.historyLength, params.includeArtifacts));
        const next_token = if (rows.items.len > size) blk: {
            const last = rows.items[size - 1];
            break :blk try std.fmt.allocPrint(r.a, "{s}:{d}:{s}", .{ self.run_id, last.updated, last.id });
        } else "";
        return r.result(.{ .tasks = page.items, .pageSize = size, .totalSize = total, .nextPageToken = next_token });
    }
};

test "A2A admissions release capacity and retain the last 256 terminal tasks" {
    var table: Table = .{ .io = std.testing.io, .max_contexts = 1, .run_id = "run" };
    defer table.deinit();
    const message: wire.Message = .{ .messageId = "client", .contextId = "example", .role = "ROLE_USER", .parts = &.{.{ .text = "hi" }} };
    const first = try table.admit("alice", message, "hi");
    const first_id = try gpa.dupe(u8, first.id);
    defer gpa.free(first_id);
    for (1..32) |_| _ = try table.admit("alice", message, "hi");
    try std.testing.expectError(error.TaskLimit, table.admit("alice", message, "hi"));
    try std.testing.expectError(error.ContextLimit, table.admit("bob", message, "hi"));
    try std.testing.expectEqual(1, table.contexts.items.len);
    while (table.next(table.contexts.items[0])) |t| t.settle(.TASK_STATE_CANCELED, null);
    for (32..257) |_| {
        const t = try table.admit("alice", message, "hi");
        t.settle(.TASK_STATE_COMPLETED, null);
    }
    try std.testing.expectEqual(256, table.tasks.items.len);
    try std.testing.expectEqual(null, table.owned("alice", first_id));
}

test "A2A late subscriber starts from the partial snapshot and receives terminal replacement" {
    var table: Table = .{ .io = std.testing.io, .max_contexts = 1, .run_id = "run" };
    defer table.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try table.admit("a", .{ .messageId = "test", .role = "ROLE_USER", .parts = &.{.{ .text = "hi" }} }, "hi");
    t.change(.TASK_STATE_WORKING);
    try t.delta("early");
    const sub = try t.subscribe(.{ .a = a, .id = .{ .integer = 1 } }, 0);
    defer sub.close();
    try std.testing.expect(std.mem.indexOf(u8, sub.first, "early") != null);
    try t.done("corrected");
    try t.delta("second");
    t.settle(.TASK_STATE_FAILED, "failure");
    try std.testing.expectEqualStrings("corrected\n\nsecond", t.response.items);
    try std.testing.expectEqual(3, sub.frames.items.len);
    try std.testing.expect(std.mem.indexOf(u8, sub.frames.items[1], "\"lastChunk\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, sub.frames.items[2], "TASK_STATE_FAILED") != null);
}
