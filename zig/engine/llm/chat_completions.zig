//! OpenAI Chat Completions wire format. The journal keeps portable items.
const std = @import("std");
const llm = @import("responses.zig");
const mistral = @import("mistral.zig");
pub const isNativeHistory = mistral.isNativeHistory;
const retry = @import("provider_retry.zig");
const frames = @import("../../core/protocol/frames.zig");
const SseReader = @import("../../core/sse.zig");
const Allocator = std.mem.Allocator;
const S = []const u8;
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const eql = std.mem.eql;

pub fn streamPath(cfg: llm.Config) S {
    if (mistral.matches(cfg) and !std.mem.endsWith(u8, std.mem.trimEnd(u8, cfg.base_url, "/"), "/v1"))
        return "v1/chat/completions";
    return "chat/completions";
}

pub fn mistralAffinity(cfg: llm.Config, hooks: llm.Hooks) ?S {
    if (!mistral.matches(cfg)) return null;
    return hooks.session_id orelse hooks.helper_session_id;
}

fn parse(a: Allocator, bytes: S) !Value {
    return std.json.parseFromSliceLeaky(Value, a, bytes, .{});
}

fn str(obj: Map, key: S) !S {
    return frames.getStringField(obj, key) orelse error.MissingMessageField;
}

fn object(a: Allocator, fields: anytype) !Value {
    var v = Value{ .object = .empty };
    inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| {
        const field = @field(fields, name);
        try v.object.put(a, name, if (@TypeOf(field) == Value) field else .{ .string = field });
    }
    return v;
}

fn array(a: Allocator) Value {
    return .{ .array = std.array_list.Managed(Value).init(a) };
}

fn block(a: Allocator, part: Value, is_mistral: bool) !Value {
    if (part != .object) return error.InvalidHistoryItem;
    const kind = try str(part.object, "type");
    if (eql(u8, kind, "input_text") or eql(u8, kind, "output_text"))
        return object(a, .{ .type = "text", .text = try str(part.object, "text") });
    if (eql(u8, kind, "input_image")) {
        if (is_mistral) return object(a, .{ .type = "image_url", .image_url = try str(part.object, "image_url") });
        var image = try object(a, .{ .url = try str(part.object, "image_url") });
        if (part.object.get("detail")) |detail| try image.object.put(a, "detail", detail);
        return object(a, .{ .type = "image_url", .image_url = image });
    }
    if (is_mistral and eql(u8, kind, "input_video"))
        return object(a, .{ .type = "text", .text = mistral.video });
    return error.UnsupportedContentBlock;
}

// An imported Responses call may use "call_id|item_id". The Chat API
// expects only the call part, consistently on the call and its result.
fn wireId(a: Allocator, id: S) !S {
    const end = std.mem.indexOfScalar(u8, id, '|') orelse return id;
    const clean = try a.dupe(u8, id[0..@min(40, end)]);
    for (clean) |*c| {
        if (!std.ascii.isAlphanumeric(c.*) and c.* != '_' and c.* != '-') c.* = '_';
    }
    return clean;
}

const History = struct {
    a: Allocator,
    mistral_cfg: ?llm.Config = null,
    ids: mistral.Ids = .{},
    mirror: ?S = null,
    native_calls: []const Value = &.{},
    messages: std.ArrayList(Value) = .empty,
    images: std.ArrayList(Value) = .empty,
    pending: std.ArrayList(struct { source: S, wire: S, name: S }) = .empty,
    has_calls: bool = false,

    fn message(self: *History, role: S, content: Value) !void {
        try self.messages.append(self.a, try object(self.a, .{ .role = role, .content = content }));
    }

    fn call(self: *History, obj: Map) !void {
        // Pylon journals a turn as optional assistant text, then every call,
        // then every output. Chat requires just one assistant tool_calls list.
        const a = self.a;
        const name = try str(obj, "name");
        if (std.mem.trim(u8, name, " \r\n\t").len == 0) return;
        const id = try str(obj, "call_id");
        const wire = if (self.mistral_cfg != null) blk: {
            if (self.native_calls.len > 0) {
                const first = self.native_calls[0];
                self.native_calls = self.native_calls[1..];
                if (first == .string and eql(u8, id, first.string)) break :blk id;
            }
            break :blk try self.ids.normalize(a, id);
        } else try wireId(a, id);
        const rows = self.messages.items;
        if (rows.len == 0 or !eql(u8, try str(rows[rows.len - 1].object, "role"), "assistant")) {
            try self.finishGroup();
            if (self.mistral_cfg != null)
                try self.messages.append(a, try object(a, .{ .role = "assistant" }))
            else
                try self.message("assistant", .null);
        }
        const last = &self.messages.items[self.messages.items.len - 1].object;
        const calls = try last.getOrPut(a, "tool_calls");
        if (!calls.found_existing) calls.value_ptr.* = array(a);
        var entry = try object(a, .{
            .id = wire,
            .type = "function",
            .function = try object(a, .{ .name = name, .arguments = try str(obj, "arguments") }),
        });
        if (self.mistral_cfg != null) try entry.object.put(a, "index", .{ .integer = 0 });
        try calls.value_ptr.array.append(entry);
        try self.pending.append(a, .{ .source = id, .wire = wire, .name = name });
        self.has_calls = true;
    }

    fn mistralOutput(self: *History, id: S, name: S, text: S, failed: bool) !void {
        const a = self.a;
        const supported = mistral.supportsImages(self.mistral_cfg.?.model);
        var content = array(a);
        const body = try mistral.toolText(a, text, self.images.items.len != 0, supported, failed);
        try content.array.append(try object(a, .{ .type = "text", .text = body }));
        if (supported) try content.array.appendSlice(self.images.items);
        self.images.clearRetainingCapacity();
        try self.messages.append(a, try object(a, .{
            .role = "tool",
            .tool_call_id = id,
            .name = name,
            .content = content,
        }));
    }

    fn tool(self: *History, obj: Map) !void {
        const a = self.a;
        const id = try str(obj, "call_id");
        const match = for (self.pending.items, 0..) |expected, i| {
            if (eql(u8, expected.source, id)) break self.pending.orderedRemove(i);
        } else return; // Orphan output after a branch change or import.
        const output = obj.get("output") orelse return error.InvalidHistoryItem;
        const content = switch (output) {
            .string => output.string,
            .array => |parts| blk: {
                const before = self.images.items.len;
                var text: std.ArrayList(S) = .empty;
                for (parts.items) |part| {
                    const item = try block(a, part, self.mistral_cfg != null);
                    if (frames.getStringField(item.object, "text")) |line|
                        try text.append(a, line)
                    else
                        try self.images.append(a, item);
                }
                const joined = try std.mem.join(a, "\n", text.items);
                if (self.mistral_cfg == null and joined.len == 0 and before != self.images.items.len) break :blk "(see attached image)";
                break :blk joined;
            },
            else => return error.InvalidHistoryItem,
        };
        if (self.mistral_cfg != null) {
            const failed = frames.getBoolField(obj, "is_error") orelse frames.getBoolField(obj, "isError") orelse false;
            return self.mistralOutput(match.wire, match.name, content, failed);
        }
        try self.messages.append(a, try object(a, .{
            .role = "tool",
            .tool_call_id = match.wire,
            .content = content,
        }));
    }

    // A restored or imported session can end mid-call. Account for every
    // missing result before the next message, without executing anything.
    fn finishGroup(self: *History) !void {
        for (self.pending.items) |expected| {
            if (self.mistral_cfg != null) {
                try self.mistralOutput(expected.wire, expected.name, "No result provided", true);
                continue;
            }
            try self.messages.append(self.a, try object(self.a, .{
                .role = "tool",
                .tool_call_id = expected.wire,
                .content = "No result provided",
            }));
        }
        self.pending.clearRetainingCapacity();
        // A user image must never separate two outputs of a parallel call.
        if (self.images.items.len == 0) return;
        var content = array(self.a);
        try content.array.append(try object(self.a, .{ .type = "text", .text = "Attached image(s) from tool result:" }));
        try content.array.appendSlice(self.images.items);
        try self.message("user", content);
        self.images.clearRetainingCapacity();
    }

    fn append(self: *History, raw: S) !void {
        const mirror = self.mirror;
        self.mirror = null;
        const native_mistral = isNativeHistory(raw);
        if (native_mistral or llm.isNativeHistory(raw)) {
            self.native_calls = &.{};
            if (!native_mistral) return;
            const cfg = self.mistral_cfg orelse return;
            const item = try parse(self.a, raw);
            if (item != .object or !mistral.compatible(cfg, item.object)) return;
            const native = item.object.get("content") orelse return error.InvalidHistoryItem;
            if (native != .array) return error.InvalidHistoryItem;
            try self.finishGroup();
            if (native.array.items.len != 0) try self.message("assistant", native);
            self.mirror = frames.getStringField(item.object, "text");
            if (item.object.get("call_ids")) |ids| {
                if (ids == .array) self.native_calls = ids.array.items;
            }
            return;
        }
        const item = try parse(self.a, raw);
        if (item != .object) return error.InvalidHistoryItem;
        const obj = item.object;
        const kind = frames.getStringField(obj, "type") orelse "";
        if (eql(u8, kind, "function_call")) return self.call(obj);
        if (mirror) |text| {
            if (eql(u8, frames.getStringField(obj, "role") orelse "", "assistant") and
                eql(u8, frames.getStringField(obj, "content") orelse "", text)) return;
        }
        self.native_calls = &.{};
        if (eql(u8, kind, "function_call_output")) return self.tool(obj);
        try self.finishGroup();
        const role = try str(obj, "role");
        var content = obj.get("content") orelse return error.InvalidHistoryItem;
        if (content == .array) {
            var n: usize = 0;
            for (content.array.items) |part| {
                const converted = try block(self.a, part, self.mistral_cfg != null);
                if (self.mistral_cfg) |cfg| {
                    if (converted.object.contains("image_url") and !mistral.supportsImages(cfg.model)) continue;
                }
                content.array.items[n] = converted;
                n += 1;
            }
            if (n == 0 and content.array.items.len > 0) content = .{ .string = mistral.omitted_image } else content.array.items.len = n;
        } else if (content != .string) {
            return error.InvalidHistoryItem;
        } else if (self.mistral_cfg != null and eql(u8, role, "assistant")) {
            if (std.mem.trim(u8, content.string, " \t\r\n").len == 0) return;
            const part = try object(self.a, .{ .type = "text", .text = content.string });
            content = array(self.a);
            try content.array.append(part);
        }
        try self.message(if (eql(u8, role, "developer")) "system" else role, content);
    }
};

pub fn buildPayload(allocator: Allocator, cfg: llm.Config, req: llm.Request) ![]u8 {
    if (req.web_search) return error.ChatCompletionsWebSearchUnsupported;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const is_mistral = mistral.matches(cfg);
    var history = History{ .a = a, .mistral_cfg = if (is_mistral) cfg else null };
    if (req.instructions.len != 0) try history.message("system", .{ .string = req.instructions });
    for (req.items) |item| try history.append(item);
    try history.finishGroup();

    var tools: std.ArrayList(Value) = .empty;
    if (req.with_tools) {
        const schemas = try parse(a, req.tool_schema);
        if (schemas != .array) return error.InvalidToolSchema;
        for (schemas.array.items) |schema| {
            if (schema != .object or !eql(u8, try str(schema.object, "type"), "function")) return error.InvalidToolSchema;
            var function = schema;
            _ = function.object.orderedRemove("type");
            if (frames.getStringField(function.object, "name") == null) return error.InvalidToolSchema;
            if (is_mistral) try function.object.put(a, "strict", .{ .bool = false });
            try tools.append(a, try object(a, .{ .type = "function", .function = function }));
        }
    }
    const format = if (req.output_schema) |raw| .{
        .type = "json_schema",
        .json_schema = .{ .name = "result", .strict = true, .schema = try parse(a, raw) },
    } else null;
    const reasoning = is_mistral and mistral.reasoning(cfg);
    const effort: ?S = if (is_mistral)
        (if (reasoning and mistral.usesEffort(cfg.model)) "high" else null)
    else if (!eql(u8, cfg.reasoning_effort, "default")) cfg.reasoning_effort else null;
    const StreamOptions = struct { include_usage: bool = true };
    return std.json.Stringify.valueAlloc(allocator, .{
        .model = cfg.model,
        .messages = history.messages.items,
        .stream = true,
        .stream_options = if (is_mistral) null else @as(?StreamOptions, .{}),
        .tools = if ((!is_mistral and history.has_calls) or tools.items.len > 0) @as(?[]const Value, tools.items) else null,
        .parallel_tool_calls = if (!is_mistral and tools.items.len > 0) @as(?bool, true) else null,
        .response_format = format,
        .reasoning_effort = effort,
        .prompt_mode = if (reasoning and !mistral.usesEffort(cfg.model)) @as(?S, "reasoning") else null,
        .service_tier = if (!is_mistral and cfg.tier != .auto) @as(?S, @tagName(cfg.tier)) else null,
    }, .{ .emit_null_optional_fields = false });
}

fn count(obj: Map, key: S) ?u64 {
    const n = frames.getIntField(obj, key) orelse return null;
    return if (n >= 0) @intCast(n) else null;
}

pub fn mergeUsage(meter: *llm.Meter, obj: Map) void {
    if (frames.getStringField(obj, "service_tier")) |tier| {
        if (std.meta.stringToEnum(llm.ServiceTier, tier)) |value| meter.service_tier = value;
    }
    const usage = frames.getObjectField(obj, "usage") orelse blk: {
        // Moonshot-compatible streams may put usage on the first choice.
        const choices = obj.get("choices") orelse return;
        if (choices != .array or choices.array.items.len == 0) return;
        const first = choices.array.items[0];
        if (first != .object) return;
        break :blk frames.getObjectField(first.object, "usage") orelse return;
    };
    if (count(usage, "prompt_tokens")) |n| meter.input_tokens = n;
    if (count(usage, "completion_tokens")) |n| meter.output_tokens = n;
    const details = frames.getObjectField(usage, "prompt_tokens_details") orelse Map.empty;
    const writes = count(details, "cache_write_tokens");
    if (writes) |n| meter.cache_creation_tokens = n;
    if (count(details, "cached_tokens") orelse count(usage, "prompt_cache_hit_tokens")) |cached| {
        // OpenRouter reports independent reads and writes. Some compatible
        // gateways include current writes in the cached count instead.
        const written = writes orelse 0;
        const separate = cached < written or ((cached +| written) <= (meter.input_tokens orelse 0) and
            (usage.contains("cost") or usage.contains("is_byok") or usage.contains("cost_details")));
        meter.cache_read_tokens = if (separate) cached else cached -| written;
    }
}

const Pending = struct {
    index: ?u64,
    id: S = "",
    name: std.ArrayList(u8) = .empty,
    arguments: std.ArrayList(u8) = .empty,
};

const Stream = struct {
    a: Allocator,
    mistral_cfg: ?llm.Config = null,
    blocks: mistral.Blocks = .{},
    text: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    refusal: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(Pending) = .empty,
    finish: S = "",
    usage: llm.Meter = .{},

    fn tool(self: *Stream, index: ?u64, id: S, function: Map) !void {
        const is_mistral = self.mistral_cfg != null;
        self.blocks.boundary = true;
        const pending = for (self.calls.items) |*p| {
            if ((index != null and p.index == index) or (!is_mistral and id.len != 0 and eql(u8, p.id, id))) break p;
        } else blk: {
            if (index == null and id.len == 0) {
                if (self.calls.items.len == 1) break :blk &self.calls.items[0];
                if (self.calls.items.len > 1) return error.AmbiguousToolCallDelta;
            }
            const entry = try self.calls.addOne(self.a);
            entry.* = .{ .index = index };
            break :blk entry;
        };
        if (pending.index == null) pending.index = index;
        if (id.len != 0 and (if (is_mistral) !eql(u8, id, "null") else pending.id.len == 0))
            pending.id = try self.a.dupe(u8, id);
        if (frames.getStringField(function, "name")) |name| {
            if (is_mistral and name.len != 0) pending.name.clearRetainingCapacity();
            if (!eql(u8, pending.name.items, name)) try pending.name.appendSlice(self.a, name);
        }
        if (function.get("arguments")) |args| {
            if (args == .string) {
                try pending.arguments.appendSlice(self.a, args.string);
            } else if (is_mistral) {
                try pending.arguments.appendSlice(self.a, try std.json.Stringify.valueAlloc(self.a, args, .{}));
            }
        }
    }

    fn emit(self: *Stream, hooks: llm.Hooks, thinking: bool, bytes: S) !void {
        if (bytes.len == 0) return;
        const buf = if (thinking) &self.reasoning else &self.text;
        const start = buf.items.len;
        try buf.appendSlice(self.a, bytes);
        if (self.mistral_cfg != null) try self.blocks.record(self.a, thinking, start, buf.items.len);
        if (if (thinking) hooks.on_reasoning else hooks.on_text) |cb| cb(hooks.ctx, bytes);
    }

    fn mistralPart(self: *Stream, hooks: llm.Hooks, part: Value) !void {
        if (part == .string) return self.emit(hooks, false, part.string);
        if (part != .object) return;
        const kind = frames.getStringField(part.object, "type") orelse return;
        if (eql(u8, kind, "text"))
            return self.emit(hooks, false, frames.getStringField(part.object, "text") orelse "");
        if (!eql(u8, kind, "thinking")) return;
        const thinking = part.object.get("thinking") orelse return;
        if (thinking != .array) return;
        var bytes: std.ArrayList(u8) = .empty;
        for (thinking.array.items) |fragment| {
            if (fragment != .object) continue;
            try bytes.appendSlice(self.a, frames.getStringField(fragment.object, "text") orelse continue);
        }
        try self.emit(hooks, true, bytes.items);
    }

    fn choice(self: *Stream, item: Map, hooks: llm.Hooks, attempt: *retry.Attempt) !void {
        if (frames.getStringField(item, "finish_reason")) |reason| {
            if (self.finish.len == 0) self.finish = try self.a.dupe(u8, reason);
            if (eql(u8, reason, "tool_calls") or eql(u8, reason, "function_call")) attempt.tool_seen = true;
        }
        const delta = frames.getObjectField(item, "delta") orelse frames.getObjectField(item, "message") orelse return;
        for ([_]S{ "reasoning_content", "reasoning", "reasoning_text" }) |field| {
            const piece = frames.getStringField(delta, field) orelse continue;
            if (piece.len == 0) continue;
            try self.emit(hooks, true, piece);
            break;
        }
        if (delta.get("content")) |content| {
            if (content == .string) {
                try self.emit(hooks, false, content.string);
            } else if (self.mistral_cfg != null and content == .array) {
                for (content.array.items) |part| try self.mistralPart(hooks, part);
            }
        }
        if (frames.getStringField(delta, "refusal")) |message| {
            try self.refusal.appendSlice(self.a, message);
        }
        if (frames.getObjectField(delta, "function_call")) |legacy| {
            attempt.tool_seen = true;
            try self.tool(0, "", legacy);
        }
        const calls = delta.get("tool_calls") orelse return;
        if (calls == .null) return;
        if (calls != .array) return error.InvalidToolCalls;
        for (calls.array.items, 0..) |call, position| {
            attempt.tool_seen = true;
            if (call != .object) return error.InvalidToolCall;
            const id = frames.getStringField(call.object, "id") orelse "";
            const index: ?u64 = count(call.object, "index") orelse if (self.mistral_cfg != null)
                @as(?u64, 0)
            else if (id.len == 0 and calls.array.items.len > 1) @as(?u64, position) else null;
            try self.tool(index, id, frames.getObjectField(call.object, "function") orelse .empty);
        }
    }

    fn result(self: *Stream, allocator: Allocator, attempt: *retry.Attempt, io: std.Io) !llm.Outcome {
        const reason = self.finish;
        const is_mistral = self.mistral_cfg != null;
        if (llm.isOutputLimit(reason) or (is_mistral and eql(u8, reason, "model_length")))
            return .{ .failed = try llm.outputLimitMessage(allocator, reason) };
        if (self.refusal.items.len != 0) return .{ .failed = try allocator.print("Chat Completions refusal: {s}", .{self.refusal.items}) };
        const tool_finish = eql(u8, reason, "tool_calls") or eql(u8, reason, "function_call");
        if (if (is_mistral) eql(u8, reason, "error") else reason.len > 0 and
            !eql(u8, reason, "stop") and !eql(u8, reason, "end") and !tool_finish)
        {
            attempt.transient = eql(u8, reason, "network_error");
            return .{ .failed = try allocator.print("Chat Completions finish_reason: {s}", .{reason}) };
        }
        if (tool_finish and self.calls.items.len == 0) return error.MissingToolCalls;
        var out = llm.TurnResult{ .text = &.{}, .reasoning = &.{}, .calls = .empty, .tool_activity = attempt.tool_seen };
        errdefer out.deinit(allocator);
        out.text = try allocator.dupe(u8, self.text.items);
        out.reasoning = try allocator.dupe(u8, self.reasoning.items);
        inline for (comptime std.meta.fieldNames(llm.Meter)) |key| @field(out, key) = @field(self.usage, key);
        const has_named = for (self.calls.items) |call| {
            if (std.mem.trim(u8, call.name.items, " \t\r\n").len != 0) break true;
        } else false;
        for (self.calls.items, 0..) |call, i| {
            // An unnamed gateway artifact must not poison future tool history.
            if ((has_named or !tool_finish) and std.mem.trim(u8, call.name.items, " \t\r\n").len == 0) continue;
            const id = if (call.id.len != 0)
                try allocator.dupe(u8, call.id)
            else if (is_mistral)
                try allocator.dupe(u8, try mistral.fallbackId(self.a, call.index orelse 0))
            else
                try allocator.print("call_{d}_{d}", .{ std.Io.Clock.real.now(io).toMilliseconds(), i });
            errdefer allocator.free(id);
            const name = try allocator.dupe(u8, if (has_named) call.name.items else "unknown_tool");
            errdefer allocator.free(name);
            const args = try allocator.dupe(u8, if (call.arguments.items.len > 0) call.arguments.items else "{}");
            errdefer allocator.free(args);
            try out.calls.append(allocator, .{ .call_id = id, .name = name, .arguments = args });
        }
        if (self.mistral_cfg) |cfg|
            out.native_history = try self.blocks.snapshot(self.a, allocator, cfg, &out);
        return .{ .ok = out };
    }
};

fn providerFailure(a: Allocator, detail: Map, attempt: *retry.Attempt) !llm.Outcome {
    // Gateways can encode an HTTP error in a successful SSE response.
    const status = if (count(detail, "code")) |code| std.math.cast(u16, code) else null;
    if (status) |code| attempt.transient = retry.status(code) else attempt.providerError(detail);
    const message = frames.getStringField(detail, "message") orelse "";
    if (message.len == 0) return .{ .failed = try std.json.Stringify.valueAlloc(a, Value{ .object = detail }, .{}) };
    if (status) |code| return .{ .failed = try a.print("{d} {s}", .{ code, message }) };
    return .{ .failed = try a.dupe(u8, message) };
}

pub fn readAttempt(allocator: Allocator, reader: *std.Io.Reader, hooks: llm.Hooks, cancel: *llm.Cancel, attempt: *retry.Attempt) !llm.Outcome {
    return readAttemptForConfig(allocator, .{ .base_url = "", .model = "", .api_key = "" }, reader, hooks, cancel, attempt);
}

pub fn readAttemptForConfig(allocator: Allocator, cfg: llm.Config, reader: *std.Io.Reader, hooks: llm.Hooks, cancel: *llm.Cancel, attempt: *retry.Attempt) !llm.Outcome {
    return readStream(allocator, cfg, reader, hooks, cancel, attempt) catch |err| {
        if (cancel.isSet()) return error.Cancelled;
        if (err == error.OutOfMemory) return err;
        attempt.transient = err == error.ReadFailed or err == error.UnexpectedEndOfInput;
        return .{ .failed = try allocator.print("Chat Completions stream failed ({s}). Partial output was discarded.", .{@errorName(err)}) };
    };
}

fn readStream(allocator: Allocator, cfg: llm.Config, reader: *std.Io.Reader, hooks: llm.Hooks, cancel: *llm.Cancel, attempt: *retry.Attempt) !llm.Outcome {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var state = Stream{ .a = arena.allocator(), .mistral_cfg = if (mistral.matches(cfg)) cfg else null };
    var sse = SseReader.init(allocator, reader);
    defer sse.deinit();
    while (true) {
        if (cancel.isSet()) return error.Cancelled;
        const next = try sse.next();
        if (cancel.isSet()) return error.Cancelled;
        const event = next orelse {
            if (state.finish.len > 0) break;
            attempt.transient = true;
            return .{ .failed = try allocator.dupe(u8, "Chat Completions stream ended before finish_reason or [DONE]. Partial output was discarded.") };
        };
        const data = std.mem.trim(u8, event.data, " \t\r\n");
        if (eql(u8, data, "[DONE]")) break;
        var parsed = try std.json.parseFromSlice(Value, allocator, data, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidStreamEvent;
        const obj = parsed.value.object;
        mergeUsage(&state.usage, obj);
        if (state.usage.input_tokens != null or state.usage.output_tokens != null) attempt.reported = state.usage;
        if (obj.get("error")) |failure| {
            if (failure == .object) return providerFailure(allocator, failure.object, attempt);
            if (failure == .string) return .{ .failed = try allocator.dupe(u8, failure.string) };
            if (failure != .null) return error.InvalidProviderError;
        }
        if (eql(u8, event.name, "error")) return providerFailure(allocator, obj, attempt);
        // A usage-only chunk normally follows the final choice. Keep reading
        // until [DONE] or EOF even when finish_reason was already observed.
        const choices = obj.get("choices") orelse continue;
        if (choices != .array) return error.InvalidChoices;
        if (choices.array.items.len == 0) continue;
        const first = choices.array.items[0];
        if (first != .object) return error.InvalidChoice;
        try state.choice(first.object, hooks, attempt);
    }
    return state.result(allocator, attempt, cancel.io);
}

test "Chat Completions groups tool calls, relocates tool images and projects only portable records" {
    const a = std.testing.allocator;
    const items = [_]S{
        \\{"type":"pylon_responses_content","items":[{"type":"reasoning","encrypted_content":"opaque"}]}
        ,
        \\{"type":"pylon_anthropic_content","content":[{"type":"thinking","thinking":"secret"}]}
        ,
        \\{"role":"assistant","content":"Checking"}
        ,
        \\{"type":"function_call","call_id":"a","name":"first","arguments":"{}"}
        ,
        \\{"type":"function_call","call_id":"b","name":"second","arguments":"{}"}
        ,
        \\{"type":"function_call_output","call_id":"a","output":[{"type":"input_image","image_url":"data:image/png;base64,AAAA"}]}
        ,
        \\{"type":"function_call_output","call_id":"b","output":"done"}
        ,
        \\{"role":"developer","content":"context"}
        ,
    };
    const cfg = llm.Config{ .model = "mock", .base_url = "", .api_key = "" };
    const body = try buildPayload(a, cfg, .{ .instructions = "", .items = &items, .with_tools = false });
    defer a.free(body);
    const parsed = try std.json.parseFromSlice(Value, a, body, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    const messages = obj.get("messages").?.array.items;
    try std.testing.expectEqual(5, messages.len);
    try std.testing.expectEqual(2, messages[0].object.get("tool_calls").?.array.items.len);
    try std.testing.expectEqualStrings("Checking", try str(messages[0].object, "content"));
    try std.testing.expectEqualStrings("(see attached image)", try str(messages[1].object, "content"));
    try std.testing.expectEqualStrings("b", try str(messages[2].object, "tool_call_id"));
    try std.testing.expectEqualStrings("user", try str(messages[3].object, "role"));
    try std.testing.expectEqualStrings("system", try str(messages[4].object, "role"));
    try std.testing.expectEqual(0, obj.get("tools").?.array.items.len);
    try std.testing.expect(!obj.contains("parallel_tool_calls"));
}

test "Chat Completions gathers interleaved calls and reads the trailing usage" {
    const raw =
        \\data: {"choices":[{"delta":{"reasoning":"why","content":"run","tool_calls":[{"index":0,"id":"a","function":{"name":"first","arguments":"{"}},{"index":1,"id":"b","function":{"name":"second","arguments":"{}"}}]}}]}
        \\
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"}"}}]},"finish_reason":"tool_calls"}]}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":120,"completion_tokens":9,"prompt_tokens_details":{"cached_tokens":20,"cache_write_tokens":8}}}
        \\
        \\data: [DONE]
    ;
    const a = std.testing.allocator;
    var input = std.Io.Reader.fixed(raw);
    var cancel = llm.Cancel.init(std.testing.io);
    var attempt: retry.Attempt = .{};
    var response = try readAttempt(a, &input, .{}, &cancel, &attempt);
    defer response.deinit(a);
    try std.testing.expect(response == .ok);
    try std.testing.expect(attempt.tool_seen);
    try std.testing.expectEqualStrings("run", response.ok.text);
    try std.testing.expectEqualStrings("why", response.ok.reasoning);
    try std.testing.expectEqual(2, response.ok.calls.items.len);
    try std.testing.expectEqualStrings("{}", response.ok.calls.items[0].arguments);
    try std.testing.expectEqualStrings("second", response.ok.calls.items[1].name);
    try std.testing.expectEqual(120, response.ok.input_tokens.?);
    try std.testing.expectEqual(9, response.ok.output_tokens.?);
    try std.testing.expectEqual(12, response.ok.cache_read_tokens.?);
    try std.testing.expectEqual(8, response.ok.cache_creation_tokens.?);
}

test "Chat Completions repairs incomplete imported call groups without inventing a successful result" {
    const a = std.testing.allocator;
    const items = [_]S{
        \\{"type":"function_call_output","call_id":"old","output":"orphan"}
        ,
        \\{"type":"function_call","call_id":"call:1|item_1","name":"python_repl","arguments":"{}"}
        ,
        \\{"type":"function_call","call_id":"b","name":"python_repl","arguments":"{}"}
        ,
        \\{"type":"function_call_output","call_id":"call:1|item_1","output":"ok"}
        ,
        \\{"role":"user","content":"next"}
        ,
    };
    const cfg = llm.Config{ .model = "mock", .base_url = "", .api_key = "", .tier = .priority };
    const body = try buildPayload(a, cfg, .{ .instructions = "", .items = &items });
    defer a.free(body);
    const parsed = try std.json.parseFromSlice(Value, a, body, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    const messages = obj.get("messages").?.array.items;
    try std.testing.expectEqualStrings("priority", try str(obj, "service_tier"));
    try std.testing.expect(!obj.contains("reasoning_effort"));
    try std.testing.expectEqual(4, messages.len);
    try std.testing.expect(messages[0].object.get("content").? == .null);
    const calls = messages[0].object.get("tool_calls").?.array.items;
    try std.testing.expectEqualStrings("call_1", try str(calls[0].object, "id"));
    try std.testing.expectEqualStrings("call_1", try str(messages[1].object, "tool_call_id"));
    try std.testing.expectEqualStrings("b", try str(messages[2].object, "tool_call_id"));
    try std.testing.expectEqualStrings("No result provided", try str(messages[2].object, "content"));
    try std.testing.expectEqualStrings("user", try str(messages[3].object, "role"));
}

test "Chat Completions keeps reported zeros, independent cache writes and missing counts distinct" {
    const a = std.testing.allocator;
    var cancel = llm.Cancel.init(std.testing.io);
    var attempt: retry.Attempt = .{};
    var input = std.Io.Reader.fixed(
        \\data: {"choices":[{"delta":{"content":"answer"},"finish_reason":"stop"}]}
        \\
        \\data: {"choices":[],"usage":{"cost":0.01,"prompt_tokens":100,"prompt_tokens_details":{"cached_tokens":60,"cache_write_tokens":30}}}
        \\
        \\data: [DONE]
    );
    var response = try readAttempt(a, &input, .{}, &cancel, &attempt);
    defer response.deinit(a);
    try std.testing.expect(response == .ok);
    try std.testing.expectEqual(60, response.ok.cache_read_tokens.?);
    try std.testing.expectEqual(30, response.ok.cache_creation_tokens.?);
    try std.testing.expectEqual(null, response.ok.output_tokens);
    var failed = std.Io.Reader.fixed(
        \\data: {"choices":[{"delta":{"refusal":"Declined."},"finish_reason":"stop"}]}
        \\
        \\data: {"choices":[],"usage":{"completion_tokens":0}}
    );
    attempt = .{};
    var refused = try readAttempt(a, &failed, .{}, &cancel, &attempt);
    defer refused.deinit(a);
    try std.testing.expectEqualStrings("Chat Completions refusal: Declined.", refused.failed);
    try std.testing.expectEqual(0, attempt.reported.?.output_tokens.?);
    try std.testing.expectEqual(null, attempt.reported.?.input_tokens);
}

test "Chat Completions accepts choice usage only when chunk usage is absent" {
    const a = std.testing.allocator;
    var cancel = llm.Cancel.init(std.testing.io);
    var attempt: retry.Attempt = .{};
    var input = std.Io.Reader.fixed(
        \\data: {"usage":null,"choices":[{"delta":{"content":"hi"},"usage":{"prompt_tokens":12}}]}
        \\
        \\data: {"usage":{"completion_tokens":2},"choices":[{"finish_reason":"stop","usage":{"completion_tokens":99}}]}
    );
    var response = try readAttempt(a, &input, .{}, &cancel, &attempt);
    defer response.deinit(a);
    try std.testing.expect(response == .ok);
    try std.testing.expectEqual(12, response.ok.input_tokens.?);
    try std.testing.expectEqual(2, response.ok.output_tokens.?);
    try std.testing.expectEqual(12, attempt.reported.?.input_tokens.?);
}

test "Chat Completions classifies numeric and named gateway errors, stops on DONE and honors cancellation" {
    const a = std.testing.allocator;
    var cancel = llm.Cancel.init(std.testing.io);
    const cases = [_]struct { data: S, transient: bool }{
        .{ .data = "data: {\"error\":{\"message\":\"busy\",\"code\":429}}", .transient = true },
        .{ .data = "data: {\"error\":{\"message\":\"no key\",\"code\":401}}", .transient = false },
        .{ .data = "event: error\ndata: {\"message\":\"oops\",\"code\":\"server_error\"}", .transient = true },
        .{ .data = "data: {\"choices\":[{\"finish_reason\":\"tool_calls\"}]}", .transient = false },
        .{ .data = "data: invalid JSON", .transient = false },
    };
    for (cases) |case| {
        var input = std.Io.Reader.fixed(case.data);
        var attempt: retry.Attempt = .{};
        var outcome = try readAttempt(a, &input, .{}, &cancel, &attempt);
        defer outcome.deinit(a);
        try std.testing.expect(outcome == .failed);
        try std.testing.expectEqual(case.transient, attempt.canRetry(0));
    }
    var input = std.Io.Reader.fixed("data: [DONE]\n\ndata: invalid");
    var attempt: retry.Attempt = .{};
    var result = try readAttempt(a, &input, .{}, &cancel, &attempt);
    defer result.deinit(a);
    try std.testing.expect(result == .ok);
    cancel.trigger();
    try std.testing.expectError(error.Cancelled, readAttempt(a, &input, .{}, &cancel, &attempt));
}

test "Mistral dialect selection matches a profile or DNS suffix and preserves v1" {
    const check = std.testing.expectEqualStrings;
    var cfg = llm.Config{ .provider = .chat_completions, .model = "mistral-small-latest", .base_url = "", .api_key = "" };
    for ([_]S{ "https://notmistral.ai", "https://mistral.ai.example.com", "https://example.com/mistral.ai" }) |url| {
        cfg.base_url = url;
        try std.testing.expect(!mistral.matches(cfg));
        try check("chat/completions", streamPath(cfg));
    }
    for ([_]S{ "https://API.Mistral.AI:443", "https://mistral.ai/", "https://service.mistral.ai" }) |url| {
        cfg.base_url = url;
        try check("v1/chat/completions", streamPath(cfg));
    }
    cfg.base_url = "http://127.0.0.1:1234/gateway";
    cfg.profile = "mistral";
    try check("v1/chat/completions", streamPath(cfg));
    cfg.base_url = "http://127.0.0.1:1234/gateway/v1/";
    try check("chat/completions", streamPath(cfg));
}

test "Mistral replay pairs imported calls, repairs missing results and handles text-only models" {
    const cfg = llm.Config{ .provider = .chat_completions, .base_url = "https://api.mistral.ai", .api_key = "", .model = "codestral-latest", .reasoning_effort = "high" };
    const items = [_]S{
        \\{"role":"user","content":[{"type":"input_image","image_url":"data:image/png;base64,YQ=="}]}
        ,
        \\{"type":"function_call","call_id":"call_123|item_456","name":"first","arguments":"{}"}
        ,
        \\{"type":"function_call","call_id":"python123","name":"second","arguments":"{}"}
        ,
        \\{"type":"function_call","call_id":"third","name":"last","arguments":"{}"}
        ,
        \\{"type":"function_call_output","call_id":"python123","output":[{"type":"input_text","text":"  a"},{"type":"input_text","text":"b  "},{"type":"input_image","image_url":"data:image/png;base64,YQ=="}]}
        ,
        \\{"type":"function_call_output","call_id":"call_123|item_456","output":" ","is_error":true}
        ,
        \\{"type":"function_call_output","call_id":"orphan","output":"ignore"}
        ,
        \\{"role":"user","content":[{"type":"input_video","video_url":"unused"}]}
        ,
    };
    const a = std.testing.allocator;
    const body = try buildPayload(a, cfg, .{ .instructions = "", .items = &items, .with_tools = false });
    defer a.free(body);
    const parsed = try std.json.parseFromSlice(Value, a, body, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    const rows = obj.get("messages").?.array.items;
    try std.testing.expect(!obj.contains("tools") and !obj.contains("reasoning_effort") and !obj.contains("prompt_mode"));
    try std.testing.expectEqual(6, rows.len);
    const check = std.testing.expectEqualStrings;
    try check(mistral.omitted_image, try str(rows[0].object, "content"));
    try std.testing.expect(!rows[1].object.contains("content"));
    try check("plyjf0gtc", try str(rows[1].object.get("tool_calls").?.array.items[0].object, "id"));
    try check("second", try str(rows[2].object, "name"));
    try check("python123", try str(rows[2].object, "tool_call_id"));
    try check("plyjf0gtc", try str(rows[3].object, "tool_call_id"));
    const expected = [_]S{ "a\nb\n[tool image omitted: model does not support images]", "[tool error] (no tool output)", "[tool error] No result provided", mistral.video };
    for (expected, rows[2..]) |text, row| {
        const parts = row.object.get("content").?.array.items;
        try std.testing.expectEqual(1, parts.len);
        try check(text, try str(parts[0].object, "text"));
    }
}

test "Mistral replay scopes thinking to endpoint, model and profile and skips only its own text mirror" {
    const wire =
        \\data: {"choices":[{"delta":{"content":[{"type":"thinking","thinking":[{"text":"secret"}]},"shown",{"type":"thinking","thinking":[{"text":"more"}]}]}}]}
        \\
        \\data: {"choices":[{"delta":{"content":"!"},"finish_reason":"stop"}]}
    ;
    const cfg = llm.Config{ .provider = .chat_completions, .profile = "mistral", .model = "magistral-small-latest", .base_url = "http://localhost/v1/", .api_key = "never-save", .reasoning_effort = "low" };
    const a = std.testing.allocator;
    var input = std.Io.Reader.fixed(wire);
    var cancel = llm.Cancel.init(std.testing.io);
    var attempt: retry.Attempt = .{};
    var response = try readAttemptForConfig(a, cfg, &input, .{}, &cancel, &attempt);
    defer response.deinit(a);
    try std.testing.expect(response == .ok);
    try std.testing.expectEqualStrings("secretmore", response.ok.reasoning);
    try std.testing.expectEqualStrings("shown!", response.ok.text);
    const native = response.ok.native_history.?;
    try std.testing.expect(isNativeHistory(native));
    try std.testing.expect(std.mem.indexOf(u8, native, "never-save") == null);
    const items = [_]S{
        native,
        \\{"role":"assistant","content":"shown!"}
        ,
        \\{"role":"assistant","content":"extra"}
        ,
    };
    for (0..4) |variant| {
        var target = cfg;
        switch (variant) {
            0 => target.base_url = "http://localhost/v1",
            1 => target.base_url = "http://localhost/other",
            2 => target.model = "mistral-small-latest",
            else => target.profile = "generic",
        }
        const body = try buildPayload(a, target, .{ .instructions = "", .items = &items });
        defer a.free(body);
        const parsed = try std.json.parseFromSlice(Value, a, body, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const rows = obj.get("messages").?.array.items;
        try std.testing.expectEqual(2, rows.len);
        try std.testing.expectEqual(variant == 0, std.mem.indexOf(u8, body, "secret") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "extra") != null);
        if (variant == 0) {
            try std.testing.expectEqualStrings("reasoning", try str(obj, "prompt_mode"));
            try std.testing.expect(!obj.contains("reasoning_effort"));
            try std.testing.expectEqual(4, rows[0].object.get("content").?.array.items.len);
        }
    }
}
