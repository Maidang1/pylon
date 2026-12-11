//! Open or create a named worktree under the local Pylon home.
const std = @import("std");
const process = @import("process.zig");
pub const Operation = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: []const u8,
    home: []const u8,
    diagnostic: *[]const u8,

    fn fail(self: *const Operation, message: []const u8) error{WorktreeFailed} {
        self.diagnostic.* = message;
        return error.WorktreeFailed;
    }
};

pub fn open(ctx: *const Operation, name: []const u8) ![]const u8 {
    const rule_msg = "Worktree name must start with a letter or digit and use only letters, digits, '-' or '_'.";
    if (name.len == 0 or !std.ascii.isAlphanumeric(name[0])) return ctx.fail(rule_msg);
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return ctx.fail(rule_msg);
    const common = try git(ctx, &.{ "git", "rev-parse", "--path-format=absolute", "--git-common-dir" });
    const canonical = try std.Io.Dir.cwd().realPathFileAlloc(ctx.io, std.mem.trimEnd(u8, common, "\r\n"), ctx.allocator);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(canonical, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);
    const parent = try std.fs.path.join(ctx.allocator, &.{ ctx.home, "worktrees", hex[0..16] });
    try std.Io.Dir.cwd().createDirPath(ctx.io, parent);
    const target = try std.fs.path.join(ctx.allocator, &.{ try std.Io.Dir.cwd().realPathFileAlloc(ctx.io, parent, ctx.allocator), name });
    const listing = try git(ctx, &.{ "git", "worktree", "list", "--porcelain", "-z" });
    var rows = std.mem.splitScalar(u8, listing, 0);
    const match = try std.fmt.allocPrint(ctx.allocator, "worktree {s}", .{target});
    while (rows.next()) |row| if (std.mem.eql(u8, row, match)) return target;
    _ = try git(ctx, &.{ "git", "worktree", "add", "-b", try std.fmt.allocPrint(ctx.allocator, "pylon/{s}", .{name}), target, "HEAD" });
    return target;
}
fn git(ctx: *const Operation, argv: []const []const u8) ![]const u8 {
    const result = try process.run(ctx.allocator, ctx.io, .{ .argv = argv, .cwd = ctx.workspace, .environ_map = ctx.env, .token = null, .timeout_ms = 120_000, .max_output = 16 * 1024 * 1024 });
    if (result.timed_out) return ctx.fail("Git worktree command timed out");
    if (result.exit_code != 0) return ctx.fail(result.stderr);
    return result.stdout;
}
