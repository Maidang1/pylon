const std = @import("std");
const Allocator = std.mem.Allocator;

const Output = union(enum) { text: []const u8, failure: []const u8 };

const MAX_UNTRACKED_DIFF_FILES: usize = 50;
const MAX_UNTRACKED_PREVIEW_NAMES: usize = 20;
const MAX_PATCH_BYTES: usize = 2 * 1024 * 1024;

const BoundedText = struct {
    limit: usize,
    bytes: std.ArrayList(u8) = .empty,

    fn append(self: *BoundedText, a: Allocator, chunk: []const u8) !void {
        // One byte of lookahead distinguishes an exact fit and identifies a
        // split code point even when it started in the preceding pipe read.
        const keep = @min(chunk.len, self.limit + 1 - self.bytes.items.len);
        try self.bytes.appendSlice(a, chunk[0..keep]);
    }

    fn truncated(self: BoundedText) bool {
        return self.bytes.items.len > self.limit;
    }

    fn finish(self: *BoundedText) void {
        if (!self.truncated()) return;
        var end = self.limit;
        while (end > 0 and self.bytes.items[end] & 0xc0 == 0x80) end -= 1;
        self.bytes.shrinkRetainingCapacity(end);
    }
};

const Untracked = struct {
    names: std.ArrayList(u8) = .empty,
    count: usize = 0,

    fn append(self: *Untracked, a: Allocator, chunk: []const u8) !void {
        const max_names = MAX_UNTRACKED_DIFF_FILES + MAX_UNTRACKED_PREVIEW_NAMES;
        var rest = chunk;
        while (rest.len != 0 and self.count < max_names) {
            const nul = std.mem.indexOfScalar(u8, rest, 0);
            const len = if (nul) |i| i + 1 else rest.len;
            try self.names.appendSlice(a, rest[0..len]);
            if (nul != null) self.count += 1;
            rest = rest[len..];
        }
        self.count += std.mem.countScalar(u8, rest, 0);
    }
};

/// Drain both pipes incrementally. Git uses exit 1 for a successful --no-index comparison.
fn git(a: Allocator, io: std.Io, cwd: []const u8, args: []const []const u8, no_index: bool, heading: []const u8, sink: anytype) !?Output {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ "git", "-c", "color.ui=false" });
    try argv.appendSlice(a, args);
    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);
    var buffers: std.Io.File.MultiReader.Buffer(2) = undefined;
    var pipes: std.Io.File.MultiReader = undefined;
    pipes.init(std.heap.page_allocator, io, buffers.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer pipes.deinit();
    var diagnostic: BoundedText = .{ .limit = 16 * 1024 };
    var prefix = heading;
    while (pipes.fill(8192, .none)) |_| {
        const out = pipes.reader(0);
        const chunk = out.buffered();
        if (chunk.len > 0) {
            if (prefix.len > 0) try sink.append(a, prefix);
            prefix = "";
            try sink.append(a, chunk);
            out.toss(chunk.len);
        }
        const err = pipes.reader(1);
        try diagnostic.append(a, err.buffered());
        err.toss(err.bufferedLen());
    } else |err| if (err != error.EndOfStream) return err;
    try pipes.checkAnyError();
    const term = try child.wait(io);
    if (term.success() or (no_index and term == .exited and term.exited == 1)) return null;
    diagnostic.finish();
    return .{ .failure = std.mem.trimEnd(u8, diagnostic.bytes.items, "\r\n") };
}

pub fn diff(arena: Allocator, io: std.Io, cwd: []const u8) !Output {
    const base = [_][]const u8{ "diff", "--no-ext-diff", "--no-textconv", "--relative" };
    var patch: BoundedText = .{ .limit = MAX_PATCH_BYTES };
    inline for (.{ true, false }) |cached| {
        if (!patch.truncated()) {
            const args = if (cached) base ++ .{ "--cached", "--", "." } else base ++ .{ "--", "." };
            const heading = if (cached) "Staged changes\n" else "Unstaged changes\n";
            if (try git(arena, io, cwd, &args, false, heading, &patch)) |failure| return failure;
        }
    }
    var files: Untracked = .{};
    if (try git(arena, io, cwd, &.{ "ls-files", "--others", "--exclude-standard", "-z", "--", "." }, false, "", &files)) |failure| return failure;
    if (files.count > 0) try patch.append(arena, "Untracked files\n");
    var it = std.mem.tokenizeScalar(u8, files.names.items, 0);
    var diffed: usize = 0;
    while (!patch.truncated()) {
        const file = it.next() orelse break;
        if (diffed < MAX_UNTRACKED_DIFF_FILES) {
            if (try git(arena, io, cwd, &.{ "diff", "--no-index", "--no-ext-diff", "--no-textconv", "--", "/dev/null", file }, true, "", &patch)) |failure| return failure;
            diffed += 1;
        } else {
            try patch.append(arena, try arena.print("- {s}\n", .{file}));
        }
    }
    const truncated = patch.truncated();
    patch.finish();
    const omitted = files.count - diffed;
    if (omitted > 0) {
        try patch.bytes.print(arena, "… ({d} more untracked files omitted; use /review with specific paths)\n", .{omitted});
    }
    if (truncated) try patch.bytes.appendSlice(arena, "\n[diff truncated at 2 MiB]\n");
    return .{ .text = patch.bytes.items };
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

test "patch truncation handles an exact fit and a code point spanning reads" {
    var patch: BoundedText = .{ .limit = 4 };
    defer patch.bytes.deinit(std.testing.allocator);
    try patch.append(std.testing.allocator, "a猫");
    try std.testing.expect(!patch.truncated());
    patch.finish();
    try std.testing.expectEqualStrings("a猫", patch.bytes.items);

    patch.bytes.clearRetainingCapacity();
    try patch.append(std.testing.allocator, "abc\xe7");
    try patch.append(std.testing.allocator, "\x8c\xab!");
    try std.testing.expect(patch.truncated());
    patch.finish();
    try std.testing.expectEqualStrings("abc", patch.bytes.items);
}

test "untracked paths spanning pipe reads keep only preview names and count the rest" {
    const a = std.testing.allocator;
    var files: Untracked = .{};
    defer files.names.deinit(a);
    try files.append(a, "first");
    try files.append(a, " path\x00");
    for (0..68) |_| try files.append(a, "x\x00");
    try files.append(a, "last");
    try files.append(a, " preview\x00skipped");
    try files.append(a, " name\x00another\x00");
    try std.testing.expectEqual(72, files.count);
    var names = std.mem.tokenizeScalar(u8, files.names.items, 0);
    try std.testing.expectEqualStrings("first path", names.next().?);
    for (0..68) |_| try std.testing.expectEqualStrings("x", names.next().?);
    try std.testing.expectEqualStrings("last preview", names.next().?);
    try std.testing.expect(names.next() == null);
}
