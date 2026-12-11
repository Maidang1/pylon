//! Executes a gate configured on the client command channel, in the same workspace
//! and permission profile as the goal. Model output is never used to construct argv.
const std = @import("std");
const sandbox = @import("../policy/sandbox/sandbox.zig");
const shell = @import("../../core/process.zig");
const Session = @import("../session/session.zig").Session;

pub const Result = struct {
    status: enum { passed, failed, timed_out, cancelled, @"error" },
    exit_code: ?i64 = null,
    cwd: []const u8,
    sandbox: []const u8,
    duration_ms: i64 = 0,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    truncated: bool = false,
};

pub fn execute(s: *Session, arena: std.mem.Allocator, command: []const u8, timeout_ms: u64) !Result {
    const mode = s.policy().getMode();
    const profile = sandbox.Profile.forMode(mode);
    var result: Result = .{ .status = .@"error", .cwd = s.workspace.path, .sandbox = profile.toString() };
    const inner: []const []const u8 = &.{ "/bin/sh", "-c", command };
    const argv = if (profile == .none) inner else blk: {
        if (s.rt.sandbox == .unavailable) {
            result.sandbox = "unavailable";
            result.stderr = "The workspace sandbox required by this permission mode is unavailable";
            return result;
        }
        break :blk try sandbox.wrap(arena, s.rt.io, s.rt.sandbox, .{ .profile = profile, .workspace = s.workspace.path }, inner);
    };
    if (s.isCancelled()) {
        result.status = .cancelled;
        return result;
    }
    s.executed_code = true;
    const start = std.Io.Clock.awake.now(s.rt.io);
    var r = shell.run(s.allocator, s.rt.io, .{
        .argv = argv,
        .cwd = s.workspace.path,
        .token = &s.turn.shell_cancel,
        .timeout_ms = timeout_ms,
        .max_output = 4096,
    }) catch |err| {
        result.stderr = @errorName(err);
        return result;
    };
    defer r.deinit(s.allocator);
    result.duration_ms = start.durationTo(std.Io.Clock.awake.now(s.rt.io)).toMilliseconds();
    result.exit_code = r.exit_code;
    result.status = if (r.timed_out) .timed_out else if (s.isCancelled() or r.cancelled) .cancelled else if (r.exit_code == 0) .passed else .failed;
    result.truncated = r.truncated;
    result.stdout = try outputText(arena, r.stdout);
    result.stderr = try outputText(arena, r.stderr);
    return result;
}

fn outputText(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return a.dupe(u8, bytes);
    // A bounded capture can also end inside a multibyte character.
    for (1..@min(bytes.len + 1, 4)) |tail| {
        const prefix = bytes[0 .. bytes.len - tail];
        if (std.unicode.utf8ValidateSlice(prefix)) return std.mem.concat(a, u8, &.{ prefix, "�" });
    }
    return "[non-UTF-8 output omitted]";
}
