const std = @import("std");
const BaseResponses = @import("../responses.zig");
const SseReader = @import("sse.zig").SseReader;

const Allocator = std.mem.Allocator;

pub const ErrorSlot = BaseResponses.ErrorSlot;

pub const PTC_TOOL_SCHEMA_JSON =
    \\[{
    \\  "type": "function",
    \\  "name": "python_repl",
    \\  "description": "Execute Python 3.12 code in a persistent async REPL with preloaded SDK modules: fs, edit, search, sh, rlm, harness. Variables persist across turns.",
    \\  "parameters": {
    \\    "type": "object",
    \\    "properties": {
    \\      "code": { "type": "string", "description": "Python code (top-level await allowed) to execute." }
    \\    },
    \\    "required": ["code"]
    \\  }
    \\}]
;

pub const LlmAction = union(enum) {
    ptc_code: []u8,
    text_reply: []u8,
    error_msg: []u8,

    pub fn deinit(self: *LlmAction, allocator: Allocator) void {
        switch (self.*) {
            .ptc_code => |s| allocator.free(s),
            .text_reply => |s| allocator.free(s),
            .error_msg => |s| allocator.free(s),
        }
        self.* = undefined;
    }
};

pub const DeltaHooks = struct {
    ctx: ?*anyopaque = null,
    on_reasoning: ?*const fn (ctx: ?*anyopaque, delta: []const u8) void = null,
    on_text: ?*const fn (ctx: ?*anyopaque, delta: []const u8) void = null,
};

pub const Client = struct {
    allocator: Allocator,
    http_client: *std.http.Client,
    base_url: []const u8,
    api_key: []const u8,
    model: []const u8,

    pub fn init(
        allocator: Allocator,
        http_client: *std.http.Client,
        base_url: []const u8,
        api_key: []const u8,
        model: []const u8,
    ) Client {
        return .{
            .allocator = allocator,
            .http_client = http_client,
            .base_url = base_url,
            .api_key = api_key,
            .model = model,
        };
    }

    pub fn hasCredentials(self: *const Client) bool {
        return self.api_key.len > 0;
    }

    /// Streams a turn from OpenAI Responses API with `python_repl` function tool enabled.
    /// When `api_key` is empty, caller handles local/PTC direct fallback cleanly.
    pub fn runTurn(
        self: *Client,
        input: []const u8,
        instructions: []const u8,
        previous_response_id: ?[]const u8,
        out_response_id: *?[]u8,
        hooks: DeltaHooks,
    ) !LlmAction {
        if (!self.hasCredentials()) {
            const msg = try std.fmt.allocPrint(
                self.allocator,
                "No OPENAI_API_KEY configured for live LLM calls. You can run PTC Python directly with `!<code>` (e.g. `!x = 42; print(x)`), or set OPENAI_API_KEY and retry.",
                .{},
            );
            return .{ .text_reply = msg };
        }

        const url = try std.fmt.allocPrint(self.allocator, "{s}/responses", .{std.mem.trimEnd(u8, self.base_url, "/")});
        defer self.allocator.free(url);

        const payload = try self.buildPayloadJson(input, instructions, previous_response_id);
        defer self.allocator.free(payload);

        var auth_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer auth_buf.deinit();
        try auth_buf.writer.print("Bearer {s}", .{self.api_key});

        const uri = try std.Uri.parse(url);
        var req = try self.http_client.request(.POST, uri, .{
            .headers = .{
                .authorization = .{ .override = auth_buf.written() },
                .content_type = .{ .override = "application/json" },
            },
            .extra_headers = &.{
                .{ .name = "Accept", .value = "text/event-stream" },
            },
        });
        defer req.deinit();

        req.transfer_encoding = .{ .content_length = payload.len };
        var body_w = try req.sendBodyUnflushed(&.{});
        try body_w.writer.writeAll(payload);
        try body_w.end();
        try req.connection.?.flush();

        var redirect_buf: [4096]u8 = undefined;
        var resp = try req.receiveHead(&redirect_buf);
        var transfer_buf: [16 * 1024]u8 = undefined;
        const body_reader = resp.reader(&transfer_buf);

        if (resp.head.status != .ok) {
            const err_body = body_reader.allocRemaining(self.allocator, .limited(64 * 1024)) catch
                try self.allocator.dupe(u8, "");
            defer self.allocator.free(err_body);
            const err_txt = try std.fmt.allocPrint(
                self.allocator,
                "HTTP {d}: {s}",
                .{ @intFromEnum(resp.head.status), err_body },
            );
            return .{ .error_msg = err_txt };
        }

        var sse = SseReader.init(self.allocator, body_reader);
        defer sse.deinit();

        var text_buf: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer text_buf.deinit();
        var args_buf: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer args_buf.deinit();
        var saw_tool_call = false;

        while (try sse.next()) |ev| {
            if (std.mem.eql(u8, ev.data, "[DONE]")) break;
            var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, ev.data, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const obj = parsed.value.object;
            const ev_type = if (obj.get("type")) |t| (if (t == .string) t.string else "") else "";

            if (std.mem.eql(u8, ev_type, "response.created")) {
                if (obj.get("response")) |r| {
                    if (r == .object) {
                        if (r.object.get("id")) |idv| {
                            if (idv == .string) {
                                if (out_response_id.*) |old| self.allocator.free(old);
                                out_response_id.* = try self.allocator.dupe(u8, idv.string);
                            }
                        }
                    }
                }
            } else if (std.mem.eql(u8, ev_type, "response.reasoning_summary_text.delta")) {
                if (obj.get("delta")) |d| {
                    if (d == .string and hooks.on_reasoning != null) {
                        hooks.on_reasoning.?(hooks.ctx, d.string);
                    }
                }
            } else if (std.mem.eql(u8, ev_type, "response.output_text.delta")) {
                if (obj.get("delta")) |d| {
                    if (d == .string) {
                        try text_buf.writer.writeAll(d.string);
                        if (hooks.on_text) |cb| cb(hooks.ctx, d.string);
                    }
                }
            } else if (std.mem.eql(u8, ev_type, "response.function_call_arguments.delta")) {
                saw_tool_call = true;
                if (obj.get("delta")) |d| {
                    if (d == .string) try args_buf.writer.writeAll(d.string);
                }
            }
        }

        if (saw_tool_call and args_buf.written().len > 0) {
            var parsed_args = std.json.parseFromSlice(std.json.Value, self.allocator, args_buf.written(), .{}) catch null;
            defer if (parsed_args) |*pa| pa.deinit();
            if (parsed_args) |pa| {
                if (pa.value == .object) {
                    if (pa.value.object.get("code")) |cv| {
                        if (cv == .string) {
                            return .{ .ptc_code = try self.allocator.dupe(u8, cv.string) };
                        }
                    }
                }
            }
        }

        return .{ .text_reply = try text_buf.toOwnedSlice() };
    }

    fn buildPayloadJson(
        self: *Client,
        input: []const u8,
        instructions: []const u8,
        previous_response_id: ?[]const u8,
    ) ![]u8 {
        const frames = @import("../protocol/frames.zig");
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        const w = &out.writer;
        try w.writeAll("{\"model\":");
        try frames.writeJsonString(w, self.model);
        try w.writeAll(",\"input\":");
        try frames.writeJsonString(w, input);
        try w.writeAll(",\"instructions\":");
        try frames.writeJsonString(w, instructions);
        try w.writeAll(",\"stream\":true,\"tools\":");
        try w.writeAll(PTC_TOOL_SCHEMA_JSON);
        if (previous_response_id) |pid| {
            try w.writeAll(",\"previous_response_id\":");
            try frames.writeJsonString(w, pid);
        }
        try w.writeByte('}');
        return out.toOwnedSlice();
    }
};
