//! Resolve bundled or checkout-local assets and start the daemon independently
//! of the terminal process. All path storage belongs to the startup arena.
const std = @import("std");
const process = @import("../../core/process.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

extern "c" fn flock(fd: c_int, operation: c_int) c_int;
const LOCK_EX = 2;
const LOCK_NB = 4;

pub const Paths = struct {
    home: []const u8,
    socket: []const u8,
    workspace: []const u8,
    binary: []const u8,
    python: []const u8,
    environ_map: ?*const std.process.Environ.Map = null,

    pub fn init(arena: Allocator, io: Io, env: *const std.process.Environ.Map) !Paths {
        const bin_dir = try std.process.executableDirPathAlloc(io, arena);
        const workspace = try std.process.currentPathAlloc(io, arena);
        const home = try std.fs.path.resolve(arena, &.{ workspace, env.get("PYLON_HOME") orelse try std.fs.path.join(arena, &.{ env.get("HOME") orelse return error.HomeNotSet, ".pylon" }) });
        return .{
            .home = home,
            .environ_map = env,
            .socket = try std.fs.path.resolve(arena, &.{ workspace, env.get("PYLON_SOCK") orelse try std.fs.path.join(arena, &.{ home, "pylond.sock" }) }),
            .workspace = workspace,
            .binary = try std.fs.path.resolve(arena, &.{ workspace, env.get("PYLON_DAEMON_BIN") orelse try std.fs.path.join(arena, &.{ bin_dir, "pylond" }) }),
            .python = try std.fs.path.resolve(arena, &.{ workspace, env.get("PYLON_PYTHON_SCRIPT") orelse try std.fs.path.resolve(arena, &.{ bin_dir, "../../../python/ptc_worker/runtime.py" }) }),
        };
    }

    pub fn lockPath(paths: Paths, arena: Allocator) ![]const u8 {
        const session_dir = if (paths.environ_map) |env| blk: {
            const val = env.get("PYLON_SESSION_DIR") orelse break :blk null;
            break :blk if (val.len > 0) val else null;
        } else null;
        const dir = if (session_dir) |d|
            try std.fs.path.resolve(arena, &.{ paths.workspace, d })
        else
            paths.home;
        return std.fs.path.join(arena, &.{ dir, "pylond.lock" });
    }

    pub fn isHomeLocked(paths: Paths, arena: Allocator, io: Io) bool {
        const path = paths.lockPath(arena) catch return false;
        var file = Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only }) catch return false;
        defer file.close(io);
        const rc = flock(file.handle, LOCK_EX | LOCK_NB);
        return rc != 0 and std.c.errno(rc) == .AGAIN;
    }

    pub fn spawn(paths: Paths, io: Io) !void {
        _ = try paths.spawnChild(io);
    }

    pub fn spawnChild(paths: Paths, io: Io) !std.process.Child {
        const log = @import("logs.zig").daemon(io, paths) catch |err| blk: {
            std.log.warn("Cannot open daemon log ({s})", .{@errorName(err)});
            break :blk null;
        };
        defer if (log) |file| file.close(io);
        return std.process.spawn(io, .{
            .argv = &.{ paths.binary, "--socket", paths.socket, "--home", paths.home, "--python-script", paths.python, "--workspace", paths.workspace },
            .cwd = .{ .path = paths.workspace },
            .environ_map = paths.environ_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = if (log) |file| .{ .file = file } else .ignore,
            .pgid = 0,
        });
    }

    /// Request shutdown only for a live pylond identified by its own PID file.
    /// The daemon removes the socket and PID file on orderly shutdown.
    pub fn stopStale(paths: Paths, arena: Allocator, io: Io) !void {
        const cwd = Io.Dir.cwd();
        const binary = cwd.statFile(io, paths.binary, .{}) catch return;
        const pidfile = try std.fmt.allocPrint(arena, "{s}.pid", .{paths.socket});
        const marker = cwd.statFile(io, pidfile, .{}) catch return;
        if (!binary.mtime.compare(.gt, marker.mtime)) return;
        const bytes = cwd.readFileAlloc(io, pidfile, arena, .limited(64)) catch return;
        const digits = std.mem.trim(u8, bytes, " \r\n");
        const pid = std.fmt.parseInt(std.posix.pid_t, digits, 10) catch return;
        if (pid <= 1) return;
        const probe = process.capture(arena, io, .{
            .token = null,
            .argv = &.{ "ps", "-p", digits, "-o", "comm=" },
            .timeout_ms = 2_000,
            .discard_stderr = true,
        }) catch |err| switch (err) {
            error.Canceled => return err,
            else => return,
        };
        if (!probe.term.success() or !std.mem.eql(u8, std.fs.path.basename(std.mem.trim(u8, probe.stdout, " \r\n")), "pylond")) return;
        // The daemon may exit between the `ps` check and the kill, or belong to
        // another user; either way there is nothing to wait for.
        std.posix.kill(pid, .TERM) catch |err| switch (err) {
            error.ProcessNotFound, error.PermissionDenied => return,
            else => return err,
        };
        for (0..100) |_| {
            std.posix.kill(pid, @fromBackingInt(0)) catch |err| switch (err) {
                error.ProcessNotFound, error.PermissionDenied => return,
                else => return err,
            };
            try io.sleep(.fromMilliseconds(50), .awake);
        }
        // A daemon mid-turn can take longer than 5s to shut down. That must not
        // fail the command: connecting to the still-running daemon works, it just
        // keeps the old binary until the next restart.
        std.log.warn("pylond {d} is still shutting down after 5s; connecting to it as is", .{pid});
    }
};
