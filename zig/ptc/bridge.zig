const std = @import("std");
const frames = @import("../protocol/frames.zig");
const Session = @import("../session/session.zig").Session;
const tools = @import("tools.zig");
const shell = @import("shell.zig");

const Allocator = std.mem.Allocator;

const MAX_HOST_CALLS = 16;
const STDERR_TAIL_BYTES = 8 * 1024;

const Pending = struct {
    id: []u8,
    result: ?[]u8 = null,
};

const InflightCall = struct {
    id: []u8,
    token: shell.CancelToken = .{},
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
    pid: std.posix.pid_t = 0,
    alive: bool = false,
    ready: bool = false,
    readers_running: u8 = 0,
    starts: u32 = 0,
    next_id: u64 = 1,
    pending_execs: std.ArrayList(Pending) = .empty,
    pending_vars: std.ArrayList(Pending) = .empty,
    current_exec: ?[]u8 = null,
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
        if (self.current_exec) |c| self.allocator.free(c);
        self.stderr_tail.deinit(self.allocator);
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
        const child = try std.process.spawn(self.io, .{
            .argv = &.{ "python3", "-u", rt.paths.python_script },
            .cwd = .{ .path = rt.paths.workspace },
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
            self.readers_running = 2;
            self.stderr_tail.clearRetainingCapacity();
            self.starts += 1;
        }
        self.write_mutex.lockUncancelable(self.io);
        self.stdin_file = child.stdin;
        self.write_mutex.unlock(self.io);
        self.child = child;

        const out = child.stdout.?;
        const err_file = child.stderr.?;
        rt.tasks.spawn(stdoutLoop, .{ self, out }) catch |e| {
            shell.killGroup(pid);
            self.readerExited(true);
            self.readerExited(false);
            self.reapLocked();
            return e;
        };
        rt.tasks.spawn(stderrLoop, .{ self, err_file }) catch {
            shell.killGroup(pid);
            self.readerExited(false);
        };

        self.state_mutex.lockUncancelable(self.io);
        while (self.alive and !self.ready) self.state_cond.waitUncancelable(self.io, &self.state_mutex);
        const ok = self.alive;
        const starts = self.starts;
        self.state_mutex.unlock(self.io);
        if (!ok) return error.KernelStartFailed;

        var o = try frames.JsonObject.init(self.allocator);
        defer o.deinit();
        try o.int("pid", pid);
        try o.boolean("restarted", starts > 1);
        const json = try o.finish();
        defer self.allocator.free(json);
        self.session.emit("ptc.kernel_started", json, starts > 1);
    }

    /// Waits for reader threads to finish and reaps the process.
    /// Caller holds start_mutex.
    fn reapLocked(self: *PtcBridge) void {
        self.state_mutex.lockUncancelable(self.io);
        while (self.readers_running > 0) self.state_cond.waitUncancelable(self.io, &self.state_mutex);
        const pid = self.pid;
        self.pid = 0;
        self.state_mutex.unlock(self.io);

        self.write_mutex.lockUncancelable(self.io);
        self.stdin_file = null;
        self.write_mutex.unlock(self.io);
        if (self.child) |*ch| {
            _ = ch.wait(self.io) catch {};
            self.child = null;
        }
        // Reap leftovers the user's code may have spawned in the kernel's group.
        shell.killGroup(pid);
    }

    pub fn stop(self: *PtcBridge) void {
        self.start_mutex.lockUncancelable(self.io);
        defer self.start_mutex.unlock(self.io);
        if (self.child == null) return;
        self.sendRawLine("{\"type\":\"shutdown\",\"id\":\"shutdown\"}") catch {};
        var waited: u32 = 0;
        while (self.isAlive() and waited < 40) : (waited += 1) {
            self.io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
        self.state_mutex.lockUncancelable(self.io);
        const pid = self.pid;
        for (self.inflight.items) |c| c.token.cancel();
        self.state_mutex.unlock(self.io);
        shell.killGroup(pid);
        self.reapLocked();
    }

    /// Interrupts running user code (SIGINT → KeyboardInterrupt) and cancels
    /// every in-flight host call (killing their shell process groups).
    pub fn interrupt(self: *PtcBridge) void {
        self.state_mutex.lockUncancelable(self.io);
        const pid = self.pid;
        const running = self.alive and self.current_exec != null;
        for (self.inflight.items) |c| c.token.cancel();
        self.state_mutex.unlock(self.io);
        if (running and pid > 0) std.posix.kill(pid, .INT) catch {};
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
        const id = try std.fmt.allocPrint(self.allocator, "exec-{x}-{d}", .{ @as(u64, @intCast(@max(self.session.rt.nowMs(), 0))), self.takeId() });
        defer self.allocator.free(id);
        {
            var o = try frames.JsonObject.init(self.allocator);
            defer o.deinit();
            try o.str("id", id);
            try o.str("code", code);
            const json = try o.finish();
            defer self.allocator.free(json);
            self.session.emit("ptc.exec_start", json, true);
        }

        const result = self.execInner(id, code) catch |err| blk: {
            const tail = self.stderrTailDup() catch try self.allocator.dupe(u8, "");
            defer self.allocator.free(tail);
            const msg = try std.fmt.allocPrint(self.allocator, "Python kernel unavailable ({s}). Variables from earlier runs are lost; it restarts on the next run.\n{s}", .{ @errorName(err), tail });
            defer self.allocator.free(msg);
            break :blk try failedResult(self.allocator, id, msg);
        };
        errdefer self.allocator.free(result);
        self.session.emit("ptc.exec_end", result, true);
        return result;
    }

    fn takeId(self: *PtcBridge) u64 {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        const n = self.next_id;
        self.next_id += 1;
        return n;
    }

    fn execInner(self: *PtcBridge, id: []const u8, code: []const u8) ![]u8 {
        try self.ensureStarted();
        {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            const id_dup = try self.allocator.dupe(u8, id);
            errdefer self.allocator.free(id_dup);
            try self.pending_execs.append(self.allocator, .{ .id = id_dup });
            if (self.current_exec) |c| self.allocator.free(c);
            self.current_exec = self.allocator.dupe(u8, id) catch null;
        }
        defer {
            self.state_mutex.lockUncancelable(self.io);
            if (self.current_exec) |c| self.allocator.free(c);
            self.current_exec = null;
            self.state_mutex.unlock(self.io);
        }

        var o = try frames.JsonObject.init(self.allocator);
        defer o.deinit();
        try o.str("type", "exec");
        try o.str("id", id);
        try o.str("code", code);
        const req = try o.finish();
        defer self.allocator.free(req);
        self.sendRawLine(req) catch {};

        return self.waitPending(&self.pending_execs, id) orelse error.KernelDied;
    }

    /// Blocks until a pending entry gets its result or the kernel dies.
    fn waitPending(self: *PtcBridge, list: *std.ArrayList(Pending), id: []const u8) ?[]u8 {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        while (true) {
            for (list.items, 0..) |p, idx| {
                if (!std.mem.eql(u8, p.id, id)) continue;
                if (p.result != null or !self.alive) {
                    const taken = list.orderedRemove(idx);
                    self.allocator.free(taken.id);
                    return taken.result;
                }
            }
            self.state_cond.waitUncancelable(self.io, &self.state_mutex);
        }
    }

    pub fn inspectVars(self: *PtcBridge) ![]u8 {
        if (!self.isAlive()) return self.allocator.dupe(u8, "{\"vars\":[]}");
        const id = try std.fmt.allocPrint(self.allocator, "vars-{d}", .{self.takeId()});
        defer self.allocator.free(id);
        {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            try self.pending_vars.append(self.allocator, .{ .id = try self.allocator.dupe(u8, id) });
        }
        var o = try frames.JsonObject.init(self.allocator);
        defer o.deinit();
        try o.str("type", "inspect_vars");
        try o.str("id", id);
        const req = try o.finish();
        defer self.allocator.free(req);
        self.sendRawLine(req) catch {};
        return self.waitPending(&self.pending_vars, id) orelse self.allocator.dupe(u8, "{\"vars\":[]}");
    }

    pub fn stderrTailDup(self: *PtcBridge) ![]u8 {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        return self.allocator.dupe(u8, self.stderr_tail.items);
    }

    // -------------------------------------------------------------- readers

    fn readerExited(self: *PtcBridge, is_stdout: bool) void {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        if (is_stdout) {
            self.alive = false;
            for (self.inflight.items) |c| c.token.cancel();
        }
        self.readers_running -= 1;
        self.state_cond.broadcast(self.io);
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
        var read_buf: [4096]u8 = undefined;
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
            line_buf.writer.writeByte('\n') catch {};
            const line = line_buf.written();
            if (line.len > 1) self.handleStderr(line);
            if (eof) break;
        }
    }

    /// Keeps a bounded tail for crash reports and forwards output of child
    /// processes (which inherit fd 2) to the running exec cell.
    fn handleStderr(self: *PtcBridge, line: []const u8) void {
        var exec_id: ?[]u8 = null;
        defer if (exec_id) |e| self.allocator.free(e);
        {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            self.stderr_tail.appendSlice(self.allocator, line) catch {};
            if (self.stderr_tail.items.len > STDERR_TAIL_BYTES) {
                const drop = self.stderr_tail.items.len - STDERR_TAIL_BYTES;
                std.mem.copyForwards(u8, self.stderr_tail.items, self.stderr_tail.items[drop..]);
                self.stderr_tail.shrinkRetainingCapacity(STDERR_TAIL_BYTES);
            }
            if (self.current_exec) |c| exec_id = self.allocator.dupe(u8, c) catch null;
        }
        const id = exec_id orelse return;
        var o = frames.JsonObject.init(self.allocator) catch return;
        defer o.deinit();
        o.str("id", id) catch return;
        o.str("stream", "stderr") catch return;
        o.str("chunk", line) catch return;
        const json = o.finish() catch return;
        defer self.allocator.free(json);
        self.session.emit("ptc.stdout_delta", json, false);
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
            self.state_cond.broadcast(self.io);
            self.state_mutex.unlock(self.io);
        } else if (std.mem.eql(u8, msg_type, "stream")) {
            self.session.emit("ptc.stdout_delta", line, false);
        } else if (std.mem.eql(u8, msg_type, "vars_snapshot")) {
            self.completePending(&self.pending_vars, id, line);
        } else if (std.mem.eql(u8, msg_type, "exec_result")) {
            self.completePending(&self.pending_execs, id, line);
        } else if (std.mem.eql(u8, msg_type, "host_cancel")) {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            for (self.inflight.items) |c| {
                if (std.mem.eql(u8, c.id, id)) c.token.cancel();
            }
        } else if (std.mem.eql(u8, msg_type, "host_call")) {
            self.startHostCall(id, line);
        }
    }

    /// Host calls run on their own threads so the reader keeps serving
    /// streams, results and cancellations while a call waits for approval.
    fn startHostCall(self: *PtcBridge, id: []const u8, line: []const u8) void {
        const call = self.allocator.create(InflightCall) catch return self.sendHostError(id, "OutOfMemory");
        call.* = .{ .id = self.allocator.dupe(u8, id) catch {
            self.allocator.destroy(call);
            return self.sendHostError(id, "OutOfMemory");
        } };
        const registered = blk: {
            self.state_mutex.lockUncancelable(self.io);
            defer self.state_mutex.unlock(self.io);
            if (self.inflight.items.len >= MAX_HOST_CALLS) break :blk false;
            self.inflight.append(self.allocator, call) catch break :blk false;
            break :blk true;
        };
        if (!registered) {
            self.freeCall(call);
            return self.sendHostError(id, "Too many concurrent host calls");
        }
        const raw = self.allocator.dupe(u8, line) catch {
            self.unregister(call);
            return self.sendHostError(id, "OutOfMemory");
        };
        self.session.rt.tasks.spawn(hostCallThread, .{ self, call, raw }) catch {
            self.allocator.free(raw);
            self.unregister(call);
            self.sendHostError(id, "Daemon is shutting down");
        };
    }

    fn freeCall(self: *PtcBridge, call: *InflightCall) void {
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
            return self.sendHostError(call.id, "Invalid host_call frame");
        defer parsed.deinit();
        const obj = parsed.value.object;
        const tool = frames.getStringField(obj, "tool") orelse return self.sendHostError(call.id, "Missing tool");
        const args = frames.getObjectField(obj, "args") orelse return self.sendHostError(call.id, "Missing args");

        var outcome = tools.dispatch(self.session, &call.token, tool, args);
        defer outcome.deinit(self.allocator);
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
            .err => |msg| self.sendHostError(call.id, msg),
        }
    }

    fn sendHostError(self: *PtcBridge, id: []const u8, msg: []const u8) void {
        var o = frames.JsonObject.init(self.allocator) catch return;
        defer o.deinit();
        o.str("type", "host_result") catch return;
        o.str("id", id) catch return;
        o.boolean("ok", false) catch return;
        o.str("error", msg) catch return;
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
