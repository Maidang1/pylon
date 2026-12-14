//! Temporary daemon shared by session-oriented protocol adapters.
const std = @import("std");
const core = @import("client.zig");

pub const Instance = struct {
    child: std.process.Child,
    dir: []const u8,

    pub fn start(local: *core.Context) !Instance {
        const dir = try local.allocator.print("/tmp/pylon-{s}", .{try core.uuid(local)});
        try std.Io.Dir.cwd().createDir(local.io, dir, .fromMode(0o700));
        errdefer std.Io.Dir.cwd().deleteTree(local.io, dir) catch |err| std.log.warn("temporary state: {s}", .{@errorName(err)});
        local.private_daemon = true;
        local.paths.socket = try local.allocator.print("{s}/d.sock", .{dir});
        try local.env.put("PYLON_SOCK", local.paths.socket);
        const child = try std.process.spawn(local.io, .{
            .argv = &.{ local.paths.binary, "--home", local.paths.home, "--workspace", local.paths.workspace, "--python-script", local.paths.python, "--temporary-state", dir, "--socket", local.paths.socket },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .environ_map = local.env,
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
