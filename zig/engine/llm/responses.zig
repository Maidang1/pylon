const std = @import("std");
const SseReader = @import("../../core/sse.zig");
const frames = @import("../../core/protocol/frames.zig");

const anthropic = @import("anthropic.zig");
const history = @import("responses_history.zig");
const retry = @import("provider_retry.zig");

pub fn isNativeHistory(item: []const u8) bool {
    return history.isResponses(item) or anthropic.isNativeHistory(item);
}

pub fn writeInput(w: *std.Io.Writer, cfg: Config, items: []const []const u8) !void {
    try history.writeInput(w, cfg, items);
}

const Allocator = std.mem.Allocator;

pub const PTC_TOOL_SCHEMA_JSON =
    \\[{
    \\  "type": "function",
    \\  "name": "python_repl",
    \\  "description": "Execute Python 3.12 code in a persistent async REPL with preloaded SDK modules: fs, edit, search, sh, rlm, skills, mcp, harness. Variables persist across calls. The value of a trailing expression is echoed like an interactive REPL.",
    \\  "parameters": {
    \\    "type": "object",
    \\    "properties": {
    \\      "code": { "type": "string", "description": "Python code (top-level await allowed) to execute." }
    \\    },
    \\    "required": ["code"]
    \\  }
    \\}]
;

pub const ServiceTier = enum { auto, default, flex, priority };

pub const anthropic_version = "2023-06-01";
pub const Provider = enum { responses, anthropic };

pub fn providerDefaults(provider: Provider, env: ?*const std.process.Environ.Map) Config {
    const native = provider == .anthropic;
    const base = if (env) |e| e.get(if (native) "ANTHROPIC_BASE_URL" else "OPENAI_BASE_URL") else null;
    const key = if (env) |e| e.get(if (native) "ANTHROPIC_API_KEY" else "OPENAI_API_KEY") else null;
    const model = if (env) |e| e.get(if (native) "ANTHROPIC_MODEL" else "OPENAI_MODEL") else null;
    return .{
        .provider = provider,
        .base_url = base orelse if (native) "https://api.anthropic.com/v1" else "https://api.openai.com/v1",
        .api_key = key orelse "",
        .model = model orelse if (native) "claude-sonnet-4-6" else "gpt-5.2-codex",
    };
}

pub const Config = struct {
    provider: Provider = .responses,
    tier: ServiceTier = .auto,
    base_url: []const u8,
    api_key: []const u8,
    model: []const u8,
    reasoning_effort: []const u8 = "default",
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

pub const TurnResult = struct {
    commentary_only: bool = false,
    provider_continuation: bool = false,
    native_history: ?[]u8 = null,
    text: []u8,
    reasoning: []u8,
    calls: std.ArrayList(FunctionCall),
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    cache_read_tokens: ?u64 = null,
    cache_creation_tokens: ?u64 = null,

    pub fn deinit(self: *TurnResult, allocator: Allocator) void {
        if (self.native_history) |item| allocator.free(item);
        allocator.free(self.text);
        allocator.free(self.reasoning);
        for (self.calls.items) |*c| c.deinit(allocator);
        self.calls.deinit(allocator);
        self.* = undefined;
    }
};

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

pub const Hooks = struct {
    ctx: ?*anyopaque = null,
    on_retry: ?*const fn (?*anyopaque, []const u8) void = null,
    on_search: ?*const fn (?*anyopaque, []const u8) void = null,
    on_reasoning: ?*const fn (ctx: ?*anyopaque, delta: []const u8) void = null,
    on_text: ?*const fn (ctx: ?*anyopaque, delta: []const u8) void = null,
};

/// Cancellation token for an in-flight stream. `trigger` aborts a blocked
/// socket read by shutting the connection down.
pub const Cancel = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    flag: std.atomic.Value(bool) = .init(false),
    fd: ?std.posix.fd_t = null,

    pub fn init(io: std.Io) Cancel {
        return .{ .io = io };
    }

    pub fn isSet(self: *Cancel) bool {
        return self.flag.load(.acquire);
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

    fn bind(self: *Cancel, fd: std.posix.fd_t) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.fd = fd;
        if (self.flag.load(.acquire)) _ = std.c.shutdown(fd, 2);
    }

    fn unbind(self: *Cancel) void {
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
    cfg: Config,
    req: Request,
    hooks: Hooks,
    cancel: *Cancel,
) !Outcome {
    const native = cfg.provider == .anthropic;
    if (cfg.api_key.len == 0) {
        const variable = if (native) "ANTHROPIC_API_KEY" else "OPENAI_API_KEY";
        return .{ .failed = try std.fmt.allocPrint(allocator, "No API key configured. Use /config or {s} to set one.", .{variable}) };
    }
    for (cfg.api_key) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidKey;
    const url = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ std.mem.trimEnd(u8, cfg.base_url, "/"), if (native) "messages" else "responses" });
    defer allocator.free(url);
    const payload = if (native) try anthropic.buildPayload(allocator, cfg, req) else try buildPayload(allocator, cfg, req);
    defer allocator.free(payload);
    const bearer = if (native) null else try std.fmt.allocPrint(allocator, "Bearer {s}", .{cfg.api_key});
    defer if (bearer) |value| allocator.free(value);
    const uri = try std.Uri.parse(url);
    for (0..retry.attempts) |n| {
        if (cancel.isSet()) return error.Cancelled;
        var attempt: retry.Attempt = .{};
        var outcome = streamOnce(allocator, io, cfg, uri, payload, bearer, hooks, cancel, &attempt) catch |err| {
            if (cancel.isSet()) return error.Cancelled;
            attempt.transient = retry.network(err);
            if (!attempt.canRetry(n)) return err;
            try attempt.wait(n, hooks, cancel);
            continue;
        };
        if (cancel.isSet()) {
            outcome.deinit(allocator);
            return error.Cancelled;
        }
        if (outcome == .ok or !attempt.canRetry(n)) return outcome;
        outcome.deinit(allocator);
        try attempt.wait(n, hooks, cancel);
    }
    unreachable;
}

// The immutable request is the retry boundary. No calls escape a failed
// attempt, and a subsequent model step never reruns a previous tool result.
fn streamOnce(
    allocator: Allocator,
    io: std.Io,
    cfg: Config,
    uri: std.Uri,
    payload: []const u8,
    bearer: ?[]const u8,
    hooks: Hooks,
    cancel: *Cancel,
    attempt: *retry.Attempt,
) !Outcome {
    const native = cfg.provider == .anthropic;
    const accept: std.http.Header = .{ .name = "Accept", .value = "text/event-stream" };
    const native_headers = [_]std.http.Header{ accept, .{ .name = "x-api-key", .value = cfg.api_key }, .{ .name = "anthropic-version", .value = anthropic_version } };

    // A private client per request: requests from different sessions never
    // share a pooled connection, so aborting one stream cannot affect another.
    var http_client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer http_client.deinit();

    var request = try http_client.request(.POST, uri, .{
        .headers = .{
            .authorization = if (bearer) |value| .{ .override = value } else .omit,
            .content_type = .{ .override = "application/json" },
        },
        .extra_headers = if (native) &native_headers else &.{accept},
        .redirect_behavior = .unhandled,
        .keep_alive = false,
    });
    defer request.deinit();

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
        return .{ .failed = try std.fmt.allocPrint(allocator, "HTTP {d}: {s}", .{ status, err_body }) };
    }

    if (native) return anthropic.readAttempt(allocator, body_reader, hooks, cancel, attempt);
    return readResponses(allocator, cfg, body_reader, hooks, cancel, attempt);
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
            collector.finished = true;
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
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"model\":");
    try frames.writeJsonString(w, cfg.model);
    if (cfg.tier != .auto) {
        try w.writeAll(",\"service_tier\":");
        try frames.writeJsonString(w, @tagName(cfg.tier));
    }
    if (!std.mem.eql(u8, cfg.reasoning_effort, "default")) {
        try w.writeAll(",\"reasoning\":{\"effort\":");
        try frames.writeJsonString(w, cfg.reasoning_effort);
        if (!std.mem.eql(u8, cfg.reasoning_effort, "none")) {
            try w.writeAll(",\"summary\":\"auto\"");
        }
        try w.writeByte('}');
    }
    try w.writeAll(",\"instructions\":");
    try frames.writeJsonString(w, req.instructions);
    try w.writeAll(",\"input\":");
    try writeInput(w, cfg, req.items);
    try w.writeAll(",\"stream\":true,\"store\":false,\"include\":[\"reasoning.encrypted_content\"]");
    if (req.with_tools) {
        try w.writeAll(",\"parallel_tool_calls\":true,\"tools\":");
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
    if (req.output_schema) |schema| {
        try w.writeAll(",\"text\":{\"format\":{\"type\":\"json_schema\",\"name\":\"result\",\"strict\":true,\"schema\":");
        try w.writeAll(schema);
        try w.writeAll("}}");
    }
    try w.writeByte('}');
    return out.toOwnedSlice();
}

/// Accumulates Responses API stream events into a TurnResult.
const Collector = struct {
    allocator: Allocator,
    cfg: Config = .{ .model = "", .base_url = "", .api_key = "" },
    attempt: ?*retry.Attempt = null,
    output: history.Output,
    reasoning: std.Io.Writer.Allocating,
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    cache_read_tokens: ?u64 = null,
    cache_creation_tokens: ?u64 = null,
    /// Set by response.completed (or a `[DONE]` sentinel). A stream that ends
    /// without it was cut off and must not count as an answer. response.incomplete
    /// is a provider-reported truncation, so it fails the turn instead.
    finished: bool = false,

    fn init(allocator: Allocator) Collector {
        return .{ .allocator = allocator, .output = .init(allocator), .reasoning = .init(allocator) };
    }

    fn deinit(self: *Collector) void {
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
        const obj = parsed.value.object;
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
            if (std.mem.eql(u8, item_type, "web_search_call") or (is_done and std.mem.eql(u8, item_type, "function_call"))) {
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
            try self.output.delta(obj, .function_call, "delta", false);
        } else if (std.mem.eql(u8, ev_type, "response.function_call_arguments.done")) {
            if (frames.getStringField(obj, "arguments") != null) try self.output.delta(obj, .function_call, "arguments", true);
        } else if (std.mem.eql(u8, ev_type, "response.completed")) {
            self.finished = true;
            try self.output.snapshot(data, true, true);
            if (frames.getObjectField(obj, "response")) |r| {
                if (frames.getObjectField(r, "usage")) |u| {
                    if (frames.getIntField(u, "input_tokens")) |n| self.input_tokens = @intCast(@max(n, 0));
                    if (frames.getIntField(u, "output_tokens")) |n| self.output_tokens = @intCast(@max(n, 0));
                    if (frames.getObjectField(u, "input_tokens_details")) |details| {
                        if (frames.getIntField(details, "cached_tokens")) |n| self.cache_read_tokens = @intCast(@max(n, 0));
                    }
                }
            }
        } else if (std.mem.eql(u8, ev_type, "response.incomplete")) {
            // The provider stopped early (usually max_output_tokens), so the text
            // and any tool arguments are cut off: that is a failure, not an answer.
            const reason = blk: {
                const r = frames.getObjectField(obj, "response") orelse break :blk "";
                const details = frames.getObjectField(r, "incomplete_details") orelse break :blk "";
                break :blk frames.getStringField(details, "reason") orelse "";
            };
            return try std.fmt.allocPrint(
                self.allocator,
                "LLM response was truncated by the provider ({s}) before it finished; partial output was discarded. Raise the output limit, ask for a shorter answer, or continue in a new turn.",
                .{if (reason.len > 0) reason else "response.incomplete"},
            );
        } else if (std.mem.eql(u8, ev_type, "response.failed") or std.mem.eql(u8, ev_type, "error")) {
            const r = frames.getObjectField(obj, "response") orelse obj;
            const detail = frames.getObjectField(r, "error") orelse r;
            if (self.attempt) |attempt| attempt.providerError(detail);
            if (frames.getStringField(detail, "code")) |code| {
                if (frames.getStringField(detail, "message")) |message|
                    return try std.fmt.allocPrint(self.allocator, "{s}: {s}", .{ code, message });
            }
            return try self.allocator.dupe(u8, frames.getStringField(detail, "message") orelse frames.getStringField(detail, "code") orelse ev_type);
        }
        return null;
    }

    fn finish(self: *Collector) !TurnResult {
        var result: TurnResult = .{
            .text = &.{},
            .reasoning = try self.reasoning.toOwnedSlice(),
            .calls = .empty,
            .input_tokens = self.input_tokens,
            .output_tokens = self.output_tokens,
            .cache_read_tokens = self.cache_read_tokens,
            .cache_creation_tokens = self.cache_creation_tokens,
        };
        errdefer result.deinit(self.allocator);
        try self.output.finish(self.allocator, self.cfg, &result);
        return result;
    }
};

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
