//! Provider credentials are owned by the local user, separate from the API
//! configuration, the workspace and any session journal. All strings borrow
//! the caller's short-lived arena. Only the OAuth transport requires Python.
const std = @import("std");
const process = @import("process.zig");
const transport = @import("provider_transport.zig");
const values = @import("values.zig");
const eq = values.eq;
const S = []const u8;
const cwd = std.Io.Dir.cwd();

pub const Protocol = enum {
    responses,
    anthropic,
    chat_completions,
    google,
    bedrock,

    pub fn alias(name: S) ?Protocol {
        if (eq(name, "openai") or eq(name, "openai-responses")) return .responses;
        if (eq(name, "anthropic-messages")) return .anthropic;
        if (eq(name, "openai-completions") or eq(name, "chat-completions")) return .chat_completions;
        if (eq(name, "bedrock-converse-stream") or eq(name, "amazon-bedrock")) return .bedrock;
        if (eq(name, "gemini") or eq(name, "google-generative-ai")) return .google;
        return std.meta.stringToEnum(Protocol, name);
    }

    pub fn supportsTier(p: Protocol) bool {
        return p == .responses or p == .chat_completions;
    }

    pub fn keyVariable(p: Protocol) S {
        return switch (p) {
            .responses, .chat_completions => "OPENAI_API_KEY",
            .anthropic => "ANTHROPIC_API_KEY",
            .google => "GEMINI_API_KEY",
            .bedrock => "AWS_BEARER_TOKEN_BEDROCK",
        };
    }

    pub fn defaults(p: Protocol, env: ?*const std.process.Environ.Map) struct { base_url: S, key: S, model: S } {
        const base, const model, const url, const id = switch (p) {
            .responses => .{ "OPENAI_BASE_URL", "OPENAI_MODEL", "https://api.openai.com/v1", "gpt-5.2-codex" },
            .chat_completions => .{ "OPENAI_BASE_URL", "OPENAI_MODEL", "https://api.openai.com/v1", "gpt-4o-mini" },
            .anthropic => .{ "ANTHROPIC_BASE_URL", "ANTHROPIC_MODEL", "https://api.anthropic.com/v1", "claude-sonnet-4-6" },
            .bedrock => .{ "AWS_ENDPOINT_URL_BEDROCK_RUNTIME", "BEDROCK_MODEL", "https://bedrock-runtime.us-east-1.amazonaws.com", "us.anthropic.claude-sonnet-4-6" },
            .google => .{ "GEMINI_BASE_URL", "GEMINI_MODEL", "https://generativelanguage.googleapis.com/v1beta", "gemini-2.5-flash" },
        };
        const e = env orelse return .{ .base_url = url, .key = "", .model = id };
        return .{
            .base_url = e.get(base) orelse url,
            .key = e.get(p.keyVariable()) orelse if (p == .google) e.get("GOOGLE_API_KEY") orelse "" else "",
            .model = e.get(model) orelse id,
        };
    }
};
pub const Flow = enum { auto, device, oauth, refresh };
pub const Profile = struct {
    provider: Protocol,
    base_url: S = "",
    transport: ?transport.Cloud = null,
    azure_resource_name: ?S = null,
    azure_api_version: ?S = null,
    project: ?S = null,
    location: ?S = null,
    model: ?S = null,
    client_id: ?S = null,
    scope: ?S = null,
    resource: ?S = null,
    issuer: ?S = null,
    authorization_endpoint: ?S = null,
    device_authorization_endpoint: ?S = null,
    token_endpoint: ?S = null,
    redirect_port: u16 = 0,
};
const Profiles = std.json.ArrayHashMap(Profile);
const Grant = struct {
    access: S,
    refresh: ?S = null,
    expires: ?i64 = null,
    client_id: ?S = null,
    token_endpoint: ?S = null,

    fn expired(self: Grant, now: i64) bool {
        return if (self.expires) |time| time <= now else false;
    }
};
pub const Credential = struct {
    type: enum { api_key, oauth, vertex_adc },
    transport: ?transport.Cloud = null,
    provider: Protocol,
    base_url: S,
    model: ?S,
    grant: Grant,
};
pub const State = struct {
    selected: ?S = null,
    credentials: std.json.ArrayHashMap(Credential) = .{},
};
pub const Row = struct {
    id: S,
    provider: Protocol,
    selected: bool,
    status: enum { configured, expired, unconfigured },
    source: enum { stored, environment, config, none },
    type: ?S,
    expires: ?i64 = null,
    refreshable: bool = false,
    device: bool = false,
    oauth: bool = false,
};
pub const Progress = struct {
    ctx: ?*anyopaque = null,
    write: ?*const fn (?*anyopaque, S) void = null,
    cancel: ?*process.CancelToken = null,

    fn output(ptr: ?*anyopaque, kind: process.StreamKind, data: S) void {
        const self: *Progress = @ptrCast(@alignCast(ptr.?));
        // stdout carries the grant. Only the helper's instructions go to UI.
        if (kind == .stderr) if (self.write) |write| write(self.ctx, data);
    }
};

pub fn validId(id: S) bool {
    if (id.len == 0 or eq(id, "config") or id[0] == '-') return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

fn checkBase(base: S) !void {
    if (base.len == 0) return error.InvalidProviderUrl;
    for (base) |c| if (c <= 0x20 or c >= 0x7f or c == '"' or c == '\\') return error.InvalidProviderUrl;
    const uri = std.Uri.parse(base) catch return error.InvalidProviderUrl;
    if (uri.user != null or uri.query != null or uri.fragment != null) return error.InvalidProviderUrl;
    const host = uri.host orelse return error.InvalidProviderUrl;
    if (host.isEmpty()) return error.InvalidProviderUrl;
    if (eq(uri.scheme, "https")) return;
    var buf: [256]u8 = undefined;
    const name = host.toRaw(&buf) catch return error.InvalidProviderUrl;
    if (eq(uri.scheme, "http") and (eq(name, "localhost") or eq(name, "127.0.0.1") or eq(name, "[::1]"))) return;
    return error.InvalidProviderUrl;
}

fn checkToken(token: S) !void {
    if (token.len == 0) return error.MissingCredential;
    for (token) |c| if (c < 33 or c > 126) return error.InvalidCredential;
}

fn checkEndpoint(provider: Protocol, base: S) !void {
    if (provider == .responses and transport.azureVersion(base) != null)
        return checkBase(base[0..std.mem.indexOfScalar(u8, base, '?').?]);
    return checkBase(base);
}

pub const Store = struct {
    a: std.mem.Allocator,
    io: std.Io,
    home: S,
    env: ?*const std.process.Environ.Map = null,
    progress: Progress = .{},

    fn path(s: Store, name: S) !S {
        return std.fs.path.join(s.a, &.{ s.home, name });
    }

    fn read(s: Store, comptime T: type, name: S) !T {
        const bytes = cwd.readFileAlloc(s.io, try s.path(name), s.a, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        return std.json.parseFromSliceLeaky(T, s.a, bytes, .{ .ignore_unknown_fields = T == Legacy }) catch return error.InvalidProviderFile;
    }

    pub fn state(s: Store) !State {
        return s.read(State, "provider-auth.json");
    }

    fn lock(s: Store) !std.Io.File {
        _ = try cwd.createDirPathStatus(s.io, s.home, .fromMode(0o700));
        return cwd.openFile(s.io, s.home, .{ .allow_directory = true, .lock = .exclusive });
    }

    fn save(s: Store, data: State) !void {
        const raw = try std.json.Stringify.valueAlloc(s.a, data, .{});
        if (s.progress.cancel) |cancel| if (cancel.isCancelled()) return error.Cancelled;
        try @import("fs.zig").atomicWriteFile(s.a, s.io, try s.path("provider-auth.json"), raw, .fromMode(0o600));
    }

    const Legacy = struct {
        provider: ?Protocol = null,
        base_url: ?S = null,
        model: ?S = null,
        api_key: ?S = null,
    };

    pub fn defaultBase(s: Store, protocol: Protocol) !S {
        if (protocol == .bedrock) if (s.env) |env| {
            if (env.get("AWS_ENDPOINT_URL_BEDROCK_RUNTIME")) |base| if (base.len > 0) return base;
            return try @import("bedrock_endpoint.zig").endpoint(s.a, env);
        };
        return protocol.defaults(s.env).base_url;
    }

    fn profiles(s: Store, config: Legacy) !Profiles {
        var definitions = try s.read(Profiles, "providers.json");
        for (definitions.map.keys()) |id| if (!validId(id)) return error.InvalidProviderId;
        for (std.enums.values(Protocol)) |p| {
            const id = @tagName(p);
            if (definitions.map.get(id)) |profile| {
                if (profile.provider != p) return error.InvalidProvider;
                continue;
            }
            const same = (config.provider orelse .responses) == p;
            const base = s.defaultBase(p) catch |err| switch (err) {
                // An unusable ambient region must not hide unrelated accounts.
                error.InvalidBedrockRegion => if (same) return err else continue,
                else => return err,
            };
            try definitions.map.put(s.a, id, .{ .provider = p, .base_url = if (same) config.base_url orelse base else base, .model = if (same) config.model else null });
        }
        return definitions;
    }

    pub fn rows(s: Store) ![]const Row {
        const data = try s.state();
        const config = try s.read(Legacy, "config.json");
        var definitions = try s.profiles(config);
        for (data.credentials.map.keys(), data.credentials.map.values()) |id, c| {
            if (!definitions.map.contains(id)) try definitions.map.put(s.a, id, .{ .provider = c.provider, .base_url = c.base_url });
        }
        var result: std.ArrayList(Row) = .empty;
        const now = std.Io.Clock.real.now(s.io).toMilliseconds();
        for (definitions.map.keys(), definitions.map.values()) |id, def| {
            const stored = data.credentials.map.get(id);
            const builtin = eq(id, @tagName(def.provider));
            const same = builtin and (config.provider orelse .responses) == def.provider;
            const key = def.provider.defaults(s.env).key;
            var r = Row{ .id = id, .provider = def.provider, .selected = if (data.selected) |selected| eq(selected, id) else same, .status = .unconfigured, .type = null, .source = .none, .device = def.client_id != null and (def.device_authorization_endpoint != null or def.issuer != null), .oauth = def.client_id != null and (def.authorization_endpoint != null or def.issuer != null) };
            if (stored) |c| {
                r.provider = c.provider;
                r.source = .stored;
                r.type = @tagName(c.type);
                r.expires = c.grant.expires;
                r.refreshable = c.grant.refresh != null;
                r.status = if (c.grant.expired(now)) .expired else .configured;
                r.selected = eq(data.selected orelse "", id);
            } else if (same and config.api_key != null and config.api_key.?.len != 0) {
                r.source = .config;
            } else if (builtin and (!same or config.api_key == null) and key.len != 0) {
                r.source = .environment;
            }
            if (r.source == .config or r.source == .environment) {
                r.status = .configured;
                r.type = "api_key";
            }
            if (builtin and def.provider == .bedrock and r.source == .none) {
                if (s.defaultBase(.bedrock)) |default_base| {
                    if (eq(std.mem.trimEnd(u8, def.base_url, "/"), std.mem.trimEnd(u8, default_base, "/"))) {
                        if (s.env) |env| if ((env.get("AWS_ACCESS_KEY_ID") orelse @as(S, "")).len > 0 and (env.get("AWS_SECRET_ACCESS_KEY") orelse @as(S, "")).len > 0) {
                            r.status = .configured;
                            r.source = .environment;
                            r.type = "sigv4";
                        };
                    }
                } else |err| switch (err) {
                    error.InvalidBedrockRegion => {},
                    else => return err,
                }
            }
            try result.append(s.a, r);
        }
        return result.items;
    }

    fn exchange(s: Store, profile: Profile, flow: Flow, refresh_token: ?S) !Grant {
        if (profile.client_id == null or (profile.issuer == null and profile.token_endpoint == null)) return error.OAuthNotConfigured;
        if (flow != .refresh and profile.issuer == null) {
            if ((flow == .auto or flow == .device) and profile.device_authorization_endpoint == null and
                (flow == .device or profile.authorization_endpoint == null)) return error.OAuthNotConfigured;
            if (flow == .oauth and profile.authorization_endpoint == null) return error.OAuthNotConfigured;
        }
        var progress = s.progress;
        const input = try values.stringify(s.a, .{ .profile = profile, .flow = flow, .refresh = refresh_token });
        const run = try process.run(s.a, s.io, .{
            .argv = &.{ "python3", "-I", "-c", @embedFile("provider_oauth.py") },
            .stdin_data = input,
            .token = progress.cancel,
            .timeout_ms = if (flow == .refresh) 20_000 else 930_000,
            .output = .{ .ctx = &progress, .on_chunk = Progress.output },
        });
        if (run.cancelled) return error.Cancelled;
        if (run.timed_out) return error.OAuthTimeout;
        if (run.truncated) return error.InvalidOAuthResponse;
        if (run.exit_code != 0) {
            const detail = std.json.parseFromSliceLeaky(struct { failure: S }, s.a, run.stdout, .{}) catch return error.OAuthHelperFailed;
            inline for (.{ error.OAuthDenied, error.OAuthExpired, error.InvalidGrant, error.InvalidClient, error.InvalidScope, error.IssuerMismatch, error.UnsafeOAuthEndpoint, error.UnsupportedTokenType, error.OAuthHttpFailure, error.OAuthRejected, error.InvalidOAuthResponse }) |err| {
                if (eq(detail.failure, @errorName(err))) return err;
            }
            return error.OAuthTransportOrResponseError;
        }
        const grant = std.json.parseFromSliceLeaky(Grant, s.a, run.stdout, .{}) catch return error.InvalidOAuthResponse;
        try checkToken(grant.access);
        if (profile.transport == .codex) _ = try transport.codexAccountId(s.a, grant.access);
        return grant;
    }

    fn vertexToken(s: Store) !S {
        if (transport.envValue(s.env, "GOOGLE_OAUTH_ACCESS_TOKEN")) |value| {
            try checkToken(value);
            return value;
        }
        const result = process.capture(s.a, s.io, .{
            .argv = &.{ "gcloud", "auth", "print-access-token" },
            .token = s.progress.cancel,
            .timeout_ms = 20_000,
            .max_output = 64 * 1024,
            .discard_stderr = true,
        }) catch return error.VertexTokenUnavailable;
        if (result.term != .exited or result.term.exited != 0) return error.VertexTokenUnavailable;
        const token = std.mem.trim(u8, result.stdout, " \r\t\n");
        try checkToken(token);
        return token;
    }

    pub fn login(s: Store, id: S, flow: Flow, key: ?S) !void {
        if (!validId(id)) return error.InvalidProviderId;
        const definitions = try s.profiles(try s.read(Legacy, "config.json"));
        var p = definitions.map.get(id) orelse {
            if (eq(id, "bedrock")) _ = try s.defaultBase(.bedrock);
            return error.UnknownProvider;
        };
        var api_key = key;
        var adc = false;
        if (p.transport) |cloud| {
            p.base_url = switch (cloud) {
                .codex => blk: {
                    if (p.provider != .responses) return error.InvalidProvider;
                    if (key != null) return error.CodexRequiresOAuth;
                    if (p.client_id == null or std.mem.trim(u8, p.client_id.?, " \t\r\n").len == 0) return error.OAuthNotConfigured;
                    break :blk try transport.codexBase(s.a, p.base_url);
                },
                .azure => if (p.provider == .responses)
                    try transport.azureBase(s.a, s.env, p.base_url, p.azure_resource_name, p.azure_api_version)
                else
                    return error.InvalidProvider,
                .vertex => if (p.provider == .google)
                    try transport.vertexBase(s.a, s.env, p.base_url, p.project, p.location)
                else
                    return error.InvalidProvider,
            };
            if (api_key == null and flow == .auto and p.client_id == null) {
                api_key = switch (cloud) {
                    .codex => return error.OAuthNotConfigured,
                    .azure => transport.envValue(s.env, "AZURE_OPENAI_API_KEY") orelse return error.MissingCredential,
                    .vertex => transport.envValue(s.env, "GOOGLE_CLOUD_API_KEY"),
                };
            }
            if (cloud == .vertex and flow == .auto and p.client_id == null) {
                // Prime's ambient-credential markers are never API keys.
                if (api_key) |value| {
                    const token = std.mem.trim(u8, value, " \t\r\n");
                    if (eq(token, "gcp-vertex-credentials") or
                        (token.len >= 2 and token[0] == '<' and token[token.len - 1] == '>')) api_key = null;
                }
                adc = api_key == null;
            }
        }
        try checkEndpoint(p.provider, p.base_url);
        const grant: Grant = if (api_key) |raw| blk: {
            const token = std.mem.trim(u8, raw, " \r\t\n");
            try checkToken(token);
            break :blk .{ .access = token };
        } else if (adc) blk: {
            // Validate at login but never persist a short-lived access token.
            _ = try s.vertexToken();
            break :blk .{ .access = "" };
        } else try s.exchange(p, flow, null);
        const guard = try s.lock();
        defer guard.close(s.io);
        var data = try s.state();
        try data.credentials.map.put(s.a, id, .{ .type = if (api_key != null) .api_key else if (adc) .vertex_adc else .oauth, .transport = p.transport, .provider = p.provider, .base_url = p.base_url, .model = p.model, .grant = grant });
        data.selected = id;
        try s.save(data);
    }

    pub fn select(s: Store, id: S) !void {
        const guard = try s.lock();
        defer guard.close(s.io);
        var data = try s.state();
        if (!eq(id, "config") and !data.credentials.map.contains(id)) return error.NoStoredCredential;
        data.selected = if (eq(id, "config")) null else id;
        try s.save(data);
    }

    pub fn logout(s: Store, name: ?S) !S {
        const guard = try s.lock();
        defer guard.close(s.io);
        var data = try s.state();
        const id = name orelse data.selected orelse return error.NoStoredCredential;
        if (!data.credentials.map.orderedRemove(id)) return error.NoStoredCredential;
        if (eq(id, data.selected orelse "")) data.selected = null;
        try s.save(data);
        return id;
    }

    pub fn refresh(s: Store, name: ?S, automatic: bool) !Credential {
        // Serialize rotating refresh tokens with login, logout and other
        // processes. Re-read under the lock so only one refresh is needed.
        const guard = try s.lock();
        defer guard.close(s.io);
        var data = try s.state();
        const id = name orelse data.selected orelse return error.NoStoredCredential;
        const c = data.credentials.map.getPtr(id) orelse return error.NoStoredCredential;
        if (automatic and !c.grant.expired(std.Io.Clock.real.now(s.io).toMilliseconds())) return c.*;
        const token = c.grant.refresh orelse return error.NoRefreshToken;
        c.grant = try s.exchange(.{ .provider = c.provider, .transport = c.transport, .base_url = c.base_url, .client_id = c.grant.client_id, .token_endpoint = c.grant.token_endpoint }, .refresh, token);
        try s.save(data);
        return c.*;
    }

    pub fn resolve(s: Store, requested: ?S, allow_refresh: bool) !?struct { id: S, credential: Credential } {
        const data = try s.state();
        const id = requested orelse data.selected orelse return null;
        const saved = data.credentials.map.get(id) orelse {
            if (requested != null and std.meta.stringToEnum(Protocol, id) != null) return null;
            return error.NoStoredCredential;
        };
        try checkEndpoint(saved.provider, saved.base_url);
        if (saved.transport == .codex and (saved.provider != .responses or saved.type != .oauth or saved.grant.client_id == null))
            return error.CodexRequiresOAuth;
        if (saved.type == .vertex_adc) {
            if (saved.provider != .google) return error.InvalidProvider;
            var resolved = saved;
            resolved.type = .oauth;
            resolved.grant.access = if (allow_refresh) try s.vertexToken() else "";
            return .{ .id = id, .credential = resolved };
        }
        try checkToken(saved.grant.access);
        if (!saved.grant.expired(std.Io.Clock.real.now(s.io).toMilliseconds())) return .{ .id = id, .credential = saved };
        // Metadata-only reads and explicit --api-key overrides do not
        // exchange tokens. Never hand an expired token to a caller.
        if (!allow_refresh) {
            var preview = saved;
            preview.grant.access = "";
            return .{ .id = id, .credential = preview };
        }
        return .{ .id = id, .credential = try s.refresh(id, true) };
    }
};

test "Bedrock profile discovery uses the same nonempty region as signing" {
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("AWS_REGION", "");
    try env.put("AWS_DEFAULT_REGION", "eu-west-2");
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const store: Store = .{ .a = arena.allocator(), .io = t.io, .home = "", .env = &env };
    try t.expectEqualStrings("https://bedrock-runtime.eu-west-2.amazonaws.com", try store.defaultBase(.bedrock));
    try env.put("AWS_REGION", "bad/region");
    try t.expectError(error.InvalidBedrockRegion, store.defaultBase(.bedrock));
}

test "provider endpoint and credential validation" {
    try checkBase("http://127.0.0.1:8080/v1");
    try checkBase("https://api.example.test/v1");
    try std.testing.expectError(error.InvalidProviderUrl, checkBase("http://example.test/v1"));
    try std.testing.expectError(error.InvalidProviderUrl, checkBase("https://u:p@example.test/v1"));
    try std.testing.expectError(error.InvalidProviderUrl, checkBase("https://api.example.test/v1 HTTP/1.1\r\nX-Bad: 1"));
    try std.testing.expectError(error.InvalidProviderUrl, checkBase("https://api.example.test/v1 "));
    try std.testing.expectError(error.InvalidCredential, checkToken("key\nOther-Header"));
}

test "Store.rows survives invalid ambient AWS_REGION when custom bedrock profile exists" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(home);
    const providers_path = try std.fs.path.join(t.allocator, &.{ home, "providers.json" });
    defer t.allocator.free(providers_path);
    try @import("fs.zig").atomicWriteFile(t.allocator, t.io, providers_path,
        \\{"bedrock":{"provider":"bedrock","base_url":"https://bedrock-runtime.us-east-1.amazonaws.com"}}
    , .fromMode(0o600));
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("AWS_REGION", "BAD_REGION");
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const store: Store = .{ .a = arena.allocator(), .io = t.io, .home = home, .env = &env };
    const listed = try store.rows();
    try t.expect(listed.len > 0);
}
