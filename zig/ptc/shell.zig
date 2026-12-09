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
    argv: []const []const u8,
    cwd: []const u8,
    timeout_ms: u64 = 120_000,
    /// Per stream; output beyond this is drained and dropped (the command keeps running).
    max_output: usize = 256 * 1024,
    token: ?*CancelToken = null,
    output: OutputCallback = .{},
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
    var child = try std.process.spawn(io, .{
        .argv = opts.argv,
        .cwd = .{ .path = opts.cwd },
        .environ_map = opts.environ_map,
        .stdin = if (opts.stdin_data != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    const pid = child.id.?;
    var group_active = true;
    errdefer if (group_active) killGroup(pid);
    var reaped: ?std.process.Child.Term = null;
    // `Child.wait` closes the child's pipe handles; the early-reap path below
    // does not call it, so drop them here. Defers run in reverse order, so this
    // must be registered before `defer mr.deinit()` to release the readers first.
    defer if (reaped != null) releaseChild(&child, io);
    if (opts.token) |t| t.attach(pid);
    defer if (opts.token) |t| t.pgid.store(0, .release);

    if (opts.stdin_data) |data| {
        if (child.stdin) |stdin_file| {
            // Hooks may exit without reading stdin (e.g. fast exit 2); ignore BrokenPipe.
            stdin_file.writeStreamingAll(io, data) catch {};
            stdin_file.close(io);
            child.stdin = null;
        }
    }

    var mr_buf: std.Io.File.MultiReader.Buffer(2) = undefined;
    var mr: std.Io.File.MultiReader = undefined;
    mr.init(allocator, io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var err_out: std.ArrayList(u8) = .empty;
    defer err_out.deinit(allocator);

    const start = std.Io.Clock.awake.now(io);
    var result: RunResult = .{ .exit_code = -1, .stdout = &.{}, .stderr = &.{} };
    var killed_at: ?u64 = null;
    var exited_at: ?u64 = null;
    while (true) {
        const fill_res = mr.fill(64, .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } });
        try drain(allocator, &mr, 0, .stdout, &out, opts, &result.truncated);
        try drain(allocator, &mr, 1, .stderr, &err_out, opts, &result.truncated);
        fill_res catch |err| switch (err) {
            error.EndOfStream => break,
            error.Timeout => {},
            else => return err,
        };
        const elapsed: u64 = @intCast(@max(start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds(), 0));
        if (killed_at) |t| {
            if (elapsed -| t > KILL_GRACE_MS) break;
            continue;
        }
        if (reaped == null) {
            // `cmd &` exits immediately while the background process keeps the
            // pipes open: the direct child's exit ends the command, not EOF.
            if (tryReapExited(&child)) |term| {
                reaped = term;
                exited_at = elapsed;
                continue;
            }
        }
        if (exited_at) |t| {
            // Drain what the descendants flushed, then stop waiting for them.
            if (elapsed -| t >= POST_EXIT_DRAIN_MS) break;
            continue;
        }
        if (opts.token != null and opts.token.?.isCancelled()) {
            result.cancelled = true;
        } else if (elapsed > opts.timeout_ms) {
            result.timed_out = true;
        }
        if (result.cancelled or result.timed_out) {
            killGroup(pid);
            killed_at = elapsed;
        }
    }

    if (reaped != null) {
        // Already reaped: never signal a possibly recycled process group again.
        group_active = false;
        if (opts.token) |t| t.pgid.store(0, .release);
    }
    const term = reaped orelse try child.wait(io);
    result.exit_code = switch (term) {
        .exited => |c| c,
        .signal => |sig| -@as(i64, @intCast(@backingInt(sig))),
        else => -1,
    };
    result.stdout = try out.toOwnedSlice(allocator);
    errdefer allocator.free(result.stdout);
    result.stderr = try err_out.toOwnedSlice(allocator);
    return result;
}

/// Non-blocking reap of the direct child. Returns its term once it has exited,
/// even while descendants still hold the stdout/stderr pipes. Reaping here
/// means the caller must not call `Child.wait` afterwards.
fn tryReapExited(child: *std.process.Child) ?std.process.Child.Term {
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
    var r = try run(alloc, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", "echo hi; echo err >&2; exit 3" }, .cwd = "/tmp" });
    defer r.deinit(alloc);
    try std.testing.expectEqualStrings("hi\n", r.stdout);
    try std.testing.expectEqualStrings("err\n", r.stderr);
    try std.testing.expectEqual(@as(i64, 3), r.exit_code);
}

test "run kills the process group on timeout" {
    const alloc = std.testing.allocator;
    var r = try run(alloc, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", "sleep 30 & sleep 30" }, .cwd = "/tmp", .timeout_ms = 300 });
    defer r.deinit(alloc);
    try std.testing.expect(r.timed_out);
}

test "run keeps the command alive past the output cap" {
    const alloc = std.testing.allocator;
    var r = try run(alloc, std.testing.io, .{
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
        .argv = &.{ "/bin/sh", "-c", "cat" },
        .cwd = "/tmp",
        .stdin_data = payload,
    });
    defer r.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 0), r.exit_code);
    try std.testing.expectEqualStrings(payload, r.stdout);
}

test "run passes custom environ_map to child" {
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("PYLON_TEST_VAR", "hook-env-ok");
    var r = try run(alloc, std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "printf '%s' \"$PYLON_TEST_VAR\"" },
        .cwd = "/tmp",
        .environ_map = &env,
    });
    defer r.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 0), r.exit_code);
    try std.testing.expectEqualStrings("hook-env-ok", r.stdout);
}
