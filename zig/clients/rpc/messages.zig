//! Convert the daemon's event stream to Prime message and agent lifecycle events.
const std = @import("std");
const core = @import("../shared/client.zig");
const S = []const u8;
const V = std.json.Value;
const A = std.mem.Allocator;
const eq = core.eq;
const text = core.text;
const num = core.integer;
const field = core.field;
const Image = @import("../../core/image_url.zig").Image;

// Live tool replies and replayed display events carry the same ordered
// data URLs. A count alone cannot reconstruct an image or its MIME type.
fn appendImages(a: A, parts: *std.ArrayList(V), urls: V, expected: i64) !void {
    var missing = expected;
    if (urls == .array) for (urls.array.items) |url| {
        if (url != .string) continue;
        const image = Image.parse(url.string) catch continue;
        try parts.append(a, try value(a, .{ .type = "image", .mimeType = image.mime, .data = image.data }));
        missing -= 1;
    };
    if (missing > 0) {
        const note = try a.print("[{d} saved image{s} unavailable]", .{ missing, if (missing == 1) @as(S, "") else "s" });
        try parts.append(a, try value(a, .{ .type = "text", .text = note }));
    }
}

pub fn userVisible(row: V) bool {
    const visibility = text(row, "visibility");
    return core.boolean(row, "valid") and text(row, "shadowed_by").len == 0 and (eq(visibility, "manual") or eq(visibility, "auto"));
}

pub fn value(a: A, data: anytype) !V {
    const raw = try core.stringify(a, data);
    return std.json.parseFromSliceLeaky(V, a, raw, .{});
}

pub fn write(ctx: *core.Context, data: anytype) !void {
    try ctx.print("{s}\n", .{try core.stringify(ctx.allocator, data)});
}

pub const Tokens = struct {
    input: i64 = 0,
    output: i64 = 0,
    cacheRead: i64 = 0,
    cacheWrite: i64 = 0,
    total: i64 = 0,

    pub fn from(p: V, cumulative: bool) Tokens {
        const i = num(p, if (cumulative) "total_input_tokens" else "input_tokens");
        const o = num(p, if (cumulative) "total_output_tokens" else "output_tokens");
        const r = num(p, if (cumulative) "total_cache_read_tokens" else "cache_read_tokens");
        const w = num(p, if (cumulative) "total_cache_creation_tokens" else "cache_creation_tokens");
        // Pylon input includes cached tokens. Prime reports them separately.
        return .{ .input = @max(0, i - r - w), .output = o, .cacheRead = r, .cacheWrite = w, .total = i + o };
    }
};

pub const Model = struct {
    id: S,
    provider: S,
    name: S,
    api: S,
    baseUrl: S,
};

fn amount(p: V, key: S) f64 {
    return switch (field(p, key)) {
        .float => |n| n,
        .integer => |n| @floatFromInt(n),
        else => 0,
    };
}

const Cost = struct {
    input: f64 = 0,
    output: f64 = 0,
    cacheRead: f64 = 0,
    cacheWrite: f64 = 0,
    total: f64 = 0,

    fn from(p: V) Cost {
        return .{ .input = amount(p, "input"), .output = amount(p, "output"), .cacheRead = amount(p, "cache_read"), .cacheWrite = amount(p, "cache_write"), .total = amount(p, "total") };
    }
};

pub const History = struct {
    rows: std.ArrayList(V) = .empty,
    earlier: std.ArrayList(V) = .empty,
    run_start: usize = 0,
    users: usize = 0,
    assistants: usize = 0,
    tools: usize = 0,
    active_tool: bool = false,
    tool_images: ?V = null,
    tool_results: usize = 0,
    last: ?S = null,
    tokens: Tokens = .{},
    usage: Tokens = .{},
    charge: Cost = .{},
    tool_call: ?V = null,
    cost: f64 = 0,
    answer: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    started: bool = false,
    text_started: bool = false,
    thinking_started: bool = false,
    failure: ?S = null,
    stamp: i64 = 0,
    context_tokens: ?i64 = null,

    fn now(ctx: *core.Context) i64 {
        return std.Io.Clock.real.now(ctx.io).toMilliseconds();
    }

    pub fn displayCount(h: *const History) usize {
        return h.earlier.items.len + h.rows.items.len;
    }

    pub fn transcript(h: *const History, a: A) ![]const V {
        if (h.earlier.items.len == 0) return h.rows.items;
        const rows = try a.alloc(V, h.displayCount());
        @memcpy(rows[0..h.earlier.items.len], h.earlier.items);
        @memcpy(rows[h.earlier.items.len..], h.rows.items);
        return rows;
    }

    pub fn compact(h: *History, a: A, ctx: *core.Context, summary: S, instructions: ?S) !void {
        const row = try value(a, .{
            .role = "compactionSummary",
            .summary = summary,
            .tokensBefore = h.context_tokens,
            .customInstructions = instructions,
            .timestamp = now(ctx),
        });
        // get_messages projects current context. Lifetime usage and counts
        // are kept separately for get_session_stats.
        try h.earlier.appendSlice(a, h.rows.items);
        h.rows.clearRetainingCapacity();
        try h.rows.append(a, row);
        h.run_start = 0;
        h.last = null;
        h.context_tokens = null;
    }

    pub fn userEvent(h: *History, a: A, ctx: *core.Context, p: V, live: bool) !void {
        var parts: std.ArrayList(V) = .empty;
        const count = num(p, "image_count");
        try appendImages(ctx.allocator, &parts, field(p, "images"), count);
        var caption = text(p, "text");
        if (count > 0 and core.boolean(p, "image_caption_wrapped")) {
            const prefix = try ctx.allocator.print("[Images: {d}] ", .{count});
            if (std.mem.startsWith(u8, caption, prefix)) caption = caption[prefix.len..];
        }
        try h.appendUser(a, ctx, caption, parts.items, live);
    }

    pub fn user(h: *History, a: A, ctx: *core.Context, message: S, images: []const V, live: bool) !void {
        var parts: std.ArrayList(V) = .empty;
        for (images) |part| {
            const image = try Image.fromParts(text(part, "mimeType"), text(part, "data"));
            try parts.append(ctx.allocator, try value(ctx.allocator, .{ .type = "image", .mimeType = image.mime, .data = image.data }));
        }
        try h.appendUser(a, ctx, message, parts.items, live);
    }

    fn appendUser(h: *History, a: A, ctx: *core.Context, message: S, parts: []const V, live: bool) !void {
        var content: std.ArrayList(V) = .empty;
        try content.append(ctx.allocator, try value(ctx.allocator, .{ .type = "text", .text = message }));
        try content.appendSlice(ctx.allocator, parts);
        const row = try value(a, .{ .role = "user", .content = content.items, .timestamp = now(ctx) });
        h.users += 1;
        try h.rows.append(a, row);
        if (live) {
            try write(ctx, .{ .type = "message_start", .message = row });
            try write(ctx, .{ .type = "message_end", .message = row });
        }
    }

    fn assistant(h: *History, a: A, model: Model, reason: S) !V {
        var content: std.ArrayList(V) = .empty;
        if (h.reasoning.items.len > 0 or h.thinking_started) try content.append(a, try value(a, .{ .type = "thinking", .thinking = h.reasoning.items }));
        if (h.answer.items.len > 0 or h.text_started) try content.append(a, try value(a, .{ .type = "text", .text = h.answer.items }));
        if (h.tool_call) |call| try content.append(a, call);
        const u = h.usage;
        const usage = .{ .input = u.input, .output = u.output, .cacheRead = u.cacheRead, .cacheWrite = u.cacheWrite, .totalTokens = u.total, .cost = h.charge };
        return value(a, .{ .role = "assistant", .content = content.items, .model = model.id, .provider = model.provider, .api = model.api, .timestamp = h.stamp, .stopReason = reason, .usage = usage, .errorMessage = h.failure });
    }

    fn begin(h: *History, ctx: *core.Context, model: Model) !void {
        if (h.started) return;
        h.stamp = now(ctx);
        h.started = true;
        try write(ctx, .{ .type = "message_start", .message = try h.assistant(ctx.allocator, model, "stop") });
    }

    fn update(h: *History, ctx: *core.Context, model: Model, delta_event: anytype) !void {
        try write(ctx, .{ .type = "message_update", .message = try h.assistant(ctx.allocator, model, "stop"), .assistantMessageEvent = delta_event });
    }

    pub fn flushTranscript(h: *History, a: A, ctx: *core.Context, model: Model) !void {
        if (h.answer.items.len != 0) try h.finish(a, ctx, model, "stop", false);
    }

    pub fn finish(h: *History, a: A, ctx: *core.Context, model: Model, reason: S, live: bool) !void {
        if (live) try h.begin(ctx, model) else h.stamp = now(ctx);
        const row = try h.assistant(a, model, reason);
        try h.rows.append(a, row);
        h.assistants += 1;
        h.last = if (h.answer.items.len != 0) try a.dupe(u8, h.answer.items) else null;
        if (live) {
            try write(ctx, .{ .type = "message_end", .message = row });
            if (h.tool_call == null) try write(ctx, .{ .type = "turn_end", .message = row, .toolResults = &[_]V{} });
        }
        h.answer.clearRetainingCapacity();
        h.reasoning.clearRetainingCapacity();
        h.started = false;
        h.text_started = false;
        h.thinking_started = false;
        h.failure = null;
        h.usage = .{};
        h.charge = .{};
        h.tool_call = null;
    }

    pub fn event(h: *History, a: A, ctx: *core.Context, model: Model, kind: S, p: V, live: bool) !void {
        if (eq(kind, "llm.usage")) {
            if (field(p, "context_input_tokens") == .integer) h.context_tokens = num(p, "context_input_tokens");
            h.usage = Tokens.from(p, false);
            h.tokens = Tokens.from(p, true);
            h.charge = Cost.from(field(p, "cost_usd"));
            h.cost += h.charge.total;
        } else if (eq(kind, "error")) {
            h.failure = try a.dupe(u8, text(p, "message"));
        } else if (eq(kind, "llm.text_delta") or eq(kind, "llm.text_done") or eq(kind, "llm.reasoning_delta") or eq(kind, "llm.reasoning_done")) {
            const thinking = std.mem.startsWith(u8, kind, "llm.reasoning");
            const done = std.mem.endsWith(u8, kind, "_done");
            const buf = if (thinking) &h.reasoning else &h.answer;
            if (!live and !done) return;
            const index: usize = if (!thinking and h.thinking_started) 1 else 0;
            if (live) {
                try h.begin(ctx, model);
                const started = if (thinking) &h.thinking_started else &h.text_started;
                if (!started.*) {
                    started.* = true;
                    try h.update(ctx, model, .{ .type = if (thinking) "thinking_start" else "text_start", .contentIndex = index });
                }
            }
            if (done) {
                buf.clearRetainingCapacity();
                try buf.appendSlice(a, text(p, "text"));
                if (live) try h.update(ctx, model, .{ .type = if (thinking) "thinking_end" else "text_end", .contentIndex = index, .content = buf.items });
            } else {
                const delta = text(p, "delta");
                try buf.appendSlice(a, delta);
                try h.update(ctx, model, .{ .type = if (thinking) "thinking_delta" else "text_delta", .contentIndex = index, .delta = delta });
            }
        } else if (eq(kind, "ptc.exec_start")) {
            h.tools += 1;
            h.active_tool = true;
            h.tool_images = null;
            const args = .{ .code = text(p, "code") };
            if (live) try h.begin(ctx, model);
            h.tool_call = try value(a, .{ .type = "toolCall", .id = text(p, "id"), .name = "python_repl", .arguments = args });
            try h.finish(a, ctx, model, "toolUse", live);
            if (live) try write(ctx, .{ .type = "tool_execution_start", .toolCallId = text(p, "id"), .toolName = "python_repl", .args = args });
        } else if (eq(kind, "ptc.images")) {
            h.tool_images = try value(a, p);
        } else if (eq(kind, "ptc.exec_end")) {
            h.active_tool = false;
            h.tool_results += 1;
            const id = text(p, "id");
            const failed = !core.boolean(p, "ok");
            const output = try std.mem.concat(ctx.allocator, u8, &.{ text(p, "stdout"), text(p, "subprocess_output"), text(p, "stderr"), text(p, "error") });
            var parts: std.ArrayList(V) = .empty;
            try parts.append(ctx.allocator, try value(ctx.allocator, .{ .type = "text", .text = output }));
            const direct = h.tool_images;
            h.tool_images = null;
            const source = if (direct != null and eq(text(direct.?, "id"), id)) direct.? else p;
            try appendImages(ctx.allocator, &parts, field(source, "images"), num(p, "image_count"));
            const content = parts.items;
            const row = try value(a, .{ .role = "toolResult", .toolCallId = id, .toolName = "python_repl", .content = content, .isError = failed, .timestamp = now(ctx) });
            if (live) {
                try write(ctx, .{ .type = "tool_execution_end", .toolCallId = id, .toolName = "python_repl", .result = .{ .content = content }, .isError = failed });
                try write(ctx, .{ .type = "message_start", .message = row });
                try write(ctx, .{ .type = "message_end", .message = row });
                if (h.rows.items.len > 0) try write(ctx, .{ .type = "turn_end", .message = h.rows.getLast(), .toolResults = .{row} });
                try write(ctx, .{ .type = "turn_start" });
            }
            try h.rows.append(a, row);
        } else if (eq(kind, "system.notice") and core.boolean(p, "reset_stream")) {
            h.answer.clearRetainingCapacity();
            h.reasoning.clearRetainingCapacity();
            h.failure = null;
        }
    }
};
