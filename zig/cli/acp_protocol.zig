//! ACP v1 wire conversion and JSON-RPC validation. Keep editor content separate
//! from daemon commands: in particular all ACP prompts are literal.
const std = @import("std");
const core = @import("../client.zig");
const A = std.mem.Allocator;
const V = std.json.Value;
const field = core.field;
const text = core.text;
const eq = core.eq;

pub fn value(a: A, input: anytype) !V {
    return std.json.parseFromSliceLeaky(V, a, try core.stringify(a, input), .{ .allocate = .alloc_always });
}
pub fn has(v: V, key: []const u8) bool {
    return v == .object and v.object.contains(key);
}
pub fn idValid(id: V) bool {
    return switch (id) {
        .null, .string, .integer => true,
        .float => std.math.isFinite(id.float),
        .number_string => std.math.isFinite(std.fmt.parseFloat(f64, id.number_string) catch return false),
        else => false,
    };
}
pub fn sameId(a: V, b: V) bool {
    if (a == .integer and b == .float) return @as(f64, @floatFromInt(a.integer)) == b.float;
    if (a == .float and b == .integer) return a.float == @as(f64, @floatFromInt(b.integer));
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .string => eq(a.string, b.string),
        .integer => a.integer == b.integer,
        .float => a.float == b.float,
        else => false,
    };
}
pub const Frame = enum { request, notification, response, invalid };
pub fn classify(v: V) Frame {
    if (v != .object) return .invalid;
    // Malformed responses are consumed, never answered (avoids RPC loops).
    if (!has(v, "method") and (has(v, "id") or has(v, "result") or has(v, "error"))) return .response;
    if (!eq(text(v, "jsonrpc"), "2.0") or field(v, "method") != .string) return .invalid;
    if (!has(v, "id")) return .notification;
    return if (idValid(field(v, "id"))) .request else .invalid;
}
pub fn validResponse(v: V) bool {
    if (!eq(text(v, "jsonrpc"), "2.0") or !has(v, "id") or !idValid(field(v, "id"))) return false;
    if (has(v, "result") == has(v, "error")) return false;
    if (has(v, "error")) return field(field(v, "error"), "code") == .integer and field(field(v, "error"), "message") == .string;
    return true;
}
fn string(v: V, key: []const u8) bool {
    return field(v, key) == .string;
}
fn optionalString(v: V, key: []const u8) bool {
    return field(v, key) == .null or string(v, key);
}

/// Validates required SDK fields. Optional capability/metadata fields are
/// intentionally ignored, as the SDK defaults unsupported metadata on error.
pub fn paramsValid(method: []const u8, p: V) bool {
    if (p != .object) return false;
    if (eq(method, "initialize")) {
        const ver = field(p, "protocolVersion");
        return switch (ver) {
            .integer => ver.integer >= 0 and ver.integer <= 65535,
            .float => std.math.isFinite(ver.float) and ver.float == @floor(ver.float) and ver.float >= 0 and ver.float <= 65535,
            else => false,
        };
    }
    if (eq(method, "session/new") or eq(method, "session/load")) {
        if (!string(p, "cwd") or (eq(method, "session/load") and !string(p, "sessionId"))) return false;
        // mcpServers is required, but explicit null defaults to [].
        if (!has(p, "mcpServers")) return false;
        const servers = field(p, "mcpServers");
        if (servers != .null and servers != .array) return false;
        if (servers == .array) for (servers.array.items) |server| {
            if (!mcpServerValid(server)) return false;
        };
        const dirs = field(p, "additionalDirectories");
        if (dirs != .null) {
            if (dirs != .array) return false;
            for (dirs.array.items) |dir| if (dir != .string) return false;
        }
        const system = field(p, "systemPrompt");
        if (system != .null and !systemPromptValid(system)) return false;
        return true;
    }
    if (eq(method, "session/list")) return optionalString(p, "cwd") and optionalString(p, "cursor");
    if (eq(method, "session/close") or eq(method, "session/cancel")) return string(p, "sessionId");
    if (eq(method, "session/prompt")) {
        if (!string(p, "sessionId")) return false;
        const blocks = field(p, "prompt");
        if (blocks != .array) return false;
        for (blocks.array.items) |block| if (!blockValid(block)) return false;
        return true;
    }
    return true;
}
fn pairsValid(p: V, key: []const u8) bool {
    if (!has(p, key)) return false;
    const list = field(p, key);
    if (list == .null) return true;
    if (list != .array) return false;
    for (list.array.items) |item| if (!string(item, "name") or !string(item, "value")) return false;
    return true;
}
fn mcpServerValid(p: V) bool {
    if (!string(p, "name")) return false;
    const kind = text(p, "type");
    if (eq(kind, "http") or eq(kind, "sse")) return string(p, "url") and pairsValid(p, "headers");
    if (has(p, "type") and !eq(kind, "stdio")) return false;
    if (!string(p, "command") or !pairsValid(p, "env") or !has(p, "args")) return false;
    const args = field(p, "args");
    if (args == .null) return true;
    if (args != .array) return false;
    for (args.array.items) |arg| if (arg != .string) return false;
    return true;
}
fn systemPromptValid(p: V) bool {
    if (field(p, "mode") != .string) return false;
    const blocks = field(p, "content");
    if (blocks != .array) return false;
    for (blocks.array.items) |block| if (!blockValid(block)) return false;
    return true;
}
fn blockValid(b: V) bool {
    const kind = text(b, "type");
    if (eq(kind, "text")) return string(b, "text");
    if (eq(kind, "image") or eq(kind, "audio")) return string(b, "mimeType") and string(b, "data");
    if (eq(kind, "resource_link")) return string(b, "uri") and string(b, "name");
    if (eq(kind, "resource")) {
        const r = field(b, "resource");
        return string(r, "uri") and (string(r, "text") or string(r, "blob"));
    }
    return false;
}
pub const Prompt = struct { text: []const u8, images: ?[]const []const u8 = null, literal: bool = true };
pub fn prompt(a: A, blocks: V) !Prompt {
    var texts: std.ArrayList([]const u8) = .empty;
    var images: std.ArrayList([]const u8) = .empty;
    for (blocks.array.items) |b| {
        const kind = text(b, "type");
        if (eq(kind, "text")) try texts.append(a, text(b, "text")) else if (eq(kind, "image")) try images.append(a, try std.fmt.allocPrint(a, "data:{s};base64,{s}", .{ text(b, "mimeType"), text(b, "data") })) else if (eq(kind, "resource") and string(field(b, "resource"), "text")) {
            const r = field(b, "resource");
            try texts.append(a, try std.fmt.allocPrint(a, "{s}\n{s}", .{ text(r, "uri"), text(r, "text") }));
        } else if (eq(kind, "resource_link")) try texts.append(a, text(b, "uri")) else return error.UnsupportedPrompt;
    }
    const joined = try std.mem.join(a, "\n\n", texts.items);
    if (!hasNonWhitespace(joined) and images.items.len == 0) return error.EmptyPrompt;
    return .{ .text = joined, .images = if (images.items.len > 0) images.items else null };
}
fn hasNonWhitespace(bytes: []const u8) bool {
    var it = (std.unicode.Utf8View.init(bytes) catch return true).iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        0x9...0xd, 0x20, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => {},
        else => return true,
    };
    return false;
}
pub fn jsString(a: A, p: V, key: []const u8) ![]const u8 {
    if (!has(p, key)) return "undefined";
    const v = field(p, key);
    return switch (v) {
        .string => v.string,
        .object => "[object Object]",
        else => core.stringify(a, v),
    };
}
fn optional(p: V, key: []const u8) ?V {
    return if (has(p, key)) field(p, key) else null;
}
pub fn update(a: A, ev: V, replay: bool) !?V {
    const kind = text(ev, "type");
    const p = field(ev, "payload");
    if (replay and (eq(kind, "user.message") or eq(kind, "llm.text_done") or eq(kind, "llm.reasoning_done"))) {
        return try value(a, .{ .sessionUpdate = if (eq(kind, "user.message")) "user_message_chunk" else if (eq(kind, "llm.text_done")) "agent_message_chunk" else "agent_thought_chunk", .content = .{ .type = "text", .text = try jsString(a, p, "text") } });
    }
    if (!replay and (eq(kind, "llm.text_delta") or eq(kind, "llm.reasoning_delta"))) {
        return try value(a, .{ .sessionUpdate = if (eq(kind, "llm.text_delta")) "agent_message_chunk" else "agent_thought_chunk", .content = .{ .type = "text", .text = try jsString(a, p, "delta") } });
    }
    const id = try jsString(a, p, if (field(p, "exec_id") != .null) "exec_id" else "id");
    if (eq(kind, "ptc.exec_start")) return try value(a, .{ .sessionUpdate = "tool_call", .toolCallId = id, .title = "Python", .kind = "execute", .status = "in_progress", .rawInput = .{ .code = optional(p, "code") } });
    if (eq(kind, "ptc.exec_end")) return try value(a, .{ .sessionUpdate = "tool_call_update", .toolCallId = id, .status = if (core.boolean(p, "ok")) "completed" else "failed", .rawOutput = .{ .stdout = optional(p, "stdout"), .@"error" = optional(p, "error") } });
    return null;
}
pub fn permission(a: A, sid: []const u8, p: V) !V {
    var parts: std.ArrayList([]const u8) = .empty;
    if (text(p, "kind").len > 0) try parts.append(a, text(p, "kind"));
    for ([_][]const u8{ "path", "command", "mcp_tool" }) |key| {
        if (text(p, key).len > 0) {
            try parts.append(a, text(p, key));
            break;
        }
    }
    return value(a, .{ .sessionId = sid, .toolCall = .{ .toolCallId = try jsString(a, p, "call_id"), .title = try std.mem.join(a, " · ", parts.items), .rawInput = .{ .path = optional(p, "path"), .command = optional(p, "command"), .diff = optional(p, "diff"), .justification = optional(p, "justification"), .escalate = optional(p, "escalate") } }, .options = .{ .{ .optionId = "allow", .kind = "allow_once", .name = "Allow once" }, .{ .optionId = "reject", .kind = "reject_once", .name = "Reject" } } });
}
pub fn approved(frame: V) bool {
    if (!validResponse(frame)) return false;
    const outcome = field(field(frame, "result"), "outcome");
    return eq(text(outcome, "outcome"), "selected") and eq(text(outcome, "optionId"), "allow");
}
pub fn isoDate(a: A, millis: i64) ![]const u8 {
    // Daemon timestamps are Unix milliseconds, never pre-1970 dates.
    if (millis < 0) return error.InvalidTimestamp;
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@divTrunc(millis, 1000)) };
    const day = seconds.getEpochDay().calculateYearDay();
    const date = day.calculateMonthDay();
    const time = seconds.getDaySeconds();
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{ day.year, @backingInt(date.month), @as(u8, date.day_index) + 1, time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(), @as(u16, @intCast(@mod(millis, 1000))) });
}

test "ACP JSON-RPC accepts null/string/numeric ids and never answers responses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(Frame.request, classify(try value(a, .{ .jsonrpc = "2.0", .id = @as(V, .null), .method = "initialize" })));
    try std.testing.expectEqual(Frame.notification, classify(try value(a, .{ .jsonrpc = "2.0", .method = "session/cancel" })));
    try std.testing.expectEqual(Frame.invalid, classify(try value(a, .{ .jsonrpc = "2.0", .id = true, .method = "initialize" })));
    try std.testing.expectEqual(Frame.response, classify(try value(a, .{ .id = 1, .result = .{} })));
    try std.testing.expect(sameId(.{ .integer = 1 }, .{ .float = 1.0 }));
    try std.testing.expect(!sameId(.{ .integer = 1 }, .{ .string = "1" }));
}
test "ACP converts mixed literal prompts and rejects unsupported or Unicode-empty content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const blocks = try value(a, .{ .{ .type = "text", .text = "!literal" }, .{ .type = "image", .mimeType = "image/png", .data = "YWJj" }, .{ .type = "resource", .resource = .{ .uri = "file:///x", .text = "source" } }, .{ .type = "resource_link", .uri = "file:///y", .name = "y" } });
    const result = try prompt(a, blocks);
    try std.testing.expectEqualStrings("!literal\n\nfile:///x\nsource\n\nfile:///y", result.text);
    try std.testing.expectEqualStrings("data:image/png;base64,YWJj", result.images.?[0]);
    try std.testing.expect(result.literal);
    try std.testing.expectError(error.EmptyPrompt, prompt(a, try value(a, .{.{ .type = "text", .text = " \n\u{3000}\u{a0}" }})));
    try std.testing.expectError(error.UnsupportedPrompt, prompt(a, try value(a, .{.{ .type = "resource", .resource = .{ .uri = "x", .blob = "eA==" } }})));
}
test "ACP replay emits done messages once and tool updates preserve optional fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const delta = try value(a, .{ .type = "llm.text_delta", .payload = .{ .delta = "hi" } });
    try std.testing.expect(try update(a, delta, true) == null);
    try std.testing.expectEqualStrings("agent_message_chunk", text((try update(a, delta, false)).?, "sessionUpdate"));
    const end = (try update(a, try value(a, .{ .type = "ptc.exec_end", .payload = .{ .id = 4, .ok = false, .@"error" = "bad" } }), true)).?;
    try std.testing.expectEqualStrings("4", text(end, "toolCallId"));
    try std.testing.expectEqualStrings("failed", text(end, "status"));
    try std.testing.expect(!has(field(end, "rawOutput"), "stdout"));
}
test "ACP permissions only allow a valid selected allow response and dates are ISO UTC" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(approved(try value(a, .{ .jsonrpc = "2.0", .id = 1, .result = .{ .outcome = .{ .outcome = "selected", .optionId = "allow" } } })));
    try std.testing.expect(!approved(try value(a, .{ .jsonrpc = "2.0", .id = 1, .result = .{ .outcome = .{ .outcome = "cancelled" } } })));
    try std.testing.expect(!approved(try value(a, .{ .id = 1, .result = .{ .outcome = .{ .outcome = "selected", .optionId = "allow" } } })));
    try std.testing.expectEqualStrings("1970-01-01T00:00:00.000Z", try isoDate(a, 0));
    try std.testing.expectEqualStrings("2024-02-29T12:34:56.789Z", try isoDate(a, 1709210096789));
}

test "ACP SDK params require structural fields and default explicit null lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(paramsValid("initialize", try value(a, .{ .protocolVersion = @as(f64, 1.0) })));
    try std.testing.expect(!paramsValid("initialize", try value(a, .{ .protocolVersion = -1 })));
    try std.testing.expect(!paramsValid("session/new", try value(a, .{ .cwd = "/tmp" })));
    try std.testing.expect(paramsValid("session/new", try value(a, .{ .cwd = "/tmp", .mcpServers = @as(V, .null) })));
    try std.testing.expect(!paramsValid("session/new", try value(a, .{ .cwd = "/tmp", .mcpServers = .{.{}} })));
    try std.testing.expect(paramsValid("session/new", try value(a, .{ .cwd = "/tmp", .mcpServers = .{.{ .name = "local", .command = "mcp", .args = @as(V, .null), .env = @as(V, .null) }} })));
    try std.testing.expect(!paramsValid("session/prompt", try value(a, .{ .sessionId = "s", .prompt = .{.{ .type = "image", .data = "x" }} })));
    try std.testing.expect(!paramsValid("session/prompt", try value(a, .{ .sessionId = "s", .prompt = .{.{ .type = "resource_link", .uri = "file:///x" }} })));
    try std.testing.expect(!paramsValid("session/list", try value(a, .{ .cursor = 2 })));
}
