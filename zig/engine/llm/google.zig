//! Google Gemini GenerateContent requests and streamed candidates.
const std = @import("std");
const retry = @import("provider_retry.zig");
const llm = @import("responses.zig");
const frames = @import("../../core/protocol/frames.zig");
const SseReader = @import("../../core/sse.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const S = []const u8;
const eq = std.mem.eql;

pub const marker = "pylon_google_content";

pub fn isNativeHistory(item: S) bool {
    return std.mem.startsWith(u8, item, "{\"type\":\"" ++ marker ++ "\"");
}

const media = @import("../../core/image_url.zig");
const get = frames.getStringField;
const child = frames.getObjectField;

fn str(obj: Map, key: S) !S {
    return get(obj, key) orelse error.MissingGoogleField;
}

fn object(a: Allocator, fields: anytype) !Value {
    var result: Value = .{ .object = .empty };
    inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| {
        const value = @field(fields, name);
        try result.object.put(a, name, if (@TypeOf(value) == Value) value else .{ .string = value });
    }
    return result;
}

fn array(a: Allocator) Value {
    return .{ .array = std.json.Array.init(a) };
}

fn json(a: Allocator, raw: S) !Value {
    return std.json.parseFromSliceLeaky(Value, a, raw, .{});
}

fn inlinePart(a: Allocator, block: Map) !Value {
    const kind = try str(block, "type");
    const ref = if (eq(u8, kind, "input_video"))
        try media.parseVideo(try str(block, "video_url"))
    else if (eq(u8, kind, "input_image"))
        try media.Image.parse(try str(block, "image_url"))
    else
        return error.UnsupportedContentBlock;
    return object(a, .{ .inlineData = try object(a, .{ .mimeType = ref.mime, .data = ref.data }) });
}

fn olderGemini(model: S) bool {
    return std.mem.indexOf(u8, model, "gemini-2") != null or std.mem.indexOf(u8, model, "gemini-1") != null;
}

fn thinkingConfig(a: Allocator, cfg: llm.Config) !?Value {
    const level = std.meta.stringToEnum(enum { none, minimal, low, medium, high, xhigh, max, ultra }, cfg.reasoning_effort) orelse return null;
    const pro = std.mem.indexOf(u8, cfg.model, "-pro") != null;
    var config = try object(a, .{});
    if (level != .none) try config.object.put(a, "includeThoughts", .{ .bool = true });
    if (olderGemini(cfg.model)) {
        if (std.mem.indexOf(u8, cfg.model, "2.5-") == null) return null;
        const budget: i64 = switch (level) {
            .none => if (pro) 128 else 0,
            .minimal => if (std.mem.indexOf(u8, cfg.model, "flash-lite") != null) 512 else 128,
            .low => 2048,
            .medium => 8192,
            else => if (pro) 32768 else 24576,
        };
        try config.object.put(a, "thinkingBudget", .{ .integer = budget });
    } else {
        const gemma = std.mem.find(u8, cfg.model, "gemma-4") != null;
        const minimal = gemma or std.mem.find(u8, cfg.model, "gemini-3-flash") != null or
            std.mem.find(u8, cfg.model, "gemini-3.1-flash") != null or std.mem.find(u8, cfg.model, "gemini-3.5-flash") != null or
            std.mem.find(u8, cfg.model, "gemini-3.6-flash") != null or std.mem.find(u8, cfg.model, "gemini-flash-lite") != null;
        const name: S = switch (level) {
            .none, .minimal => if (minimal) "MINIMAL" else "LOW",
            .low => if (gemma) "MINIMAL" else "LOW",
            .medium => if (pro or gemma) "HIGH" else "MEDIUM",
            else => "HIGH",
        };
        try config.object.put(a, "thinkingLevel", .{ .string = name });
    }
    return config;
}

const Content = struct { role: S, parts: Value };
const Call = struct { name: S, id: ?S = null };

// Only local call ids address tool results. Gemini may omit its wire id.
const History = struct {
    a: Allocator,
    cfg: llm.Config,
    contents: std.ArrayList(Content) = .empty,
    calls: std.StringHashMapUnmanaged(Call) = .empty,
    responses: Value,
    attachments: Value,

    fn flushResults(self: *History) !void {
        if (self.responses.array.items.len == 0) return;
        try self.contents.append(self.a, .{ .role = "user", .parts = self.responses });
        self.responses = array(self.a);
        if (self.attachments.array.items.len != 0) {
            try self.contents.append(self.a, .{ .role = "user", .parts = self.attachments });
            self.attachments = array(self.a);
        }
    }

    fn result(self: *History, item: Map) !void {
        const a = self.a;
        const call = self.calls.get(try str(item, "call_id")) orelse return error.UnpairedGoogleToolResult;
        const output = item.get("output") orelse return error.InvalidHistoryItem;
        var images = array(a);
        var text: std.ArrayList(u8) = .empty;
        if (output == .array) {
            for (output.array.items) |block| {
                if (block != .object) return error.InvalidHistoryItem;
                const kind = try str(block.object, "type");
                if (eq(u8, kind, "input_text")) {
                    if (text.items.len > 0) try text.append(a, '\n');
                    try text.appendSlice(a, try str(block.object, "text"));
                } else if (eq(u8, kind, "input_image") and !olderGemini(self.cfg.model)) {
                    try images.array.append(try inlinePart(a, block.object));
                } else {
                    // Videos and pre-3.0 images are plain user parts, after all
                    // parallel function responses have been paired.
                    try self.attachments.array.append(try inlinePart(a, block.object));
                }
            }
        } else if (output != .string) return error.InvalidHistoryItem;
        const value = if (output == .string) output.string else text.items;
        const response = if (frames.getBoolField(item, "is_error") orelse std.mem.startsWith(u8, value, "[error] ("))
            try object(a, .{ .@"error" = value })
        else
            try object(a, .{ .output = value });
        var fr = try object(a, .{ .name = call.name, .response = response });
        if (call.id) |id| try fr.object.put(a, "id", .{ .string = id });
        if (images.array.items.len != 0) try fr.object.put(a, "parts", images);
        try self.responses.array.append(try object(a, .{ .functionResponse = fr }));
    }

    fn replay(self: *History, item: Map, items: []const S, next: *usize) !void {
        if (!eq(u8, get(item, "profile") orelse "", self.cfg.profile orelse "")) return;
        if (get(item, "model")) |model| if (!eq(u8, model, self.cfg.model)) return;
        if (get(item, "base_url")) |base| if (!eq(u8, std.mem.trimEnd(u8, base, "/"), std.mem.trimEnd(u8, self.cfg.base_url, "/"))) return;
        const parts = item.get("parts") orelse return error.InvalidHistoryItem;
        const ids = item.get("call_ids") orelse return error.InvalidHistoryItem;
        if (parts != .array or ids != .array) return error.InvalidHistoryItem;
        var text: std.ArrayList(u8) = .empty;
        var index: usize = 0;
        for (parts.array.items) |part| {
            if (part != .object) return error.InvalidHistoryItem;
            if (child(part.object, "functionCall")) |call| {
                if (index >= ids.array.items.len or ids.array.items[index] != .string) return error.InvalidHistoryItem;
                try self.calls.put(self.a, ids.array.items[index].string, .{ .name = try str(call, "name"), .id = get(call, "id") });
                index += 1;
            } else if (!(frames.getBoolField(part.object, "thought") orelse false)) {
                try text.appendSlice(self.a, get(part.object, "text") orelse "");
            }
        }
        try self.contents.append(self.a, .{ .role = "model", .parts = parts });
        // The engine also writes portable mirrors. Skip only exact matches
        // immediately after this native turn, never a later gate or notice.
        if (text.items.len > 0 and next.* < items.len) {
            const mirror = try json(self.a, items[next.*]);
            if (mirror == .object and eq(u8, get(mirror.object, "role") orelse "", "assistant") and
                eq(u8, get(mirror.object, "content") orelse "", text.items)) next.* += 1;
        }
        for (ids.array.items) |id| {
            if (next.* == items.len) break;
            const mirror = try json(self.a, items[next.*]);
            if (id != .string or mirror != .object or !eq(u8, get(mirror.object, "type") orelse "", "function_call") or
                !eq(u8, get(mirror.object, "call_id") orelse "", id.string)) break;
            next.* += 1;
        }
    }

    fn convert(self: *History, items: []const S) !void {
        const a = self.a;
        var i: usize = 0;
        while (i < items.len) {
            const item = try json(a, items[i]);
            i += 1;
            if (item != .object) return error.InvalidHistoryItem;
            const obj = item.object;
            const kind = get(obj, "type") orelse "";
            if (eq(u8, kind, "function_call_output")) {
                try self.result(obj);
                continue;
            }
            try self.flushResults();
            if (eq(u8, kind, marker)) {
                try self.replay(obj, items, &i);
                continue;
            }
            if (llm.isNativeHistory(items[i - 1])) continue;
            var parts = array(a);
            const assistant = eq(u8, get(obj, "role") orelse "", "assistant");
            const is_call = eq(u8, kind, "function_call");
            if (is_call) {
                const name = try str(obj, "name");
                const args = try json(a, try str(obj, "arguments"));
                if (args != .object) return error.InvalidFunctionArguments;
                try self.calls.put(a, try str(obj, "call_id"), .{ .name = name });
                try parts.array.append(try object(a, .{ .functionCall = try object(a, .{ .name = name, .args = args }) }));
            } else {
                const content = obj.get("content") orelse return error.InvalidHistoryItem;
                if (content == .string) {
                    try parts.array.append(try object(a, .{ .text = content }));
                } else if (content == .array) {
                    for (content.array.items) |block| {
                        if (block != .object) return error.InvalidHistoryItem;
                        const part = if (get(block.object, "text")) |text| try object(a, .{ .text = text }) else try inlinePart(a, block.object);
                        try parts.array.append(part);
                    }
                } else return error.InvalidHistoryItem;
            }
            if (parts.array.items.len == 0) continue;
            if (is_call and self.contents.items.len > 0 and eq(u8, self.contents.getLast().role, "model")) {
                try self.contents.items[self.contents.items.len - 1].parts.array.append(parts.array.items[0]);
            } else {
                try self.contents.append(a, .{ .role = if (assistant or is_call) "model" else "user", .parts = parts });
            }
        }
        try self.flushResults();
    }
};

pub fn buildPayload(allocator: Allocator, cfg: llm.Config, req: llm.Request) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var history: History = .{ .a = a, .cfg = cfg, .responses = array(a), .attachments = array(a) };
    try history.convert(req.items);
    var tools = array(a);
    if (req.with_tools) {
        const schemas = try json(a, req.tool_schema);
        if (schemas != .array) return error.InvalidToolSchema;
        var decls = array(a);
        for (schemas.array.items) |schema| {
            if (schema != .object or !eq(u8, try str(schema.object, "type"), "function")) return error.InvalidToolSchema;
            try decls.array.append(try object(a, .{
                .name = try str(schema.object, "name"),
                .description = get(schema.object, "description") orelse "",
                .parametersJsonSchema = schema.object.get("parameters") orelse return error.InvalidToolSchema,
            }));
        }
        if (decls.array.items.len > 0) try tools.array.append(try object(a, .{ .functionDeclarations = decls }));
    }
    if (req.web_search) try tools.array.append(try object(a, .{ .googleSearch = Value{ .object = .empty } }));
    var config = try object(a, .{});
    if (try thinkingConfig(a, cfg)) |thinking| try config.object.put(a, "thinkingConfig", thinking);
    if (req.output_schema) |schema| {
        try config.object.put(a, "responseMimeType", .{ .string = "application/json" });
        try config.object.put(a, "responseJsonSchema", try json(a, schema));
    }
    return std.json.Stringify.valueAlloc(allocator, .{
        .contents = history.contents.items,
        .systemInstruction = if (req.instructions.len == 0) null else .{ .parts = .{.{ .text = req.instructions }} },
        .tools = if (tools.array.items.len == 0) null else tools,
        .generationConfig = if (config.object.count() == 0) null else config,
    }, .{ .emit_null_optional_fields = false });
}

const Usage = struct {
    promptTokenCount: ?u64 = null,
    toolUsePromptTokenCount: ?u64 = null,
    cachedContentTokenCount: ?u64 = null,
    candidatesTokenCount: ?u64 = null,
    thoughtsTokenCount: ?u64 = null,

    fn merge(self: *Usage, meta: Map) void {
        inline for (comptime std.meta.fieldNames(Usage)) |name| {
            if (frames.getIntField(meta, name)) |n| @field(self, name) = @intCast(@max(0, n));
        }
    }

    fn sum(x: ?u64, y: ?u64) ?u64 {
        if (x == null and y == null) return null;
        return (x orelse 0) +| (y orelse 0);
    }

    fn meter(self: Usage) llm.Meter {
        // Pylon includes cache hits in input. Gemini already includes them in
        // promptTokenCount and reports tool-use prompt tokens separately.
        return .{
            .input_tokens = sum(self.promptTokenCount, self.toolUsePromptTokenCount),
            .output_tokens = sum(self.candidatesTokenCount, self.thoughtsTokenCount),
            .cache_read_tokens = self.cachedContentTokenCount,
        };
    }
};

pub fn readAttempt(allocator: Allocator, reader: *std.Io.Reader, hooks: llm.Hooks, cancel: *llm.Cancel, attempt: *retry.Attempt) !llm.Outcome {
    return readAttemptForConfig(allocator, null, reader, hooks, cancel, attempt);
}

pub fn readAttemptForConfig(allocator: Allocator, cfg: ?llm.Config, reader: *std.Io.Reader, hooks: llm.Hooks, cancel: *llm.Cancel, attempt: *retry.Attempt) !llm.Outcome {
    return readStream(allocator, cfg, reader, hooks, cancel, attempt) catch |err| {
        if (cancel.isSet()) return error.Cancelled;
        if (err == error.OutOfMemory or err == error.Cancelled) return err;
        if (err == error.ReadFailed or err == error.UnexpectedEndOfInput) attempt.transient = true;
        return .{ .failed = try allocator.print("Gemini stream failed ({s}). Partial output was discarded.", .{@errorName(err)}) };
    };
}

fn addCall(allocator: Allocator, a: Allocator, io: std.Io, calls: *std.ArrayList(llm.FunctionCall), part: *Map) !S {
    var call = child(part.*, "functionCall") orelse return error.MalformedFunctionCall;
    const name = try str(call, "name");
    const args = call.get("args") orelse Value{ .object = .empty };
    if (name.len == 0 or args != .object or call.contains("partialArgs") or
        (frames.getBoolField(call, "willContinue") orelse false)) return error.MalformedFunctionCall;
    var id = get(call, "id") orelse "";
    for (calls.items) |other| {
        if (eq(u8, id, other.call_id)) {
            id = "";
            break;
        }
    }
    if (id.len == 0) {
        _ = call.orderedRemove("id");
        try part.put(a, "functionCall", .{ .object = call });
        id = try a.print("gemini_{d}_{d}", .{ std.Io.Clock.real.now(io).toNanoseconds(), calls.items.len });
    }
    const args_json = try std.json.Stringify.valueAlloc(allocator, args, .{});
    errdefer allocator.free(args_json);
    const call_id = try allocator.dupe(u8, id);
    errdefer allocator.free(call_id);
    const call_name = try allocator.dupe(u8, name);
    errdefer allocator.free(call_name);
    try calls.append(allocator, .{ .call_id = call_id, .name = call_name, .arguments = args_json });
    return call_id;
}

fn readStream(allocator: Allocator, cfg: ?llm.Config, reader: *std.Io.Reader, hooks: llm.Hooks, cancel: *llm.Cancel, attempt: *retry.Attempt) !llm.Outcome {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sse = SseReader.init(allocator, reader);
    defer sse.deinit();
    var result: llm.TurnResult = .{ .text = &.{}, .reasoning = &.{}, .calls = .empty };
    var success = false;
    defer if (!success) result.deinit(allocator);
    var text: std.ArrayList(u8) = .empty;
    var reasoning: std.ArrayList(u8) = .empty;
    var parts: std.ArrayList(Value) = .empty;
    var call_ids: std.ArrayList(S) = .empty;
    var signed = false;
    var model: ?S = if (cfg) |c| c.model else null;
    var usage: Usage = .{};
    var stopped = false;
    while (true) {
        if (cancel.isSet()) return error.Cancelled;
        const event = try sse.next() orelse break;
        if (cancel.isSet()) return error.Cancelled;
        if (eq(u8, event.data, "[DONE]")) break;
        const parsed = try std.json.parseFromSliceLeaky(Value, a, event.data, .{ .allocate = .alloc_always });
        if (parsed != .object) return error.InvalidStreamEvent;
        const chunk = parsed.object;
        if (model == null) model = get(chunk, "modelVersion");
        if (child(chunk, "usageMetadata")) |meta| {
            usage.merge(meta);
            attempt.reported = usage.meter();
        }
        if (child(chunk, "error")) |detail| {
            const status = get(detail, "status") orelse "error";
            const code = frames.getIntField(detail, "code") orelse 0;
            attempt.transient = retry.status(std.math.cast(u16, code) orelse 0) or
                eq(u8, status, "UNAVAILABLE") or eq(u8, status, "RESOURCE_EXHAUSTED") or
                eq(u8, status, "INTERNAL") or eq(u8, status, "DEADLINE_EXCEEDED");
            return .{ .failed = try allocator.print("Gemini {s} ({d}) {s}", .{ status, code, get(detail, "message") orelse "" }) };
        }
        if (child(chunk, "promptFeedback")) |feedback| {
            if (get(feedback, "blockReason")) |reason|
                return .{ .failed = try allocator.print("Gemini blocked prompt ({s}) {s}", .{ reason, get(feedback, "blockReasonMessage") orelse "" }) };
        }
        const candidates = chunk.get("candidates") orelse continue;
        if (candidates != .array) return error.InvalidStreamEvent;
        if (candidates.array.items.len == 0) continue;
        const first = candidates.array.items[0];
        if (first != .object) return error.InvalidStreamEvent;
        const candidate = first.object;
        if (child(candidate, "groundingMetadata")) |grounding| {
            if (grounding.contains("webSearchQueries")) {
                attempt.tool_seen = true;
                if (hooks.on_search) |notify| notify(hooks.ctx, "Google Search");
            }
        }
        if (child(candidate, "content")) |content| {
            if (content.get("parts")) |blocks| {
                if (blocks != .array) return error.InvalidStreamEvent;
                for (blocks.array.items) |block| {
                    if (block != .object or stopped) return error.InvalidStreamEvent;
                    var part = block.object;
                    if (part.contains("functionCall")) attempt.tool_seen = true;
                    if (get(part, "thoughtSignature")) |signature| {
                        if (media.validBase64(signature)) {
                            signed = true;
                        } else _ = part.orderedRemove("thoughtSignature");
                    }
                    if (part.contains("functionCall")) {
                        try call_ids.append(a, try addCall(allocator, a, cancel.io, &result.calls, &part));
                    } else if (get(part, "text")) |delta| {
                        const thought = frames.getBoolField(part, "thought") orelse false;
                        try (if (thought) &reasoning else &text).appendSlice(a, delta);
                        if (if (thought) hooks.on_reasoning else hooks.on_text) |callback| {
                            if (delta.len > 0) callback(hooks.ctx, delta);
                        }
                    } else if (!part.contains("thoughtSignature")) continue;
                    try parts.append(a, .{ .object = part });
                }
            }
        }
        if (get(candidate, "finishReason")) |reason| {
            if (eq(u8, reason, "MAX_TOKENS")) return .{ .failed = try llm.outputLimitMessage(allocator, reason) };
            if (!eq(u8, reason, "STOP"))
                return .{ .failed = try allocator.print("Gemini stopped ({s}) {s}", .{ reason, get(candidate, "finishMessage") orelse "" }) };
            stopped = true;
        }
    }
    if (cancel.isSet()) return error.Cancelled;
    if (!stopped) {
        attempt.transient = true;
        return .{ .failed = try allocator.dupe(u8, "Gemini stream ended before finishReason. Partial output was discarded.") };
    }
    if (signed or call_ids.items.len > 0) {
        result.native_history = try std.json.Stringify.valueAlloc(allocator, .{
            .type = marker,
            .model = model,
            .base_url = if (cfg) |c| c.base_url else null,
            .profile = if (cfg) |c| c.profile else null,
            .parts = parts.items,
            .call_ids = call_ids.items,
        }, .{ .emit_null_optional_fields = false });
    }
    result.text = try allocator.dupe(u8, text.items);
    result.reasoning = try allocator.dupe(u8, reasoning.items);
    result.tool_activity = attempt.tool_seen;
    const meter = usage.meter();
    inline for (comptime std.meta.fieldNames(llm.Meter)) |name| @field(result, name) = @field(meter, name);
    success = true;
    return .{ .ok = result };
}

test "Gemini native parts require the same model, endpoint and profile, and ignore invalid signatures" {
    const a = std.testing.allocator;
    const cfg: llm.Config = .{ .provider = .google, .profile = "team", .model = "alias", .base_url = "http://localhost/api/", .api_key = "private-key" };
    var cancel = llm.Cancel.init(std.testing.io);
    var attempt: retry.Attempt = .{};
    var reader = std.Io.Reader.fixed(
        \\data: {"modelVersion":"different","candidates":[{"content":{"parts":[{"thought":true,"text":"Reason","thoughtSignature":"c2ln"},{"text":"Done","thoughtSignature":"bad!"}]},"finishReason":"STOP"}]}
        \\
        \\
    );
    var outcome = try readAttemptForConfig(a, cfg, &reader, .{}, &cancel, &attempt);
    defer outcome.deinit(a);
    const native = outcome.ok.native_history.?;
    try std.testing.expect(isNativeHistory(native));
    try std.testing.expect(std.mem.find(u8, native, "private-key") == null);
    try std.testing.expect(std.mem.find(u8, native, "bad!") == null);
    const items = [_]S{ native, "{\"role\":\"assistant\",\"content\":\"Done\"}", "{\"role\":\"assistant\",\"content\":\"gate\"}" };
    for (0..5) |i| {
        var current = cfg;
        switch (i) {
            0 => current.base_url = "http://localhost/api",
            1 => current.base_url = "http://localhost/elsewhere",
            2 => current.model = "different",
            3 => current.profile = "other",
            else => current.profile = null,
        }
        const body = try buildPayload(a, current, .{ .instructions = "", .items = &items, .with_tools = false });
        defer a.free(body);
        try std.testing.expectEqual(i == 0, std.mem.find(u8, body, "c2ln") != null);
        try std.testing.expectEqual(i == 0, std.mem.find(u8, body, "Reason") != null);
        try std.testing.expectEqual(1, std.mem.count(u8, body, "Done"));
        try std.testing.expect(std.mem.find(u8, body, "gate") != null);
        try std.testing.expect(std.mem.find(u8, body, "tools") == null);
    }
}

test "Gemini duplicate ids get distinct local calls and truncated streams cannot retry them" {
    const a = std.testing.allocator;
    var cancel = llm.Cancel.init(std.testing.io);
    const calls =
        \\data: {"candidates":[{"content":{"parts":[{"functionCall":{"name":"python_repl","args":{},"id":"same"}},{"functionCall":{"name":"python_repl","args":{},"id":"same"}}]}}]}
        \\
        \\
    ;
    const stop = "data: {\"candidates\":[{\"finishReason\":\"STOP\"}]}\n\n";
    for ([_]S{ calls, calls ++ stop }) |raw| {
        var reader = std.Io.Reader.fixed(raw);
        var attempt: retry.Attempt = .{};
        var outcome = try readAttempt(a, &reader, .{}, &cancel, &attempt);
        defer outcome.deinit(a);
        try std.testing.expect(attempt.tool_seen and !attempt.canRetry(0));
        if (raw.len == calls.len) {
            try std.testing.expect(outcome == .failed);
            continue;
        }
        const list = outcome.ok.calls.items;
        try std.testing.expectEqual(2, list.len);
        try std.testing.expect(!eq(u8, list[0].call_id, list[1].call_id));
        try std.testing.expectEqualStrings("same", list[0].call_id);
    }
}
