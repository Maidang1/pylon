const std = @import("std");
const SseReader = @import("../../core/sse.zig");
const frames = @import("../../core/protocol/frames.zig");
const cloud = @import("../../core/provider_transport.zig");

const anthropic = @import("anthropic.zig");
const chat = @import("chat_completions.zig");
const google = @import("google.zig");
const bedrock = @import("bedrock.zig");
const aws = @import("bedrock_auth.zig");
const history = @import("responses_history.zig");
const retry = @import("provider_retry.zig");
const failover = @import("failover.zig");
const websocket = @import("codex_websocket.zig");
const Transport = @import("../../core/protocol/transport.zig").Transport;
pub const SocketCache = websocket.Cache;

pub fn isNativeHistory(item: []const u8) bool {
    return history.isResponses(item) or anthropic.isNativeHistory(item) or google.isNativeHistory(item) or bedrock.isNativeHistory(item) or chat.isNativeHistory(item);
}

pub fn writeInput(w: *std.Io.Writer, cfg: Config, items: []const []const u8) !void {
    try history.writeInput(w, cfg, items);
}

const Allocator = std.mem.Allocator;

pub const PTC_TOOL_SCHEMA_JSON = @import("../../core/protocol/tool_schema.zig").PTC_TOOL_SCHEMA_JSON;

pub const ServiceTier = enum { auto, default, flex, priority, scale };

pub const anthropic_version = "2023-06-01";
pub const Provider = @import("../../core/provider_auth.zig").Protocol;

pub fn providerDefaults(provider: Provider, env: ?*const std.process.Environ.Map) Config {
    const defaults = provider.defaults(env);
    return .{ .provider = provider, .bedrock_env = if (provider == .bedrock) env else null, .base_url = defaults.base_url, .api_key = defaults.key, .model = defaults.model };
}

pub const Config = struct {
    provider: Provider = .responses,
    codex: bool = false,
    transport: ?*const std.atomic.Value(Transport) = null,
    profile: ?[]const u8 = null,
    oauth: bool = false,
    auto_retry: bool = true,
    // Borrowed from the daemon for the configured regional endpoint only.
    bedrock_env: ?*const std.process.Environ.Map = null,
    tier: ServiceTier = .auto,
    base_url: []const u8,
    api_key: []const u8,
    model: []const u8,
    reasoning_effort: []const u8 = "default",

    pub fn hasCredential(cfg: Config) bool {
        return cfg.api_key.len > 0 or (cfg.provider == .bedrock and aws.Credentials.fromEnv(cfg.bedrock_env) != null);
    }
};

pub const FunctionCall = struct {
    call_id: []u8,
    name: []u8,
    arguments: []u8,

    pub fn deinit(self: *FunctionCall, allocator: Allocator) void {
        allocator.free(self.call_id);
        allocator.free(self.name);
        allocator.free(self.arguments);
        self.* = undefined;
    }
};

/// Input is inclusive of cache reads and writes for both APIs.
pub const Meter = struct {
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    cache_read_tokens: ?u64 = null,
    cache_creation_tokens: ?u64 = null,
    cache_write_1h_tokens: ?u64 = null,
    service_tier: ?ServiceTier = null,

    pub fn responses(response: std.json.ObjectMap) Meter {
        var meter: Meter = .{};
        if (frames.getStringField(response, "service_tier")) |name|
            meter.service_tier = std.meta.stringToEnum(ServiceTier, name);
        const fields = frames.getObjectField(response, "usage") orelse return meter;
        if (frames.getIntField(fields, "input_tokens")) |n| meter.input_tokens = @intCast(@max(n, 0));
        if (frames.getIntField(fields, "output_tokens")) |n| meter.output_tokens = @intCast(@max(n, 0));
        if (frames.getObjectField(fields, "input_tokens_details")) |details| {
            if (frames.getIntField(details, "cached_tokens")) |n| meter.cache_read_tokens = @intCast(@max(n, 0));
            if (frames.getIntField(details, "cache_write_tokens")) |n| meter.cache_creation_tokens = @intCast(@max(n, 0));
        }
        return meter;
    }
};

pub const TurnResult = struct {
    commentary_only: bool = false,
    provider_continuation: bool = false,
    /// A hosted tool or an incomplete tool item can leave no local call to run.
    tool_activity: bool = false,
    native_history: ?[]u8 = null,
    /// Only the endpoint metadata needed for pricing survives a backup call.
    served_by: ?struct { provider: Provider, base_url: []u8, tier: ServiceTier } = null,
    text: []u8,
    reasoning: []u8,
    calls: std.ArrayList(FunctionCall),
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    cache_read_tokens: ?u64 = null,
    cache_creation_tokens: ?u64 = null,
    cache_write_1h_tokens: ?u64 = null,
    service_tier: ?ServiceTier = null,

    pub fn meter(self: *const TurnResult) Meter {
        var usage: Meter = .{};
        inline for (comptime std.meta.fieldNames(Meter)) |name| @field(usage, name) = @field(self, name);
        return usage;
    }

    pub fn usageConfig(self: *const TurnResult, primary: Config) Config {
        const route = self.served_by orelse return primary;
        return .{ .provider = route.provider, .base_url = route.base_url, .model = primary.model, .tier = route.tier, .api_key = "" };
    }

    pub const Reply = enum { answer, commentary, tool, continuation, empty, missing_tool_result };

    pub fn reply(self: *const TurnResult) Reply {
        if (self.calls.items.len != 0) return .tool;
        if (self.provider_continuation) return .continuation;
        if (@import("../../core/text.zig").trim(self.text).len != 0)
            return if (self.commentary_only) .commentary else .answer;
        // A thinking block (including encrypted reasoning) is not an answer.
        return if (self.tool_activity) .missing_tool_result else .empty;
    }

    pub fn deinit(self: *TurnResult, allocator: Allocator) void {
        if (self.served_by) |route| allocator.free(route.base_url);
        if (self.native_history) |item| allocator.free(item);
        allocator.free(self.text);
        allocator.free(self.reasoning);
        for (self.calls.items) |*c| c.deinit(allocator);
        self.calls.deinit(allocator);
        self.* = undefined;
    }
};

/// Both providers fail before returning any calls from a length-limited step.
/// ACP recognizes this diagnostic on a failed prompt, using the existing error event.
pub fn outputLimitMessage(a: Allocator, reason: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "Model output was truncated at the output token limit ({s}). Partial output was discarded. Ask for a shorter answer or continue in a new turn.", .{reason});
}

pub fn isOutputLimit(reason: []const u8) bool {
    return std.mem.eql(u8, reason, "max_output_tokens") or std.mem.eql(u8, reason, "max_tokens") or std.mem.eql(u8, reason, "length");
}

pub const Outcome = union(enum) {
    ok: TurnResult,
    /// Provider-reported failure (HTTP error body, `response.failed`, ...). Owned.
    failed: []u8,

    pub fn deinit(self: *Outcome, allocator: Allocator) void {
        switch (self.*) {
            .ok => |*r| r.deinit(allocator),
            .failed => |m| allocator.free(m),
        }
        self.* = undefined;
    }
};

pub const RetryProgress = @import("../../core/protocol/events.zig").RetryProgress;

pub const Hooks = struct {
    on_retry_progress: ?*const fn (?*anyopaque, RetryProgress) void = null,
    semantic: ?*@import("semantic_request.zig").Request = null,
    codex_socket: ?*SocketCache = null,
    ctx: ?*anyopaque = null,
    session_id: ?[]const u8 = null,
    /// Helpers share Mistral affinity without opting into Codex session caching.
    helper_session_id: ?[]const u8 = null,
    failover_home: ?[]const u8 = null,
    quota_reset_ms: ?*u32 = null,
    on_failed_usage: ?*const fn (?*anyopaque, Config, Meter) void = null,
    on_retry: ?*const fn (?*anyopaque, []const u8) void = null,
    /// Optional live policy for a dynamic suffix. Input items are immutable.
    retry_instructions: ?struct {
        base: []const u8,
        refresh: *const fn (?*anyopaque, std.mem.Allocator, []const u8) anyerror![]const u8,
    } = null,
    on_search: ?*const fn (?*anyopaque, []const u8) void = null,
    on_reasoning: ?*const fn (ctx: ?*anyopaque, delta: []const u8) void = null,
    on_text: ?*const fn (ctx: ?*anyopaque, delta: []const u8) void = null,
};

/// Cancellation token for an in-flight stream. `trigger` aborts a blocked
/// socket read by shutting the connection down.
const RetryState = enum(u8) { idle, pending, cancelled };
pub const Cancel = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    flag: std.atomic.Value(bool) = .init(false),
    // A retry can be cancelled without poisoning the next turn or rejecting
    // a pending approval. Only a request already in its retry loop is eligible.
    retry_state: std.atomic.Value(RetryState) = .init(.idle),
    fd: ?std.posix.fd_t = null,

    pub fn init(io: std.Io) Cancel {
        return .{ .io = io };
    }

    pub fn isSet(self: *Cancel) bool {
        return self.flag.load(.acquire) or self.retry_state.load(.acquire) == .cancelled;
    }

    pub fn abortRetry(self: *Cancel) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.retry_state.cmpxchgStrong(.pending, .cancelled, .acq_rel, .acquire) != null) return false;
        if (self.fd) |fd| _ = std.c.shutdown(fd, 2);
        return true;
    }

    pub fn reset(self: *Cancel) void {
        self.flag.store(false, .release);
    }

    pub fn trigger(self: *Cancel) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.flag.store(true, .release);
        if (self.fd) |fd| _ = std.c.shutdown(fd, 2);
    }

    pub fn bind(self: *Cancel, fd: std.posix.fd_t) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.fd = fd;
        if (self.isSet()) _ = std.c.shutdown(fd, 2);
    }

    pub fn unbind(self: *Cancel) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.fd = null;
    }
};

pub const Request = struct {
    instructions: []const u8,
    /// Raw JSON Responses API input items, in order.
    items: []const []const u8,
    tool_schema: []const u8 = PTC_TOOL_SCHEMA_JSON,
    with_tools: bool = true,
    output_schema: ?[]const u8 = null,
    web_search: bool = false,
};

/// Streams one model response. Function calls are collected by `call_id`
/// (parallel calls are kept separate); text/reasoning deltas go to `hooks`.
/// Returns error.Cancelled when `cancel` fires.
pub fn stream(
    allocator: Allocator,
    io: std.Io,
    primary: Config,
    original: Request,
    hooks: Hooks,
    cancel: *Cancel,
) !Outcome {
    var episode: Episode = .{};
    const result = streamAttempts(allocator, io, primary, original, hooks, cancel, &episode);
    if (episode.count > 0) {
        const aborted = cancel.retry_state.swap(.idle, .acq_rel) == .cancelled;
        const stopped = aborted or cancel.flag.load(.acquire);
        const failure: ?[]const u8 = if (result) |outcome| switch (outcome) {
            .ok => null,
            .failed => |msg| msg,
        } else |err| @errorName(err);
        if (hooks.on_retry_progress) |cb| cb(hooks.ctx, .{
            .attempt = episode.count,
            .phase = if (stopped) .cancelled else if (failure == null) .succeeded else .failed,
            .error_message = if (stopped) "Retry cancelled" else failure,
            .restored_model = episode.restored_model,
        });
        if (aborted and !cancel.flag.load(.acquire)) {
            if (result) |outcome| {
                var owned = outcome;
                owned.deinit(allocator);
            } else |_| {}
            return .{ .failed = try allocator.dupe(u8, "Retry cancelled") };
        }
    }
    return result;
}

const Episode = struct {
    count: usize = 0,
    restored_model: ?[]const u8 = null,
};

fn streamAttempts(allocator: Allocator, io: std.Io, primary: Config, original: Request, hooks: Hooks, cancel: *Cancel, episode: *Episode) !Outcome {
    if (hooks.quota_reset_ms) |ptr| ptr.* = 0;
    if (!primary.hasCredential()) {
        if (primary.provider == .bedrock) return .{ .failed = try allocator.dupe(u8, "Bedrock requires AWS_BEARER_TOKEN_BEDROCK or AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY for the configured regional endpoint.") };
        const variable = primary.provider.keyVariable();
        return .{ .failed = try std.fmt.allocPrint(allocator, "No API key configured. Use /config or {s} to set one.", .{variable}) };
    }
    for (primary.api_key) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidKey;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var chain: failover.Chain = .{};
    var cfg = primary;
    var req = original;
    routes: while (true) {
        if (cancel.isSet()) return error.Cancelled;
        if (chain.total != 0) {
            if (hooks.retry_instructions) |live| req.instructions = try live.refresh(hooks.ctx, a, live.base);
        }
        const codex_account = if (cfg.codex) blk: {
            if (cfg.provider != .responses or !cfg.oauth or cfg.profile == null)
                return .{ .failed = try allocator.dupe(u8, "Codex requires a registered OAuth profile. Remove the API key override and log in to the profile.") };
            break :blk try cloud.codexAccountId(a, cfg.api_key);
        } else null;
        const url = try streamUrl(allocator, cfg);
        defer allocator.free(url);
        const payload = try switch (cfg.provider) {
            .responses => buildSessionPayload(allocator, cfg, req, hooks.session_id),
            .anthropic => anthropic.buildPayload(allocator, cfg, req),
            .chat_completions => chat.buildPayload(allocator, cfg, req),
            .google => google.buildPayload(allocator, cfg, req),
            .bedrock => bedrock.buildPayload(allocator, cfg, req),
        };
        defer allocator.free(payload);
        const use_key_header = !cfg.oauth and (cfg.provider == .anthropic or cfg.provider == .google or
            (cfg.provider == .responses and cloud.isAzure(cfg.base_url)));
        const bearer = if (use_key_header or cfg.api_key.len == 0) null else try allocator.print("Bearer {s}", .{cfg.api_key});
        defer if (bearer) |value| allocator.free(value);
        const uri = try std.Uri.parse(url);
        while (true) {
            if (cancel.isSet()) return error.Cancelled;
            var attempt: retry.Attempt = .{};
            var result = streamOnce(allocator, io, cfg, uri, payload, bearer, codex_account, hooks, cancel, &attempt);
            if (result) |*outcome| {
                if (outcome.* == .ok and !cancel.isSet()) {
                    errdefer outcome.deinit(allocator);
                    if (chain.index != 0) outcome.ok.served_by = .{
                        .provider = cfg.provider,
                        .base_url = try allocator.dupe(u8, cfg.base_url),
                        .tier = cfg.tier,
                    };
                    // Anthropic native records have no issuing endpoint tag.
                    // Keep only the portable answer and calls from a backup.
                    if (chain.index != 0 and cfg.provider == .anthropic) {
                        if (outcome.ok.native_history) |item| allocator.free(item);
                        outcome.ok.native_history = null;
                    }
                    return outcome.*;
                }
                if (outcome.* == .failed) {
                    attempt.classifyFailure(outcome.failed);
                    retry.redact(outcome.failed, cfg.api_key);
                    if (codex_account) |account| retry.redact(outcome.failed, account);
                    if (aws.Credentials.fromEnv(cfg.bedrock_env)) |creds| {
                        retry.redact(outcome.failed, creds.access_key_id);
                        retry.redact(outcome.failed, creds.session_token orelse "");
                    }
                }
            } else |err| {
                attempt.transient = retry.network(err);
            }
            // A provider can report usage before a failed read or cancellation.
            // Successful attempts are charged once by the caller instead.
            if (attempt.reported) |usage| if (hooks.on_failed_usage) |charge| charge(hooks.ctx, cfg, usage);
            if (cancel.isSet()) {
                if (result) |*outcome| outcome.deinit(allocator) else |_| {}
                return error.Cancelled;
            }
            if (!primary.auto_retry or !attempt.transient or attempt.tool_seen) return result;
            if (chain.total == 0) {
                if (hooks.failover_home) |home| {
                    chain = failover.Chain.load(a, io, home, primary, original) catch |err| blk: {
                        std.log.warn("Ignoring unavailable provider failover settings ({s})", .{@errorName(err)});
                        break :blk .{};
                    };
                }
            }
            const action = chain.next(attempt, hooks, io);
            if (action == .stop) return result;
            if (hooks.on_retry_progress) |cb| {
                if (episode.count == 0) cancel.retry_state.store(.pending, .release);
                episode.count += 1;
                const detail = if (result) |outcome| outcome.failed else |err| @errorName(err);
                var progress: RetryProgress = .{ .attempt = episode.count, .phase = .waiting, .error_message = detail };
                switch (action) {
                    .wait => |delay| {
                        progress.max_attempts = delay.limit - 1;
                        progress.delay_ms = delay.ms;
                    },
                    .backup => |backup| {
                        progress.max_attempts = chain.backups.len;
                        progress.delay_ms = 0;
                        progress.backup_model = backup.profile;
                        episode.restored_model = primary.profile;
                    },
                    .stop => unreachable,
                }
                cb(hooks.ctx, progress);
            }
            if (result) |*outcome| outcome.deinit(allocator) else |_| {}
            switch (action) {
                .stop => unreachable,
                .wait => |delay| {
                    try delay.run(hooks, cancel);
                    if (hooks.retry_instructions != null) continue :routes;
                },
                .backup => |backup| {
                    if (cancel.isSet()) return error.Cancelled;
                    if (chain.index == 1) req = try failover.portable(a, original);
                    cfg = backup;
                    if (hooks.on_retry) |cb| cb(hooks.ctx, try a.print("Switching to backup profile {s} for the same model.", .{cfg.profile.?}));
                    continue :routes;
                },
            }
        }
    }
}

fn streamUrl(a: Allocator, cfg: Config) ![]u8 {
    const base = std.mem.trimEnd(u8, cfg.base_url, "/");
    const path: []const u8 = switch (cfg.provider) {
        .responses => if (cloud.isAzure(base)) return cloud.azureUrl(a, base, "responses") else "responses",
        .anthropic => "messages",
        .chat_completions => chat.streamPath(cfg),
        .google => return cloud.googleUrl(a, base, cfg.model),
        .bedrock => return bedrock.streamUrl(a, base, cfg.model),
    };
    return std.fmt.allocPrint(a, "{s}/{s}", .{ base, path });
}

// The immutable input items are the retry boundary. No calls escape a failed
// attempt, and a subsequent model step never reruns a previous tool result.
fn streamOnce(
    allocator: Allocator,
    io: std.Io,
    cfg: Config,
    uri: std.Uri,
    payload: []const u8,
    bearer: ?[]const u8,
    codex_account: ?[]const u8,
    hooks: Hooks,
    cancel: *Cancel,
    attempt: *retry.Attempt,
) !Outcome {
    const mode = if (cfg.transport) |setting| setting.load(.acquire) else Transport.auto;
    if (codex_account != null and mode != .sse) {
        if (try websocket.stream(allocator, io, cfg, uri, payload, bearer.?, codex_account.?, hooks, cancel, attempt, mode)) |outcome| return outcome;
        if (cancel.isSet()) return error.Cancelled;
    } else if (hooks.codex_socket) |cache| cache.clear();

    const accept: std.http.Header = .{ .name = "Accept", .value = "text/event-stream" };
    const native_headers = [_]std.http.Header{ accept, .{ .name = "x-api-key", .value = cfg.api_key }, .{ .name = "anthropic-version", .value = anthropic_version } };

    // A private client per request: requests from different sessions never
    // share a pooled connection, so aborting one stream cannot affect another.
    var http_client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer http_client.deinit();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const signed: ?aws.Signed = if (cfg.provider == .bedrock and bearer == null)
        try aws.sign(arena.allocator(), io, aws.Credentials.fromEnv(cfg.bedrock_env) orelse return error.MissingBedrockCredentials, uri, payload)
    else
        null;
    const authorization = if (signed) |sig| sig.authorization else bearer;
    var request = try http_client.request(.POST, uri, .{
        .headers = .{
            .authorization = if (authorization) |value| .{ .override = value } else .omit,
            .user_agent = if (codex_account != null) .{ .override = "pylon" } else .default,
            .content_type = .{ .override = "application/json" },
        },
        .extra_headers = switch (cfg.provider) {
            .anthropic => if (cfg.oauth) &.{ accept, native_headers[2] } else &native_headers,
            .bedrock => if (signed) |sig| sig.headers else &.{.{ .name = "accept", .value = "application/vnd.amazon.eventstream" }},
            .google => if (cfg.oauth) &.{accept} else &.{ accept, .{ .name = "x-goog-api-key", .value = cfg.api_key } },
            .responses => if (codex_account) |account|
                try cloud.codexHeaders(arena.allocator(), account, hooks.session_id)
            else if (bearer != null)
                &.{accept}
            else
                &.{ accept, .{ .name = "api-key", .value = cfg.api_key } },
            .chat_completions => if (chat.mistralAffinity(cfg, hooks)) |id|
                &.{ accept, .{ .name = "x-affinity", .value = id } }
            else
                &.{accept},
        },
        .redirect_behavior = .unhandled,
        .keep_alive = false,
    });
    defer request.deinit();
    if (hooks.semantic) |semantic| request.extra_headers = try semantic.headers(arena.allocator(), io, payload, request.extra_headers);

    if (request.connection) |conn| cancel.bind(conn.stream_reader.stream.socket.handle);
    defer cancel.unbind();

    request.transfer_encoding = .{ .content_length = payload.len };
    var body_w = try request.sendBodyUnflushed(&.{});
    try body_w.writer.writeAll(payload);
    try body_w.end();
    try request.connection.?.flush();

    var redirect_buf: [4096]u8 = undefined;
    var resp = try request.receiveHead(&redirect_buf);
    attempt.headers(resp.head, io);
    var transfer_buf: [16 * 1024]u8 = undefined;
    const decompress_buf = try allocator.alloc(u8, resp.head.content_encoding.minBufferCapacity());
    defer allocator.free(decompress_buf);
    var decompress: std.http.Decompress = undefined;
    const body_reader = resp.readerDecompressing(&transfer_buf, &decompress, decompress_buf);

    if (resp.head.status != .ok) {
        const status = @backingInt(resp.head.status);
        attempt.transient = retry.status(status);
        const err_body = body_reader.allocRemaining(allocator, .limited(64 * 1024)) catch try allocator.dupe(u8, "");
        defer allocator.free(err_body);
        if (cfg.provider == .responses or cfg.provider == .chat_completions) {
            recordHttpError(allocator, cfg, err_body, attempt, std.Io.Clock.real.now(io).toMilliseconds());
        }
        if (status == 429) {
            if (attempt.after_ms) |ms| return .{ .failed = try allocator.print("HTTP 429: {s} (retryAfterMs={d})", .{ err_body, ms }) };
        }
        return .{ .failed = try std.fmt.allocPrint(allocator, "HTTP {d}: {s}", .{ status, err_body }) };
    }

    return switch (cfg.provider) {
        .responses => readResponses(allocator, cfg, body_reader, hooks, cancel, attempt),
        .anthropic => anthropic.readAttempt(allocator, body_reader, hooks, cancel, attempt),
        .chat_completions => chat.readAttemptForConfig(allocator, cfg, body_reader, hooks, cancel, attempt),
        .google => google.readAttemptForConfig(allocator, cfg, body_reader, hooks, cancel, attempt),
        .bedrock => bedrock.readAttempt(allocator, cfg, body_reader, hooks, cancel, attempt),
    };
}

fn responseUsage(cfg: Config, response: std.json.ObjectMap) Meter {
    var counts = Meter.responses(response);
    if (cfg.codex and (counts.service_tier == null or counts.service_tier == .default) and
        (cfg.tier == .priority or cfg.tier == .flex)) counts.service_tier = cfg.tier;
    return counts;
}

fn recordHttpError(a: Allocator, cfg: Config, raw: []const u8, attempt: *retry.Attempt, now_ms: i64) void {
    var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const obj = frames.getObjectField(parsed.value.object, "response") orelse parsed.value.object;
    var counts: Meter = .{};
    if (cfg.provider == .chat_completions) chat.mergeUsage(&counts, obj) else counts = responseUsage(cfg, obj);
    if (counts.input_tokens != null or counts.output_tokens != null) attempt.reported = counts;
    if (!cfg.codex or attempt.http_status != 429) return;
    // Codex reports an absolute reset in Unix seconds. Honor both server floors.
    const detail = frames.getObjectField(obj, "error") orelse return;
    const reset = frames.getIntField(detail, "resets_at") orelse return;
    const delay: u32 = @intCast(std.math.clamp(reset *| 1000 -| now_ms, 0, std.math.maxInt(u32)));
    attempt.after_ms = @max(attempt.after_ms orelse 0, delay);
}

fn readResponses(
    allocator: Allocator,
    cfg: Config,
    body_reader: *std.Io.Reader,
    hooks: Hooks,
    cancel: *Cancel,
    attempt: *retry.Attempt,
) !Outcome {
    var collector = Collector.init(allocator);
    defer collector.deinit();
    collector.cfg = cfg;
    collector.attempt = attempt;

    var sse = SseReader.init(allocator, body_reader);
    defer sse.deinit();
    while (true) {
        if (cancel.isSet()) return error.Cancelled;
        const maybe_ev = try sse.next();
        if (cancel.isSet()) return error.Cancelled;
        const ev = maybe_ev orelse break;
        if (std.mem.eql(u8, ev.data, "[DONE]")) {
            // Codex requires a terminal response event before releasing calls.
            if (!cfg.codex) collector.finished = true;
            break;
        }
        if (try collector.handle(ev.data, hooks)) |failure| return .{ .failed = failure };
        if (collector.finished) break;
    }
    if (cancel.isSet()) return error.Cancelled;
    if (!collector.finished) {
        attempt.transient = true;
        return .{ .failed = try allocator.dupe(u8, "LLM stream ended before the response completed (connection closed or timed out). Partial output was discarded; try again.") };
    }
    return .{ .ok = try collector.finish() };
}

fn buildPayload(allocator: Allocator, cfg: Config, req: Request) ![]u8 {
    return buildSessionPayload(allocator, cfg, req, null);
}

fn buildSessionPayload(allocator: Allocator, cfg: Config, req: Request, session_id: ?[]const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"model\":");
    // Keep the logical model for history compatibility, failover and billing.
    const model = if (cloud.isAzure(cfg.base_url)) cloud.deployment(cfg.model, cloud.envValue(null, "AZURE_OPENAI_DEPLOYMENT_NAME_MAP")) else cfg.model;
    try frames.writeJsonString(w, model);
    if (cfg.tier != .auto) {
        try w.writeAll(",\"service_tier\":");
        try frames.writeJsonString(w, @tagName(cfg.tier));
    }
    const none = std.mem.eql(u8, cfg.reasoning_effort, "none");
    if (!std.mem.eql(u8, cfg.reasoning_effort, "default") and !(cfg.codex and none and cloud.omitCodexNone(cfg.base_url, cfg.model))) {
        try w.writeAll(",\"reasoning\":{\"effort\":");
        try frames.writeJsonString(w, cfg.reasoning_effort);
        if (cfg.codex or !none) {
            try w.writeAll(",\"summary\":\"auto\"");
        }
        try w.writeByte('}');
    }
    const guidance = if (cfg.codex and req.instructions.len == 0) "You are a helpful assistant." else req.instructions;
    if (cfg.codex and std.ascii.startsWithIgnoreCase(cfg.model, "gpt-6.2")) {
        // Put reusable instructions ahead of the cache breakpoint on GPT-6.2.
        const first = try std.json.Stringify.valueAlloc(allocator, .{
            .role = "developer",
            .content = .{.{ .type = "input_text", .text = guidance }},
        }, .{});
        defer allocator.free(first);
        const items = try allocator.alloc([]const u8, 1 + req.items.len);
        defer allocator.free(items);
        items[0] = first;
        @memcpy(items[1..], req.items);
        try w.writeAll(",\"input\":");
        try writeInput(w, cfg, items);
    } else {
        try w.writeAll(",\"instructions\":");
        try frames.writeJsonString(w, guidance);
        try w.writeAll(",\"input\":");
        try writeInput(w, cfg, req.items);
    }
    try w.writeAll(",\"stream\":true,\"store\":false,\"include\":[\"reasoning.encrypted_content\"]");
    if (cfg.codex) {
        if (session_id) |id| {
            try w.writeAll(",\"prompt_cache_key\":");
            try frames.writeJsonString(w, id);
        }
        try w.writeAll(",\"tool_choice\":\"auto\"");
    }
    if (req.with_tools or cfg.codex) try w.writeAll(",\"parallel_tool_calls\":true");
    if (req.with_tools) {
        try w.writeAll(",\"tools\":");
        if (req.web_search) {
            const array = std.mem.trim(u8, req.tool_schema, " \r\n\t");
            if (array.len < 2 or array[0] != '[' or array[array.len - 1] != ']') return error.InvalidToolSchema;
            const tools = std.mem.trim(u8, array[1 .. array.len - 1], " \r\n\t");
            try w.writeByte('[');
            if (tools.len != 0) {
                try w.writeAll(tools);
                try w.writeByte(',');
            }
            try w.writeAll("{\"type\":\"web_search\",\"external_web_access\":true}]");
        } else try w.writeAll(req.tool_schema);
    }
    if (cfg.codex or req.output_schema != null) {
        try w.writeAll(",\"text\":{");
        if (cfg.codex) try w.writeAll("\"verbosity\":\"low\"");
        if (req.output_schema) |schema| {
            if (cfg.codex) try w.writeByte(',');
            try w.writeAll("\"format\":{\"type\":\"json_schema\",\"name\":\"result\",\"strict\":true,\"schema\":");
            try w.writeAll(schema);
            try w.writeByte('}');
        }
        try w.writeByte('}');
    }
    try w.writeByte('}');
    return out.toOwnedSlice();
}

/// Accumulates Responses API stream events into a TurnResult.
pub const Collector = struct {
    allocator: Allocator,
    cfg: Config = .{ .model = "", .base_url = "", .api_key = "" },
    attempt: ?*retry.Attempt = null,
    output: history.Output,
    reasoning: std.Io.Writer.Allocating,
    tool_stop: bool = false,
    meter: Meter = .{},
    /// Set by response.completed (or a `[DONE]` sentinel). A stream that ends
    /// without it was cut off and must not count as an answer. response.incomplete
    /// is a provider-reported truncation, so it fails the turn instead.
    finished: bool = false,

    pub fn init(allocator: Allocator) Collector {
        return .{ .allocator = allocator, .output = .init(allocator), .reasoning = .init(allocator) };
    }

    pub fn deinit(self: *Collector) void {
        self.output.arena.deinit();
        self.reasoning.deinit();
    }

    /// Returns an owned failure message when the stream reports an error.
    fn handle(self: *Collector, data: []const u8, hooks: Hooks) !?[]u8 {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, data, .{}) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (self.attempt) |attempt| attempt.transient = true;
            return try self.allocator.dupe(u8, "Invalid Responses SSE data. Partial output was discarded.");
        };
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        return self.handleObject(data, parsed.value.object, hooks);
    }

    pub fn handleObject(self: *Collector, data: []const u8, obj: std.json.ObjectMap, hooks: Hooks) !?[]u8 {
        const ev_type = frames.getStringField(obj, "type") orelse "";

        if (std.mem.eql(u8, ev_type, "response.output_text.delta")) {
            if (frames.getStringField(obj, "delta")) |d| {
                try self.output.delta(obj, .message, "delta", false);
                if (hooks.on_text) |cb| cb(hooks.ctx, d);
            }
        } else if (std.mem.eql(u8, ev_type, "response.output_text.done")) {
            if (frames.getStringField(obj, "text") != null) try self.output.delta(obj, .message, "text", true);
        } else if (std.mem.eql(u8, ev_type, "response.reasoning_summary_part.added")) {
            const written = self.reasoning.written();
            if (written.len > 0 and written[written.len - 1] != '\n') {
                try self.reasoning.writer.writeAll("\n\n");
                if (hooks.on_reasoning) |cb| cb(hooks.ctx, "\n\n");
            }
        } else if (std.mem.eql(u8, ev_type, "response.reasoning_summary_text.delta") or
            std.mem.eql(u8, ev_type, "response.reasoning_text.delta"))
        {
            if (frames.getStringField(obj, "delta")) |d| {
                try self.reasoning.writer.writeAll(d);
                if (hooks.on_reasoning) |cb| cb(hooks.ctx, d);
            }
        } else if (std.mem.eql(u8, ev_type, "response.reasoning_summary_text.done")) {
            if (self.reasoning.written().len == 0) {
                if (frames.getStringField(obj, "text")) |t| try self.reasoning.writer.writeAll(t);
            }
        } else if (std.mem.eql(u8, ev_type, "response.output_item.added") or
            std.mem.eql(u8, ev_type, "response.output_item.done"))
        {
            const item = frames.getObjectField(obj, "item") orelse return null;
            const item_type = frames.getStringField(item, "type") orelse "";
            const is_done = std.mem.eql(u8, ev_type, "response.output_item.done");
            try self.output.snapshot(data, false, is_done);
            if (std.mem.eql(u8, item_type, "web_search_call") or std.mem.eql(u8, item_type, "function_call")) {
                if (self.attempt) |attempt| attempt.tool_seen = true;
            }
            if (is_done and std.mem.eql(u8, item_type, "web_search_call")) {
                if (hooks.on_search) |cb| {
                    const action = frames.getObjectField(item, "action");
                    cb(hooks.ctx, if (action) |ac| frames.getStringField(ac, "query") orelse "Web search" else "Web search");
                }
            }
            if (is_done and std.mem.eql(u8, item_type, "message")) {
                if (item.get("content")) |parts| if (parts == .array) {
                    for (parts.array.items) |part| {
                        if (part != .object) continue;
                        const annotations = part.object.get("annotations") orelse continue;
                        if (annotations == .array) for (annotations.array.items) |note| {
                            if (note != .object) continue;
                            if (frames.getStringField(note.object, "url")) |url| if (hooks.on_search) |cb| cb(hooks.ctx, url);
                        };
                    }
                };
            }
        } else if (std.mem.eql(u8, ev_type, "response.function_call_arguments.delta")) {
            if (self.attempt) |attempt| attempt.tool_seen = true;
            try self.output.delta(obj, .function_call, "delta", false);
        } else if (std.mem.eql(u8, ev_type, "response.function_call_arguments.done")) {
            if (self.attempt) |attempt| attempt.tool_seen = true;
            if (frames.getStringField(obj, "arguments") != null) try self.output.delta(obj, .function_call, "arguments", true);
        } else if (std.mem.eql(u8, ev_type, "response.completed") or std.mem.eql(u8, ev_type, "response.incomplete") or
            (self.cfg.codex and std.mem.eql(u8, ev_type, "response.done")))
        {
            const response = frames.getObjectField(obj, "response") orelse obj;
            self.meter = responseUsage(self.cfg, response);
            if (self.attempt) |attempt| {
                if (frames.getObjectField(response, "usage") != null) attempt.reported = self.meter;
            }
            const status = frames.getStringField(response, "status") orelse "";
            const incomplete_details = frames.getObjectField(response, "incomplete_details");
            const reason = (if (incomplete_details) |d| frames.getStringField(d, "reason") else null) orelse
                frames.getStringField(response, "finish_reason") orelse frames.getStringField(response, "stop_reason") orelse "";
            if (isOutputLimit(reason)) return try outputLimitMessage(self.allocator, reason);
            if (std.mem.eql(u8, ev_type, "response.incomplete") or std.mem.eql(u8, status, "incomplete")) {
                return try std.fmt.allocPrint(self.allocator, "LLM response was truncated by the provider ({s}). Partial output was discarded.", .{if (reason.len > 0) reason else "response.incomplete"});
            }
            if (std.mem.eql(u8, status, "failed") or std.mem.eql(u8, status, "cancelled") or
                std.mem.eql(u8, reason, "content_filter") or std.mem.eql(u8, reason, "refusal"))
            {
                const detail = frames.getObjectField(response, "error") orelse response;
                return try std.fmt.allocPrint(self.allocator, "Provider stopped the response: {s}", .{
                    frames.getStringField(detail, "message") orelse if (reason.len != 0) reason else status,
                });
            }
            self.tool_stop = std.mem.eql(u8, reason, "tool_calls") or std.mem.eql(u8, reason, "tool_use");
            self.finished = true;
            try self.output.snapshot(data, true, true);
        } else if (std.mem.eql(u8, ev_type, "response.failed") or std.mem.eql(u8, ev_type, "error")) {
            const r = frames.getObjectField(obj, "response") orelse obj;
            const detail = frames.getObjectField(r, "error") orelse r;
            if (self.attempt) |attempt| {
                attempt.providerError(detail);
                if (frames.getObjectField(r, "usage") != null) attempt.reported = responseUsage(self.cfg, r);
            }
            if (frames.getStringField(detail, "code")) |code| {
                if (frames.getStringField(detail, "message")) |message|
                    return try std.fmt.allocPrint(self.allocator, "{s}: {s}", .{ code, message });
            }
            return try self.allocator.dupe(u8, frames.getStringField(detail, "message") orelse frames.getStringField(detail, "code") orelse ev_type);
        }
        return null;
    }

    pub fn finish(self: *Collector) !TurnResult {
        var result: TurnResult = .{
            .text = &.{},
            .tool_activity = self.tool_stop,
            .reasoning = try self.reasoning.toOwnedSlice(),
            .calls = .empty,
        };
        inline for (comptime std.meta.fieldNames(Meter)) |name| @field(result, name) = @field(self.meter, name);
        errdefer result.deinit(self.allocator);
        try self.output.finish(self.allocator, self.cfg, &result);
        return result;
    }
};

test "Codex Responses preserves schema and session cache fields and omits unsupported none only on the native host" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg: Config = .{
        .codex = true,
        .oauth = true,
        .profile = "registered",
        .model = "gpt-6.2-sol",
        .base_url = "https://chatgpt.com/backend-api/codex",
        .api_key = "",
        .reasoning_effort = "none",
    };
    const req: Request = .{
        .instructions = "guide",
        .items = &.{"{\"role\":\"user\",\"content\":\"hello\"}"},
        .output_schema = "{\"type\":\"object\"}",
    };
    const payload = try buildSessionPayload(a, cfg, req, "session-test");
    const obj = (try std.json.parseFromSliceLeaky(std.json.Value, a, payload, .{})).object;
    try std.testing.expect(!obj.contains("instructions") and !obj.contains("reasoning"));
    const input = obj.get("input").?.array.items;
    try std.testing.expectEqualStrings("developer", input[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("guide", input[0].object.get("content").?.array.items[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("user", input[1].object.get("role").?.string);
    try std.testing.expectEqualStrings("session-test", obj.get("prompt_cache_key").?.string);
    const text = obj.get("text").?.object;
    try std.testing.expectEqualStrings("low", text.get("verbosity").?.string);
    try std.testing.expectEqualStrings("json_schema", text.get("format").?.object.get("type").?.string);
    cfg.base_url = "https://example.org/codex";
    const custom = (try std.json.parseFromSliceLeaky(std.json.Value, a, try buildPayload(a, cfg, req), .{})).object;
    try std.testing.expectEqualStrings("none", custom.get("reasoning").?.object.get("effort").?.string);
    try std.testing.expect(!custom.contains("prompt_cache_key"));
}

test "Codex Responses maps response.done, preserves tier and refuses unfinished calls" {
    const a = std.testing.allocator;
    var cancel = Cancel.init(std.testing.io);
    var input = std.Io.Reader.fixed(
        \\data: {"type":"response.done","response":{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"yes"}]}],"usage":{"input_tokens":18,"output_tokens":2},"service_tier":"default"}}
    );
    const cfg: Config = .{ .codex = true, .model = "local", .base_url = "https://example.org/codex", .api_key = "", .tier = .priority };
    var attempt: retry.Attempt = .{};
    var result = try readResponses(a, cfg, &input, .{}, &cancel, &attempt);
    defer result.deinit(a);
    try std.testing.expect(result == .ok);
    try std.testing.expectEqualStrings("yes", result.ok.text);
    try std.testing.expectEqual(ServiceTier.priority, result.ok.service_tier.?);
    try std.testing.expectEqual(18, result.ok.input_tokens.?);
    var partial = std.Io.Reader.fixed(
        \\data: {"type":"response.output_item.done","item":{"type":"function_call","call_id":"c1","name":"python_repl","arguments":"{}"}}
        \\
        \\data: [DONE]
    );
    attempt = .{};
    var failed = try readResponses(a, cfg, &partial, .{}, &cancel, &attempt);
    defer failed.deinit(a);
    try std.testing.expect(failed == .failed and !attempt.canRetry(0));
}

test "Codex Responses 429 respects both reset times and preserves failed usage without affecting other routes" {
    const a = std.testing.allocator;
    var cfg: Config = .{ .codex = true, .model = "local", .base_url = "https://example.org/codex", .api_key = "", .tier = .flex };
    const raw =
        \\{"error":{"type":"usage_limit_reached","resets_at":120},"usage":{"input_tokens":8},"service_tier":"default"}
    ;
    var attempt: retry.Attempt = .{ .http_status = 429, .after_ms = 1_000 };
    recordHttpError(a, cfg, raw, &attempt, 100_500);
    try std.testing.expectEqual(19_500, attempt.quotaReset().?);
    try std.testing.expectEqual(8, attempt.reported.?.input_tokens.?);
    try std.testing.expect(attempt.reported.?.output_tokens == null);
    try std.testing.expectEqual(ServiceTier.flex, attempt.reported.?.service_tier.?);
    attempt.after_ms = 45_000;
    recordHttpError(a, cfg, raw, &attempt, 100_500);
    try std.testing.expectEqual(45_000, attempt.quotaReset().?);
    attempt = .{ .http_status = 401 };
    recordHttpError(a, cfg, raw, &attempt, 100_500);
    try std.testing.expect(attempt.after_ms == null);
    cfg.codex = false;
    attempt = .{ .http_status = 429 };
    recordHttpError(a, cfg, raw, &attempt, 100_500);
    try std.testing.expect(attempt.after_ms == null);
    try std.testing.expectEqual(ServiceTier.default, attempt.reported.?.service_tier.?);
}

test "Responses payload encodes configured reasoning effort" {
    const a = std.testing.allocator;
    var cfg: Config = .{ .model = "model", .base_url = "", .api_key = "" };
    for ([_][]const u8{ "default", "none", "xhigh", "max", "ultra" }) |effort| {
        cfg.reasoning_effort = effort;
        const payload = try buildPayload(a, cfg, .{ .instructions = "", .items = &.{} });
        defer a.free(payload);
        var parsed = try std.json.parseFromSlice(std.json.Value, a, payload, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        if (std.mem.eql(u8, effort, "default")) {
            try std.testing.expect(!obj.contains("reasoning"));
        } else {
            const reasoning = frames.getObjectField(obj, "reasoning").?;
            try std.testing.expectEqualStrings(effort, frames.getStringField(reasoning, "effort").?);
            if (std.mem.eql(u8, effort, "none")) {
                try std.testing.expect(!reasoning.contains("summary"));
            } else {
                try std.testing.expectEqualStrings("auto", frames.getStringField(reasoning, "summary").?);
            }
        }
    }
}

test "Collector collects reasoning deltas, part breaks, and output_item fallback" {
    const alloc = std.testing.allocator;
    var streamed = std.ArrayList(u8).empty;
    defer streamed.deinit(alloc);
    const Ctx = struct {
        buf: *std.ArrayList(u8),
        a: Allocator,
        fn onReasoning(ptr: ?*anyopaque, delta: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            self.buf.appendSlice(self.a, delta) catch unreachable;
        }
    };
    var hook_ctx: Ctx = .{ .buf = &streamed, .a = alloc };

    var c = Collector.init(alloc);
    defer c.deinit();
    const events = [_][]const u8{
        \\{"type":"response.reasoning_summary_part.added"}
        ,
        \\{"type":"response.reasoning_summary_text.delta","delta":"First part"}
        ,
        \\{"type":"response.reasoning_summary_part.added"}
        ,
        \\{"type":"response.reasoning_text.delta","delta":"Second part"}
        ,
        \\{"type":"response.completed","response":{}}
    };
    for (events) |e| try std.testing.expectEqual(@as(?[]u8, null), try c.handle(e, .{ .ctx = &hook_ctx, .on_reasoning = Ctx.onReasoning }));
    var r = try c.finish();
    defer r.deinit(alloc);
    try std.testing.expectEqualStrings("First part\n\nSecond part", r.reasoning);
    try std.testing.expectEqualStrings("First part\n\nSecond part", streamed.items);

    var fallback = Collector.init(alloc);
    defer fallback.deinit();
    const fallback_events = [_][]const u8{
        \\{"type":"response.output_item.done","item":{"type":"reasoning","summary":[{"type":"summary_text","text":"Alpha"},{"type":"summary_text","text":"Beta"}]}}
        ,
        \\{"type":"response.completed","response":{}}
    };
    for (fallback_events) |e| try std.testing.expectEqual(@as(?[]u8, null), try fallback.handle(e, .{}));
    var r2 = try fallback.finish();
    defer r2.deinit(alloc);
    try std.testing.expectEqualStrings("Alpha\n\nBeta", r2.reasoning);
}

test "Collector keeps parallel function calls separate and reads usage" {
    const alloc = std.testing.allocator;
    var c = Collector.init(alloc);
    defer c.deinit();
    const events = [_][]const u8{
        \\{"type":"response.output_item.added","item":{"type":"function_call","id":"fc_1","call_id":"call_a","name":"python_repl","arguments":""}}
        ,
        \\{"type":"response.output_item.added","item":{"type":"function_call","id":"fc_2","call_id":"call_b","name":"python_repl","arguments":""}}
        ,
        \\{"type":"response.function_call_arguments.delta","item_id":"fc_1","delta":"{\"code\":"}
        ,
        \\{"type":"response.function_call_arguments.delta","item_id":"fc_2","delta":"{\"code\":\"2\"}"}
        ,
        \\{"type":"response.function_call_arguments.delta","item_id":"fc_1","delta":"\"1\"}"}
        ,
        \\{"type":"response.output_text.delta","delta":"hi"}
        ,
        \\{"type":"response.completed","response":{"usage":{"input_tokens":12,"output_tokens":5,"input_tokens_details":{"cached_tokens":9}}}}
    };
    for (events) |e| try std.testing.expectEqual(@as(?[]u8, null), try c.handle(e, .{}));
    var r = try c.finish();
    defer r.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), r.calls.items.len);
    try std.testing.expectEqualStrings("call_a", r.calls.items[0].call_id);
    try std.testing.expectEqualStrings("{\"code\":\"1\"}", r.calls.items[0].arguments);
    try std.testing.expectEqualStrings("{\"code\":\"2\"}", r.calls.items[1].arguments);
    try std.testing.expectEqualStrings("hi", r.text);
    try std.testing.expectEqual(@as(?u64, 12), r.input_tokens);
    try std.testing.expectEqual(@as(?u64, 9), r.cache_read_tokens);
    try std.testing.expectEqual(@as(?u64, null), r.cache_creation_tokens);
}

test "Collector distinguishes empty reasoning, commentary, local tools, hosted tools and final answers" {
    const a = std.testing.allocator;
    const Case = struct { items: []const u8, expected: TurnResult.Reply };
    for ([_]Case{
        .{ .items = "[]", .expected = .empty },
        .{ .items =
        \\[{"type":"reasoning","encrypted_content":"opaque","summary":[{"text":"still thinking"}]},{"type":"message","content":" \n\t　"}]
        , .expected = .empty },
        .{ .items =
        \\[{"type":"message","phase":"commentary","content":"Checking"},{"type":"message","phase":"final_answer","content":" "}]
        , .expected = .commentary },
        .{ .items =
        \\[{"type":"message","phase":"commentary","content":"Checking"},{"type":"function_call","name":"python_repl","call_id":"a","arguments":"{}"}]
        , .expected = .tool },
        .{ .items =
        \\[{"type":"web_search_call","id":"ws","status":"completed"}]
        , .expected = .missing_tool_result },
        .{ .items =
        \\[{"type":"message","phase":"final_answer","content":"4"}]
        , .expected = .answer },
        .{ .items =
        \\[{"type":"message","content":[{"type":"refusal","refusal":"I cannot fulfill that request."}]}]
        , .expected = .answer },
    }) |case| {
        var c = Collector.init(a);
        defer c.deinit();
        const frame = try std.mem.concat(a, u8, &.{ "{\"type\":\"response.completed\",\"response\":{\"output\":", case.items, "}}" });
        defer a.free(frame);
        try std.testing.expectEqual(null, try c.handle(frame, .{}));
        var result = try c.finish();
        defer result.deinit(a);
        try std.testing.expectEqual(case.expected, result.reply());
        if (case.expected == .commentary) try std.testing.expectEqualStrings("Checking", result.text);
    }
}

test "Collector only recovers clean stops and rejects partial calls" {
    const a = std.testing.allocator;
    for ([_][]const u8{
        \\{"type":"response.completed","response":{"status":"cancelled"}}
        ,
        \\{"type":"response.completed","response":{"status":"failed","error":{"message":"rejected"}}}
        ,
        \\{"type":"response.completed","response":{"finish_reason":"content_filter"}}
        ,
    }) |event| {
        var c = Collector.init(a);
        defer c.deinit();
        const failure = (try c.handle(event, .{})).?;
        defer a.free(failure);
        try std.testing.expect(!c.finished);
    }
    var stopped = Collector.init(a);
    defer stopped.deinit();
    try std.testing.expectEqual(null, try stopped.handle(
        \\{"type":"response.completed","response":{"finish_reason":"tool_calls","output":[]}}
    , .{}));
    var result = try stopped.finish();
    defer result.deinit(a);
    try std.testing.expectEqual(.missing_tool_result, result.reply());

    var partial = Collector.init(a);
    defer partial.deinit();
    try std.testing.expectEqual(null, try partial.handle(
        \\{"type":"response.completed","response":{"output":[{"type":"function_call","status":"incomplete","name":"python_repl","call_id":"x","arguments":"{}"}]}}
    , .{}));
    try std.testing.expectError(error.IncompleteToolCall, partial.finish());
}

test "provider replay never dispatches or retries calls cut off by an output token limit" {
    const a = std.testing.allocator;
    var cancel = Cancel.init(std.testing.io);
    const call =
        \\data: {"type":"response.output_item.done","item":{"type":"function_call","name":"python_repl","call_id":"x","arguments":"{}"}}
        \\
        \\
    ;
    const Case = struct { provider: Provider, events: []const u8, reason: []const u8 };
    for ([_]Case{
        .{ .provider = .responses, .events = call ++ "data: {\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}\n\n", .reason = "max_output_tokens" },
        .{ .provider = .responses, .events = "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}\n\n", .reason = "max_output_tokens" },
        .{ .provider = .responses, .events = "data: {\"type\":\"response.completed\",\"response\":{\"finish_reason\":\"length\"}}\n\n", .reason = "length" },
        .{ .provider = .anthropic, .events =
        \\data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"x","name":"python_repl","input":{}}}
        \\
        \\data: {"type":"content_block_stop","index":0}
        \\
        \\data: {"type":"message_delta","delta":{"stop_reason":"max_tokens"}}
        \\
        \\data: {"type":"message_stop"}
        \\
        , .reason = "max_tokens" },
    }) |case| {
        var reader: std.Io.Reader = .fixed(case.events);
        var attempt: retry.Attempt = .{};
        var result = if (case.provider == .responses)
            try readResponses(a, .{ .model = "mock", .base_url = "", .api_key = "" }, &reader, .{}, &cancel, &attempt)
        else
            try anthropic.readAttempt(a, &reader, .{}, &cancel, &attempt);
        defer result.deinit(a);
        try std.testing.expect(result == .failed);
        try std.testing.expect(std.mem.startsWith(u8, result.failed, "Model output was truncated at the output token limit ("));
        try std.testing.expect(std.mem.find(u8, result.failed, case.reason) != null);
        try std.testing.expect(!attempt.canRetry(0));
    }
}

test "Collector surfaces response.failed" {
    const alloc = std.testing.allocator;
    var c = Collector.init(alloc);
    defer c.deinit();
    const msg = (try c.handle(
        \\{"type":"response.failed","response":{"error":{"message":"quota"}}}
    , .{})).?;
    defer alloc.free(msg);
    try std.testing.expectEqualStrings("quota", msg);
}

test "Collector rejects response.incomplete instead of accepting a truncated answer" {
    const alloc = std.testing.allocator;
    for ([_]struct { event: []const u8, reason: []const u8 }{
        .{
            .event = "{\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}",
            .reason = "max_output_tokens",
        },
        .{ .event = "{\"type\":\"response.incomplete\",\"response\":{}}", .reason = "response.incomplete" },
    }) |case| {
        var c = Collector.init(alloc);
        defer c.deinit();
        const msg = (try c.handle(case.event, .{})).?;
        defer alloc.free(msg);
        try std.testing.expect(std.mem.indexOf(u8, msg, "truncated") != null);
        try std.testing.expect(std.mem.indexOf(u8, msg, case.reason) != null);
        // An incomplete response is not a completion, so a stream that also ends
        // without response.completed must still be treated as cut off.
        try std.testing.expect(!c.finished);
    }
}

test "Responses resumes a Messages session using its portable history and configured tier" {
    const a = std.testing.allocator;
    const payload = try buildPayload(a, .{ .model = "model", .base_url = "", .api_key = "", .tier = .priority }, .{
        .instructions = "test",
        .items = &.{
            "{\"type\":\"pylon_anthropic_content\",\"content\":[{\"type\":\"redacted_thinking\",\"data\":\"opaque\"}]}",
            "{\"role\":\"assistant\",\"content\":\"worked\"}",
            "{\"role\":\"user\",\"content\":\"continue\"}",
        },
    });
    defer a.free(payload);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, payload, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.object.get("input").?.array.items.len);
    try std.testing.expectEqualStrings("priority", frames.getStringField(parsed.value.object, "service_tier").?);
    try std.testing.expect(std.mem.indexOf(u8, payload, "opaque") == null);
}

test "Responses replay preserves phases, encrypted reasoning and search in output order without portable duplicates" {
    const a = std.testing.allocator;
    const cfg: Config = .{ .model = "model", .base_url = "http://example/v1", .api_key = "secret" };
    var c = Collector.init(a);
    defer c.deinit();
    c.cfg = cfg;
    const events = [_][]const u8{
        \\{"type":"response.output_item.added","output_index":1,"item":{"type":"message","id":"m","phase":"commentary","content":[]}}
        ,
        \\{"type":"response.output_text.delta","item_id":"m","delta":"checking"}
        ,
        \\{"type":"response.output_item.done","output_index":1,"item":{"type":"message","id":"m","content":[{"type":"output_text","text":"checking"}]}}
        ,
        \\{"type":"response.output_item.done","output_index":0,"item":{"type":"reasoning","id":"r","summary":[],"encrypted_content":"opaque"}}
        ,
        \\{"type":"response.output_item.done","output_index":2,"item":{"type":"web_search_call","id":"s","action":{"type":"search","query":"docs"}}}
        ,
        \\{"type":"response.output_item.done","output_index":3,"item":{"type":"function_call","id":"fc","call_id":"call","name":"python_repl","arguments":"{}"}}
        ,
        \\{"type":"response.output_text.delta","output_index":4,"item_id":"answer","delta":"finished"}
        ,
        \\{"type":"response.completed","response":{"output":[{"type":"reasoning","id":"r","encrypted_content":"opaque","summary":[]},{"type":"message","id":"m","content":[{"type":"output_text","text":"checking"}]},{"type":"web_search_call","id":"s","action":{"type":"search","query":"docs"}},{"type":"function_call","id":"fc","call_id":"call","name":"python_repl","arguments":"{}"},{"type":"message","id":"answer","phase":"final_answer","content":[{"type":"output_text","text":"finished"}]}]}}
    };
    for (events) |ev| try std.testing.expectEqual(null, try c.handle(ev, .{}));
    var result = try c.finish();
    defer result.deinit(a);
    try std.testing.expect(!result.commentary_only);
    try std.testing.expectEqualStrings("finished", result.text);
    try std.testing.expectEqual(1, result.calls.items.len);
    try std.testing.expect(isNativeHistory(result.native_history.?));
    try std.testing.expect(std.mem.find(u8, result.native_history.?, "secret") == null);
    const items = [_][]const u8{
        result.native_history.?,
        \\{"role":"assistant","content":"finished"}
        ,
        \\{"type":"function_call","call_id":"call","name":"python_repl","arguments":"{}"}
        ,
        \\{"type":"function_call_output","call_id":"call","output":"ok"}
        ,
        \\{"role":"assistant","content":"extra notice"}
    };
    const req: Request = .{ .instructions = "", .items = &items };
    const raw = try buildPayload(a, cfg, req);
    defer a.free(raw);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expect(!root.get("store").?.bool);
    try std.testing.expectEqualStrings("reasoning.encrypted_content", root.get("include").?.array.items[0].string);
    const input = root.get("input").?.array.items;
    try std.testing.expectEqual(7, input.len);
    try std.testing.expectEqualStrings("opaque", input[0].object.get("encrypted_content").?.string);
    try std.testing.expectEqualStrings("commentary", input[1].object.get("phase").?.string);
    try std.testing.expectEqualStrings("web_search_call", input[2].object.get("type").?.string);
    try std.testing.expectEqualStrings("call", input[3].object.get("call_id").?.string);
    try std.testing.expectEqualStrings("final_answer", input[4].object.get("phase").?.string);
    try std.testing.expectEqualStrings("function_call_output", input[5].object.get("type").?.string);
    try std.testing.expectEqualStrings("extra notice", input[6].object.get("content").?.string);
    var other = cfg;
    other.model = "other";
    const portable = try buildPayload(a, other, req);
    defer a.free(portable);
    try std.testing.expect(std.mem.find(u8, portable, "opaque") == null);
    try std.testing.expect(std.mem.find(u8, portable, items[1]) != null);
    const messages = try anthropic.buildPayload(a, other, req);
    defer a.free(messages);
    try std.testing.expect(std.mem.find(u8, messages, "opaque") == null);
    try std.testing.expect(std.mem.find(u8, messages, "finished") != null);
    try std.testing.expect(std.mem.find(u8, messages, "tool_result") != null);
}

test "Responses compaction skips only one adjacent summary and keeps it on switch" {
    const items = [_][]const u8{
        \\{"type":"pylon_responses_content","compaction":true,"items":[{"type":"compaction","encrypted_content":"opaque"}],"model":"m","base_url":"http://one/v1/"}
        ,
        \\{"role":"user","content":"summary"}
        ,
        \\{"role":"user","content":"next"}
    };
    const a = std.testing.allocator;
    var w: std.Io.Writer.Allocating = .init(a);
    defer w.deinit();
    var cfg: Config = .{ .model = "m", .base_url = "http://one/v1", .api_key = "" };
    try writeInput(&w.writer, cfg, &items);
    try std.testing.expectEqualStrings("[" ++ "{\"type\":\"compaction\",\"encrypted_content\":\"opaque\"}," ++ items[2] ++ "]", w.written());
    cfg.base_url = "http://two/v1";
    w.clearRetainingCapacity();
    try writeInput(&w.writer, cfg, &items);
    try std.testing.expectEqualStrings("[" ++ items[1] ++ "," ++ items[2] ++ "]", w.written());
    const messages = try anthropic.buildPayload(a, cfg, .{ .instructions = "", .items = &items });
    defer a.free(messages);
    try std.testing.expect(std.mem.find(u8, messages, "summary") != null);
    try std.testing.expect(std.mem.find(u8, messages, "opaque") == null);
}

test "Responses commentary-only snapshot and completed-only calls are actionable" {
    var c = Collector.init(std.testing.allocator);
    defer c.deinit();
    try std.testing.expectEqual(null, try c.handle(
        \\{"type":"response.completed","response":{"output":[{"type":"message","phase":"commentary","content":[{"type":"output_text","text":"working"}]},{"type":"function_call","call_id":"x","name":"python_repl","arguments":"{}"}]}}
    , .{}));
    var r = try c.finish();
    defer r.deinit(std.testing.allocator);
    try std.testing.expect(r.commentary_only);
    try std.testing.expectEqualStrings("working", r.text);
    try std.testing.expectEqualStrings("x", r.calls.items[0].call_id);
}

test "provider replay retry classifies interrupted streams and discards their results before dispatch" {
    const cfg: Config = .{ .model = "m", .base_url = "", .api_key = "" };
    const a = std.testing.allocator;
    var cancel = Cancel.init(std.testing.io);
    const Case = struct { provider: Provider, events: []const u8, retryable: bool };
    const partial = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"partial\"}\n\n";
    for ([_]Case{
        .{ .provider = .responses, .events = partial, .retryable = true },
        .{ .provider = .responses, .events = partial ++ "data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"server_error\",\"message\":\"busy\"}}}\n\n", .retryable = true },
        .{ .provider = .responses, .events = "data: {\"type\":\"response.incomplete\"}\n\n", .retryable = false },
        .{ .provider = .responses, .events = "data: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"call_id\":\"call\",\"name\":\"python_repl\"}}\n\n", .retryable = false },
        .{ .provider = .anthropic, .events = "data: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"busy\"}}\n\n", .retryable = true },
        .{ .provider = .anthropic, .events = "data: {\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"bad key\"}}\n\n", .retryable = false },
        .{ .provider = .anthropic, .events = "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"server_tool_use\"}}\n\n", .retryable = false },
    }) |case| {
        var reader: std.Io.Reader = .fixed(case.events);
        var attempt: retry.Attempt = .{};
        var result = if (case.provider == .responses)
            try readResponses(a, cfg, &reader, .{}, &cancel, &attempt)
        else
            try anthropic.readAttempt(a, &reader, .{}, &cancel, &attempt);
        defer result.deinit(a);
        try std.testing.expect(result == .failed);
        try std.testing.expectEqual(case.retryable, attempt.canRetry(0));
        try std.testing.expect(!attempt.canRetry(2));
    }
}

test "provider replay matches parallel calls by identity when done events arrive in reverse order" {
    const a = std.testing.allocator;
    var c = Collector.init(a);
    defer c.deinit();
    for ([_][]const u8{
        \\{"type":"response.output_item.done","item":{"type":"function_call","id":"b","call_id":"cb","name":"python_repl","arguments":"{}"}}
        ,
        \\{"type":"response.output_item.done","item":{"type":"function_call","id":"a","call_id":"ca","name":"python_repl","arguments":"{}"}}
        ,
        \\{"type":"response.completed","response":{"output":[{"type":"function_call","id":"a","call_id":"ca","name":"python_repl","arguments":"{}"},{"type":"function_call","id":"b","call_id":"cb","name":"python_repl","arguments":"{}"}]}}
    }) |event| try std.testing.expectEqual(null, try c.handle(event, .{}));
    var r = try c.finish();
    defer r.deinit(a);
    try std.testing.expectEqual(2, r.calls.items.len);
    try std.testing.expectEqualStrings("ca", r.calls.items[0].call_id);
    try std.testing.expectEqualStrings("cb", r.calls.items[1].call_id);
}

test "provider retry honors cancellation before opening the first connection" {
    var cancel = Cancel.init(std.testing.io);
    cancel.trigger();
    try std.testing.expectError(error.Cancelled, stream(std.testing.allocator, std.testing.io, .{
        .base_url = "http://127.0.0.1:1",
        .api_key = "test",
        .model = "mock",
    }, .{ .instructions = "", .items = &.{} }, .{}, &cancel));
}

test "provider failure retains reported usage without inventing missing tokens" {
    const a = std.testing.allocator;
    var attempt: retry.Attempt = .{};
    var c = Collector.init(a);
    defer c.deinit();
    c.attempt = &attempt;
    const failure = (try c.handle(
        \\{"type":"response.failed","response":{"error":{"message":"stopped"},"service_tier":"flex","usage":{"input_tokens":1000,"output_tokens":50,"input_tokens_details":{"cached_tokens":200,"cache_write_tokens":100}}}}
    , .{})).?;
    defer a.free(failure);
    try std.testing.expectEqualStrings("stopped", failure);
    const counts = attempt.reported.?;
    try std.testing.expectEqual(1000, counts.input_tokens.?);
    try std.testing.expectEqual(200, counts.cache_read_tokens.?);
    try std.testing.expectEqual(100, counts.cache_creation_tokens.?);
    try std.testing.expectEqual(.flex, counts.service_tier.?);
    attempt = .{};
    const no_usage = (try c.handle(
        \\{"type":"response.failed","response":{"error":{"message":"quota"}}}
    , .{})).?;
    defer a.free(no_usage);
    try std.testing.expect(attempt.reported == null);
}
