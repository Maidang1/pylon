const std = @import("std");
const SseReader = @import("../../core/sse.zig");
const frames = @import("../../core/protocol/frames.zig");

const anthropic = @import("anthropic.zig");
pub const isNativeHistory = anthropic.isNativeHistory;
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
    const accept: std.http.Header = .{ .name = "Accept", .value = "text/event-stream" };
    const native_headers = [_]std.http.Header{ accept, .{ .name = "x-api-key", .value = cfg.api_key }, .{ .name = "anthropic-version", .value = anthropic_version } };

    // A private client per request: requests from different sessions never
    // share a pooled connection, so aborting one stream cannot affect another.
    var http_client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer http_client.deinit();

    const uri = try std.Uri.parse(url);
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
    var body_w = request.sendBodyUnflushed(&.{}) catch |err| return mapCancel(cancel, err);
    body_w.writer.writeAll(payload) catch |err| return mapCancel(cancel, err);
    body_w.end() catch |err| return mapCancel(cancel, err);
    request.connection.?.flush() catch |err| return mapCancel(cancel, err);

    var redirect_buf: [4096]u8 = undefined;
    var resp = request.receiveHead(&redirect_buf) catch |err| return mapCancel(cancel, err);
    var transfer_buf: [16 * 1024]u8 = undefined;
    const decompress_buf = try allocator.alloc(u8, resp.head.content_encoding.minBufferCapacity());
    defer allocator.free(decompress_buf);
    var decompress: std.http.Decompress = undefined;
    const body_reader = resp.readerDecompressing(&transfer_buf, &decompress, decompress_buf);

    if (resp.head.status != .ok) {
        const status = @backingInt(resp.head.status);
        const err_body = body_reader.allocRemaining(allocator, .limited(64 * 1024)) catch try allocator.dupe(u8, "");
        defer allocator.free(err_body);
        return .{ .failed = try std.fmt.allocPrint(allocator, "HTTP {d}: {s}", .{ status, err_body }) };
    }

    if (native) return anthropic.readStream(allocator, body_reader, hooks, cancel) catch |err| return mapCancel(cancel, err);

    var collector = Collector.init(allocator);
    defer collector.deinit();

    var sse = SseReader.init(allocator, body_reader);
    defer sse.deinit();
    while (true) {
        if (cancel.isSet()) return error.Cancelled;
        const maybe_ev = sse.next() catch |err| return mapCancel(cancel, err);
        if (cancel.isSet()) return error.Cancelled;
        const ev = maybe_ev orelse break;
        if (std.mem.eql(u8, ev.data, "[DONE]")) {
            collector.finished = true;
            break;
        }
        if (try collector.handle(ev.data, hooks)) |failure| return .{ .failed = failure };
    }
    if (cancel.isSet()) return error.Cancelled;
    if (!collector.finished) {
        return .{ .failed = try allocator.dupe(u8, "LLM stream ended before the response completed (connection closed or timed out). Partial output was discarded; try again.") };
    }
    return .{ .ok = try collector.finish() };
}

fn mapCancel(cancel: *Cancel, err: anyerror) anyerror {
    return if (cancel.isSet()) error.Cancelled else err;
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
    try w.writeAll(",\"input\":[");
    var comma = false;
    for (req.items) |item| {
        if (anthropic.isNativeHistory(item)) continue;
        if (comma) try w.writeByte(',');
        comma = true;
        try w.writeAll(item);
    }
    try w.writeAll("],\"stream\":true,\"store\":false");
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
    text: std.Io.Writer.Allocating,
    reasoning: std.Io.Writer.Allocating,
    calls: std.ArrayList(PendingCall) = .empty,
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    cache_read_tokens: ?u64 = null,
    cache_creation_tokens: ?u64 = null,
    /// Set by response.completed (or a `[DONE]` sentinel). A stream that ends
    /// without it was cut off and must not count as an answer. response.incomplete
    /// is a provider-reported truncation, so it fails the turn instead.
    finished: bool = false,

    const PendingCall = struct {
        item_id: []u8,
        call_id: []u8,
        name: []u8,
        args: std.Io.Writer.Allocating,
    };

    fn init(allocator: Allocator) Collector {
        return .{ .allocator = allocator, .text = .init(allocator), .reasoning = .init(allocator) };
    }

    fn deinit(self: *Collector) void {
        self.text.deinit();
        self.reasoning.deinit();
        for (self.calls.items) |*c| {
            self.allocator.free(c.item_id);
            self.allocator.free(c.call_id);
            self.allocator.free(c.name);
            c.args.deinit();
        }
        self.calls.deinit(self.allocator);
    }

    fn findOrAdd(self: *Collector, item_id: []const u8) !*PendingCall {
        for (self.calls.items) |*c| {
            if (std.mem.eql(u8, c.item_id, item_id)) return c;
        }
        try self.calls.append(self.allocator, .{
            .item_id = try self.allocator.dupe(u8, item_id),
            .call_id = try self.allocator.dupe(u8, ""),
            .name = try self.allocator.dupe(u8, ""),
            .args = .init(self.allocator),
        });
        return &self.calls.items[self.calls.items.len - 1];
    }

    fn setStr(self: *Collector, slot: *[]u8, value: ?[]const u8) !void {
        const v = value orelse return;
        if (v.len == 0) return;
        const dup = try self.allocator.dupe(u8, v);
        self.allocator.free(slot.*);
        slot.* = dup;
    }

    fn absorbCallItem(self: *Collector, item: std.json.ObjectMap, full: bool) !void {
        const item_id = frames.getStringField(item, "id") orelse frames.getStringField(item, "call_id") orelse "";
        const pc = try self.findOrAdd(item_id);
        try self.setStr(&pc.call_id, frames.getStringField(item, "call_id"));
        try self.setStr(&pc.name, frames.getStringField(item, "name"));
        if (full) {
            if (frames.getStringField(item, "arguments")) |args| {
                pc.args.clearRetainingCapacity();
                try pc.args.writer.writeAll(args);
            }
        }
    }

    /// Returns an owned failure message when the stream reports an error.
    fn handle(self: *Collector, data: []const u8, hooks: Hooks) !?[]u8 {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, data, .{}) catch return null;
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const obj = parsed.value.object;
        const ev_type = frames.getStringField(obj, "type") orelse "";

        if (std.mem.eql(u8, ev_type, "response.output_text.delta")) {
            if (frames.getStringField(obj, "delta")) |d| {
                try self.text.writer.writeAll(d);
                if (hooks.on_text) |cb| cb(hooks.ctx, d);
            }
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
            if (std.mem.eql(u8, item_type, "function_call")) {
                try self.absorbCallItem(item, is_done);
            } else if (is_done and std.mem.eql(u8, item_type, "message") and self.text.written().len == 0) {
                // Providers that skip text deltas still deliver the final message item.
                if (item.get("content")) |content| {
                    if (content == .array) {
                        for (content.array.items) |part| {
                            if (part != .object) continue;
                            if (frames.getStringField(part.object, "text")) |t| try self.text.writer.writeAll(t);
                        }
                    }
                }
            } else if (is_done and std.mem.eql(u8, item_type, "reasoning") and self.reasoning.written().len == 0) {
                const parts_val = item.get("summary") orelse item.get("content");
                if (parts_val) |parts| {
                    if (parts == .array) {
                        var wrote_any = false;
                        for (parts.array.items) |part| {
                            if (part != .object) continue;
                            if (frames.getStringField(part.object, "text")) |t| {
                                if (t.len == 0) continue;
                                if (wrote_any) try self.reasoning.writer.writeAll("\n\n");
                                try self.reasoning.writer.writeAll(t);
                                wrote_any = true;
                            }
                        }
                    }
                }
            }
        } else if (std.mem.eql(u8, ev_type, "response.function_call_arguments.delta")) {
            const item_id = frames.getStringField(obj, "item_id") orelse "";
            const pc = try self.findOrAdd(item_id);
            if (frames.getStringField(obj, "delta")) |d| try pc.args.writer.writeAll(d);
        } else if (std.mem.eql(u8, ev_type, "response.function_call_arguments.done")) {
            const item_id = frames.getStringField(obj, "item_id") orelse "";
            const pc = try self.findOrAdd(item_id);
            if (frames.getStringField(obj, "arguments")) |args| {
                pc.args.clearRetainingCapacity();
                try pc.args.writer.writeAll(args);
            }
        } else if (std.mem.eql(u8, ev_type, "response.completed")) {
            self.finished = true;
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
        } else if (std.mem.eql(u8, ev_type, "response.failed")) {
            const msg = blk: {
                const r = frames.getObjectField(obj, "response") orelse break :blk "response.failed";
                const e = frames.getObjectField(r, "error") orelse break :blk "response.failed";
                break :blk frames.getStringField(e, "message") orelse "response.failed";
            };
            return try self.allocator.dupe(u8, msg);
        } else if (std.mem.eql(u8, ev_type, "error")) {
            const msg = frames.getStringField(obj, "message") orelse blk: {
                const e = frames.getObjectField(obj, "error") orelse break :blk "stream error";
                break :blk frames.getStringField(e, "message") orelse "stream error";
            };
            return try self.allocator.dupe(u8, msg);
        }
        return null;
    }

    fn finish(self: *Collector) !TurnResult {
        var calls: std.ArrayList(FunctionCall) = .empty;
        errdefer {
            for (calls.items) |*c| c.deinit(self.allocator);
            calls.deinit(self.allocator);
        }
        for (self.calls.items) |*pc| {
            if (pc.name.len == 0) continue;
            const call_id = if (pc.call_id.len > 0) pc.call_id else pc.item_id;
            try calls.append(self.allocator, .{
                .call_id = try self.allocator.dupe(u8, call_id),
                .name = try self.allocator.dupe(u8, pc.name),
                .arguments = try self.allocator.dupe(u8, pc.args.written()),
            });
        }
        const text = try self.text.toOwnedSlice();
        errdefer self.allocator.free(text);
        return .{
            .text = text,
            .reasoning = try self.reasoning.toOwnedSlice(),
            .calls = calls,
            .input_tokens = self.input_tokens,
            .output_tokens = self.output_tokens,
            .cache_read_tokens = self.cache_read_tokens,
            .cache_creation_tokens = self.cache_creation_tokens,
        };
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
