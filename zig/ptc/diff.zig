const std = @import("std");

const Allocator = std.mem.Allocator;

const CONTEXT = 3;

fn splitLines(allocator: Allocator, text: []const u8) !std.ArrayList([]const u8) {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer lines.deinit(allocator);
    if (text.len == 0) return lines;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try lines.append(allocator, l);
    // "a\nb\n" splits into ["a","b",""]; the trailing empty piece is not a line.
    if (text[text.len - 1] == '\n') _ = lines.pop();
    return lines;
}

/// Builds a unified diff (single hunk around the changed region, with
/// CONTEXT lines on each side) between two full file contents.
pub fn unifiedDiff(allocator: Allocator, path: []const u8, old_text: []const u8, new_text: []const u8) ![]u8 {
    var old_lines = try splitLines(allocator, old_text);
    defer old_lines.deinit(allocator);
    var new_lines = try splitLines(allocator, new_text);
    defer new_lines.deinit(allocator);
    const a = old_lines.items;
    const b = new_lines.items;

    var prefix: usize = 0;
    while (prefix < a.len and prefix < b.len and std.mem.eql(u8, a[prefix], b[prefix])) prefix += 1;
    var suffix: usize = 0;
    while (suffix < a.len - prefix and suffix < b.len - prefix and
        std.mem.eql(u8, a[a.len - 1 - suffix], b[b.len - 1 - suffix])) suffix += 1;

    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.print("--- a/{s}\n+++ b/{s}\n", .{ path, path });
    if (prefix == a.len and prefix == b.len) return aw.toOwnedSlice();

    const ctx_start = prefix -| CONTEXT;
    const old_end = a.len - suffix;
    const new_end = b.len - suffix;
    const ctx_after = @min(CONTEXT, suffix);
    const old_count = old_end - ctx_start + ctx_after;
    const new_count = new_end - ctx_start + ctx_after;
    // Unified diff numbers an empty range by the line before it.
    const old_start = if (old_count == 0) ctx_start else ctx_start + 1;
    const new_start = if (new_count == 0) ctx_start else ctx_start + 1;
    try w.print("@@ -{d},{d} +{d},{d} @@\n", .{ old_start, old_count, new_start, new_count });

    for (a[ctx_start..prefix]) |l| try w.print(" {s}\n", .{l});
    for (a[prefix..old_end]) |l| try w.print("-{s}\n", .{l});
    for (b[prefix..new_end]) |l| try w.print("+{s}\n", .{l});
    for (a[old_end .. old_end + ctx_after]) |l| try w.print(" {s}\n", .{l});
    return aw.toOwnedSlice();
}

test "unifiedDiff emits real hunk header with context" {
    const alloc = std.testing.allocator;
    const old = "l1\nl2\nl3\nl4\nhello world\nl6\nl7\n";
    const new = "l1\nl2\nl3\nl4\nhello pylon\nl6\nl7\n";
    const d = try unifiedDiff(alloc, "f.txt", old, new);
    defer alloc.free(d);
    try std.testing.expectEqualStrings(
        "--- a/f.txt\n+++ b/f.txt\n@@ -2,6 +2,6 @@\n l2\n l3\n l4\n-hello world\n+hello pylon\n l6\n l7\n",
        d,
    );
}

test "unifiedDiff handles new file" {
    const alloc = std.testing.allocator;
    const d = try unifiedDiff(alloc, "n.txt", "", "a\nb\n");
    defer alloc.free(d);
    try std.testing.expectEqualStrings("--- a/n.txt\n+++ b/n.txt\n@@ -0,0 +1,2 @@\n+a\n+b\n", d);
}
