//! Install in a separate CLI process so an update never tears down an active TUI.
const std = @import("std");
const Channel = @import("../../shared/update_channel.zig").Channel;
const eq = std.mem.eql;
const S = []const u8;
const trim = @import("../../../core/text.zig").trim;

pub const Job = struct {
    child: std.process.Child,
    log: S,
};

pub fn command(s: anytype, nightly: bool, args: S) !void {
    const io = s.io orelse return s.notice("No terminal connection.");
    const paths = s.paths orelse return s.notice("Missing runtime paths.");
    if (!nightly) {
        if (args.len != 0) return s.notice("Usage: /update");
        if (s.update_job != null) return s.notice("An update is already running.");
        s.panel = .update;
        return;
    }
    if (eq(u8, args, "status")) {
        const channel = Channel.read(s.allocator, io, paths.home) catch |err| return s.noticeFmt("Could not read update channel ({s}).", .{@errorName(err)});
        return s.noticeFmt("Update channel · {s}", .{@tagName(channel)});
    }
    const channel: Channel = if (args.len == 0 or eq(u8, args, "on")) .nightly else if (eq(u8, args, "off") or eq(u8, args, "stable")) .stable else return s.notice("Usage: /nightly [on|off|status]");
    channel.write(s.allocator, io, paths.home) catch |err| return s.noticeFmt("Could not save update channel ({s}).", .{@errorName(err)});
    try s.noticeFmt("Update channel · {s}. Use /update to install.", .{@tagName(channel)});
}

pub fn begin(s: anytype) !void {
    const io = s.io orelse return error.NoTerminal;
    const paths = s.paths orelse return error.MissingRuntimePaths;
    const env = paths.environ_map orelse return error.MissingEnvironment;
    const binary = env.get("PYLON_CLI_PATH") orelse return s.notice("Start the TUI with pylon-agent or run pylon-agent update from a shell.");
    var child_env = try env.clone(s.allocator);
    defer child_env.deinit();
    try child_env.put("PYLON_TUI_UPDATING", "1");
    const log = try s.allocator.print("{s}/update-{d}.log", .{ paths.home, std.Io.Clock.real.now(io).toNanoseconds() });
    errdefer s.allocator.free(log);
    const file = try std.Io.Dir.cwd().createFile(io, log, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer file.close(io);
    const child = try std.process.spawn(io, .{
        .argv = &.{ binary, "update" },
        .cwd = .{ .path = paths.workspace },
        .environ_map = &child_env,
        .stdin = .ignore,
        .stdout = .{ .file = file },
        .stderr = .{ .file = file },
    });
    s.update_job = .{ .child = child, .log = log };
    try s.notice("Installing Pylon in the background. You can continue working.");
}

pub fn poll(s: anytype) !bool {
    const job = &(s.update_job orelse return false);
    var child = job.child;
    const term = @import("../../../core/process.zig").tryReapExited(&child) orelse return false;
    const log = job.log;
    s.update_job = null;
    defer s.allocator.free(log);
    if (term.success()) {
        std.Io.Dir.cwd().deleteFile(s.io.?, log) catch {};
        try s.notice("Update installed. Restart Pylon to use the new build.");
    } else {
        const output = std.Io.Dir.cwd().readFileAlloc(s.io.?, log, s.allocator, .limited(256 * 1024)) catch "";
        defer if (output.len > 0) s.allocator.free(output);
        try s.noticeFmt("Update failed. See {s}\n{s}", .{ log, trim(output) });
    }
    return true;
}
