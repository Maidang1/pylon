const std = @import("std");
const long_tasks = @import("../agent/long_tasks.zig");
const frames = @import("../protocol/frames.zig");
const loop = @import("../agent/loop.zig");
const skills_mod = @import("../harness/skills.zig");
const hooks_mod = @import("../hooks/hooks.zig");
const plugins_mod = @import("../plugins/plugins.zig");
const Runtime = @import("../runtime.zig").Runtime;
const SkillConfigScope = Runtime.SkillConfigScope;
const McpConfigSource = Runtime.McpConfigSource;
const Session = @import("../session/session.zig").Session;
const SessionManager = @import("../session/manager.zig").SessionManager;
const rewind = @import("../session/rewind.zig");

const models = @import("../llm/models.zig");

const Allocator = std.mem.Allocator;

/// A client that falls this far behind on *live* frames is disconnected instead
/// of stalling the daemon (it can reattach and replay). History replay is not
/// queued at all: it streams from the session file in `REPLAY_BATCH_BYTES`
/// chunks (see `ClientConn.streamReplay`), so this bound never caps how much
/// history a client can receive.
const MAX_QUEUE_BYTES = 64 * 1024 * 1024;

/// Bytes of session history the writer reads per batch. This bounds both the
/// memory held during the read and how long the session file lock is held.
const REPLAY_BATCH_BYTES = 256 * 1024;

/// One ordered history delivery, owned by the connection writer once it starts.
/// `attached` is pre-rendered so the client resets its timeline before the
/// replay frames arrive.
const ReplayJob = struct {
    session: *Session,
    cursor: Session.Replay,
    attached: []u8,
    queued_before: usize = 0,

    fn deinit(self: *ReplayJob, a: Allocator) void {
        self.cursor.deinit(a);
        a.free(self.attached);
        a.destroy(self);
    }
};

const ClientConn = struct {
    server: *DaemonServer,
    id: u64,
    stream: std.Io.net.Stream,

    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    queue: std.ArrayList([]u8) = .empty,
    queued_bytes: usize = 0,
    closed: bool = false,
    writer_running: bool = false,
    /// Pending history replay, guarded by `mutex`. A newer attach replaces a
    /// pending one, so at most one job per connection ever waits here; the
    /// writer owns the job it is streaming.
    replay: ?*ReplayJob = null,

    /// Session this connection is subscribed to (guarded by server.clients_mutex).
    attached: ?*Session = null,
    consult: @import("../agent/consult.zig").Chat = .{},
    workspace: *@import("../runtime.zig").Workspace,

    fn io(self: *ClientConn) std.Io {
        return self.server.rt.io;
    }

    /// Queues a line for the writer thread. Never blocks on the socket.
    fn enqueue(self: *ClientConn, line: []const u8) void {
        const a = self.server.allocator;
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        if (self.closed) return;
        if (self.queued_bytes + line.len > MAX_QUEUE_BYTES) {
            std.log.warn("client {d} too slow; disconnecting", .{self.id});
            self.closeLocked();
            return;
        }
        const dup = a.dupe(u8, line) catch return;
        self.queue.append(a, dup) catch {
            a.free(dup);
            return;
        };
        self.queued_bytes += dup.len;
        self.cond.signal(self.io());
    }

    /// Installs (or replaces) the pending history replay. Called while the
    /// session's file lock is held, so no live frame for that session can be
    /// queued between capturing the path and recording its queue position.
    fn installReplay(self: *ClientConn, job: *ReplayJob) void {
        const a = self.server.allocator;
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        if (self.closed) {
            job.deinit(a);
            return;
        }
        if (self.replay) |old| old.deinit(a);
        job.queued_before = self.queue.items.len;
        self.replay = job;
        self.cond.signal(self.io());
    }

    fn isClosed(self: *ClientConn) bool {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        return self.closed;
    }

    /// Streams one history replay to the socket, batch by batch. The session
    /// file lock is held only while a batch is read, never while writing.
    /// Returns false when the connection must be closed.
    fn streamReplay(self: *ClientConn, job: *ReplayJob, w: *std.Io.Writer) bool {
        const a = self.server.allocator;
        if (!writeFrame(w, job.attached)) return false;
        w.flush() catch return false;
        var frames_out: std.ArrayList([]u8) = .empty;
        defer frames_out.deinit(a);
        while (true) {
            const more = job.session.replayBatch(&job.cursor, &frames_out, REPLAY_BATCH_BYTES) catch |err| {
                for (frames_out.items) |frame| a.free(frame);
                frames_out.clearRetainingCapacity();
                if (self.isClosed()) return true;
                return self.writeReplayError(w, job.session.id, @errorName(err));
            };
            var ok = true;
            for (frames_out.items) |frame| {
                if (ok) ok = writeFrame(w, frame);
                a.free(frame);
            }
            frames_out.clearRetainingCapacity();
            if (!ok) return false;
            w.flush() catch return false;
            if (!more) return true;
            if (self.isClosed()) return true;
        }
    }

    /// Reports a replay failure in stream, where the client can show it, instead
    /// of silently dropping the rest of the history.
    fn writeReplayError(self: *ClientConn, w: *std.Io.Writer, session_id: []const u8, name: []const u8) bool {
        const a = self.server.allocator;
        const message = std.fmt.allocPrint(a, "Replay failed: {s}", .{name}) catch return false;
        defer a.free(message);
        var o = frames.JsonObject.init(a) catch return false;
        defer o.deinit();
        o.str("message", message) catch return false;
        const json = o.finish() catch return false;
        defer a.free(json);
        const frame = frames.formatEnvelope(a, "error", session_id, 0, json) catch return false;
        defer a.free(frame);
        return writeFrame(w, frame);
    }

    fn closeLocked(self: *ClientConn) void {
        if (self.closed) return;
        self.closed = true;
        // Wakes the reader blocked in recv.
        self.stream.shutdown(self.io(), .both) catch {};
        self.cond.broadcast(self.io());
    }

    fn close(self: *ClientConn) void {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        self.closeLocked();
    }

    fn writerLoop(self: *ClientConn) void {
        const a = self.server.allocator;
        var write_buf: [16 * 1024]u8 = undefined;
        var sw = self.stream.writer(self.io(), &write_buf);
        var batch: std.ArrayList([]u8) = .empty;
        defer batch.deinit(a);
        while (true) {
            self.mutex.lockUncancelable(self.io());
            while (self.replay == null and self.queue.items.len == 0 and !self.closed) self.cond.waitUncancelable(self.io(), &self.mutex);
            if (self.closed) {
                self.mutex.unlock(self.io());
                break;
            }
            const replay = self.replay;
            self.replay = null;
            std.mem.swap(std.ArrayList([]u8), &batch, &self.queue);
            self.queued_bytes = 0;
            self.mutex.unlock(self.io());

            const ok = self.writeBatch(&sw.interface, batch.items, replay);
            if (replay) |job| job.deinit(a);
            for (batch.items) |line| a.free(line);
            batch.clearRetainingCapacity();
            if (!ok) {
                self.close();
                break;
            }
        }
        self.mutex.lockUncancelable(self.io());
        self.writer_running = false;
        self.cond.broadcast(self.io());
        self.mutex.unlock(self.io());
    }

    fn writeBatch(self: *ClientConn, w: *std.Io.Writer, batch: []const []u8, replay: ?*ReplayJob) bool {
        // Earlier live frames and replies belong before the new attached
        // marker. Only frames queued after its capture follow the replay.
        const boundary = if (replay) |job| job.queued_before else batch.len;
        for (batch[0..boundary]) |line| {
            if (!writeFrame(w, line)) return false;
        }
        if (replay) |job| {
            if (!self.streamReplay(job, w)) return false;
        }
        for (batch[boundary..]) |line| {
            if (!writeFrame(w, line)) return false;
        }
        w.flush() catch return false;
        return true;
    }

    fn deinit(self: *ClientConn) void {
        const a = self.server.allocator;
        self.consult.deinit(self.io(), a);
        // The writer has stopped (clientLoop waits for `writer_running`), so a
        // job here never ran and owns only its captured path set.
        if (self.replay) |job| job.deinit(a);
        for (self.queue.items) |l| a.free(l);
        self.queue.deinit(a);
        self.stream.close(self.io());
        a.destroy(self);
    }
};

pub const DaemonServer = struct {
    rt: *Runtime,
    allocator: Allocator,
    socket_path: []const u8,
    pid_path: []u8,
    server: ?std.Io.net.Server = null,
    listen_fd: std.atomic.Value(std.posix.fd_t) = .init(-1),
    stopping: std.atomic.Value(bool) = .init(false),
    /// Set once this process bound the socket (only then may it remove it).
    owns_socket: bool = false,

    clients_mutex: std.Io.Mutex = .init,
    clients: std.ArrayList(*ClientConn) = .empty,
    next_client_id: u64 = 1,

    pub fn init(allocator: Allocator, rt: *Runtime, socket_path: []const u8) !*DaemonServer {
        const self = try allocator.create(DaemonServer);
        errdefer allocator.destroy(self);
        self.* = .{
            .rt = rt,
            .allocator = allocator,
            .socket_path = socket_path,
            .pid_path = try std.fmt.allocPrint(allocator, "{s}.pid", .{socket_path}),
        };
        rt.publish_ctx = self;
        rt.publish_fn = publishHook;
        rt.publish_ws_fn = publishWorkspaceHook;
        return self;
    }

    /// Call after `rt.deinit()` (which joins every connection thread).
    pub fn deinit(self: *DaemonServer) void {
        const io = self.rt.io;
        if (self.server) |*srv| srv.deinit(io);
        if (self.owns_socket) {
            if (socketExists(io, self.socket_path) catch false)
                std.Io.Dir.cwd().deleteFile(io, self.socket_path) catch {};
            std.Io.Dir.cwd().deleteFile(io, self.pid_path) catch {};
        }
        self.clients.deinit(self.allocator);
        self.allocator.free(self.pid_path);
        self.allocator.destroy(self);
    }

    /// Async-signal-safe: flags shutdown and unblocks accept().
    pub fn requestStop(self: *DaemonServer) void {
        self.stopping.store(true, .release);
        const fd = self.listen_fd.load(.acquire);
        if (fd >= 0) _ = std.c.shutdown(fd, 2);
    }

    /// Disconnects every client (their threads then exit).
    pub fn closeAllClients(self: *DaemonServer) void {
        self.clients_mutex.lockUncancelable(self.rt.io);
        defer self.clients_mutex.unlock(self.rt.io);
        for (self.clients.items) |c| c.close();
    }

    // ------------------------------------------------------------- publish

    fn publishHook(ctx: ?*anyopaque, session_id: []const u8, frame: []const u8) void {
        const self: *DaemonServer = @ptrCast(@alignCast(ctx.?));
        self.clients_mutex.lockUncancelable(self.rt.io);
        defer self.clients_mutex.unlock(self.rt.io);
        for (self.clients.items) |c| {
            const s = c.attached orelse continue;
            if (std.mem.eql(u8, s.id, session_id)) c.enqueue(frame);
        }
    }

    fn publishWorkspaceHook(ctx: ?*anyopaque, workspace_path: []const u8, frame: []const u8) void {
        const self: *DaemonServer = @ptrCast(@alignCast(ctx.?));
        self.clients_mutex.lockUncancelable(self.rt.io);
        defer self.clients_mutex.unlock(self.rt.io);
        for (self.clients.items) |c| {
            if (std.mem.eql(u8, c.workspace.path, workspace_path)) c.enqueue(frame);
        }
    }

    fn broadcastAll(self: *DaemonServer, msg_type: []const u8, payload: []const u8) void {
        const frame = frames.formatEnvelope(self.allocator, msg_type, null, 0, payload) catch return;
        defer self.allocator.free(frame);
        self.clients_mutex.lockUncancelable(self.rt.io);
        defer self.clients_mutex.unlock(self.rt.io);
        for (self.clients.items) |c| c.enqueue(frame);
    }

    /// Direct reply to one client; seq 0 marks frames outside a session stream.
    fn reply(self: *DaemonServer, conn: *ClientConn, session_id: ?[]const u8, msg_type: []const u8, payload: []const u8) void {
        const frame = frames.formatEnvelope(self.allocator, msg_type, session_id, 0, payload) catch return;
        defer self.allocator.free(frame);
        conn.enqueue(frame);
    }

    fn replyError(self: *DaemonServer, conn: *ClientConn, session_id: ?[]const u8, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.allocator, fmt, args) catch return;
        defer self.allocator.free(msg);
        var o = frames.JsonObject.init(self.allocator) catch return;
        defer o.deinit();
        o.str("message", msg) catch return;
        const json = o.finish() catch return;
        defer self.allocator.free(json);
        self.reply(conn, session_id, "error", json);
    }

    // -------------------------------------------------------------- listen

    pub fn listenAndServe(self: *DaemonServer) !void {
        const io = self.rt.io;
        self.server = try listenSocket(io, self.socket_path);
        self.owns_socket = true;
        self.listen_fd.store(self.server.?.socket.handle, .release);
        chmodPath(self.allocator, self.socket_path, 0o600);
        self.writePidFile();

        const default_workspace = try self.rt.workspace(self.rt.paths.workspace);
        try long_tasks.restore(self.rt);
        try self.rt.tasks.spawn(long_tasks.drive, .{self.rt});
        while (!self.stopping.load(.acquire)) {
            var pfd = [_]std.posix.pollfd{.{
                .fd = self.server.?.socket.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const ready = std.posix.poll(&pfd, 100) catch 0;
            if (self.stopping.load(.acquire)) break;
            if (ready == 0) continue;

            const stream = self.server.?.accept(io) catch |err| {
                if (self.stopping.load(.acquire)) break;
                std.log.err("accept error: {s}", .{@errorName(err)});
                continue;
            };
            const conn = self.allocator.create(ClientConn) catch {
                stream.close(io);
                continue;
            };
            self.clients_mutex.lockUncancelable(io);
            conn.* = .{ .workspace = default_workspace, .server = self, .id = self.next_client_id, .stream = stream, .writer_running = true };
            self.next_client_id += 1;
            const added = if (self.clients.append(self.allocator, conn)) true else |_| false;
            self.clients_mutex.unlock(io);
            if (!added) {
                conn.deinit();
                continue;
            }
            self.rt.tasks.spawn(clientLoop, .{ self, conn }) catch {
                self.removeClient(conn);
                conn.deinit();
            };
        }
    }

    fn writePidFile(self: *DaemonServer) void {
        var pbuf: [32]u8 = undefined;
        const pid_str = std.fmt.bufPrint(&pbuf, "{d}\n", .{std.c.getpid()}) catch return;
        @import("../session/store.zig").atomicWriteFile(self.allocator, self.rt.io, self.pid_path, pid_str, .fromMode(0o600)) catch {};
    }

    fn removeClient(self: *DaemonServer, conn: *ClientConn) void {
        self.clients_mutex.lockUncancelable(self.rt.io);
        defer self.clients_mutex.unlock(self.rt.io);
        for (self.clients.items, 0..) |c, idx| {
            if (c == conn) {
                _ = self.clients.swapRemove(idx);
                break;
            }
        }
    }

    fn clientLoop(self: *DaemonServer, conn: *ClientConn) void {
        const io = self.rt.io;
        if (self.rt.tasks.spawn(ClientConn.writerLoop, .{conn})) {} else |_| {
            conn.mutex.lockUncancelable(io);
            conn.writer_running = false;
            conn.mutex.unlock(io);
            conn.close();
        }
        defer {
            conn.close();
            conn.mutex.lockUncancelable(io);
            while (conn.writer_running) conn.cond.waitUncancelable(io, &conn.mutex);
            conn.mutex.unlock(io);
            self.removeClient(conn);
            conn.deinit();
        }

        var read_buf: [16 * 1024]u8 = undefined;
        var sr = conn.stream.reader(io, &read_buf);
        var line_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer line_buf.deinit();
        while (!self.stopping.load(.acquire)) {
            line_buf.clearRetainingCapacity();
            const eof = blk: {
                _ = sr.interface.streamDelimiter(&line_buf.writer, '\n') catch break :blk true;
                sr.interface.toss(1);
                break :blk false;
            };
            const trimmed = std.mem.trim(u8, line_buf.written(), " \r\t");
            if (trimmed.len > 0) self.handleClientFrame(conn, trimmed);
            if (eof) break;
        }
    }

    // ------------------------------------------------------------ commands

    fn attachedSession(self: *DaemonServer, conn: *ClientConn) ?*Session {
        self.clients_mutex.lockUncancelable(self.rt.io);
        defer self.clients_mutex.unlock(self.rt.io);
        return conn.attached;
    }

    /// Session a command applies to: the connection's, else "latest".
    fn targetSession(self: *DaemonServer, conn: *ClientConn) ?*Session {
        if (self.attachedSession(conn)) |s| return s;
        const s = self.rt.sessions.latest(conn.workspace) catch return null;
        self.attach(conn, s);
        return s;
    }

    fn handleClientFrame(self: *DaemonServer, conn: *ClientConn, raw_json: []const u8) void {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw_json, .{}) catch {
            self.replyError(conn, null, "Invalid JSON command", .{});
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        const cmd = frames.getStringField(obj, "type") orelse return;
        const payload = frames.getObjectField(obj, "payload") orelse obj;
        self.dispatch(conn, cmd, payload) catch |err| {
            self.replyError(conn, null, "{s} failed: {s}", .{ cmd, @errorName(err) });
        };
    }

    const ModelResult = struct {
        request_id: []const u8,
        models: []const []const u8 = &.{},
        reasoning_levels: models.LevelsByModel = .{},
        @"error": ?[]const u8 = null,
    };

    fn replyModels(self: *DaemonServer, client_id: u64, result: ModelResult) void {
        const json = std.json.Stringify.valueAlloc(self.allocator, result, .{ .emit_null_optional_fields = false }) catch return;
        defer self.allocator.free(json);
        self.clients_mutex.lockUncancelable(self.rt.io);
        defer self.clients_mutex.unlock(self.rt.io);
        for (self.clients.items) |client| {
            if (client.id == client_id) return self.reply(client, null, "config.models.result", json);
        }
    }

    fn startModelLookup(self: *DaemonServer, client_id: u64, request_id: []const u8, payload: std.json.ObjectMap) !void {
        var snap = try self.rt.llmSnapshot();
        defer snap.deinit(self.rt.allocator);
        const provider = (try Runtime.parseProvider(payload)) orelse snap.provider;
        const config = snap.forProvider(provider, self.rt.environ_map);
        const endpoint = models.Endpoint.select(config, frames.getStringField(payload, "base_url"), frames.getStringField(payload, "api_key"));
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const owned_endpoint: models.Endpoint = .{ .provider = endpoint.provider, .base_url = try a.dupe(u8, endpoint.base_url), .api_key = try a.dupe(u8, endpoint.api_key) };
        const owned_id = try a.dupe(u8, request_id);
        try self.rt.tasks.spawn(modelLookup, .{ self, client_id, owned_id, owned_endpoint, arena });
    }

    fn modelLookup(self: *DaemonServer, client_id: u64, request_id: []const u8, endpoint: models.Endpoint, owned_arena: std.heap.ArenaAllocator) void {
        var arena = owned_arena;
        defer arena.deinit();
        const catalog = models.list(arena.allocator(), self.rt.io, endpoint) catch |err| {
            return self.replyModels(client_id, .{ .request_id = request_id, .@"error" = models.message(err) });
        };
        self.replyModels(client_id, .{ .request_id = request_id, .models = catalog.ids, .reasoning_levels = catalog.levels });
    }

    fn dispatch(self: *DaemonServer, conn: *ClientConn, cmd: []const u8, p: std.json.ObjectMap) !void {
        const eql = std.mem.eql;
        const rt = self.rt;

        // A stdio client reaching EOF can drain earlier synchronous replies
        // without waiting for a running turn or resolving interactive requests.
        if (eql(u8, cmd, "rpc.flush")) {
            const id = frames.getStringField(p, "request_id") orelse return error.MissingRequestId;
            const json = try std.json.Stringify.valueAlloc(self.allocator, .{ .request_id = id }, .{});
            defer self.allocator.free(json);
            return self.reply(conn, null, "rpc.flushed", json);
        }
        if (eql(u8, cmd, "workspace.select")) {
            if (self.attachedSession(conn) != null) return error.AlreadyAttached;
            const path = frames.getStringField(p, "path") orelse return error.MissingPath;
            if (!std.fs.path.isAbsolute(path)) return error.InvalidWorkspace;
            var dir = try std.Io.Dir.cwd().openDir(rt.io, path, .{});
            dir.close(rt.io);
            const ws = try rt.workspace(path);
            // publishWorkspaceHook reads `workspace` from other threads.
            self.clients_mutex.lockUncancelable(rt.io);
            conn.workspace = ws;
            self.clients_mutex.unlock(rt.io);
            return self.reply(conn, null, "workspace.selected", "{\"session_trace\":true,\"long_tasks_result\":true}");
        }
        if (eql(u8, cmd, "session.create")) {
            const title = frames.getStringField(p, "title") orelse "New PTC Session";
            const mode = if (self.attachedSession(conn)) |cur| cur.policy().getMode() else .ask;
            const s = rt.sessions.createRoot(conn.workspace, frames.getStringField(p, "session_id"), title, mode, frames.getBoolField(p, "factory_cli") orelse false) catch |err| switch (err) {
                error.InvalidSessionId => return self.replyError(conn, null, "Invalid session id (use letters, digits, '-' or '_')", .{}),
                error.SessionExists => return self.replyError(conn, null, "Session already exists", .{}),
                else => return err,
            };
            return self.attach(conn, s);
        }
        if (eql(u8, cmd, "session.attach")) {
            const req = frames.getStringField(p, "session_id") orelse "latest";
            const s = if (eql(u8, req, "latest")) try rt.sessions.latest(conn.workspace) else rt.sessions.get(req) orelse
                return self.replyError(conn, null, "Unknown session: {s}", .{req});
            return self.attach(conn, s);
        }
        if (eql(u8, cmd, "session.trace")) {
            const id = frames.getStringField(p, "session_id") orelse return error.MissingSessionId;
            const too_large = "Session trace exceeds the 64 MiB reply limit.";
            const json = rt.sessions.traceJson(conn.workspace, id, MAX_QUEUE_BYTES) catch |err| switch (err) {
                error.TraceTooLarge => return self.replyError(conn, id, too_large, .{}),
                error.UnknownSession => return self.replyError(conn, null, "Unknown session: {s}", .{id}),
                else => return err,
            };
            defer self.allocator.free(json);
            const frame = try frames.formatEnvelope(self.allocator, "session.trace_result", id, 0, json);
            defer self.allocator.free(frame);
            if (frame.len > MAX_QUEUE_BYTES) return self.replyError(conn, id, too_large, .{});
            return conn.enqueue(frame);
        }
        if (eql(u8, cmd, "session.list")) {
            const scope: SessionManager.ListScope = if (eql(u8, frames.getStringField(p, "scope") orelse "", "all")) .all else .workspace;
            const json = if (eql(u8, frames.getStringField(p, "view") orelse "", "manager"))
                try rt.sessions.managementJson(conn.workspace)
            else
                try rt.sessions.listJson(conn.workspace, self.attachedSession(conn), frames.getStringField(p, "query") orelse "", scope);
            defer self.allocator.free(json);
            return self.reply(conn, null, "session.list_result", json);
        }
        if (eql(u8, cmd, "config.models.list")) {
            const request_id = frames.getStringField(p, "request_id") orelse "";
            self.startModelLookup(conn.id, request_id, p) catch |err| {
                self.replyModels(conn.id, .{ .request_id = request_id, .@"error" = if (err == error.InvalidProvider) "Invalid model provider." else "Could not start model lookup." });
            };
            return;
        }
        if (eql(u8, cmd, "config.get")) {
            const json = try rt.configSnapshotJson();
            defer self.allocator.free(json);
            return self.reply(conn, null, "config.snapshot", json);
        }
        if (eql(u8, cmd, "config.set")) {
            const effort = try Runtime.parseReasoningEffort(p);
            for ([_][]const u8{ "base_url", "api_key", "model", "subagent_model" }) |field| {
                if (p.get(field)) |value| {
                    if (value != .string) return self.replyError(conn, null, "{s} must be a string", .{field});
                }
            }
            try rt.updateProviderConfig(
                frames.getStringField(p, "base_url"),
                frames.getStringField(p, "api_key"),
                frames.getStringField(p, "model"),
                frames.getStringField(p, "subagent_model"),
                effort,
                try Runtime.parseTier(p),
                try Runtime.parseProvider(p),
            );
            const json = try rt.configSnapshotJson();
            defer self.allocator.free(json);
            return self.broadcastAll("config.snapshot", json);
        }

        // Everything below acts on the connection's session.
        if (long_tasks.handles(cmd)) {
            const session = self.targetSession(conn);
            const id = frames.getStringField(p, "request_id");
            self.handleTaskRequest(conn, session, cmd, p, id) catch |err| {
                const sid = if (session) |s| s.id else null;
                if (id) |request_id| {
                    const message = try std.fmt.allocPrint(self.allocator, "{s}: {s}", .{ cmd, @errorName(err) });
                    defer self.allocator.free(message);
                    const json = try std.json.Stringify.valueAlloc(self.allocator, .{ .request_id = request_id, .@"error" = message }, .{});
                    defer self.allocator.free(json);
                    return self.reply(conn, sid, "long_tasks.result", json);
                }
                self.replyError(conn, sid, "{s}: {s}", .{ cmd, @errorName(err) });
            };
            return;
        }
        if (eql(u8, cmd, "session.rename") and p.contains("session_id")) {
            const id = frames.getStringField(p, "session_id") orelse return error.MissingSessionId;
            const target = rt.sessions.get(id) orelse return error.UnknownSession;
            if (target.parent != null or target.workspace != conn.workspace) return error.UnknownSession;
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const title = try @import("../session/actions.zig").rename(target, p);
            self.emitSnapshot(target);
            const payload = try std.json.Stringify.valueAlloc(arena.allocator(), .{ .session_id = id, .title = title }, .{});
            self.reply(conn, null, "session.renamed", payload);
            return;
        }
        const s = self.targetSession(conn) orelse return error.NoSession;

        const session_actions = @import("../session/actions.zig");
        if (session_actions.parse(cmd)) |action| {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            switch (try session_actions.run(arena.allocator(), s, action, p)) {
                .attach => |copy| {
                    self.attach(conn, copy);
                    const note = try std.fmt.allocPrint(arena.allocator(), "Opened an independent session with a fresh Python kernel in the same workspace. Return with /resume {s}.", .{s.id});
                    const payload = try std.json.Stringify.valueAlloc(arena.allocator(), .{ .text = note }, .{});
                    self.reply(conn, copy.id, "system.notice", payload);
                },
                .reply => |r| {
                    if (action == .rename) self.emitSnapshot(s);
                    self.reply(conn, s.id, r.event, r.payload);
                },
            }
            return;
        }

        if (eql(u8, cmd, "rlm.depth")) {
            if (p.contains("depth")) {
                try s.setMaxDepth(frames.getIntField(p, "depth") orelse return error.ExpectedDepth);
            }
            const json = try std.json.Stringify.valueAlloc(self.allocator, .{ .depth = s.maxDepth() }, .{});
            defer self.allocator.free(json);
            return self.reply(conn, s.id, "rlm.depth_result", json);
        }
        const steering = @import("../agent/steering.zig");
        if (eql(u8, cmd, "prompt.queue") or eql(u8, cmd, "prompt.steer")) {
            const text = frames.getStringField(p, "text") orelse return error.MissingText;
            const delivery = try steering.receive(s, text, eql(u8, cmd, "prompt.steer"));
            const json = try std.json.Stringify.valueAlloc(self.allocator, .{ .delivery = @tagName(delivery) }, .{});
            defer self.allocator.free(json);
            return self.reply(conn, s.id, "prompt.received", json);
        }
        if (eql(u8, cmd, "prompt.stop")) {
            const json = try std.json.Stringify.valueAlloc(self.allocator, try steering.stop(s), .{});
            defer self.allocator.free(json);
            return self.reply(conn, s.id, "prompt.stopped", json);
        }
        if (eql(u8, cmd, "prompt.submit")) {
            const text = frames.getStringField(p, "text") orelse return error.MissingText;
            const trimmed = std.mem.trim(u8, text, " \r\n\t");
            const direct_python = !(frames.getBoolField(p, "literal") orelse false) and trimmed.len > 1 and trimmed[0] == '!' and p.get("images") == null;
            if (!s.tryBeginPrompt(!direct_python)) return self.replyError(conn, s.id, "A turn is already running in this session; wait or interrupt (Esc).", .{});
            errdefer s.end();
            const images = p.get("images");
            const image_item = if (images) |v| try loop.imageMessageItem(self.allocator, text, v) else null;
            errdefer if (image_item) |item| self.allocator.free(item);
            const owned = if (images) |v|
                try std.fmt.allocPrint(self.allocator, "[Images: {d}] {s}", .{ v.array.items.len, text })
            else
                try self.allocator.dupe(u8, text);
            errdefer self.allocator.free(owned);
            try rt.tasks.spawn(loop.runTurnThread, .{ s, owned, image_item, frames.getBoolField(p, "literal") orelse false });
            return self.reply(conn, s.id, "turn.accepted", "{}");
        }
        if (eql(u8, cmd, "shell.exec")) {
            const command = frames.getStringField(p, "command") orelse return error.MissingCommand;
            if (!s.tryBegin()) return self.replyError(conn, s.id, "A turn is already running in this session; wait or interrupt (Esc).", .{});
            const owned = self.allocator.dupe(u8, command) catch |err| {
                s.end();
                return err;
            };
            rt.tasks.spawn(loop.runShellThread, .{ s, owned }) catch |err| {
                self.allocator.free(owned);
                s.end();
                return err;
            };
            return self.reply(conn, s.id, "turn.accepted", "{}");
        }
        if (eql(u8, cmd, "stream.interrupt")) return long_tasks.interrupt(s);
        if (eql(u8, cmd, "approval.resolve")) {
            const call_id = frames.getStringField(p, "call_id") orelse return error.MissingCallId;
            const dec = frames.ApprovalDecision.fromString(frames.getStringField(p, "decision") orelse "") orelse return error.InvalidDecision;
            if (!s.resolveApproval(call_id, dec, frames.getStringField(p, "feedback")))
                self.replyError(conn, s.id, "No pending approval {s}", .{call_id});
            return;
        }
        if (eql(u8, cmd, "mode.set")) {
            const mode = frames.PermissionMode.fromString(frames.getStringField(p, "mode") orelse "") orelse return error.InvalidMode;
            const root = s.root();
            root.setMode(mode);
            root.emitMessage("mode.changed", "mode", mode.toString(), true);
            return;
        }
        if (eql(u8, cmd, "turn.list")) {
            const json = try rewind.turnsJson(s.root());
            defer self.allocator.free(json);
            return self.reply(conn, s.id, "turn.list_result", json);
        }
        if (eql(u8, cmd, "session.undo") or eql(u8, cmd, "session.redo")) {
            const root = s.root();
            const turn_id: ?u64 = if (eql(u8, cmd, "session.undo") and p.contains("turn_id")) target_id: {
                const id = frames.getIntField(p, "turn_id") orelse
                    return self.replyError(conn, s.id, "turn_id must be a positive integer", .{});
                if (id <= 0) return self.replyError(conn, s.id, "turn_id must be a positive integer", .{});
                const target: u64 = @intCast(id);
                root.file_mutex.lockUncancelable(rt.io);
                const found = root.journal.turnOnPath(target) != null;
                root.file_mutex.unlock(rt.io);
                if (!found) return self.replyError(conn, s.id, "Turn {d} is not on the active path", .{target});
                break :target_id target;
            } else null;
            if (rt.scheduler.hasActive(root)) {
                if (!(frames.getBoolField(p, "kill_bg") orelse false))
                    return self.replyError(conn, s.id, "Background tasks are still running; stop them first (or retry with kill_bg).", .{});
                rt.scheduler.killTree(root);
            }
            if (!root.tryBegin()) return self.replyError(conn, s.id, "Cannot undo or redo while a turn is running; interrupt first.", .{});
            if (eql(u8, cmd, "session.redo")) {
                rt.tasks.spawn(rewind.redoThread, .{root}) catch |err| {
                    root.end();
                    return err;
                };
                return;
            }
            const restore_files = frames.getBoolField(p, "restore_files") orelse true;
            const include_unattributed = frames.getBoolField(p, "include_unattributed") orelse false;
            rt.tasks.spawn(rewind.undoThread, .{ root, turn_id, restore_files, include_unattributed }) catch |err| {
                root.end();
                return err;
            };
            return;
        }
        if (eql(u8, cmd, "vars.request")) {
            const json = try s.kernel.inspectVars();
            defer self.allocator.free(json);
            return self.reply(conn, s.id, "vars.snapshot", json);
        }
        if (eql(u8, cmd, "bg.list")) {
            const json = try rt.scheduler.tasksJson(s.root());
            defer self.allocator.free(json);
            return self.reply(conn, s.id, "bg.task_update", json);
        }
        if (eql(u8, cmd, "bg.kill")) {
            const id = frames.getStringField(p, "task_id") orelse return error.MissingTaskId;
            if (!rt.scheduler.killTask(s.root(), id)) self.replyError(conn, s.id, "No running task {s}", .{id});
            return;
        }
        if (eql(u8, cmd, "compact.run")) {
            if (!s.tryBegin()) return self.replyError(conn, s.id, "Cannot compact while a turn is running.", .{});
            errdefer s.end();
            const focus = try self.allocator.dupe(u8, frames.getStringField(p, "focus") orelse "");
            errdefer self.allocator.free(focus);
            try rt.tasks.spawn(loop.compactThread, .{ s, focus });
            return;
        }
        if (eql(u8, cmd, "session.paths")) {
            const json = try std.json.Stringify.valueAlloc(self.allocator, .{ .journal = s.journal.path, .artifacts = s.artifact_dir }, .{});
            defer self.allocator.free(json);
            return self.reply(conn, s.id, "session.paths_result", json);
        }
        if (eql(u8, cmd, "session.inspect")) return self.sendSnapshot(conn, s);
        if (eql(u8, cmd, "prompt.inspect")) {
            if (try s.frozenInstructionsDup()) |frozen| {
                defer self.allocator.free(frozen);
                const json = try std.json.Stringify.valueAlloc(self.allocator, .{ .text = frozen }, .{});
                defer self.allocator.free(json);
                return self.reply(conn, s.id, "prompt.instructions", json);
            }
            var result = try loop.instructions(s);
            defer result.deinit(self.allocator);
            const json = try std.json.Stringify.valueAlloc(self.allocator, .{ .text = result.text }, .{});
            defer self.allocator.free(json);
            return self.reply(conn, s.id, "prompt.instructions", json);
        }
        if (eql(u8, cmd, "consult.ask")) {
            const text = frames.getStringField(p, "text") orelse "";
            conn.consult.ask(s, text, conn, replyConsult) catch |err| replyConsult(conn, s.id, "consult.error", switch (err) {
                error.EmptyQuestion => "Provide a side question.",
                error.ConsultationAlreadyRunning => "A side question is running. Wait for it or use /btw cancel.",
                else => @errorName(err),
            });
            return;
        }
        if (eql(u8, cmd, "consult.clear")) {
            conn.consult.clear(rt.io, self.allocator);
            return replyConsult(conn, s.id, "consult.cleared", "Side conversation cleared.");
        }
        if (eql(u8, cmd, "consult.cancel")) {
            if (conn.consult.cancel(rt.io)) return replyConsult(conn, s.id, "consult.cancelled", "Side question cancelled.");
            return replyConsult(conn, s.id, "consult.error", "No side question is running.");
        }
        if (eql(u8, cmd, "review.run")) {
            const input = frames.getStringField(p, "text") orelse return error.MissingText;
            if (!s.tryBegin()) return self.replyError(conn, s.id, "A turn is already running.", .{});
            errdefer s.end();
            const owned = try self.allocator.dupe(u8, input);
            errdefer self.allocator.free(owned);
            try rt.tasks.spawn(loop.reviewThread, .{ s, owned });
            return;
        }
        if (eql(u8, cmd, "refine.run")) {
            if (!s.tryBegin()) return self.replyError(conn, s.id, "Cannot refine while a turn is running.", .{});
            rt.tasks.spawn(loop.refineThread, .{s}) catch |err| {
                s.end();
                return err;
            };
            return;
        }
        if (eql(u8, cmd, "refine.history") or eql(u8, cmd, "refine.rollback")) {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const revisions = @import("../harness/revisions.zig");
            if (eql(u8, cmd, "refine.rollback")) {
                const target = try revisions.rollback(a, s, frames.getStringField(p, "id") orelse return error.MissingRevisionId);
                const state = try self.buildSkillsStateJson(s, target);
                defer self.allocator.free(state);
                rt.publishWorkspace(s.workspace.path, "skills.state", state);
                self.emitSnapshot(s);
            }
            return self.reply(conn, s.id, "refine.revisions", try revisions.list(a, s));
        }
        if (eql(u8, cmd, "refine.apply")) {
            const id = frames.getStringField(p, "id") orelse return error.MissingProposalId;
            var prop = s.takeProposal(id) orelse return self.replyError(conn, s.id, "Unknown or already applied proposal {s}", .{id});
            defer prop.deinit(self.allocator);
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            try @import("../harness/revisions.zig").apply(arena.allocator(), s, &prop);
            const json = try self.buildSkillsStateJson(s, prop.target);
            defer self.allocator.free(json);
            rt.publishWorkspace(s.workspace.path, "skills.state", json);
            self.emitSnapshot(s);
            return;
        }
        if (eql(u8, cmd, "skills.list")) {
            const json = try self.buildSkillsStateJson(s, null);
            defer self.allocator.free(json);
            return self.reply(conn, s.id, "skills.state", json);
        }
        if (eql(u8, cmd, "skills.set_visibility")) {
            const name = frames.getStringField(p, "name") orelse return error.MissingSkillName;
            if (name.len == 0) return error.InvalidSkillName;
            const vis_str = frames.getStringField(p, "visibility") orelse return error.MissingVisibility;
            const vis = skills_mod.Visibility.fromString(vis_str) orelse return error.InvalidVisibility;
            const scope_str = frames.getStringField(p, "scope") orelse "session";
            if (eql(u8, scope_str, "session")) {
                try s.setSkillVisibility(name, vis);
                const json = try self.buildSkillsStateJson(s, null);
                defer self.allocator.free(json);
                s.emit("skills.state", json, false);
                self.emitSnapshot(s);
                return;
            }
            const cfg_scope: SkillConfigScope = if (eql(u8, scope_str, "project"))
                .project
            else if (eql(u8, scope_str, "user"))
                .user
            else
                return error.InvalidScope;
            try rt.setSkillVisibilityConfig(cfg_scope, s.workspace.path, name, vis.toString());
            const json = try self.buildSkillsStateJson(s, null);
            defer self.allocator.free(json);
            rt.publishWorkspace(s.workspace.path, "skills.state", json);
            self.emitSnapshot(s);
            return;
        }
        if (eql(u8, cmd, "skill.invoke")) {
            const name = frames.getStringField(p, "name") orelse return error.MissingSkillName;
            if (name.len == 0) return error.InvalidSkillName;
            const args = frames.getStringField(p, "args") orelse "";
            if (!s.tryBegin()) return self.replyError(conn, s.id, "A turn is already running in this session; wait or interrupt (Esc).", .{});
            const payload = self.allocator.create(loop.SkillInvokePayload) catch |err| {
                s.end();
                return err;
            };
            const name_dup = self.allocator.dupe(u8, name) catch |err| {
                self.allocator.destroy(payload);
                s.end();
                return err;
            };
            const args_dup = self.allocator.dupe(u8, args) catch |err| {
                self.allocator.free(name_dup);
                self.allocator.destroy(payload);
                s.end();
                return err;
            };
            payload.* = .{ .name = name_dup, .args = args_dup };
            rt.tasks.spawn(loop.runSkillThread, .{ s, payload }) catch |err| {
                payload.deinit(self.allocator);
                self.allocator.destroy(payload);
                s.end();
                return err;
            };
            return self.reply(conn, s.id, "turn.accepted", "{}");
        }
        if (eql(u8, cmd, "mcp.list")) {
            const json = try s.workspace.mcp.stateJson(self.allocator);
            defer self.allocator.free(json);
            return self.reply(conn, s.id, "mcp.state", json);
        }
        if (eql(u8, cmd, "mcp.set_enabled")) {
            const server = frames.getStringField(p, "server") orelse return error.MissingServer;
            const enabled = frames.getBoolField(p, "enabled") orelse return error.MissingEnabled;
            const src = try s.workspace.mcp.setEnabled(server, enabled);
            const cfg_src: McpConfigSource = if (src == .user) .user else .project;
            try rt.setMcpServerEnabledConfig(cfg_src, s.workspace.path, server, enabled);
            self.emitSnapshot(s);
            return;
        }
        if (eql(u8, cmd, "mcp.reconnect")) {
            const server = frames.getStringField(p, "server") orelse return error.MissingServer;
            try s.workspace.mcp.reconnect(server);
            return;
        }
        if (eql(u8, cmd, "mcp.trust")) {
            const server = frames.getStringField(p, "server") orelse return error.MissingServer;
            const dec = frames.getStringField(p, "decision") orelse return error.MissingDecision;
            const allow = if (eql(u8, dec, "allow")) true else if (eql(u8, dec, "reject")) false else return error.InvalidDecision;
            if (try s.workspace.mcp.resolveTrust(server, allow)) |*details| {
                var d = details.*;
                defer d.deinit(self.allocator);
                try rt.saveMcpTrust(s.workspace.path, server, d.command, d.args, d.url);
                s.workspace.mcp.connectTrusted(server);
            }
            self.emitSnapshot(s);
            return;
        }
        if (eql(u8, cmd, "hooks.list")) {
            const json = try hooks_mod.stateJson(self.allocator, rt.io, s.workspace.path, rt.paths.home_dir, rt.claude_home);
            defer self.allocator.free(json);
            return self.reply(conn, s.id, "hooks.state", json);
        }
        if (eql(u8, cmd, "plugins.list")) {
            const json = try plugins_mod.stateJson(self.allocator, rt.io, s.workspace.path, rt.paths.home_dir);
            defer self.allocator.free(json);
            return self.reply(conn, s.id, "plugins.state", json);
        }
        if (eql(u8, cmd, "plugins.set_enabled")) {
            const name = frames.getStringField(p, "name") orelse return error.MissingPluginName;
            if (name.len == 0) return error.InvalidPluginName;
            const enabled = frames.getBoolField(p, "enabled") orelse return error.MissingEnabled;
            const scope_opt: ?plugins_mod.Scope = if (frames.getStringField(p, "scope")) |sc|
                (plugins_mod.Scope.fromString(sc) orelse return error.InvalidScope)
            else
                null;
            _ = plugins_mod.setEnabled(self.allocator, rt.io, s.workspace.path, rt.paths.home_dir, name, scope_opt, enabled) catch |err| switch (err) {
                error.PluginNotFound => return self.replyError(conn, s.id, "Plugin '{s}' is not installed.", .{name}),
                else => return err,
            };
            s.workspace.mcp.reload() catch {};
            const sk_json = try self.buildSkillsStateJson(s, null);
            defer self.allocator.free(sk_json);
            rt.publishWorkspace(s.workspace.path, "skills.state", sk_json);
            self.emitSnapshot(s);
            const plug_json = try plugins_mod.stateJson(self.allocator, rt.io, s.workspace.path, rt.paths.home_dir);
            defer self.allocator.free(plug_json);
            return self.reply(conn, s.id, "plugins.state", plug_json);
        }
        if (eql(u8, cmd, "workspace.reload")) {
            s.workspace.mcp.reload() catch {};
            const sk_json = try self.buildSkillsStateJson(s, null);
            defer self.allocator.free(sk_json);
            rt.publishWorkspace(s.workspace.path, "skills.state", sk_json);
            self.emitSnapshot(s);
            return self.reply(conn, s.id, "workspace.reloaded", "{\"ok\":true}");
        }
        return self.replyError(conn, s.id, "Unknown command: {s}", .{cmd});
    }

    /// Subscribes `conn` to `s` and replays its history. Subscribing and
    /// replaying happen under the session's event lock, so the client sees
    /// every event exactly once and in seq order.
    fn replyConsult(ctx: *anyopaque, sid: []const u8, kind: []const u8, text: []const u8) void {
        const conn: *ClientConn = @ptrCast(@alignCast(ctx));
        const server = conn.server;
        const json = std.json.Stringify.valueAlloc(server.allocator, .{ .text = text }, .{}) catch return;
        defer server.allocator.free(json);
        server.reply(conn, sid, kind, json);
    }

    /// Hands the session history to the connection writer as one ordered job.
    /// Must be called with `s.file_mutex` held: every event published after
    /// this point is queued behind the job, so replay and live frames never
    /// interleave, and no frame is lost or delivered twice.
    fn enqueueReplay(self: *DaemonServer, conn: *ClientConn, s: *Session) void {
        const a = self.allocator;
        const attached = blk: {
            var o = frames.JsonObject.init(a) catch return;
            defer o.deinit();
            o.str("session_id", s.id) catch return;
            const json = o.finish() catch return;
            defer a.free(json);
            break :blk frames.formatEnvelope(a, "session.attached", s.id, 0, json) catch return;
        };
        const cursor = s.beginReplayLocked() catch |err| {
            conn.enqueue(attached);
            a.free(attached);
            self.replyError(conn, s.id, "Replay failed: {s}", .{@errorName(err)});
            return;
        };
        const job = a.create(ReplayJob) catch {
            var lost = cursor;
            lost.deinit(a);
            conn.enqueue(attached);
            a.free(attached);
            self.replyError(conn, s.id, "Replay failed: {s}", .{@errorName(error.OutOfMemory)});
            return;
        };
        job.* = .{ .session = s, .cursor = cursor, .attached = attached };
        conn.installReplay(job);
    }

    fn attach(self: *DaemonServer, conn: *ClientConn, s: *Session) void {
        if (self.attachedSession(conn) != s) conn.consult.clear(self.rt.io, self.allocator);
        const io = self.rt.io;
        {
            s.file_mutex.lockUncancelable(io);
            defer s.file_mutex.unlock(io);
            self.clients_mutex.lockUncancelable(io);
            conn.attached = s;
            conn.workspace = s.workspace;
            self.clients_mutex.unlock(io);

            self.enqueueReplay(conn, s);
        }
        self.sendSnapshot(conn, s);
        self.handleTaskRequest(conn, s, "long_tasks.get", .empty, null) catch |err|
            self.replyError(conn, s.id, "Cannot read long tasks: {s}", .{@errorName(err)});
        s.forEachPendingApproval(ReplyCtx{ .server = self, .conn = conn, .sid = s.id }, ReplyCtx.approval);
        if (self.buildSkillsStateJson(s, null)) |j| {
            defer self.allocator.free(j);
            self.reply(conn, s.id, "skills.state", j);
        } else |err| {
            std.log.warn("cannot read skills state for {s}: {s}", .{ s.id, @errorName(err) });
            self.replyError(conn, s.id, "Cannot read skills: {s}", .{@errorName(err)});
        }
        if (s.workspace.mcp.stateJson(self.allocator)) |j| {
            defer self.allocator.free(j);
            self.reply(conn, s.id, "mcp.state", j);
        } else |err| {
            std.log.warn("cannot read MCP state for {s}: {s}", .{ s.id, @errorName(err) });
            self.replyError(conn, s.id, "Cannot read MCP state: {s}", .{@errorName(err)});
        }
        s.workspace.mcp.forEachPendingTrust(ReplyCtx{ .server = self, .conn = conn, .sid = s.id }, ReplyCtx.mcpTrust);
        self.rt.scheduler.sendTree(s.root(), ReplyCtx{ .server = self, .conn = conn, .sid = s.id }, ReplyCtx.tree) catch |err|
            self.replyError(conn, s.id, "Cannot read subagent history: {s}", .{@errorName(err)});
        if (self.rt.scheduler.tasksJson(s.root())) |j| {
            defer self.allocator.free(j);
            self.reply(conn, s.id, "bg.task_update", j);
        } else |err| {
            std.log.warn("cannot read background tasks for {s}: {s}", .{ s.id, @errorName(err) });
            self.replyError(conn, s.id, "Cannot read background tasks: {s}", .{@errorName(err)});
        }
    }

    fn handleTaskRequest(self: *DaemonServer, conn: *ClientConn, session: ?*Session, cmd: []const u8, p: std.json.ObjectMap, id: ?[]const u8) !void {
        const s = session orelse return error.NoSession;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        s.long_tasks.mutex.lockUncancelable(s.rt.io);
        defer s.long_tasks.mutex.unlock(s.rt.io);
        const state = try long_tasks.commandLocked(s, a, cmd, p);
        if (id) |request_id| {
            const json = try std.json.Stringify.valueAlloc(a, .{ .request_id = request_id, .state = state }, .{});
            self.reply(conn, s.id, "long_tasks.result", json);
        } else if (std.mem.eql(u8, cmd, "long_tasks.get")) {
            self.reply(conn, s.id, "long_tasks.state", try std.json.Stringify.valueAlloc(a, state, .{}));
        }
    }

    const ReplyCtx = struct {
        server: *DaemonServer,
        conn: *ClientConn,
        sid: []const u8,
        fn tree(c: ReplyCtx, json: []const u8) void {
            c.server.reply(c.conn, c.sid, "rlm.tree_update", json);
        }
        fn approval(c: ReplyCtx, json: []const u8) void {
            c.server.reply(c.conn, c.sid, "approval.request", json);
        }
        fn mcpTrust(c: ReplyCtx, json: []const u8) void {
            c.server.reply(c.conn, c.sid, "mcp.trust_request", json);
        }
    };

    fn sendSnapshot(self: *DaemonServer, conn: *ClientConn, s: *Session) void {
        const json = s.snapshotJson() catch |err| {
            std.log.warn("cannot build session snapshot for {s}: {s}", .{ s.id, @errorName(err) });
            self.replyError(conn, s.id, "Cannot build session snapshot: {s}", .{@errorName(err)});
            return;
        };
        defer self.allocator.free(json);
        self.reply(conn, s.id, "session.snapshot", json);
    }

    fn emitSnapshot(self: *DaemonServer, s: *Session) void {
        const json = s.snapshotJson() catch |err| {
            std.log.warn("cannot emit session snapshot for {s}: {s}", .{ s.id, @errorName(err) });
            return;
        };
        defer self.allocator.free(json);
        s.emit("session.snapshot", json, false);
    }

    fn buildSkillsStateJson(self: *DaemonServer, s: *Session, applied: ?[]const u8) ![]u8 {
        const a = self.allocator;
        const vis_rules = try s.copySkillVisibility(a);
        defer {
            for (vis_rules) |*r| r.deinit(a);
            a.free(vis_rules);
        }
        var disc = try s.workspace.harness.discoverSkills(vis_rules);
        defer disc.deinit(a);
        var idx = try skills_mod.formatPromptIndex(a, &disc);
        defer idx.deinit(a);
        s.syncDiagnostics(disc.diagnostics.items);
        return skills_mod.stateJson(a, &disc, idx.truncated, applied);
    }
};

/// Writes one NDJSON frame, terminating it when the envelope did not.
fn writeFrame(w: *std.Io.Writer, line: []const u8) bool {
    w.writeAll(line) catch return false;
    if (line.len == 0 or line[line.len - 1] != '\n') w.writeByte('\n') catch return false;
    return true;
}

fn socketExists(io: std.Io, path: []const u8) !bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    if (stat.kind != .unix_domain_socket) return error.SocketPathIsNotSocket;
    return true;
}

fn listenSocket(io: std.Io, path: []const u8) !std.Io.net.Server {
    const addr = try std.Io.net.UnixAddress.init(path);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent|
        _ = try cwd.createDirPathStatus(io, parent, .fromMode(0o700));
    if (try socketExists(io, path)) {
        if (addr.connect(io)) |stream| {
            stream.close(io);
            return error.AlreadyRunning;
        } else |err| switch (err) {
            error.ConnectionRefused => try cwd.deleteFile(io, path),
            error.FileNotFound => {},
            else => return err,
        }
    }
    return addr.listen(io, .{});
}

fn chmodPath(allocator: Allocator, path: []const u8, mode: std.posix.mode_t) void {
    const z = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(z);
    _ = std.c.chmod(z, mode);
}

test "socket startup preserves files, links and existing directory permissions" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(parent);
    const path = try std.fs.path.join(a, &.{ parent, "daemon.sock" });
    defer a.free(path);
    try tmp.dir.setPermissions(io, .fromMode(0o750));
    try tmp.dir.writeFile(io, .{ .sub_path = "daemon.sock", .data = "keep" });
    try std.testing.expectError(error.SocketPathIsNotSocket, listenSocket(io, path));
    const data = try tmp.dir.readFileAlloc(io, "daemon.sock", a, .limited(32));
    defer a.free(data);
    try std.testing.expectEqualStrings("keep", data);
    try tmp.dir.deleteFile(io, "daemon.sock");
    try tmp.dir.symLink(io, "missing", "daemon.sock", .{});
    try std.testing.expectError(error.SocketPathIsNotSocket, listenSocket(io, path));
    try std.testing.expectEqual(.sym_link, (try tmp.dir.statFile(io, "daemon.sock", .{ .follow_symlinks = false })).kind);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o750), (try tmp.dir.stat(io)).permissions.toMode() & 0o777);
}

test "socket startup creates a private directory and recovers only a refused listener" {
    const io = std.testing.io;
    var buf: [96]u8 = undefined;
    const parent = try std.fmt.bufPrint(&buf, "/tmp/pylon-sock-{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer std.Io.Dir.cwd().deleteTree(io, parent) catch {};
    const path = try std.fs.path.join(std.testing.allocator, &.{ parent, "daemon.sock" });
    defer std.testing.allocator.free(path);
    var first = try listenSocket(io, path);
    {
        defer first.deinit(io);
        try std.testing.expectError(error.AlreadyRunning, listenSocket(io, path));
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), (try std.Io.Dir.cwd().statFile(io, parent, .{})).permissions.toMode() & 0o777);
    }
    var second = try listenSocket(io, path);
    second.deinit(io);
}

test "reattach writes queued frames before the replay boundary and later frames after it" {
    const a = std.testing.allocator;
    var rt: Runtime = undefined;
    rt.io = std.testing.io;
    var server: DaemonServer = undefined;
    server.rt = &rt;
    server.allocator = a;
    var conn: ClientConn = .{ .server = &server, .stream = undefined, .id = 1, .workspace = undefined };
    var session: Session = undefined;
    session.rt = &rt;
    session.allocator = a;
    session.file_mutex = .init;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(rt.io, .{ .sub_path = "session.jsonl", .data =
        \\{"type":"session","id":"s","created_at_ms":1,"workspace":"/ws","parent_id":null,"rlm_depth":0}
        \\{"type":"event","id":1,"parent_id":null,"ts_ms":2,"event":"llm.text_done","payload":{}}
        \\
    });
    const path = try tmp.dir.realPathFileAlloc(rt.io, "session.jsonl", a);
    defer a.free(path);
    session.id = try a.dupe(u8, "s");
    defer a.free(session.id);
    session.journal = try @import("../session/journal.zig").Journal.init(a, rt.io, path);
    defer session.journal.deinit();
    var loaded = try session.journal.load();
    defer loaded.meta.deinit(a);
    defer loaded.header.deinit(a);
    var job: ReplayJob = .{
        .session = &session,
        .cursor = try session.beginReplayLocked(),
        .attached = try a.dupe(u8, "session.attached"),
    };
    defer a.free(job.attached);
    defer job.cursor.deinit(a);
    defer {
        for (conn.queue.items) |line| a.free(line);
        conn.queue.deinit(a);
    }
    const event = try frames.formatEnvelope(a, "llm.text_done", "s", 1, "{}");
    defer a.free(event);
    conn.enqueue(event);
    conn.enqueue("command reply");
    conn.installReplay(&job);
    conn.enqueue("new live frame");
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    try std.testing.expect(conn.writeBatch(&output.writer, conn.queue.items, conn.replay));
    const expected = try std.fmt.allocPrint(a, "{s}\ncommand reply\nsession.attached\n{s}\nnew live frame\n", .{ event, event });
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, output.written());
}
