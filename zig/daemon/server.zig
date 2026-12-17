const wire = @import("../core/protocol/wire.zig");
const std = @import("std");
const schedulerFor = @import("../engine/agent/rlm/runtime_scheduler.zig").forRuntime;
const long_tasks = @import("../engine/agent/long_tasks.zig");
const frames = @import("../core/protocol/frames.zig");
const skills_mod = @import("../engine/extensibility/harness/skills.zig");
const Runtime = @import("../engine/runtime.zig").Runtime;
const Session = @import("../engine/session/session.zig").Session;
const image_replay = @import("../engine/session/image_replay.zig");
const ownership = @import("../engine/session/ownership.zig");
const WorkerLink = @import("worker_link.zig").WorkerLink;
const Questions = @import("../engine/session/session.zig").Questions;

const models = @import("../engine/llm/models.zig");

const Allocator = std.mem.Allocator;

/// A client that falls this far behind on *live* frames is disconnected instead
/// of stalling the daemon (it can reattach and replay). History replay is not
/// queued at all: it streams from the session file in `REPLAY_BATCH_BYTES`
/// chunks (see `ClientConn.streamReplay`), so this bound never caps how much
/// history a client can receive.
pub const MAX_QUEUE_BYTES = 64 * 1024 * 1024;

/// How long a supervised worker stays without clients or work before exiting
/// (`PYLON_WORKER_IDLE_MS` overrides it).
const WORKER_IDLE_MS = 5 * 60 * 1000;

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
    /// Set once a supervised worker passed this connection on; the reader
    /// stops and the writer drains before closing.
    handed_off: bool = false,
    /// The writer is sending a batch it already took from `queue`.
    writing: bool = false,
    /// Extra command a move to another worker sends after attaching.
    move_tail: ?[]const u8 = null,
    /// Replaces the command line a redirect hands to another worker.
    redirect_line: ?[]u8 = null,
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

    /// Takes ownership of `line`.
    pub fn setRedirectLine(self: *ClientConn, line: []u8) void {
        if (self.redirect_line) |old| self.server.allocator.free(old);
        self.redirect_line = line;
    }

    /// Queues a line for the writer thread. Never blocks on the socket.
    pub fn enqueue(self: *ClientConn, line: []const u8) void {
        const a = self.server.allocator;
        // A command another worker will run must not answer here first.
        if (current_conn == self and ownership.redirect != .none) return;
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
        self.cond.broadcast(self.io());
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
        self.cond.broadcast(self.io());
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
            self.writing = true;
            self.mutex.unlock(self.io());

            const ok = self.writeBatch(&sw.interface, batch.items, replay);
            if (replay) |job| job.deinit(a);
            for (batch.items) |line| a.free(line);
            batch.clearRetainingCapacity();
            self.mutex.lockUncancelable(self.io());
            self.writing = false;
            self.cond.broadcast(self.io());
            self.mutex.unlock(self.io());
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

    /// Sends `frame` (a supervisor move) and stops reading. Everything queued
    /// before it still reaches the client.
    pub fn handoff(self: *ClientConn, frame: []const u8) void {
        self.enqueue(frame);
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        if (self.handed_off or self.closed) return;
        self.handed_off = true;
        self.stream.shutdown(self.io(), .recv) catch {};
    }

    fn isHandedOff(self: *ClientConn) bool {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        return self.handed_off;
    }

    /// Waits until the writer sent everything queued so far.
    fn drain(self: *ClientConn) void {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        while (!self.closed and (self.queue.items.len > 0 or self.replay != null or self.writing))
            self.cond.waitUncancelable(self.io(), &self.mutex);
    }

    fn deinit(self: *ClientConn) void {
        const a = self.server.allocator;
        if (self.redirect_line) |line| a.free(line);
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
    /// Set in a supervised worker: `socket_path` is then private to the
    /// supervisor, which hands over client connections one at a time.
    link: ?*WorkerLink = null,
    /// The first worker finds roots with scheduled jobs or unread messages.
    restore_on_start: bool = true,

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
        if (self.link) |link| {
            try link.connect();
            try self.rt.tasks.spawn(idleExit, .{self});
        } else self.writePidFile();

        const default_workspace = try self.rt.workspace(self.rt.paths.workspace);
        // A private exec shares settings, never the persistent scheduler or its jobs.
        if (self.rt.paths.temporary_state == null) {
            if (self.restore_on_start) {
                try long_tasks.restore(self.rt);
                try @import("../engine/agent/rlm/messaging.zig").restore(self.rt, default_workspace);
            }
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

    /// A supervised worker exits after `WORKER_IDLE_MS` without clients or
    /// work. A live kernel counts as work: its variables would be lost.
    fn idleExit(self: *DaemonServer) void {
        const limit: i64 = if (self.rt.getEnv("PYLON_WORKER_IDLE_MS")) |raw| std.fmt.parseInt(i64, raw, 10) catch WORKER_IDLE_MS else WORKER_IDLE_MS;
        var idle_since: ?i64 = null;
        var tick: u32 = 0;
        while (!self.stopping.load(.acquire) and !self.rt.isStopping()) : (tick +%= 1) {
            // Short sleeps keep shutdown prompt; idleness is checked each second.
            self.rt.io.sleep(.fromMilliseconds(100), .awake) catch return;
            if (tick % 10 != 0) continue;
            if (!self.isIdle()) {
                idle_since = null;
                continue;
            }
            const now = self.rt.nowMs();
            const since = idle_since orelse now;
            idle_since = since;
            if (now - since < limit) continue;
            std.log.info("worker {d} idle; exiting", .{self.link.?.id});
            self.requestStop();
            return;
        }
    }

    fn isIdle(self: *DaemonServer) bool {
        {
            self.clients_mutex.lockUncancelable(self.rt.io);
            defer self.clients_mutex.unlock(self.rt.io);
            if (self.clients.items.len > 0) return false;
        }
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        var loaded = self.rt.sessions.loadedSnapshot(scratch.allocator()) catch return false;
        defer loaded.deinit(scratch.allocator());
        for (loaded.items) |s| {
            if (s.isBusy() or s.kernel.isAlive()) return false;
            if (s.long_tasks.due_ms.load(.acquire) != std.math.maxInt(i64)) return false;
            if (s.parent == null and schedulerFor(self.rt).hasLiveWorkers(s)) return false;
        }
        return true;
    }

    /// Pushes settings another worker saved to this worker's clients.
    pub fn configReloaded(ctx: *anyopaque) void {
        const self: *DaemonServer = @ptrCast(@alignCast(ctx));
        self.rt.reloadConfig();
        const json = self.rt.configSnapshotJson() catch return;
        defer self.allocator.free(json);
        self.broadcastAll("config.snapshot", json);
    }

    pub fn stopFromLink(ctx: *anyopaque) void {
        const self: *DaemonServer = @ptrCast(@alignCast(ctx));
        self.requestStop();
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
            if (conn.isHandedOff()) conn.drain();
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
        var handshake = self.link != null;
        while (!self.stopping.load(.acquire)) {
            line_buf.clearRetainingCapacity();
            const eof = blk: {
                _ = sr.interface.streamDelimiter(&line_buf.writer, '\n') catch break :blk true;
                sr.interface.toss(1);
                break :blk false;
            };
            const trimmed = std.mem.trim(u8, line_buf.written(), " \r\t");
            if (handshake and trimmed.len > 0) {
                // The supervisor opens every connection with its settings.
                self.acceptHandoff(conn, trimmed) catch |err| {
                    std.log.warn("rejected connection handoff: {s}", .{@errorName(err)});
                    break;
                };
                handshake = false;
            } else if (trimmed.len > 0) self.handleClientFrame(conn, trimmed);
            if (eof or conn.isHandedOff()) break;
        }
    }

    /// Applies the connection settings a supervisor handoff carries. They
    /// have the shape of a `workspace.select` payload.
    fn acceptHandoff(self: *DaemonServer, conn: *ClientConn, line: []const u8) !void {
        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, line, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidHandoff;
        const o = parsed.value.object;
        if (!std.mem.eql(u8, frames.getStringField(o, "type") orelse "", "_sv.conn")) return error.InvalidHandoff;
        const token = frames.getStringField(o, "token") orelse return error.InvalidHandoff;
        if (!std.mem.eql(u8, token, self.link.?.token)) return error.InvalidHandoff;
        const state = o.get("state") orelse return;
        if (state != .object) return;
        const p = try wire.decodeCommand(parsed.arena.allocator(), .@"workspace.select", state.object);
        try @import("dispatch_connection.zig").select(self, conn, p.@"workspace.select", false);
    }

    /// The connection settings that follow it to another worker.
    fn connState(self: *DaemonServer, conn: *ClientConn) ![]u8 {
        self.clients_mutex.lockUncancelable(self.rt.io);
        defer self.clients_mutex.unlock(self.rt.io);
        return std.json.Stringify.valueAlloc(self.allocator, .{
            .path = conn.workspace.path,
            .launch = if (conn.launch) |opts| opts.value else null,
            .questions = conn.questions,
            .refinement_notices = conn.refinement_notices,
            .tool_images = conn.tool_images,
        }, .{ .emit_null_optional_fields = false });
    }

    /// Asks the supervisor to bind this connection to the worker owning
    /// `root` (or a fresh one) and to replay `lines` there.
    pub fn moveConnection(self: *DaemonServer, conn: *ClientConn, root: ?[]const u8, lines: []const []const u8) void {
        const state = self.connState(conn) catch return;
        defer self.allocator.free(state);
        const frame = std.json.Stringify.valueAlloc(self.allocator, .{
            .type = "_sv.move",
            .state = std.json.Value{ .string = "" },
            .root = root,
            .lines = lines,
        }, .{ .emit_null_optional_fields = false }) catch return;
        defer self.allocator.free(frame);
        const patched = patchState(self.allocator, frame, state) catch return;
        defer self.allocator.free(patched);
        conn.handoff(patched);
    }

    fn delegateLine(self: *DaemonServer, conn: *ClientConn, root: ?[]const u8, line: []const u8) void {
        const state = self.connState(conn) catch return;
        defer self.allocator.free(state);
        const frame = std.json.Stringify.valueAlloc(self.allocator, .{
            .type = "_sv.delegate",
            .state = std.json.Value{ .string = "" },
            .root = root,
            .line = line,
        }, .{ .emit_null_optional_fields = false }) catch return;
        defer self.allocator.free(frame);
        const patched = patchState(self.allocator, frame, state) catch return;
        defer self.allocator.free(patched);
        conn.enqueue(patched);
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

    /// In a supervised worker every line ends with a control frame: done,
    /// or a request to run it where the session it needs lives.
    fn handleClientFrame(self: *DaemonServer, conn: *ClientConn, raw_json: []const u8) void {
        ownership.client_command = true;
        ownership.redirect = .none;
        current_conn = conn;
        const tag = self.runClientFrame(conn, raw_json);
        current_conn = null;
        ownership.client_command = false;
        const target = ownership.take();
        if (self.link == null or conn.isHandedOff()) return;
        const root: ?[]const u8 = switch (target) {
            .none => return conn.enqueue("{\"type\":\"_sv.done\"}"),
            .fresh => null,
            .root => |*r| r.slice(),
        };
        // Commands that open a session follow it; others run there once.
        const moves = if (tag) |t| switch (t) {
            .@"session.create", .@"session.attach", .@"session.fork", .@"session.import", .@"plan.implement" => true,
            else => false,
        } else false;
        const line = conn.redirect_line orelse raw_json;
        defer if (conn.redirect_line) |l| {
            self.allocator.free(l);
            conn.redirect_line = null;
        };
        if (moves) self.moveConnection(conn, root, &.{line}) else self.delegateLine(conn, root, line);
    }

    fn runClientFrame(self: *DaemonServer, conn: *ClientConn, raw_json: []const u8) ?wire.Command {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw_json, .{}) catch {
            self.replyError(conn, null, "Invalid JSON command", .{});
            return null;
        };
        defer parsed.deinit();
        if (self.link != null and parsed.value == .object) {
            const o = parsed.value.object;
            const kind = frames.getStringField(o, "type") orelse "";
            // A notice that followed a moved connection (see `noticeLine`).
            if (std.mem.eql(u8, kind, "_sv.notice")) {
                const sid = frames.getStringField(o, "session_id") orelse return null;
                self.replyTyped(conn, sid, .{ .@"system.notice" = .{ .text = frames.getStringField(o, "text") orelse "" } });
                return null;
            }
            if (std.mem.eql(u8, kind, "_sv.deliver")) {
                self.deliverFromWorker(conn, o) catch |err| self.replyError(conn, null, "Delivery failed: {s}", .{@errorName(err)});
                return null;
            }
        }
        const header = wire.CommandHeader.parse(parsed.value) catch |err| {
            self.replyError(conn, null, "Invalid command: {s}", .{@errorName(err)});
            return null;
        };
        const cmd = header.name;
        const payload = header.payload;
        const tag = std.meta.stringToEnum(wire.Command, cmd) orelse {
            self.replyError(conn, null, "Unknown command: {s}", .{cmd});
            return null;
        };
        const command = wire.decodeCommand(parsed.arena.allocator(), tag, payload) catch |err| {
            self.invalidPayload(conn, tag, payload, err);
            return tag;
        };
        self.dispatch(conn, command, payload) catch |err| {
            self.replyError(conn, null, "{s} failed: {s}", .{ cmd, @errorName(err) });
        };
        return tag;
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
        if (self.link) |link| if (!link.isPrimary(s.root().id)) {
            if (self.moveAttach(conn, s)) return false;
            // A root that already started work here stays here.
        };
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
        // The supervisor reattaches the connection here if this worker crashes.
        if (self.link != null) {
            if (std.json.Stringify.valueAlloc(self.allocator, .{ .type = "_sv.attached", .session = s.id, .root = s.root().id }, .{})) |frame| {
                defer self.allocator.free(frame);
                conn.enqueue(frame);
            } else |_| {}
        }
        return true;
    }

    /// The root clients of this worker attach to, when it is in `workspace`.
    /// A worker that received a moved connection uses it instead of the
    /// latest chat, which another worker may serve.
    pub fn servedRoot(self: *DaemonServer, workspace: *@import("../engine/runtime.zig").Workspace) ?*Session {
        const link = self.link orelse return null;
        link.mutex.lockUncancelable(self.rt.io);
        const primary = if (link.primary) |p| self.allocator.dupe(u8, p) catch null else null;
        link.mutex.unlock(self.rt.io);
        const id = primary orelse return null;
        defer self.allocator.free(id);
        const s = self.rt.sessions.get(id) orelse return null;
        return if (s.workspace == workspace) s else null;
    }

    /// Mail another worker sends to a root this worker serves (see
    /// `messaging.send`). Replies with the receipt.
    fn deliverFromWorker(self: *DaemonServer, conn: *ClientConn, o: std.json.ObjectMap) !void {
        const messaging = @import("../engine/agent/rlm/messaging.zig");
        const id = frames.getStringField(o, "session_id") orelse return error.MissingSession;
        const recipient = self.rt.sessions.get(id) orelse return error.SessionUnavailable;
        if (recipient.parent != null) return error.RootSessionRequired;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const row = try std.json.parseFromValueLeaky(@import("../engine/agent/rlm/inbox.zig").Message, arena.allocator(), o.get("row") orelse return error.MissingRow, .{ .ignore_unknown_fields = true });
        const lane = std.meta.stringToEnum(@import("../engine/agent/rlm/inbox.zig").Lane, frames.getStringField(o, "lane") orelse "") orelse return error.InvalidLane;
        const receipt = try messaging.deliver(recipient, null, row, lane);
        self.replyTyped(conn, recipient.id, .{ .@"rlm.sent" = receipt });
    }

    /// A root this worker created for another client (a fork, an import or
    /// a new chat) opens in its own worker: unload it here and move there.
    fn moveAttach(self: *DaemonServer, conn: *ClientConn, s: *Session) bool {
        const link = self.link.?;
        if (s.parent != null) return false;
        {
            // Another client already uses it here, so it stays.
            self.clients_mutex.lockUncancelable(self.rt.io);
            defer self.clients_mutex.unlock(self.rt.io);
            for (self.clients.items) |other| {
                if (other != conn and other.attached != null and other.attached.?.root() == s) return false;
            }
        }
        s.ensureDurable() catch return false;
        var id_buf: [64]u8 = undefined;
        const id = id_buf[0..s.id.len];
        @memcpy(id, s.id);
        if (!self.rt.sessions.evict(s)) return false;
        link.release(id);
        const attach_line = std.json.Stringify.valueAlloc(self.allocator, .{
            .type = "session.attach",
            .payload = .{ .session_id = id },
        }, .{}) catch return false;
        defer self.allocator.free(attach_line);
        if (conn.move_tail) |tail| {
            self.moveConnection(conn, id, &.{ attach_line, tail });
        } else self.moveConnection(conn, id, &.{attach_line});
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

/// A line the worker that receives a moved connection answers with a notice.
pub fn noticeLine(a: Allocator, session_id: []const u8, text: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(a, .{ .type = "_sv.notice", .session_id = session_id, .text = text }, .{});
}

/// The connection whose command runs on this thread (supervised workers).
threadlocal var current_conn: ?*ClientConn = null;

/// Replaces the placeholder `"state":""` in a control frame with `state`.
fn patchState(a: Allocator, frame: []const u8, state: []const u8) ![]u8 {
    const marker = "\"state\":\"\"";
    const at = std.mem.indexOf(u8, frame, marker) orelse return error.InvalidFrame;
    return std.mem.concat(a, u8, &.{ frame[0..at], "\"state\":", state, frame[at + marker.len ..] });
}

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

pub fn listenSocket(io: std.Io, path: []const u8) !std.Io.net.Server {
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
    server.link = null;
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
