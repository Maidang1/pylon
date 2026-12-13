//! Model input items and one-shot helper completions.
const std = @import("std");
const llm = @import("../llm/responses.zig");
const frames = @import("../../core/protocol/frames.zig");
const session_mod = @import("../session/session.zig");
const Session = session_mod.Session;
const spans = @import("../session/spans.zig");
const Span = spans.Span;
const Allocator = std.mem.Allocator;

pub fn messageItem(a: Allocator, role: []const u8, text: []const u8) ![]u8 {
    var o = try frames.JsonObject.init(a);
    defer o.deinit();
    try o.str("role", role);
    try o.str("content", text);
    return o.finish();
}

pub fn functionCallItem(a: Allocator, call: llm.FunctionCall) ![]u8 {
    var o = try frames.JsonObject.init(a);
    defer o.deinit();
    try o.str("type", "function_call");
    try o.str("call_id", call.call_id);
    try o.str("name", call.name);
    try o.str("arguments", call.arguments);
    return o.finish();
}

pub fn functionOutputItem(a: Allocator, call_id: []const u8, output: []const u8) ![]u8 {
    return toolOutput(a, call_id, output, null);
}

pub fn toolOutput(a: Allocator, call_id: []const u8, output: []const u8, images: ?[]const u8) ![]u8 {
    var o = try frames.JsonObject.init(a);
    defer o.deinit();
    try o.str("type", "function_call_output");
    try o.str("call_id", call_id);
    if (images) |blocks| {
        var list: std.Io.Writer.Allocating = .init(a);
        defer list.deinit();
        try list.writer.writeByte('[');
        try std.json.Stringify.value(.{ .type = "input_text", .text = output }, .{}, &list.writer);
        try list.writer.writeAll(blocks);
        try list.writer.writeByte(']');
        try o.raw("output", list.written());
    } else try o.str("output", output);
    return o.finish();
}

/// One-shot model call without tools. The caller owns the result.
pub fn complete(s: *Session, system_text: []const u8, items: []const []const u8, prefer_helper_model: bool, turn_id: spans.Id, name: []const u8) !llm.TurnResult {
    const step = Span.begin(s, .ModelStep, turn_id, name, null);
    var status: spans.Status = .completed;
    defer step.finish(status);
    errdefer status = if (s.isCancelled()) .interrupted else .failed;
    const a = s.allocator;
    var settings = try s.rt.llmSnapshot();
    defer settings.deinit(a);
    const model_override = try s.modelOverrideDup(a);
    defer if (model_override) |m| a.free(m);
    var cfg = settings.config();
    if (model_override) |m| {
        cfg.model = m;
    } else if (prefer_helper_model and settings.subagent_model.len > 0) {
        cfg.model = settings.subagent_model;
    }
    const outcome = try llm.stream(a, s.rt.io, cfg, .{
        .instructions = system_text,
        .items = items,
        .with_tools = false,
    }, .{}, &s.turn.cancel);
    switch (outcome) {
        .failed => |msg| {
            defer a.free(msg);
            s.emitEvent(.{ .@"error" = .{ .message = msg } }, true);
            return error.ModelFailed;
        },
        .ok => |r| {
            s.addUsage(r.input_tokens, r.output_tokens, r.cache_read_tokens, r.cache_creation_tokens);
            return r;
        },
    }
}
