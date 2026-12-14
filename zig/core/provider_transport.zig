//! Endpoint conventions shared by saved logins, inference and model discovery.
//! The wire protocol remains Responses or Google. Saved bases carry no secret.
const std = @import("std");
const S = []const u8;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const trim = std.mem.trim;

pub const Cloud = enum { azure, vertex, codex };

/// Store a prefix so both inference and discovery can append their operation.
pub fn codexBase(a: Allocator, raw: S) !S {
    const input = trim(u8, raw, " \t\r\n");
    const base = std.mem.trimEnd(u8, if (input.len == 0) "https://chatgpt.com/backend-api" else input, "/");
    const uri = std.Uri.parse(base) catch return error.InvalidProviderUrl;
    if (uri.host == null or uri.user != null or uri.query != null or uri.fragment != null or isAzure(base))
        return error.InvalidProviderUrl;
    if (std.mem.endsWith(u8, base, "/codex/responses")) return base[0 .. base.len - "/responses".len];
    if (std.mem.endsWith(u8, base, "/codex")) return base;
    return a.print("{s}/codex", .{base});
}

/// Only read routing metadata from an OAuth access token obtained by Pylon.
/// The resource server validates the grant. The decoded claim grants no access.
pub fn codexAccountId(arena: Allocator, token: S) !S {
    var parts = std.mem.splitScalar(u8, token, '.');
    if (parts.next().?.len == 0) return error.InvalidCodexAccessToken;
    const payload = parts.next() orelse return error.InvalidCodexAccessToken;
    const signature = parts.next() orelse return error.InvalidCodexAccessToken;
    if (signature.len == 0 or parts.next() != null) return error.InvalidCodexAccessToken;
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const bytes = try arena.alloc(u8, decoder.calcSizeForSlice(payload) catch return error.InvalidCodexAccessToken);
    decoder.decode(bytes, payload) catch return error.InvalidCodexAccessToken;
    const Claims = struct {
        @"https://api.openai.com/auth": ?struct { chatgpt_account_id: ?S = null } = null,
    };
    const claims = std.json.parseFromSliceLeaky(Claims, arena, bytes, .{ .ignore_unknown_fields = true }) catch return error.InvalidCodexAccessToken;
    const auth = claims.@"https://api.openai.com/auth" orelse return error.MissingCodexAccountId;
    const account = auth.chatgpt_account_id orelse return error.MissingCodexAccountId;
    if (account.len == 0) return error.MissingCodexAccountId;
    for (account) |c| if (c < 33 or c > 126) return error.InvalidCodexAccountId;
    return account;
}

pub fn codexHeaders(a: Allocator, account: S, session: ?S) ![]const std.http.Header {
    const headers = try a.alloc(std.http.Header, if (session == null) 4 else 6);
    headers[0] = .{ .name = "Accept", .value = "text/event-stream" };
    headers[1] = .{ .name = "chatgpt-account-id", .value = account };
    headers[2] = .{ .name = "originator", .value = "pylon" };
    headers[3] = .{ .name = "OpenAI-Beta", .value = "responses=experimental" };
    if (session) |id| {
        if (id.len == 0) return error.InvalidSessionId;
        for (id) |c| if (c < 33 or c > 126) return error.InvalidSessionId;
        headers[4] = .{ .name = "session_id", .value = id };
        headers[5] = .{ .name = "x-client-request-id", .value = id };
    }
    return headers;
}

pub fn omitCodexNone(base: S, model: S) bool {
    if (std.ascii.findIgnoreCase(model, "astra") == null and std.ascii.findIgnoreCase(model, "sol") == null) return false;
    const uri = std.Uri.parse(base) catch return false;
    var buf: [256]u8 = undefined;
    const host = std.mem.trimEnd(u8, (uri.host orelse return false).toRaw(&buf) catch return false, ".");
    if (!std.ascii.eqlIgnoreCase(host, "chatgpt.com") and !std.ascii.endsWithIgnoreCase(host, ".chatgpt.com")) return false;
    const path = uri.path.toRaw(&buf) catch return false;
    return std.ascii.eqlIgnoreCase(path, "/backend-api") or std.ascii.startsWithIgnoreCase(path, "/backend-api/");
}

pub fn envValue(env: ?*const std.process.Environ.Map, comptime name: [:0]const u8) ?S {
    const raw = if (env) |vars| vars.get(name) orelse return null else std.mem.span(std.c.getenv(name) orelse return null);
    const value = trim(u8, raw, " \r\t\n");
    return if (value.len > 0) value else null;
}

fn segment(value: S) bool {
    if (value.len == 0 or value[0] == '.') return false;
    for (value) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

fn hostEndsWith(base: S, suffix: S) bool {
    const uri = std.Uri.parse(base) catch return false;
    var buf: [256]u8 = undefined;
    const host = (uri.host orelse return false).toRaw(&buf) catch return false;
    return std.ascii.endsWithIgnoreCase(host, suffix);
}

fn azureHost(base: S) bool {
    return hostEndsWith(base, ".openai.azure.com") or hostEndsWith(base, ".cognitiveservices.azure.com");
}

/// An Azure version is the sole query field admitted on a provider base.
pub fn azureVersion(raw: S) ?S {
    const i = std.mem.indexOfScalar(u8, raw, '?') orelse return null;
    const prefix = "?api-version=";
    if (!std.mem.startsWith(u8, raw[i..], prefix)) return null;
    const value = raw[i + prefix.len ..];
    return if (segment(value)) value else null;
}

pub fn isAzure(raw: S) bool {
    return azureVersion(raw) != null or azureHost(raw);
}

fn azureParts(raw: S, requested: ?S, env: ?*const std.process.Environ.Map) !struct { base: S, suffix: S, version: S } {
    var base = trim(u8, raw, " \r\t\n");
    const query = azureVersion(base);
    if (std.mem.indexOfScalar(u8, base, '?')) |i| {
        if (query == null) return error.InvalidProviderUrl;
        base = base[0..i];
    }
    base = std.mem.trimEnd(u8, base, "/");
    if (std.mem.endsWith(u8, base, "/responses")) base = base[0 .. base.len - "/responses".len];
    const uri = std.Uri.parse(base) catch return error.InvalidProviderUrl;
    if (uri.host == null or uri.user != null or uri.fragment != null) return error.InvalidProviderUrl;
    const suffix: S = if (azureHost(base)) blk: {
        if (uri.path.isEmpty()) break :blk "/openai/v1";
        var buf: [1024]u8 = undefined;
        const path = uri.path.toRaw(&buf) catch return error.InvalidProviderUrl;
        break :blk if (eql(u8, path, "/openai")) "/v1" else "";
    } else "";
    const version = requested orelse query orelse envValue(env, "AZURE_OPENAI_API_VERSION") orelse "v1";
    if (!segment(version)) return error.InvalidAzureApiVersion;
    return .{ .base = base, .suffix = suffix, .version = version };
}

pub fn azureBase(a: Allocator, env: ?*const std.process.Environ.Map, raw: S, resource: ?S, version: ?S) !S {
    const base = if (raw.len != 0) raw else envValue(env, "AZURE_OPENAI_BASE_URL") orelse blk: {
        const name = resource orelse envValue(env, "AZURE_OPENAI_RESOURCE_NAME") orelse return error.MissingAzureEndpoint;
        if (!segment(name) or std.mem.indexOfScalar(u8, name, '.') != null) return error.InvalidProviderUrl;
        break :blk try a.print("https://{s}.openai.azure.com", .{name});
    };
    const parts = try azureParts(base, if (version) |v| if (v.len == 0) null else v else null, env);
    return a.print("{s}{s}?api-version={s}", .{ parts.base, parts.suffix, parts.version });
}

pub fn azureUrl(a: Allocator, base: S, operation: S) ![]u8 {
    const parts = try azureParts(base, null, null);
    return a.print("{s}{s}/{s}?api-version={s}", .{ parts.base, parts.suffix, operation, parts.version });
}

pub fn deployment(model: S, mapping: ?S) S {
    var entries = std.mem.splitScalar(u8, mapping orelse return model, ',');
    var selected = model;
    while (entries.next()) |entry| {
        const sep = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        const key = trim(u8, entry[0..sep], " \t");
        const value = trim(u8, entry[sep + 1 ..], " \t");
        if (value.len != 0 and eql(u8, model, key)) selected = value;
    }
    return selected;
}

fn versioned(base: S) bool {
    const uri = std.Uri.parse(base) catch return false;
    var buf: [4096]u8 = undefined;
    const path = uri.path.toRaw(&buf) catch return false;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len < 2 or part[0] != 'v' or !std.ascii.isDigit(part[1])) continue;
        var i: usize = 2;
        while (i < part.len and std.ascii.isDigit(part[i])) i += 1;
        if (i == part.len or std.mem.startsWith(u8, part[i..], "beta") or std.mem.startsWith(u8, part[i..], "alpha")) return true;
    }
    return false;
}

pub fn vertexBase(a: Allocator, env: ?*const std.process.Environ.Map, raw: S, project: ?S, location: ?S) !S {
    const custom = raw.len != 0 and std.mem.find(u8, raw, "{location}") == null;
    const base = if (custom) std.mem.trimEnd(u8, raw, "/") else "https://aiplatform.googleapis.com";
    const prefix = if (versioned(base)) base else try a.print("{s}/v1", .{base});
    if (custom and project == null and location == null) return prefix;
    const p = project orelse envValue(env, "GOOGLE_CLOUD_PROJECT") orelse envValue(env, "GCLOUD_PROJECT") orelse return error.MissingVertexProject;
    const l = location orelse envValue(env, "GOOGLE_CLOUD_LOCATION") orelse return error.MissingVertexLocation;
    if (!segment(p) or !segment(l) or std.mem.find(u8, prefix, "/projects/") != null) return error.InvalidVertexEndpoint;
    return a.print("{s}/projects/{s}/locations/{s}/publishers/google", .{ prefix, p, l });
}

pub fn googleUrl(a: Allocator, raw: S, model: ?S) ![]u8 {
    const base = std.mem.trimEnd(u8, raw, "/");
    if (model) |name| {
        const id = for ([_]S{ "models/", "publishers/google/models/" }) |prefix| {
            if (std.mem.startsWith(u8, name, prefix)) break name[prefix.len..];
        } else name;
        if (std.mem.indexOfScalar(u8, id, '@')) |at| {
            if (!segment(id[0..at]) or !segment(id[at + 1 ..])) return error.InvalidModel;
        } else if (!segment(id)) return error.InvalidModel;
        return a.print("{s}/models/{s}:streamGenerateContent?alt=sse", .{ base, id });
    }
    // Publisher model discovery is scoped to the publisher, unlike inference.
    if (std.mem.endsWith(u8, base, "/publishers/google")) {
        if (std.mem.find(u8, base, "/projects/")) |i|
            return a.print("{s}/publishers/google/models", .{base[0..i]});
    }
    return a.print("{s}/models", .{base});
}

test "Codex Responses normalizes the profile prefix and scopes unsupported reasoning levels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("https://chatgpt.com/backend-api/codex", try codexBase(a, ""));
    for ([_]S{ "https://example.org", "https://example.org/codex/", "https://example.org/codex/responses/" }) |url| {
        try std.testing.expectEqualStrings("https://example.org/codex", try codexBase(a, url));
    }
    try std.testing.expectError(error.InvalidProviderUrl, codexBase(a, "https://example.org?api-version=v1"));
    try std.testing.expect(omitCodexNone("https://chatgpt.com/backend-api/codex", "gpt-6.2-astra"));
    try std.testing.expect(!omitCodexNone("https://otherchatgpt.com/backend-api/codex", "gpt-6.2-sol"));
    try std.testing.expect(!omitCodexNone("https://chatgpt.com/other", "gpt-6.2-sol"));
    try std.testing.expect(!omitCodexNone("https://chatgpt.com/backend-api/codex", "gpt-5.4"));
    try std.testing.expectError(error.InvalidCodexAccessToken, codexAccountId(a, "not-a-jwt"));
    try std.testing.expectError(error.MissingCodexAccountId, codexAccountId(a, "h.e30.s"));
    try std.testing.expectError(error.InvalidSessionId, codexHeaders(a, "example", "wrong\r\nheader"));
    try std.testing.expectEqual(4, (try codexHeaders(a, "example", null)).len);
}

test "Azure Responses normalizes resources and keeps explicit gateway paths and versions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    const expected = "https://res.openai.azure.com/openai/v1/responses?api-version=v1";
    for ([_]S{ "https://res.openai.azure.com", "https://res.openai.azure.com/openai/", "https://res.openai.azure.com/openai/v1", "" }) |base| {
        const saved = try azureBase(a, &env, base, "res", null);
        try std.testing.expectEqualStrings(expected, try azureUrl(a, saved, "responses"));
    }
    try std.testing.expectEqualStrings("https://res.cognitiveservices.azure.com/openai/v1/models?api-version=preview", try azureUrl(a, "https://res.cognitiveservices.azure.com/openai?api-version=preview", "models"));
    const proxy = try azureBase(a, &env, "https://gateway.example.org/openai/", null, "2025-04-01-preview");
    try std.testing.expectEqualStrings("https://gateway.example.org/openai/responses?api-version=2025-04-01-preview", try azureUrl(a, proxy, "responses"));
    try std.testing.expect(!isAzure("https://res.openai.azure.com.example.org/v1"));
    try std.testing.expect(!isAzure("https://example.org/openai/v1"));
    try std.testing.expectError(error.InvalidProviderUrl, azureUrl(a, "https://res.openai.azure.com?api-version=v1&key=x", "responses"));
    try std.testing.expectEqualStrings("prod", deployment("model", "broken, model = old, another=x,model=prod"));
}

test "Vertex uses explicit or environment project location and preserves custom API versions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    try std.testing.expectError(error.MissingVertexProject, vertexBase(a, &env, "", null, null));
    try env.put("GCLOUD_PROJECT", "project");
    try env.put("GOOGLE_CLOUD_LOCATION", "us-central1");
    const vertex = try vertexBase(a, &env, "https://{location}-aiplatform.googleapis.com", null, null);
    try std.testing.expectEqualStrings("https://aiplatform.googleapis.com/v1/projects/project/locations/us-central1/publishers/google/models/gemini-x:streamGenerateContent?alt=sse", try googleUrl(a, vertex, "models/gemini-x"));
    try std.testing.expectEqualStrings("https://aiplatform.googleapis.com/v1/publishers/google/models", try googleUrl(a, vertex, null));
    try std.testing.expectEqualStrings("https://proxy.example.org/v1beta1", try vertexBase(a, &env, "https://proxy.example.org/v1beta1/", null, null));
    try std.testing.expectEqualStrings("https://proxy.example.org/v1", try vertexBase(a, &env, "https://proxy.example.org/", null, null));
    try std.testing.expectEqualStrings("https://proxy.example.org/v1/models/gemini-x@001:streamGenerateContent?alt=sse", try googleUrl(a, "https://proxy.example.org/v1", "publishers/google/models/gemini-x@001"));
    try std.testing.expectError(error.InvalidVertexEndpoint, vertexBase(a, &env, "", "p/other", "global"));
    try std.testing.expectError(error.InvalidModel, googleUrl(a, vertex, "../no"));
}
