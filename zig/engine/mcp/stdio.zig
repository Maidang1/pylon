const std = @import("std");
const TaskGroup = @import("../../core/tasks.zig").TaskGroup;
const shell = @import("../../core/process.zig");

const Allocator = std.mem.Allocator;

pub const STDERR_TAIL_BYTES = 16 * 1024;
pub const MAX_LINE_BYTES = 16 * 1024 * 1024;

pub const EnvPair = struct {
    key: []const u8,
    value: []const u8,
};

pub const Callbacks = struct {
    ctx: ?*anyopaque = null,
    on_line: *const fn (ctx: ?*anyopaque, line: []const u8) void,
    on_exit: *const fn (ctx: ?*anyopaque, exit_code: i64, stderr_tail: []const u8) void,
};

pub const StdioTransport = struct {
    allocator: Allocator,
    io: std.Io,
    tasks: *TaskGroup,
    callbacks: Callbacks,

    write_mutex: std.Io.Mutex = .init,
    stdin_file: ?std.Io.File = null,

    state_mutex: std.Io.Mutex = .init,
    state_cond: std.Io.Condition = .init,
    child: ?std.process.Child = null,
    pgid: std.posix.pid_t = 0,
    readers_running: u8 = 0,
    closing: bool = false,
    force_stop: std.atomic.Value(bool) = .init(false),
    stderr_tail: std.ArrayList(u8) = .empty,

    pub fn spawn(
        allocator: Allocator,
        io: std.Io,
        tasks: *TaskGroup,
        argv: []const []const u8,
        cwd: []const u8,
        base_env: ?*const std.process.Environ.Map,
        env_overrides: []const EnvPair,
        callbacks: Callbacks,
    ) !*StdioTransport {
        const self = try allocator.create(StdioTransport);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .tasks = tasks,
            .callbacks = callbacks,
        };

        var env_map: ?std.process.Environ.Map = null;
        defer if (env_map) |*m| m.deinit();
        if (env_overrides.len > 0) {
            if (base_env) |base| {
                env_map = try base.clone(allocator);
            } else {
                env_map = std.process.Environ.Map.init(allocator);
                if (std.c.getenv("PATH")) |p| try env_map.?.put("PATH", std.mem.span(p));
                if (std.c.getenv("HOME")) |h| try env_map.?.put("HOME", std.mem.span(h));
            }
            for (env_overrides) |kv| {
                try env_map.?.put(kv.key, kv.value);
            }
        }

        const child = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
            .environ_map = if (env_map) |*m| m else null,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = 0,
        });
        const pid = child.id.?;

        var child_owned = child;
        const out_f = child_owned.stdout.?;
        const err_f = child_owned.stderr.?;
        self.stdin_file = child_owned.stdin;
        child_owned.stdin = null;
        self.child = child_owned;
        self.pgid = pid;
        self.readers_running = 2;
        const fd = self.stdin_file.?.handle;
        const flags = std.c.fcntl(fd, std.posix.F.GETFL);
        const nonblock = @as(c_int, 1 << @bitOffsetOf(std.posix.O, "NONBLOCK"));
        if (flags < 0 or std.c.fcntl(fd, std.posix.F.SETFL, flags | nonblock) < 0) {
            self.abortSpawn(pid, 2);
            return error.NonblockingPipeFailed;
        }
        tasks.spawn(stdoutLoop, .{ self, out_f }) catch |err| {
            self.abortSpawn(pid, 2);
            return err;
        };
        tasks.spawn(stderrLoop, .{ self, err_f }) catch |err| {
            self.abortSpawn(pid, 1);
            return err;
        };
        return self;
    }

    fn abortSpawn(self: *StdioTransport, pid: std.posix.pid_t, decrement: u8) void {
        self.closeStdin();
        shell.killGroup(pid);
        self.state_mutex.lockUncancelable(self.io);
        self.closing = true;
        self.readers_running -= decrement;
        while (self.readers_running > 0) self.state_cond.waitUncancelable(self.io, &self.state_mutex);
        var ch = self.child;
        self.child = null;
        self.state_mutex.unlock(self.io);
        if (ch) |*c| _ = c.wait(self.io) catch {};
        self.stderr_tail.deinit(self.allocator);
        // spawn owns the allocation until it returns successfully.
    }

    pub fn sendLine(self: *StdioTransport, json_line: []const u8, budget: @import("budget.zig").Budget) !void {
        while (!self.write_mutex.tryLock()) {
            const ms = try budget.remaining(self.io);
            try self.io.sleep(.fromMilliseconds(@intCast(@min(ms, 10))), .awake);
        }
        defer self.write_mutex.unlock(self.io);
        const f = self.stdin_file orelse return error.NotRunning;
        var sent: usize = 0;
        // An incomplete NDJSON line cannot be followed by another request.
        errdefer if (sent != 0) {
            self.stdin_file = null;
            f.close(self.io);
            _ = self.signalChildGroup(.KILL);
        };
        while (sent <= json_line.len) {
            const ms = try budget.remaining(self.io);
            const bytes: []const u8 = if (sent == json_line.len) "\n" else json_line[sent..];
            const n = std.c.write(f.handle, bytes.ptr, bytes.len);
            if (n > 0) {
                sent += @intCast(n);
                continue;
            }
            switch (std.c.errno(n)) {
                .INTR => continue,
                .AGAIN => {
                    var pfd = [_]std.c.pollfd{.{ .fd = f.handle, .events = std.c.POLL.OUT, .revents = 0 }};
                    const ready = std.c.poll(&pfd, 1, @intCast(@min(ms, 25)));
                    if (ready < 0 and std.c.errno(ready) != .INTR) return error.WriteFailed;
                },
                else => return error.WriteFailed,
            }
        }
    }

    pub fn stderrTailDup(self: *StdioTransport) ![]u8 {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        return self.allocator.dupe(u8, self.stderr_tail.items);
    }

    fn closeStdin(self: *StdioTransport) void {
        self.write_mutex.lockUncancelable(self.io);
        const f = self.stdin_file;
        self.stdin_file = null;
        self.write_mutex.unlock(self.io);
        if (f) |file| file.close(self.io);
    }

    /// Orderly shutdown: close stdin -> wait 2s -> SIGTERM group -> wait 2s -> SIGKILL group -> join readers -> free.
    pub fn closeAndDestroy(self: *StdioTransport) void {
        self.state_mutex.lockUncancelable(self.io);
        self.closing = true;
        self.state_mutex.unlock(self.io);

        self.closeStdin();

        if (!self.waitReadersFor(2000)) {
            if (self.signalChildGroup(.TERM)) {
                if (!self.waitReadersFor(2000)) {
                    _ = self.signalChildGroup(.KILL);
                    _ = self.waitReadersFor(2000);
                }
            }
            // Detached descendants may still hold the pipe write end; let the
            // polling readers exit cleanly instead of hanging daemon shutdown.
            self.force_stop.store(true, .release);
        }

        self.state_mutex.lockUncancelable(self.io);
        while (self.readers_running > 0) self.state_cond.waitUncancelable(self.io, &self.state_mutex);
        self.state_mutex.unlock(self.io);

        self.stderr_tail.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn signalChildGroup(self: *StdioTransport, sig: std.posix.SIG) bool {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        if (self.pgid <= 1) return false;
        std.posix.kill(-self.pgid, sig) catch {};
        return true;
    }

    fn waitReadersFor(self: *StdioTransport, max_ms: u64) bool {
        var waited: u64 = 0;
        while (waited < max_ms) {
            self.state_mutex.lockUncancelable(self.io);
            const done = self.readers_running == 0;
            self.state_mutex.unlock(self.io);
            if (done) return true;
            self.io.sleep(.fromMilliseconds(25), .awake) catch {};
            waited += 25;
        }
        self.state_mutex.lockUncancelable(self.io);
        const done = self.readers_running == 0;
        self.state_mutex.unlock(self.io);
        return done;
    }

    fn readChunk(self: *StdioTransport, file: std.Io.File, buf: []u8) ?usize {
        while (true) {
            if (self.force_stop.load(.acquire)) return null;
            var pfd = [_]std.c.pollfd{.{ .fd = file.handle, .events = std.c.POLL.IN, .revents = 0 }};
            const ready = std.c.poll(&pfd, 1, 100);
            if (ready == 0) continue;
            if (ready < 0) {
                if (std.c.errno(ready) == .INTR) continue;
                return null;
            }
            const n = file.readStreaming(self.io, &.{buf}) catch |err| switch (err) {
                error.EndOfStream => return null,
                else => return null,
            };
            return if (n == 0) null else n;
        }
    }

    fn emitStdoutLine(self: *StdioTransport, raw_line: []const u8) void {
        const trimmed = std.mem.trim(u8, raw_line, " \r\t");
        if (trimmed.len > 0) self.callbacks.on_line(self.callbacks.ctx, trimmed);
    }

    fn stdoutLoop(self: *StdioTransport, file: std.Io.File) void {
        defer self.readerExited();
        var read_buf: [16 * 1024]u8 = undefined;
        var line_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer line_buf.deinit();
        var discarding = false;
        while (true) {
            const n = self.readChunk(file, &read_buf) orelse {
                if (!discarding) self.emitStdoutLine(line_buf.written());
                break;
            };
            var chunk = read_buf[0..n];
            while (chunk.len > 0) {
                if (discarding) {
                    const nl = std.mem.indexOfScalar(u8, chunk, '\n') orelse break;
                    discarding = false;
                    chunk = chunk[nl + 1 ..];
                    continue;
                }
                if (std.mem.indexOfScalar(u8, chunk, '\n')) |nl| {
                    const piece = chunk[0..nl];
                    if (line_buf.written().len + piece.len <= MAX_LINE_BYTES) {
                        line_buf.writer.writeAll(piece) catch break;
                        self.emitStdoutLine(line_buf.written());
                    }
                    line_buf.clearRetainingCapacity();
                    chunk = chunk[nl + 1 ..];
                } else {
                    if (line_buf.written().len + chunk.len > MAX_LINE_BYTES) {
                        line_buf.clearRetainingCapacity();
                        discarding = true;
                    } else line_buf.writer.writeAll(chunk) catch break;
                    break;
                }
            }
        }
    }

    /// stderr is a byte stream, not JSON-RPC lines: keep only the trailing cap
    /// and never buffer a whole line (which is unbounded for progress output).
    fn stderrLoop(self: *StdioTransport, file: std.Io.File) void {
        defer self.readerExited();
        var read_buf: [4096]u8 = undefined;
        while (true) {
            const n = self.readChunk(file, &read_buf) orelse break;
            self.appendStderr(read_buf[0..n]);
        }
    }

    fn appendStderr(self: *StdioTransport, chunk: []const u8) void {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        self.stderr_tail.appendSlice(self.allocator, chunk) catch {};
        if (self.stderr_tail.items.len > STDERR_TAIL_BYTES) {
            const drop = self.stderr_tail.items.len - STDERR_TAIL_BYTES;
            std.mem.copyForwards(u8, self.stderr_tail.items, self.stderr_tail.items[drop..]);
            self.stderr_tail.shrinkRetainingCapacity(STDERR_TAIL_BYTES);
        }
    }

    fn readerExited(self: *StdioTransport) void {
        self.state_mutex.lockUncancelable(self.io);
        if (self.readers_running == 1) {
            // Keep the final reader counted while it reaps and calls back. failAll
            // in on_exit can wake a handshake waiter that immediately starts teardown.
            var child = self.child.?;
            self.child = null;
            self.state_mutex.unlock(self.io);
            const term = child.wait(self.io) catch null;
            const exit_code: i64 = if (term) |t| switch (t) {
                .exited => |code| code,
                .signal => |sig| -@as(i64, @intCast(@backingInt(sig))),
                else => -1,
            } else -1;

            self.state_mutex.lockUncancelable(self.io);
            self.pgid = 0;
            if (!self.closing) {
                self.state_mutex.unlock(self.io);
                // Both pipes have finished, so the tail is immutable until teardown.
                self.callbacks.on_exit(self.callbacks.ctx, exit_code, self.stderr_tail.items);
                self.state_mutex.lockUncancelable(self.io);
            }
        }
        self.readers_running -= 1;
        self.state_cond.broadcast(self.io);
        self.state_mutex.unlock(self.io);
    }
};

test "stdio startup failure keeps the reader alive until the exit callback returns" {
    const Probe = struct {
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        exit_code: i64 = 0,
        saw_stderr: bool = false,

        fn line(_: ?*anyopaque, _: []const u8) void {}
        fn exited(ctx: ?*anyopaque, code: i64, tail: []const u8) void {
            const probe: *@This() = @ptrCast(@alignCast(ctx.?));
            probe.exit_code = code;
            probe.saw_stderr = std.mem.eql(u8, tail, "startup failed\n");
            probe.entered.set(std.testing.io);
            probe.release.waitUncancelable(std.testing.io);
        }
    };

    var probe: Probe = .{};
    var tasks = TaskGroup.init(std.testing.io);
    const transport = try StdioTransport.spawn(std.testing.allocator, std.testing.io, &tasks, &.{ "/bin/sh", "-c", "echo 'startup failed' >&2; exit 3" }, ".", null, &.{}, .{ .ctx = &probe, .on_line = Probe.line, .on_exit = Probe.exited });
    defer {
        probe.release.set(std.testing.io);
        tasks.wait();
        transport.closeAndDestroy();
    }

    probe.entered.waitUncancelable(std.testing.io);
    try std.testing.expectEqual(@as(i64, 3), probe.exit_code);
    try std.testing.expect(probe.saw_stderr);
    // The handshake waiter can request teardown as soon as failAll wakes it.
    // At that point the callback can still be using both the client and transport.
    try std.testing.expect(!transport.waitReadersFor(0));
}

test "stdio startup failure releases the child once when reader tasks are refused" {
    const Ignored = struct {
        fn line(_: ?*anyopaque, _: []const u8) void {}
        fn exited(_: ?*anyopaque, _: i64, _: []const u8) void {
            unreachable; // No reader was started.
        }
    };
    var tasks = TaskGroup.init(std.testing.io);
    tasks.close();
    try std.testing.expectError(error.ShuttingDown, StdioTransport.spawn(std.testing.allocator, std.testing.io, &tasks, &.{ "/bin/sh", "-c", "cat" }, ".", null, &.{}, .{ .on_line = Ignored.line, .on_exit = Ignored.exited }));
}
