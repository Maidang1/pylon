//! Standalone Responses compaction. Preserve the *entire* returned window
//! (including any messages retained by the server) as one native item.
const std = @import("std");
const llm = @import("../llm/responses.zig");
const frames = @import("../../core/protocol/frames.zig");
const Session = @import("../session/session.zig").Session;
const spans = @import("../session/spans.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub fn enabled(cfg: llm.Config, env: ?*const std.process.Environ.Map) bool {
    if (cfg.provider != .responses) return false;
    if (env) |vars| {
        if (vars.get("PYLON_NATIVE_COMPACT")) |v|
            return eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "true");
    }
    return eql(u8, std.mem.trimEnd(u8, cfg.base_url, "/"), llm.providerDefaults(.responses, null).base_url) and
        (std.mem.startsWith(u8, cfg.model, "gpt-5") or std.mem.startsWith(u8, cfg.model, "gpt-6"));
}

const Result = struct {
    item: []u8,
    input: ?u64,
    output: ?u64,
    cached: ?u64,
};

fn tokens(obj: ?std.json.ObjectMap, field: []const u8) ?u64 {
    const n = frames.getIntField(obj orelse return null, field) orelse return null;
    return if (n >= 0) @intCast(n) else null;
}

fn decode(a: Allocator, cfg: llm.Config, bytes: []const u8) !Result {
    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidCompaction;
    const obj = parsed.value.object;
    const output = obj.get("output") orelse return error.InvalidCompaction;
    if (output != .array) return error.InvalidCompaction;
    var found = false;
    for (output.array.items) |item| {
        if (item != .object) return error.InvalidCompaction;
        if (eql(u8, frames.getStringField(item.object, "type") orelse "", "compaction")) {
            const encrypted = frames.getStringField(item.object, "encrypted_content") orelse return error.InvalidCompaction;
            if (encrypted.len == 0) return error.InvalidCompaction;
            found = true;
        }
    }
    if (!found) return error.InvalidCompaction;
    const usage = frames.getObjectField(obj, "usage");
    return .{
        .item = try std.json.Stringify.valueAlloc(a, .{
            .type = "pylon_responses_content",
            .compaction = true,
            .items = output,
            .model = cfg.model,
            .base_url = cfg.base_url,
        }, .{}),
        .input = tokens(usage, "input_tokens"),
        .output = tokens(usage, "output_tokens"),
        .cached = tokens(if (usage) |u| frames.getObjectField(u, "input_tokens_details") else null, "cached_tokens"),
    };
}

pub fn compact(s: *Session, cfg: llm.Config, items: []const []const u8, instructions: []const u8, turn_id: spans.Id) ![]u8 {
    const step = spans.Span.begin(s, .ModelStep, turn_id, "Compact Responses context", null);
    var status: spans.Status = .completed;
    defer step.finish(status);
    errdefer status = if (s.isCancelled()) .interrupted else .failed;
    if (s.isCancelled()) return error.Cancelled;
    const a = s.allocator;
    var payload: std.Io.Writer.Allocating = .init(a);
    defer payload.deinit();
    const w = &payload.writer;
    try w.writeAll("{\"model\":");
    try frames.writeJsonString(w, cfg.model);
    try w.writeAll(",\"instructions\":");
    try frames.writeJsonString(w, instructions);
    try w.writeAll(",\"input\":");
    try llm.writeInput(w, cfg, items);
    try w.writeByte('}');
    const bytes = try post(a, s.rt.io, cfg, payload.written(), &s.turn.cancel);
    defer a.free(bytes);
    if (s.isCancelled()) return error.Cancelled;
    const result = try decode(a, cfg, bytes);
    s.addUsage(result.input, result.output, result.cached, null);
    return result.item;
}

fn post(a: Allocator, io: std.Io, cfg: llm.Config, payload: []u8, cancel: *llm.Cancel) ![]u8 {
    if (cfg.api_key.len == 0) return error.InvalidKey;
    for (cfg.api_key) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidKey;
    const url = try std.fmt.allocPrint(a, "{s}/responses/compact", .{std.mem.trimEnd(u8, cfg.base_url, "/")});
    defer a.free(url);
    const bearer = try std.fmt.allocPrint(a, "Bearer {s}", .{cfg.api_key});
    defer a.free(bearer);
    var client: std.http.Client = .{ .allocator = a, .io = io };
    defer client.deinit();
    var req = try client.request(.POST, try std.Uri.parse(url), .{
        .headers = .{
            .authorization = .{ .override = bearer },
            .content_type = .{ .override = "application/json" },
        },
        .redirect_behavior = .unhandled,
        .keep_alive = false,
    });
    defer req.deinit();
    // Same single in-flight socket as llm.stream. Interrupt must also wake
    // a non-streaming receiveHead blocked waiting for the compacted window.
    cancel.mutex.lockUncancelable(io);
    cancel.fd = req.connection.?.stream_reader.stream.socket.handle;
    cancel.mutex.unlock(io);
    defer {
        cancel.mutex.lockUncancelable(io);
        cancel.fd = null;
        cancel.mutex.unlock(io);
    }
    if (cancel.isSet()) return error.Cancelled;
    try req.sendBodyComplete(payload);
    var redirect: [4096]u8 = undefined;
    var resp = try req.receiveHead(&redirect);
    if (resp.head.status != .ok) {
        std.log.warn("Responses compact HTTP {d}", .{@backingInt(resp.head.status)});
        return error.CompactRequestRejected;
    }
    var transfer: [16384]u8 = undefined;
    const buffer = try a.alloc(u8, resp.head.content_encoding.minBufferCapacity());
    defer a.free(buffer);
    var decompress: std.http.Decompress = undefined;
    const reader = resp.readerDecompressing(&transfer, &decompress, buffer);
    return reader.allocRemaining(a, .unlimited);
}

test "context budget native compaction is opt-in for custom endpoints and Responses only" {
    var cfg = llm.providerDefaults(.responses, null);
    try std.testing.expect(enabled(cfg, null));
    cfg.base_url = "https://example.org/v1";
    try std.testing.expect(!enabled(cfg, null));
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PYLON_NATIVE_COMPACT", "1");
    try std.testing.expect(enabled(cfg, &env));
    cfg.provider = .anthropic;
    try std.testing.expect(!enabled(cfg, &env));
}

test "context budget native compaction preserves order and rejects incomplete output" {
    const a = std.testing.allocator;
    const cfg = llm.providerDefaults(.responses, null);
    const result = try decode(a, cfg,
        \\{"output":[{"role":"user","content":"original"},{"type":"compaction","encrypted_content":"state"}],"usage":{"input_tokens":50,"output_tokens":12}}
    );
    defer a.free(result.item);
    try std.testing.expectEqual(50, result.input.?);
    try std.testing.expectEqual(12, result.output.?);
    try std.testing.expect(std.mem.indexOf(u8, result.item, "\"original\"").? < std.mem.indexOf(u8, result.item, "\"state\"").?);
    try std.testing.expectError(error.InvalidCompaction, decode(a, cfg,
        \\{"output":[{"type":"compaction"}]}
    ));
}
