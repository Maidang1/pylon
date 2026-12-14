//! Amazon Bedrock ConverseStream. Only the encoded model id belongs in the path.
//! Reasoning signatures are replayable on the original model and endpoint only.
const std = @import("std");
const llm = @import("responses.zig");
const v = @import("../../core/values.zig");
const eq = v.eq;
const text = v.text;
const field = v.field;
const V = v.Value;
const A = std.mem.Allocator;
const S = []const u8;
pub const marker = "pylon_bedrock_content";

pub fn isNativeHistory(raw: S) bool {
    return std.mem.startsWith(u8, raw, "{\"type\":\"" ++ marker ++ "\"");
}

pub fn streamUrl(a: A, base: S, model: S) ![]u8 {
    if (model.len == 0 or eq(model, ".") or eq(model, "..")) return error.InvalidModel;
    var out = std.Io.Writer.Allocating.init(a);
    defer out.deinit();
    try out.writer.print("{s}/model/", .{base});
    for (model) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "-_.~", byte) != null) {
            try out.writer.writeByte(byte);
        } else try out.writer.print("%{X:0>2}", .{byte});
    }
    try out.writer.writeAll("/converse-stream");
    return out.toOwnedSlice();
}

fn object(a: A, fields: anytype) !V {
    var obj = V{ .object = .empty };
    inline for (comptime std.meta.fieldNames(@TypeOf(fields))) |key| {
        const val = @field(fields, key);
        try obj.object.put(a, key, if (@TypeOf(val) == V) val else .{ .string = val });
    }
    return obj;
}

fn json(a: A, bytes: S) !V {
    return std.json.parseFromSliceLeaky(V, a, bytes, .{});
}

fn callId(a: A, id: S) !S {
    if (id.len == 0) return error.InvalidToolId;
    const name = try a.dupe(u8, id[0..@min(id.len, 64)]);
    for (name) |*c| {
        if (!std.ascii.isAlphanumeric(c.*) and c.* != '_' and c.* != '-') c.* = '_';
    }
    return name;
}

fn content(a: A, value: V) !V {
    var parts = V{ .array = std.json.Array.init(a) };
    if (value == .string) {
        try parts.array.append(try object(a, .{ .text = value }));
        return parts;
    }
    if (value != .array) return error.InvalidHistoryItem;
    for (value.array.items) |part| {
        const kind = text(part, "type");
        if (eq(kind, "input_text")) {
            try parts.array.append(try object(a, .{ .text = text(part, "text") }));
        } else if (eq(kind, "input_image")) {
            const uri = text(part, "image_url");
            const sep = std.mem.indexOf(u8, uri, ";base64,") orelse return error.UnsupportedImageUrl;
            if (!std.mem.startsWith(u8, uri, "data:image/") or sep <= 11) return error.UnsupportedImageUrl;
            const source = try object(a, .{ .bytes = uri[sep + 8 ..] });
            try parts.array.append(try object(a, .{ .image = try object(a, .{ .format = uri[11..sep], .source = source }) }));
        } else return error.UnsupportedContentBlock;
    }
    return parts;
}

const Message = struct { role: S, content: V };
fn append(a: A, messages: *std.ArrayList(Message), role: S, block: V) !void {
    if (messages.items.len == 0 or !eq(messages.items[messages.items.len - 1].role, role)) {
        try messages.append(a, .{ .role = role, .content = .{ .array = std.json.Array.init(a) } });
    }
    try messages.items[messages.items.len - 1].content.array.append(block);
}

pub fn buildPayload(allocator: A, cfg: llm.Config, req: llm.Request) ![]u8 {
    if (req.web_search) return error.BedrockHostedSearchUnavailable;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var messages: std.ArrayList(Message) = .empty;
    var calls = false;
    for (req.items) |raw| {
        if (llm.isNativeHistory(raw) and !isNativeHistory(raw)) continue;
        const item = try json(a, raw);
        const kind = text(item, "type");
        if (eq(kind, marker)) {
            if (!eq(text(item, "model"), cfg.model) or !eq(text(item, "base_url"), cfg.base_url)) continue;
            const blocks = field(item, "blocks");
            if (blocks != .array) return error.InvalidHistoryItem;
            for (blocks.array.items) |b| try append(a, &messages, "assistant", b);
        } else if (eq(kind, "function_call")) {
            calls = true;
            const call = try object(a, .{ .toolUseId = try callId(a, text(item, "call_id")), .name = text(item, "name"), .input = try json(a, text(item, "arguments")) });
            try append(a, &messages, "assistant", try object(a, .{ .toolUse = call }));
        } else if (eq(kind, "function_call_output")) {
            const result = try object(a, .{ .toolUseId = try callId(a, text(item, "call_id")), .content = try content(a, field(item, "output")) });
            try append(a, &messages, "user", try object(a, .{ .toolResult = result }));
        } else {
            const role = if (eq(text(item, "role"), "assistant")) "assistant" else "user";
            const blocks = try content(a, field(item, "content"));
            for (blocks.array.items) |block| try append(a, &messages, role, block);
        }
    }

    var tools = V{ .array = std.json.Array.init(a) };
    if (req.with_tools or calls) {
        const defs = try json(a, req.tool_schema);
        if (defs != .array) return error.InvalidToolSchema;
        for (defs.array.items) |tool| {
            const spec = try object(a, .{
                .name = text(tool, "name"),
                .description = text(tool, "description"),
                .inputSchema = try object(a, .{ .json = field(tool, "parameters") }),
            });
            try tools.array.append(try object(a, .{ .toolSpec = spec }));
        }
    }
    const system: ?[1]V = if (req.instructions.len > 0) .{try object(a, .{ .text = req.instructions })} else null;
    const output: ?V = if (req.output_schema) |schema| blk: {
        const spec = try object(a, .{ .jsonSchema = try object(a, .{ .name = "response", .schema = schema }) });
        break :blk try object(a, .{ .textFormat = try object(a, .{ .type = "json_schema", .structure = spec }) });
    } else null;
    var extra: ?V = null;
    if (std.mem.indexOf(u8, cfg.model, "anthropic.claude-") != null and
        (std.mem.indexOf(u8, cfg.model, "4-6") != null or std.mem.indexOf(u8, cfg.model, "4-7") != null) and
        std.meta.stringToEnum(enum { low, medium, high, xhigh, max }, cfg.reasoning_effort) != null)
    {
        extra = try object(a, .{
            .thinking = try object(a, .{ .type = "adaptive" }),
            .output_config = try object(a, .{ .effort = cfg.reasoning_effort }),
        });
    }
    return std.json.Stringify.valueAlloc(allocator, .{
        .system = system,
        .messages = messages.items,
        .toolConfig = if (tools.array.items.len == 0) null else @as(?V, try object(a, .{ .tools = tools })),
        .outputConfig = output,
        .additionalModelRequestFields = extra,
    }, .{ .emit_null_optional_fields = false });
}

pub const readAttempt = @import("bedrock_stream.zig").readAttempt;
