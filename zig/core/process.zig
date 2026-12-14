const std = @import("std");

const Allocator = std.mem.Allocator;

/// Cancellation handle for one running host operation. `cancel()` kills the
/// whole process group of the command it is attached to.
pub const CancelToken = struct {
    cancelled: std.atomic.Value(bool) = .init(false),
    pgid: std.atomic.Value(std.posix.pid_t) = .init(0),

    pub fn cancel(self: *CancelToken) void {
        self.cancelled.store(true, .release);
        killGroup(self.pgid.load(.acquire));
    }

    pub fn isCancelled(self: *CancelToken) bool {
        return self.cancelled.load(.acquire);
    }

    pub fn reset(self: *CancelToken) void {
        self.pgid.store(0, .release);
        self.cancelled.store(false, .release);
    }

    fn attach(self: *CancelToken, pgid: std.posix.pid_t) void {
        self.pgid.store(pgid, .release);
        if (self.isCancelled()) killGroup(pgid);
    }
};

pub fn killGroup(pgid: std.posix.pid_t) void {
    if (pgid > 1) std.posix.kill(-pgid, .KILL) catch {};
}

pub const StreamKind = enum { stdout, stderr };

pub const OutputCallback = struct {
    ctx: ?*anyopaque = null,
    on_chunk: ?*const fn (ctx: ?*anyopaque, stream: StreamKind, chunk: []const u8) void = null,

    pub fn emit(self: OutputCallback, stream: StreamKind, chunk: []const u8) void {
        if (chunk.len == 0) return;
        if (self.on_chunk) |f| f(self.ctx, stream, chunk);
    }
};

pub const RunOptions = struct {
    pub const Sink = struct { ctx: *anyopaque, write: *const fn (*anyopaque, []const u8) anyerror!void };

    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    timeout_ms: u64,
    /// Per stream; output beyond this is drained and dropped (the command keeps running).
    max_output: usize = 256 * 1024,
    discard_stderr: bool = false,
    token: ?*CancelToken,
    output: OutputCallback = .{},
    /// Stream a pipe directly to a bounded consumer (Git paths, private Bash tails).
    stdout_sink: ?Sink = null,
    stderr_sink: ?Sink = null,
    stdin_data: ?[]const u8 = null,
    environ_map: ?*const std.process.Environ.Map = null,
};

/// After the group is killed, how long to keep reading for EOF. A process that
/// left the group (setsid, daemonizing tools) can hold the pipes open forever.
const KILL_GRACE_MS = 2_000;

/// After the direct child exits, how long to keep draining. Descendants that
/// inherited the pipes may still flush output, but they must never extend the
/// command: `sh -c "server &"` returns while the server keeps running.
const POST_EXIT_DRAIN_MS = 150;

pub const RunResult = struct {
    exit_code: i64,
    stdout: []u8,
    stderr: []u8,
    timed_out: bool = false,
    cancelled: bool = false,
    truncated: bool = false,

    pub fn deinit(self: *RunResult, allocator: Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
        self.* = undefined;
    }
};

/// Runs a command in its own process group with a deadline, an output cap
/// and cooperative cancellation. Timeout and cancellation kill the whole
/// group; hitting the output cap only stops capturing.
pub fn run(allocator: Allocator, io: std.Io, opts: RunOptions) !RunResult {
    return runChild(allocator, io, opts, false);
}

/// Captures complete, unmodified bytes and the child's termination status.
/// A deadline, cancellation or output overflow fails the lookup before callers
/// can interpret partial data as a path list, image, or protocol response.
pub fn capture(allocator: Allocator, io: std.Io, opts: RunOptions) !std.process.RunResult {
    return runChild(allocator, io, opts, true);
}

fn writeInput(pipe: std.Io.File, io: std.Io, data: []const u8) std.Io.File.Writer.Error!void {
    defer pipe.close(io);
    try pipe.writeStreamingAll(io, data);
}

fn runChild(allocator: Allocator, io: std.Io, opts: RunOptions, comptime complete: bool) !(if (complete) std.process.RunResult else RunResult) {
    if (complete) if (opts.token) |token| if (token.isCancelled()) return error.Canceled;
    const start = std.Io.Clock.awake.now(io);
    var child = try std.process.spawn(io, .{
        .argv = opts.argv,
        .cwd = if (opts.cwd) |path| .{ .path = path } else .inherit,
        .environ_map = opts.environ_map,
        .stdin = if (opts.stdin_data != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    const pid = child.id.?;
    var group_active = true;
    errdefer if (group_active) {
        killGroup(pid);
        child.kill(io);
    };
    var reaped: ?std.process.Child.Term = null;
    // `Child.wait` closes the child's pipe handles; the early-reap path below
    // does not call it, so drop them here. Defers run in reverse order, so this
    // must be registered before `defer mr.deinit()` to release the readers first.
    defer if (reaped != null) releaseChild(&child, io);
    if (opts.token) |t| t.attach(pid);
    defer if (opts.token) |t| t.pgid.store(0, .release);

    // A transcript can exceed pipe capacity. Drain both outputs and watch the
    // deadline while the child consumes input. The writer owns the pipe.
    var input: ?std.Io.Future(std.Io.File.Writer.Error!void) = null;
    if (child.stdin) |pipe| {
        input = try io.concurrent(writeInput, .{ pipe, io, opts.stdin_data.? });
        child.stdin = null;
    }
    defer if (input) |*writer| {
        _ = writer.cancel(io) catch {};
    };

    var mr_buf: std.Io.File.MultiReader.Buffer(2) = undefined;
    var mr: std.Io.File.MultiReader = undefined;
    mr.init(allocator, io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var err_out: std.ArrayList(u8) = .empty;
    defer err_out.deinit(allocator);

    var result: RunResult = .{ .exit_code = -1, .stdout = &.{}, .stderr = &.{} };
    var killed_at: ?u64 = null;
    var exited_at: ?u64 = null;
    var pipes_closed = false;
    var elapsed: u64 = @intCast(@max(start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds(), 0));
    while (true) {
        const poll_ms: i64 = if (killed_at != null or exited_at != null) 200 else @intCast(@min(200, opts.timeout_ms -| elapsed));
        if (!pipes_closed) {
            const fill_res = mr.fill(8192, .{ .duration = .{ .raw = .fromMilliseconds(poll_ms), .clock = .awake } });
            try drain(allocator, &mr, 0, .stdout, &out, opts, &result.truncated);
            if (opts.discard_stderr) {
                const reader = mr.reader(1);
                reader.toss(reader.bufferedLen());
            } else try drain(allocator, &mr, 1, .stderr, &err_out, opts, &result.truncated);
            if (complete and result.truncated) return error.StreamTooLong;
            try mr.checkAnyError();
            fill_res catch |err| switch (err) {
                error.EndOfStream => pipes_closed = true,
                error.Timeout => {},
                else => return err,
            };
        } else try io.sleep(.fromMilliseconds(@min(10, poll_ms)), .awake);
        elapsed = @intCast(@max(start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds(), 0));
        if (killed_at) |t| {
            if (pipes_closed or elapsed -| t > KILL_GRACE_MS) break;
            continue;
        }
        if (reaped == null and (!complete or pipes_closed)) {
            // `cmd &` exits immediately while the background process keeps the
            // pipes open: the direct child's exit ends the command, not EOF.
            if (tryReapExited(&child)) |term| {
                reaped = term;
                group_active = false;
                if (opts.token) |t| t.pgid.store(0, .release);
                if (pipes_closed) break;
                exited_at = elapsed;
                continue;
            }
        }
        if (exited_at) |t| {
            // Drain what the descendants flushed, then stop waiting for them.
            if (pipes_closed or elapsed -| t >= POST_EXIT_DRAIN_MS) break;
            continue;
        }
        if (opts.token != null and opts.token.?.isCancelled()) {
            result.cancelled = true;
        } else if (elapsed >= opts.timeout_ms) {
            result.timed_out = true;
        }
        if (result.cancelled or result.timed_out) {
            // Group delivery is not atomic on Darwin. Killing a sleeping
            // descendant first can wake the waiting shell long enough to
            // execute its next command. The direct child is still unreaped.
            if (result.timed_out) std.posix.kill(pid, .KILL) catch {};
            killGroup(pid);
            killed_at = elapsed;
        }
    }

    const term = reaped orelse try child.wait(io);
    group_active = false;
    if (opts.token) |t| result.cancelled = result.cancelled or t.isCancelled();
    if (complete) {
        if (result.cancelled) return error.Canceled;
        if (result.timed_out) return error.Timeout;
        // An early nonzero exit can close stdin and supply a diagnostic on stderr.
        if (term.success()) if (input) |*writer| try writer.cancel(io);
    }
    result.exit_code = switch (term) {
        .exited => |c| c,
        .signal => |sig| -@as(i64, @intCast(@backingInt(sig))),
        else => -1,
    };
    result.stdout = try out.toOwnedSlice(allocator);
    errdefer allocator.free(result.stdout);
    result.stderr = try err_out.toOwnedSlice(allocator);
    return if (complete) .{ .term = term, .stdout = result.stdout, .stderr = result.stderr } else result;
}

/// Non-blocking reap of the direct child. Returns its term once it has exited,
/// even while descendants still hold the stdout/stderr pipes. Reaping here
/// means the caller must not call `Child.wait` afterwards.
pub fn tryReapExited(child: *std.process.Child) ?std.process.Child.Term {
    const pid = child.id orelse return null;
    var status: c_int = 0;
    if (std.posix.system.waitpid(pid, &status, std.posix.W.NOHANG) != pid) return null;
    return statusToTerm(@bitCast(status));
}

fn statusToTerm(status: u32) std.process.Child.Term {
    if (std.posix.W.IFEXITED(status)) return .{ .exited = std.posix.W.EXITSTATUS(status) };
    if (std.posix.W.IFSIGNALED(status)) return .{ .signal = std.posix.W.TERMSIG(status) };
    if (std.posix.W.IFSTOPPED(status)) return .{ .stopped = std.posix.W.STOPSIG(status) };
    return .{ .unknown = status };
}

/// The cleanup `std` runs after `Child.wait`, without waiting a second time.
fn releaseChild(child: *std.process.Child, io: std.Io) void {
    if (child.stdin) |f| {
        f.close(io);
        child.stdin = null;
    }
    if (child.stdout) |f| {
        f.close(io);
        child.stdout = null;
    }
    if (child.stderr) |f| {
        f.close(io);
        child.stderr = null;
    }
    child.id = null;
}

/// Moves newly read bytes of one stream into `dest` (up to `max_output`),
/// streams the kept part, and empties the reader so its buffer stays small.
fn drain(
    allocator: Allocator,
    mr: *std.Io.File.MultiReader,
    comptime index: usize,
    stream: StreamKind,
    dest: *std.ArrayList(u8),
    opts: RunOptions,
    truncated: *bool,
) !void {
    const r = mr.reader(index);
    const buf = r.buffered();
    if (buf.len == 0) return;
    if (if (stream == .stdout) opts.stdout_sink else opts.stderr_sink) |sink| {
        try sink.write(sink.ctx, buf);
        r.toss(buf.len);
        return;
    }
    const keep = buf[0..@min(buf.len, opts.max_output -| dest.items.len)];
    if (keep.len > 0) {
        try dest.appendSlice(allocator, keep);
        opts.output.emit(stream, keep);
    }
    if (keep.len < buf.len) truncated.* = true;
    r.toss(buf.len);
}

test "run captures output and exit code" {
    const alloc = std.testing.allocator;
    var r = try run(alloc, std.testing.io, .{ .token = null, .timeout_ms = 120_000, .argv = &.{ "/bin/sh", "-c", "echo hi; echo err >&2; exit 3" }, .cwd = "/tmp" });
    defer r.deinit(alloc);
    try std.testing.expectEqualStrings("hi\n", r.stdout);
    try std.testing.expectEqualStrings("err\n", r.stderr);
    try std.testing.expectEqual(@as(i64, 3), r.exit_code);
}

test "timeout stops a waiting shell before killing the child it is waiting for" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(cwd);
    for (0..8) |_| {
        var result = try run(t.allocator, t.io, .{
            .argv = &.{ "/bin/sh", "-c", "sleep 15 & child=$!; wait $child; echo late >> unexpected" },
            .cwd = cwd,
            .token = null,
            .timeout_ms = 60,
        });
        defer result.deinit(t.allocator);
        try t.expect(result.timed_out);
        try t.expectEqual(-9, result.exit_code);
        try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "unexpected", .{}));
    }
}

test "run kills the process group on timeout" {
    const alloc = std.testing.allocator;
    var r = try run(alloc, std.testing.io, .{ .token = null, .argv = &.{ "/bin/sh", "-c", "sleep 30 & sleep 30" }, .cwd = "/tmp", .timeout_ms = 300 });
    defer r.deinit(alloc);
    try std.testing.expect(r.timed_out);
}

test "run keeps the command alive past the output cap" {
    const alloc = std.testing.allocator;
    var r = try run(alloc, std.testing.io, .{
        .token = null,
        .timeout_ms = 120_000,
        .argv = &.{ "/bin/sh", "-c", "head -c 5000 /dev/zero; echo done >&2" },
        .cwd = "/tmp",
        .max_output = 1024,
    });
    defer r.deinit(alloc);
    try std.testing.expect(r.truncated);
    try std.testing.expectEqual(@as(i64, 0), r.exit_code);
    try std.testing.expectEqual(@as(usize, 1024), r.stdout.len);
    try std.testing.expectEqualStrings("done\n", r.stderr);
}

test "run returns after a timeout even if an escaped process holds the pipe" {
    const alloc = std.testing.allocator;
    var r = try run(alloc, std.testing.io, .{
        .token = null,
        .argv = &.{ "/bin/sh", "-c", "setsid sleep 30 & sleep 30" },
        .cwd = "/tmp",
        .timeout_ms = 300,
    });
    defer r.deinit(alloc);
    try std.testing.expect(r.timed_out);
}

test "run ends with the direct child while a background descendant holds the pipes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const start = std.Io.Clock.awake.now(io);
    var r = try run(alloc, io, .{
        .token = null,
        .argv = &.{ "/bin/sh", "-c", "echo started; sleep 2 &" },
        .cwd = "/tmp",
        .timeout_ms = 1_000,
    });
    defer r.deinit(alloc);
    const elapsed = start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    // The background child keeps the pipes open past sh's exit; waiting for EOF
    // used to report a timeout and kill the group of a finished command.
    try std.testing.expect(!r.timed_out);
    try std.testing.expectEqual(@as(i64, 0), r.exit_code);
    try std.testing.expectEqualStrings("started\n", r.stdout);
    try std.testing.expect(elapsed < 4_000);
}

test "run maps a signalled child to a negative exit code when a descendant holds the pipe" {
    const alloc = std.testing.allocator;
    var r = try run(alloc, std.testing.io, .{
        .token = null,
        .argv = &.{ "/bin/sh", "-c", "sleep 2 & kill -TERM $$" },
        .cwd = "/tmp",
        .timeout_ms = 20_000,
    });
    defer r.deinit(alloc);
    try std.testing.expect(!r.timed_out);
    try std.testing.expectEqual(@as(i64, -15), r.exit_code);
}

test "run streams stdout and stderr via OutputCallback and CancelToken.reset clears state" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        out: std.ArrayList(u8) = .empty,
        err: std.ArrayList(u8) = .empty,
        a: Allocator,

        fn onChunk(ctx: ?*anyopaque, stream: StreamKind, chunk: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (stream) {
                .stdout => self.out.appendSlice(self.a, chunk) catch {},
                .stderr => self.err.appendSlice(self.a, chunk) catch {},
            }
        }
    };

    var cap: Capture = .{ .a = alloc };
    defer cap.out.deinit(alloc);
    defer cap.err.deinit(alloc);

    var tok: CancelToken = .{};
    tok.cancel();
    try std.testing.expect(tok.isCancelled());
    tok.reset();
    try std.testing.expect(!tok.isCancelled());

    var r = try run(alloc, std.testing.io, .{
        .timeout_ms = 120_000,
        .argv = &.{ "/bin/sh", "-c", "echo stream-out; echo stream-err >&2" },
        .cwd = "/tmp",
        .token = &tok,
        .output = .{ .ctx = &cap, .on_chunk = Capture.onChunk },
    });
    defer r.deinit(alloc);
    try std.testing.expectEqualStrings("stream-out\n", cap.out.items);
    try std.testing.expectEqualStrings("stream-err\n", cap.err.items);
}

test "run pipes stdin_data to child" {
    const alloc = std.testing.allocator;
    const payload = "{\"hello\":\"world\"}";
    var r = try run(alloc, std.testing.io, .{
        .token = null,
        .timeout_ms = 120_000,
        .argv = &.{ "/bin/sh", "-c", "cat" },
        .cwd = "/tmp",
        .stdin_data = payload,
    });
    defer r.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 0), r.exit_code);
    try std.testing.expectEqualStrings(payload, r.stdout);
}

test "capture drains stdout while sending binary input and retains exit diagnostics" {
    const a = std.testing.allocator;
    const payload = try a.alloc(u8, 512 * 1024);
    defer a.free(payload);
    for (payload, 0..) |*byte, i| byte.* = @truncate(i);
    const result = try capture(a, std.testing.io, .{
        .token = null,
        .argv = &.{ "/bin/sh", "-c", "head -c 524288 /dev/zero; cat" },
        .stdin_data = payload,
        .max_output = 2 * payload.len,
        .timeout_ms = 3_000,
    });
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    try std.testing.expect(result.term.success());
    try std.testing.expectEqual(2 * payload.len, result.stdout.len);
    try std.testing.expectEqualSlices(u8, payload, result.stdout[payload.len..]);

    const refused = try capture(a, std.testing.io, .{
        .token = null,
        .timeout_ms = 120_000,
        .argv = &.{ "/bin/sh", "-c", "echo refused >&2; exit 3" },
        .stdin_data = payload,
    });
    defer a.free(refused.stdout);
    defer a.free(refused.stderr);
    try std.testing.expectEqual(3, refused.term.exited);
    try std.testing.expectEqualStrings("refused\n", refused.stderr);
}

test "capture enforces deadline and cancellation with a blocked stdin and rejects partial output" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const payload = try a.alloc(u8, 512 * 1024);
    defer a.free(payload);
    @memset(payload, 0);
    var options = RunOptions{ .token = null, .argv = &.{ "/bin/sleep", "30" }, .stdin_data = payload, .timeout_ms = 100 };
    try std.testing.expectError(error.Timeout, capture(a, io, options));
    var token: CancelToken = .{};
    options.token = &token;
    options.timeout_ms = 5_000;
    var future = try io.concurrent(capture, .{ a, io, options });
    defer _ = future.cancel(io) catch {};
    try io.sleep(.fromMilliseconds(50), .awake);
    token.cancel();
    try std.testing.expectError(error.Canceled, future.await(io));
    try std.testing.expectError(error.StreamTooLong, capture(a, io, .{
        .token = null,
        .timeout_ms = 120_000,
        .argv = &.{ "/bin/sh", "-c", "printf ab" },
        .max_output = 1,
    }));
}

test "run passes custom environ_map to child" {
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("PYLON_TEST_VAR", "hook-env-ok");
    var r = try run(alloc, std.testing.io, .{
        .token = null,
        .timeout_ms = 120_000,
        .argv = &.{ "/bin/sh", "-c", "printf '%s' \"$PYLON_TEST_VAR\"" },
        .cwd = "/tmp",
        .environ_map = &env,
    });
    defer r.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 0), r.exit_code);
    try std.testing.expectEqualStrings("hook-env-ok", r.stdout);
}
