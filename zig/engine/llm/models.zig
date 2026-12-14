const std = @import("std");
const process = @import("../../core/process.zig");
const cloud = @import("../../core/provider_transport.zig");
const aws = @import("bedrock_auth.zig");
const llm = @import("responses.zig");

pub const Endpoint = struct {
    provider: llm.Provider,
    bedrock_env: ?*const std.process.Environ.Map = null,
    oauth: bool = false,
    base_url: []const u8,
    api_key: []const u8,

    pub fn select(config: llm.Config, draft_url: ?[]const u8, draft_key: ?[]const u8) Endpoint {
        const base = std.mem.trimEnd(u8, draft_url orelse config.base_url, "/");
        const same = std.mem.eql(u8, base, std.mem.trimEnd(u8, config.base_url, "/"));
        const key = draft_key orelse "";
        return .{
            .provider = config.provider,
            .base_url = base,
            .api_key = if (key.len != 0) key else if (same) config.api_key else "",
            .oauth = same and key.len == 0 and config.oauth,
            .bedrock_env = if (same and config.provider == .bedrock) config.bedrock_env else null,
        };
    }
};

pub const LevelsByModel = std.json.ArrayHashMap([]const []const u8);

pub const Catalog = struct {
    ids: []const []const u8,
    levels: LevelsByModel,
};

/// The caller owns the arena for the duration of the lookup and reply.
pub fn list(arena: std.mem.Allocator, io: std.Io, endpoint: Endpoint) !Catalog {
    if (endpoint.base_url.len == 0) return error.InvalidUrl;
    for (endpoint.base_url) |c| if (c <= 0x20 or c >= 0x7f or c == '"' or c == '\\') return error.InvalidUrl;
    const uri = std.Uri.parse(endpoint.base_url) catch return error.InvalidUrl;
    const azure = endpoint.provider == .responses and cloud.isAzure(endpoint.base_url);
    if ((!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) or
        uri.host == null or uri.user != null or uri.password != null or uri.fragment != null or
        (uri.query != null and (!azure or cloud.azureVersion(endpoint.base_url) == null)) or
        std.mem.indexOfScalar(u8, endpoint.base_url, 0) != null) return error.InvalidUrl;
    for (endpoint.api_key) |c| if (c < 0x20 or c == 0x7f) return error.InvalidKey;
    const url = if (endpoint.provider == .bedrock)
        try aws.catalogUrl(arena, endpoint.base_url)
    else if (azure)
        try cloud.azureUrl(arena, endpoint.base_url, "models")
    else if (endpoint.provider == .google)
        try cloud.googleUrl(arena, endpoint.base_url, null)
    else
        try std.fmt.allocPrint(arena, "{s}/models", .{endpoint.base_url});
    // Disable curlrc and redirects. Read headers from stdin to keep the key out of argv.
    var headers: std.Io.Writer.Allocating = .init(arena);
    defer headers.deinit();
    if (endpoint.provider == .bedrock) {
        if (endpoint.api_key.len == 0) {
            const creds = try aws.Credentials.forCatalog(arena, endpoint.bedrock_env, endpoint.base_url) orelse return error.MissingBedrockCredentials;
            const target = std.Uri.parse(url) catch return error.InvalidUrl;
            const signed = try aws.signList(arena, io, creds, target);
            // Match the signed authority even when curl would omit an explicit default port.
            try headers.writer.print("Host: {f}\nAuthorization: {s}\n", .{ target.fmt(.{ .authority = true }), signed.authorization });
            for (signed.headers) |h| try headers.writer.print("{s}: {s}\n", .{ h.name, h.value });
        } else try headers.writer.writeAll("Accept: application/json\n");
    }
    if (endpoint.provider == .anthropic) {
        try headers.writer.writeAll("anthropic-version: " ++ llm.anthropic_version ++ "\n");
    }
    if (endpoint.api_key.len != 0) {
        const prefix: []const u8 = if (endpoint.oauth) "Authorization: Bearer " else if (azure) "api-key: " else switch (endpoint.provider) {
            .anthropic => "x-api-key: ",
            .google => "x-goog-api-key: ",
            else => "Authorization: Bearer ",
        };
        try headers.writer.print("{s}{s}\n", .{ prefix, endpoint.api_key });
    }
    const result = try process.capture(arena, io, .{
        .token = null,
        .argv = &.{ "curl", "--disable", "--globoff", "--proto", "=http,https", "--max-time", "10", "--silent", "--header", "@-", "--write-out", "%{http_code}", "--url", url },
        .stdin_data = headers.written(),
        .timeout_ms = 10_000,
        .max_output = 4 * 1024 * 1024,
        .discard_stderr = true,
    });
    const term = result.term;
    const output = result.stdout;
    if (term != .exited) return error.NetworkFailure;
    if (term.exited == 28) return error.Timeout;
    if (term.exited != 0 or output.len < 3) return error.NetworkFailure;
    const status = output[output.len - 3 ..];
    if (endpoint.provider == .bedrock and std.mem.eql(u8, status, "403")) return error.BedrockCatalogDenied;
    if (status[0] != '2') return error.HttpFailure;
    const body = output[0 .. output.len - 3];
    if (endpoint.provider == .bedrock) return parseBedrock(arena, body);
    return if (endpoint.provider == .google) parseGoogle(arena, body) else parseModels(arena, body);
}

fn parseBedrock(a: std.mem.Allocator, body: []const u8) !Catalog {
    const Summary = struct {
        modelId: []const u8,
        inputModalities: ?[]const []const u8 = null,
        outputModalities: ?[]const []const u8 = null,
        responseStreamingSupported: ?bool = null,

        fn supportsText(modalities: ?[]const []const u8) bool {
            for (modalities orelse return true) |item| {
                if (std.mem.eql(u8, item, "TEXT")) return true;
            }
            return false;
        }
    };
    const Response = struct { modelSummaries: []const Summary };
    const response = std.json.parseFromSliceLeaky(Response, a, body, .{ .ignore_unknown_fields = true }) catch return error.InvalidResponse;
    var ids: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (response.modelSummaries) |m| {
        if (m.modelId.len == 0 or m.responseStreamingSupported == false) continue;
        if (!Summary.supportsText(m.inputModalities) or !Summary.supportsText(m.outputModalities)) continue;
        try ids.put(a, m.modelId, {});
    }
    return .{ .ids = ids.keys(), .levels = .{} };
}

fn parseGoogle(a: std.mem.Allocator, body: []const u8) !Catalog {
    const Model = struct { name: []const u8, supportedGenerationMethods: ?[]const []const u8 = null };
    const Response = struct { models: ?[]const Model = null, publisherModels: ?[]const Model = null };
    const response = std.json.parseFromSliceLeaky(Response, a, body, .{ .ignore_unknown_fields = true }) catch return error.InvalidResponse;
    var ids: std.ArrayList([]const u8) = .empty;
    for (response.models orelse response.publisherModels orelse return error.InvalidResponse) |m| {
        if (m.supportedGenerationMethods) |methods| {
            for (methods) |method| {
                if (std.mem.eql(u8, method, "generateContent") or std.mem.eql(u8, method, "streamGenerateContent")) break;
            } else continue;
        }
        const id = if (std.mem.lastIndexOf(u8, m.name, "/models/")) |i|
            m.name[i + "/models/".len ..]
        else if (std.mem.startsWith(u8, m.name, "models/"))
            m.name["models/".len..]
        else
            m.name;
        if (id.len != 0) try ids.append(a, id);
    }
    return .{ .ids = ids.items, .levels = .{} };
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
        error.MissingBedrockCredentials => "Bedrock model lookup requires a bearer key or AWS credentials for the daemon's configured endpoint.",
        error.BedrockCatalogDenied => "Bedrock denied model lookup (403). Check the region, credentials and bedrock:ListFoundationModels permission, or enter a model ID.",
        error.InvalidBedrockRegion => "Invalid AWS region for Bedrock.",
        error.InvalidBedrockCredentials => "Invalid Bedrock credentials.",
        error.InvalidUrl, error.InvalidProviderUrl, error.InvalidAzureApiVersion => "Invalid model provider base URL.",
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

test "Bedrock draft endpoints never inherit AWS signing authority or the saved bearer" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    const cfg: llm.Config = .{ .provider = .bedrock, .bedrock_env = &env, .base_url = "https://example.com/v1/", .api_key = "saved", .model = "model" };
    const same = Endpoint.select(cfg, "https://example.com/v1", null);
    try t.expect(same.bedrock_env == &env);
    try t.expectEqualStrings("saved", same.api_key);
    const changed = Endpoint.select(cfg, "https://example.com/v2", "");
    try t.expect(changed.bedrock_env == null);
    try t.expectEqualStrings("", changed.api_key);
}

test "Bedrock model summaries preserve order and optional capabilities" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const catalog = try parseBedrock(a,
        \\{"modelSummaries":[
        \\  {"modelId":"a:0","inputModalities":["IMAGE","TEXT"],"outputModalities":["TEXT"],"responseStreamingSupported":true},
        \\  {"modelId":"image","inputModalities":["IMAGE"]},
        \\  {"modelId":"embedding","outputModalities":["EMBEDDING"]},
        \\  {"modelId":"single","responseStreamingSupported":false},
        \\  {"modelId":""},{"modelId":"b"},{"modelId":"a:0"}
        \\]}
    );
    try t.expectEqual(2, catalog.ids.len);
    try t.expectEqualStrings("a:0", catalog.ids[0]);
    try t.expectEqualStrings("b", catalog.ids[1]);
    try t.expectEqual(0, catalog.levels.map.count());
    try t.expectError(error.InvalidResponse, parseBedrock(a, "{\"data\":[]}"));
    try t.expectError(error.InvalidResponse, parseBedrock(a, "{\"modelSummaries\":[{}]}"));
}

test "models.list rejects URLs with spaces or CRLF before spawning curl" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidUrl, list(arena.allocator(), std.testing.io, .{
        .provider = .responses,
        .base_url = "https://api.example.test/v1\r\nX-Inject: 1",
        .api_key = "",
    }));
    try std.testing.expectError(error.InvalidUrl, list(arena.allocator(), std.testing.io, .{
        .provider = .responses,
        .base_url = "https://api.example.test/v1 trailing",
        .api_key = "",
    }));
}
