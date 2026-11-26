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
    /// Per stream; the command is killed once exceeded.
    max_output: usize = 256 * 1024,
    token: ?*CancelToken = null,
    output: OutputCallback = .{},
};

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
/// and cooperative cancellation; the whole group is killed on any of them.
pub fn run(allocator: Allocator, io: std.Io, opts: RunOptions) !RunResult {
    var child = try std.process.spawn(io, .{
        .argv = opts.argv,
        .cwd = .{ .path = opts.cwd },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    const pid = child.id.?;
    if (opts.token) |t| t.attach(pid);
    defer if (opts.token) |t| t.pgid.store(0, .release);

    var mr_buf: std.Io.File.MultiReader.Buffer(2) = undefined;
    var mr: std.Io.File.MultiReader = undefined;
    mr.init(allocator, io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();

    const start = std.Io.Clock.awake.now(io);
    var result: RunResult = .{ .exit_code = -1, .stdout = &.{}, .stderr = &.{} };
    var killed = false;
    var sent_out: usize = 0;
    var sent_err: usize = 0;
    while (true) {
        const fill_res = mr.fill(64, .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } });
        emitBuffered(&mr, 0, .stdout, opts.max_output, &sent_out, opts.output);
        emitBuffered(&mr, 1, .stderr, opts.max_output, &sent_err, opts.output);
        fill_res catch |err| switch (err) {
            error.EndOfStream => break,
            error.Timeout => {},
            else => {
                killGroup(pid);
                return err;
            },
        };
        if (!killed) {
            const elapsed: u64 = @intCast(@max(start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds(), 0));
            if (opts.token != null and opts.token.?.isCancelled()) {
                result.cancelled = true;
            } else if (elapsed > opts.timeout_ms) {
                result.timed_out = true;
            } else if (mr.reader(0).buffered().len > opts.max_output or mr.reader(1).buffered().len > opts.max_output) {
                result.truncated = true;
            }
            if (result.cancelled or result.timed_out or result.truncated) {
                killGroup(pid);
                killed = true;
            }
        }
    }
    emitBuffered(&mr, 0, .stdout, opts.max_output, &sent_out, opts.output);
    emitBuffered(&mr, 1, .stderr, opts.max_output, &sent_err, opts.output);

    const term = child.wait(io) catch |err| {
        killGroup(pid);
        return err;
    };
    result.exit_code = switch (term) {
        .exited => |c| c,
        .signal => |s| -@as(i64, @intCast(@intFromEnum(s))),
        else => -1,
    };
    const out = try mr.toOwnedSlice(0);
    errdefer allocator.free(out);
    const err_out = try mr.toOwnedSlice(1);
    result.stdout = clampOwned(allocator, out, opts.max_output);
    result.stderr = clampOwned(allocator, err_out, opts.max_output);
    return result;
}

fn emitBuffered(
    mr: *std.Io.File.MultiReader,
    comptime index: usize,
    stream: StreamKind,
    max_output: usize,
    sent: *usize,
    output: OutputCallback,
) void {
    const buf = mr.reader(index).buffered();
    const capped = @min(buf.len, max_output);
    if (capped > sent.*) {
        output.emit(stream, buf[sent.*..capped]);
        sent.* = capped;
    }
}

fn clampOwned(allocator: Allocator, buf: []u8, max: usize) []u8 {
    if (buf.len <= max) return buf;
    return allocator.realloc(buf, max) catch buf;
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
