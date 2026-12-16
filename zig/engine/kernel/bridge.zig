const std = @import("std");
const spans = @import("../../core/protocol/spans.zig");
const wire = @import("../../core/protocol/tool_events.zig");
const ToolArguments = @import("../extensibility/hooks/tool_use.zig").Invocation.Arguments;
const frames = @import("../../core/protocol/frames.zig");
const Session = @import("../session/session.zig").Session;
const tools = @import("tools.zig");
const process = @import("../../core/process.zig");
const sandbox = @import("../policy/sandbox/sandbox.zig");
const journal = @import("../session/journal.zig");

const Allocator = std.mem.Allocator;

const MAX_HOST_CALLS = 16;
const HOST_CALL_SUMMARY_BYTES = 240;
const HOST_CALL_ERROR_BYTES = 1024;
const STDERR_TAIL_BYTES = 8 * 1024;
/// Output of child processes (they inherit fd 2) kept per exec, streamed to
/// the cell and returned to the model as `subprocess_output`.
const MAX_CHILD_OUTPUT_BYTES = 16 * 1024;
/// Kernel snapshot limits (same as prime-agent): over-cap variables are skipped.
const SNAPSHOT_MAX_BYTES = 256 * 1024 * 1024;
const SNAPSHOT_MAX_VARIABLE_BYTES = 16 * 1024 * 1024;
const SNAPSHOT_TIMEOUT_MS = 300_000;
const SHUTDOWN_SNAPSHOT_TIMEOUT_MS = 10_000;
const SHUTDOWN_GRACE_MS = 2_000;
const STARTUP_TIMEOUT_MS = 30_000;
/// A snapshot that keeps crashing the kernel on restore is abandoned.
const MAX_REVIVE_FAILURES = 2;

const Pending = struct {
    id: []u8,
    kernel_start: u32,
    result: ?[]u8 = null,
};

const InflightCall = struct {
    exec_id: ?[]u8 = null,
    id: []u8,
    token: process.CancelToken = .{},
};

/// Owns one Python PTC kernel process for a session. The kernel is started
/// lazily, restarted after a crash, and speaks NDJSON over its stdin/stdout
/// (the Python side moves user-visible fd 0/1 away from the protocol pipes).
pub const PtcBridge = struct {
    session: *Session,
    allocator: Allocator,
    io: std.Io,

    /// Serializes start/stop/reap.
    start_mutex: std.Io.Mutex = .init,
    /// Serializes writes to the kernel's stdin.
    write_mutex: std.Io.Mutex = .init,
    stdin_file: ?std.Io.File = null,
    child: ?std.process.Child = null,

    /// Guards everything below.
    state_mutex: std.Io.Mutex = .init,
    state_cond: std.Io.Condition = .init,
    /// Process group of the kernel (the sandbox wrapper when sandboxed).
    pid: std.posix.pid_t = 0,
    /// The Python process itself, as reported by its `ready` frame.
    kernel_pid: std.posix.pid_t = 0,
    /// Sandbox the running kernel was started with.
    profile: sandbox.Profile = .none,
    alive: bool = false,
    ready: bool = false,
    readers_running: u8 = 0,
    starts: u32 = 0,
    next_id: u64 = 1,
    pending_execs: std.ArrayList(Pending) = .empty,
    pending_vars: std.ArrayList(Pending) = .empty,
    pending_state: std.ArrayList(Pending) = .empty,
    /// User code ran since the last snapshot.
    dirty: bool = false,
    /// A turn-end snapshot was scheduled and has not finished yet.
    snapshot_pending: bool = false,
    snapshot_disabled: bool = false,
    snapshot_disabled_notified: bool = false,
    revive_failures: std.atomic.Value(u8) = .init(0),
    /// Set when reaping a dead worker so the stderr reader stops even when a
    /// detached descendant still holds the pipe open.
    stderr_stop: std.atomic.Value(bool) = .init(false),
    current_exec: ?[]u8 = null,
    child_output: std.ArrayList(u8) = .empty,
    child_output_dropped: bool = false,
    stderr_tail: std.ArrayList(u8) = .empty,
    inflight: std.ArrayList(*InflightCall) = .empty,

    pub fn init(session: *Session) PtcBridge {
        return .{ .session = session, .allocator = session.allocator, .io = session.rt.io };
    }

    /// Frees bookkeeping; `stop()` must have been called.
    pub fn deinit(self: *PtcBridge) void {
        for (self.pending_execs.items) |p| freePending(self.allocator, p);
        self.pending_execs.deinit(self.allocator);
        for (self.pending_vars.items) |p| freePending(self.allocator, p);
        self.pending_vars.deinit(self.allocator);
        for (self.pending_state.items) |p| freePending(self.allocator, p);
        self.pending_state.deinit(self.allocator);
        if (self.current_exec) |c| self.allocator.free(c);
        self.stderr_tail.deinit(self.allocator);
        self.child_output.deinit(self.allocator);
        self.inflight.deinit(self.allocator);
    }

    fn freePending(allocator: Allocator, p: Pending) void {
        allocator.free(p.id);
        if (p.result) |r| allocator.free(r);
    }

    pub fn isAlive(self: *PtcBridge) bool {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        return self.alive;
    }

    // ------------------------------------------------------------ lifecycle

    pub fn ensureStarted(self: *PtcBridge) !void {
        self.start_mutex.lockUncancelable(self.io);
        defer self.start_mutex.unlock(self.io);
        if (self.isAlive()) return;
        if (self.session.rt.isStopping()) return error.ShuttingDown;
        self.reapLocked();

        const rt = self.session.rt;
        const profile = rt.sandboxProfile(self.session.policy().getMode());
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        // A CLI machine is data. Keep project import paths and Python environment
        // hooks out of the trusted driver and its child worker startup.
        const inner: []const []const u8 = if (self.session.root().factory_cli)
            &.{ "python3", "-I", "-u", rt.paths.python_script }
        else
            &.{ "python3", "-u", rt.paths.python_script };
        const argv = if (profile == .none) inner else blk: {
            // Snapshots are written by the kernel itself.
            try std.Io.Dir.cwd().createDirPath(self.io, self.session.artifact_dir);
            break :blk try sandbox.wrap(arena.allocator(), self.io, rt.sandbox, .{
                .profile = profile,
                .workspace = self.session.workspace.path,
                .extra_writable = self.session.artifact_dir,
            }, inner);
        };
        // A nested daemon may have inherited another session's environment.
        var kernel_env = if (rt.environ_map) |base| try base.clone(arena.allocator()) else null;
        if (kernel_env) |*env| {
            try env.put("PYLON_HOME", rt.paths.home_dir);
            try env.put("RLM_SESSION_ID", self.session.id);
            try env.put("RLM_SESSION_DIR", self.session.artifact_dir);
            try env.put("RLM_HARNESS_STATE_DIR", try std.fs.path.join(arena.allocator(), &.{ self.session.artifact_dir, "harness" }));
            try env.put("RLM_GLOBAL_HARNESS_STATE_DIR", try std.fs.path.join(arena.allocator(), &.{ rt.paths.home_dir, "harness" }));
        }
        const child = try std.process.spawn(self.io, .{
            .argv = argv,
            .environ_map = if (kernel_env) |*env| env else null,
            .cwd = .{ .path = self.session.workspace.path },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            // Own process group: terminal ^C never reaches it, and stop() can
            // kill everything the user's code spawned.
            .pgid = 0,
        });
        const pid = child.id.?;
        {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            self.alive = true;
            self.ready = false;
            self.pid = pid;
            self.kernel_pid = 0;
            self.profile = profile;
            self.readers_running = 2;
            self.stderr_tail.clearRetainingCapacity();
            self.stderr_stop.store(false, .release);
            self.starts += 1;
        }
        self.write_mutex.lockUncancelable(self.io);
        self.stdin_file = child.stdin;
        self.write_mutex.unlock(self.io);
        self.child = child;

        const out = child.stdout.?;
        const err_file = child.stderr.?;
        rt.tasks.spawn(stdoutLoop, .{ self, out }) catch |e| {
            self.readerExited(true);
            self.readerExited(false);
            self.reapLocked();
            return e;
        };
        rt.tasks.spawn(stderrLoop, .{ self, err_file }) catch {
            process.killGroup(pid);
            self.readerExited(false);
        };

        const start_ts = std.Io.Clock.awake.now(self.io);
        var wait_err: ?anyerror = null;
        self.state_mutex.lockUncancelable(self.io);
        while (self.alive and !self.ready) {
            if (self.session.isCancelled()) {
                wait_err = error.Cancelled;
                break;
            }
            if (self.session.rt.isStopping()) {
                wait_err = error.ShuttingDown;
                break;
            }
            const elapsed: u64 = @intCast(@max(start_ts.durationTo(std.Io.Clock.awake.now(self.io)).toMilliseconds(), 0));
            if (elapsed >= STARTUP_TIMEOUT_MS) {
                wait_err = error.KernelStartTimeout;
                break;
            }
            self.state_cond.waitTimeout(self.io, &self.state_mutex, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => {
                    wait_err = error.Cancelled;
                    break;
                },
            };
        }
        const ok = self.alive and self.ready and wait_err == null;
        const starts = self.starts;
        if (wait_err) |err| {
            if (err == error.KernelStartTimeout) {
                const tr = std.mem.trim(u8, self.stderr_tail.items, " \r\n\t");
                if (tr.len > 0) std.log.warn("PTC kernel startup timed out ({s})", .{tr});
            }
        }
        self.state_mutex.unlock(self.io);
        if (wait_err) |err| {
            self.reapLocked();
            return err;
        }
        if (!ok) return error.KernelStartFailed;

        // Revive: put the latest snapshot back before any user code runs.
        var revived: ?[]u8 = null;
        if (self.session.parent == null) {
            revived = self.revive() catch |err| {
                self.reapLocked();
                return err;
            };
        }
        defer if (revived) |r| self.allocator.free(r);

        var o = try frames.JsonObject.init(self.allocator);
        defer o.deinit();
        try o.int("pid", pid);
        try o.boolean("restarted", starts > 1);
        try o.boolean("revived", revived != null);
        try o.str("sandbox", profile.toString());
        if (revived) |line| try self.reportRevive(&o, line);
        const json = try o.finish();
        defer self.allocator.free(json);
        self.session.emitJson(.@"ptc.kernel_started", json, starts > 1 or revived != null);
    }

    fn isSnapshotDisabled(self: *PtcBridge) bool {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        return self.snapshot_disabled;
    }

    fn handleDillMissing(self: *PtcBridge, err_msg: []const u8) bool {
        if (!std.mem.startsWith(u8, err_msg, "dill unavailable")) return false;
        const notify = blk: {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            self.snapshot_disabled = true;
            if (self.snapshot_disabled_notified) break :blk false;
            self.snapshot_disabled_notified = true;
            break :blk true;
        };
        if (notify) {
            self.session.emitEvent(.{ .@"system.notice" = .{ .text = "Python package 'dill' is not installed; kernel snapshots and variable revive are disabled. Install dill to enable them." } }, false);
        }
        return true;
    }

    /// Sends `restore_state` for `kernel-state.dill` and returns the owned
    /// `restore_result` line; null when there is no snapshot to restore.
    /// Caller holds start_mutex.
    fn revive(self: *PtcBridge) !?[]u8 {
        if (self.isSnapshotDisabled()) return null;
        const a = self.allocator;
        const s = self.session;
        const path = try s.kernelFile(a, null, "dill");
        defer a.free(path);
        if (!fileExists(self.io, path)) return null;
        const failures = self.revive_failures.load(.monotonic);
        if (failures >= MAX_REVIVE_FAILURES) {
            if (failures == MAX_REVIVE_FAILURES) {
                _ = self.revive_failures.fetchAdd(1, .monotonic);
                s.queueNotice("[pylon] The Python kernel snapshot crashed the kernel twice while being restored, so it was abandoned: the kernel started empty and earlier variables are gone.");
            }
            return null;
        }
        const manifest = try s.kernelFile(a, null, "json");
        defer a.free(manifest);
        const id = try std.fmt.allocPrint(a, "restore-{d}", .{self.takeId()});
        defer a.free(id);
        var o = try frames.JsonObject.init(a);
        defer o.deinit();
        try o.str("type", "restore_state");
        try o.str("id", id);
        try o.str("path", path);
        try o.str("manifest_path", manifest);
        try o.int("max_bytes", SNAPSHOT_MAX_BYTES);
        try o.int("max_variable_bytes", SNAPSHOT_MAX_VARIABLE_BYTES);
        const req = try o.finish();
        defer a.free(req);
        const line = self.request(&self.pending_state, id, req, SNAPSHOT_TIMEOUT_MS) orelse {
            _ = self.revive_failures.fetchAdd(1, .monotonic);
            return error.ReviveFailed;
        };
        var parsed = std.json.parseFromSlice(std.json.Value, a, line, .{}) catch {
            a.free(line);
            s.queueNotice("[pylon] Failed to restore the Python kernel snapshot (invalid response); the kernel started empty and earlier variables are gone.");
            s.emitEvent(.{ .@"system.notice" = .{ .text = "Python kernel snapshot could not be restored (invalid response); kernel started empty." } }, false);
            return null;
        };
        defer parsed.deinit();
        const ok = parsed.value == .object and (frames.getBoolField(parsed.value.object, "ok") orelse false);
        if (!ok) {
            const err_msg = if (parsed.value == .object)
                (frames.getStringField(parsed.value.object, "error") orelse "unknown error")
            else
                "invalid response";
            if (!self.handleDillMissing(err_msg)) {
                const ui_msg = std.fmt.allocPrint(a, "Python kernel snapshot could not be restored ({s}); kernel started empty.", .{err_msg}) catch null;
                if (ui_msg) |m| {
                    defer a.free(m);
                    s.emitEvent(.{ .@"system.notice" = .{ .text = m } }, false);
                }
            }
            const dev_msg = std.fmt.allocPrint(a, "[pylon] Failed to restore the Python kernel snapshot ({s}); the kernel started empty and earlier variables are gone.", .{err_msg}) catch null;
            if (dev_msg) |m| {
                defer a.free(m);
                s.queueNotice(m);
            }
            a.free(line);
            return null;
        }
        self.revive_failures.store(0, .monotonic);
        return line;
    }

    /// Adds `restored` / `skipped` to the kernel_started payload and tells
    /// the model what came back (invariant: its beliefs match the kernel).
    fn reportRevive(self: *PtcBridge, o: *frames.JsonObject, line: []const u8) !void {
        const a = self.allocator;
        var parsed = try std.json.parseFromSlice(std.json.Value, a, line, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;

        var restored: std.Io.Writer.Allocating = .init(a);
        defer restored.deinit();
        var skipped: std.Io.Writer.Allocating = .init(a);
        defer skipped.deinit();
        var restored_json: std.Io.Writer.Allocating = .init(a);
        defer restored_json.deinit();
        var skipped_json: std.Io.Writer.Allocating = .init(a);
        defer skipped_json.deinit();
        try restored_json.writer.writeByte('[');
        try skipped_json.writer.writeByte('[');
        var n_restored: usize = 0;
        if (obj.get("restored")) |v| {
            if (v == .array) {
                for (v.array.items) |name| {
                    if (name != .string) continue;
                    if (n_restored > 0) {
                        try restored.writer.writeAll(", ");
                        try restored_json.writer.writeByte(',');
                    }
                    n_restored += 1;
                    try restored.writer.writeAll(name.string);
                    try frames.writeJsonString(&restored_json.writer, name.string);
                }
            }
        }
        var n_skipped: usize = 0;
        inline for (.{ "failed", "unsaved" }) |key| {
            if (obj.get(key)) |v| {
                if (v == .array) {
                    for (v.array.items) |item| {
                        if (item != .object) continue;
                        const name = frames.getStringField(item.object, "name") orelse continue;
                        const reason = frames.getStringField(item.object, "reason") orelse "";
                        if (n_skipped > 0) {
                            try skipped.writer.writeAll(", ");
                            try skipped_json.writer.writeByte(',');
                        }
                        n_skipped += 1;
                        try skipped.writer.print("{s} ({s})", .{ name, reason[0..@min(reason.len, 80)] });
                        try frames.writeJsonString(&skipped_json.writer, name);
                    }
                }
            }
        }
        try restored_json.writer.writeByte(']');
        try skipped_json.writer.writeByte(']');
        try o.raw("restored", restored_json.written());
        try o.raw("skipped", skipped_json.written());

        const notice = try std.fmt.allocPrint(a, "[pylon] The Python kernel was restarted and restored from its latest snapshot. Restored: {s}. Not restored: {s}. Effects of code that ran after that snapshot are lost.", .{ if (restored.written().len > 0) restored.written() else "nothing", if (skipped.written().len > 0) skipped.written() else "nothing" });
        defer a.free(notice);
        self.session.queueNotice(notice);
    }

    /// Waits for reader threads to finish and reaps the process.
    /// Caller holds start_mutex.
    fn reapLocked(self: *PtcBridge) void {
        self.state_mutex.lockUncancelable(self.io);
        // A surviving subprocess can keep stderr open after the worker exits.
        process.killGroup(self.pid);
        self.stderr_stop.store(true, .release);
        while (self.readers_running > 0) self.state_cond.waitUncancelable(self.io, &self.state_mutex);
        self.pid = 0;
        self.state_mutex.unlock(self.io);

        self.write_mutex.lockUncancelable(self.io);
        self.stdin_file = null;
        self.write_mutex.unlock(self.io);
        if (self.child) |*ch| {
            _ = ch.wait(self.io) catch {};
            self.child = null;
        }
    }

    pub fn stop(self: *PtcBridge) void {
        self.stopInner(true);
    }

    pub fn stopDiscard(self: *PtcBridge) void {
        self.stopInner(false);
    }

    fn stopInner(self: *PtcBridge, flush_snapshot: bool) void {
        if (flush_snapshot) {
            // Do not lose what ran since the last snapshot (prime-agent's dispose flush).
            self.waitSnapshot();
            if (self.session.parent == null and self.isDirty() and self.isAlive()) self.snapshotNowTimeout(SHUTDOWN_SNAPSHOT_TIMEOUT_MS) catch |err|
                std.log.warn("final kernel snapshot failed for {s}: {s}", .{ self.session.id, @errorName(err) });
        }

        self.start_mutex.lockUncancelable(self.io);
        defer self.start_mutex.unlock(self.io);
        defer {
            self.state_mutex.lockUncancelable(self.io);
            self.dirty = false;
            self.state_mutex.unlock(self.io);
        }
        if (!flush_snapshot) self.revive_failures.store(0, .monotonic);
        if (self.child == null) return;
        self.sendRawLine("{\"type\":\"shutdown\",\"id\":\"shutdown\"}") catch {};
        const deadline = std.Io.Clock.Timestamp.fromNow(self.io, .{ .clock = .awake, .raw = .fromMilliseconds(SHUTDOWN_GRACE_MS) });
        self.state_mutex.lockUncancelable(self.io);
        while (self.alive and deadline.durationFromNow(self.io).raw.nanoseconds > 0) {
            self.waitForStateChange(deadline);
        }
        for (self.inflight.items) |c| c.token.cancel();
        self.state_cond.broadcast(self.io);
        self.state_mutex.unlock(self.io);
        self.reapLocked();
    }

    /// Interrupts running user code (SIGINT → KeyboardInterrupt) and cancels
    /// every in-flight host call (killing their shell process groups).
    ///
    /// The kernel ignores SIGINT until a cell is actually executing, so an
    /// `interrupt` frame naming the exec id follows: it cancels a cell that is
    /// still queued and re-raises the interrupt if the signal was dropped.
    pub fn interrupt(self: *PtcBridge) void {
        var exec_id: ?[]u8 = null;
        defer if (exec_id) |e| self.allocator.free(e);
        self.state_mutex.lockUncancelable(self.io);
        const pid = if (self.kernel_pid > 0) self.kernel_pid else self.pid;
        const running = self.alive and self.current_exec != null;
        if (running) exec_id = self.allocator.dupe(u8, self.current_exec.?) catch null;
        for (self.inflight.items) |c| c.token.cancel();
        self.state_cond.broadcast(self.io);
        self.state_mutex.unlock(self.io);
        if (running and pid > 0) std.posix.kill(pid, .INT) catch {};
        const id = exec_id orelse return;
        var o = frames.JsonObject.init(self.allocator) catch return;
        defer o.deinit();
        o.str("type", "interrupt") catch return;
        o.str("id", id) catch return;
        const line = o.finish() catch return;
        defer self.allocator.free(line);
        self.sendRawLine(line) catch {};
    }

    fn sendRawLine(self: *PtcBridge, json_line: []const u8) !void {
        self.write_mutex.lockUncancelable(self.io);
        defer self.write_mutex.unlock(self.io);
        const f = self.stdin_file orelse return error.NotRunning;
        var buf: [4096]u8 = undefined;
        var fw = f.writer(self.io, &buf);
        try fw.interface.writeAll(json_line);
        try fw.interface.writeByte('\n');
        try fw.interface.flush();
    }

    // ------------------------------------------------------------ requests

    /// Runs code on the kernel and returns the owned `exec_result` JSON. Also
    /// emits `ptc.exec_start` / `ptc.exec_end`. Never fails because the
    /// kernel crashed: that is reported as a failed result.
    pub fn exec(self: *PtcBridge, code: []const u8) ![]u8 {
        return self.execWithSpan(code, null);
    }

    pub fn execWithSpan(self: *PtcBridge, code: []const u8, tool_span_id: ?spans.Id) ![]u8 {
        // Direct Python execution has no serving model. A metadata-only read
        // follows the current session without refreshing any credential.
        var settings = self.session.rt.providerSettings(self.session.launchOptions() orelse .{}, false) catch
            return self.execWithMedia(code, tool_span_id, false);
        defer settings.deinit(self.allocator);
        return self.execWithMedia(code, tool_span_id, settings.provider == .google);
    }

    pub fn execWithMedia(self: *PtcBridge, code: []const u8, tool_span_id: ?spans.Id, native_video: bool) ![]u8 {
        const id = try std.fmt.allocPrint(self.allocator, "exec-{x}-{d}", .{ @as(u64, @intCast(@max(self.session.rt.nowMs(), 0))), self.takeId() });
        defer self.allocator.free(id);
        {
            const json = try frames.encodePayload(self.allocator, wire.ExecStart{ .id = id, .code = code });
            defer self.allocator.free(json);
            self.session.emitJson(.@"ptc.exec_start", json, true);
        }

        const children_before = self.session.spawned_subagents.load(.monotonic);
        const raw = self.execInner(id, code, tool_span_id, native_video) catch |err| blk: {
            const tail = self.stderrTailDup() catch try self.allocator.dupe(u8, "");
            defer self.allocator.free(tail);
            const msg = try std.fmt.allocPrint(self.allocator, "Python kernel unavailable ({s}). It restarts on the next run and restores the variables of its latest snapshot; anything newer is lost.\n{s}", .{ @errorName(err), tail });
            defer self.allocator.free(msg);
            break :blk try failedResult(self.allocator, id, msg);
        };
        const spawned = self.session.spawned_subagents.load(.monotonic) - children_before;
        const result = self.withExecDetails(raw, spawned) catch raw;
        errdefer self.allocator.free(result);
        {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            self.dirty = true;
        }
        // Image bytes belong to the tool result in model history. Do not
        // duplicate them into every client's execution event or trace.
        if (std.mem.indexOf(u8, result, "\"display_images\"") != null) {
            var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, result, .{});
            defer parsed.deinit();
            const obj = &parsed.value.object;
            var visible: std.ArrayList(std.json.Value) = .empty;
            if (obj.get("display_images")) |images| {
                if (images == .array) {
                    // ACP advertises images only. Keep videos in the model
                    // result, with just a count on the public exec event.
                    const a = parsed.arena.allocator();
                    for (images.array.items) |url| {
                        if (url == .string and std.mem.startsWith(u8, url.string, "data:image/")) try visible.append(a, url);
                    }
                    if (visible.items.len > 0) {
                        try obj.put(a, "image_count", .{ .integer = @intCast(visible.items.len) });
                        const rt = self.session.rt;
                        if (rt.publish_images_fn) |send| send(rt.publish_ctx, self.session.id, id, visible.items);
                    }
                    const videos = images.array.items.len - visible.items.len;
                    if (videos > 0) try obj.put(a, "video_count", .{ .integer = @intCast(videos) });
                }
                _ = obj.orderedRemove("display_images");
            }
            const event = try frames.stringifyValue(self.allocator, parsed.value);
            defer self.allocator.free(event);
            self.session.emitJsonWithImages(.@"ptc.exec_end", event, true, visible.items);
        } else self.session.emitJson(.@"ptc.exec_end", result, true);
        return result;
    }

    // ------------------------------------------------------------ snapshots

    pub fn isDirty(self: *PtcBridge) bool {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        return self.dirty;
    }

    /// Blocks until a scheduled turn-end snapshot has finished.
    pub fn waitSnapshot(self: *PtcBridge) void {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        while (self.snapshot_pending) self.state_cond.waitUncancelable(self.io, &self.state_mutex);
    }

    /// Turn end: snapshots in the background when user code ran. The kernel's
    /// command queue is serial, so a following exec runs after the snapshot.
    pub fn scheduleSnapshot(self: *PtcBridge) void {
        {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            if (!self.dirty or !self.alive or self.snapshot_pending) return;
            self.snapshot_pending = true;
        }
        self.session.rt.tasks.spawn(snapshotTask, .{self}) catch {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            self.snapshot_pending = false;
            self.state_cond.broadcast(self.io);
        };
    }

    fn snapshotTask(self: *PtcBridge) void {
        defer {
            self.state_mutex.lockUncancelable(self.io);
            self.snapshot_pending = false;
            self.state_cond.broadcast(self.io);
            self.state_mutex.unlock(self.io);
        }
        self.snapshotNow() catch |err|
            std.log.warn("kernel snapshot failed for {s}: {s}", .{ self.session.id, @errorName(err) });
    }

    /// Writes the namespace to `kernel-state.dill` / `.json` (the worker
    /// stages both files and renames them into place) and clears `dirty`.
    pub fn snapshotNow(self: *PtcBridge) !void {
        return self.snapshotNowTimeout(SNAPSHOT_TIMEOUT_MS);
    }

    fn snapshotNowTimeout(self: *PtcBridge, timeout_ms: i64) !void {
        if (self.session.rt.paths.temporary_state != null) return;
        if (self.isSnapshotDisabled()) {
            self.state_mutex.lockUncancelable(self.io);
            self.dirty = false;
            self.state_mutex.unlock(self.io);
            return;
        }
        if (!self.isAlive()) return error.NotRunning;
        const a = self.allocator;
        const s = self.session;
        std.Io.Dir.cwd().createDirPath(self.io, s.artifact_dir) catch {};
        const path = try s.kernelFile(a, null, "dill");
        defer a.free(path);
        const manifest = try s.kernelFile(a, null, "json");
        defer a.free(manifest);
        const id = try std.fmt.allocPrint(a, "snap-{d}", .{self.takeId()});
        defer a.free(id);
        var o = try frames.JsonObject.init(a);
        defer o.deinit();
        try o.str("type", "snapshot_state");
        try o.str("id", id);
        try o.str("path", path);
        try o.str("manifest_path", manifest);
        try o.int("max_bytes", SNAPSHOT_MAX_BYTES);
        try o.int("max_variable_bytes", SNAPSHOT_MAX_VARIABLE_BYTES);
        const req = try o.finish();
        defer a.free(req);
        const line = self.request(&self.pending_state, id, req, timeout_ms) orelse return error.SnapshotFailed;
        defer a.free(line);
        var parsed = try std.json.parseFromSlice(std.json.Value, a, line, .{});
        defer parsed.deinit();
        if (parsed.value != .object or !(frames.getBoolField(parsed.value.object, "ok") orelse false)) {
            const err_msg = if (parsed.value == .object) frames.getStringField(parsed.value.object, "error") orelse "" else "";
            _ = self.handleDillMissing(err_msg);
            std.log.warn("kernel snapshot of {s} failed: {s}", .{ s.id, err_msg });
            return error.SnapshotFailed;
        }
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        self.dirty = false;
        self.revive_failures.store(0, .monotonic);
    }

    /// Bind the request to the running worker while holding state_mutex.
    fn addPendingLocked(self: *PtcBridge, list: *std.ArrayList(Pending), id: []const u8) !void {
        const owned = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(owned);
        try list.append(self.allocator, .{ .id = owned, .kernel_start = self.starts });
    }

    /// Sends one request and waits for its reply (null on timeout or when
    /// the kernel dies).
    fn request(self: *PtcBridge, list: *std.ArrayList(Pending), id: []const u8, req: []const u8, timeout_ms: i64) ?[]u8 {
        {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            self.addPendingLocked(list, id) catch return null;
        }
        self.sendRawLine(req) catch {
            self.dropPending(list, id);
            return null;
        };
        return self.waitPending(list, id, timeout_ms);
    }

    /// Caller holds state_mutex and rechecks its predicate after every wake,
    /// including timeout, with the mutex held again.
    fn waitForStateChange(self: *PtcBridge, deadline: std.Io.Clock.Timestamp) void {
        const previous = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(previous);
        self.state_cond.waitTimeout(self.io, &self.state_mutex, .{ .deadline = deadline }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => unreachable,
        };
    }

    /// Takes a reply or retires the request when its worker exits or its deadline expires.
    fn waitPending(self: *PtcBridge, list: *std.ArrayList(Pending), id: []const u8, timeout_ms: ?i64) ?[]u8 {
        const deadline: ?std.Io.Clock.Timestamp = if (timeout_ms) |ms| .fromNow(self.io, .{ .clock = .awake, .raw = .fromMilliseconds(ms) }) else null;
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        while (true) {
            const idx = for (list.items, 0..) |p, i| {
                if (std.mem.eql(u8, p.id, id)) break i;
            } else return null;
            // A replacement worker may already be alive by the time we reacquire the mutex.
            const pending = list.items[idx];
            const kernel_exited = !self.alive or self.starts != pending.kernel_start;
            const expired = if (deadline) |d| d.durationFromNow(self.io).raw.nanoseconds <= 0 else false;
            if (pending.result != null or kernel_exited or expired) {
                const taken = list.orderedRemove(idx);
                self.allocator.free(taken.id);
                return taken.result;
            }
            if (deadline) |d| self.waitForStateChange(d) else self.state_cond.waitUncancelable(self.io, &self.state_mutex);
        }
    }

    /// Adds host-side measurements to the kernel's `exec_result`. Takes ownership of `raw`.
    fn withExecDetails(self: *PtcBridge, raw: []u8, spawned: u64) ![]u8 {
        var captured: std.Io.Writer.Allocating = .init(self.allocator);
        defer captured.deinit();
        {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            try captured.writer.writeAll(self.child_output.items);
            if (self.child_output_dropped) try captured.writer.writeAll("...(subprocess output truncated)\n");
        }
        const close = std.mem.lastIndexOfScalar(u8, raw, '}') orelse return raw;
        const head = std.mem.trimEnd(u8, raw[0..close], " \t\r\n");
        if (head.len == 0) return raw;

        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();
        try aw.writer.writeAll(head);
        if (head[head.len - 1] != '{') try aw.writer.writeByte(',');
        try aw.writer.print("\"spawned_subagents\":{d}", .{spawned});
        if (captured.written().len > 0) {
            try aw.writer.writeAll(",\"subprocess_output\":");
            try frames.writeJsonString(&aw.writer, captured.written());
        }
        try aw.writer.writeAll(raw[close..]);
        const out = try aw.toOwnedSlice();
        self.allocator.free(raw);
        return out;
    }

    fn takeId(self: *PtcBridge) u64 {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        const n = self.next_id;
        self.next_id += 1;
        return n;
    }

    /// Restarts a running kernel whose sandbox no longer matches the
    /// permission mode. Its variables come back from the snapshot taken on stop.
    fn applyProfile(self: *PtcBridge) void {
        const s = self.session;
        const mode = s.policy().getMode();
        const want = s.rt.sandboxProfile(mode);
        {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            if (!self.alive or self.profile == want) return;
        }
        self.stop();
        const how = switch (want) {
            .none => "without a sandbox",
            .read_only => "in a read-only sandbox (the workspace cannot be written)",
            .workspace_write => "in a sandbox (workspace writable except .git, no network)",
        };
        const lost = if (s.parent != null)
            " Its variables were cleared."
        else if (self.isSnapshotDisabled())
            " Its variables are lost because dill is not installed."
        else
            "";
        const msg = std.fmt.allocPrint(self.allocator, "[pylon] Permission mode is now '{s}', so the Python kernel was restarted {s}.{s}", .{ mode.toString(), how, lost }) catch return;
        defer self.allocator.free(msg);
        s.queueNotice(msg);
    }

    fn execInner(self: *PtcBridge, id: []const u8, code: []const u8, tool_span_id: ?spans.Id, native_video: bool) ![]u8 {
        self.applyProfile();
        try self.ensureStarted();
        {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            try self.addPendingLocked(&self.pending_execs, id);
            if (self.current_exec) |c| self.allocator.free(c);
            self.current_exec = self.allocator.dupe(u8, id) catch null;
            self.child_output.clearRetainingCapacity();
            self.child_output_dropped = false;
        }
        defer {
            self.state_mutex.lockUncancelable(self.io);
            if (self.current_exec) |c| self.allocator.free(c);
            self.current_exec = null;
            self.state_mutex.unlock(self.io);
        }

        // Session.interrupt() triggers the cancel flag before interrupting the
        // kernel: either it saw current_exec above, or the flag is visible here.
        if (self.session.isCancelled()) {
            self.dropPending(&self.pending_execs, id);
            return failedResult(self.allocator, id, "KeyboardInterrupt: execution interrupted by user");
        }

        errdefer self.dropPending(&self.pending_execs, id);
        var o = try frames.JsonObject.init(self.allocator);
        defer o.deinit();
        try o.str("type", "exec");
        try o.str("id", id);
        if (native_video) try o.boolean("native_video", true);
        if (tool_span_id) |span_id| try o.int("tool_span_id", @intCast(span_id));
        try o.str("code", code);
        const req = try o.finish();
        defer self.allocator.free(req);
        self.sendRawLine(req) catch return error.KernelDied;
        return self.waitPending(&self.pending_execs, id, null) orelse error.KernelDied;
    }

    fn dropPending(self: *PtcBridge, list: *std.ArrayList(Pending), id: []const u8) void {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        for (list.items, 0..) |p, idx| {
            if (!std.mem.eql(u8, p.id, id)) continue;
            freePending(self.allocator, list.orderedRemove(idx));
            return;
        }
    }

    pub fn loadSkills(self: *PtcBridge, packages: []const u8) ![]u8 {
        self.applyProfile();
        try self.ensureStarted();
        const id = try self.allocator.print("skills-{d}", .{self.takeId()});
        defer self.allocator.free(id);
        var o = try frames.JsonObject.init(self.allocator);
        defer o.deinit();
        try o.str("type", "load_skills");
        try o.str("id", id);
        try o.raw("packages", packages);
        const req = try o.finish();
        defer self.allocator.free(req);
        return self.request(&self.pending_state, id, req, SNAPSHOT_TIMEOUT_MS) orelse error.PythonSkillLoadFailed;
    }

    pub fn bashActivity(self: *PtcBridge, p: @import("../../core/protocol/commands.zig").KernelBash) ![]u8 {
        const id = try self.allocator.print("bash-{d}", .{self.takeId()});
        defer self.allocator.free(id);
        const req = try std.json.Stringify.valueAlloc(self.allocator, .{
            .type = "bash_activity",
            .id = id,
            .action = p.action,
            .activityId = p.activity_id,
            .lines = p.lines,
        }, .{});
        defer self.allocator.free(req);
        return self.request(&self.pending_state, id, req, 3_000) orelse error.KernelBashRequestFailed;
    }

    pub fn inspectVars(self: *PtcBridge) ![]u8 {
        if (!self.isAlive()) return self.allocator.dupe(u8, "{\"vars\":[]}");
        const id = try std.fmt.allocPrint(self.allocator, "vars-{d}", .{self.takeId()});
        defer self.allocator.free(id);
        var o = try frames.JsonObject.init(self.allocator);
        defer o.deinit();
        try o.str("type", "inspect_vars");
        try o.str("id", id);
        const req = try o.finish();
        defer self.allocator.free(req);
        {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            try self.addPendingLocked(&self.pending_vars, id);
        }
        self.sendRawLine(req) catch {
            self.dropPending(&self.pending_vars, id);
            return self.allocator.dupe(u8, "{\"vars\":[]}");
        };
        return self.waitPending(&self.pending_vars, id, null) orelse self.allocator.dupe(u8, "{\"vars\":[]}");
    }

    pub fn stderrTailDup(self: *PtcBridge) ![]u8 {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        return self.allocator.dupe(u8, self.stderr_tail.items);
    }

    // -------------------------------------------------------------- readers

    fn readerExited(self: *PtcBridge, is_stdout: bool) void {
        {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            if (is_stdout) {
                self.alive = false;
                for (self.inflight.items) |c| c.token.cancel();
            }
            self.readers_running -= 1;
            self.state_cond.broadcast(self.io);
        }
        // Host calls of a dead kernel may be waiting for approval.
        if (is_stdout) self.session.wakeApprovals();
    }

    fn stdoutLoop(self: *PtcBridge, file: std.Io.File) void {
        defer self.readerExited(true);
        var read_buf: [16 * 1024]u8 = undefined;
        var fr = file.reader(self.io, &read_buf);
        var line_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer line_buf.deinit();
        while (true) {
            line_buf.clearRetainingCapacity();
            const eof = blk: {
                _ = fr.interface.streamDelimiter(&line_buf.writer, '\n') catch break :blk true;
                fr.interface.toss(1);
                break :blk false;
            };
            const trimmed = std.mem.trim(u8, line_buf.written(), " \r\t");
            if (trimmed.len > 0) self.handleLine(trimmed);
            if (eof) break;
        }
    }

    fn stderrLoop(self: *PtcBridge, file: std.Io.File) void {
        defer self.readerExited(false);
        // stderr is a raw byte stream, not NDJSON: forward each read chunk
        // immediately (bounded by handleStderr) instead of buffering an
        // arbitrarily long unterminated line. Up to 3 trailing UTF-8 bytes
        // stay for the next read so a split code point is not replaced.
        var buf: [4096 + 4]u8 = undefined;
        var len: usize = 0;
        while (true) {
            if (self.stderr_stop.load(.acquire)) break;
            var pfd = [_]std.c.pollfd{.{ .fd = file.handle, .events = std.c.POLL.IN, .revents = 0 }};
            const ready = std.c.poll(&pfd, 1, 100);
            if (ready == 0) continue;
            if (ready < 0) {
                if (std.c.errno(ready) == .INTR) continue;
                break;
            }
            const n = file.readStreaming(self.io, &.{buf[len..]}) catch break;
            if (n == 0) break;
            len += n;
            const chunk = buf[0..len];
            var keep: usize = 0;
            var scan: usize = 0;
            while (scan < chunk.len and scan < 4) : (scan += 1) {
                const b = chunk[chunk.len - 1 - scan];
                if (b < 0x80) break;
                if (b >= 0xc0) {
                    const need = std.unicode.utf8ByteSequenceLength(b) catch 0;
                    if (need > scan + 1) keep = scan + 1;
                    break;
                }
            }
            const emit_len = chunk.len - keep;
            if (emit_len > 0) self.handleStderr(chunk[0..emit_len]);
            if (keep > 0) std.mem.copyForwards(u8, buf[0..keep], chunk[emit_len..]);
            len = keep;
        }
        if (len > 0) self.handleStderr(buf[0..len]);
    }

    /// Keeps a bounded tail for crash reports and forwards output of child
    /// processes (which inherit fd 2) to the running exec cell, capped at
    /// MAX_CHILD_OUTPUT_BYTES per exec so a chatty subprocess cannot flood clients.
    fn handleStderr(self: *PtcBridge, line: []const u8) void {
        var exec_id: ?[]u8 = null;
        defer if (exec_id) |e| self.allocator.free(e);
        var forward: std.ArrayList(u8) = .empty;
        defer forward.deinit(self.allocator);
        {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            self.stderr_tail.appendSlice(self.allocator, line) catch {};
            if (self.stderr_tail.items.len > STDERR_TAIL_BYTES) {
                const drop = self.stderr_tail.items.len - STDERR_TAIL_BYTES;
                std.mem.copyForwards(u8, self.stderr_tail.items, self.stderr_tail.items[drop..]);
                self.stderr_tail.shrinkRetainingCapacity(STDERR_TAIL_BYTES);
            }
            if (self.current_exec) |c| {
                const part = line[0..@min(line.len, MAX_CHILD_OUTPUT_BYTES -| self.child_output.items.len)];
                self.child_output.appendSlice(self.allocator, part) catch {};
                forward.appendSlice(self.allocator, part) catch {};
                if (part.len < line.len and !self.child_output_dropped) {
                    self.child_output_dropped = true;
                    forward.appendSlice(self.allocator, "...(subprocess output truncated)\n") catch {};
                }
                if (forward.items.len > 0) exec_id = self.allocator.dupe(u8, c) catch null;
            }
        }
        const id = exec_id orelse return;
        var o = frames.JsonObject.init(self.allocator) catch return;
        defer o.deinit();
        o.str("id", id) catch return;
        o.str("stream", "stderr") catch return;
        o.str("chunk", forward.items) catch return;
        const json = o.finish() catch return;
        defer self.allocator.free(json);
        self.session.emitJson(.@"ptc.stdout_delta", json, false);
    }

    fn completePending(self: *PtcBridge, list: *std.ArrayList(Pending), id: []const u8, line: []const u8) void {
        const dup = self.allocator.dupe(u8, line) catch return;
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        for (list.items) |*p| {
            if (std.mem.eql(u8, p.id, id) and p.result == null) {
                p.result = dup;
                self.state_cond.broadcast(self.io);
                return;
            }
        }
        self.allocator.free(dup);
    }

    fn handleLine(self: *PtcBridge, line: []const u8) void {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        const msg_type = frames.getStringField(obj, "type") orelse return;
        const id = frames.getStringField(obj, "id") orelse "";

        if (std.mem.eql(u8, msg_type, "ready")) {
            self.state_mutex.lockUncancelable(self.io);
            self.ready = true;
            if (frames.getIntField(obj, "pid")) |p| self.kernel_pid = @intCast(p);
            self.state_cond.broadcast(self.io);
            self.state_mutex.unlock(self.io);
        } else if (std.mem.eql(u8, msg_type, "stream")) {
            self.session.emitJson(.@"ptc.stdout_delta", line, false);
        } else if (std.mem.eql(u8, msg_type, "workspace_write")) {
            const path = frames.getStringField(obj, "path") orelse return;
            const before = frames.getStringField(obj, "before") orelse return;
            const after = frames.getStringField(obj, "after") orelse return;
            if (before.len == 40 and after.len == 40) {
                @import("../session/rewind.zig").recordWrite(self.session, path, before[0..40].*, after[0..40].*);
            }
        } else if (std.mem.eql(u8, msg_type, "vars_snapshot")) {
            self.completePending(&self.pending_vars, id, line);
        } else if (std.mem.eql(u8, msg_type, "exec_result")) {
            self.completePending(&self.pending_execs, id, line);
        } else if (std.mem.eql(u8, msg_type, "snapshot_result") or std.mem.eql(u8, msg_type, "restore_result") or std.mem.eql(u8, msg_type, "skills_result") or std.mem.eql(u8, msg_type, "bash_activity_result")) {
            self.completePending(&self.pending_state, id, line);
        } else if (std.mem.eql(u8, msg_type, "host_cancel")) {
            {
                self.state_mutex.lockUncancelable(self.io);
                defer self.state_mutex.unlock(self.io);
                for (self.inflight.items) |c| {
                    if (std.mem.eql(u8, c.id, id)) c.token.cancel();
                }
            }
            // A cancelled call may be waiting for approval; let it notice.
            self.session.wakeApprovals();
        } else if (std.mem.eql(u8, msg_type, "host_call")) {
            self.startHostCall(id, line);
        }
    }

    /// Host calls run on their own threads so the reader keeps serving
    /// streams, results and cancellations while a call waits for approval.
    fn startHostCall(self: *PtcBridge, id: []const u8, line: []const u8) void {
        const call = self.allocator.create(InflightCall) catch return self.sendHostError(id, "OutOfMemory", null);
        call.* = .{ .id = self.allocator.dupe(u8, id) catch {
            self.allocator.destroy(call);
            return self.sendHostError(id, "OutOfMemory", null);
        } };
        const registered = blk: {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            if (self.inflight.items.len >= MAX_HOST_CALLS) break :blk false;
            if (self.current_exec) |exec_id| call.exec_id = self.allocator.dupe(u8, exec_id) catch break :blk false;
            self.inflight.append(self.allocator, call) catch break :blk false;
            break :blk true;
        };
        if (!registered) {
            self.freeCall(call);
            return self.sendHostError(id, "Too many concurrent host calls", null);
        }
        const raw = self.allocator.dupe(u8, line) catch {
            self.unregister(call);
            return self.sendHostError(id, "OutOfMemory", null);
        };
        self.session.rt.tasks.spawn(hostCallThread, .{ self, call, raw }) catch {
            self.allocator.free(raw);
            self.unregister(call);
            self.sendHostError(id, "Daemon is shutting down", null);
        };
    }

    fn freeCall(self: *PtcBridge, call: *InflightCall) void {
        if (call.exec_id) |id| self.allocator.free(id);
        self.allocator.free(call.id);
        self.allocator.destroy(call);
    }

    fn unregister(self: *PtcBridge, call: *InflightCall) void {
        {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            for (self.inflight.items, 0..) |c, i| {
                if (c == call) {
                    _ = self.inflight.swapRemove(i);
                    break;
                }
            }
        }
        self.freeCall(call);
    }

    fn hostCallThread(self: *PtcBridge, call: *InflightCall, raw: []u8) void {
        defer self.allocator.free(raw);
        defer self.unregister(call);
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw, .{}) catch
            return self.sendHostError(call.id, "Invalid host_call frame", null);
        defer parsed.deinit();
        const obj = parsed.value.object;
        const tool = frames.getStringField(obj, "tool") orelse return self.sendHostError(call.id, "Missing tool", null);
        const args = frames.getObjectField(obj, "args") orelse return self.sendHostError(call.id, "Missing args", null);
        // Background Python tasks can outlive their cell. Use the origin carried
        // by the frame; older workers only have the exec captured at registration.
        const exec_id = frames.getStringField(obj, "exec_id") orelse call.exec_id;
        const tool_span_id = if (frames.getIntField(obj, "tool_span_id")) |n| std.math.cast(spans.Id, n) else null;
        if (std.mem.eql(u8, tool, "rlm.end_turn") or std.mem.startsWith(u8, tool, "compact.") or std.mem.eql(u8, tool, "goal.complete")) {
            self.state_mutex.lockUncancelable(self.io);
            const active = if (self.current_exec) |id| exec_id != null and std.mem.eql(u8, id, exec_id.?) else false;
            self.state_mutex.unlock(self.io);
            if (!active) return self.sendHostError(call.id, "This operation requires an active foreground cell", null);
        }

        const started_ms = self.session.rt.nowMs();
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        var effective = ToolArguments{ .value = args };
        var outcome = tools.dispatch(self.session, &call.token, tool, exec_id, scratch.allocator(), &effective, tool_span_id);
        defer outcome.deinit(self.allocator);
        // mcp.call records its own start/end events.
        if (!std.mem.eql(u8, tool, "mcp.call")) self.recordHostCall(exec_id, tool, effective, outcome, self.session.rt.nowMs() - started_ms);
        switch (outcome) {
            .ok => |json| {
                var o = frames.JsonObject.init(self.allocator) catch return;
                defer o.deinit();
                o.str("type", "host_result") catch return;
                o.str("id", call.id) catch return;
                o.boolean("ok", true) catch return;
                o.raw("result", json) catch return;
                const line = o.finish() catch return;
                defer self.allocator.free(line);
                self.sendRawLine(line) catch {};
            },
            .err => |msg| self.sendHostError(call.id, msg, null),
            .mcp_err => |msg| self.sendHostError(call.id, msg, "McpToolError"),
        }
    }

    fn summary(args: std.json.ObjectMap) ?[]const u8 {
        inline for (.{ "cmd", "path", "pattern", "query", "name", "target", "id", "directory" }) |key| {
            if (frames.getStringField(args, key)) |v| return journal.utf8Prefix(v, HOST_CALL_SUMMARY_BYTES);
        }
        return null;
    }

    /// Persists one SDK call made from a cell as a `host.call` event, so a trace
    /// shows what the cell did (commands, edits, spawned tasks) and which calls
    /// failed even when the cell itself finished ok. Output is not recorded.
    fn recordHostCall(self: *PtcBridge, exec_id: ?[]const u8, tool: []const u8, args: ToolArguments, outcome: tools.Outcome, duration_ms: i64) void {
        const a = self.allocator;
        var event = wire.HostCall{ .exec_id = exec_id, .tool = tool, .summary = summary(args.value), .duration_ms = duration_ms, .ok = outcome == .ok };
        if (args.original) |original| {
            event.input_rewritten = true;
            event.requested_summary = summary(original);
        }
        switch (outcome) {
            .ok => |json| {
                if (std.json.parseFromSlice(std.json.Value, a, json, .{})) |parsed| {
                    defer parsed.deinit();
                    if (parsed.value == .object) {
                        event.exit_code = frames.getIntField(parsed.value.object, "exit_code");
                        if (frames.getBoolField(parsed.value.object, "timed_out") orelse false) event.timed_out = true;
                    }
                } else |_| {}
            },
            .err, .mcp_err => |msg| event.@"error" = journal.utf8Prefix(msg, HOST_CALL_ERROR_BYTES),
        }
        const json = frames.encodePayload(a, event) catch return;
        defer a.free(json);
        self.session.emitJson(.@"host.call", json, true);
    }

    fn sendHostError(self: *PtcBridge, id: []const u8, msg: []const u8, err_type: ?[]const u8) void {
        var o = frames.JsonObject.init(self.allocator) catch return;
        defer o.deinit();
        o.str("type", "host_result") catch return;
        o.str("id", id) catch return;
        o.boolean("ok", false) catch return;
        o.str("error", msg) catch return;
        if (err_type) |et| o.str("error_type", et) catch return;
        const line = o.finish() catch return;
        defer self.allocator.free(line);
        self.sendRawLine(line) catch {};
    }
};

pub fn failedResult(allocator: Allocator, id: []const u8, message: []const u8) ![]u8 {
    var o = try frames.JsonObject.init(allocator);
    defer o.deinit();
    try o.str("type", "exec_result");
    try o.str("id", id);
    try o.boolean("ok", false);
    try o.int("duration_ms", 0);
    try o.boolean("truncated", false);
    try o.str("stdout", "");
    try o.str("error", message);
    return o.finish();
}

fn fileExists(io: std.Io, path: []const u8) bool {
    var f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    f.close(io);
    return true;
}

test "PTC timed wait takes an already delivered result at a zero deadline" {
    const a = std.testing.allocator;
    var bridge: PtcBridge = .{ .session = undefined, .allocator = a, .io = std.testing.io, .alive = true };
    defer bridge.deinit();
    try bridge.addPendingLocked(&bridge.pending_state, "restore");
    bridge.completePending(&bridge.pending_state, "restore", "reply");

    const result = bridge.waitPending(&bridge.pending_state, "restore", 0) orelse return error.MissingReply;
    defer a.free(result);
    try std.testing.expectEqualStrings("reply", result);
    try std.testing.expectEqual(0, bridge.pending_state.items.len);
}

test "PTC timed wait observes worker exit even after a restart" {
    const a = std.testing.allocator;
    var bridge: PtcBridge = .{ .session = undefined, .allocator = a, .io = std.testing.io, .alive = true, .starts = 1 };
    defer bridge.deinit();
    try bridge.addPendingLocked(&bridge.pending_state, "old");
    bridge.starts += 1;
    const start = std.Io.Clock.awake.now(bridge.io);
    try std.testing.expectEqual(null, bridge.waitPending(&bridge.pending_state, "old", 5_000));
    try std.testing.expect(start.durationTo(std.Io.Clock.awake.now(bridge.io)).toMilliseconds() < 5_000);
    try std.testing.expectEqual(0, bridge.pending_state.items.len);
}

test "PTC untimed inspection retires its request when a replacement worker is already alive" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(0, std.c.pipe(&fds));
    const input: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    defer input.close(io);
    const output: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    defer output.close(io);
    var bridge: PtcBridge = .{ .session = undefined, .allocator = a, .io = io, .alive = true, .starts = 1, .stdin_file = output };
    defer bridge.deinit();
    const Inspection = struct {
        done: std.Io.Event = .unset,
        result: ?[]u8 = null,

        fn run(self: *@This(), b: *PtcBridge) void {
            defer self.done.set(b.io);
            self.result = b.inspectVars() catch null;
        }
    };
    var inspection: Inspection = .{};
    const waiter = try std.Thread.spawn(.{}, Inspection.run, .{ &inspection, &bridge });
    defer {
        // Release the waiter even if a regression makes it miss the restart.
        bridge.state_mutex.lockUncancelable(io);
        bridge.alive = false;
        bridge.state_cond.broadcast(io);
        bridge.state_mutex.unlock(io);
        waiter.join();
        if (inspection.result) |r| a.free(r);
    }
    var buf: [256]u8 = undefined;
    var reader = input.readerStreaming(io, &buf);
    const frame = try reader.interface.takeDelimiterExclusive('\n');
    try std.testing.expect(std.mem.indexOf(u8, frame, "inspect_vars") != null);

    bridge.state_mutex.lockUncancelable(io);
    bridge.alive = false;
    bridge.state_cond.broadcast(io);
    bridge.starts += 1;
    bridge.alive = true;
    bridge.state_mutex.unlock(io);

    try inspection.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } });
    try std.testing.expectEqualStrings("{\"vars\":[]}", inspection.result orelse return error.MissingReply);
    try std.testing.expectEqual(0, bridge.pending_vars.items.len);
}

test "PTC timed waits handle replies, late replies, EOF and shutdown through worker pipes" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "worker.py", .data =
        \\import json, pathlib, subprocess, sys, time
        \\print('{"type":"ready"}')
        \\for line in sys.stdin:
        \\    req = json.loads(line)
        \\    if req["type"] == "shutdown":
        \\        if pathlib.Path("stall").exists():
        \\            time.sleep(10)
        \\        pathlib.Path("stopped").touch()
        \\        break
        \\    if req["type"] == "exit":
        \\        subprocess.Popen(["sleep", "10"], stdout=subprocess.DEVNULL)
        \\        break
        \\    if req["type"] == "restore_state":
        \\        if pathlib.Path(req["path"]).read_text() == "broken":
        \\            break
        \\        pathlib.Path("revived").touch()
        \\        print(json.dumps({"type":"restore_result","id":req["id"],"ok":True}))
        \\        continue
        \\    if req["id"].startswith("snap-"):
        \\        pathlib.Path(req["path"]).write_text("fresh")
        \\        print(json.dumps({"type":"snapshot_result","id":req["id"],"ok":True}))
        \\        continue
        \\    if req["id"] == "late":
        \\        for _ in range(20):
        \\            print('{"type":"ready"}')
        \\            time.sleep(0.01)
        \\    print(json.dumps({"type": "snapshot_result", "id": req["id"]}, separators=(",", ":")))
    });
    var rt: @import("../runtime.zig").Runtime = undefined;
    try @import("../composition.zig").init(&rt, a, io, .{ .home_dir = dir, .workspace = dir, .python_script = "worker.py" }, .{ .base_url = "", .api_key = "", .model = "" });
    defer rt.deinit();
    const session = try rt.sessions.create(try rt.workspace(dir), "ptc-waits", "", .full_access);
    const bridge: *PtcBridge = @ptrCast(@alignCast(session.kernel.ptr));
    try bridge.ensureStarted();

    const start = std.Io.Clock.awake.now(io);
    try std.testing.expectEqual(null, bridge.request(&bridge.pending_state, "late", "{\"type\":\"snapshot_state\",\"id\":\"late\"}", 30));
    try std.testing.expect(start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() >= 30);
    try std.testing.expectEqual(0, bridge.pending_state.items.len);
    // The worker writes the expired reply before reading the next request.
    const next = std.Io.Clock.awake.now(io);
    const result = bridge.request(&bridge.pending_state, "next", "{\"type\":\"snapshot_state\",\"id\":\"next\"}", 5_000) orelse return error.MissingReply;
    defer a.free(result);
    try std.testing.expectEqualStrings("{\"type\":\"snapshot_result\",\"id\":\"next\"}", result);
    try std.testing.expect(next.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 5_000);
    try std.testing.expectEqual(0, bridge.pending_state.items.len);

    const shutdown = std.Io.Clock.awake.now(io);
    bridge.stopDiscard();
    try std.testing.expect(shutdown.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < SHUTDOWN_GRACE_MS);
    try tmp.dir.access(io, "stopped", .{});
    try tmp.dir.deleteFile(io, "stopped");
    try bridge.ensureStarted();
    const exit = std.Io.Clock.awake.now(io);
    try std.testing.expectEqual(null, bridge.request(&bridge.pending_state, "exit", "{\"type\":\"exit\"}", 5_000));
    try std.testing.expect(exit.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 5_000);
    try std.testing.expectEqual(0, bridge.pending_state.items.len);

    try bridge.ensureStarted();
    try std.testing.expect(exit.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 5_000);
    bridge.stop();
    const path = try session.kernelFile(a, null, "dill");
    defer a.free(path);
    try std.Io.Dir.cwd().createDirPath(io, session.artifact_dir);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "broken" });
    for (0..MAX_REVIVE_FAILURES) |_| try std.testing.expectError(error.ReviveFailed, bridge.ensureStarted());
    try bridge.ensureStarted();
    try bridge.snapshotNow();
    bridge.stop();
    try bridge.ensureStarted();
    try tmp.dir.access(io, "revived", .{});
    try tmp.dir.deleteFile(io, "stopped");
    try tmp.dir.writeFile(io, .{ .sub_path = "stall", .data = "" });
    const stalled = std.Io.Clock.awake.now(io);
    bridge.stopDiscard();
    try std.testing.expect(stalled.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() >= SHUTDOWN_GRACE_MS);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "stopped", .{}));
    try std.testing.expectEqual(null, bridge.child);
    try std.testing.expectEqual(0, bridge.readers_running);
    try std.testing.expectEqual(0, bridge.pid);
}
