//! Model input items and one-shot helper completions.
const std = @import("std");
const llm = @import("../llm/responses.zig");
const frames = @import("../../core/protocol/frames.zig");
const session_mod = @import("../session/session.zig");
const Session = session_mod.Session;
const spans = @import("../session/spans.zig");
const Span = spans.Span;
const Allocator = std.mem.Allocator;
const media = @import("../../core/image_url.zig");
const Route = @import("model_routing.zig").Route;

test {
    _ = @import("../llm/google.zig");
}

/// Prompt and Python attachments share the same ordered list of data URLs.
pub fn writeImages(w: *std.Io.Writer, images: std.json.Value, after_text: bool) !void {
    if (images != .array or images.array.items.len == 0) return error.InvalidImages;
    for (images.array.items, 0..) |image, i| {
        if (image != .string) return error.InvalidImage;
        if (after_text or i != 0) try w.writeByte(',');
        if (std.mem.startsWith(u8, image.string, "data:video/")) {
            _ = try media.parseVideo(image.string);
            try std.json.Stringify.value(.{ .type = "input_video", .video_url = image.string }, .{}, w);
        } else {
            _ = try media.Image.parse(image.string);
            try std.json.Stringify.value(.{ .type = "input_image", .image_url = image.string }, .{}, w);
        }
    }
}

/// After switching providers, leave the original clip in the session. Replace
/// only its block in this request so other adapters never send video as images.
pub fn projectMedia(arena: Allocator, route: Route, items: []const []const u8) ![]const []const u8 {
    const omit_video = route.block or route.omit_images or route.cfg.provider != .google;
    const omit_image = route.block or route.omit_images;
    if (!omit_video and !omit_image) return items;
    var copy: ?[][]const u8 = null;
    for (items, 0..) |item, i| {
        if ((!omit_video or std.mem.indexOf(u8, item, "\"type\":\"input_video\"") == null) and
            (!omit_image or std.mem.indexOf(u8, item, "\"type\":\"input_image\"") == null)) continue;
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, item, .{});
        if (value != .object) continue;
        const blocks = value.object.get("content") orelse value.object.get("output") orelse continue;
        if (blocks != .array) continue;
        var changed = false;
        for (blocks.array.items) |*block| {
            if (block.* != .object) continue;
            const kind = frames.getStringField(block.object, "type") orelse continue;
            const video = std.mem.eql(u8, kind, "input_video");
            if (!(video and omit_video) and !(omit_image and std.mem.eql(u8, kind, "input_image"))) continue;
            const note: []const u8 = if (route.block)
                "[Media omitted by images.blockImages.]"
            else if (video)
                "[Video omitted. This provider needs sampled images. Use attach_video(path, frames=6) if the local file is available.]"
            else
                "[Image omitted for this text-only model.]";
            block.* = .{ .object = .empty };
            try block.object.put(arena, "type", .{ .string = "input_text" });
            try block.object.put(arena, "text", .{ .string = note });
            changed = true;
        }
        if (changed) {
            if (copy == null) copy = try arena.dupe([]const u8, items);
            copy.?[i] = try frames.stringifyValue(arena, value);
        }
    }
    return copy orelse items;
}

test "media blocks preserve image and video inputs and omit clips only on provider switch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    const images = try std.json.parseFromSliceLeaky(std.json.Value, a, "[\"data:image/png;base64,AAAA\"]", .{});
    try writeImages(&out.writer, images, false);
    try std.testing.expectEqualStrings(
        \\{"type":"input_image","image_url":"data:image/png;base64,AAAA"}
    , out.written());
    const video = try std.json.parseFromSliceLeaky(std.json.Value, a, "[\"data:video/mp4;base64,AAAA\"]", .{});
    try writeImages(&out.writer, video, true);
    const original = try a.print("{{\"role\":\"user\",\"content\":[{s}]}}", .{out.written()});
    const switched = try projectMedia(a, .{ .cfg = llm.providerDefaults(.anthropic, null) }, &.{original});
    try std.testing.expect(std.mem.indexOf(u8, switched[0], "data:video") == null);
    try std.testing.expect(std.mem.indexOf(u8, switched[0], "data:image/png") != null);
    try std.testing.expect(std.mem.indexOf(u8, switched[0], "frames=6") != null);
    const restored = try projectMedia(a, .{ .cfg = llm.providerDefaults(.google, null) }, &.{original});
    try std.testing.expect(std.mem.indexOf(u8, restored[0], "\"video_url\"") != null);
    const empty = try std.json.parseFromSliceLeaky(std.json.Value, a, "[]", .{});
    try std.testing.expectError(error.InvalidImages, writeImages(&out.writer, empty, true));
}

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
    const a = s.allocator;
    var settings = try s.llmSnapshot();
    defer settings.deinit(a);
    const model_override = try s.modelOverrideDup(a);
    defer if (model_override) |m| a.free(m);
    var cfg = settings.config();
    if (model_override) |m| {
        cfg.model = m;
    } else if (prefer_helper_model and settings.subagent_model.len > 0) {
        cfg.model = settings.subagent_model;
    }
    return completeWithRoute(s, .{ .cfg = cfg }, system_text, items, turn_id, name, null);
}

pub fn completeWithRoute(s: *Session, route: Route, system_text: []const u8, items: []const []const u8, turn_id: spans.Id, name: []const u8, identity: ?*@import("../llm/semantic_request.zig").Request) !llm.TurnResult {
    const step = Span.begin(s, .ModelStep, turn_id, name, null);
    var status: spans.Status = .completed;
    defer step.finish(status);
    errdefer status = if (s.isCancelled()) .interrupted else .failed;
    const a = s.allocator;
    const cfg = route.cfg;
    var media_arena = std.heap.ArenaAllocator.init(a);
    defer media_arena.deinit();
    var hooks = s.helperUsageHooks();
    hooks.semantic = identity;
    var outcome = try llm.stream(a, s.rt.io, cfg, .{
        .instructions = system_text,
        .items = try projectMedia(media_arena.allocator(), route, items),
        .with_tools = false,
    }, hooks, &s.turn.cancel);
    switch (outcome) {
        .failed => |msg| {
            defer a.free(msg);
            // Keep a helper's output limit distinct from the prompt's stop reason.
            s.emitError("{s} failed: {s}", .{ name, msg });
            return error.ModelFailed;
        },
        .ok => |r| {
            _ = s.addUsage(r.usageConfig(cfg), r.meter());
            // A progress update must never replace history as a summary.
            // Helpers do not consume the prompt's empty-reply allowance.
            if (r.reply() != .answer) {
                outcome.deinit(a);
                return error.MissingHelperAnswer;
            }
            return r;
        },
    }
}
