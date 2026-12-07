const std = @import("std");
const llm = @import("responses.zig");
const frames = @import("../protocol/frames.zig");
const SseReader = @import("sse.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const eql = std.mem.eql;
fn object(a: Allocator, fields: anytype) !Value {
    var result = Value{ .object = .empty };
    inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| {
        const value = @field(fields, name);
        try result.object.put(a, name, if (@TypeOf(value) == Value) value else .{ .string = value });
    }
    return result;
}

fn str(obj: Map, key: []const u8) ![]const u8 {
    return frames.getStringField(obj, key) orelse error.MissingMessageField;
}
fn json(a: Allocator, raw: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, a, raw, .{});
}

const native_type = "pylon_anthropic_content";
pub fn isNativeHistory(item: []const u8) bool {
    return std.mem.startsWith(u8, item, "{\"type\":\"" ++ native_type ++ "\"");
}

const Message = struct { role: []const u8, content: Value };

fn appendBlock(a: Allocator, list: *std.ArrayList(Message), role: []const u8, block: Value) !void {
    if (list.items.len == 0 or !eql(u8, list.items[list.items.len - 1].role, role)) {
        try list.append(a, .{ .role = role, .content = .{ .array = std.json.Array.init(a) } });
    }
    try list.items[list.items.len - 1].content.array.append(block);
}

fn imageBlock(a: Allocator, uri: []const u8) !Value {
    if (!std.mem.startsWith(u8, uri, "data:image/")) return error.UnsupportedImageUrl;
    const pos = std.mem.indexOf(u8, uri, ";base64,") orelse return error.UnsupportedImageUrl;
    return object(a, .{ .type = "image", .source = try object(a, .{ .type = "base64", .media_type = uri[5..pos], .data = uri[pos + 8 ..] }) });
}

pub fn buildPayload(allocator: Allocator, cfg: llm.Config, req: llm.Request) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var messages: std.ArrayList(Message) = .empty;
    var native_assistant = false;
    var has_tool_history = false;
    for (req.items) |item| {
        const parsed = try json(a, item);
        if (parsed != .object) return error.InvalidHistoryItem;
        const obj = parsed.object;
        const kind = frames.getStringField(obj, "type") orelse "";
        const role = frames.getStringField(obj, "role") orelse "";
        if (eql(u8, kind, "function_call") or eql(u8, kind, "function_call_output")) has_tool_history = true;
        if (eql(u8, kind, native_type)) {
            const content = obj.get("content") orelse return error.InvalidHistoryItem;
            if (content != .array) return error.InvalidHistoryItem;
            for (content.array.items) |block| try appendBlock(a, &messages, "assistant", block);
            native_assistant = true;
            continue;
        }
        // Each native item precedes the portable text/calls of the same assistant turn.
        if (native_assistant and (eql(u8, role, "assistant") or eql(u8, kind, "function_call"))) continue;
        native_assistant = false;
        if (eql(u8, kind, "function_call")) {
            try appendBlock(a, &messages, "assistant", try object(a, .{ .type = "tool_use", .id = try str(obj, "call_id"), .name = try str(obj, "name"), .input = try json(a, try str(obj, "arguments")) }));
        } else if (eql(u8, kind, "function_call_output")) {
            try appendBlock(a, &messages, "user", try object(a, .{ .type = "tool_result", .tool_use_id = try str(obj, "call_id"), .content = try str(obj, "output") }));
        } else {
            const content = obj.get("content") orelse return error.InvalidHistoryItem;
            // Mid-conversation developer notices are contextual messages in Messages.
            const to_role = if (eql(u8, role, "assistant")) "assistant" else "user";
            if (content == .string) {
                try appendBlock(a, &messages, to_role, try object(a, .{ .type = "text", .text = content }));
            } else if (content == .array) {
                for (content.array.items) |part| {
                    if (part != .object) return error.InvalidHistoryItem;
                    const t = try str(part.object, "type");
                    const block = if (eql(u8, t, "input_image"))
                        try imageBlock(a, try str(part.object, "image_url"))
                    else if (eql(u8, t, "input_text"))
                        try object(a, .{ .type = "text", .text = try str(part.object, "text") })
                    else
                        return error.UnsupportedContentBlock;
                    try appendBlock(a, &messages, to_role, block);
                }
            } else return error.InvalidHistoryItem;
        }
    }
    const schema = (try json(a, llm.PTC_TOOL_SCHEMA_JSON)).array.items[0].object;
    const tools = [_]Value{try object(a, .{ .name = try str(schema, "name"), .description = try str(schema, "description"), .input_schema = schema.get("parameters").? })};
    const effort = cfg.reasoning_effort;
    const adaptive = !eql(u8, effort, "default") and !eql(u8, effort, "none");
    if (adaptive and std.meta.stringToEnum(enum { low, medium, high, xhigh, max }, effort) == null) return error.UnsupportedAnthropicEffort;
    const thinking: ?struct { type: []const u8 } = if (adaptive) .{ .type = "adaptive" } else if (eql(u8, effort, "none")) .{ .type = "disabled" } else null;
    const tier: ?[]const u8 = switch (cfg.tier) {
        .auto => null,
        .default => "standard_only",
        else => return error.UnsupportedAnthropicServiceTier,
    };
    return std.json.Stringify.valueAlloc(allocator, .{
        .model = cfg.model,
        .system = req.instructions,
        .messages = messages.items,
        .stream = true,
        .max_tokens = @as(u32, 8192),
        .tools = if (req.with_tools or has_tool_history) @as(?[]const Value, &tools) else null,
        .tool_choice = if (!req.with_tools and has_tool_history) @as(?struct { type: []const u8 }, .{ .type = "none" }) else null,
        .thinking = thinking,
        .output_config = if (adaptive) @as(?struct { effort: []const u8 }, .{ .effort = effort }) else null,
        .service_tier = tier,
    }, .{ .emit_null_optional_fields = false });
}

// Blocks arrive in index order; tool JSON, thinking signatures and text can span many events.
const Block = struct {
    value: Value,
    pieces: std.ArrayList(u8) = .empty,
    signature: std.ArrayList(u8) = .empty,
    closed: bool = false,
};

const Usage = struct {
    input_tokens: ?u64 = null,
    cache_creation_input_tokens: ?u64 = null,
    cache_read_input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,

    fn merge(self: *Usage, usage: ?Map) void {
        const fields = usage orelse return;
        inline for (@typeInfo(Usage).@"struct".field_names) |name| {
            if (frames.getIntField(fields, name)) |n| @field(self, name) = @intCast(@max(0, n));
        }
    }
};

fn indexOf(event: Map) !usize {
    const index = frames.getIntField(event, "index") orelse return error.MissingBlockIndex;
    return std.math.cast(usize, index) orelse error.InvalidBlockIndex;
}

pub fn readStream(allocator: Allocator, reader: *std.Io.Reader, hooks: llm.Hooks, cancel: *llm.Cancel) !llm.Outcome {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sse = SseReader.init(allocator, reader);
    defer sse.deinit();
    var blocks: std.ArrayList(Block) = .empty;
    var usage: Usage = .{};
    while (true) {
        if (cancel.isSet()) return error.Cancelled;
        const event = try sse.next() orelse return .{ .failed = try allocator.dupe(u8, "Anthropic stream ended before message_stop.") };
        var parsed = try std.json.parseFromSlice(Value, allocator, event.data, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidStreamEvent;
        const obj = parsed.value.object;
        const tag = try str(obj, "type");
        if (eql(u8, tag, "message_start")) {
            const msg = frames.getObjectField(obj, "message") orelse return error.InvalidStreamEvent;
            usage.merge(frames.getObjectField(msg, "usage"));
        } else if (eql(u8, tag, "content_block_start")) {
            if (try indexOf(obj) != blocks.items.len) return error.InvalidBlockIndex;
            // Own the original block, including opaque redacted thinking data.
            const start = try std.json.parseFromSliceLeaky(Value, a, event.data, .{ .allocate = .alloc_always });
            const value = start.object.get("content_block") orelse return error.InvalidStreamEvent;
            if (value != .object) return error.InvalidStreamEvent;
            try blocks.append(a, .{ .value = value });
        } else if (eql(u8, tag, "content_block_delta") or eql(u8, tag, "content_block_stop")) {
            const index = try indexOf(obj);
            if (index >= blocks.items.len or blocks.items[index].closed) return error.InvalidBlockIndex;
            const block = &blocks.items[index];
            if (eql(u8, tag, "content_block_stop")) {
                block.closed = true;
                continue;
            }
            const delta = frames.getObjectField(obj, "delta") orelse return error.InvalidStreamEvent;
            const kind = try str(delta, "type");
            if (eql(u8, kind, "text_delta")) {
                const piece = try str(delta, "text");
                try block.pieces.appendSlice(a, piece);
                if (hooks.on_text) |cb| cb(hooks.ctx, piece);
            } else if (eql(u8, kind, "thinking_delta")) {
                const piece = try str(delta, "thinking");
                try block.pieces.appendSlice(a, piece);
                if (hooks.on_reasoning) |cb| cb(hooks.ctx, piece);
            } else if (eql(u8, kind, "signature_delta")) {
                try block.signature.appendSlice(a, try str(delta, "signature"));
            } else if (eql(u8, kind, "input_json_delta")) {
                try block.pieces.appendSlice(a, try str(delta, "partial_json"));
            }
        } else if (eql(u8, tag, "message_delta")) {
            usage.merge(frames.getObjectField(obj, "usage"));
            if (frames.getObjectField(obj, "delta")) |delta| {
                const reason = frames.getStringField(delta, "stop_reason") orelse "";
                if (eql(u8, reason, "max_tokens") or eql(u8, reason, "model_context_window_exceeded") or eql(u8, reason, "refusal"))
                    return .{ .failed = try std.fmt.allocPrint(allocator, "Anthropic stopped the response: {s}", .{reason}) };
            }
        } else if (eql(u8, tag, "error")) {
            const detail = frames.getObjectField(obj, "error") orelse return error.InvalidStreamEvent;
            return .{ .failed = try allocator.dupe(u8, frames.getStringField(detail, "message") orelse "Anthropic stream error") };
        } else if (eql(u8, tag, "message_stop")) break;
    }
    if (cancel.isSet()) return error.Cancelled;
    var text: std.ArrayList(u8) = .empty;
    var reasoning: std.ArrayList(u8) = .empty;
    var content: std.ArrayList(Value) = .empty;
    var signed = false;
    var result: llm.TurnResult = .{ .text = &.{}, .reasoning = &.{}, .calls = .empty };
    errdefer result.deinit(allocator);
    for (blocks.items) |*block| {
        if (!block.closed) return error.IncompleteContentBlock;
        const obj = &block.value.object;
        const kind = try str(obj.*, "type");
        if (eql(u8, kind, "text") or eql(u8, kind, "thinking")) {
            const thought = eql(u8, kind, "thinking");
            const key = if (thought) "thinking" else "text";
            const full = try std.mem.concat(a, u8, &.{ frames.getStringField(obj.*, key) orelse "", block.pieces.items });
            try obj.put(a, key, .{ .string = full });
            if (thought) {
                signed = true;
                if (block.signature.items.len > 0) try obj.put(a, "signature", .{ .string = block.signature.items });
                try reasoning.appendSlice(a, full);
            } else try text.appendSlice(a, full);
        } else if (eql(u8, kind, "redacted_thinking")) {
            signed = true;
        } else if (eql(u8, kind, "tool_use")) {
            if (block.pieces.items.len > 0) try obj.put(a, "input", try json(a, block.pieces.items));
            const input = obj.get("input") orelse return error.InvalidToolInput;
            if (input != .object) return error.InvalidToolInput;
            const id = try allocator.dupe(u8, try str(obj.*, "id"));
            errdefer allocator.free(id);
            const name = try allocator.dupe(u8, try str(obj.*, "name"));
            errdefer allocator.free(name);
            const args = try std.json.Stringify.valueAlloc(allocator, input, .{});
            errdefer allocator.free(args);
            try result.calls.append(allocator, .{ .call_id = id, .name = name, .arguments = args });
        }
        try content.append(a, block.value);
    }
    if (signed) result.native_history = try std.json.Stringify.valueAlloc(allocator, .{ .type = native_type, .content = content.items }, .{});
    result.text = try allocator.dupe(u8, text.items);
    result.reasoning = try allocator.dupe(u8, reasoning.items);
    if (usage.input_tokens != null or usage.cache_read_input_tokens != null or usage.cache_creation_input_tokens != null) {
        result.input_tokens = (usage.input_tokens orelse 0) + (usage.cache_read_input_tokens orelse 0) + (usage.cache_creation_input_tokens orelse 0);
    }
    result.output_tokens = usage.output_tokens;
    return .{ .ok = result };
}

test "Messages usage retains missing sides and reported zero" {
    const a = std.testing.allocator;
    const stop = "data: {\"type\":\"message_stop\"}\n\n";
    const cases = [_]struct { usage: []const u8, input: ?u64, output: ?u64 }{
        .{ .usage = "{}", .input = null, .output = null },
        .{ .usage = "{\"usage\":{\"output_tokens\":0}}", .input = null, .output = 0 },
        .{ .usage = "{\"usage\":{\"input_tokens\":0}}", .input = 0, .output = null },
        .{ .usage = "{\"usage\":{\"cache_read_input_tokens\":7}}", .input = 7, .output = null },
    };
    for (cases) |case| {
        const stream = try std.fmt.allocPrint(a, "data: {{\"type\":\"message_start\",\"message\":{s}}}\n\n{s}", .{ case.usage, stop });
        defer a.free(stream);
        var reader: std.Io.Reader = .fixed(stream);
        var cancel = llm.Cancel.init(std.testing.io);
        var result = try readStream(a, &reader, .{}, &cancel);
        defer result.deinit(a);
        try std.testing.expectEqual(case.input, result.ok.input_tokens);
        try std.testing.expectEqual(case.output, result.ok.output_tokens);
    }
}
