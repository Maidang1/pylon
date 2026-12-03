const std = @import("std");
const TaskGroup = @import("../util/tasks.zig").TaskGroup;
const shell = @import("../ptc/shell.zig");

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
        self.allocator.destroy(self);
    }

    pub fn sendLine(self: *StdioTransport, json_line: []const u8) !void {
        self.write_mutex.lockUncancelable(self.io);
        defer self.write_mutex.unlock(self.io);
        const f = self.stdin_file orelse return error.NotRunning;
        var buf: [4096]u8 = undefined;
        var fw = f.writer(self.io, &buf);
        try fw.interface.writeAll(json_line);
        try fw.interface.writeByte('\n');
        try fw.interface.flush();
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
        const pid = self.pgid;
        self.state_mutex.unlock(self.io);

        self.closeStdin();

        if (!self.waitReadersFor(2000) and pid > 1) {
            std.posix.kill(-pid, .TERM) catch {};
            if (!self.waitReadersFor(2000)) {
                std.posix.kill(-pid, .KILL) catch {};
            }
        }

        self.state_mutex.lockUncancelable(self.io);
        while (self.readers_running > 0) self.state_cond.waitUncancelable(self.io, &self.state_mutex);
        var ch = self.child;
        self.child = null;
        self.state_mutex.unlock(self.io);
        if (ch) |*c| _ = c.wait(self.io) catch {};

        self.stderr_tail.deinit(self.allocator);
        self.allocator.destroy(self);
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

    fn stdoutLoop(self: *StdioTransport, file: std.Io.File) void {
        defer self.readerExited();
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
            if (trimmed.len > 0 and trimmed.len <= MAX_LINE_BYTES) {
                self.callbacks.on_line(self.callbacks.ctx, trimmed);
            }
            if (eof) break;
        }
    }

    fn stderrLoop(self: *StdioTransport, file: std.Io.File) void {
        defer self.readerExited();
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
            if (line.len > 1) self.appendStderr(line);
            if (eof) break;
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
        var notify_exit = false;
        var ch_opt: ?std.process.Child = null;
        var tail: []u8 = &.{};

        self.state_mutex.lockUncancelable(self.io);
        self.readers_running -= 1;
        self.state_cond.broadcast(self.io);
        if (self.readers_running == 0 and !self.closing) {
            notify_exit = true;
            ch_opt = self.child;
            self.child = null;
            tail = self.allocator.dupe(u8, self.stderr_tail.items) catch &.{};
        }
        self.state_mutex.unlock(self.io);

        if (notify_exit) {
            defer if (tail.len > 0) self.allocator.free(tail);
            var exit_code: i64 = -1;
            if (ch_opt) |*ch| {
                const term = ch.wait(self.io) catch null;
                if (term) |tm| {
                    exit_code = switch (tm) {
                        .exited => |c| c,
                        .signal => |sig| -@as(i64, @intCast(@intFromEnum(sig))),
                        else => -1,
                    };
                }
            }
            self.callbacks.on_exit(self.callbacks.ctx, exit_code, tail);
        }
    }
};
