//! Only suppress a repeated failure when Git can prove that the workspace
//! is unchanged. A missing HEAD, failed probe or incomplete capture reruns it.
const std = @import("std");
const proc = @import("../../core/process.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
pub const Digest = [Sha256.digest_length]u8;

const prefix = [_][]const u8{ "git", "-c", "core.fsmonitor=false", "-c", "diff.autoRefreshIndex=false", "--no-optional-locks" };
const status_args = prefix ++ [_][]const u8{ "status", "--porcelain=v1", "-z", "-uall", "--no-renames", "--ignore-submodules=none", "--", "." };
const diff_args = prefix ++ [_][]const u8{ "diff", "--no-ext-diff", "--no-textconv", "--submodule=short", "--binary", "HEAD", "--ignore-submodules=none", "--", "." };
const head_args = prefix ++ [_][]const u8{ "rev-parse", "--verify", "HEAD" };

pub fn capture(s: anytype) ?Digest {
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const supplied = s.rt.environ_map orelse return null;
    var env = supplied.clone(a) catch return null;
    env.put("GIT_ALLOW_PROTOCOL", "") catch return null;
    env.put("GIT_NO_LAZY_FETCH", "1") catch return null;
    var hash = Sha256.init(.{});
    // The base revision is part of the digest: committing a fix produces a
    // clean tree, which must still count as a change.
    const head = proc.capture(a, s.rt.io, .{
        .argv = &head_args,
        .cwd = s.workspace.path,
        .timeout_ms = 10_000,
        .token = &s.turn.shell_cancel,
        .environ_map = &env,
        .max_output = 4096,
    }) catch return null;
    if (head.term != .exited or head.term.exited != 0) return null;
    hash.update(head.stdout);
    for ([_][]const []const u8{ &status_args, &diff_args }, 0..) |argv, index| {
        const result = proc.capture(a, s.rt.io, .{
            .argv = argv,
            .cwd = s.workspace.path,
            .timeout_ms = 10_000,
            .token = &s.turn.shell_cancel,
            .environ_map = &env,
            .max_output = 1024 * 1024,
        }) catch return null;
        if (result.term != .exited or result.term.exited != 0) return null;
        hash.update(result.stdout);
        if (index == 0) hashUntracked(s.allocator, s.rt.io, s.workspace.path, result.stdout, &hash) catch return null;
    }
    return hash.finalResult();
}

fn hashUntracked(a: std.mem.Allocator, io: std.Io, workspace: []const u8, status: []const u8, hash: *Sha256) !void {
    const cwd = std.Io.Dir.cwd();
    var records = std.mem.tokenizeScalar(u8, status, 0);
    while (records.next()) |row| {
        if (!std.mem.startsWith(u8, row, "?? ")) continue;
        const path = try std.fs.path.join(a, &.{ workspace, row[3..] });
        defer a.free(path);
        const info = try cwd.statFile(io, path, .{ .follow_symlinks = false });
        switch (info.kind) {
            .file => {
                const bytes = try cwd.readFileAlloc(io, path, a, .limited(16 * 1024 * 1024));
                defer a.free(bytes);
                hash.update(bytes);
            },
            .sym_link => {
                var buffer: [std.fs.max_path_bytes]u8 = undefined;
                const n = try cwd.readLink(io, path, &buffer);
                hash.update(buffer[0..n]);
            },
            else => return error.UnsupportedFileType,
        }
        hash.update(&.{0});
    }
}
