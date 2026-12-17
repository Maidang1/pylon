//! A worker's control connection to the supervisor: root ownership claims,
//! load requests and settings notifications. See supervisor.zig.
const std = @import("std");
const frames = @import("../core/protocol/frames.zig");
const ownership = @import("../engine/session/ownership.zig");
const Runtime = @import("../engine/runtime.zig").Runtime;

const Allocator = std.mem.Allocator;
const Stream = std.Io.net.Stream;
const eql = std.mem.eql;

pub const WorkerLink = struct {
    rt: *Runtime,
    id: u64,
    token: []const u8,
    supervisor_socket: []const u8,
    /// Called when the supervisor goes away; the worker then stops.
    on_close: *const fn (ctx: *anyopaque) void,
    /// Called after another worker changed the shared settings.
    on_config: *const fn (ctx: *anyopaque) void,
    ctx: *anyopaque,

    stream: ?Stream = null,
    /// Set by an orderly shutdown, so losing the connection is expected.
    stopping: std.atomic.Value(bool) = .init(false),
    write_mutex: std.Io.Mutex = .init,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    closed: bool = false,
    next_request: i64 = 1,
    /// Raw supervisor replies by request id.
    answers: std.AutoHashMapUnmanaged(i64, []u8) = .empty,
    /// Roots this worker writes, mirroring the supervisor's record.
    roots: std.ArrayList([]u8) = .empty,
    /// The root clients of this worker attach to.
    primary: ?[]u8 = null,

    pub fn deinit(self: *WorkerLink) void {
        const a = self.rt.allocator;
        if (self.stream) |s| s.close(self.rt.io);
        var it = self.answers.valueIterator();
        while (it.next()) |v| a.free(v.*);
        self.answers.deinit(a);
        for (self.roots.items) |r| a.free(r);
        self.roots.deinit(a);
        if (self.primary) |p| a.free(p);
    }

    pub fn ownershipLink(self: *WorkerLink) ownership.Link {
        return .{
            .ctx = self,
            .claimFn = claimFn,
            .releaseFn = releaseFn,
            .primaryFn = primaryFn,
            .ensureFn = ensureFn,
            .configChangedFn = configChangedFn,
            .elsewhereFn = elsewhereFn,
            .liveFn = liveFn,
            .commandFn = commandFn,
        };
    }

    /// Reports in once this worker listens. The supervisor routes clients only after that.
    pub fn connect(self: *WorkerLink) !void {
        const io = self.rt.io;
        const address = try std.Io.net.UnixAddress.init(self.supervisor_socket);
        const stream = try address.connect(io);
        errdefer stream.close(io);
        var o = try frames.JsonObject.init(self.rt.allocator);
        defer o.deinit();
        try o.str("type", "_sv.worker");
        try o.str("token", self.token);
        try o.int("worker", @intCast(self.id));
        const hello = try o.finish();
        defer self.rt.allocator.free(hello);
        try writeLine(io, stream, hello);
        self.stream = stream;
        try self.rt.tasks.spawn(readerLoop, .{self});
    }

    /// Unblocks the reader at shutdown.
    pub fn shutdown(self: *WorkerLink) void {
        self.stopping.store(true, .release);
        if (self.stream) |s| s.shutdown(self.rt.io, .both) catch {};
    }

    pub fn owns(self: *WorkerLink, root: []const u8) bool {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        return self.ownsLocked(root);
    }

    fn ownsLocked(self: *WorkerLink, root: []const u8) bool {
        for (self.roots.items) |r| if (eql(u8, r, root)) return true;
        return false;
    }

    fn send(self: *WorkerLink, line: []const u8) void {
        const stream = self.stream orelse return;
        self.write_mutex.lockUncancelable(self.rt.io);
        defer self.write_mutex.unlock(self.rt.io);
        writeLine(self.rt.io, stream, line) catch |err| std.log.warn("supervisor write failed: {s}", .{@errorName(err)});
    }

    fn sendRoot(self: *WorkerLink, msg_type: []const u8, root: []const u8, extra: ?struct { id: i64, exclusive: bool }) void {
        var o = frames.JsonObject.init(self.rt.allocator) catch return;
        defer o.deinit();
        o.str("type", msg_type) catch return;
        o.str("root", root) catch return;
        if (extra) |e| {
            o.int("id", e.id) catch return;
            o.boolean("exclusive", e.exclusive) catch return;
        }
        const line = o.finish() catch return;
        defer self.rt.allocator.free(line);
        self.send(line);
    }

    pub fn claim(self: *WorkerLink, root: []const u8, exclusive: bool) bool {
        const io = self.rt.io;
        const a = self.rt.allocator;
        self.mutex.lockUncancelable(io);
        if (self.ownsLocked(root)) {
            self.mutex.unlock(io);
            return true;
        }
        if (self.closed or (exclusive and self.roots.items.len > 0)) {
            self.mutex.unlock(io);
            return false;
        }
        self.mutex.unlock(io);

        const granted = self.ask("_sv.claim", root, exclusive);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!granted) return false;
        if (self.ownsLocked(root)) return true;
        const dup = a.dupe(u8, root) catch return false;
        self.roots.append(a, dup) catch {
            a.free(dup);
            return false;
        };
        // A root that is new to this worker gets its scheduled jobs and
        // unread inbox back once it is loaded.
        const restore_id = a.dupe(u8, root) catch return true;
        self.rt.tasks.spawn(restoreRoot, .{ self, restore_id }) catch a.free(restore_id);
        return true;
    }

    /// Sends a request about `root` and waits for the supervisor's yes or no.
    fn ask(self: *WorkerLink, msg_type: []const u8, root: []const u8, exclusive: bool) bool {
        const raw = self.request(msg_type, root, exclusive) orelse return false;
        defer self.rt.allocator.free(raw);
        var parsed = std.json.parseFromSlice(std.json.Value, self.rt.allocator, raw, .{}) catch return false;
        defer parsed.deinit();
        return parsed.value == .object and (frames.getBoolField(parsed.value.object, "ok") orelse false);
    }

    /// Sends a request and returns the raw reply (caller frees), or null
    /// once the supervisor is gone.
    fn request(self: *WorkerLink, msg_type: []const u8, root: []const u8, exclusive: bool) ?[]u8 {
        const io = self.rt.io;
        self.mutex.lockUncancelable(io);
        if (self.closed) {
            self.mutex.unlock(io);
            return null;
        }
        const id = self.next_request;
        self.next_request += 1;
        self.mutex.unlock(io);
        self.sendRoot(msg_type, root, .{ .id = id, .exclusive = exclusive });
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (!self.answers.contains(id) and !self.closed) self.cond.waitUncancelable(io, &self.mutex);
        return if (self.answers.fetchRemove(id)) |kv| kv.value else null;
    }

    /// Roots the other workers serve, as they describe them.
    pub fn liveElsewhere(self: *WorkerLink, arena: Allocator) ![]const ownership.LiveRoot {
        const raw = self.request("_sv.roots", "", false) orelse return &.{};
        defer self.rt.allocator.free(raw);
        const Reply = struct { roots: []const ownership.LiveRoot = &.{} };
        const reply = try std.json.parseFromSliceLeaky(Reply, arena, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        return reply.roots;
    }

    /// Runs a line as an ordinary client of the supervisor, which routes it
    /// to the worker serving the session it names (starting one if needed).
    fn commandFn(ctx: *anyopaque, arena: Allocator, line: []const u8, reply_type: []const u8) anyerror!std.json.Value {
        const self = impl(ctx);
        const io = self.rt.io;
        const address = try std.Io.net.UnixAddress.init(self.supervisor_socket);
        const stream = try address.connect(io);
        defer stream.close(io);
        try writeLine(io, stream, line);
        var read_buf: [16 * 1024]u8 = undefined;
        var sr = stream.reader(io, &read_buf);
        var line_buf: std.Io.Writer.Allocating = .init(arena);
        while (true) {
            line_buf.clearRetainingCapacity();
            _ = sr.interface.streamDelimiter(&line_buf.writer, '\n') catch return error.SessionUnavailable;
            sr.interface.toss(1);
            const value = std.json.parseFromSliceLeaky(std.json.Value, arena, line_buf.written(), .{ .allocate = .alloc_always }) catch continue;
            if (value != .object) continue;
            const kind = frames.getStringField(value.object, "type") orelse continue;
            const payload = value.object.get("payload") orelse continue;
            if (eql(u8, kind, reply_type)) return payload;
            if (eql(u8, kind, "error")) {
                const message = if (payload == .object) frames.getStringField(payload.object, "message") orelse "" else "";
                // Report the other worker's own refusal, e.g. paused mail.
                inline for (.{ "AgentMessageQueueFull", "AgentMessagesPaused", "QueuedInputSuspended", "SessionArchived", "RootSessionRequired", "Interrupted", "ShuttingDown" }) |name| {
                    if (std.mem.indexOf(u8, message, name) != null) return @field(anyerror, name);
                }
                std.log.warn("forwarded command failed: {s}", .{message});
                return error.CommandFailed;
            }
        }
    }

    fn liveFn(ctx: *anyopaque, arena: Allocator) anyerror![]const ownership.LiveRoot {
        return impl(ctx).liveElsewhere(arena);
    }

    /// Answers the supervisor's `_sv.describe` with the roots served here.
    fn describe(self: *WorkerLink, id: i64) void {
        var scratch = std.heap.ArenaAllocator.init(self.rt.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        var rows: std.ArrayList(ownership.LiveRoot) = .empty;
        var loaded = self.rt.sessions.loadedSnapshot(a) catch null;
        defer if (loaded) |*snap| snap.deinit(a);
        for (if (loaded) |snap| snap.items else &.{}) |s| {
            if (s.parent != null or !self.owns(s.id)) continue;
            const state = @import("../engine/agent/rlm/family.zig").liveState(s);
            const title = s.titleDup() catch continue;
            defer self.rt.allocator.free(title);
            const first_prompt = s.firstPromptDup() catch continue;
            defer self.rt.allocator.free(first_prompt);
            rows.append(a, .{
                .id = s.id,
                .title = a.dupe(u8, title) catch continue,
                .first_prompt = a.dupe(u8, first_prompt) catch continue,
                .workspace = s.workspace.path,
                .mode = s.policy().getMode().toString(),
                .turn_count = @intCast(s.turnCount()),
                .created_at_ms = s.created_at_ms,
                .updated_at_ms = @max(s.created_at_ms, s.updatedAtMs()),
                .archived = s.archived.load(.acquire),
                .busy = state.busy,
                .activity = state.activity,
                .queued = state.queued,
            }) catch continue;
        }
        const msg = std.json.Stringify.valueAlloc(a, .{ .type = "_sv.described", .id = id, .rows = rows.items }, .{}) catch return;
        self.send(msg);
    }

    pub fn release(self: *WorkerLink, root: []const u8) void {
        const a = self.rt.allocator;
        {
            self.mutex.lockUncancelable(self.rt.io);
            defer self.mutex.unlock(self.rt.io);
            for (self.roots.items, 0..) |r, i| {
                if (!eql(u8, r, root)) continue;
                a.free(self.roots.orderedRemove(i));
                break;
            }
            if (self.primary) |p| if (eql(u8, p, root)) {
                a.free(p);
                self.primary = null;
            };
        }
        self.sendRoot("_sv.release", root, null);
    }

    pub fn hasPrimary(self: *WorkerLink) bool {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        return self.primary != null;
    }

    pub fn isPrimary(self: *WorkerLink, root: []const u8) bool {
        {
            self.mutex.lockUncancelable(self.rt.io);
            defer self.mutex.unlock(self.rt.io);
            if (self.primary) |p| return eql(u8, p, root);
        }
        if (!self.claim(root, true)) return false;
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        if (self.primary) |p| return eql(u8, p, root);
        self.primary = self.rt.allocator.dupe(u8, root) catch return false;
        return true;
    }

    fn claimFn(ctx: *anyopaque, root: []const u8, exclusive: bool) bool {
        return impl(ctx).claim(root, exclusive);
    }

    fn releaseFn(ctx: *anyopaque, root: []const u8) void {
        impl(ctx).release(root);
    }

    fn primaryFn(ctx: *anyopaque, root: []const u8) bool {
        return impl(ctx).isPrimary(root);
    }

    fn ensureFn(ctx: *anyopaque, root: []const u8) void {
        impl(ctx).sendRoot("_sv.ensure", root, null);
    }

    fn elsewhereFn(ctx: *anyopaque, root: []const u8) bool {
        const self = impl(ctx);
        if (self.owns(root)) return false;
        return self.ask("_sv.owner", root, false);
    }

    fn configChangedFn(ctx: *anyopaque) void {
        impl(ctx).send("{\"type\":\"_sv.config_changed\"}");
    }

    fn impl(ctx: *anyopaque) *WorkerLink {
        return @ptrCast(@alignCast(ctx));
    }

    fn restoreRoot(self: *WorkerLink, root: []u8) void {
        defer self.rt.allocator.free(root);
        @import("../engine/agent/long_tasks.zig").restoreTree(self.rt, root);
    }

    /// Loads a root the supervisor assigned here, which restores its jobs.
    fn load(self: *WorkerLink, root: []u8) void {
        defer self.rt.allocator.free(root);
        ownership.client_command = false;
        if (self.rt.sessions.get(root) != null) return;
        std.log.warn("cannot load session {s}", .{root});
        // Clients waiting for it to reopen are told at once.
        self.sendRoot("_sv.unavailable", root, null);
    }

    fn readerLoop(self: *WorkerLink) void {
        const io = self.rt.io;
        const a = self.rt.allocator;
        var read_buf: [16 * 1024]u8 = undefined;
        var sr = self.stream.?.reader(io, &read_buf);
        var line_buf: std.Io.Writer.Allocating = .init(a);
        defer line_buf.deinit();
        while (true) {
            line_buf.clearRetainingCapacity();
            _ = sr.interface.streamDelimiter(&line_buf.writer, '\n') catch break;
            sr.interface.toss(1);
            var parsed = std.json.parseFromSlice(std.json.Value, a, line_buf.written(), .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const o = parsed.value.object;
            const t = frames.getStringField(o, "type") orelse continue;
            if (eql(u8, t, "_sv.reply")) {
                const id = frames.getIntField(o, "id") orelse continue;
                const raw = a.dupe(u8, line_buf.written()) catch continue;
                self.mutex.lockUncancelable(io);
                self.answers.put(a, id, raw) catch a.free(raw);
                self.cond.broadcast(io);
                self.mutex.unlock(io);
            } else if (eql(u8, t, "_sv.load")) {
                const root = frames.getStringField(o, "root") orelse continue;
                const dup = a.dupe(u8, root) catch continue;
                self.rt.tasks.spawn(load, .{ self, dup }) catch a.free(dup);
            } else if (eql(u8, t, "_sv.describe")) {
                const id = frames.getIntField(o, "id") orelse continue;
                self.rt.tasks.spawn(describe, .{ self, id }) catch {};
            } else if (eql(u8, t, "_sv.reload_config")) {
                self.on_config(self.ctx);
            }
        }
        self.mutex.lockUncancelable(io);
        self.closed = true;
        self.cond.broadcast(io);
        self.mutex.unlock(io);
        if (!self.stopping.load(.acquire) and !self.rt.isStopping()) {
            // The supervisor died. A new one may already be loading these
            // sessions, so stop writing at once, as if this process had
            // crashed with it. Kernels exit when their stdin closes.
            std.log.warn("supervisor connection lost; worker {d} exits", .{self.id});
            std.process.exit(70);
        }
        self.on_close(self.ctx);
    }
};

fn writeLine(io: std.Io, stream: Stream, line: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var w = stream.writer(io, &buf);
    try w.interface.writeAll(line);
    try w.interface.writeByte('\n');
    try w.interface.flush();
}
