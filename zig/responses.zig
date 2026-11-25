const std = @import("std");
const SseReader = @import("sse.zig");

const Allocator = std.mem.Allocator;

const ResponsesClient = @This();

pub const Config = struct {
    base_url: []const u8 = "https://api.openai.com/v1",
    api_key: []const u8,
    model: []const u8 = "gpt-4.1-mini",
    instructions: ?[]const u8 = null,
};

pub const RequestOptions = struct {
    input: []const u8,
    previous_response_id: ?[]const u8 = null,
    instructions: ?[]const u8 = null,
    stream: bool = false,
    store: ?bool = null,
    temperature: ?f64 = null,
    max_output_tokens: ?u32 = null,
};

pub const ResponseResult = struct {
    response_id: ?[]u8 = null,
    text: []u8,

    pub fn deinit(self: *ResponseResult, allocator: Allocator) void {
        if (self.response_id) |id| allocator.free(id);
        allocator.free(self.text);
        self.* = undefined;
    }
};

pub const DeltaCallback = *const fn (delta: []const u8, ctx: ?*anyopaque) void;

/// 保存最近一次可读错误详情，便于调用方展示给用户
pub const ErrorSlot = struct {
    allocator: Allocator,
    message: ?[]u8 = null,

    pub fn init(allocator: Allocator) ErrorSlot {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ErrorSlot) void {
        self.clear();
    }

    pub fn clear(self: *ErrorSlot) void {
        if (self.message) |m| {
            self.allocator.free(m);
            self.message = null;
        }
    }

    pub fn setFmt(self: *ErrorSlot, comptime fmt: []const u8, args: anytype) void {
        self.clear();
        self.message = std.fmt.allocPrint(self.allocator, fmt, args) catch null;
    }
};

const PayloadJson = struct {
    model: []const u8,
    input: []const u8,
    stream: bool,
    instructions: ?[]const u8 = null,
    previous_response_id: ?[]const u8 = null,
    store: ?bool = null,
    temperature: ?f64 = null,
    max_output_tokens: ?u32 = null,
};

allocator: Allocator,
http_client: *std.http.Client,
config: Config,
error_slot: ErrorSlot,

pub fn init(allocator: Allocator, http_client: *std.http.Client, config: Config) ResponsesClient {
    return .{
        .allocator = allocator,
        .http_client = http_client,
        .config = config,
        .error_slot = ErrorSlot.init(allocator),
    };
}

pub fn deinit(self: *ResponsesClient) void {
    self.error_slot.deinit();
    self.* = undefined;
}

pub fn lastError(self: *const ResponsesClient) ?[]const u8 {
    return self.error_slot.message;
}

/// 发起非流式请求（stream = false），一次性返回完整文本
pub fn create(self: *ResponsesClient, options: RequestOptions) !ResponseResult {
    var opts = options;
    opts.stream = false;

    var req = try self.sendHttpPost(opts, "application/json");
    defer req.deinit();

    var redirect_buf: [8 * 1024]u8 = undefined;
    var response = req.receiveHead(&redirect_buf) catch |err| {
        self.error_slot.setFmt("receiveHead failed: {s}", .{@errorName(err)});
        return err;
    };

    const raw_body = try self.readAllBody(&response);
    defer self.allocator.free(raw_body);

    try self.ensureSuccessStatus(response.head.status, raw_body);
    return parseResponseJson(self.allocator, raw_body, &self.error_slot);
}

/// 发起流式 SSE 请求（stream = true），实时回调增量文本并最终返回完整结果
pub fn stream(
    self: *ResponsesClient,
    options: RequestOptions,
    on_delta: ?DeltaCallback,
    ctx: ?*anyopaque,
) !ResponseResult {
    var opts = options;
    opts.stream = true;

    var req = try self.sendHttpPost(opts, "text/event-stream");
    defer req.deinit();

    var redirect_buf: [8 * 1024]u8 = undefined;
    var response = req.receiveHead(&redirect_buf) catch |err| {
        self.error_slot.setFmt("receiveHead failed: {s}", .{@errorName(err)});
        return err;
    };

    if (@intFromEnum(response.head.status) >= 400) {
        const err_body = self.readAllBody(&response) catch try self.allocator.dupe(u8, "");
        defer self.allocator.free(err_body);
        try self.ensureSuccessStatus(response.head.status, err_body);
    }

    const decompress_buf = try allocDecompressBuffer(self.allocator, response.head.content_encoding);
    defer if (decompress_buf.len > 0) self.allocator.free(decompress_buf);

    var transfer_buf: [4096]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);

    return consumeSseStream(reader, self.allocator, on_delta, ctx, &self.error_slot) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
        else => return err,
    };
}

// ============================================================================
// HTTP 传输方法
// ============================================================================

fn sendHttpPost(
    self: *ResponsesClient,
    options: RequestOptions,
    accept_header: []const u8,
) !std.http.Client.Request {
    self.error_slot.clear();
    if (self.config.api_key.len == 0) {
        self.error_slot.setFmt("OPENAI_API_KEY is not configured", .{});
        return error.MissingApiKey;
    }

    const url = try buildEndpointUrl(self.allocator, self.config.base_url);
    defer self.allocator.free(url);

    const uri = std.Uri.parse(url) catch |err| {
        self.error_slot.setFmt("invalid base_url '{s}': {s}", .{ self.config.base_url, @errorName(err) });
        return err;
    };

    const body_json = try serializeRequestBody(self.allocator, self.config, options);
    defer self.allocator.free(body_json);

    const auth_header = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{self.config.api_key});
    defer self.allocator.free(auth_header);

    var req = self.http_client.request(.POST, uri, .{
        .headers = .{
            .authorization = .{ .override = auth_header },
            .content_type = .{ .override = "application/json" },
        },
        .extra_headers = &.{
            .{ .name = "accept", .value = accept_header },
            .{ .name = "cache-control", .value = "no-cache" },
        },
    }) catch |err| {
        self.error_slot.setFmt("http request failed: {s}", .{@errorName(err)});
        return err;
    };
    errdefer req.deinit();

    req.transfer_encoding = .{ .content_length = body_json.len };
    var body_writer = try req.sendBodyUnflushed(&.{});
    try body_writer.writer.writeAll(body_json);
    try body_writer.end();
    try req.connection.?.flush();

    return req;
}

fn readAllBody(self: *ResponsesClient, response: *std.http.Client.Response) ![]u8 {
    const decompress_buf = try allocDecompressBuffer(self.allocator, response.head.content_encoding);
    defer if (decompress_buf.len > 0) self.allocator.free(decompress_buf);

    var transfer_buf: [4096]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);

    var out: std.Io.Writer.Allocating = .init(self.allocator);
    defer out.deinit();

    _ = reader.streamRemaining(&out.writer) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn ensureSuccessStatus(self: *ResponsesClient, status: std.http.Status, raw_body: []const u8) !void {
    const code = @intFromEnum(status);
    if (code < 400) return;

    if (tryExtractApiErrorMessage(self.allocator, raw_body)) |msg| {
        defer self.allocator.free(msg);
        self.error_slot.setFmt("HTTP {d}: {s}", .{ code, msg });
    } else {
        self.error_slot.setFmt("HTTP {d}: {s}", .{ code, raw_body });
    }
    return error.HttpUnexpectedStatus;
}

fn allocDecompressBuffer(allocator: Allocator, encoding: std.http.ContentEncoding) ![]u8 {
    return switch (encoding) {
        .identity => &.{},
        .zstd => allocator.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => allocator.alloc(u8, std.compress.flate.max_window_len),
        .compress => error.UnsupportedCompressionMethod,
    };
}

// ============================================================================
// 序列化与响应解析（无网络依赖，可直接单元测试）
// ============================================================================

/// 拼接 Responses API 端点地址（自动兼容末尾斜杠或已包含 /responses）
pub fn buildEndpointUrl(allocator: Allocator, base_url: []const u8) Allocator.Error![]u8 {
    const trimmed = std.mem.trimEnd(u8, base_url, "/");
    if (std.mem.endsWith(u8, trimmed, "/responses")) {
        return allocator.dupe(u8, trimmed);
    }
    return std.fmt.allocPrint(allocator, "{s}/responses", .{trimmed});
}

/// 将请求参数序列化为 Responses API 的 JSON 请求体
pub fn serializeRequestBody(
    allocator: Allocator,
    config: Config,
    options: RequestOptions,
) Allocator.Error![]u8 {
    const payload: PayloadJson = .{
        .model = config.model,
        .input = options.input,
        .stream = options.stream,
        .instructions = options.instructions orelse config.instructions,
        .previous_response_id = options.previous_response_id,
        .store = options.store,
        .temperature = options.temperature,
        .max_output_tokens = options.max_output_tokens,
    };
    return std.json.Stringify.valueAlloc(allocator, payload, .{
        .emit_null_optional_fields = false,
    });
}

/// 解析非流式 Responses API JSON 响应
pub fn parseResponseJson(
    allocator: Allocator,
    raw_json: []const u8,
    err_slot: *ErrorSlot,
) !ResponseResult {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, raw_json, .{}) catch |err| {
        err_slot.setFmt("invalid response json: {s}", .{@errorName(err)});
        return error.InvalidResponseJson;
    };
    defer parsed.deinit();

    const root = JsonView.from(parsed.value) orelse {
        err_slot.setFmt("response root is not a JSON object", .{});
        return error.InvalidResponseJson;
    };

    if (root.object("error")) |err_obj| {
        err_slot.setFmt("{s}", .{err_obj.string("message") orelse "API returned an error"});
        return error.ApiResponseError;
    }

    var response_id: ?[]u8 = null;
    errdefer if (response_id) |id| allocator.free(id);

    if (root.string("id")) |id| {
        response_id = try allocator.dupe(u8, id);
    }

    var text_out: std.Io.Writer.Allocating = .init(allocator);
    defer text_out.deinit();
    try collectOutputText(root, &text_out.writer);

    return .{
        .response_id = response_id,
        .text = try text_out.toOwnedSlice(),
    };
}

/// 从 SSE 字节流读取并解析 Responses API 事件
pub fn consumeSseStream(
    reader: *std.Io.Reader,
    allocator: Allocator,
    on_delta: ?DeltaCallback,
    ctx: ?*anyopaque,
    err_slot: *ErrorSlot,
) !ResponseResult {
    var sse = SseReader.init(allocator, reader);
    defer sse.deinit();

    var collector = StreamCollector.init(allocator, on_delta, ctx, err_slot);
    defer collector.deinit();

    while (try sse.next()) |event| {
        if (try collector.handleEvent(event)) break;
    }

    return collector.finish();
}

const StreamCollector = struct {
    allocator: Allocator,
    text_out: std.Io.Writer.Allocating,
    response_id: ?[]u8 = null,
    on_delta: ?DeltaCallback,
    user_ctx: ?*anyopaque,
    err_slot: *ErrorSlot,

    fn init(
        allocator: Allocator,
        on_delta: ?DeltaCallback,
        user_ctx: ?*anyopaque,
        err_slot: *ErrorSlot,
    ) StreamCollector {
        return .{
            .allocator = allocator,
            .text_out = .init(allocator),
            .on_delta = on_delta,
            .user_ctx = user_ctx,
            .err_slot = err_slot,
        };
    }

    fn deinit(self: *StreamCollector) void {
        self.text_out.deinit();
        if (self.response_id) |id| self.allocator.free(id);
    }

    fn finish(self: *StreamCollector) !ResponseResult {
        const id = self.response_id;
        self.response_id = null;
        errdefer if (id) |owned_id| self.allocator.free(owned_id);

        return .{
            .response_id = id,
            .text = try self.text_out.toOwnedSlice(),
        };
    }

    fn handleEvent(self: *StreamCollector, event: SseReader.Event) !bool {
        if (std.mem.eql(u8, event.data, "[DONE]")) return true;

        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, event.data, .{}) catch |err| {
            self.err_slot.setFmt("invalid SSE JSON '{s}': {s}", .{ event.name, @errorName(err) });
            return error.InvalidResponseJson;
        };
        defer parsed.deinit();

        const obj = JsonView.from(parsed.value) orelse return false;
        const kind = obj.string("type") orelse event.name;

        if (std.mem.eql(u8, kind, "response.output_text.delta")) {
            if (obj.string("delta")) |delta| {
                if (delta.len > 0) {
                    try self.text_out.writer.writeAll(delta);
                    if (self.on_delta) |cb| cb(delta, self.user_ctx);
                }
            }
            return false;
        }

        if (std.mem.eql(u8, kind, "response.created") or
            std.mem.eql(u8, kind, "response.in_progress"))
        {
            if (obj.object("response")) |resp| {
                try self.saveResponseId(resp);
            }
            return false;
        }

        if (std.mem.eql(u8, kind, "response.completed")) {
            if (obj.object("response")) |resp| {
                try self.saveResponseId(resp);
                try self.fallbackToCompletedText(resp);
            }
            return true;
        }

        if (std.mem.eql(u8, kind, "response.failed") or
            std.mem.eql(u8, kind, "error"))
        {
            const msg = findStreamErrorMessage(obj) orelse kind;
            self.err_slot.setFmt("{s}", .{msg});
            return error.ApiResponseError;
        }

        return false;
    }

    fn saveResponseId(self: *StreamCollector, resp: JsonView) !void {
        const id = resp.string("id") orelse return;
        if (id.len == 0) return;
        if (self.response_id) |old| self.allocator.free(old);
        self.response_id = try self.allocator.dupe(u8, id);
    }

    fn fallbackToCompletedText(self: *StreamCollector, resp: JsonView) !void {
        if (self.text_out.written().len > 0) return;
        try collectOutputText(resp, &self.text_out.writer);
        const full = self.text_out.written();
        if (full.len > 0) {
            if (self.on_delta) |cb| cb(full, self.user_ctx);
        }
    }
};

fn collectOutputText(resp: JsonView, writer: *std.Io.Writer) !void {
    if (resp.string("output_text")) |summary_text| {
        if (summary_text.len > 0) {
            try writer.writeAll(summary_text);
            return;
        }
    }

    const output_items = resp.array("output") orelse return;
    for (output_items) |item_val| {
        const item = JsonView.from(item_val) orelse continue;
        if (!item.has("type", "message")) continue;

        const content_parts = item.array("content") orelse continue;
        for (content_parts) |part_val| {
            const part = JsonView.from(part_val) orelse continue;
            if (!part.has("type", "output_text")) continue;
            if (part.string("text")) |text| {
                try writer.writeAll(text);
            }
        }
    }
}

fn findStreamErrorMessage(obj: JsonView) ?[]const u8 {
    if (obj.object("error")) |err_obj| {
        if (err_obj.string("message")) |m| return m;
    }
    if (obj.object("response")) |resp_obj| {
        if (resp_obj.object("error")) |err_obj| {
            if (err_obj.string("message")) |m| return m;
        }
    }
    return obj.string("message");
}

fn tryExtractApiErrorMessage(allocator: Allocator, raw_json: []const u8) ?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, raw_json, .{}) catch return null;
    defer parsed.deinit();

    const root = JsonView.from(parsed.value) orelse return null;
    const err_obj = root.object("error") orelse return null;
    const msg = err_obj.string("message") orelse return null;
    return allocator.dupe(u8, msg) catch null;
}

/// 轻量只读 JSON 对象视图，用链式方法替代多层嵌套分支
const JsonView = struct {
    map: std.json.ObjectMap,

    fn from(val: std.json.Value) ?JsonView {
        return if (val == .object) .{ .map = val.object } else null;
    }

    fn object(self: JsonView, key: []const u8) ?JsonView {
        const val = self.map.get(key) orelse return null;
        return JsonView.from(val);
    }

    fn string(self: JsonView, key: []const u8) ?[]const u8 {
        const val = self.map.get(key) orelse return null;
        return if (val == .string) val.string else null;
    }

    fn array(self: JsonView, key: []const u8) ?[]const std.json.Value {
        const val = self.map.get(key) orelse return null;
        return if (val == .array) val.array.items else null;
    }

    fn has(self: JsonView, key: []const u8, expected: []const u8) bool {
        const actual = self.string(key) orelse return false;
        return std.mem.eql(u8, actual, expected);
    }
};

// ============================================================================
// 单元测试
// ============================================================================

test {
    _ = SseReader;
}

test "buildEndpointUrl normalizes trailing slash and /responses" {
    const alloc = std.testing.allocator;

    const url1 = try buildEndpointUrl(alloc, "https://api.openai.com/v1");
    defer alloc.free(url1);
    try std.testing.expectEqualStrings("https://api.openai.com/v1/responses", url1);

    const url2 = try buildEndpointUrl(alloc, "https://api.openai.com/v1/");
    defer alloc.free(url2);
    try std.testing.expectEqualStrings("https://api.openai.com/v1/responses", url2);

    const url3 = try buildEndpointUrl(alloc, "https://example.com/v1/responses/");
    defer alloc.free(url3);
    try std.testing.expectEqualStrings("https://example.com/v1/responses", url3);
}

test "serializeRequestBody omits nulls and escapes strings" {
    const alloc = std.testing.allocator;
    const json_bytes = try serializeRequestBody(alloc, .{
        .api_key = "sk-test",
        .model = "gpt-4.1-mini",
        .instructions = "be concise",
    }, .{
        .input = "hello\n\"zig\"",
        .previous_response_id = "resp_123",
        .stream = true,
    });
    defer alloc.free(json_bytes);

    try std.testing.expectEqualStrings(
        "{\"model\":\"gpt-4.1-mini\",\"input\":\"hello\\n\\\"zig\\\"\",\"stream\":true,\"instructions\":\"be concise\",\"previous_response_id\":\"resp_123\"}",
        json_bytes,
    );
}

test "parseResponseJson extracts id and output_text" {
    const alloc = std.testing.allocator;
    const sample =
        \\{
        \\  "id": "resp_abc123",
        \\  "object": "response",
        \\  "status": "completed",
        \\  "output": [
        \\    { "id": "rs_1", "type": "reasoning", "summary": [] },
        \\    {
        \\      "id": "msg_1",
        \\      "type": "message",
        \\      "role": "assistant",
        \\      "content": [
        \\        { "type": "output_text", "text": "Hello, " },
        \\        { "type": "output_text", "text": "Zig!" }
        \\      ]
        \\    }
        \\  ]
        \\}
    ;

    var err_slot = ErrorSlot.init(alloc);
    defer err_slot.deinit();

    var res = try parseResponseJson(alloc, sample, &err_slot);
    defer res.deinit(alloc);

    try std.testing.expectEqualStrings("resp_abc123", res.response_id.?);
    try std.testing.expectEqualStrings("Hello, Zig!", res.text);
}

test "parseResponseJson reports API error message" {
    const alloc = std.testing.allocator;
    const sample =
        \\{
        \\  "error": {
        \\    "message": "Invalid API key provided",
        \\    "type": "invalid_request_error"
        \\  }
        \\}
    ;

    var err_slot = ErrorSlot.init(alloc);
    defer err_slot.deinit();

    try std.testing.expectError(error.ApiResponseError, parseResponseJson(alloc, sample, &err_slot));
    try std.testing.expectEqualStrings("Invalid API key provided", err_slot.message.?);
}

test "consumeSseStream parses deltas, comments, CRLF, and completed response" {
    const alloc = std.testing.allocator;
    const sse_stream =
        ": keep-alive\r\n\r\n" ++
        "event: response.created\r\n" ++
        "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_001\"}}\r\n\r\n" ++
        "event: response.output_text.delta\n" ++
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"你好\"}\n\n" ++
        "event: response.output_text.delta\n" ++
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"，Zig!\"}\n\n" ++
        "event: response.completed\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_001\"}}\n\n";

    var reader = std.Io.Reader.fixed(sse_stream);
    var deltas: std.Io.Writer.Allocating = .init(alloc);
    defer deltas.deinit();

    const Ctx = struct {
        w: *std.Io.Writer,
        count: usize = 0,
    };
    var ctx: Ctx = .{ .w = &deltas.writer };

    const cb = struct {
        fn onDelta(delta: []const u8, raw_ctx: ?*anyopaque) void {
            const c: *Ctx = @ptrCast(@alignCast(raw_ctx.?));
            c.count += 1;
            c.w.writeAll(delta) catch {};
        }
    }.onDelta;

    var err_slot = ErrorSlot.init(alloc);
    defer err_slot.deinit();

    var res = try consumeSseStream(&reader, alloc, cb, &ctx, &err_slot);
    defer res.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), ctx.count);
    try std.testing.expectEqualStrings("你好，Zig!", deltas.written());
    try std.testing.expectEqualStrings("你好，Zig!", res.text);
    try std.testing.expectEqualStrings("resp_001", res.response_id.?);
}

test "consumeSseStream handles response.failed event" {
    const alloc = std.testing.allocator;
    const sse_stream =
        "event: response.failed\n" ++
        "data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"message\":\"rate limit exceeded\"}}}\n\n";

    var reader = std.Io.Reader.fixed(sse_stream);
    var err_slot = ErrorSlot.init(alloc);
    defer err_slot.deinit();

    try std.testing.expectError(
        error.ApiResponseError,
        consumeSseStream(&reader, alloc, null, null, &err_slot),
    );
    try std.testing.expectEqualStrings("rate limit exceeded", err_slot.message.?);
}
