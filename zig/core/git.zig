const std = @import("std");
const process = @import("process.zig");
const ReviewRequest = @import("protocol/review.zig").Request;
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
fn git(a: Allocator, io: std.Io, cwd: []const u8, token: ?*process.CancelToken, args: []const []const u8, no_index: bool, heading: []const u8, sink: anytype) !?Output {
    var argv: std.ArrayList([]const u8) = .empty;
    // Read-only queries must not run the repository's configured fsmonitor
    // command (a workspace-controlled script) with daemon privileges.
    try argv.appendSlice(a, &.{ "git", "-c", "color.ui=false", "-c", "core.fsmonitor=false" });
    try argv.appendSlice(a, args);
    const Stream = struct {
        allocator: Allocator,
        destination: @TypeOf(sink),
        prefix: []const u8,

        fn write(ctx: *anyopaque, chunk: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.prefix.len != 0) try self.destination.append(self.allocator, self.prefix);
            self.prefix = "";
            try self.destination.append(self.allocator, chunk);
        }
    };
    var stream = Stream{ .allocator = a, .destination = sink, .prefix = heading };
    var result = try process.run(std.heap.page_allocator, io, .{
        .timeout_ms = 120_000,
        .argv = argv.items,
        .cwd = cwd,
        .token = token,
        .max_output = 16 * 1024,
        .stdout_sink = .{ .ctx = &stream, .write = Stream.write },
    });
    defer result.deinit(std.heap.page_allocator);
    if (result.cancelled) return error.Cancelled;
    if (result.timed_out) return error.TimedOut;
    if (result.exit_code == 0 or (no_index and result.exit_code == 1)) return null;
    return .{ .failure = try a.dupe(u8, std.mem.trimEnd(u8, result.stderr, "\r\n")) };
}

pub const Review = struct {
    request: ReviewRequest,
    evidence_rev: ?[]const u8 = null,

    pub fn patch(self: *Review, a: Allocator, io: std.Io, cwd: []const u8, token: ?*process.CancelToken) !Output {
        if (self.request.target == .uncommitted) return diff(a, io, cwd, token);
        var rev: BoundedText = .{ .limit = 128 };
        const spec = try a.print("{s}^{{commit}}", .{self.request.revision});
        if (try git(a, io, cwd, token, &.{ "rev-parse", "--verify", "--end-of-options", spec }, false, "", &rev)) |failure| return failure;
        const sha = std.mem.trim(u8, rev.bytes.items, " \r\n");
        self.evidence_rev = if (self.request.target == .base) blk: {
            var head: BoundedText = .{ .limit = 128 };
            if (try git(a, io, cwd, token, &.{ "rev-parse", "--verify", "HEAD" }, false, "", &head)) |failure| return failure;
            break :blk std.mem.trim(u8, head.bytes.items, " \r\n");
        } else sha;
        var out: BoundedText = .{ .limit = MAX_PATCH_BYTES };
        const args: []const []const u8 = switch (self.request.target) {
            .base => &.{ "diff", "--no-ext-diff", "--no-textconv", try a.print("{s}...{s}", .{ sha, self.evidence_rev.? }), "--", "." },
            .commit => &.{ "show", "--format=", "--diff-merges=first-parent", "--no-ext-diff", "--no-textconv", sha, "--", "." },
            else => unreachable,
        };
        if (try git(a, io, cwd, token, args, false, "", &out)) |failure| return failure;
        if (out.truncated()) {
            out.finish();
            try out.bytes.appendSlice(a, "\n[diff truncated at 2 MiB]\n");
        }
        return .{ .text = out.bytes.items };
    }
};

fn validHash(rev: []const u8) bool {
    for (rev) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

pub fn reviewEvidence(a: Allocator, io: std.Io, cwd: []const u8, token: ?*process.CancelToken, revision: ?[]const u8, query: []const u8) ![]const u8 {
    if (query.len == 0) return "Provide a nonempty literal string.";
    var out: BoundedText = .{ .limit = 24 * 1024 };
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(a, &.{ "grep", "-I", "-n", "-F", "-C", "3" });
    if (revision == null) try args.append(a, "--untracked");
    try args.appendSlice(a, &.{ "-e", query });
    if (revision) |rev| {
        if ((rev.len != 40 and rev.len != 64) or !validHash(rev)) return error.InvalidRevision;
        try args.append(a, rev);
    }
    try args.appendSlice(a, &.{ "--", "." });
    if (try git(a, io, cwd, token, args.items, true, "", &out)) |result| return result.failure;
    const more = out.truncated();
    out.finish();
    if (more) try out.bytes.appendSlice(a, "\n[Results truncated; narrow the search.]");
    return if (out.bytes.items.len == 0) "No matching lines." else out.bytes.items;
}

pub fn diff(arena: Allocator, io: std.Io, cwd: []const u8, token: ?*process.CancelToken) !Output {
    const base = [_][]const u8{ "diff", "--no-ext-diff", "--no-textconv", "--relative" };
    var patch: BoundedText = .{ .limit = MAX_PATCH_BYTES };
    inline for (.{ true, false }) |cached| {
        if (!patch.truncated()) {
            const args = if (cached) base ++ .{ "--cached", "--", "." } else base ++ .{ "--", "." };
            const heading = if (cached) "Staged changes\n" else "Unstaged changes\n";
            if (try git(arena, io, cwd, token, &args, false, heading, &patch)) |failure| return failure;
        }
    }
    var files: Untracked = .{};
    if (try git(arena, io, cwd, token, &.{ "ls-files", "--others", "--exclude-standard", "-z", "--", "." }, false, "", &files)) |failure| return failure;
    if (files.count > 0) try patch.append(arena, "Untracked files\n");
    var it = std.mem.tokenizeScalar(u8, files.names.items, 0);
    var diffed: usize = 0;
    while (!patch.truncated()) {
        const file = it.next() orelse break;
        if (diffed < MAX_UNTRACKED_DIFF_FILES) {
            if (try git(arena, io, cwd, token, &.{ "diff", "--no-index", "--no-ext-diff", "--no-textconv", "--", "/dev/null", file }, true, "", &patch)) |failure| return failure;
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
