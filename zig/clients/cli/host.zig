//! Host commands which don't need a session: diagnosis, updates and worktrees.
const std = @import("std");
const core = @import("../shared/client.zig");
const Context = core.Context;
const eq = core.eq;
const cwd = std.Io.Dir.cwd;

pub fn run(ctx: *Context, args: []const []const u8) !u8 {
    if (eq(args[0], "update")) return @import("update.zig").run(ctx, args[1..]);
    if (eq(args[0], "incident")) return @import("incident.zig").run(ctx, args[1..], try logPath(ctx));
    if (eq(args[0], "doctor") or eq(args[0], "status") or eq(args[0], "shutdown")) {
        const code = try @import("host_services.zig").run(ctx, args);
        // Preserve the original isolated installation check for plain doctor.
        if (args.len == 1 and eq(args[0], "doctor")) return doctor(ctx);
        return code;
    }
    if (args.len < 2) return ctx.fail("Usage: pylon-agent daemon status [--json] | logs [--lines N] | restart");
    if (eq(args[1], "status")) return status(ctx, args[2..]);
    if (eq(args[1], "logs")) return logs(ctx, args[2..]);
    if (eq(args[1], "restart") and args.len == 2) {
        try restart(ctx);
        try ctx.print("pylon {s} daemon ready at {s}\n", .{ ctx.version, ctx.paths.socket });
        return 0;
    }
    return ctx.fail("Usage: pylon-agent daemon status [--json] | logs [--lines N] | restart");
}

const ProcessInfo = struct {
    state: []const u8,
    pid: ?i32 = null,
    command: ?[]const u8 = null,
    elapsed: ?[]const u8 = null,
    detail: ?[]const u8 = null,
};
pub const HomeLock = struct {
    held: bool = false,
    path: []const u8,
    process: ProcessInfo = .{ .state = "missing" },
};
pub fn inspectHomeLock(ctx: *Context) !HomeLock {
    const lock_path = try ctx.paths.lockPath(ctx.allocator);
    if (!ctx.paths.isHomeLocked(ctx.allocator, ctx.io)) return .{ .path = lock_path };
    const bytes = cwd().readFileAlloc(ctx.io, lock_path, ctx.allocator, .limited(128)) catch {
        return .{ .held = true, .path = lock_path };
    };
    if (std.mem.trim(u8, bytes, " \t\r\n").len == 0) return .{ .held = true, .path = lock_path };
    return .{ .held = true, .path = lock_path, .process = try inspectPidBytes(ctx, bytes) };
}
pub fn inspectPid(ctx: *Context) !ProcessInfo {
    const file = try std.fmt.allocPrint(ctx.allocator, "{s}.pid", .{ctx.paths.socket});
    const bytes = cwd().readFileAlloc(ctx.io, file, ctx.allocator, .limited(128)) catch |err| return .{
        .state = if (err == error.FileNotFound) "missing" else "unavailable",
        .detail = @errorName(err),
    };
    return inspectPidBytes(ctx, bytes);
}
fn inspectPidBytes(ctx: *Context, bytes: []const u8) !ProcessInfo {
    const raw = std.mem.trim(u8, bytes, " \t\r\n");
    if (raw.len == 0) return .{ .state = "invalid" };
    for (raw) |c| if (!std.ascii.isDigit(c)) return .{ .state = "invalid" };
    const pid = std.fmt.parseInt(i32, raw, 10) catch return .{ .state = "invalid" };
    if (pid <= 1) return .{ .state = "invalid" };
    const result = core.run(ctx, &.{ "ps", "-p", raw, "-o", "etime=", "-o", "comm=" }) catch |err| return .{ .state = "unavailable", .pid = pid, .detail = @errorName(err) };
    if (!result.term.success()) return .{ .state = if (result.term == .exited and result.term.exited == 1 and result.stderr.len == 0) "stale" else "unavailable", .pid = pid };
    const line = std.mem.trim(u8, result.stdout, " \t\r\n");
    const split = std.mem.indexOfAny(u8, line, " \t") orelse return .{ .state = "unavailable", .pid = pid };
    const command = std.mem.trimStart(u8, line[split..], " \t");
    return .{ .state = if (eq(std.fs.path.basename(command), "pylond")) "pylond" else "other", .pid = pid, .elapsed = line[0..split], .command = command };
}
const Probe = struct { reachable: bool = false, detail: []const u8 };
fn probe(ctx: *Context) Probe {
    var quiet = ctx.*;
    quiet.mute_errors = true;
    var conn = core.Connection.open(&quiet) catch |err| return .{ .detail = if (err == error.FileNotFound) "ENOENT" else @errorName(err) };
    defer conn.deinit();
    conn.sendCommand(.{ .@"config.get" = .{} }) catch return .{ .detail = "Could not query pylond" };
    const deadline = std.Io.Clock.awake.now(ctx.io).addDuration(.fromMilliseconds(1500));
    while (std.Io.Clock.awake.now(ctx.io).compare(.lt, deadline)) {
        const ev = (conn.next(100) catch return .{ .detail = "Socket closed without a response" }) orelse continue;
        if (eq(core.text(ev, "type"), "config.snapshot")) return .{ .reachable = true, .detail = "pylond responded" };
        if (eq(core.text(ev, "type"), "error")) return .{ .detail = "pylond rejected config.get" };
    }
    return .{ .detail = "Timed out waiting for pylond" };
}
fn logPath(ctx: *Context) ![]const u8 {
    return @import("../shared/logs.zig").daemonPath(ctx.allocator, ctx.paths);
}
fn status(ctx: *Context, args: []const []const u8) !u8 {
    if (args.len > 1 or (args.len == 1 and !eq(args[0], "--json"))) return ctx.fail("Usage: pylon-agent daemon status [--json]");
    var info = try inspectPid(ctx);
    const socket = probe(ctx);
    var lock: ?HomeLock = null;
    if (!socket.reachable and eq(info.state, "missing")) {
        const home_lock = try inspectHomeLock(ctx);
        if (home_lock.held) {
            lock = home_lock;
            if (eq(home_lock.process.state, "pylond")) info = home_lock.process;
        }
    }
    const state = if (socket.reachable) "running" else if (eq(socket.detail, "ENOENT") and eq(info.state, "missing") and lock == null) "stopped" else "unreachable";
    const pidfile = try std.fmt.allocPrint(ctx.allocator, "{s}.pid", .{ctx.paths.socket});
    const log = try logPath(ctx);
    if (args.len != 0) {
        try ctx.print("{s}\n", .{try core.stringify(ctx.allocator, .{ .status = state, .socket = .{ .path = ctx.paths.socket, .reachable = socket.reachable, .detail = socket.detail }, .pid_file = pidfile, .process = info, .log_path = log })});
    } else {
        try ctx.print("daemon: {s}\nsocket: {s} ({s})\npid file: {s}\nprocess: {s}", .{ state, ctx.paths.socket, socket.detail, pidfile, info.state });
        if (info.pid) |pid| try ctx.print(" · PID {d}", .{pid});
        if (info.command) |command| try ctx.print(" · {s} · elapsed {s}", .{ command, info.elapsed orelse "" });
        if (lock) |home_lock| try ctx.print("\nhome lock: held ({s})", .{home_lock.path});
        try ctx.print("\nlog path: {s}\n", .{log});
    }
    return if (socket.reachable) 0 else 1;
}
fn logs(ctx: *Context, args: []const []const u8) !u8 {
    var count: []const u8 = "100";
    if (args.len != 0) {
        if (args.len != 2 or !eq(args[0], "--lines")) return ctx.fail("Usage: pylon-agent daemon logs [--lines N]");
        count = args[1];
        for (count) |c| if (!std.ascii.isDigit(c)) return ctx.fail("Usage: pylon-agent daemon logs [--lines N]");
        const n = std.fmt.parseInt(u64, count, 10) catch return ctx.fail("Usage: pylon-agent daemon logs [--lines N]");
        if (n == 0 or n > 9007199254740991) return ctx.fail("Usage: pylon-agent daemon logs [--lines N]");
    }
    const log = try logPath(ctx);
    const stat = cwd().statFile(ctx.io, log, .{}) catch |err| {
        if (err != error.FileNotFound) return err;
        return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "No daemon log at {s}. A detached daemon writes here when started by Pylon.", .{log}));
    };
    if (stat.kind != .file) return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Daemon log is not a regular file: {s}", .{log}));
    return inherit(ctx, &.{ "tail", "-n", count, log });
}
pub fn inherit(ctx: *Context, argv: []const []const u8) !u8 {
    var child = try std.process.spawn(ctx.io, .{ .argv = argv, .cwd = .{ .path = ctx.paths.workspace }, .environ_map = ctx.env, .stdin = .inherit, .stdout = .inherit, .stderr = .inherit });
    const term = try child.wait(ctx.io);
    return if (term == .exited) term.exited else 1;
}
fn stopPylond(ctx: *Context, pid: i32) !void {
    std.posix.kill(pid, .TERM) catch |err| switch (err) {
        error.ProcessNotFound => return,
        else => return err,
    };
    for (0..200) |i| {
        std.posix.kill(pid, @fromBackingInt(0)) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => return err,
        };
        if (i == 199) return ctx.fail("Timed out stopping pylond");
        try ctx.io.sleep(.fromMilliseconds(50), .awake);
    }
}
pub fn restart(ctx: *Context) !void {
    cwd().access(ctx.io, ctx.paths.binary, .{}) catch
        return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Missing daemon binary at {s}. Build it with bun run build:zig.", .{ctx.paths.binary}));
    const info = try inspectPid(ctx);
    if (eq(info.state, "other")) return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "PID {d} is not pylond", .{info.pid.?}));
    if (eq(info.state, "invalid") or eq(info.state, "unavailable")) return ctx.fail("Invalid or unavailable daemon PID");
    if (eq(info.state, "pylond")) {
        try stopPylond(ctx, info.pid.?);
    } else {
        const lock = try inspectHomeLock(ctx);
        if (lock.held) {
            if (eq(lock.process.state, "pylond")) {
                try stopPylond(ctx, lock.process.pid.?);
            } else {
                return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Another pylond is holding {s} without a valid PID file. Inspect with 'lsof {s}' and stop it before retrying.", .{ lock.path, lock.path }));
            }
        }
    }
    var conn = try ctx.connect();
    conn.deinit();
}

pub fn describeRelease(current: []const u8, latest: []const u8) []const u8 {
    const cur = std.SemanticVersion.parse(std.mem.trimStart(u8, current, "v")) catch return "Local development build";
    if (std.mem.endsWith(u8, current, "-dirty") or (std.mem.indexOf(u8, current, "-g") != null)) return "Local development build";
    const next = std.SemanticVersion.parse(std.mem.trimStart(u8, latest, "v")) catch return "Local development build";
    return switch (cur.order(next)) {
        .lt => "Update available",
        .eq => "Up to date",
        .gt => "Current version is ahead of npm latest",
    };
}
pub fn checkUpdate(ctx: *Context, target: []const u8, tag: []const u8) !u8 {
    const result = try core.run(ctx, &.{ "npm", "view", target, "version", "--json" });
    if (!result.term.success()) return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "npm version lookup failed: {s}", .{if (result.stderr.len > 0) std.mem.trim(u8, result.stderr, " \r\n") else try std.fmt.allocPrint(ctx.allocator, "exit {d}", .{if (result.term == .exited) result.term.exited else @as(u8, 1)})}));
    const parsed = std.json.parseFromSlice(core.Value, ctx.allocator, result.stdout, .{}) catch return ctx.fail("npm returned an invalid release version");
    if (parsed.value != .string) return ctx.fail("npm returned an invalid release version");
    const latest = parsed.value.string;
    _ = std.SemanticVersion.parse(std.mem.trimStart(u8, latest, "v")) catch return ctx.fail("npm returned an invalid release version");
    try ctx.print("Current: {s}\nnpm {s}: {s}\n{s}\n", .{ ctx.version, tag, latest, describeRelease(ctx.version, latest) });
    return 0;
}
fn doctor(ctx: *Context) !u8 {
    try ctx.print("pylon {s}\ndaemon: {s}\npython_script: {s}\n", .{ ctx.version, ctx.paths.binary, ctx.paths.python });
    for ([_][]const u8{ ctx.paths.binary, ctx.paths.python }) |p| cwd().access(ctx.io, p, .{}) catch return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "doctor failed: missing {s}", .{p}));
    const py_pkg_dir = std.fs.path.dirname(ctx.paths.python) orelse
        return ctx.fail("doctor failed: PYLON_PYTHON_SCRIPT needs a python/ptc_worker/runtime.py layout");
    const pyroot = std.fs.path.dirname(py_pkg_dir) orelse
        return ctx.fail("doctor failed: PYLON_PYTHON_SCRIPT needs a python/ptc_worker/runtime.py layout");
    const py = try core.run(ctx, &.{ "python3", "-c", "import sys; sys.path.insert(0, sys.argv[1]); import ptc_worker.runtime; print(sys.version.split()[0])", pyroot });
    if (!py.term.success()) return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "doctor failed: python3 check failed: {s}", .{py.stderr}));
    try ctx.print("python3: {s}\n", .{std.mem.trim(u8, py.stdout, "\r\n")});
    const tmp = try std.fmt.allocPrint(ctx.allocator, "/tmp/pylon-doc-{s}", .{try core.uuid(ctx)});
    try cwd().createDir(ctx.io, tmp, .default_dir);
    defer cwd().deleteTree(ctx.io, tmp) catch {};
    var isolated = ctx.*;
    isolated.paths.socket = try std.fs.path.join(ctx.allocator, &.{ tmp, "pylond.sock" });
    isolated.paths.workspace = tmp;
    // A separate home avoids contending with an already running user's daemon.
    isolated.paths.home = tmp;
    defer {
        const info = inspectPid(&isolated) catch ProcessInfo{ .state = "missing" };
        if (eq(info.state, "pylond")) {
            std.posix.kill(info.pid.?, .TERM) catch {};
            for (0..40) |_| {
                std.posix.kill(info.pid.?, @fromBackingInt(@intCast(0))) catch break;
                ctx.io.sleep(.fromMilliseconds(50), .awake) catch break;
            }
        }
    }
    var conn = try isolated.connect();
    conn.deinit();
    const lock = try inspectHomeLock(ctx);
    if (lock.held) {
        const socket = probe(ctx);
        if (!socket.reachable) {
            if (eq(lock.process.state, "pylond") and lock.process.pid != null) {
                return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "doctor failed: {s} is locked by pylond (PID {d}), but {s} is unreachable ({s}). Run 'pylon-agent daemon restart' or stop PID {d}.", .{ lock.path, lock.process.pid.?, ctx.paths.socket, socket.detail, lock.process.pid.? }));
            }
            return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "doctor failed: {s} is locked by another process, but {s} is unreachable ({s}). Inspect with 'lsof {s}' and stop the orphaned pylond process.", .{ lock.path, ctx.paths.socket, socket.detail, lock.path }));
        }
    }
    try ctx.out("status: ok\n");
    return 0;
}

test {
    _ = @import("host_services.zig");
    _ = @import("incident.zig");
}

test "release comparisons use semver and distinguish local builds" {
    try std.testing.expectEqualStrings("Update available", describeRelease("v1.9.0", "1.10.0"));
    try std.testing.expectEqualStrings("Up to date", describeRelease("1.10.0+build.1", "1.10.0"));
    try std.testing.expectEqualStrings("Current version is ahead of npm latest", describeRelease("2.0.0", "1.10.0"));
    for ([_][]const u8{ "dev", "c8899bf", "v1.10.0-7-gabc123-dirty" }) |v| try std.testing.expectEqualStrings("Local development build", describeRelease(v, "1.10.0"));
}
