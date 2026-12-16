//! Shared native CLI context and NDJSON daemon connection. Command adapters only
//! know requests and replies; startup, workspace selection and framing live here.
const wire = @import("../../core/protocol/wire.zig");
const std = @import("std");
const process = @import("../../core/process.zig");
pub const Paths = @import("paths.zig").Paths;
pub const SubagentEffort = @import("../../core/protocol/frames.zig").SubagentEffort;
pub const Value = std.json.Value;
const values = @import("../../core/values.zig");
pub const field = values.field;
pub const text = values.text;
pub const boolean = values.boolean;
pub const integer = values.integer;
pub const stringify = values.stringify;
pub const uuid = values.uuid;
pub const path = values.path;
pub const eq = values.eq;

pub const Context = struct {
    private_daemon: bool = false,
    no_session: bool = false,
    verbose: bool = false,
    session_dir: ?[]const u8 = null,
    launch_options: ?@import("../../core/protocol/launch.zig").Options = null,
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    paths: Paths,
    session_id: ?[]const u8 = null,
    subagent_effort: ?SubagentEffort = null,
    autonomous: ?@import("../../core/protocol/autonomous.zig").Config = null,
    open_tui: bool = false,
    browse_sessions: bool = false,
    workspace_override: bool = false,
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
        var lock_wait_until: ?usize = null;
        for (0..50) |attempt| {
            var conn = Connection.open(self) catch |connect_err| {
                if (attempt == 0 and !self.private_daemon) {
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
                            const code = std.c.W.EXITSTATUS(wstatus);
                            if (code == 1 and self.paths.isHomeLocked(self.allocator, self.io)) {
                                spawned_pid = null;
                                lock_wait_until = @min(attempt + 15, 49);
                                try self.io.sleep(.fromMilliseconds(100), .awake);
                                continue;
                            }
                            return self.fail(try std.fmt.allocPrint(self.allocator, "pylond exited during startup (exit {d}). Run 'pylon-agent daemon logs' or 'pylon-agent doctor' to diagnose.", .{code}));
                        }
                        if (std.c.W.IFSIGNALED(wstatus)) {
                            return self.fail(try std.fmt.allocPrint(self.allocator, "pylond exited during startup (signal {d}). Run 'pylon-agent daemon logs' or 'pylon-agent doctor' to diagnose.", .{std.c.W.TERMSIG(wstatus)}));
                        }
                        return self.fail("pylond exited during startup. Run 'pylon-agent daemon logs' or 'pylon-agent doctor' to diagnose.");
                    }
                }
                if (lock_wait_until) |until| {
                    if (attempt >= until) {
                        const lock_path = try self.paths.lockPath(self.allocator);
                        return self.fail(try std.fmt.allocPrint(self.allocator, "pylond exited during startup (exit 1): another pylond holds {s}, but {s} is unreachable ({s}). Run 'pylon-agent doctor' or 'pylon-agent daemon logs'.", .{ lock_path, self.paths.socket, @errorName(connect_err) }));
                    }
                }
                if (attempt == 49) return self.fail(try std.fmt.allocPrint(self.allocator, "Failed to connect to pylond at {s}: {s}", .{ self.paths.socket, @errorName(connect_err) }));
                try self.io.sleep(.fromMilliseconds(100), .awake);
                continue;
            };
            errdefer conn.deinit();
            try conn.sendCommand(.{ .@"workspace.select" = .{ .path = self.paths.workspace, .launch = self.launch_options } });
            const selected = try conn.waitTyped(.@"workspace.selected");
            conn.supports_review_target = selected.review_target;
            conn.supports_session_trace = selected.session_trace;
            conn.supports_long_tasks_result = selected.long_tasks_result;
            conn.supports_schedule_catalog = selected.schedule_catalog;
            return conn;
        }
        unreachable;
    }
};

pub fn run(ctx: *Context, argv: []const []const u8) !std.process.RunResult {
    return process.capture(ctx.allocator, ctx.io, .{
        .token = null,
        .argv = argv,
        .cwd = ctx.paths.workspace,
        .environ_map = ctx.env,
        .timeout_ms = 60_000,
        .max_output = 16 * 1024 * 1024,
    });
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
    protocol_version: ?u16 = null,
    supports_review_target: bool = false,
    supports_session_trace: bool = false,
    supports_long_tasks_result: bool = false,
    supports_schedule_catalog: bool = false,

    /// No spawning or workspace mutation: also used by `daemon status`.
    pub fn open(ctx: *Context) !Connection {
        const address = try std.Io.net.UnixAddress.init(ctx.paths.socket);
        return .{ .ctx = ctx, .stream = try address.connect(ctx.io) };
    }
    pub fn deinit(self: *Connection) void {
        self.stream.close(self.ctx.io);
        self.buffer.deinit(self.ctx.allocator);
    }
    pub fn sendCommand(self: *Connection, command: wire.CommandPayload) !void {
        const bytes = try wire.encodeCommandVersion(self.ctx.allocator, command, self.protocol_version);
        defer self.ctx.allocator.free(bytes);
        try self.write(bytes);
        try self.write("\n");
    }

    pub fn waitTyped(self: *Connection, comptime tag: wire.Event) !@FieldType(wire.EventPayload, @tagName(tag)) {
        const ev = try self.waitEvent(@tagName(tag));
        return @field(try wire.decodeEvent(self.ctx.allocator, tag, field(ev, "payload")), @tagName(tag));
    }

    pub fn send(self: *Connection, kind: []const u8, payload: anytype) !void {
        // Zig's untyped .{} is an empty tuple, which JSON encodes as [].
        // Daemon command payloads are objects, including empty requests.
        const wire_payload = if (@TypeOf(payload) == @TypeOf(.{})) @as(struct {}, .{}) else payload;
        const bytes = try stringify(self.ctx.allocator, .{ .type = kind, .version = self.protocol_version, .payload = wire_payload });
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
                if (parsed == .object) {
                    try wire.checkVersion(parsed.object);
                    if (parsed.object.contains("version")) self.protocol_version = wire.version;
                }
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
            if (std.mem.eql(u8, text(ev, "type"), "error")) {
                const failure = try wire.decodeEvent(self.ctx.allocator, .@"error", field(ev, "payload"));
                return self.ctx.fail(failure.@"error".message);
            }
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
            try self.sendCommand(.{ .@"session.list" = .{ .scope = "workspace" } });
            const list = try self.waitTyped(.@"session.list_result");
            if (list.sessions.len == 0) return self.ctx.fail("No sessions in this workspace");
            id = list.sessions[0].id;
        }
        if (id) |session| {
            try self.sendCommand(.{ .@"session.attach" = .{ .session_id = session } });
        } else {
            try self.sendCommand(.{ .@"session.create" = .{
                .session_id = try uuid(self.ctx),
                .title = if (factory) "Factory run" else "Headless session",
                .factory_cli = factory,
                .subagent_effort = self.ctx.subagent_effort,
            } });
        }
        return self.waitEvent("session.snapshot");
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

test "a version error consumes only its frame and legacy replies still decode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx: Context = undefined;
    ctx.allocator = arena.allocator();
    ctx.io = std.testing.io;
    var conn: Connection = .{ .ctx = &ctx, .stream = undefined };
    try conn.buffer.appendSlice(ctx.allocator,
        \\{"version":2,"type":"workspace.selected","payload":{}}
        \\{"type":"workspace.selected","extra":1,"payload":{"review_target":true,"unknown":{"x":true}}}
        \\
    );
    try std.testing.expectError(error.UnsupportedProtocolVersion, conn.next(0));
    const caps = try conn.waitTyped(.@"workspace.selected");
    try std.testing.expect(caps.review_target);
    try std.testing.expect(!caps.long_tasks_result);
}
