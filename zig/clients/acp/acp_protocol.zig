//! ACP v1 wire conversion and JSON-RPC validation. Keep editor content separate
//! from daemon commands. Ordinary ACP prompts are submitted literally.
const std = @import("std");
const core = @import("../shared/client.zig");
const wire = @import("../../core/protocol/wire.zig");
const Image = @import("../../core/image_url.zig").Image;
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
    if (eq(kind, "image") or eq(kind, "audio") or eq(kind, "video")) return string(b, "mimeType") and string(b, "data");
    if (eq(kind, "resource_link")) return string(b, "uri") and string(b, "name");
    if (eq(kind, "resource")) {
        const r = field(b, "resource");
        return string(r, "uri") and (string(r, "text") or string(r, "blob"));
    }
    return false;
}
pub const Prompt = @FieldType(wire.CommandPayload, "prompt.submit");
pub fn prompt(a: A, blocks: V) !Prompt {
    var texts: std.ArrayList([]const u8) = .empty;
    var images: std.ArrayList([]const u8) = .empty;
    for (blocks.array.items) |b| {
        const kind = text(b, "type");
        if (eq(kind, "text")) {
            try texts.append(a, text(b, "text"));
        } else if (eq(kind, "image")) {
            const image = try Image.fromParts(text(b, "mimeType"), text(b, "data"));
            try images.append(a, try image.urlAlloc(a));
        } else if (eq(kind, "video")) {
            return error.UnsupportedVideo;
        } else if (eq(kind, "resource")) {
            const r = field(b, "resource");
            if (string(r, "text")) {
                try texts.append(a, try a.print("{s}\n{s}", .{ text(r, "uri"), text(r, "text") }));
            } else {
                if (!string(r, "mimeType")) return error.UnsupportedPrompt;
                const image = try Image.fromParts(text(r, "mimeType"), text(r, "blob"));
                try images.append(a, try image.urlAlloc(a));
                try texts.append(a, text(r, "uri"));
            }
        } else if (eq(kind, "resource_link")) try texts.append(a, text(b, "uri")) else return error.UnsupportedPrompt;
    }
    const joined = try std.mem.join(a, "\n\n", texts.items);
    if (!hasNonWhitespace(joined) and images.items.len == 0) return error.EmptyPrompt;
    return .{ .text = joined, .literal = true, .images = if (images.items.len > 0) images.items else null };
}
/// Slash commands originate in editor text. Embedded files and images can
/// contain the same words and must stay attached to their ordinary prompt.
pub fn reviewRequest(a: A, blocks: V, prompt_text: []const u8) !?wire.ReviewRequest {
    for (blocks.array.items) |block| if (!eq(text(block, "type"), "text")) return null;
    var words = std.mem.tokenizeAny(u8, prompt_text, " \t\r\n");
    if (!eq(words.next() orelse return null, "/review")) return null;
    var args: std.ArrayList([]const u8) = .empty;
    while (words.next()) |word| try args.append(a, word);
    return try wire.ReviewRequest.parse(a, args.items);
}

pub fn reviewUpdate(a: A, payload: V) !V {
    if (payload != .object) return error.InvalidReviewResult;
    var fields = payload.object;
    // Some journals contain only the structured result. Supply the missing
    // display string for decoding without changing the original metadata.
    if (field(payload, "text") == .null) {
        fields = try fields.clone(a);
        try fields.put(a, "text", .{ .string = "" });
    }
    const review = (try wire.decodeEvent(a, .@"review.result", .{ .object = fields })).@"review.result";
    const display = if (review.text.len != 0) review.text else blk: {
        var out: std.Io.Writer.Allocating = .init(a);
        for (review.findings) |finding| try out.writer.print("[{s}] {s}:{d} {s}\n", .{ finding.priority, finding.path, finding.line, finding.message });
        try out.writer.writeAll(review.summary orelse "");
        if (out.written().len == 0) return error.InvalidReviewResult;
        break :blk out.written();
    };
    return value(a, .{
        .sessionUpdate = "agent_message_chunk",
        .content = .{ .type = "text", .text = display },
        ._meta = .{ .@"pylon/review" = payload },
    });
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
    if (!replay and eq(kind, "ptc.images")) {
        const result = (try wire.decodeEvent(a, .@"ptc.images", p)).@"ptc.images";
        const blocks = try a.alloc(V, result.images.len);
        for (result.images, blocks) |url, *block| {
            const image = try Image.parse(url);
            block.* = try value(a, .{ .type = "content", .content = .{ .type = "image", .mimeType = image.mime, .data = image.data } });
        }
        return try value(a, .{ .sessionUpdate = "tool_call_update", .toolCallId = result.id, .content = blocks });
    }
    if (replay and eq(kind, "review.result")) return reviewUpdate(a, p) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => if (field(p, "text") == .string) try value(a, .{ .sessionUpdate = "agent_message_chunk", .content = .{ .type = "text", .text = text(p, "text") } }) else null,
    };
    if (replay and (eq(kind, "user.message") or eq(kind, "llm.text_done") or eq(kind, "llm.reasoning_done"))) {
        return try value(a, .{ .sessionUpdate = if (eq(kind, "user.message")) "user_message_chunk" else if (eq(kind, "llm.text_done")) "agent_message_chunk" else "agent_thought_chunk", .content = .{ .type = "text", .text = try jsString(a, p, "text") } });
    }
    if (!replay and (eq(kind, "llm.text_delta") or eq(kind, "llm.reasoning_delta"))) {
        return try value(a, .{ .sessionUpdate = if (eq(kind, "llm.text_delta")) "agent_message_chunk" else "agent_thought_chunk", .content = .{ .type = "text", .text = try jsString(a, p, "delta") } });
    }
    const tag: wire.Event = if (eq(kind, "ptc.exec_start")) .@"ptc.exec_start" else if (eq(kind, "ptc.exec_end")) .@"ptc.exec_end" else return null;
    const decoded = try historicalEvent(a, tag, p);
    // Older workers used numeric ids or supplied exec_id separately.
    const id = if (field(p, "exec_id") != .null)
        try jsString(a, p, "exec_id")
    else if (decoded != null and field(p, "id") == .string)
        switch (decoded.?) {
            inline .@"ptc.exec_start", .@"ptc.exec_end" => |cell| cell.id,
            else => unreachable,
        }
    else
        try jsString(a, p, "id");
    if (tag == .@"ptc.exec_start") return try value(a, .{ .sessionUpdate = "tool_call", .toolCallId = id, .title = "Python", .kind = "execute", .status = "in_progress", .rawInput = .{ .code = optional(p, "code") } });
    const ok = if (decoded) |event| event.@"ptc.exec_end".ok orelse false else core.boolean(p, "ok");
    return try value(a, .{ .sessionUpdate = "tool_call_update", .toolCallId = id, .status = if (ok) "completed" else "failed", .rawOutput = .{ .stdout = optional(p, "stdout"), .@"error" = optional(p, "error") } });
}

// Historical journal rows may omit fields required on live requests. Keep the
// raw object for ACP rawInput/rawOutput to preserve absent versus explicit null.
fn historicalEvent(a: A, tag: wire.Event, payload: V) !?wire.EventPayload {
    return wire.decodeEvent(a, tag, payload) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => null,
    };
}

pub const Permission = struct { call_id: []const u8, params: V };
pub fn permission(a: A, sid: []const u8, p: V) !Permission {
    const decoded = try historicalEvent(a, .@"approval.request", p);
    const request = if (decoded) |event| event.@"approval.request" else null;
    const call_id = if (request) |r| r.call_id else try jsString(a, p, "call_id");
    const kind = if (request) |r| r.kind else text(p, "kind");
    var parts: std.ArrayList([]const u8) = .empty;
    if (kind.len > 0) try parts.append(a, kind);
    const targets = if (request) |r| [3][]const u8{ r.path, r.command, r.mcp_tool orelse "" } else [3][]const u8{ text(p, "path"), text(p, "command"), text(p, "mcp_tool") };
    for (targets) |target| {
        if (target.len > 0) {
            try parts.append(a, target);
            break;
        }
    }
    return .{ .call_id = call_id, .params = try value(a, .{ .sessionId = sid, .toolCall = .{ .toolCallId = call_id, .title = try std.mem.join(a, " · ", parts.items), .rawInput = .{ .path = optional(p, "path"), .command = optional(p, "command"), .diff = optional(p, "diff"), .justification = optional(p, "justification"), .escalate = optional(p, "escalate") } }, .options = .{ .{ .optionId = "allow", .kind = "allow_once", .name = "Allow once" }, .{ .optionId = "reject", .kind = "reject_once", .name = "Reject" } } }) };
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

test "ACP preserves explicit nulls, absent fields and legacy execution ids" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cell = try value(a, .{ .type = "ptc.exec_end", .payload = .{ .id = "inner", .exec_id = 17, .stdout = @as(V, .null) } });
    const rendered = (try update(a, cell, true)).?;
    try std.testing.expectEqualStrings("17", text(rendered, "toolCallId"));
    try std.testing.expectEqualStrings("failed", text(rendered, "status"));
    const output = field(rendered, "rawOutput");
    try std.testing.expect(has(output, "stdout") and field(output, "stdout") == .null);
    try std.testing.expect(!has(output, "error"));

    const question = try permission(a, "session", try value(a, .{ .call_id = "request", .kind = "mcp.call", .mcp_tool = "list", .diff = @as(V, .null) }));
    const tool = field(question.params, "toolCall");
    try std.testing.expectEqualStrings(question.call_id, text(tool, "toolCallId"));
    try std.testing.expectEqualStrings("mcp.call · list", text(tool, "title"));
    const input = field(tool, "rawInput");
    try std.testing.expect(has(input, "diff") and field(input, "diff") == .null);
    try std.testing.expect(!has(input, "escalate"));
}

test "ACP review is exact, text only, and shares revision and focus parsing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const blocks = try value(a, .{.{ .type = "text", .text = "/review" }});
    try std.testing.expect(try reviewRequest(a, blocks, "/reviewer please") == null);
    try std.testing.expect(try reviewRequest(a, blocks, "discuss /review") == null);
    try std.testing.expectError(error.InvalidReview, reviewRequest(a, blocks, "/review --base"));
    const request = (try reviewRequest(a, blocks, "/review --commit abc -- --focus")).?;
    try std.testing.expectEqualStrings("commit", @tagName(request.target));
    try std.testing.expectEqualStrings("abc", request.revision);
    try std.testing.expectEqualStrings("--focus", request.focus);
    const mixed = try value(a, .{ .{ .type = "text", .text = "/review" }, .{ .type = "image", .mimeType = "image/png", .data = "eA==" } });
    try std.testing.expect(try reviewRequest(a, mixed, "/review") == null);
    try std.testing.expectEqualStrings("data:image/png;base64,eA==", (try prompt(a, mixed)).images.?[0]);
}

test "ACP replays structured-only and historical text reviews" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const structured = try value(a, .{ .type = "review.result", .payload = .{ .summary = "Fix the retry.", .findings = .{.{ .priority = "P1", .path = "client.zig", .line = 42, .message = "Replay loses the ID." }} } });
    const shown = (try update(a, structured, true)).?;
    try std.testing.expectEqualStrings("[P1] client.zig:42 Replay loses the ID.\nFix the retry.", text(field(shown, "content"), "text"));
    try std.testing.expect(!has(field(field(shown, "_meta"), "pylon/review"), "text"));
    const old = try value(a, .{ .type = "review.result", .payload = .{ .text = "Old review", .findings = "older format" } });
    const replayed = (try update(a, old, true)).?;
    try std.testing.expectEqualStrings("Old review", text(field(replayed, "content"), "text"));
}

test "ACP embedded images and live Python image results keep the same content and call ID" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try prompt(a, try value(a, .{
        .{ .type = "resource", .resource = .{ .uri = "file:///one.png", .mimeType = "image/png", .blob = "AAAA" } },
        .{ .type = "image", .mimeType = "image/jpeg", .data = "YWJj" },
    }));
    try std.testing.expectEqualStrings("file:///one.png", result.text);
    try std.testing.expectEqualStrings("data:image/png;base64,AAAA", result.images.?[0]);
    try std.testing.expectEqualStrings("data:image/jpeg;base64,YWJj", result.images.?[1]);
    const event = try value(a, .{ .type = "ptc.images", .payload = .{ .id = "python-1", .images = result.images.? } });
    const out = (try update(a, event, false)).?;
    try std.testing.expectEqualStrings("python-1", text(out, "toolCallId"));
    try std.testing.expectEqualStrings("tool_call_update", text(out, "sessionUpdate"));
    const contents = field(out, "content").array.items;
    try std.testing.expectEqualStrings("image/png", text(field(contents[0], "content"), "mimeType"));
    try std.testing.expectEqualStrings("YWJj", text(field(contents[1], "content"), "data"));
    try std.testing.expect(try update(a, event, true) == null);
    try std.testing.expectError(error.InvalidImage, prompt(a, try value(a, .{.{ .type = "image", .mimeType = "image/png", .data = "oops!" }})));
    try std.testing.expectError(error.UnsupportedVideo, prompt(a, try value(a, .{.{ .type = "resource", .resource = .{ .uri = "file:///one.mp4", .mimeType = "video/mp4", .blob = "AAAA" } }})));
}
