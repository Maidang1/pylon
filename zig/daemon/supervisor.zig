//! The `pylond` supervisor owns the home lock, the client socket and the pid
//! file. It runs no session logic: every client connection is bound to one
//! worker process (`pylond --worker-socket ...`) that hosts the engine for the
//! root sessions it claims, and the supervisor records which worker owns which
//! root so a journal never has two writers.
//!
//! Client lines are forwarded one at a time. A worker answers each line with an
//! in-band control frame, which keeps the existing sequential command
//! semantics and lets a worker move a connection without losing order:
//!   `_sv.done`      the line was handled here
//!   `_sv.move`      bind the connection to the owner of `root` (or a fresh
//!                   worker) and send it `lines`
//!   `_sv.delegate`  run `line` once on the owner of `root`, keep the binding
//! Workers also hold a control connection (`_sv.worker`) for ownership claims
//! and notifications. Frames with any other type go to the client unchanged.
const std = @import("std");
const TaskGroup = @import("../core/tasks.zig").TaskGroup;
const frames = @import("../core/protocol/frames.zig");
const atomicWriteFile = @import("../core/fs.zig").atomicWriteFile;

const Allocator = std.mem.Allocator;
const Stream = std.Io.net.Stream;
const eql = std.mem.eql;

/// How long a new worker may take to listen and report in.
const READY_TIMEOUT_MS = 30_000;
/// How long workers get to finish their own orderly shutdown.
const STOP_TIMEOUT_MS = 10_000;
/// Crashed roots restart after 1, 2, 4, 8 and 16 seconds, then stay down
/// until a client opens them again.
const MAX_RESTARTS = 5;
const RESTART_WINDOW_MS = 10 * 60 * 1000;
const control_prefix = "{\"type\":\"_sv.";

pub const Options = struct {
    socket_path: []const u8,
    exe_path: []const u8,
    /// Flags every worker receives (home, workspace, python script, ...).
    worker_args: []const []const u8,
    environ_map: *const std.process.Environ.Map,
    /// Long tasks and inbox wakes are restored by the first worker.
    restore: bool,
};

const Worker = struct {
    id: u64,
    child: std.process.Child,
    pid: std.posix.pid_t,
    socket_path: []u8,
    /// Root this worker was started for; it owns that root before claiming it.
    reserved: ?[]u8 = null,
    /// Roots whose journals this worker writes. Guarded by `Supervisor.mutex`.
    roots: std.ArrayList([]u8) = .empty,
    /// Closed by the reader in `connLoop` once it ends. Guarded by `control_mutex`.
    control: ?Stream = null,
    control_mutex: std.Io.Mutex = .init,
    ready: bool = false,
    exited: bool = false,
    /// How the process ended, for the notice clients get.
    term: ?std.process.Child.Term = null,

    fn owns(self: *const Worker, root: []const u8) bool {
        if (self.exited) return false;
        if (self.reserved) |r| if (eql(u8, r, root)) return true;
        for (self.roots.items) |r| if (eql(u8, r, root)) return true;
        return false;
    }

    /// Unblocks the control reader, which then closes the connection.
    fn shutdownControl(self: *Worker, io: std.Io) void {
        self.control_mutex.lockUncancelable(io);
        defer self.control_mutex.unlock(io);
        if (self.control) |c| c.shutdown(io, .both) catch {};
    }

    fn idle(self: *const Worker) bool {
        return !self.exited and self.reserved == null and self.roots.items.len == 0;
    }
};

const GiveUp = enum { crashed, unloadable };

const Gather = struct {
    id: i64,
    remaining: usize = 0,
    rows: std.ArrayList([]u8) = .empty,
};

const Client = struct {
    sv: *Supervisor,
    id: u64,
    stream: Stream,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    /// Lines received while a previous one is still being handled.
    pending: std.ArrayList([]u8) = .empty,
    awaiting: bool = false,
    closed: bool = false,
    pair: ?Stream = null,
    /// True until `pumpLoop` returned; the client is freed only after that.
    pumping: bool = true,
    worker: ?*Worker = null,
    /// The line the worker is handling, resent if that worker exits idle.
    inflight: ?[]u8 = null,
    /// Connection settings reported by the last worker that moved it.
    state: ?[]u8 = null,
    /// Session the client is attached to, and its root, as its worker reported.
    attached: ?[]u8 = null,
    attached_root: ?[]u8 = null,

    fn io(self: *Client) std.Io {
        return self.sv.io;
    }

    /// Queues a client line, or forwards it at once when the worker is idle.
    fn push(self: *Client, line: []const u8) void {
        const a = self.sv.allocator;
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        if (self.closed) return;
        const dup = a.dupe(u8, line) catch return;
        self.pending.append(a, dup) catch return a.free(dup);
        self.kickLocked();
    }

    /// Sends the next queued line when no line is in flight.
    fn kickLocked(self: *Client) void {
        if (self.awaiting or self.closed or self.pending.items.len == 0) return;
        const pair = self.pair orelse return;
        const line = self.pending.orderedRemove(0);
        if (self.inflight) |old| self.sv.allocator.free(old);
        self.inflight = line;
        if (writeLine(self.io(), pair, line)) {
            self.awaiting = true;
        } else |_| {
            // The pump sees the broken pair and recovers or closes the client.
        }
    }

    fn finished(self: *Client) void {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        self.awaiting = false;
        if (self.inflight) |line| self.sv.allocator.free(line);
        self.inflight = null;
        self.kickLocked();
    }

    /// Replaces the worker connection. `lines` run before anything queued later.
    fn rebind(self: *Client, worker: *Worker, pair: Stream, state: ?[]const u8, lines: []const []const u8) !void {
        const a = self.sv.allocator;
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        self.worker = worker;
        if (state) |s| {
            const dup = try a.dupe(u8, s);
            if (self.state) |old| a.free(old);
            self.state = dup;
        }
        if (self.pair) |old| {
            old.shutdown(self.io(), .both) catch {};
            old.close(self.io());
        }
        self.pair = pair;
        self.awaiting = false;
        try self.pending.ensureUnusedCapacity(a, lines.len);
        var i = lines.len;
        while (i > 0) {
            i -= 1;
            self.pending.insertAssumeCapacity(0, try a.dupe(u8, lines[i]));
        }
        self.kickLocked();
    }

    fn close(self: *Client) void {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        if (self.closed) return;
        self.closed = true;
        self.stream.shutdown(self.io(), .both) catch {};
        if (self.pair) |pair| pair.shutdown(self.io(), .both) catch {};
    }

    fn deinit(self: *Client) void {
        const a = self.sv.allocator;
        for (self.pending.items) |line| a.free(line);
        self.pending.deinit(a);
        if (self.inflight) |line| a.free(line);
        if (self.pair) |pair| pair.close(self.io());
        if (self.state) |s| a.free(s);
        if (self.attached) |s| a.free(s);
        if (self.attached_root) |s| a.free(s);
        self.stream.close(self.io());
        a.destroy(self);
    }
};

pub const Supervisor = struct {
    allocator: Allocator,
    io: std.Io,
    opts: Options,
    token: [32]u8,
    pid_path: []u8,
    worker_dir: []u8,
    server: ?std.Io.net.Server = null,
    listen_fd: std.atomic.Value(std.posix.fd_t) = .init(-1),
    stopping: std.atomic.Value(bool) = .init(false),
    owns_socket: bool = false,
    tasks: TaskGroup,

    /// Guards workers, clients, ownership and the lobby.
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    workers: std.ArrayList(*Worker) = .empty,
    clients: std.ArrayList(*Client) = .empty,
    /// An idle worker that new connections start on.
    lobby: ?*Worker = null,
    next_worker: u64 = 1,
    next_client: u64 = 1,
    /// Recent crash times per root, for the restart backoff.
    crashes: std.StringHashMapUnmanaged(std.ArrayList(i64)) = .empty,
    /// Roots that are not restarted: they crashed too often, or the restarted
    /// worker could not load them. A client opening them clears the entry.
    abandoned: std.StringHashMapUnmanaged(GiveUp) = .empty,
    /// Pending `_sv.roots` requests waiting for worker descriptions.
    gathers: std.ArrayList(*Gather) = .empty,
    next_gather: i64 = 1,

    pub fn init(allocator: Allocator, io: std.Io, opts: Options) !*Supervisor {
        const self = try allocator.create(Supervisor);
        errdefer allocator.destroy(self);
        var secret: [16]u8 = undefined;
        io.random(&secret);
        const pid_path = try std.fmt.allocPrint(allocator, "{s}.pid", .{opts.socket_path});
        errdefer allocator.free(pid_path);
        const dir = std.fs.path.dirname(opts.socket_path) orelse ".";
        const preferred_dir = try std.fmt.allocPrint(allocator, "{s}/pylond-workers", .{dir});
        // Worker socket names add "<pid>-<id>.sock"; on macOS a deep session
        // dir can push that past sockaddr_un's limit even when pylond.sock fits.
        const worker_dir = if (preferred_dir.len + 1 + 24 <= std.Io.net.UnixAddress.max_len)
            preferred_dir
        else blk: {
            allocator.free(preferred_dir);
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(opts.socket_path, &digest, .{});
            const hex = std.fmt.bytesToHex(digest[0..12].*, .lower);
            break :blk try std.fmt.allocPrint(allocator, "/tmp/pylon-workers-{s}", .{&hex});
        };
        errdefer allocator.free(worker_dir);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .opts = opts,
            .token = std.fmt.bytesToHex(secret, .lower),
            .pid_path = pid_path,
            .worker_dir = worker_dir,
            .tasks = TaskGroup.init(io),
        };
        return self;
    }

    /// Call after `listenAndServe` returned and `shutdown` ran.
    pub fn deinit(self: *Supervisor) void {
        const a = self.allocator;
        if (self.server) |*srv| srv.deinit(self.io);
        if (self.owns_socket) {
            std.Io.Dir.cwd().deleteFile(self.io, self.opts.socket_path) catch {};
            std.Io.Dir.cwd().deleteFile(self.io, self.pid_path) catch {};
        }
        for (self.workers.items) |w| {
            if (w.control) |c| c.close(self.io);
            for (w.roots.items) |r| a.free(r);
            w.roots.deinit(a);
            if (w.reserved) |r| a.free(r);
            std.Io.Dir.cwd().deleteFile(self.io, w.socket_path) catch {};
            a.free(w.socket_path);
            a.destroy(w);
        }
        self.workers.deinit(a);
        self.clients.deinit(a);
        self.gathers.deinit(a);
        var it = self.crashes.iterator();
        while (it.next()) |e| {
            a.free(e.key_ptr.*);
            e.value_ptr.deinit(a);
        }
        self.crashes.deinit(a);
        var ab = self.abandoned.keyIterator();
        while (ab.next()) |k| a.free(k.*);
        self.abandoned.deinit(a);
        a.free(self.worker_dir);
        a.free(self.pid_path);
        a.destroy(self);
    }

    /// Async-signal-safe: flags shutdown and unblocks accept().
    pub fn requestStop(self: *Supervisor) void {
        self.stopping.store(true, .release);
        const fd = self.listen_fd.load(.acquire);
        if (fd >= 0) _ = std.c.shutdown(fd, 2);
    }

    pub fn listenAndServe(self: *Supervisor) !void {
        const io = self.io;
        self.server = try @import("server.zig").listenSocket(io, self.opts.socket_path);
        self.owns_socket = true;
        self.listen_fd.store(self.server.?.socket.handle, .release);
        @import("../core/fs.zig").chmodPath(self.allocator, self.opts.socket_path, 0o600);
        _ = try std.Io.Dir.cwd().createDirPathStatus(io, self.worker_dir, .fromMode(0o700));
        self.writePidFile();

        // The first worker restores scheduled jobs and unread inbox wakes, and
        // then serves as the lobby for the first client.
        self.mutex.lockUncancelable(io);
        const first = self.spawnLocked(null, self.opts.restore);
        if (first) |w| self.lobby = w else |err| std.log.err("cannot start a worker: {s}", .{@errorName(err)});
        self.mutex.unlock(io);

        while (!self.stopping.load(.acquire)) {
            var pfd = [_]std.posix.pollfd{.{ .fd = self.server.?.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&pfd, 100) catch 0;
            if (self.stopping.load(.acquire)) break;
            if (ready == 0) continue;
            const stream = self.server.?.accept(io) catch |err| {
                if (self.stopping.load(.acquire)) break;
                std.log.err("accept error: {s}", .{@errorName(err)});
                continue;
            };
            self.tasks.spawn(connLoop, .{ self, stream }) catch stream.close(io);
        }
    }

    /// Disconnects clients, stops workers and waits for every thread.
    pub fn shutdown(self: *Supervisor) void {
        const io = self.io;
        self.requestStop();
        self.mutex.lockUncancelable(io);
        for (self.clients.items) |c| c.close();
        for (self.workers.items) |w| {
            if (!w.exited) std.posix.kill(w.pid, .TERM) catch {};
        }
        const deadline = std.Io.Clock.awake.now(io).addDuration(.fromMilliseconds(STOP_TIMEOUT_MS));
        while (self.liveWorkersLocked() > 0) {
            const now = std.Io.Clock.awake.now(io);
            if (now.compare(.gte, deadline)) break;
            self.cond.waitTimeout(io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch {};
        }
        for (self.workers.items) |w| {
            if (!w.exited) {
                std.log.warn("worker {d} did not stop; killing pid {d}", .{ w.id, w.pid });
                std.posix.kill(w.pid, .KILL) catch {};
            }
        }
        for (self.workers.items) |w| w.shutdownControl(io);
        self.mutex.unlock(io);
        self.tasks.close();
        self.tasks.wait();
    }

    fn liveWorkersLocked(self: *Supervisor) usize {
        var n: usize = 0;
        for (self.workers.items) |w| n += @intFromBool(!w.exited);
        return n;
    }

    fn writePidFile(self: *Supervisor) void {
        var pbuf: [32]u8 = undefined;
        const pid_str = std.fmt.bufPrint(&pbuf, "{d}\n", .{std.c.getpid()}) catch return;
        atomicWriteFile(self.allocator, self.io, self.pid_path, pid_str, .fromMode(0o600)) catch {};
    }

    // ------------------------------------------------------------ workers

    /// Starts a worker. Caller holds `mutex`; the worker reports in later.
    fn spawnLocked(self: *Supervisor, reserved: ?[]const u8, restore: bool) !*Worker {
        const a = self.allocator;
        const id = self.next_worker;
        self.next_worker += 1;
        const socket_path = try std.fmt.allocPrint(a, "{s}/{d}-{d}.sock", .{ self.worker_dir, std.c.getpid(), id });
        errdefer a.free(socket_path);
        if (socket_path.len > std.Io.net.UnixAddress.max_len) return error.NameTooLong;
        var id_buf: [24]u8 = undefined;
        const id_str = try std.fmt.bufPrint(&id_buf, "{d}", .{id});

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(a);
        try argv.appendSlice(a, &.{ self.opts.exe_path, "--worker-socket", socket_path, "--worker-id", id_str, "--supervisor-socket", self.opts.socket_path });
        try argv.appendSlice(a, self.opts.worker_args);
        if (restore) try argv.appendSlice(a, &.{ "--worker-restore", "1" });

        var env = try self.opts.environ_map.clone(a);
        defer env.deinit();
        try env.put("PYLON_WORKER_TOKEN", &self.token);

        const w = try a.create(Worker);
        errdefer a.destroy(w);
        const owned_reserved = if (reserved) |r| try a.dupe(u8, r) else null;
        errdefer if (owned_reserved) |r| a.free(r);
        try self.workers.ensureUnusedCapacity(a, 1);
        const child = try std.process.spawn(self.io, .{
            .argv = argv.items,
            .environ_map = &env,
            .stdin = .ignore,
        });
        w.* = .{ .id = id, .child = child, .pid = child.id.?, .socket_path = socket_path, .reserved = owned_reserved };
        self.workers.appendAssumeCapacity(w);
        self.tasks.spawn(watchWorker, .{ self, w }) catch |err| {
            // Without a watcher nobody reaps it; stop it now.
            std.posix.kill(w.pid, .KILL) catch {};
            _ = w.child.wait(self.io) catch {};
            w.exited = true;
            return err;
        };
        std.log.info("started worker {d} (pid {d}){s}{s}", .{ id, w.pid, if (reserved != null) " for " else "", reserved orelse "" });
        return w;
    }

    fn watchWorker(self: *Supervisor, w: *Worker) void {
        const a = self.allocator;
        const term = w.child.wait(self.io) catch |err| {
            std.log.err("cannot wait for worker {d}: {s}", .{ w.id, @errorName(err) });
            return;
        };
        var lost: std.ArrayList([]u8) = .empty;
        defer lost.deinit(a);
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            w.exited = true;
            w.ready = false;
            w.term = term;
            if (self.lobby == w) self.lobby = null;
            std.mem.swap(std.ArrayList([]u8), &lost, &w.roots);
            if (w.reserved) |r| a.free(r);
            w.reserved = null;
            w.shutdownControl(self.io);
            self.cond.broadcast(self.io);
        }
        if (self.stopping.load(.acquire) or term.success()) {
            // A clean exit is an idle worker leaving; its roots are saved.
            if (term.success()) std.log.info("worker {d} stopped", .{w.id}) else std.log.warn("worker {d} (pid {d}) {f}", .{ w.id, w.pid, term });
            for (lost.items) |r| a.free(r);
            return;
        }
        std.log.warn("worker {d} (pid {d}) {f}; it wrote {d} root session(s)", .{ w.id, w.pid, term, lost.items.len });
        // Its sessions are on disk. Reload each root in a new worker, which
        // also restores scheduled jobs, unless it keeps crashing.
        for (lost.items) |root| {
            const delay = self.restartDelay(root) orelse {
                std.log.warn("session {s} crashed {d} times in 10 minutes; not restarting it", .{ root, MAX_RESTARTS });
                a.free(root);
                continue;
            };
            self.tasks.spawn(restartRoot, .{ self, root, delay }) catch a.free(root);
        }
    }

    /// Milliseconds to wait before reloading `root`, or null to give up.
    fn restartDelay(self: *Supervisor, root: []const u8) ?u64 {
        const a = self.allocator;
        const now = std.Io.Clock.real.now(self.io).toMilliseconds();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const entry = self.crashes.getOrPut(a, root) catch return null;
        if (!entry.found_existing) {
            entry.key_ptr.* = a.dupe(u8, root) catch {
                self.crashes.removeByPtr(entry.key_ptr);
                return null;
            };
            entry.value_ptr.* = .empty;
        }
        const times = entry.value_ptr;
        var i: usize = 0;
        while (i < times.items.len) {
            if (now - times.items[i] > RESTART_WINDOW_MS) _ = times.orderedRemove(i) else i += 1;
        }
        if (times.items.len >= MAX_RESTARTS) {
            self.giveUpLocked(root, .crashed);
            return null;
        }
        const delay = @as(u64, 1000) << @intCast(times.items.len);
        times.append(a, now) catch return null;
        return delay;
    }

    fn giveUpLocked(self: *Supervisor, root: []const u8, why: GiveUp) void {
        const a = self.allocator;
        if (self.abandoned.getPtr(root)) |v| {
            v.* = why;
        } else {
            const key = a.dupe(u8, root) catch return;
            self.abandoned.put(a, key, why) catch a.free(key);
        }
        self.cond.broadcast(self.io);
    }

    /// The worker `root` was assigned to could not load it, e.g. a new chat
    /// that crashed before its first entry was saved. Nobody waits for it.
    fn unavailable(self: *Supervisor, w: *Worker, root: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (w.reserved) |r| if (eql(u8, r, root)) {
            self.allocator.free(r);
            w.reserved = null;
        };
        if (self.ownerLocked(root) == null) self.giveUpLocked(root, .unloadable);
    }

    fn restartRoot(self: *Supervisor, root: []u8, delay_ms: u64) void {
        var waited: u64 = 0;
        while (waited < delay_ms and !self.stopping.load(.acquire)) : (waited += 100)
            self.io.sleep(.fromMilliseconds(100), .awake) catch {};
        if (self.stopping.load(.acquire)) return self.allocator.free(root);
        std.log.info("restarting session {s}", .{root});
        self.ensureRoot(root);
    }

    /// Waits until a restarted worker loaded `root`. A worker that is only
    /// reserved for it may still fail to load it. Null when it was given up.
    fn waitOwner(self: *Supervisor, root: []const u8) ?*Worker {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const deadline = std.Io.Clock.awake.now(self.io).addDuration(.fromMilliseconds(60_000));
        while (true) {
            if (self.ownerLocked(root)) |w| loaded: {
                if (w.reserved) |r| if (eql(u8, r, root)) break :loaded;
                self.waitReadyLocked(w) catch return null;
                return w;
            }
            if (self.abandoned.contains(root) or self.stopping.load(.acquire)) return null;
            if (std.Io.Clock.awake.now(self.io).compare(.gte, deadline)) return null;
            self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch {};
        }
    }

    fn waitReadyLocked(self: *Supervisor, w: *Worker) !void {
        const deadline = std.Io.Clock.awake.now(self.io).addDuration(.fromMilliseconds(READY_TIMEOUT_MS));
        while (!w.ready) {
            if (w.exited) return error.WorkerExited;
            if (self.stopping.load(.acquire)) return error.ShuttingDown;
            if (std.Io.Clock.awake.now(self.io).compare(.gte, deadline)) return error.WorkerTimeout;
            self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch {};
        }
    }

    fn ownerLocked(self: *Supervisor, root: []const u8) ?*Worker {
        for (self.workers.items) |w| if (w.owns(root)) return w;
        return null;
    }

    /// The owner of `root`, or a new worker reserved for it. A null root
    /// asks for a fresh worker that owns nothing yet.
    fn workerFor(self: *Supervisor, root: ?[]const u8) !*Worker {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const w = if (root) |r| self.ownerLocked(r) orelse try self.spawnLocked(r, false) else try self.spawnLocked(null, false);
        try self.waitReadyLocked(w);
        return w;
    }

    fn lobbyWorker(self: *Supervisor) !*Worker {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const w = if (self.lobby) |l| (if (l.idle()) l else null) else null;
        const lobby = w orelse blk: {
            const fresh = try self.spawnLocked(null, false);
            self.lobby = fresh;
            break :blk fresh;
        };
        try self.waitReadyLocked(lobby);
        return lobby;
    }

    /// A worker may write `root` if nobody else owns it. An exclusive claim
    /// (a client attaching) also requires the worker to own no other root,
    /// so every client-opened root gets its own process.
    fn claim(self: *Supervisor, w: *Worker, root: []const u8, exclusive: bool) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.ownerLocked(root)) |owner| {
            if (owner != w) return false;
        } else if (w.reserved != null and exclusive) {
            return false;
        }
        if (exclusive) {
            for (w.roots.items) |r| if (!eql(u8, r, root)) return false;
        }
        for (w.roots.items) |r| if (eql(u8, r, root)) return true;
        const dup = self.allocator.dupe(u8, root) catch return false;
        w.roots.append(self.allocator, dup) catch {
            self.allocator.free(dup);
            return false;
        };
        if (w.reserved) |r| if (eql(u8, r, root)) {
            self.allocator.free(r);
            w.reserved = null;
        };
        if (self.lobby == w) self.lobby = null;
        if (self.abandoned.fetchRemove(root)) |kv| self.allocator.free(kv.key);
        return true;
    }

    /// Asks every other worker to describe its roots and replies with the
    /// merged rows. A worker that does not answer in time is left out.
    fn gatherRoots(self: *Supervisor, requester: *Worker, request_id: i64) void {
        const a = self.allocator;
        var targets: std.ArrayList(*Worker) = .empty;
        defer targets.deinit(a);
        var g: Gather = .{ .id = 0 };
        defer {
            for (g.rows.items) |r| a.free(r);
            g.rows.deinit(a);
        }
        self.mutex.lockUncancelable(self.io);
        for (self.workers.items) |w| {
            if (w != requester and w.ready and w.roots.items.len > 0) targets.append(a, w) catch {};
        }
        g.id = self.next_gather;
        self.next_gather += 1;
        g.remaining = targets.items.len;
        self.gathers.append(a, &g) catch {
            g.remaining = 0;
        };
        self.mutex.unlock(self.io);

        var buf: [64]u8 = undefined;
        const ask = std.fmt.bufPrint(&buf, "{{\"type\":\"_sv.describe\",\"id\":{d}}}", .{g.id}) catch return;
        if (g.remaining > 0) for (targets.items) |w| self.sendControl(w, ask);

        self.mutex.lockUncancelable(self.io);
        const deadline = std.Io.Clock.awake.now(self.io).addDuration(.fromMilliseconds(2_000));
        while (g.remaining > 0 and std.Io.Clock.awake.now(self.io).compare(.lt, deadline))
            self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } }) catch {};
        for (self.gathers.items, 0..) |item, i| if (item == &g) {
            _ = self.gathers.swapRemove(i);
            break;
        };
        self.mutex.unlock(self.io);

        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        out.writer.print("{{\"type\":\"_sv.reply\",\"id\":{d},\"roots\":[", .{request_id}) catch return;
        var first = true;
        for (g.rows.items) |rows| {
            // Each entry is a JSON array of rows; splice their elements.
            const inner = std.mem.trim(u8, rows, " \n");
            if (inner.len <= 2) continue;
            if (!first) out.writer.writeByte(',') catch return;
            out.writer.writeAll(inner[1 .. inner.len - 1]) catch return;
            first = false;
        }
        out.writer.writeAll("]}") catch return;
        self.sendControl(requester, out.written());
    }

    fn collectDescription(self: *Supervisor, id: i64, rows: std.json.Value) void {
        if (rows != .array) return;
        const json = std.json.Stringify.valueAlloc(self.allocator, rows, .{}) catch return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.gathers.items) |g| {
            if (g.id != id) continue;
            g.rows.append(self.allocator, json) catch break;
            g.remaining -|= 1;
            self.cond.broadcast(self.io);
            return;
        }
        self.allocator.free(json);
    }

    fn ownedElsewhere(self: *Supervisor, w: *Worker, root: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const owner = self.ownerLocked(root) orelse return false;
        return owner != w;
    }

    fn release(self: *Supervisor, w: *Worker, root: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (w.roots.items, 0..) |r, i| {
            if (!eql(u8, r, root)) continue;
            self.allocator.free(w.roots.orderedRemove(i));
            return;
        }
    }

    fn sendControl(self: *Supervisor, w: *Worker, line: []const u8) void {
        w.control_mutex.lockUncancelable(self.io);
        defer w.control_mutex.unlock(self.io);
        const c = w.control orelse return;
        writeLine(self.io, c, line) catch {};
    }

    /// Makes sure some worker has `root` loaded, which restores its jobs.
    fn ensureRoot(self: *Supervisor, root: []u8) void {
        defer self.allocator.free(root);
        const w = self.workerFor(root) catch |err| {
            std.log.warn("cannot load session {s}: {s}", .{ root, @errorName(err) });
            return;
        };
        var o = frames.JsonObject.init(self.allocator) catch return;
        defer o.deinit();
        o.str("type", "_sv.load") catch return;
        o.str("root", root) catch return;
        const msg = o.finish() catch return;
        defer self.allocator.free(msg);
        self.sendControl(w, msg);
    }

    fn broadcastControl(self: *Supervisor, from: ?*Worker, line: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        var targets: std.ArrayList(*Worker) = .empty;
        defer targets.deinit(self.allocator);
        for (self.workers.items) |w| {
            if (w != from and w.ready) targets.append(self.allocator, w) catch {};
        }
        self.mutex.unlock(self.io);
        for (targets.items) |w| self.sendControl(w, line);
    }

    fn controlLoop(self: *Supervisor, w: *Worker, reader: *std.Io.Reader) void {
        const a = self.allocator;
        var line_buf: std.Io.Writer.Allocating = .init(a);
        defer line_buf.deinit();
        while (true) {
            const line = readLine(reader, &line_buf) orelse break;
            var parsed = std.json.parseFromSlice(std.json.Value, a, line, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const o = parsed.value.object;
            const t = frames.getStringField(o, "type") orelse continue;
            if (eql(u8, t, "_sv.roots")) {
                self.tasks.spawn(gatherRoots, .{ self, w, frames.getIntField(o, "id") orelse 0 }) catch {};
            } else if (eql(u8, t, "_sv.described")) {
                self.collectDescription(frames.getIntField(o, "id") orelse continue, o.get("rows") orelse continue);
            } else if (eql(u8, t, "_sv.claim") or eql(u8, t, "_sv.owner")) {
                const root = frames.getStringField(o, "root") orelse continue;
                const ok = frames.isValidSessionId(root) and if (eql(u8, t, "_sv.claim"))
                    self.claim(w, root, frames.getBoolField(o, "exclusive") orelse false)
                else
                    self.ownedElsewhere(w, root);
                var reply = frames.JsonObject.init(a) catch continue;
                defer reply.deinit();
                reply.str("type", "_sv.reply") catch continue;
                reply.int("id", frames.getIntField(o, "id") orelse 0) catch continue;
                reply.boolean("ok", ok) catch continue;
                const msg = reply.finish() catch continue;
                defer a.free(msg);
                self.sendControl(w, msg);
            } else if (eql(u8, t, "_sv.release")) {
                if (frames.getStringField(o, "root")) |root| self.release(w, root);
            } else if (eql(u8, t, "_sv.unavailable")) {
                if (frames.getStringField(o, "root")) |root| self.unavailable(w, root);
            } else if (eql(u8, t, "_sv.ensure")) {
                const root = frames.getStringField(o, "root") orelse continue;
                if (!frames.isValidSessionId(root)) continue;
                const dup = a.dupe(u8, root) catch continue;
                self.tasks.spawn(ensureRoot, .{ self, dup }) catch a.free(dup);
            } else if (eql(u8, t, "_sv.config_changed")) {
                self.broadcastControl(w, "{\"type\":\"_sv.reload_config\"}");
            }
        }
    }

    // ------------------------------------------------------------ clients

    /// Reads the first line to tell a worker's control connection from a client.
    fn connLoop(self: *Supervisor, stream: Stream) void {
        const a = self.allocator;
        var read_buf: [16 * 1024]u8 = undefined;
        var sr = stream.reader(self.io, &read_buf);
        var line_buf: std.Io.Writer.Allocating = .init(a);
        defer line_buf.deinit();
        const first = readLine(&sr.interface, &line_buf) orelse return stream.close(self.io);
        if (std.mem.startsWith(u8, first, "{\"type\":\"_sv.worker\"")) {
            const w = self.acceptWorker(stream, first) orelse return stream.close(self.io);
            self.controlLoop(w, &sr.interface);
            // Close it here, not at shutdown: every worker that ever ran
            // would otherwise keep a descriptor open.
            w.control_mutex.lockUncancelable(self.io);
            w.control = null;
            w.control_mutex.unlock(self.io);
            stream.close(self.io);
            return;
        }
        const c = a.create(Client) catch return stream.close(self.io);
        c.* = .{ .sv = self, .id = 0, .stream = stream };
        self.mutex.lockUncancelable(self.io);
        c.id = self.next_client;
        self.next_client += 1;
        const added = if (self.clients.append(a, c)) true else |_| false;
        self.mutex.unlock(self.io);
        if (!added) return c.deinit();
        c.push(first);
        self.tasks.spawn(pumpLoop, .{ self, c }) catch {
            c.pumping = false;
            c.close();
        };
        while (readLine(&sr.interface, &line_buf)) |line| c.push(line);
        c.close();
        self.dropClient(c);
    }

    fn acceptWorker(self: *Supervisor, stream: Stream, first: []const u8) ?*Worker {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, first, .{}) catch return null;
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const token = frames.getStringField(parsed.value.object, "token") orelse return null;
        const id = frames.getIntField(parsed.value.object, "worker") orelse return null;
        if (token.len != self.token.len or !std.crypto.timing_safe.eql([32]u8, token[0..32].*, self.token)) return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.workers.items) |w| {
            w.control_mutex.lockUncancelable(self.io);
            defer w.control_mutex.unlock(self.io);
            if (w.id != id or w.exited or w.control != null) continue;
            w.control = stream;
            w.ready = true;
            self.cond.broadcast(self.io);
            return w;
        }
        return null;
    }

    /// Waits for the pump and frees the client after its reader stopped. The
    /// pump may still be waiting for a worker before it binds a pair.
    fn dropClient(self: *Supervisor, c: *Client) void {
        self.mutex.lockUncancelable(self.io);
        for (self.clients.items, 0..) |item, i| {
            if (item == c) {
                _ = self.clients.swapRemove(i);
                break;
            }
        }
        self.mutex.unlock(self.io);
        c.mutex.lockUncancelable(self.io);
        while (c.pumping) c.cond.waitUncancelable(self.io, &c.mutex);
        c.mutex.unlock(self.io);
        c.deinit();
    }

    fn handoffLine(self: *Supervisor, c: *Client, state: ?[]const u8) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{{\"type\":\"_sv.conn\",\"token\":\"{s}\",\"client\":{d},\"state\":{s}}}", .{ &self.token, c.id, state orelse "null" });
    }

    fn connectWorker(self: *Supervisor, c: *Client, w: *Worker, state: ?[]const u8) !Stream {
        const address = try std.Io.net.UnixAddress.init(w.socket_path);
        const pair = try address.connect(self.io);
        errdefer pair.close(self.io);
        const header = try self.handoffLine(c, state);
        defer self.allocator.free(header);
        try writeLine(self.io, pair, header);
        return pair;
    }

    fn replyError(self: *Supervisor, c: *Client, message: []const u8) void {
        var o = frames.JsonObject.init(self.allocator) catch return;
        defer o.deinit();
        o.str("message", message) catch return;
        const json = o.finish() catch return;
        defer self.allocator.free(json);
        const frame = frames.formatEnvelope(self.allocator, "error", null, 0, json) catch return;
        defer self.allocator.free(frame);
        writeLine(self.io, c.stream, frame) catch {};
    }

    /// Forwards worker output to the client and acts on control frames.
    fn pumpLoop(self: *Supervisor, c: *Client) void {
        const a = self.allocator;
        defer {
            c.mutex.lockUncancelable(self.io);
            if (c.pair) |pair| pair.close(self.io);
            c.pair = null;
            c.pumping = false;
            c.cond.broadcast(self.io);
            c.mutex.unlock(self.io);
        }
        const lobby = self.lobbyWorker() catch |err| {
            self.replyError(c, @errorName(err));
            return c.close();
        };
        const first = self.connectWorker(c, lobby, null) catch |err| {
            self.replyError(c, @errorName(err));
            return c.close();
        };
        c.rebind(lobby, first, null, &.{}) catch return c.close();

        var line_buf: std.Io.Writer.Allocating = .init(a);
        defer line_buf.deinit();
        var out_buf: [16 * 1024]u8 = undefined;
        var out = c.stream.writer(self.io, &out_buf);
        outer: while (true) {
            c.mutex.lockUncancelable(self.io);
            const pair = c.pair;
            const closed = c.closed;
            c.mutex.unlock(self.io);
            if (closed or pair == null) break;
            var read_buf: [16 * 1024]u8 = undefined;
            var pr = pair.?.reader(self.io, &read_buf);
            while (readLine(&pr.interface, &line_buf)) |line| {
                if (!std.mem.startsWith(u8, line, control_prefix)) {
                    out.interface.writeAll(line) catch break :outer;
                    out.interface.writeByte('\n') catch break :outer;
                    if (pr.interface.bufferedLen() == 0) out.interface.flush() catch break :outer;
                    continue;
                }
                out.interface.flush() catch break :outer;
                switch (self.control(c, line, &out.interface)) {
                    .handled => {},
                    .rebound => continue :outer,
                    .failed => break :outer,
                }
            }
            // The worker closed the connection without moving it. If it
            // crashed, reopen the client's session in the restarted worker.
            out.interface.flush() catch {};
            if (self.recover(c, &out.interface)) continue :outer;
            break;
        }
        c.close();
    }

    /// Rebinds a client whose worker died. False when it should disconnect.
    fn recover(self: *Supervisor, c: *Client, out: *std.Io.Writer) bool {
        const a = self.allocator;
        c.mutex.lockUncancelable(self.io);
        const w = c.worker;
        const closed = c.closed;
        c.mutex.unlock(self.io);
        if (closed or self.stopping.load(.acquire)) return false;
        const dead = w orelse return false;
        // The worker may close sockets just before it is reaped.
        self.mutex.lockUncancelable(self.io);
        const deadline = std.Io.Clock.awake.now(self.io).addDuration(.fromMilliseconds(2_000));
        while (!dead.exited and std.Io.Clock.awake.now(self.io).compare(.lt, deadline))
            self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } }) catch {};
        const exited = dead.exited;
        const term = dead.term;
        self.mutex.unlock(self.io);
        if (!exited) return false;
        if (term != null and term.?.success()) {
            // The worker exited idle as this client reached it. Resend the
            // line it never handled to the lobby, which routes it again.
            c.mutex.lockUncancelable(self.io);
            const retry = c.inflight;
            c.inflight = null;
            const state = if (c.state) |s| a.dupe(u8, s) catch null else null;
            c.mutex.unlock(self.io);
            defer if (retry) |line| a.free(line);
            defer if (state) |s| a.free(s);
            const lobby = self.lobbyWorker() catch return false;
            const pair = self.connectWorker(c, lobby, state) catch return false;
            c.rebind(lobby, pair, state, if (retry) |line| &.{line} else &.{}) catch return false;
            return true;
        }

        c.mutex.lockUncancelable(self.io);
        const session = if (c.attached) |s| a.dupe(u8, s) catch null else null;
        const root = if (c.attached_root) |r| a.dupe(u8, r) catch null else null;
        const state = if (c.state) |s| a.dupe(u8, s) catch null else null;
        c.mutex.unlock(self.io);
        defer if (session) |s| a.free(s);
        defer if (root) |r| a.free(r);
        defer if (state) |s| a.free(s);

        var why_buf: [128]u8 = undefined;
        const why = if (term) |t| std.fmt.bufPrint(&why_buf, "{f}", .{t}) catch "stopped" else "stopped";
        if (session != null and root != null) {
            self.notice(out, session.?, "The session process {s}. Reopening the session from its saved history; work in progress was interrupted.", .{why});
            if (self.waitOwner(root.?)) |owner| {
                const pair = self.connectWorker(c, owner, state) catch return false;
                const line = std.json.Stringify.valueAlloc(a, .{ .type = "session.attach", .payload = .{ .session_id = session.? } }, .{}) catch return false;
                defer a.free(line);
                c.rebind(owner, pair, state, &.{line}) catch return false;
                return true;
            }
            self.mutex.lockUncancelable(self.io);
            const gave_up = self.abandoned.get(root.?);
            self.mutex.unlock(self.io);
            if (gave_up == .unloadable)
                self.notice(out, session.?, "The session could not be reopened: no saved history could be loaded. A new chat is saved after its first prompt.", .{})
            else
                self.notice(out, session.?, "The session kept crashing and was not restarted. Open it again with /resume {s}.", .{session.?});
        }
        const lobby = self.lobbyWorker() catch return false;
        const pair = self.connectWorker(c, lobby, state) catch return false;
        c.rebind(lobby, pair, state, &.{}) catch return false;
        return true;
    }

    fn notice(self: *Supervisor, out: *std.Io.Writer, session: []const u8, comptime fmt: []const u8, args: anytype) void {
        const a = self.allocator;
        const text = std.fmt.allocPrint(a, fmt, args) catch return;
        defer a.free(text);
        const json = std.json.Stringify.valueAlloc(a, .{ .text = text }, .{}) catch return;
        defer a.free(json);
        const frame = frames.formatEnvelope(a, "system.notice", session, 0, json) catch return;
        defer a.free(frame);
        out.writeAll(frame) catch return;
        if (frame.len == 0 or frame[frame.len - 1] != '\n') out.writeByte('\n') catch return;
        out.flush() catch {};
    }

    const ControlResult = enum { handled, rebound, failed };

    fn control(self: *Supervisor, c: *Client, line: []const u8, out: *std.Io.Writer) ControlResult {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{}) catch return .handled;
        defer parsed.deinit();
        if (parsed.value != .object) return .handled;
        const o = parsed.value.object;
        const t = frames.getStringField(o, "type") orelse return .handled;
        if (eql(u8, t, "_sv.done")) {
            c.finished();
            return .handled;
        }
        if (eql(u8, t, "_sv.attached")) {
            const session = frames.getStringField(o, "session") orelse return .handled;
            const root = frames.getStringField(o, "root") orelse return .handled;
            const s_dup = self.allocator.dupe(u8, session) catch return .handled;
            const r_dup = self.allocator.dupe(u8, root) catch {
                self.allocator.free(s_dup);
                return .handled;
            };
            c.mutex.lockUncancelable(self.io);
            defer c.mutex.unlock(self.io);
            if (c.attached) |old| self.allocator.free(old);
            if (c.attached_root) |old| self.allocator.free(old);
            c.attached = s_dup;
            c.attached_root = r_dup;
            return .handled;
        }
        const root = frames.getStringField(o, "root");
        const state = stateJson(self.allocator, o) catch return .failed;
        defer if (state) |s| self.allocator.free(s);
        if (eql(u8, t, "_sv.move")) {
            var lines: std.ArrayList([]const u8) = .empty;
            defer lines.deinit(self.allocator);
            if (o.get("lines")) |v| if (v == .array) for (v.array.items) |item| {
                if (item == .string) lines.append(self.allocator, item.string) catch return .failed;
            };
            const w = self.workerFor(root) catch |err| {
                self.replyError(c, @errorName(err));
                c.finished();
                return .handled;
            };
            const pair = self.connectWorker(c, w, state) catch |err| {
                self.replyError(c, @errorName(err));
                c.finished();
                return .handled;
            };
            c.rebind(w, pair, state, lines.items) catch return .failed;
            return .rebound;
        }
        if (eql(u8, t, "_sv.delegate")) {
            const request = frames.getStringField(o, "line") orelse {
                c.finished();
                return .handled;
            };
            self.delegate(c, root, state, request, out) catch |err| self.replyError(c, @errorName(err));
            c.finished();
            return .handled;
        }
        return .handled;
    }

    /// Runs one line on another worker over a temporary connection and
    /// forwards its replies until that worker reports the line handled.
    fn delegate(self: *Supervisor, c: *Client, root: ?[]const u8, state: ?[]const u8, request: []const u8, out: *std.Io.Writer) !void {
        const w = try self.workerFor(root);
        const pair = try self.connectWorker(c, w, state);
        defer {
            pair.shutdown(self.io, .both) catch {};
            pair.close(self.io);
        }
        try writeLine(self.io, pair, request);
        var line_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer line_buf.deinit();
        var read_buf: [16 * 1024]u8 = undefined;
        var pr = pair.reader(self.io, &read_buf);
        while (readLine(&pr.interface, &line_buf)) |line| {
            if (std.mem.startsWith(u8, line, control_prefix)) {
                if (std.mem.startsWith(u8, line, "{\"type\":\"_sv.done\"")) break;
                // The owner does not hand the line on again.
                return error.SessionUnavailable;
            }
            try out.writeAll(line);
            try out.writeByte('\n');
            try out.flush();
        }
    }
};

/// Re-serializes the `state` object of a control frame, if any.
fn stateJson(a: Allocator, o: std.json.ObjectMap) !?[]u8 {
    const v = o.get("state") orelse return null;
    if (v != .object) return null;
    return try std.json.Stringify.valueAlloc(a, v, .{});
}

fn writeLine(io: std.Io, stream: Stream, line: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var w = stream.writer(io, &buf);
    try w.interface.writeAll(line);
    try w.interface.writeByte('\n');
    try w.interface.flush();
}

/// Next non-empty line without its newline, or null at end of stream.
fn readLine(reader: *std.Io.Reader, buf: *std.Io.Writer.Allocating) ?[]const u8 {
    while (true) {
        buf.clearRetainingCapacity();
        const eof = blk: {
            _ = reader.streamDelimiter(&buf.writer, '\n') catch break :blk true;
            reader.toss(1);
            break :blk false;
        };
        const line = std.mem.trim(u8, buf.written(), " \r\t");
        if (line.len > 0) return line;
        if (eof) return null;
    }
}

fn testWorker(a: Allocator, id: u64) !*Worker {
    const w = try a.create(Worker);
    w.* = .{ .id = id, .child = undefined, .pid = 0, .socket_path = try a.dupe(u8, "unused"), .ready = true };
    return w;
}

fn testSupervisor(a: Allocator) !*Supervisor {
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const sv = try Supervisor.init(a, std.testing.io, .{
        .socket_path = "/nonexistent/pylond.sock",
        .exe_path = "pylond",
        .worker_args = &.{},
        .environ_map = &env,
        .restore = false,
    });
    return sv;
}

test "claims keep one writer per root and give each client root its own worker" {
    const t = std.testing;
    const sv = try testSupervisor(t.allocator);
    defer sv.deinit();
    const lobby = try testWorker(t.allocator, 1);
    const other = try testWorker(t.allocator, 2);
    try sv.workers.appendSlice(t.allocator, &.{ lobby, other });
    sv.lobby = lobby;

    // A client opening a root makes the lobby its writer.
    try t.expect(sv.claim(lobby, "alpha", true));
    try t.expect(sv.lobby == null);
    try t.expect(sv.claim(lobby, "alpha", true));
    // Nobody else may write it, and the worker serves no second client root.
    try t.expect(!sv.claim(other, "alpha", false));
    try t.expect(!sv.claim(lobby, "beta", true));
    try t.expect(sv.ownedElsewhere(other, "alpha"));
    try t.expect(!sv.ownedElsewhere(lobby, "alpha"));
    // A copy it creates for another client is registered without exclusivity.
    try t.expect(sv.claim(lobby, "copy", false));
    try t.expect(!sv.claim(other, "copy", true));
    sv.release(lobby, "copy");
    try t.expect(sv.claim(other, "copy", true));
    // A worker reserved for a root accepts only that root exclusively.
    const reserved = try testWorker(t.allocator, 3);
    reserved.reserved = try t.allocator.dupe(u8, "gamma");
    try sv.workers.append(t.allocator, reserved);
    try t.expect(!sv.claim(other, "gamma", false));
    try t.expect(!sv.claim(reserved, "delta", true));
    try t.expect(sv.claim(reserved, "gamma", true));
    try t.expect(reserved.reserved == null);
}

test "a crashing root restarts with growing delays and is given up after five crashes" {
    const t = std.testing;
    const sv = try testSupervisor(t.allocator);
    defer sv.deinit();
    const delays = [_]u64{ 1000, 2000, 4000, 8000, 16000 };
    for (delays) |expected| try t.expectEqual(@as(?u64, expected), sv.restartDelay("root"));
    try t.expectEqual(@as(?u64, null), sv.restartDelay("root"));
    try t.expect(sv.abandoned.contains("root"));
    try t.expectEqual(@as(?u64, 1000), sv.restartDelay("other"));
    // A client opening the root again clears the abandoned mark.
    const w = try testWorker(t.allocator, 1);
    try sv.workers.append(t.allocator, w);
    try t.expect(sv.claim(w, "root", true));
    try t.expect(!sv.abandoned.contains("root"));
}
