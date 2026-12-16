//! Temporary daemon shared by session-oriented protocol adapters.
const std = @import("std");
const core = @import("client.zig");

pub const Options = struct {
    /// Expose the temporary socket to the child/client environment.
    set_sock_env: bool = true,
    /// Mark the Context as talking to a temporary daemon.
    private_daemon: bool = true,
    /// Export PYLON_PRIVATE_DAEMON=1 (the TUI launcher's private instance).
    private_env_marker: bool = false,
    /// Do not pass per-invocation launch flags to the daemon.
    strip_launch_options: bool = false,
};

pub const Instance = struct {
    child: std.process.Child,
    dir: []const u8,

    pub fn start(local: *core.Context) !Instance {
        return startWith(local, .{});
    }

    pub fn startWith(local: *core.Context, opts: Options) !Instance {
        const dir = try local.allocator.print("/tmp/pylon-{s}", .{try core.uuid(local)});
        try std.Io.Dir.cwd().createDir(local.io, dir, .fromMode(0o700));
        errdefer std.Io.Dir.cwd().deleteTree(local.io, dir) catch |err| std.log.warn("temporary state: {s}", .{@errorName(err)});
        local.private_daemon = opts.private_daemon;
        local.paths.socket = try local.allocator.print("{s}/d.sock", .{dir});
        if (opts.set_sock_env) try local.env.put("PYLON_SOCK", local.paths.socket);
        if (opts.private_env_marker) try local.env.put("PYLON_PRIVATE_DAEMON", "1");
        var spawned_env: ?std.process.Environ.Map = null;
        defer if (spawned_env) |*e| e.deinit();
        var env_map: *const std.process.Environ.Map = local.env;
        if (opts.strip_launch_options) {
            spawned_env = try local.env.clone(local.allocator);
            _ = spawned_env.?.swapRemove("PYLON_LAUNCH_OPTIONS");
            env_map = &spawned_env.?;
        }
        const child = try std.process.spawn(local.io, .{
            .argv = &.{ local.paths.binary, "--home", local.paths.home, "--workspace", local.paths.workspace, "--python-script", local.paths.python, "--temporary-state", dir, "--socket", local.paths.socket },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .environ_map = env_map,
            .pgid = 0,
        });
        return .{ .child = child, .dir = dir };
    }

    pub fn stop(self: *Instance, io: std.Io) void {
        std.posix.kill(self.child.id.?, .TERM) catch {};
        _ = self.child.wait(io) catch {};
        std.Io.Dir.cwd().deleteTree(io, self.dir) catch |err| std.log.warn("temporary state: {s}", .{@errorName(err)});
    }
};

pub fn run(ctx: *core.Context, comptime serve: anytype, args: anytype) !u8 {
    var local = ctx.*;
    var instance = try Instance.start(&local);
    defer instance.stop(ctx.io);
    return @call(.auto, serve, .{&local} ++ args);
}
