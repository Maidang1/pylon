const std = @import("std");
const retry = @import("provider_retry.zig");
const llm = @import("responses.zig");
const frames = @import("../../core/protocol/frames.zig");
const SseReader = @import("../../core/sse.zig");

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

fn hasCall(call_ids: []const []const u8, call_id: []const u8) bool {
    for (call_ids) |known| if (eql(u8, known, call_id)) return true;
    return false;
}

/// The portable assistant text of a native turn is the same string the native
/// block already carries, so only an exact match is a duplicate. Anything else
/// (a gate result, a notice) is a distinct message and must reach the model.
fn isDuplicateText(native_text: []const u8, content: []const u8) bool {
    return content.len > 0 and eql(u8, native_text, content);
}

fn isCacheableBlockType(block_type: []const u8) bool {
    return eql(u8, block_type, "text") or eql(u8, block_type, "tool_result") or
        eql(u8, block_type, "tool_use") or eql(u8, block_type, "image");
}

fn markLastCacheableBlock(a: Allocator, messages: []Message) !void {
    if (messages.len == 0) return;
    const last_content = &messages[messages.len - 1].content;
    if (last_content.* != .array) return;
    const items = last_content.array.items;
    var i = items.len;
    while (i > 0) {
        i -= 1;
        if (items[i] != .object) continue;
        const block_type = frames.getStringField(items[i].object, "type") orelse continue;
        if (!isCacheableBlockType(block_type)) continue;
        try items[i].object.put(a, "cache_control", try object(a, .{ .type = "ephemeral" }));
        return;
    }
}

pub fn buildPayload(allocator: Allocator, cfg: llm.Config, req: llm.Request) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var messages: std.ArrayList(Message) = .empty;
    var native_assistant = false;
    // The portable items of the native turn that follows a native block repeat it;
    // remember what it already carried so only those duplicates are dropped.
    var native_text: std.ArrayList(u8) = .empty;
    var native_calls: std.ArrayList([]const u8) = .empty;
    var has_tool_history = false;
    for (req.items) |item| {
        const parsed = try json(a, item);
        if (parsed != .object) return error.InvalidHistoryItem;
        const obj = parsed.object;
        const kind = frames.getStringField(obj, "type") orelse "";
        if (!eql(u8, kind, native_type) and llm.isNativeHistory(item)) {
            native_assistant = false;
            continue;
        }
        const role = frames.getStringField(obj, "role") orelse "";
        if (eql(u8, kind, "function_call") or eql(u8, kind, "function_call_output")) has_tool_history = true;
        if (eql(u8, kind, native_type)) {
            const content = obj.get("content") orelse return error.InvalidHistoryItem;
            if (content != .array) return error.InvalidHistoryItem;
            native_text.clearRetainingCapacity();
            native_calls.clearRetainingCapacity();
            for (content.array.items) |block| {
                try appendBlock(a, &messages, "assistant", block);
                if (block != .object) continue;
                const block_type = frames.getStringField(block.object, "type") orelse "";
                if (eql(u8, block_type, "text")) {
                    if (frames.getStringField(block.object, "text")) |text| try native_text.appendSlice(a, text);
                } else if (eql(u8, block_type, "tool_use")) {
                    if (frames.getStringField(block.object, "id")) |id| try native_calls.append(a, id);
                }
            }
            native_assistant = true;
            continue;
        }
        // A later assistant message (for example the daemon quality-gate result)
        // is new information for the model even though the native block already
        // carried this turn's own text and calls.
        if (eql(u8, kind, "function_call")) {
            const call_id = try str(obj, "call_id");
            if (native_assistant and hasCall(native_calls.items, call_id)) continue;
        } else if (native_assistant and eql(u8, role, "assistant")) {
            if (obj.get("content")) |content| {
                if (content == .string and isDuplicateText(native_text.items, content.string)) continue;
            }
        }
        native_assistant = false;
        if (eql(u8, kind, "function_call")) {
            try appendBlock(a, &messages, "assistant", try object(a, .{ .type = "tool_use", .id = try str(obj, "call_id"), .name = try str(obj, "name"), .input = try json(a, try str(obj, "arguments")) }));
        } else if (eql(u8, kind, "function_call_output")) {
            const output = obj.get("output") orelse return error.InvalidHistoryItem;
            if (output == .array) {
                for (output.array.items) |*part| {
                    if (part.* != .object) return error.InvalidHistoryItem;
                    const t = try str(part.object, "type");
                    part.* = if (eql(u8, t, "input_image"))
                        try imageBlock(a, try str(part.object, "image_url"))
                    else if (eql(u8, t, "input_text"))
                        try object(a, .{ .type = "text", .text = try str(part.object, "text") })
                    else
                        return error.UnsupportedContentBlock;
                }
            } else if (output != .string) return error.InvalidHistoryItem;
            try appendBlock(a, &messages, "user", try object(a, .{ .type = "tool_result", .tool_use_id = try str(obj, "call_id"), .content = output }));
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
    try markLastCacheableBlock(a, messages.items);
    const schema = (try json(a, req.tool_schema)).array.items[0].object;
    var tools: std.ArrayList(Value) = .empty;
    try tools.append(a, try object(a, .{
        .name = try str(schema, "name"),
        .description = try str(schema, "description"),
        .input_schema = schema.get("parameters").?,
        .cache_control = try object(a, .{ .type = "ephemeral" }),
    }));
    if (req.web_search) try tools.append(a, try object(a, .{ .type = "web_search_20250305", .name = "web_search" }));
    const system: ?[1]Value = if (req.instructions.len > 0)
        .{try object(a, .{
            .type = "text",
            .text = req.instructions,
            .cache_control = try object(a, .{ .type = "ephemeral" }),
        })}
    else
        null;
    const effort = cfg.reasoning_effort;
    const adaptive = std.meta.stringToEnum(enum { low, medium, high, xhigh, max }, effort) != null;
    if (!adaptive and !eql(u8, effort, "default") and !eql(u8, effort, "none")) {
        std.log.warn("ignoring unsupported Anthropic reasoning_effort '{s}'; using default", .{effort});
    }
    const thinking: ?struct { type: []const u8 } = if (adaptive) .{ .type = "adaptive" } else if (eql(u8, effort, "none")) .{ .type = "disabled" } else null;
    const tier: ?[]const u8 = switch (cfg.tier) {
        .auto => null,
        .default => "standard_only",
        else => blk: {
            std.log.warn("ignoring unsupported Anthropic service_tier '{s}'; using auto", .{@tagName(cfg.tier)});
            break :blk null;
        },
    };
    var output: Value = .{ .object = .empty };
    if (adaptive) try output.object.put(a, "effort", .{ .string = effort });
    if (req.output_schema) |schema_json| try output.object.put(a, "format", try object(a, .{ .type = "json_schema", .schema = try json(a, schema_json) }));
    return std.json.Stringify.valueAlloc(allocator, .{
        .model = cfg.model,
        .system = system,
        .messages = messages.items,
        .stream = true,
        .max_tokens = @as(u32, 8192),
        .tools = if (req.with_tools or has_tool_history) @as(?[]const Value, tools.items) else null,
        .tool_choice = if (!req.with_tools and has_tool_history) @as(?struct { type: []const u8 }, .{ .type = "none" }) else null,
        .thinking = thinking,
        .output_config = if (output.object.count() > 0) @as(?Value, output) else null,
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
    ephemeral_5m_input_tokens: ?u64 = null,
    ephemeral_1h_input_tokens: ?u64 = null,

    fn merge(self: *Usage, usage: ?Map) void {
        const fields = usage orelse return;
        inline for (.{ "input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens" }) |name| {
            if (frames.getIntField(fields, name)) |n| @field(self, name) = @intCast(@max(0, n));
        }
        if (frames.getObjectField(fields, "cache_creation")) |creation| {
            inline for (.{ "ephemeral_5m_input_tokens", "ephemeral_1h_input_tokens" }) |name| {
                if (frames.getIntField(creation, name)) |n| @field(self, name) = @intCast(@max(0, n));
            }
        }
    }

    fn meter(self: Usage) llm.Meter {
        var creation = self.cache_creation_input_tokens;
        if (creation == null and (self.ephemeral_5m_input_tokens != null or self.ephemeral_1h_input_tokens != null))
            creation = (self.ephemeral_5m_input_tokens orelse 0) + (self.ephemeral_1h_input_tokens orelse 0);
        return .{
            .input_tokens = if (self.input_tokens != null or self.cache_read_input_tokens != null or creation != null)
                (self.input_tokens orelse 0) + (self.cache_read_input_tokens orelse 0) + (creation orelse 0)
            else
                null,
            .output_tokens = self.output_tokens,
            .cache_read_tokens = self.cache_read_input_tokens,
            .cache_creation_tokens = creation,
            .cache_write_1h_tokens = self.ephemeral_1h_input_tokens,
        };
    }
};

fn indexOf(event: Map) !usize {
    const index = frames.getIntField(event, "index") orelse return error.MissingBlockIndex;
    return std.math.cast(usize, index) orelse error.InvalidBlockIndex;
}

pub fn readStream(allocator: Allocator, reader: *std.Io.Reader, hooks: llm.Hooks, cancel: *llm.Cancel) !llm.Outcome {
    var attempt: retry.Attempt = .{};
    return readAttempt(allocator, reader, hooks, cancel, &attempt);
}

pub fn readAttempt(allocator: Allocator, reader: *std.Io.Reader, hooks: llm.Hooks, cancel: *llm.Cancel, attempt: *retry.Attempt) !llm.Outcome {
    return readStreamInner(allocator, reader, hooks, cancel, attempt) catch |err| switch (err) {
        error.ReadFailed, error.UnexpectedEndOfInput => {
            attempt.transient = true;
            return .{ .failed = try std.fmt.allocPrint(allocator, "Anthropic stream interrupted ({s}) before message_stop.", .{@errorName(err)}) };
        },
        error.Cancelled, error.OutOfMemory => return err,
        else => .{ .failed = try std.fmt.allocPrint(allocator, "Anthropic stream failed ({s}); partial output was discarded. Try again.", .{@errorName(err)}) },
    };
}

fn readStreamInner(allocator: Allocator, reader: *std.Io.Reader, hooks: llm.Hooks, cancel: *llm.Cancel, attempt: *retry.Attempt) !llm.Outcome {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sse = SseReader.init(allocator, reader);
    defer sse.deinit();
    var blocks: std.ArrayList(Block) = .empty;
    var usage: Usage = .{};
    defer {
        const counts = usage.meter();
        if (counts.input_tokens != null or counts.output_tokens != null) attempt.reported = counts;
    }
    var paused = false;
    while (true) {
        if (cancel.isSet()) return error.Cancelled;
        const next = sse.next() catch |err| {
            if (cancel.isSet()) return error.Cancelled;
            return err;
        };
        if (cancel.isSet()) return error.Cancelled;
        const event = next orelse {
            attempt.transient = true;
            return .{ .failed = try allocator.dupe(u8, "Anthropic stream ended before message_stop.") };
        };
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
            const kind = try str(value.object, "type");
            if (eql(u8, kind, "server_tool_use") or eql(u8, kind, "tool_use")) attempt.tool_seen = true;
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
            } else if (eql(u8, kind, "citations_delta")) {
                const citation = delta.get("citation") orelse return error.InvalidStreamEvent;
                if (citation != .object) return error.InvalidStreamEvent;
                const slot = try block.value.object.getOrPut(a, "citations");
                if (!slot.found_existing) slot.value_ptr.* = .{ .array = std.array_list.Managed(Value).init(a) };
                if (slot.value_ptr.* != .array) return error.InvalidStreamEvent;
                try slot.value_ptr.array.append(try json(a, try std.json.Stringify.valueAlloc(a, citation, .{})));
                if (frames.getStringField(citation.object, "url")) |url| if (hooks.on_search) |cb| cb(hooks.ctx, url);
            } else if (eql(u8, kind, "signature_delta")) {
                try block.signature.appendSlice(a, try str(delta, "signature"));
            } else if (eql(u8, kind, "input_json_delta")) {
                try block.pieces.appendSlice(a, try str(delta, "partial_json"));
            }
        } else if (eql(u8, tag, "message_delta")) {
            usage.merge(frames.getObjectField(obj, "usage"));
            if (frames.getObjectField(obj, "delta")) |delta| {
                const reason = frames.getStringField(delta, "stop_reason") orelse "";
                paused = eql(u8, reason, "pause_turn");
                if (llm.isOutputLimit(reason)) return .{ .failed = try llm.outputLimitMessage(allocator, reason) };
                if (eql(u8, reason, "tool_use")) attempt.tool_seen = true;
                if (eql(u8, reason, "model_context_window_exceeded") or eql(u8, reason, "refusal"))
                    return .{ .failed = try std.fmt.allocPrint(allocator, "Anthropic stopped the response: {s}", .{reason}) };
            }
        } else if (eql(u8, tag, "error")) {
            const detail = frames.getObjectField(obj, "error") orelse return error.InvalidStreamEvent;
            attempt.providerError(detail);
            return .{ .failed = try allocator.dupe(u8, frames.getStringField(detail, "message") orelse "Anthropic stream error") };
        } else if (eql(u8, tag, "message_stop")) break;
    }
    if (cancel.isSet()) return error.Cancelled;
    var text: std.ArrayList(u8) = .empty;
    var reasoning: std.ArrayList(u8) = .empty;
    var content: std.ArrayList(Value) = .empty;
    var preserve_native = paused;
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
                preserve_native = true;
                if (block.signature.items.len > 0) try obj.put(a, "signature", .{ .string = block.signature.items });
                try reasoning.appendSlice(a, full);
            } else try text.appendSlice(a, full);
        } else if (eql(u8, kind, "server_tool_use")) {
            preserve_native = true;
            if (block.pieces.items.len > 0) try obj.put(a, "input", try json(a, block.pieces.items));
            if (frames.getObjectField(obj.*, "input")) |input| if (frames.getStringField(input, "query")) |q| if (hooks.on_search) |cb| cb(hooks.ctx, q);
        } else if (eql(u8, kind, "redacted_thinking")) {
            preserve_native = true;
        } else if (eql(u8, kind, "tool_use")) {
            var raw_invalid: ?[]const u8 = null;
            if (block.pieces.items.len > 0) {
                if (json(a, block.pieces.items) catch null) |parsed_input| {
                    try obj.put(a, "input", parsed_input);
                } else {
                    raw_invalid = block.pieces.items;
                    try obj.put(a, "input", .{ .object = .empty });
                }
            }
            const input = obj.get("input") orelse Value{ .object = .empty };
            const args = if (raw_invalid) |bad|
                try allocator.dupe(u8, bad)
            else if (input == .object)
                try std.json.Stringify.valueAlloc(allocator, input, .{})
            else blk: {
                const s = try std.json.Stringify.valueAlloc(allocator, input, .{});
                try obj.put(a, "input", .{ .object = .empty });
                break :blk s;
            };
            errdefer allocator.free(args);
            const id = try allocator.dupe(u8, try str(obj.*, "id"));
            errdefer allocator.free(id);
            const name = try allocator.dupe(u8, try str(obj.*, "name"));
            errdefer allocator.free(name);
            try result.calls.append(allocator, .{ .call_id = id, .name = name, .arguments = args });
        }
        try content.append(a, block.value);
    }
    result.provider_continuation = paused;
    result.tool_activity = attempt.tool_seen;
    if (preserve_native) result.native_history = try std.json.Stringify.valueAlloc(allocator, .{ .type = native_type, .content = content.items }, .{});
    result.text = try allocator.dupe(u8, text.items);
    result.reasoning = try allocator.dupe(u8, reasoning.items);
    const meter = usage.meter();
    inline for (comptime std.meta.fieldNames(llm.Meter)) |name| @field(result, name) = @field(meter, name);
    return .{ .ok = result };
}

test "Messages usage retains missing sides and reported zero" {
    const a = std.testing.allocator;
    const stop = "data: {\"type\":\"message_stop\"}\n\n";
    const cases = [_]struct { usage: []const u8, input: ?u64, output: ?u64, cache_read: ?u64, cache_create: ?u64 }{
        .{ .usage = "{}", .input = null, .output = null, .cache_read = null, .cache_create = null },
        .{ .usage = "{\"usage\":{\"output_tokens\":0}}", .input = null, .output = 0, .cache_read = null, .cache_create = null },
        .{ .usage = "{\"usage\":{\"input_tokens\":0}}", .input = 0, .output = null, .cache_read = null, .cache_create = null },
        .{ .usage = "{\"usage\":{\"cache_read_input_tokens\":7,\"cache_creation_input_tokens\":3}}", .input = 10, .output = null, .cache_read = 7, .cache_create = 3 },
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
        try std.testing.expectEqual(case.cache_read, result.ok.cache_read_tokens);
        try std.testing.expectEqual(case.cache_create, result.ok.cache_creation_tokens);
    }
}

test "native block dedupe drops only the portable mirrors of its own turn" {
    const a = std.testing.allocator;
    const payload = try buildPayload(a, .{ .model = "model", .base_url = "", .api_key = "" }, .{
        .instructions = "",
        .items = &.{
            // One native assistant turn: thinking, text and a tool call.
            \\{"type":"pylon_anthropic_content","content":[{"type":"thinking","thinking":"plan"},{"type":"text","text":"answer"},{"type":"tool_use","id":"toolu_1","name":"python_repl","input":{"code":"1"}}]}
            ,
            // Portable mirrors of that same turn: duplicates, dropped.
            \\{"role":"assistant","content":"answer"}
            ,
            \\{"type":"function_call","call_id":"toolu_1","name":"python_repl","arguments":"{}"}
            ,
            \\{"type":"function_call_output","call_id":"toolu_1","output":"1"}
            ,
            // A later assistant message is new information: kept verbatim.
            \\{"role":"assistant","content":"Daemon quality gate result: failed exit 1"}
            ,
            \\{"role":"user","content":"continue"}
            ,
        },
    });
    defer a.free(payload);

    var parsed = try std.json.parseFromSlice(Value, a, payload, .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    var answers: usize = 0;
    var tool_uses: usize = 0;
    var tool_results: usize = 0;
    var gate_seen = false;
    for (messages) |message| {
        const role = frames.getStringField(message.object, "role").?;
        for (message.object.get("content").?.array.items) |block| {
            const block_type = frames.getStringField(block.object, "type").?;
            if (eql(u8, block_type, "tool_result")) {
                tool_results += 1;
                try std.testing.expectEqualStrings("1", frames.getStringField(block.object, "content").?);
                continue;
            }
            if (!eql(u8, role, "assistant")) continue;
            if (eql(u8, block_type, "text")) {
                const text = frames.getStringField(block.object, "text").?;
                if (eql(u8, text, "answer")) answers += 1;
                if (std.mem.indexOf(u8, text, "quality gate") != null) gate_seen = true;
            } else if (eql(u8, block_type, "tool_use")) {
                tool_uses += 1;
                try std.testing.expectEqualStrings("toolu_1", frames.getStringField(block.object, "id").?);
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 1), answers); // portable copy is not duplicated
    try std.testing.expect(gate_seen); // distinct assistant message survives the native block
    try std.testing.expectEqual(@as(usize, 1), tool_uses); // call matched by id, not by position
    try std.testing.expectEqual(@as(usize, 1), tool_results);
}

test "Anthropic buildPayload sets ephemeral cache_control on system, tools, and last cacheable block" {
    const a = std.testing.allocator;
    const payload = try buildPayload(a, .{ .model = "claude", .base_url = "", .api_key = "" }, .{
        .instructions = "sys prompt",
        .items = &.{
            \\{"role":"user","content":"first"}
            ,
            \\{"type":"pylon_anthropic_content","content":[{"type":"text","text":"reply"},{"type":"thinking","thinking":"thought"}]}
            ,
        },
    });
    defer a.free(payload);
    var parsed = try std.json.parseFromSlice(Value, a, payload, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    const sys = root.get("system").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), sys.len);
    try std.testing.expectEqualStrings("sys prompt", frames.getStringField(sys[0].object, "text").?);
    try std.testing.expectEqualStrings("ephemeral", frames.getStringField(frames.getObjectField(sys[0].object, "cache_control").?, "type").?);

    const tool = root.get("tools").?.array.items[0].object;
    try std.testing.expectEqualStrings("ephemeral", frames.getStringField(frames.getObjectField(tool, "cache_control").?, "type").?);

    const msgs = root.get("messages").?.array.items;
    const last_blocks = msgs[msgs.len - 1].object.get("content").?.array.items;
    // thinking block must not get cache_control; preceding text block does.
    try std.testing.expect(last_blocks[1].object.get("cache_control") == null);
    try std.testing.expectEqualStrings("ephemeral", frames.getStringField(frames.getObjectField(last_blocks[0].object, "cache_control").?, "type").?);

    const empty_sys = try buildPayload(a, .{ .model = "claude", .base_url = "", .api_key = "" }, .{
        .instructions = "",
        .items = &.{"{\"role\":\"user\",\"content\":\"hi\"}"},
    });
    defer a.free(empty_sys);
    var parsed_empty = try std.json.parseFromSlice(Value, a, empty_sys, .{});
    defer parsed_empty.deinit();
    try std.testing.expect(parsed_empty.value.object.get("system") == null);
}

test "Anthropic buildPayload degrades unsupported effort and tier without failing" {
    const a = std.testing.allocator;
    const payload = try buildPayload(a, .{ .model = "claude", .base_url = "", .api_key = "", .reasoning_effort = "ultra", .tier = .priority }, .{
        .instructions = "hi",
        .items = &.{"{\"role\":\"user\",\"content\":\"hello\"}"},
    });
    defer a.free(payload);
    var parsed = try std.json.parseFromSlice(Value, a, payload, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("thinking") == null);
    try std.testing.expect(parsed.value.object.get("service_tier") == null);
}

test "Anthropic readStream turns protocol errors into failed outcome and preserves valid calls beside malformed tool JSON" {
    const a = std.testing.allocator;
    {
        var reader: std.Io.Reader = .fixed("data: {\"type\":\"content_block_stop\",\"index\":9}\n\n");
        var cancel = llm.Cancel.init(std.testing.io);
        var out = try readStream(a, &reader, .{}, &cancel);
        defer out.deinit(a);
        try std.testing.expect(out == .failed);
        try std.testing.expect(std.mem.indexOf(u8, out.failed, "InvalidBlockIndex") != null);
    }
    {
        const stream =
            \\data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}
            \\
            \\data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"kept"}}
            \\
            \\data: {"type":"content_block_stop","index":0}
            \\
            \\data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"t1","name":"python_repl","input":{}}}
            \\
            \\data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"code\":"}}
            \\
            \\data: {"type":"content_block_stop","index":1}
            \\
            \\data: {"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"t2","name":"python_repl","input":{}}}
            \\
            \\data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"code\":\"1\"}"}}
            \\
            \\data: {"type":"content_block_stop","index":2}
            \\
            \\data: {"type":"message_stop"}
            \\
        ;
        var reader: std.Io.Reader = .fixed(stream);
        var cancel = llm.Cancel.init(std.testing.io);
        var out = try readStream(a, &reader, .{}, &cancel);
        defer out.deinit(a);
        try std.testing.expect(out == .ok);
        try std.testing.expectEqualStrings("kept", out.ok.text);
        try std.testing.expectEqual(@as(usize, 2), out.ok.calls.items.len);
        try std.testing.expectEqualStrings("{\"code\":", out.ok.calls.items[0].arguments);
        try std.testing.expectEqualStrings("{\"code\":\"1\"}", out.ok.calls.items[1].arguments);
    }
}

test "Messages requests retain effort alongside output format and hosted search" {
    const a = std.testing.allocator;
    const raw = try buildPayload(a, .{ .base_url = "", .api_key = "", .model = "mock", .reasoning_effort = "high" }, .{
        .instructions = "",
        .items = &.{},
        .output_schema = "{\"type\":\"object\"}",
        .web_search = true,
    });
    defer a.free(raw);
    var p = try std.json.parseFromSlice(Value, a, raw, .{});
    defer p.deinit();
    const output = p.value.object.get("output_config").?.object;
    try std.testing.expectEqualStrings("high", output.get("effort").?.string);
    try std.testing.expectEqualStrings("json_schema", output.get("format").?.object.get("type").?.string);
    try std.testing.expectEqualStrings("object", output.get("format").?.object.get("schema").?.object.get("type").?.string);
    const tools = p.value.object.get("tools").?.array.items;
    try std.testing.expectEqualStrings("web_search", tools[1].object.get("name").?.string);
}

test "Messages thinking and redacted thinking alone leave an empty reply with usage" {
    const stream =
        \\data: {"type":"message_start","message":{"usage":{"input_tokens":12000,"cache_read_input_tokens":50000}}}
        \\
        \\data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"planning"}}
        \\
        \\data: {"type":"content_block_stop","index":0}
        \\
        \\data: {"type":"content_block_start","index":1,"content_block":{"type":"redacted_thinking","data":"opaque"}}
        \\
        \\data: {"type":"content_block_stop","index":1}
        \\
        \\data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":2000}}
        \\
        \\data: {"type":"message_stop"}
        \\
    ;
    var reader: std.Io.Reader = .fixed(stream);
    var cancel = llm.Cancel.init(std.testing.io);
    var out = try readStream(std.testing.allocator, &reader, .{}, &cancel);
    defer out.deinit(std.testing.allocator);
    try std.testing.expect(out == .ok);
    try std.testing.expectEqual(.empty, out.ok.reply());
    try std.testing.expectEqualStrings("planning", out.ok.reasoning);
    try std.testing.expectEqual(62_000, out.ok.input_tokens.?);
    try std.testing.expectEqual(2_000, out.ok.output_tokens.?);
}

test "hosted web search pause preserves server blocks for the continuation" {
    const stream =
        \\data: {"type":"content_block_start","index":0,"content_block":{"type":"server_tool_use","id":"srv1","name":"web_search","input":{}}}
        \\
        \\data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"query\":\"current docs\"}"}}
        \\
        \\data: {"type":"content_block_stop","index":0}
        \\
        \\data: {"type":"message_delta","delta":{"stop_reason":"pause_turn"}}
        \\
        \\data: {"type":"message_stop"}
        \\
        \\
    ;
    var reader: std.Io.Reader = .fixed(stream);
    var cancel = llm.Cancel.init(std.testing.io);
    var out = try readStream(std.testing.allocator, &reader, .{}, &cancel);
    defer out.deinit(std.testing.allocator);
    try std.testing.expect(out == .ok);
    try std.testing.expect(out.ok.provider_continuation);
    try std.testing.expectEqual(.continuation, out.ok.reply());
    try std.testing.expectEqual(@as(usize, 0), out.ok.calls.items.len);
    try std.testing.expect(std.mem.find(u8, out.ok.native_history.?, "current docs") != null);
}
