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

const MAX_UNTRACKED_DIFF_FILES: usize = 50;
const MAX_PATCH_BYTES: usize = 2 * 1024 * 1024;

fn appendBounded(arena: Allocator, patch: *std.ArrayList(u8), chunk: []const u8, truncated: *bool) !void {
    if (truncated.* or chunk.len == 0) return;
    const rem = MAX_PATCH_BYTES -| patch.items.len;
    if (rem == 0) {
        truncated.* = true;
        return;
    }
    if (chunk.len > rem) {
        try patch.appendSlice(arena, chunk[0..rem]);
        truncated.* = true;
        return;
    }
    try patch.appendSlice(arena, chunk);
}

pub fn diff(arena: Allocator, io: std.Io, cwd: []const u8) !Output {
    const base = [_][]const u8{ "diff", "--no-ext-diff", "--no-textconv", "--relative" };
    var patch: std.ArrayList(u8) = .empty;
    var truncated = false;
    inline for (.{ true, false }) |cached| {
        const args = if (cached) base ++ .{ "--cached", "--", "." } else base ++ .{ "--", "." };
        const result = try git(arena, io, cwd, &args, false);
        if (result == .failure) return result;
        if (result.text.len != 0) {
            try appendBounded(arena, &patch, if (cached) "Staged changes\n" else "Unstaged changes\n", &truncated);
            try appendBounded(arena, &patch, result.text, &truncated);
        }
    }
    const files = try git(arena, io, cwd, &.{ "ls-files", "--others", "--exclude-standard", "-z", "--", "." }, false);
    if (files == .failure) return files;
    if (files.text.len > 0 and !truncated) try appendBounded(arena, &patch, "Untracked files\n", &truncated);
    var it = std.mem.tokenizeScalar(u8, files.text, 0);
    var untracked_diffed: usize = 0;
    var omitted: usize = 0;
    while (it.next()) |file| {
        if (untracked_diffed < MAX_UNTRACKED_DIFF_FILES and !truncated) {
            const result = try git(arena, io, cwd, &.{ "diff", "--no-index", "--no-ext-diff", "--no-textconv", "--", "/dev/null", file }, true);
            if (result == .failure) return result;
            try appendBounded(arena, &patch, result.text, &truncated);
            untracked_diffed += 1;
        } else {
            omitted += 1;
            if (omitted <= 20 and !truncated) {
                try appendBounded(arena, &patch, try std.fmt.allocPrint(arena, "- {s}\n", .{file}), &truncated);
            }
        }
    }
    if (omitted > 0) {
        try patch.appendSlice(arena, try std.fmt.allocPrint(arena, "… ({d} more untracked files omitted; use /review with specific paths)\n", .{omitted}));
    }
    if (truncated) {
        try patch.appendSlice(arena, "\n[diff truncated at 2 MiB]\n");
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
