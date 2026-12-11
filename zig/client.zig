//! Shared native CLI context and NDJSON daemon connection. Command adapters only
//! know requests and replies; startup, workspace selection and framing live here.
const std = @import("std");
pub const Paths = @import("client_paths.zig").Paths;
pub const Value = std.json.Value;
pub fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub const Context = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    paths: Paths,
    session_id: ?[]const u8 = null,
    open_tui: bool = false,
    version: []const u8 = "dev",
    changelog: []const u8 = "",
    tui_binary: []const u8 = "",
    last_error: ?[]const u8 = null,
    mute_errors: bool = false,

    pub fn out(self: *Context, bytes: []const u8) !void {
        try std.Io.File.stdout().writeStreamingAll(self.io, bytes);
    }
    pub fn err(self: *Context, bytes: []const u8) !void {
        try std.Io.File.stderr().writeStreamingAll(self.io, bytes);
    }
    pub fn print(self: *Context, comptime fmt: []const u8, args: anytype) !void {
        try self.out(try std.fmt.allocPrint(self.allocator, fmt, args));
    }
    pub fn fail(self: *Context, message: []const u8) error{CommandFailed} {
        self.last_error = message;
        if (!self.mute_errors) {
            self.err(message) catch {};
            self.err("\n") catch {};
        }
        return error.CommandFailed;
    }
    pub fn connect(self: *Context) !Connection {
        return self.connectOptions(.{});
    }
    pub fn connectOptions(self: *Context, options: struct { restart_stale: bool = true }) !Connection {
        if (options.restart_stale) try self.paths.stopStale(self.allocator, self.io);
        var spawned_pid: ?std.posix.pid_t = null;
        for (0..50) |attempt| {
            var conn = Connection.open(self) catch |connect_err| {
                if (attempt == 0) {
                    const child = self.paths.spawnChild(self.io) catch |spawn_err| {
                        return self.fail(try std.fmt.allocPrint(self.allocator, "Could not start pylond at {s}: {s}", .{ self.paths.binary, @errorName(spawn_err) }));
                    };
                    spawned_pid = child.id;
                } else if (spawned_pid) |pid| {
                    var status: c_int = 0;
                    const waited = std.c.waitpid(pid, &status, std.c.W.NOHANG);
                    if (waited == pid) {
                        const wstatus: u32 = @bitCast(status);
                        if (std.c.W.IFEXITED(wstatus)) {
                            return self.fail(try std.fmt.allocPrint(self.allocator, "pylond exited during startup (exit {d}). Run 'pylon-agent doctor' to diagnose.", .{std.c.W.EXITSTATUS(wstatus)}));
                        }
                        if (std.c.W.IFSIGNALED(wstatus)) {
                            return self.fail(try std.fmt.allocPrint(self.allocator, "pylond exited during startup (signal {d}). Run 'pylon-agent doctor' to diagnose.", .{std.c.W.TERMSIG(wstatus)}));
                        }
                        return self.fail("pylond exited during startup. Run 'pylon-agent doctor' to diagnose.");
                    }
                }
                if (attempt == 49) return self.fail(try std.fmt.allocPrint(self.allocator, "Failed to connect to pylond at {s}: {s}", .{ self.paths.socket, @errorName(connect_err) }));
                try self.io.sleep(.fromMilliseconds(100), .awake);
                continue;
            };
            errdefer conn.deinit();
            const selected = try conn.request("workspace.select", .{ .path = self.paths.workspace }, "workspace.selected");
            conn.supports_session_trace = boolean(field(selected, "payload"), "session_trace");
            conn.supports_long_tasks_result = boolean(field(selected, "payload"), "long_tasks_result");
            return conn;
        }
        unreachable;
    }
};

pub fn field(v: Value, key: []const u8) Value {
    return if (v == .object) v.object.get(key) orelse .null else .null;
}
pub fn text(v: Value, key: []const u8) []const u8 {
    const x = field(v, key);
    return if (x == .string) x.string else "";
}
pub fn boolean(v: Value, key: []const u8) bool {
    const x = field(v, key);
    return x == .bool and x.bool;
}
pub fn integer(v: Value, key: []const u8) i64 {
    const x = field(v, key);
    return if (x == .integer) x.integer else 0;
}
pub fn stringify(a: std.mem.Allocator, value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
}
pub fn uuid(ctx: *Context) ![]const u8 {
    var bytes: [16]u8 = undefined;
    ctx.io.random(&bytes);
    bytes[6] = (bytes[6] & 15) | 64;
    bytes[8] = (bytes[8] & 63) | 128;
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return std.fmt.allocPrint(ctx.allocator, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] });
}
pub fn path(ctx: *Context, p: []const u8) ![]const u8 {
    return std.fs.path.resolve(ctx.allocator, &.{ ctx.paths.workspace, p });
}
pub fn run(ctx: *Context, argv: []const []const u8) !std.process.RunResult {
    return std.process.run(ctx.allocator, ctx.io, .{ .argv = argv, .cwd = .{ .path = ctx.paths.workspace }, .environ_map = ctx.env, .stdout_limit = .limited(16 * 1024 * 1024) });
}
pub fn readStdin(ctx: *Context) ![]const u8 {
    var bytes: std.ArrayList(u8) = .empty;
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = std.Io.File.stdin().readStreaming(ctx.io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => return bytes.toOwnedSlice(ctx.allocator),
            else => return err,
        };
        if (n == 0) return bytes.toOwnedSlice(ctx.allocator);
        try bytes.appendSlice(ctx.allocator, buf[0..n]);
    }
}

pub const Connection = struct {
    ctx: *Context,
    stream: std.Io.net.Stream,
    buffer: std.ArrayList(u8) = .empty,
    supports_session_trace: bool = false,
    supports_long_tasks_result: bool = false,

    /// No spawning or workspace mutation: also used by `daemon status`.
    pub fn open(ctx: *Context) !Connection {
        const address = try std.Io.net.UnixAddress.init(ctx.paths.socket);
        return .{ .ctx = ctx, .stream = try address.connect(ctx.io) };
    }
    pub fn deinit(self: *Connection) void {
        self.stream.close(self.ctx.io);
        self.buffer.deinit(self.ctx.allocator);
    }
    pub fn send(self: *Connection, kind: []const u8, payload: anytype) !void {
        // Zig's untyped .{} is an empty tuple, which JSON encodes as [].
        // Daemon command payloads are objects, including empty requests.
        const wire_payload = if (@TypeOf(payload) == @TypeOf(.{})) @as(struct {}, .{}) else payload;
        const bytes = try stringify(self.ctx.allocator, .{ .type = kind, .payload = wire_payload });
        defer self.ctx.allocator.free(bytes);
        try self.write(bytes);
        try self.write("\n");
    }
    pub fn sendValue(self: *Connection, kind: []const u8, payload: Value) !void {
        try self.send(kind, payload);
    }
    pub fn write(self: *Connection, bytes: []const u8) !void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const n = std.c.send(self.stream.socket.handle, bytes[offset..].ptr, bytes.len - offset, std.c.MSG.NOSIGNAL);
            switch (std.c.errno(n)) {
                .SUCCESS => if (n > 0) {
                    offset += @intCast(n);
                } else return error.Disconnected,
                .INTR => continue,
                else => return error.Disconnected,
            }
        }
    }
    /// Returns null on timeout. Parsed values belong to the command's arena.
    pub fn next(self: *Connection, timeout_ms: i32) !?Value {
        return self.nextAlloc(self.ctx.allocator, timeout_ms);
    }
    /// Long-lived adapters supply a per-message arena; framing remains owned by
    /// the connection while parsed event values live only as long as that arena.
    pub fn nextAlloc(self: *Connection, allocator: std.mem.Allocator, timeout_ms: i32) !?Value {
        const deadline_ms: ?i64 = if (timeout_ms > 0)
            std.Io.Timestamp.now(self.ctx.io, .awake).toMilliseconds() + timeout_ms
        else
            null;
        while (true) {
            if (std.mem.indexOfScalar(u8, self.buffer.items, '\n')) |end| {
                const parsed = std.json.parseFromSliceLeaky(Value, allocator, self.buffer.items[0..end], .{ .allocate = .alloc_always }) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => {
                        self.consume(end + 1);
                        continue;
                    },
                };
                self.consume(end + 1);
                return parsed;
            }
            const wait_ms: i32 = if (deadline_ms) |dl| blk: {
                const rem = dl - std.Io.Timestamp.now(self.ctx.io, .awake).toMilliseconds();
                if (rem <= 0) return null;
                break :blk @intCast(rem);
            } else timeout_ms;
            var fd = [_]std.c.pollfd{.{ .fd = self.stream.socket.handle, .events = std.c.POLL.IN, .revents = 0 }};
            const ready = std.c.poll(&fd, 1, wait_ms);
            if (ready == 0) return null;
            if (ready < 0) {
                if (std.c.errno(ready) == .INTR) {
                    if (timeout_ms == 0) return null;
                    continue;
                }
                return error.SocketReadFailed;
            }
            var buf: [32768]u8 = undefined;
            const n = std.c.recv(self.stream.socket.handle, &buf, buf.len, 0);
            if (n == 0) return self.ctx.fail("Daemon disconnected while waiting for a reply");
            if (n < 0) {
                if (std.c.errno(n) == .INTR) continue;
                return error.SocketReadFailed;
            }
            try self.buffer.appendSlice(self.ctx.allocator, buf[0..@intCast(n)]);
        }
    }
    fn consume(self: *Connection, count: usize) void {
        const rest = self.buffer.items.len - count;
        std.mem.copyForwards(u8, self.buffer.items[0..rest], self.buffer.items[count..]);
        self.buffer.items.len = rest;
    }
    pub fn waitEvent(self: *Connection, kind: []const u8) !Value {
        while (try self.next(5000)) |ev| {
            if (integer(ev, "seq") != 0) continue;
            if (std.mem.eql(u8, text(ev, "type"), "error")) return self.ctx.fail(text(field(ev, "payload"), "message"));
            if (std.mem.eql(u8, text(ev, "type"), kind)) return ev;
        }
        return self.ctx.fail(try std.fmt.allocPrint(self.ctx.allocator, "Timed out waiting for daemon event {s}", .{kind}));
    }
    pub fn request(self: *Connection, kind: []const u8, payload: anytype, reply_kind: []const u8) !Value {
        try self.send(kind, payload);
        return self.waitEvent(reply_kind);
    }
    pub fn snapshot(self: *Connection, requested_id: ?[]const u8, factory: bool) !Value {
        var id = requested_id;
        if (id != null and std.mem.eql(u8, id.?, "latest")) {
            const reply = try self.request("session.list", .{ .query = "", .scope = "workspace" }, "session.list_result");
            const sessions = field(field(reply, "payload"), "sessions");
            if (sessions != .array or sessions.array.items.len == 0) return self.ctx.fail("No sessions in this workspace");
            id = text(sessions.array.items[0], "id");
        }
        if (id) |session| return self.request("session.attach", .{ .session_id = session }, "session.snapshot");
        return self.request("session.create", .{ .session_id = try uuid(self.ctx), .title = if (factory) "Factory run" else "Headless session", .factory_cli = factory }, "session.snapshot");
    }
};

test "wire field helpers handle missing and heterogeneous values" {
    const p = try std.json.parseFromSlice(Value, std.testing.allocator, "{\"name\":\"hi\",\"n\":3,\"ok\":true}", .{});
    defer p.deinit();
    try std.testing.expectEqualStrings("hi", text(p.value, "name"));
    try std.testing.expectEqual(@as(i64, 3), integer(p.value, "n"));
    try std.testing.expect(boolean(p.value, "ok"));
    try std.testing.expectEqualStrings("", text(p.value, "missing"));
}

test "connection event arenas can be freed without losing buffered frames" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var ctx: Context = .{
        .allocator = a,
        .io = std.testing.io,
        .env = &env,
        .paths = .{ .home = "", .socket = "", .workspace = "", .binary = "", .python = "" },
    };
    // Every read has a complete buffered line, so no socket is accessed.
    var conn: Connection = .{ .ctx = &ctx, .stream = undefined };
    defer conn.buffer.deinit(a);
    try conn.buffer.appendSlice(a, "malformed\n{\"type\":\"one\",\"payload\":{\"text\":\"first\"}}\n{\"type\":\"two\"}\n");
    {
        var event_arena = std.heap.ArenaAllocator.init(a);
        defer event_arena.deinit();
        const ev = (try conn.nextAlloc(event_arena.allocator(), 0)).?;
        try std.testing.expectEqualStrings("one", text(ev, "type"));
        try std.testing.expectEqualStrings("first", text(field(ev, "payload"), "text"));
    }
    var next_arena = std.heap.ArenaAllocator.init(a);
    defer next_arena.deinit();
    try std.testing.expectEqualStrings("two", text((try conn.nextAlloc(next_arena.allocator(), 0)).?, "type"));
    try std.testing.expectEqual(@as(usize, 0), conn.buffer.items.len);
}
