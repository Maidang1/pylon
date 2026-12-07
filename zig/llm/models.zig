const std = @import("std");
const llm = @import("responses.zig");

pub const Endpoint = struct {
    provider: llm.Provider,
    base_url: []const u8,
    api_key: []const u8,

    pub fn select(config: llm.Config, draft_url: ?[]const u8, draft_key: ?[]const u8) Endpoint {
        const base = std.mem.trimEnd(u8, draft_url orelse config.base_url, "/");
        const same = std.mem.eql(u8, base, std.mem.trimEnd(u8, config.base_url, "/"));
        const key = draft_key orelse "";
        return .{ .provider = config.provider, .base_url = base, .api_key = if (key.len != 0) key else if (same) config.api_key else "" };
    }
};

pub const LevelsByModel = std.json.ArrayHashMap([]const []const u8);

pub const Catalog = struct {
    ids: []const []const u8,
    levels: LevelsByModel,
};

/// The caller owns the arena for the duration of the lookup and reply.
pub fn list(arena: std.mem.Allocator, io: std.Io, endpoint: Endpoint) !Catalog {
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
    if (endpoint.provider == .anthropic) {
        try child.stdin.?.writeStreamingAll(io, "anthropic-version: " ++ llm.anthropic_version ++ "\n");
    }
    if (endpoint.api_key.len != 0) {
        const prefix: []const u8 = if (endpoint.provider == .anthropic) "x-api-key: " else "Authorization: Bearer ";
        const header = try std.fmt.allocPrint(arena, "{s}{s}\n", .{ prefix, endpoint.api_key });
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

fn parseModels(arena: std.mem.Allocator, body: []const u8) !Catalog {
    const Entry = struct {
        id: []const u8,
        reasoning: std.json.Value = .null,
        reasoning_levels: ?[]const []const u8 = null,
        supported_reasoning_levels: ?[]const struct { effort: []const u8 } = null,

        fn levels(self: @This(), allocator: std.mem.Allocator) !?[]const []const u8 {
            if (self.reasoning == .bool and !self.reasoning.bool) return &.{};
            if (self.reasoning_levels) |names| return names;
            const supported = self.supported_reasoning_levels orelse return null;
            const names = try allocator.alloc([]const u8, supported.len);
            for (supported, names) |level, *name| name.* = level.effort;
            return names;
        }
    };
    const Response = struct { data: []const Entry };
    const response = std.json.parseFromSliceLeaky(Response, arena, body, .{ .ignore_unknown_fields = true }) catch return error.InvalidResponse;
    const ids = try arena.alloc([]const u8, response.data.len);
    var levels: LevelsByModel = .{};
    for (response.data, ids) |entry, *id| {
        id.* = entry.id;
        if (try entry.levels(arena)) |names| try levels.map.put(arena, entry.id, names);
    }
    return .{ .ids = ids, .levels = levels };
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
    const cfg: llm.Config = .{ .base_url = "https://example.com/v1/", .api_key = "saved", .model = "model" };
    try std.testing.expectEqualStrings("saved", Endpoint.select(cfg, "https://example.com/v1", null).api_key);
    try std.testing.expectEqualStrings("", Endpoint.select(cfg, "https://example.com/v2", "").api_key);
    try std.testing.expectEqualStrings("draft", Endpoint.select(cfg, "https://example.org", "draft").api_key);
}

test "parse OpenAI model IDs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const catalog = try parseModels(arena.allocator(), "{\"data\":[{\"id\":\"model-1\",\"object\":\"model\"}]}");
    try std.testing.expectEqual(@as(usize, 1), catalog.ids.len);
    try std.testing.expectEqualStrings("model-1", catalog.ids[0]);
    try std.testing.expectError(error.InvalidResponse, parseModels(arena.allocator(), "{}"));
}
