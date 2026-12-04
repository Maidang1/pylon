const std = @import("std");
const frames = @import("../protocol/frames.zig");
const shell = @import("../ptc/shell.zig");
const loop = @import("../agent/loop.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Session = @import("../session/session.zig").Session;

const Allocator = std.mem.Allocator;

const MAX_PARALLEL_SUBAGENTS = 4;
const RESULT_TAIL_BYTES = 4 * 1024;

pub const TaskStatus = enum {
    queued,
    running,
    done,
    killed,
    failed,

    pub fn toString(self: TaskStatus) []const u8 {
        return @tagName(self);
    }

    fn active(self: TaskStatus) bool {
        return self == .queued or self == .running;
    }
};

pub const TaskKind = enum { subagent, shell };

pub const Task = struct {
    id: []u8,
    owner: *Session,
    kind: TaskKind,
    name: []u8,
    /// Subagent task description or shell command.
    cmd: []u8,
    background: bool,
    status: TaskStatus = .queued,
    terminal: std.Io.Event = .unset,
    started_ms: i64,
    finished_ms: ?i64 = null,
    /// Subagent final answer, or the tail of a shell command's log.
    result: []u8,
    child: ?*Session = null,
    pgid: std.posix.pid_t = 0,
    log_path: ?[]u8 = null,

    fn deinit(self: *Task, allocator: Allocator) void {
        allocator.free(self.id);
        allocator.free(self.name);
        allocator.free(self.cmd);
        allocator.free(self.result);
        if (self.log_path) |p| allocator.free(p);
        allocator.destroy(self);
    }
};

/// Registry of subagents and background shell commands across all sessions.
pub const RlmScheduler = struct {
    rt: *Runtime,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    tasks: std.ArrayList(*Task) = .empty,
    next_seq: u64 = 1,
    running_subagents: usize = 0,

    pub fn init(rt: *Runtime) RlmScheduler {
        return .{ .rt = rt };
    }

    pub fn deinit(self: *RlmScheduler) void {
        for (self.tasks.items) |t| t.deinit(self.rt.allocator);
        self.tasks.deinit(self.rt.allocator);
    }

    fn lock(self: *RlmScheduler) void {
        self.mutex.lockUncancelable(self.rt.io);
    }

    fn unlock(self: *RlmScheduler) void {
        self.mutex.unlock(self.rt.io);
    }

    /// Wakes waiters so they re-check cancellation (called on interrupt).
    pub fn notify(self: *RlmScheduler) void {
        self.lock();
        self.cond.broadcast(self.rt.io);
        self.unlock();
    }

    fn newTask(self: *RlmScheduler, owner: *Session, kind: TaskKind, prefix: []const u8, name_opt: ?[]const u8, cmd: []const u8, background: bool) !*Task {
        const a = self.rt.allocator;
        self.lock();
        const seq = self.next_seq;
        self.next_seq += 1;
        self.unlock();
        const t = try a.create(Task);
        errdefer a.destroy(t);
        const id = try std.fmt.allocPrint(a, "{s}-{d}", .{ prefix, seq });
        errdefer a.free(id);
        const name = if (name_opt) |n| try a.dupe(u8, n) else try std.fmt.allocPrint(a, "{s}-{d}", .{ if (kind == .shell) "sh" else "worker", seq });
        errdefer a.free(name);
        const cmd_dup = try a.dupe(u8, cmd);
        errdefer a.free(cmd_dup);
        t.* = .{
            .id = id,
            .owner = owner,
            .kind = kind,
            .name = name,
            .cmd = cmd_dup,
            .background = background,
            .started_ms = self.rt.nowMs(),
            .result = try a.dupe(u8, ""),
        };
        return t;
    }

    fn register(self: *RlmScheduler, t: *Task) !void {
        self.lock();
        defer self.unlock();
        try self.tasks.append(self.rt.allocator, t);
    }

    fn findLocked(self: *RlmScheduler, root: *Session, id: []const u8) ?*Task {
        for (self.tasks.items) |t| {
            if (t.owner.root() == root and std.mem.eql(u8, t.id, id)) return t;
        }
        return null;
    }

    fn directChildLocked(self: *RlmScheduler, owner: *Session, id: []const u8) !*Task {
        for (self.tasks.items) |t| {
            if (t.owner == owner and t.kind == .subagent and std.mem.eql(u8, t.id, id)) return t;
        }
        return error.UnknownTask;
    }

    pub fn childSession(self: *RlmScheduler, owner: *Session, id: []const u8) !*Session {
        self.lock();
        defer self.unlock();
        return (try self.directChildLocked(owner, id)).child.?;
    }

    pub fn collect(self: *RlmScheduler, owner: *Session, ids: ?[]const std.json.Value, timeout_ms: i64, token: *shell.CancelToken) ![]u8 {
        if (timeout_ms < 0) return error.InvalidTimeout;
        const io = self.rt.io;
        const a = self.rt.allocator;
        const deadline = std.Io.Clock.awake.now(io).addDuration(.fromMilliseconds(timeout_ms));
        var selected: std.ArrayList(*Task) = .empty;
        defer selected.deinit(a);
        {
            self.lock();
            defer self.unlock();
            if (ids) |values| {
                for (values) |value| {
                    if (value != .string) return error.InvalidTaskId;
                    const t = try self.directChildLocked(owner, value.string);
                    if (std.mem.indexOfScalar(*Task, selected.items, t) == null) try selected.append(a, t);
                }
            } else {
                for (self.tasks.items) |t| {
                    if (t.owner == owner and t.kind == .subagent) try selected.append(a, t);
                }
            }
        }

        if (timeout_ms > 0) wait_all: {
            for (selected.items) |t| {
                while (!t.terminal.isSet()) {
                    if (owner.isCancelled() or token.isCancelled()) return error.Interrupted;
                    const remaining = std.Io.Clock.awake.now(io).durationTo(deadline);
                    if (remaining.nanoseconds <= 0) break :wait_all;
                    // CancelToken does not signal an event, so periodically recheck it.
                    const slice = @min(remaining.nanoseconds, 25 * std.time.ns_per_ms);
                    t.terminal.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromNanoseconds(slice) } }) catch |err| switch (err) {
                        error.Timeout => {},
                        error.Canceled => return error.Interrupted,
                    };
                }
            }
        }

        self.lock();
        defer self.unlock();
        if (owner.isCancelled() or token.isCancelled()) return error.Interrupted;
        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try aw.writer.writeByte('[');
        for (selected.items, 0..) |t, i| {
            if (i > 0) try aw.writer.writeByte(',');
            const obj = try self.taskJsonLocked(t, true);
            defer a.free(obj);
            try aw.writer.writeAll(obj);
        }
        try aw.writer.writeByte(']');
        return aw.toOwnedSlice();
    }

    // ------------------------------------------------------------ subagents

    /// Starts a subagent as a child session running the full agent loop.
    /// Returns the owned task id.
    pub fn spawnSubagent(self: *RlmScheduler, owner: *Session, task_desc: []const u8, name_opt: ?[]const u8, background: bool) ![]u8 {
        const t = try self.newTask(owner, .subagent, "rlm", name_opt, task_desc, background);
        errdefer t.deinit(self.rt.allocator);
        t.child = try self.rt.sessions.createChild(owner, t.name);
        try self.register(t);
        self.rt.tasks.spawn(runSubagent, .{ self, t }) catch {
            self.complete(t, .failed, "daemon is shutting down");
        };
        self.emitUpdates(owner);
        return self.rt.allocator.dupe(u8, t.id);
    }

    /// Runs a `context: fork` skill inside a foreground child session and waits for its result JSON.
    pub fn spawnSkillFork(
        self: *RlmScheduler,
        owner: *Session,
        skill_name: []const u8,
        skill_dir: []const u8,
        rendered_body: []const u8,
    ) ![]u8 {
        const t = try self.newTask(owner, .subagent, "rlm", skill_name, rendered_body, false);
        errdefer t.deinit(self.rt.allocator);
        t.child = try self.rt.sessions.createChild(owner, t.name);
        t.child.?.skill_dir_note = try std.fmt.allocPrint(self.rt.allocator, "Skill directory: {s}", .{skill_dir});
        try self.register(t);
        self.rt.tasks.spawn(runSubagent, .{ self, t }) catch {
            self.complete(t, .failed, "daemon is shutting down");
        };
        self.emitUpdates(owner);
        return self.wait(owner, t.id);
    }

    fn runSubagent(self: *RlmScheduler, t: *Task) void {
        const child = t.child.?;
        // Bounded parallelism across the whole daemon.
        self.lock();
        while (self.running_subagents >= MAX_PARALLEL_SUBAGENTS and t.status == .queued and !t.owner.isCancelled()) {
            self.cond.waitUncancelable(self.rt.io, &self.mutex);
        }
        const go = t.status == .queued and !t.owner.isCancelled();
        if (go) {
            self.running_subagents += 1;
            t.status = .running;
        }
        self.unlock();
        if (!go) return self.complete(t, .killed, "cancelled before start");
        self.emitUpdates(t.owner);

        const outcome: loop.TurnOutcome = if (child.tryBegin()) blk: {
            defer child.end();
            break :blk loop.runTurnBody(child, t.cmd);
        } else .failed;
        child.kernel.stop();

        self.lock();
        self.running_subagents -= 1;
        self.cond.broadcast(self.rt.io);
        self.unlock();

        const text = child.lastTextDup() catch self.rt.allocator.dupe(u8, "") catch return;
        defer self.rt.allocator.free(text);
        self.complete(t, switch (outcome) {
            .completed => .done,
            .interrupted => .killed,
            .failed => .failed,
        }, text);
    }

    /// Runs several subagents concurrently and waits for all of them.
    pub fn gather(self: *RlmScheduler, owner: *Session, items: []const std.json.Value) ![]u8 {
        const a = self.rt.allocator;
        var ids: std.ArrayList([]u8) = .empty;
        defer {
            for (ids.items) |id| a.free(id);
            ids.deinit(a);
        }
        for (items) |item| {
            const desc, const name = switch (item) {
                .string => |s| .{ s, null },
                .object => |o| .{ frames.getStringField(o, "task") orelse return error.MissingTask, frames.getStringField(o, "name") },
                else => return error.InvalidTask,
            };
            try ids.append(a, try self.spawnSubagent(owner, desc, name, false));
        }

        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try aw.writer.writeByte('[');
        for (ids.items, 0..) |id, idx| {
            const res = try self.wait(owner, id);
            defer a.free(res);
            if (idx > 0) try aw.writer.writeByte(',');
            try aw.writer.writeAll(res);
        }
        try aw.writer.writeByte(']');
        return aw.toOwnedSlice();
    }

    /// Blocks until a task finishes (or the caller is interrupted) and
    /// returns its result JSON.
    pub fn wait(self: *RlmScheduler, owner: *Session, id: []const u8) ![]u8 {
        self.lock();
        defer self.unlock();
        const t = self.findLocked(owner.root(), id) orelse return error.UnknownTask;
        while (t.status.active()) {
            if (owner.isCancelled()) return error.Interrupted;
            self.cond.waitUncancelable(self.rt.io, &self.mutex);
        }
        return self.taskJsonLocked(t, true);
    }

    // ------------------------------------------------------- shell commands

    /// Starts a background shell command (already approved by the caller)
    /// writing combined output to a log file. `argv` runs `cmd` (possibly
    /// inside the sandbox). Returns the status JSON.
    pub fn spawnShell(self: *RlmScheduler, owner: *Session, cmd: []const u8, argv: []const []const u8, cwd: []const u8, name_opt: ?[]const u8) ![]u8 {
        const a = self.rt.allocator;
        const t = try self.newTask(owner, .shell, "bg", name_opt, cmd, true);
        errdefer t.deinit(a);
        const artifact_dir = owner.root().artifact_dir;
        try std.Io.Dir.cwd().createDirPath(self.rt.io, artifact_dir);
        const log_path = try std.fmt.allocPrint(a, "{s}/{s}.log", .{ artifact_dir, t.id });
        t.log_path = log_path;

        var log_file = try std.Io.Dir.cwd().createFile(self.rt.io, log_path, .{ .truncate = true });
        defer log_file.close(self.rt.io);
        var child = try std.process.spawn(self.rt.io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
            .stdin = .ignore,
            .stdout = .{ .file = log_file },
            .stderr = .{ .file = log_file },
            .pgid = 0,
        });
        t.pgid = child.id.?;
        t.status = .running;
        self.register(t) catch |err| {
            shell.killGroup(t.pgid);
            _ = child.wait(self.rt.io) catch {};
            return err;
        };
        self.rt.tasks.spawn(waitShell, .{ self, t, child }) catch {
            shell.killGroup(t.pgid);
            _ = child.wait(self.rt.io) catch {};
            self.complete(t, .failed, "daemon is shutting down");
        };
        self.emitUpdates(owner);
        return self.statusJson(owner, t.id);
    }

    fn waitShell(self: *RlmScheduler, t: *Task, child_in: std.process.Child) void {
        var child = child_in;
        const term = child.wait(self.rt.io) catch null;
        const ok = if (term) |tm| switch (tm) {
            .exited => |c| c == 0,
            else => false,
        } else false;
        const tail = self.logTail(t) catch self.rt.allocator.dupe(u8, "") catch return;
        defer self.rt.allocator.free(tail);
        self.complete(t, if (ok) .done else .failed, tail);
    }

    fn logTail(self: *RlmScheduler, t: *Task) ![]u8 {
        const path = t.log_path orelse return self.rt.allocator.dupe(u8, "");
        const data = std.Io.Dir.cwd().readFileAlloc(self.rt.io, path, self.rt.allocator, .limited(16 * 1024 * 1024)) catch return self.rt.allocator.dupe(u8, "");
        defer self.rt.allocator.free(data);
        const start = data.len -| RESULT_TAIL_BYTES;
        return self.rt.allocator.dupe(u8, data[start..]);
    }

    // ------------------------------------------------------------ lifecycle

    fn complete(self: *RlmScheduler, t: *Task, status: TaskStatus, result: []const u8) void {
        const a = self.rt.allocator;
        const dup = a.dupe(u8, result) catch null;
        self.lock();
        // A user kill wins over whatever the task reports afterwards.
        const final = if (t.status == .killed) TaskStatus.killed else status;
        t.status = final;
        t.terminal.set(self.rt.io);
        t.finished_ms = self.rt.nowMs();
        if (dup) |d| {
            a.free(t.result);
            t.result = d;
        }
        t.pgid = 0;
        self.cond.broadcast(self.rt.io);
        const done_json = if (t.background) self.taskJsonLocked(t, false) catch null else null;
        self.unlock();

        self.emitUpdates(t.owner);
        if (done_json) |j| {
            defer a.free(j);
            t.owner.root().emit("bg.task_done", j, false);
        }
    }

    pub fn killTask(self: *RlmScheduler, root: *Session, id: []const u8) bool {
        self.lock();
        const t = self.findLocked(root, id) orelse {
            self.unlock();
            return false;
        };
        if (!t.status.active()) {
            self.unlock();
            return false;
        }
        const was_queued = t.status == .queued;
        t.status = .killed;
        t.terminal.set(self.rt.io);
        const pgid = t.pgid;
        const child = t.child;
        self.cond.broadcast(self.rt.io);
        self.unlock();
        shell.killGroup(pgid);
        if (child) |c| {
            if (!was_queued) c.interrupt();
        }
        self.emitUpdates(t.owner);
        return true;
    }

    /// Whether a task of `root`'s session tree is still queued or running.
    pub fn hasActive(self: *RlmScheduler, root: *Session) bool {
        self.lock();
        defer self.unlock();
        for (self.tasks.items) |t| {
            if (t.owner.root() == root and t.status.active()) return true;
        }
        return false;
    }

    /// Kills every active task of `root`'s session tree.
    pub fn killTree(self: *RlmScheduler, root: *Session) void {
        var ids: std.ArrayList([]u8) = .empty;
        defer {
            for (ids.items) |id| self.rt.allocator.free(id);
            ids.deinit(self.rt.allocator);
        }
        {
            self.lock();
            defer self.unlock();
            for (self.tasks.items) |t| {
                if (t.owner.root() != root or !t.status.active()) continue;
                const id = self.rt.allocator.dupe(u8, t.id) catch continue;
                ids.append(self.rt.allocator, id) catch self.rt.allocator.free(id);
            }
        }
        for (ids.items) |id| _ = self.killTask(root, id);
    }

    pub fn killAll(self: *RlmScheduler) void {
        self.lock();
        defer self.unlock();
        for (self.tasks.items) |t| {
            if (!t.status.active()) continue;
            t.status = .killed;
            t.terminal.set(self.rt.io);
            shell.killGroup(t.pgid);
        }
        self.cond.broadcast(self.rt.io);
    }

    // ----------------------------------------------------------------- json

    pub fn statusJson(self: *RlmScheduler, owner: *Session, id: []const u8) ![]u8 {
        self.lock();
        defer self.unlock();
        const t = self.findLocked(owner.root(), id) orelse return error.UnknownTask;
        if (t.kind == .shell and t.status.active()) {
            const tail = try self.logTail(t);
            self.rt.allocator.free(t.result);
            t.result = tail;
        }
        return self.taskJsonLocked(t, true);
    }

    fn taskJsonLocked(self: *RlmScheduler, t: *Task, full: bool) ![]u8 {
        const end = t.finished_ms orelse self.rt.nowMs();
        var o = try frames.JsonObject.init(self.rt.allocator);
        defer o.deinit();
        try o.str("id", t.id);
        try o.str("name", t.name);
        try o.str("kind", @tagName(t.kind));
        try o.str("status", t.status.toString());
        try o.boolean("ok", t.status == .done);
        try o.int("elapsed_ms", @max(end - t.started_ms, 0));
        if (t.child) |c| {
            try o.str("session_id", c.id);
            try o.int("tokens", @intCast(c.totalTokens()));
        }
        if (t.log_path) |p| try o.str("log", p);
        const shown = if (full) t.result else t.result[0..@min(t.result.len, 240)];
        try o.str(if (t.kind == .subagent) "result" else "output", shown);
        try o.str("summary", t.result[0..@min(t.result.len, 240)]);
        return o.finish();
    }

    pub fn tasksJson(self: *RlmScheduler, root: *Session) ![]u8 {
        const a = self.rt.allocator;
        self.lock();
        defer self.unlock();
        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try aw.writer.writeAll("{\"tasks\":[");
        var first = true;
        for (self.tasks.items) |t| {
            if (t.owner.root() != root or !t.background) continue;
            if (!first) try aw.writer.writeByte(',');
            first = false;
            var o = try frames.JsonObject.init(a);
            defer o.deinit();
            try o.str("id", t.id);
            try o.str("kind", @tagName(t.kind));
            try o.str("name", t.name);
            try o.str("cmd", t.cmd);
            try o.str("status", t.status.toString());
            try o.int("elapsed_ms", @max((t.finished_ms orelse self.rt.nowMs()) - t.started_ms, 0));
            try o.str("summary", t.result[0..@min(t.result.len, 240)]);
            const obj = try o.finish();
            defer a.free(obj);
            try aw.writer.writeAll(obj);
        }
        try aw.writer.writeAll("]}");
        return aw.toOwnedSlice();
    }

    pub fn treeJson(self: *RlmScheduler, root: *Session) ![]u8 {
        const a = self.rt.allocator;
        self.lock();
        defer self.unlock();
        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try aw.writer.writeAll("{\"nodes\":[");
        var first = true;
        for (self.tasks.items) |t| {
            if (t.kind != .subagent or t.owner.root() != root) continue;
            const child = t.child orelse continue;
            if (!first) try aw.writer.writeByte(',');
            first = false;
            const elapsed = @max((t.finished_ms orelse self.rt.nowMs()) - t.started_ms, 0);
            const tokens = child.totalTokens();
            var dur_buf: [32]u8 = undefined;
            var tok_buf: [32]u8 = undefined;
            var o = try frames.JsonObject.init(a);
            defer o.deinit();
            try o.str("id", t.id);
            try o.str("session_id", child.id);
            try o.str("parent_session_id", t.owner.id);
            try o.str("name", t.name);
            try o.str("task", t.cmd);
            try o.str("status", t.status.toString());
            try o.str("duration", std.fmt.bufPrint(&dur_buf, "{d}.{d}s", .{ @divTrunc(elapsed, 1000), @divTrunc(@mod(elapsed, 1000), 100) }) catch "?");
            try o.str("tokens", std.fmt.bufPrint(&tok_buf, "{d}.{d}k", .{ tokens / 1000, (tokens % 1000) / 100 }) catch "?");
            try o.str("result", t.result[0..@min(t.result.len, 2000)]);
            const obj = try o.finish();
            defer a.free(obj);
            try aw.writer.writeAll(obj);
        }
        try aw.writer.writeAll("]}");
        return aw.toOwnedSlice();
    }

    fn emitUpdates(self: *RlmScheduler, owner: *Session) void {
        const r = owner.root();
        if (self.tasksJson(r)) |j| {
            defer self.rt.allocator.free(j);
            r.emit("bg.task_update", j, false);
        } else |_| {}
        if (self.treeJson(r)) |j| {
            defer self.rt.allocator.free(j);
            r.emit("rlm.tree_update", j, false);
        } else |_| {}
    }
};
