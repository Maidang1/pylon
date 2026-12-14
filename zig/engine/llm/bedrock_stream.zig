//! Binary AWS eventstream frames. No tool call escapes an unfinished message.
const std = @import("std");
const llm = @import("responses.zig");
const retry = @import("provider_retry.zig");
const v = @import("../../core/values.zig");
const eq = v.eq;
const text = v.text;
const field = v.field;
const V = v.Value;
const A = std.mem.Allocator;
const S = []const u8;
const Reader = std.Io.Reader;
const crc = std.hash.Crc32;
const List = std.ArrayList(u8);

const Frame = struct {
    kind: S = "",
    exception: bool = false,
    data: V,

    fn next(a: A, r: *Reader) !?Frame {
        var prelude: [12]u8 = undefined;
        const n = try r.readSliceShort(&prelude);
        if (n == 0) return null;
        if (n != 12) return error.EndOfStream;
        if (crc.hash(prelude[0..8]) != std.mem.readInt(u32, prelude[8..12], .big)) return error.InvalidPreludeChecksum;
        const length = std.mem.readInt(u32, prelude[0..4], .big);
        const heads = std.mem.readInt(u32, prelude[4..8], .big);
        if (length < 16 or length > 25 * 1024 * 1024 or heads > length - 16) return error.InvalidFrameSize;
        const data = try a.alloc(u8, length - 16);
        try r.readSliceAll(data);
        var digest = crc.init();
        digest.update(&prelude);
        digest.update(data);
        if (digest.final() != try r.takeInt(u32, .big)) return error.InvalidMessageChecksum;
        var frame = Frame{ .data = try std.json.parseFromSliceLeaky(V, a, data[heads..], .{}) };
        var headers = Reader.fixed(data[0..heads]);
        while (headers.bufferedLen() != 0) {
            const name = try headers.take(try headers.takeByte());
            const tag = try headers.takeByte();
            const size = switch (tag) {
                0, 1 => @as(usize, 0),
                2 => 1,
                3 => 2,
                4 => 4,
                5, 8 => 8,
                6, 7 => try headers.takeInt(u16, .big),
                9 => 16,
                else => return error.InvalidEventHeader,
            };
            const value = try headers.take(size);
            if (eq(name, ":exception-type") or eq(name, ":error-code")) {
                frame.kind = value;
                frame.exception = true;
            } else if (eq(name, ":event-type") and !frame.exception) frame.kind = value;
        }
        if (frame.kind.len == 0) return error.MissingEventType;
        return frame;
    }
};

fn count(obj: V, key: S) ?u64 {
    const item = field(obj, key);
    return if (item == .integer) std.math.cast(u64, item.integer) else null;
}

fn usage(obj: V) llm.Meter {
    const read = count(obj, "cacheReadInputTokens");
    const written = count(obj, "cacheWriteInputTokens");
    return .{
        .input_tokens = if (count(obj, "inputTokens")) |input| input +| (read orelse 0) +| (written orelse 0) else null,
        .output_tokens = count(obj, "outputTokens"),
        .cache_read_tokens = read,
        .cache_creation_tokens = written,
    };
}

const Block = struct {
    index: u64,
    tool: V = .null,
    arguments: List = .empty,
    thinking: List = .empty,
    signature: List = .empty,
    redacted: List = .empty,

    fn finish(b: Block, a: A, result: *llm.TurnResult, native: *std.json.Array) !void {
        if (b.tool != .null) {
            const id = text(b.tool, "toolUseId");
            const name = text(b.tool, "name");
            const args = if (b.arguments.items.len == 0) "{}" else b.arguments.items;
            var parsed = try std.json.parseFromSlice(V, a, args, .{});
            defer parsed.deinit();
            if (id.len == 0 or name.len == 0 or parsed.value != .object) return error.InvalidToolCall;
            const call_id = try a.dupe(u8, id);
            errdefer a.free(call_id);
            const owned_name = try a.dupe(u8, name);
            errdefer a.free(owned_name);
            const arguments = try a.dupe(u8, args);
            errdefer a.free(arguments);
            try result.calls.append(a, .{ .call_id = call_id, .name = owned_name, .arguments = arguments });
        }
        if (b.signature.items.len > 0 or b.redacted.items.len > 0) {
            const tmp = native.allocator;
            const raw = if (b.redacted.items.len > 0)
                try v.stringify(tmp, .{ .reasoningContent = .{ .redactedContent = b.redacted.items } })
            else
                try v.stringify(tmp, .{ .reasoningContent = .{ .reasoningText = .{ .text = b.thinking.items, .signature = b.signature.items } } });
            try native.append(try std.json.parseFromSliceLeaky(V, tmp, raw, .{}));
        }
    }
};

pub fn readAttempt(a: A, cfg: llm.Config, r: *Reader, hooks: llm.Hooks, cancel: *llm.Cancel, attempt: *retry.Attempt) !llm.Outcome {
    return readStream(a, cfg, r, hooks, cancel, attempt) catch |err| {
        if (cancel.isSet()) return error.Cancelled;
        if (err == error.OutOfMemory) return err;
        attempt.transient = err == error.EndOfStream or err == error.ReadFailed;
        return .{ .failed = try a.print("Bedrock stream failed ({s}). Partial output was discarded.", .{@errorName(err)}) };
    };
}

fn readStream(a: A, cfg: llm.Config, r: *Reader, hooks: llm.Hooks, cancel: *llm.Cancel, attempt: *retry.Attempt) !llm.Outcome {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    var native = std.json.Array.init(tmp);
    var result = llm.TurnResult{ .text = &.{}, .reasoning = &.{}, .calls = .empty };
    var transferred = false;
    defer if (!transferred) result.deinit(a);
    var answer: List = .empty;
    var reasoning: List = .empty;
    var current: ?Block = null;
    var stop: ?S = null;
    while (try Frame.next(tmp, r)) |frame| {
        if (cancel.isSet()) return error.Cancelled;
        const tag = frame.kind;
        const data = if (field(frame.data, tag) != .null) field(frame.data, tag) else frame.data;
        if (frame.exception or std.mem.endsWith(u8, tag, "Exception")) {
            attempt.transient = eq(tag, "throttlingException") or eq(tag, "modelStreamErrorException") or eq(tag, "internalServerException") or eq(tag, "serviceUnavailableException");
            return .{ .failed = try a.print("Bedrock {s}: {s}", .{ tag, text(data, "message") }) };
        }
        if (eq(tag, "metadata")) {
            const counts = usage(field(data, "usage"));
            attempt.reported = counts;
            inline for (comptime std.meta.fieldNames(llm.Meter)) |name| @field(result, name) = @field(counts, name);
        } else if (eq(tag, "messageStart")) {
            if (!eq(text(data, "role"), "assistant")) return error.InvalidRole;
        } else if (eq(tag, "messageStop")) {
            stop = text(data, "stopReason");
        } else if (std.mem.startsWith(u8, tag, "contentBlock")) {
            if (stop != null) return error.InvalidStreamOrder;
            const index = count(data, "contentBlockIndex") orelse return error.MissingBlockIndex;
            if (current == null) current = .{ .index = index };
            const block = &current.?;
            if (block.index != index) return error.UnclosedBlock;
            if (eq(tag, "contentBlockStart")) {
                block.tool = field(field(data, "start"), "toolUse");
                if (block.tool != .null) attempt.tool_seen = true;
            } else if (eq(tag, "contentBlockDelta")) {
                const delta = field(data, "delta");
                const fragment = text(delta, "text");
                if (fragment.len > 0) {
                    try answer.appendSlice(tmp, fragment);
                    if (hooks.on_text) |cb| cb(hooks.ctx, fragment);
                }
                const thinking = field(delta, "reasoningContent");
                const part = text(thinking, "text");
                if (part.len > 0) {
                    try reasoning.appendSlice(tmp, part);
                    try block.thinking.appendSlice(tmp, part);
                    if (hooks.on_reasoning) |cb| cb(hooks.ctx, part);
                }
                try block.signature.appendSlice(tmp, text(thinking, "signature"));
                try block.redacted.appendSlice(tmp, text(thinking, "redactedContent"));
                if (field(delta, "toolUse") != .null) {
                    if (block.tool == .null) return error.MissingToolStart;
                    try block.arguments.appendSlice(tmp, text(field(delta, "toolUse"), "input"));
                }
            } else if (eq(tag, "contentBlockStop")) {
                try block.finish(a, &result, &native);
                current = null;
            }
        }
    }
    const reason = stop orelse return error.EndOfStream;
    if (llm.isOutputLimit(reason)) return .{ .failed = try llm.outputLimitMessage(a, reason) };
    if (current != null) return error.UnclosedBlock;
    if (!eq(reason, "end_turn") and !eq(reason, "tool_use") and !eq(reason, "stop_sequence"))
        return .{ .failed = try a.print("Bedrock stopped ({s}). Partial output was discarded.", .{reason}) };
    result.tool_activity = eq(reason, "tool_use");
    result.text = try a.dupe(u8, answer.items);
    result.reasoning = try a.dupe(u8, reasoning.items);
    if (native.items.len > 0) result.native_history = try std.json.Stringify.valueAlloc(a, .{
        .type = @import("bedrock.zig").marker,
        .model = cfg.model,
        .base_url = cfg.base_url,
        .blocks = native.items,
    }, .{});
    transferred = true;
    return .{ .ok = result };
}
