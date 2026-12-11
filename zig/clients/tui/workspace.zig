const std = @import("std");
const process = @import("../../core/process.zig");
const Allocator = std.mem.Allocator;

/// Only called after `/share gist` and delivery of the requested transcript.
pub fn publishGist(arena: Allocator, io: std.Io, id: []const u8, transcript: []const u8) ![]const u8 {
    const filename = try std.fmt.allocPrint(arena, "{s}.md", .{id});
    const result = try process.capture(arena, io, .{
        .token = null,
        .argv = &.{ "gh", "gist", "create", "--filename", filename, "-" },
        .stdin_data = transcript,
        .timeout_ms = 60_000,
    });
    const bytes = if (result.term.success()) result.stdout else result.stderr;
    if (!result.term.success() and bytes.len == 0) return error.GistCreationFailed;
    return std.mem.trimEnd(u8, bytes, "\r\n");
}
