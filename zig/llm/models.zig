const std = @import("std");

pub const Endpoint = struct {
    base_url: []const u8,
    api_key: []const u8,

    pub fn select(saved_url: []const u8, saved_key: []const u8, draft_url: ?[]const u8, draft_key: ?[]const u8) Endpoint {
        const base = std.mem.trimEnd(u8, draft_url orelse saved_url, "/");
        const same = std.mem.eql(u8, base, std.mem.trimEnd(u8, saved_url, "/"));
        const key = draft_key orelse "";
        return .{ .base_url = base, .api_key = if (key.len != 0) key else if (same) saved_key else "" };
    }
};

/// The caller owns the arena for the duration of the lookup and reply.
pub fn list(arena: std.mem.Allocator, io: std.Io, endpoint: Endpoint) ![]const []const u8 {
    const uri = std.Uri.parse(endpoint.base_url) catch return error.InvalidUrl;
    if ((!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) or
        uri.host == null or uri.user != null or uri.password != null or uri.fragment != null or uri.query != null or
        std.mem.indexOfScalar(u8, endpoint.base_url, 0) != null) return error.InvalidUrl;
    for (endpoint.api_key) |c| if (c < 0x20 or c == 0x7f) return error.InvalidKey;
    const url = try std.fmt.allocPrint(arena, "{s}/models", .{endpoint.base_url});
    // Disable curlrc and redirects. Read headers from stdin to keep the key out of argv.
    var child = try std.process.spawn(io, .{
        .argv = &.{ "curl", "--disable", "--globoff", "--proto", "=http,https", "--max-time", "10", "--silent", "--header", "@-", "--write-out", "%{http_code}", "--url", url },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);
    if (endpoint.api_key.len != 0) {
        const header = try std.fmt.allocPrint(arena, "Authorization: Bearer {s}\n", .{endpoint.api_key});
        try child.stdin.?.writeStreamingAll(io, header);
    }
    child.stdin.?.close(io);
    child.stdin = null;

    var buffer: [8192]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buffer);
    const output = try reader.interface.allocRemaining(arena, .limited(4 * 1024 * 1024));
    const term = try child.wait(io);
    if (term != .exited) return error.NetworkFailure;
    if (term.exited == 28) return error.Timeout;
    if (term.exited != 0 or output.len < 3) return error.NetworkFailure;
    const status = output[output.len - 3 ..];
    if (status[0] != '2') return error.HttpFailure;
    return parseModels(arena, output[0 .. output.len - 3]);
}

fn parseModels(arena: std.mem.Allocator, body: []const u8) ![]const []const u8 {
    const Response = struct { data: []const struct { id: []const u8 } };
    const response = std.json.parseFromSliceLeaky(Response, arena, body, .{ .ignore_unknown_fields = true }) catch return error.InvalidResponse;
    const ids = try arena.alloc([]const u8, response.data.len);
    for (response.data, ids) |entry, *id| id.* = entry.id;
    return ids;
}

pub fn message(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidUrl => "Invalid model provider base URL.",
        error.InvalidKey => "Invalid API key.",
        error.FileNotFound => "Model lookup requires curl.",
        error.Timeout => "Model lookup timed out.",
        error.HttpFailure => "Model provider returned an unsuccessful HTTP status.",
        error.InvalidResponse => "Model provider returned an invalid model list.",
        error.StreamTooLong => "Model list exceeds the size limit.",
        else => "Could not fetch models.",
    };
}

test "saved credential is scoped to the normalized provider base URL" {
    const url = "https://example.com/v1/";
    try std.testing.expectEqualStrings("saved", Endpoint.select(url, "saved", "https://example.com/v1", null).api_key);
    try std.testing.expectEqualStrings("", Endpoint.select(url, "saved", "https://example.com/v2", "").api_key);
    try std.testing.expectEqualStrings("draft", Endpoint.select(url, "saved", "https://example.org", "draft").api_key);
}

test "parse OpenAI model IDs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ids = try parseModels(arena.allocator(), "{\"data\":[{\"id\":\"model-1\",\"object\":\"model\"}]}");
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    try std.testing.expectEqualStrings("model-1", ids[0]);
    try std.testing.expectError(error.InvalidResponse, parseModels(arena.allocator(), "{}"));
}
