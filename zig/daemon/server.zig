const wire = @import("../core/protocol/wire.zig");
const std = @import("std");
const schedulerFor = @import("../engine/agent/rlm/runtime_scheduler.zig").forRuntime;
const long_tasks = @import("../engine/agent/long_tasks.zig");
const frames = @import("../core/protocol/frames.zig");
const skills_mod = @import("../engine/extensibility/harness/skills.zig");
const Runtime = @import("../engine/runtime.zig").Runtime;
const Session = @import("../engine/session/session.zig").Session;
const image_replay = @import("../engine/session/image_replay.zig");
const Questions = @import("../engine/session/session.zig").Questions;

const models = @import("../engine/llm/models.zig");

const Allocator = std.mem.Allocator;

/// A client that falls this far behind on *live* frames is disconnected instead
/// of stalling the daemon (it can reattach and replay). History replay is not
/// queued at all: it streams from the session file in `REPLAY_BATCH_BYTES`
/// chunks (see `ClientConn.streamReplay`), so this bound never caps how much
/// history a client can receive.
pub const MAX_QUEUE_BYTES = 64 * 1024 * 1024;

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
    include_images: bool = false,
    queued_before: usize = 0,

    fn deinit(self: *ReplayJob, a: Allocator) void {
        self.cursor.deinit(a);
        a.free(self.attached);
        a.destroy(self);
    }
};

pub const ClientConn = struct {
    server: *DaemonServer,
    id: u64,
    stream: std.Io.net.Stream,

    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    queue: std.ArrayList([]u8) = .empty,
    queued_bytes: usize = 0,
    closed: bool = false,
    writer_running: bool = false,
    /// A branch helper may attach its new copy on this connection. Keep the
    /// connection alive through its final reply and cancel on disconnect.
    branch_work: ?*Session = null,
    branch_committing: bool = false,
    /// Pending history replay, guarded by `mutex`. A newer attach replaces a
    /// pending one, so at most one job per connection ever waits here; the
    /// writer owns the job it is streaming.
    replay: ?*ReplayJob = null,

    /// Session this connection is subscribed to (guarded by server.clients_mutex).
    attached: ?*Session = null,
    /// Non-interactive observers must not keep a question waiting after the TUI leaves.
    questions: bool = true,
    refinement_notices: bool = false,
    tool_images: bool = false,
    consult: @import("../engine/agent/consult.zig").Chat = .{},
    workspace: *@import("../engine/runtime.zig").Workspace,
    launch: ?std.json.Parsed(@import("../core/protocol/launch.zig").Options) = null,

    fn io(self: *ClientConn) std.Io {
        return self.server.rt.io;
    }

    /// Queues a line for the writer thread. Never blocks on the socket.
    pub fn enqueue(self: *ClientConn, line: []const u8) void {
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
                // Resolve one attachment at a time after releasing the log
                // lock, without injecting extra events or moving the cursor.
                if (ok) {
                    const expanded = if (job.include_images) image_replay.hydrate(a, job.session, frame) catch null else null;
                    defer if (expanded) |bytes| a.free(bytes);
                    ok = writeFrame(w, expanded orelse frame);
                }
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
        if (self.launch) |opts| opts.deinit();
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
        rt.publish_images_fn = publishImages;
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
        var prompt: ?[]u8 = null;
        defer if (prompt) |bytes| self.allocator.free(bytes);
        for (self.clients.items) |c| {
            const s = c.attached orelse continue;
            if (!std.mem.eql(u8, s.id, session_id)) continue;
            // Queued prompts and turns from a different controller have no
            // local submit buffer. Tool images already have a live channel.
            if (c.tool_images and std.mem.startsWith(u8, frame, "{\"type\":\"user.message\"")) {
                if (prompt == null) prompt = image_replay.hydrate(self.allocator, s, frame) catch null;
                c.enqueue(prompt orelse frame);
            } else c.enqueue(frame);
        }
    }

    // Only opted-in clients receive this live channel. Replay supplies
    // images on the matching exec_end without replaying a direct reply.
    fn publishImages(ctx: ?*anyopaque, sid: []const u8, id: []const u8, images: []const std.json.Value) void {
        const self: *DaemonServer = @ptrCast(@alignCast(ctx.?));
        const urls = self.allocator.alloc([]const u8, images.len) catch return;
        defer self.allocator.free(urls);
        for (urls, images) |*url, image| url.* = if (image == .string) image.string else return;
        self.clients_mutex.lockUncancelable(self.rt.io);
        defer self.clients_mutex.unlock(self.rt.io);
        for (self.clients.items) |c| {
            const s = c.attached orelse continue;
            if (c.tool_images and std.mem.eql(u8, s.id, sid))
                self.replyTyped(c, sid, .{ .@"ptc.images" = .{ .id = id, .images = urls } });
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

    pub fn broadcastAll(self: *DaemonServer, msg_type: []const u8, payload: []const u8) void {
        const frame = frames.formatEnvelope(self.allocator, msg_type, null, 0, payload) catch return;
        defer self.allocator.free(frame);
        self.clients_mutex.lockUncancelable(self.rt.io);
        defer self.clients_mutex.unlock(self.rt.io);
        for (self.clients.items) |c| c.enqueue(frame);
    }

    /// Direct reply to one client; seq 0 marks frames outside a session stream.
    pub fn reply(self: *DaemonServer, conn: *ClientConn, session_id: ?[]const u8, msg_type: []const u8, payload: []const u8) void {
        const frame = frames.formatEnvelope(self.allocator, msg_type, session_id, 0, payload) catch return;
        defer self.allocator.free(frame);
        conn.enqueue(frame);
    }

    pub fn replyError(self: *DaemonServer, conn: *ClientConn, session_id: ?[]const u8, comptime fmt: []const u8, args: anytype) void {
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
        // A private exec shares settings, never the persistent scheduler or its jobs.
        if (self.rt.paths.temporary_state == null) {
            try long_tasks.restore(self.rt);
            try @import("../engine/agent/rlm/messaging.zig").restore(self.rt, default_workspace);
            try self.rt.tasks.spawn(long_tasks.drive, .{self.rt});
        }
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
                _ = self.removeClient(conn);
                conn.deinit();
            };
        }
    }

    fn writePidFile(self: *DaemonServer) void {
        var pbuf: [32]u8 = undefined;
        const pid_str = std.fmt.bufPrint(&pbuf, "{d}\n", .{std.c.getpid()}) catch return;
        @import("../core/fs.zig").atomicWriteFile(self.allocator, self.rt.io, self.pid_path, pid_str, .fromMode(0o600)) catch {};
    }

    fn removeClient(self: *DaemonServer, conn: *ClientConn) bool {
        if (conn.refinement_notices) {
            if (conn.attached) |s| s.observeAutoRefine(false);
        }
        if (conn.questions) {
            if (conn.attached) |s| Questions.detach(s);
        }
        self.clients_mutex.lockUncancelable(self.rt.io);
        defer self.clients_mutex.unlock(self.rt.io);
        for (self.clients.items, 0..) |c, idx| {
            if (c == conn) {
                _ = self.clients.swapRemove(idx);
                break;
            }
        }
        return self.clients.items.len == 0;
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
            if (!conn.branch_committing) {
                if (conn.branch_work) |s| s.turn.cancel.trigger();
            }
            while (conn.writer_running or conn.branch_work != null) conn.cond.waitUncancelable(io, &conn.mutex);
            conn.mutex.unlock(io);
            // A private RPC or A2A client can keep a control connection while
            // replacing session attachments. Only the last disconnect ends it.
            const last = self.removeClient(conn);
            if (self.rt.paths.temporary_state != null and last) self.requestStop();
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

    pub fn attachedSession(self: *DaemonServer, conn: *ClientConn) ?*Session {
        self.clients_mutex.lockUncancelable(self.rt.io);
        defer self.clients_mutex.unlock(self.rt.io);
        return conn.attached;
    }

    /// Session a command applies to: the connection's, else "latest".
    pub fn targetSession(self: *DaemonServer, conn: *ClientConn) ?*Session {
        if (self.attachedSession(conn)) |s| return s;
        const s = self.rt.sessions.latest(conn.workspace) catch return null;
        if (!self.attach(conn, s)) return null;
        return s;
    }

    fn handleClientFrame(self: *DaemonServer, conn: *ClientConn, raw_json: []const u8) void {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw_json, .{}) catch {
            self.replyError(conn, null, "Invalid JSON command", .{});
            return;
        };
        defer parsed.deinit();
        const header = wire.CommandHeader.parse(parsed.value) catch |err|
            return self.replyError(conn, null, "Invalid command: {s}", .{@errorName(err)});
        const cmd = header.name;
        const payload = header.payload;
        const tag = std.meta.stringToEnum(wire.Command, cmd) orelse return self.replyError(conn, null, "Unknown command: {s}", .{cmd});
        const command = wire.decodeCommand(parsed.arena.allocator(), tag, payload) catch |err| {
            self.invalidPayload(conn, tag, payload, err);
            return;
        };
        self.dispatch(conn, command, payload) catch |err| {
            self.replyError(conn, null, "{s} failed: {s}", .{ cmd, @errorName(err) });
        };
    }

    fn invalidPayload(self: *DaemonServer, conn: *ClientConn, tag: wire.Command, raw: std.json.ObjectMap, err: anyerror) void {
        const why = switch (tag) {
            .@"heartbeat.manage" => return self.replyError(conn, null, "heartbeat.manage requires session_id, id and action (pause, resume or stop).", .{}),
            .@"session.undo" => "turn_id must be a positive integer; restore flags must be booleans",
            .@"session.tree", .@"session.fork" => "ExpectedTurnId or single-line title",
            .@"review.run" => "Invalid review target. " ++ wire.ReviewRequest.usage,
            else => @errorName(err),
        };
        if (tag == .@"config.models.list") return self.replyModels(conn.id, .{ .request_id = frames.getStringField(raw, "request_id") orelse "", .@"error" = why });
        if (long_tasks.handles(@tagName(tag))) {
            if (frames.getStringField(raw, "request_id")) |id| {
                const session = self.attachedSession(conn);
                return self.replyTyped(conn, if (session) |s| s.id else null, .{ .@"long_tasks.result" = .{ .request_id = id, .@"error" = why } });
            }
        }
        const attached = self.attachedSession(conn);
        self.replyError(conn, if (attached) |s| s.id else null, "{s} failed: {s}", .{ @tagName(tag), why });
    }

    pub fn replyTyped(self: *DaemonServer, conn: *ClientConn, sid: ?[]const u8, event: wire.EventPayload) void {
        const bytes = wire.encodeEvent(self.allocator, sid, 0, event) catch return;
        defer self.allocator.free(bytes);
        conn.enqueue(bytes);
    }

    pub fn replyModels(self: *DaemonServer, client_id: u64, result: @FieldType(wire.EventPayload, "config.models.result")) void {
        const frame = wire.encodeEvent(self.allocator, null, 0, .{ .@"config.models.result" = result }) catch return;
        defer self.allocator.free(frame);
        self.clients_mutex.lockUncancelable(self.rt.io);
        defer self.clients_mutex.unlock(self.rt.io);
        for (self.clients.items) |client| {
            if (client.id == client_id) return client.enqueue(frame);
        }
    }

    pub fn startModelLookup(self: *DaemonServer, client_id: u64, request_id: []const u8, payload: @import("../core/protocol/commands.zig").Models) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var owned = payload;
        owned.request_id = try a.dupe(u8, request_id);
        inline for (.{ "provider", "base_url", "api_key" }) |key| {
            if (@field(payload, key)) |value| @field(owned, key) = try a.dupe(u8, value);
        }
        try self.rt.tasks.spawn(modelLookup, .{ self, client_id, owned, arena });
    }

    fn modelLookup(self: *DaemonServer, client_id: u64, payload: @import("../core/protocol/commands.zig").Models, owned_arena: std.heap.ArenaAllocator) void {
        var arena = owned_arena;
        defer arena.deinit();
        const request_id = payload.request_id;
        // Token refresh can block. Resolve it on this worker, never on the dispatch loop.
        const key = if (payload.api_key) |k| if (k.len > 0) k else null else null;
        var snap = self.rt.providerSettings(.{ .provider = payload.provider, .api_key = key }, payload.base_url == null) catch |err|
            return self.replyModels(client_id, .{ .request_id = request_id, .@"error" = @errorName(err) });
        defer snap.deinit(self.rt.allocator);
        const endpoint = models.Endpoint.select(snap.config(), payload.base_url, payload.api_key);
        const catalog = models.list(arena.allocator(), self.rt.io, endpoint) catch |err| {
            return self.replyModels(client_id, .{ .request_id = request_id, .@"error" = models.message(err) });
        };
        self.replyModels(client_id, .{ .request_id = request_id, .models = catalog.ids, .reasoning_levels = catalog.levels });
    }

    fn dispatch(self: *DaemonServer, conn: *ClientConn, command: wire.CommandPayload, raw: std.json.ObjectMap) !void {
        if (try @import("branch_summary.zig").duringWork(conn, std.meta.activeTag(command))) return;
        switch (command) {
            .@"session.branch_summary.abort" => |p| if (!p.if_running) return error.NoBranchSummaryRunning,
            inline .@"config.transport.get", .@"config.transport.set" => |p, tag| try @import("dispatch_transport.zig").handle(self, conn, tag, p),
            inline .@"rpc.flush", .@"workspace.select", .@"config.models.list", .@"config.get", .@"config.set" => |p, tag| try @import("dispatch_connection.zig").handle(self, conn, tag, p),
            .@"telemetry.control" => |request| try @import("dispatch_reporting.zig").handle(self, conn, request),
            .@"session.custom" => |p| try @import("dispatch_custom.zig").handle(self, conn, p),
            .@"kernel.bash" => |p| {
                const s = self.attachedSession(conn) orelse return self.replyError(conn, null, "No attached session", .{});
                if (!s.kernel.isAlive()) {
                    if (p.action == .count) return self.replyTyped(conn, s.id, .{ .@"kernel.bash_result" = .{ .action = "count", .count = 0 } });
                    return self.replyError(conn, s.id, "Kernel is not running", .{});
                }
                const result = s.kernel.bashActivity(p) catch |err| switch (err) {
                    error.KernelBashRequestFailed => return self.replyError(conn, s.id, "Kernel bash activity request did not settle", .{}),
                    else => return err,
                };
                defer s.allocator.free(result);
                self.reply(conn, s.id, "kernel.bash_result", result);
            },
            .@"session.close" => |request| try @import("worker_close.zig").handle(self, conn, request),
            .@"factory.control" => |request| {
                const control = @import("../engine/agent/factory_runs.zig").control;
                const result = control(self.rt, conn.workspace, self.attachedSession(conn), false, request) catch |err|
                    return self.replyError(conn, null, "Factory: {s}", .{@errorName(err)});
                defer self.allocator.free(result);
                self.reply(conn, null, "factory.activity", result);
            },
            inline .@"heartbeat.list", .@"heartbeat.manage" => |p, tag| try @import("dispatch_sessions.zig").handle(self, conn, tag, p, raw),
            inline .@"session.delete_saved" => |p| try @import("dispatch_deletion.zig").handle(self, conn, p),
            inline .@"session.create", .@"session.attach", .@"session.trace", .@"session.list", .@"session.archive", .@"session.unarchive", .@"session.info", .@"session.fork", .@"session.tree", .@"session.rename", .@"session.export", .@"session.import", .@"session.copy", .@"session.transcript", .@"session.paths", .@"session.inspect", .@"turn.list", .@"session.undo", .@"session.redo" => |p, tag| try @import("dispatch_sessions.zig").handle(self, conn, tag, p, raw),
            .@"session.semantic_edges" => |p| try @import("dispatch_edges.zig").handle(self, conn, p.session_id),
            inline .@"goal.set", .@"goal.resume", .@"goal.pause", .@"goal.complete", .@"goal.clear", .@"schedule.add", .@"schedule.heartbeat", .@"schedule.list", .@"schedule.cancel", .@"schedule.pause", .@"schedule.remove", .@"schedule.resume", .@"loop.add", .@"long_tasks.get" => |p, tag| try @import("dispatch_long_tasks.zig").handle(self, conn, tag, p, raw),
            .@"rlm.deliver" => |p| try @import("dispatch_delivery.zig").handle(self, conn, p),
            inline .@"plan.implement", .@"rlm.board", .@"rlm.child_control", .@"rlm.depth", .@"rlm.send", .@"rlm.messages", .@"prompt.queue", .@"prompt.queue_clear", .@"prompt.queue_list", .@"prompt.queue_mutate", .@"prompt.queue_resume", .@"prompt.steer", .@"prompt.abort_retry", .@"prompt.stop", .@"prompt.submit", .@"shell.exec", .@"stream.interrupt", .@"question.resolve", .@"approval.resolve", .@"mode.set", .@"vars.request", .@"bg.list", .@"bg.kill", .@"compact.run", .@"prompt.inspect" => |p, tag| try @import("dispatch_turns.zig").handle(self, conn, tag, p, raw),
            inline .@"consult.ask", .@"consult.bash", .@"consult.bash.resolve", .@"consult.clear", .@"consult.cancel", .@"review.run" => |p, tag| try @import("dispatch_consult.zig").handle(self, conn, tag, p),
            inline .@"mcp.set_static_token", .@"mcp.remove_connection", .@"mcp.replace_acp_servers" => |p, tag| try @import("dispatch_connections.zig").handle(self, conn, tag, p),
            inline .@"refine.run", .@"refine.auto", .@"refine.history", .@"refine.rollback", .@"refine.apply", .@"refine.reject", .@"skills.list", .@"skills.set_visibility", .@"skill.invoke", .@"mcp.list", .@"mcp.set_enabled", .@"mcp.reconnect", .@"mcp.trust", .@"hooks.list", .@"plugins.list", .@"plugins.set_enabled", .@"workspace.reload" => |p, tag| try @import("dispatch_extensions.zig").handle(self, conn, tag, p),
        }
    }

    pub fn replyConsult(ctx: *anyopaque, sid: []const u8, event: wire.EventPayload) void {
        const conn: *ClientConn = @ptrCast(@alignCast(ctx));
        conn.server.replyTyped(conn, sid, event);
    }

    /// Hands the session history to the connection writer as one ordered job.
    /// Must be called with `s.event_log.mutex` held: every event published after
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
        job.* = .{ .session = s, .cursor = cursor, .attached = attached, .include_images = conn.tool_images };
        conn.installReplay(job);
    }

    /// Returns false after replying with an error (launch options could not
    /// be applied), leaving the connection's previous attachment unchanged.
    pub fn attach(self: *DaemonServer, conn: *ClientConn, s: *Session) bool {
        s.applyLaunch(if (conn.launch) |opts| opts.value else null) catch |err| {
            self.replyError(conn, null, "Cannot apply launch options: {s}", .{@errorName(err)});
            return false;
        };
        const previous = self.attachedSession(conn);
        if (previous != s) {
            conn.consult.clear(self.rt.io, self.allocator);
            if (conn.refinement_notices) {
                if (previous) |old| old.observeAutoRefine(false);
            }
            if (conn.questions) {
                if (previous) |old| Questions.detach(old);
                Questions.attach(s);
            }
        }
        const io = self.rt.io;
        var recovery_notice: ?[]const u8 = null;
        {
            s.event_log.mutex.lockUncancelable(io);
            defer s.event_log.mutex.unlock(io);
            recovery_notice = s.recovery_notice;
            s.recovery_notice = null;
            self.clients_mutex.lockUncancelable(io);
            conn.attached = s;
            conn.workspace = s.workspace;
            self.clients_mutex.unlock(io);

            self.enqueueReplay(conn, s);
        }
        self.sendSnapshot(conn, s);
        if (@import("../engine/agent/steering.zig").snapshot(s, true) catch null) |queue| {
            defer s.allocator.free(queue);
            self.reply(conn, s.id, "prompt.queue_state", queue);
        }
        if (previous != s and conn.refinement_notices) s.observeAutoRefine(true);
        if (recovery_notice) |notice| self.replyTyped(conn, s.id, .{ .@"system.notice" = .{ .text = notice } });
        self.handleTaskRequest(conn, s, "long_tasks.get", .empty, null) catch |err|
            self.replyError(conn, s.id, "Cannot read long tasks: {s}", .{@errorName(err)});
        if (conn.questions) Questions.replay(s, ReplyCtx{ .server = self, .conn = conn, .sid = s.id }, ReplyCtx.question);
        s.forEachPendingApproval(ReplyCtx{ .server = self, .conn = conn, .sid = s.id }, ReplyCtx.approval);
        if (self.buildSkillsStateJson(s, null)) |j| {
            defer self.allocator.free(j);
            self.reply(conn, s.id, "skills.state", j);
        } else |err| {
            std.log.warn("cannot read skills state for {s}: {s}", .{ s.id, @errorName(err) });
            self.replyError(conn, s.id, "Cannot read skills: {s}", .{@errorName(err)});
        }
        if (s.mcp.stateJson(self.allocator)) |j| {
            defer self.allocator.free(j);
            self.reply(conn, s.id, "mcp.state", j);
        } else |err| {
            std.log.warn("cannot read MCP state for {s}: {s}", .{ s.id, @errorName(err) });
            self.replyError(conn, s.id, "Cannot read MCP state: {s}", .{@errorName(err)});
        }
        s.workspace.mcp.forEachPendingTrust(ReplyCtx{ .server = self, .conn = conn, .sid = s.id }, ReplyCtx.mcpTrust);
        self.sendSessionTree(conn, s);
        if (schedulerFor(self.rt).tasksJson(s.root())) |j| {
            defer self.allocator.free(j);
            self.reply(conn, s.id, "bg.task_update", j);
        } else |err| {
            std.log.warn("cannot read background tasks for {s}: {s}", .{ s.id, @errorName(err) });
            self.replyError(conn, s.id, "Cannot read background tasks: {s}", .{@errorName(err)});
        }
        return true;
    }

    pub fn handleTaskRequest(self: *DaemonServer, conn: *ClientConn, session: ?*Session, cmd: []const u8, p: std.json.ObjectMap, id: ?[]const u8) !void {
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
        fn question(c: ReplyCtx, json: []const u8) void {
            c.server.reply(c.conn, c.sid, "question.request", json);
        }

        fn approval(c: ReplyCtx, json: []const u8) void {
            c.server.reply(c.conn, c.sid, "approval.request", json);
        }
        fn mcpTrust(c: ReplyCtx, json: []const u8) void {
            c.server.reply(c.conn, c.sid, "mcp.trust_request", json);
        }
    };

    pub fn sendSessionTree(self: *DaemonServer, conn: *ClientConn, s: *Session) void {
        schedulerFor(self.rt).sendTree(s.root(), ReplyCtx{ .server = self, .conn = conn, .sid = s.id }, ReplyCtx.tree) catch |err|
            self.replyError(conn, s.id, "Cannot read subagent history: {s}", .{@errorName(err)});
    }

    pub fn sendSnapshot(self: *DaemonServer, conn: *ClientConn, s: *Session) void {
        const json = s.snapshotJson() catch |err| {
            std.log.warn("cannot build session snapshot for {s}: {s}", .{ s.id, @errorName(err) });
            self.replyError(conn, s.id, "Cannot build session snapshot: {s}", .{@errorName(err)});
            return;
        };
        defer self.allocator.free(json);
        self.reply(conn, s.id, "session.snapshot", json);
    }

    pub fn emitSnapshot(self: *DaemonServer, s: *Session) void {
        const json = s.snapshotJson() catch |err| {
            std.log.warn("cannot emit session snapshot for {s}: {s}", .{ s.id, @errorName(err) });
            return;
        };
        defer self.allocator.free(json);
        s.emitJson(.@"session.snapshot", json, false);
    }

    pub fn buildSkillsStateJson(self: *DaemonServer, s: *Session, applied: ?[]const u8) ![]u8 {
        const a = self.allocator;
        const vis_rules = try s.copySkillVisibility(a);
        defer {
            for (vis_rules) |*r| r.deinit(a);
            a.free(vis_rules);
        }
        var disc = try s.harness().discoverSkills(vis_rules);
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

test {
    _ = Questions;
    _ = @import("../engine/agent/consult_bash.zig");
    _ = @import("../engine/agent/branch_summary.zig");
}

test "socket startup preserves files, links and existing directory permissions" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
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
    session.event_log.mutex = .init;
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
    session.event_log.journal = try @import("../engine/session/journal.zig").Journal.init(a, rt.io, path);
    defer session.event_log.journal.deinit();
    var loaded = try session.event_log.journal.load();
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

test "dispatch accepts legacy and versioned commands on one connection" {
    const a = std.testing.allocator;
    var rt: Runtime = undefined;
    rt.io = std.testing.io;
    var server: DaemonServer = undefined;
    server.rt = &rt;
    server.allocator = a;
    server.clients_mutex = .init;
    var conn: ClientConn = .{ .server = &server, .id = 1, .workspace = undefined, .stream = undefined };
    defer {
        for (conn.queue.items) |line| a.free(line);
        conn.queue.deinit(a);
    }
    server.handleClientFrame(&conn, "{\"type\":\"rpc.flush\",\"request_id\":\"legacy\",\"extra\":[]}");
    server.handleClientFrame(&conn, "{\"version\":2,\"type\":\"rpc.flush\",\"payload\":{}}");
    server.handleClientFrame(&conn, "{\"version\":1,\"type\":\"future.command\",\"payload\":{}}");
    server.handleClientFrame(&conn, "{\"version\":1,\"type\":\"schedule.pause\",\"payload\":{\"id\":false,\"request_id\":\"job\"}}");
    server.handleClientFrame(&conn, "{\"version\":1,\"type\":\"rpc.flush\",\"payload\":{\"request_id\":\"later\",\"future\":{\"nested\":true}}}");
    try std.testing.expectEqual(5, conn.queue.items.len);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    var replies: [5]wire.EventPayload = undefined;
    for (conn.queue.items, &replies) |line, *reply| {
        const raw = try std.json.parseFromSliceLeaky(std.json.Value, scratch, line, .{});
        try std.testing.expectEqual(wire.version, raw.object.get("version").?.integer);
        const frame = try wire.decodeEventFrame(scratch, raw);
        try std.testing.expectEqual(0, frame.seq);
        reply.* = frame.event.?;
    }
    try std.testing.expectEqualStrings("legacy", replies[0].@"rpc.flushed".request_id);
    try std.testing.expect(std.mem.indexOf(u8, replies[1].@"error".message, "UnsupportedProtocolVersion") != null);
    try std.testing.expect(std.mem.indexOf(u8, replies[2].@"error".message, "future.command") != null);
    try std.testing.expectEqualStrings("job", replies[3].@"long_tasks.result".request_id);
    try std.testing.expect(replies[3].@"long_tasks.result".@"error" != null);
    try std.testing.expectEqualStrings("later", replies[4].@"rpc.flushed".request_id);
}

test "heartbeat catalog routes by root and job without attaching or editing plain schedules" {
    const t = std.testing;
    const io = t.io;
    const a = t.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", scratch);
    try tmp.dir.createDir(io, "other", .default_dir);
    const other = try tmp.dir.realPathFileAlloc(io, "other", scratch);
    var rt: Runtime = undefined;
    try @import("../engine/composition.zig").init(&rt, a, io, .{ .home_dir = home, .workspace = home, .python_script = "" }, .{ .base_url = "", .api_key = "", .model = "" });
    defer rt.deinit();
    var server: DaemonServer = .{ .allocator = a, .rt = &rt, .socket_path = "", .pid_path = &.{} };
    const ws = try rt.workspace(home);
    const current = try rt.sessions.create(ws, "current", "Here", .ask);
    const owner = try rt.sessions.create(try rt.workspace(other), "owner", "Remote", .ask);
    var conn: ClientConn = .{ .server = &server, .id = 1, .workspace = ws, .stream = undefined };
    defer {
        for (conn.queue.items) |line| a.free(line);
        conn.queue.deinit(a);
    }
    // Include a legacy interval with no delivery_mode, as found on disk.
    try std.Io.Dir.cwd().createDirPath(io, owner.artifact_dir);
    const path = try std.fs.path.join(scratch, &.{ owner.artifact_dir, "long-tasks.json" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data =
        \\{"schedules":[
        \\  {"id":"old","prompt":"legacy","every_seconds":60,"next_at_ms":100},
        \\  {"id":"h","prompt":"check","every_seconds":60,"delivery_mode":"follow_up","next_at_ms":200}
        \\]}
    });
    const Case = struct {
        session_id: []const u8 = "owner",
        id: []const u8 = "h",
        action: ?[]const u8 = null,
        status: ?[]const u8 = null,
        failure: ?[]const u8 = null,
    };
    for ([_]Case{
        .{ .status = "scheduled" },
        .{ .id = "old", .action = "stop", .failure = "NotHeartbeat" },
        .{ .session_id = "missing", .action = "stop", .failure = "UnknownSession" },
        .{ .session_id = "current", .action = "pause", .failure = "UnknownSchedule" },
        .{ .action = "resume", .failure = "ScheduleNotPaused" },
        .{ .action = "pause", .status = "paused" },
        .{ .action = "typo", .failure = "heartbeat.manage" },
        .{ .status = "paused" },
        .{ .action = "resume", .status = "scheduled" },
        .{ .action = "stop" },
        .{},
    }, 0..) |case, i| {
        if (i == 1) conn.attached = current;
        const cmd = if (case.action) |action| try std.json.Stringify.valueAlloc(scratch, .{
            .type = "heartbeat.manage",
            .payload = .{ .session_id = case.session_id, .id = case.id, .action = action },
        }, .{}) else "{\"type\":\"heartbeat.list\",\"payload\":{}}";
        server.handleClientFrame(&conn, cmd);
        try t.expect(conn.attached == if (i == 0) null else current);
        try t.expect(conn.workspace == ws);
        try t.expectEqual(i + 1, conn.queue.items.len);
        const line = conn.queue.items[i];
        const raw = try std.json.parseFromSliceLeaky(std.json.Value, scratch, line, .{});
        const frame = try wire.decodeEventFrame(scratch, raw);
        try t.expectEqual(0, frame.seq);
        try t.expect(frame.session_id == null);
        const event = frame.event.?;
        if (case.failure) |why| {
            try t.expect(event == .@"error");
            try t.expect(std.mem.indexOf(u8, event.@"error".message, why) != null);
            continue;
        }
        try t.expect(event == .@"heartbeat.list_result");
        try t.expect(!raw.object.contains("session_id"));
        const rows = event.@"heartbeat.list_result".heartbeats;
        const want = case.status orelse {
            try t.expectEqual(0, rows.len);
            continue;
        };
        try t.expectEqual(1, rows.len);
        try t.expectEqualStrings("owner", rows[0].session_id);
        try t.expectEqualStrings("Remote", rows[0].title);
        try t.expectEqualStrings(other, rows[0].workspace);
        try t.expectEqualStrings("h", rows[0].id);
        try t.expectEqualStrings(want, rows[0].status);
        try t.expectEqual(.follow_up, rows[0].delivery_mode);
        if (std.mem.eql(u8, want, "paused")) {
            try t.expect(std.mem.indexOf(u8, line, "\"next_at_ms\":null") != null);
            try t.expectEqualStrings("Paused by user", rows[0].reason);
        } else try t.expect(rows[0].next_at_ms != null);
    }
    owner.long_tasks.mutex.lockUncancelable(io);
    defer owner.long_tasks.mutex.unlock(io);
    const remaining = try long_tasks.commandLocked(owner, scratch, "long_tasks.get", .empty);
    try t.expectEqual(1, remaining.schedules.len);
    try t.expectEqualStrings("old", remaining.schedules[0].id);
    try t.expectEqual(100, remaining.schedules[0].next_at_ms.?);
}
