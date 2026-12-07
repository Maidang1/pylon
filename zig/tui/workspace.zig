const std = @import("std");
const Allocator = std.mem.Allocator;

const Output = union(enum) { text: []const u8, failure: []const u8 };

/// Return stderr to the UI when Git rejects a command. `--no-index` uses exit 1
/// for a successful comparison with differences.
fn git(arena: Allocator, io: std.Io, cwd: []const u8, args: []const []const u8, no_index: bool) !Output {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "git", "-c", "color.ui=false" });
    try argv.appendSlice(arena, args);
    const res = try std.process.run(arena, io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(8 * 1024 * 1024),
    });
    if (res.term.success() or (no_index and res.term == .exited and res.term.exited == 1)) return .{ .text = res.stdout };
    return .{ .failure = std.mem.trimEnd(u8, res.stderr, "\r\n") };
}

pub fn diff(arena: Allocator, io: std.Io, cwd: []const u8) !Output {
    const base = [_][]const u8{ "diff", "--no-ext-diff", "--no-textconv", "--relative" };
    var patch: std.ArrayList(u8) = .empty;
    inline for (.{ true, false }) |cached| {
        const args = if (cached) base ++ .{ "--cached", "--", "." } else base ++ .{ "--", "." };
        const result = try git(arena, io, cwd, &args, false);
        if (result == .failure) return result;
        if (result.text.len != 0) {
            try patch.appendSlice(arena, if (cached) "Staged changes\n" else "Unstaged changes\n");
            try patch.appendSlice(arena, result.text);
        }
    }
    const files = try git(arena, io, cwd, &.{ "ls-files", "--others", "--exclude-standard", "-z", "--", "." }, false);
    if (files == .failure) return files;
    if (files.text.len > 0) try patch.appendSlice(arena, "Untracked files\n");
    var it = std.mem.tokenizeScalar(u8, files.text, 0);
    while (it.next()) |file| {
        const result = try git(arena, io, cwd, &.{ "diff", "--no-index", "--no-ext-diff", "--no-textconv", "--", "/dev/null", file }, true);
        if (result == .failure) return result;
        try patch.appendSlice(arena, result.text);
    }
    return .{ .text = patch.items };
}

/// Only called after `/share gist` and delivery of the requested transcript.
pub fn publishGist(arena: Allocator, io: std.Io, id: []const u8, transcript: []const u8) ![]const u8 {
    const filename = try std.fmt.allocPrint(arena, "{s}.md", .{id});
    var child = try std.process.spawn(io, .{
        .argv = &.{ "gh", "gist", "create", "--filename", filename, "-" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);
    // gh consumes the transcript before publishing or printing the URL.
    const write = child.stdin.?.writeStreamingAll(io, transcript);
    child.stdin.?.close(io);
    child.stdin = null;
    var buffers: std.Io.File.MultiReader.Buffer(2) = undefined;
    var output: std.Io.File.MultiReader = undefined;
    output.init(arena, io, buffers.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer output.deinit();
    while (output.fill(256, .none)) |_| {} else |err| if (err != error.EndOfStream) return err;
    try output.checkAnyError();
    const term = try child.wait(io);
    const bytes = try output.toOwnedSlice(@intFromBool(!term.success()));
    if (!term.success() and bytes.len == 0) return error.GistCreationFailed;
    if (term.success()) try write;
    return std.mem.trimEnd(u8, bytes, "\r\n");
}
