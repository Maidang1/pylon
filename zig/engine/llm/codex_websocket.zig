//! Codex Responses streaming. Only the session's serialized model loop owns
//! its cache. Helpers use a private socket and never inherit a continuation.
const std = @import("std");
const llm = @import("responses.zig");
const frames = @import("../../core/protocol/frames.zig");
const Transport = @import("../../core/protocol/transport.zig").Transport;
const Attempt = @import("provider_retry.zig").Attempt;
const Socket = @import("websocket_client.zig").Socket;
const Sha = std.crypto.hash.sha2.Sha256;
const S = []const u8;
const A = std.mem.Allocator;
const V = std.json.Value;
const eq = std.mem.eql;

const Continuation = struct {
    id: []u8,
    count: usize,
    digest: [32]u8,
};

pub const Cache = struct {
    socket: ?*Socket = null,
    route: ?[32]u8 = null,
    previous: ?Continuation = null,
    fallback: bool = false,

    pub fn clear(self: *Cache) void {
        if (self.socket) |socket| {
            if (self.previous) |prev| socket.client.allocator.free(prev.id);
            socket.destroy();
        }
        self.* = .{};
    }

    fn select(self: *Cache, cfg: llm.Config, session: ?S, mode: Transport) void {
        var hasher = Sha.init(.{});
        for ([_]S{ session orelse "", cfg.base_url, cfg.profile orelse "", cfg.api_key, cfg.model, @tagName(mode) }) |field| {
            hasher.update(field);
            hasher.update("\x00");
        }
        const key = hasher.finalResult();
        if (self.route == null or !eq(u8, &self.route.?, &key)) self.clear();
        self.route = key;
    }
};

// Compare the exact non-input options and every previously sent item plus
// the assistant items that the Responses history writer will replay.
fn prefix(a: A, options: S, input: []const V, output: []const V) ![32]u8 {
    var hash = Sha.init(.{});
    hash.update(options);
    for ([_][]const V{ input, output }) |items| {
        for (items) |item| hash.update(try std.json.Stringify.valueAlloc(a, item, .{}));
    }
    return hash.finalResult();
}

const Body = struct {
    data: []u8,
    options: S,
    input: []const V,
    delta: bool,

    fn prepare(a: A, payload: S, previous: ?Continuation) !Body {
        var root = try std.json.parseFromSliceLeaky(V, a, payload, .{});
        const input = root.object.get("input").?.array.items;
        _ = root.object.orderedRemove("input");
        const options = try std.json.Stringify.valueAlloc(a, root, .{});
        var start: usize = 0;
        if (previous) |prev| {
            if (input.len > prev.count and eq(u8, &prev.digest, &try prefix(a, options, input[0..prev.count], &.{}))) {
                try root.object.put(a, "previous_response_id", .{ .string = prev.id });
                start = prev.count;
            }
        }
        try root.object.put(a, "type", .{ .string = "response.create" });
        var items = std.json.Array.init(a);
        try items.appendSlice(input[start..]);
        try root.object.put(a, "input", .{ .array = items });
        return .{ .data = try std.json.Stringify.valueAlloc(a, root, .{}), .options = options, .input = input, .delta = start != 0 };
    }

    fn remember(body: Body, arena: A, cache: *Cache, response: std.json.ObjectMap, result: llm.TurnResult) !void {
        const id = frames.getStringField(response, "id") orelse return;
        if (id.len == 0) return;
        const history = try std.json.parseFromSliceLeaky(V, arena, result.native_history orelse return, .{});
        const output = history.object.get("items").?.array.items;
        const digest = try prefix(arena, body.options, body.input, output);
        cache.previous = .{ .count = body.input.len + output.len, .digest = digest, .id = try cache.socket.?.client.allocator.dupe(u8, id) };
    }
};

fn stale(obj: std.json.ObjectMap) bool {
    const response = frames.getObjectField(obj, "response") orelse obj;
    const detail = frames.getObjectField(response, "error") orelse response;
    const code = frames.getStringField(detail, "code") orelse return false;
    return eq(u8, code, "previous_response_not_found") or eq(u8, code, "previous_response_id_not_found");
}

fn exchange(a: A, arena: A, cfg: llm.Config, body: Body, cache: *Cache, hooks: llm.Hooks, cancel: *llm.Cancel, attempt: *Attempt, started: *bool, cached: bool) !llm.Outcome {
    const socket = cache.socket.?;
    cancel.bind(socket.fd());
    defer cancel.unbind();
    if (cancel.isSet()) return error.Cancelled;
    try socket.send(1, body.data);
    var collector = llm.Collector.init(a);
    defer collector.deinit();
    collector.cfg = cfg;
    collector.attempt = attempt;
    while (!cancel.isSet()) {
        const data = try socket.receive(a);
        defer a.free(data);
        if (cancel.isSet()) return error.Cancelled;
        var parsed = std.json.parseFromSlice(V, a, data, .{}) catch return error.InvalidWebSocketEvent;
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidWebSocketEvent;
        const obj = parsed.value.object;
        const kind = frames.getStringField(obj, "type") orelse return error.InvalidWebSocketEvent;
        if (!started.* and body.delta and (eq(u8, kind, "error") or eq(u8, kind, "response.failed")) and stale(obj))
            return error.StaleContinuation;
        if (std.mem.startsWith(u8, kind, "response.") and !eq(u8, kind, "response.created") and !eq(u8, kind, "response.in_progress"))
            started.* = true;
        if (try collector.handleObject(data, obj, hooks)) |failure| return .{ .failed = failure };
        if (collector.finished) {
            var result = try collector.finish();
            errdefer result.deinit(a);
            if (cached) try body.remember(arena, cache, frames.getObjectField(obj, "response") orelse obj, result);
            return .{ .ok = result };
        }
    }
    return error.Cancelled;
}

/// null authorizes a single ordinary HTTP attempt using the original payload.
pub fn stream(a: A, io: std.Io, cfg: llm.Config, uri: std.Uri, payload: S, bearer: S, account: S, hooks: llm.Hooks, cancel: *llm.Cancel, attempt: *Attempt, mode: Transport) !?llm.Outcome {
    var local: Cache = .{};
    defer local.clear();
    const cache = if (hooks.session_id != null) hooks.codex_socket orelse &local else &local;
    const cached = mode != .websocket and cache != &local;
    errdefer cache.clear();
    while (!cancel.isSet()) {
        cache.select(cfg, hooks.session_id, mode);
        if (cache.fallback) return null;
        if (cache.socket == null) {
            cache.socket = Socket.open(a, io, uri, bearer, account, hooks.session_id, cancel) catch |err| {
                if (cancel.isSet()) return error.Cancelled;
                if (err == error.OutOfMemory or err == error.InvalidSessionId) return err;
                cache.fallback = true;
                return null;
            };
        }
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const body = try Body.prepare(arena.allocator(), payload, cache.previous);
        if (cache.previous) |prev| cache.socket.?.client.allocator.free(prev.id);
        cache.previous = null;
        var started = false;
        const result = exchange(a, arena.allocator(), cfg, body, cache, hooks, cancel, attempt, &started, cached) catch |err| {
            cache.clear();
            if (cancel.isSet()) return error.Cancelled;
            if (err == error.StaleContinuation) continue; // fresh socket, no previous id
            switch (err) {
                error.ReadFailed, error.WriteFailed, error.EndOfStream => {
                    if (started) return error.WebSocketStreamInterrupted;
                    cache.select(cfg, hooks.session_id, mode);
                    cache.fallback = true;
                    return null;
                },
                else => return err,
            }
        };
        if (result == .failed) {
            cache.clear();
            if (started) attempt.transient = false;
        }
        return result;
    }
    return error.Cancelled;
}
