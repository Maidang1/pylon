const std = @import("std");
const journal = @import("journal.zig");
const field = @import("../../core/protocol/frames.zig").getStringField;

const Role = enum { user, assistant, developer, tool, custom };
const Row = struct {
    entry_id: u64,
    role: Role,
    kind: []const u8,
    text: []const u8,
    call_id: ?[]const u8 = null,
};

fn contentText(item: std.json.ObjectMap, key: []const u8, buf: *std.Io.Writer.Allocating) !?[]const u8 {
    const content = item.get(key) orelse return null;
    if (content == .string) return content.string;
    if (content != .array) return null;
    for (content.array.items) |block| {
        if (block != .object) continue;
        const kind = field(block.object, "type") orelse continue;
        const text = if (std.mem.eql(u8, kind, "input_image"))
            "[image]"
        else if (std.mem.eql(u8, kind, "input_text"))
            field(block.object, "text") orelse continue
        else
            continue;
        if (buf.written().len != 0) try buf.writer.writeByte('\n');
        try buf.writer.writeAll(text);
    }
    return if (buf.written().len > 0) buf.written() else null;
}

fn message(id: u64, kind: journal.Kind, obj: std.json.ObjectMap, buf: *std.Io.Writer.Allocating) !?Row {
    switch (kind) {
        .event => {
            if (!std.mem.eql(u8, field(obj, "event") orelse "", "session.custom_message")) return null;
            const row = @import("../../core/values.zig").field(obj.get("payload") orelse return null, "message");
            return .{ .entry_id = id, .role = .custom, .kind = "custom_message", .text = try @import("../../core/custom_message.zig").text(row, buf) };
        },
        .item => {
            const value = obj.get("item") orelse return null;
            if (value != .object) return null;
            const item = value.object;
            if (field(item, "role")) |role| return .{
                .entry_id = id,
                .role = std.meta.stringToEnum(Role, role) orelse return null,
                .kind = "message",
                .text = try contentText(item, "content", buf) orelse return null,
            };
            const t = field(item, "type") orelse return null;
            const is_call = std.mem.eql(u8, t, "function_call");
            if (!is_call and !std.mem.eql(u8, t, "function_call_output")) return null;
            return .{
                .entry_id = id,
                .role = if (is_call) .assistant else .tool,
                .kind = t,
                .text = try contentText(item, if (is_call) "arguments" else "output", buf) orelse return null,
                .call_id = field(item, "call_id"),
            };
        },
        .compaction => return .{ .entry_id = id, .role = .developer, .kind = "compaction", .text = field(obj, "summary") orelse return null },
        .undo, .redo => return .{ .entry_id = id, .role = .developer, .kind = "notice", .text = field(obj, "notice") orelse return null },
        else => return null,
    }
}

const Scan = struct {
    allocator: std.mem.Allocator,
    role: ?Role,
    seen: i64 = 0,
    start: i64,
    remaining: i64,
    output: ?*std.json.Stringify = null,
    previews: ?[]Preview = null,
    width: usize = 0,
    roles: ?[]const []const u8 = null,
    failed: bool = false,

    fn each(scan: *Scan, id: u64, kind: journal.Kind, obj: std.json.ObjectMap) void {
        if (scan.failed or scan.remaining == 0) return;
        var buf: std.Io.Writer.Allocating = .init(scan.allocator);
        defer buf.deinit();
        var row = (message(id, kind, obj, &buf) catch {
            scan.failed = true;
            return;
        }) orelse return;
        if (scan.role != null and scan.role.? != row.role) return;
        const role = if (kind == .compaction) "compactionSummary" else if (row.role == .tool) "toolResult" else @tagName(row.role);
        if (scan.roles) |roles| {
            for (roles) |allowed| {
                if (std.mem.eql(u8, allowed, role)) break;
            } else return;
        }
        scan.seen += 1;
        if (scan.previews) |rows| {
            if (scan.seen <= scan.start) return;
            const text = if (scan.roles != null) row.text else prefix(row.text, scan.width);
            const preview = &rows[@intCast(scan.seen - scan.start - 1)];
            preview.* = .{
                .index = @intCast(scan.seen - 1),
                .role = role,
                .timestamp = @import("../../core/protocol/frames.zig").getIntField(obj, "ts_ms"),
                .text = scan.allocator.dupe(u8, text) catch {
                    scan.failed = true;
                    return;
                },
                .truncated = text.len < row.text.len,
                .customType = if (std.mem.eql(u8, row.kind, "notice")) row.kind else null,
            };
            if (std.mem.eql(u8, row.kind, "function_call")) {
                if (field(obj.get("item").?.object, "name")) |name| {
                    const calls = scan.allocator.alloc([]const u8, 1) catch {
                        scan.failed = true;
                        return;
                    };
                    calls[0] = scan.allocator.dupe(u8, name) catch {
                        scan.failed = true;
                        return;
                    };
                    preview.toolCalls = calls;
                }
            }
            if (scan.roles != null) {
                preview.id = scan.allocator.print("{d}", .{id}) catch {
                    scan.failed = true;
                    return;
                };
                const raw = if (row.role == .custom)
                    @import("../../core/values.zig").field(obj.get("payload") orelse .null, "message")
                else
                    obj.get("item") orelse std.json.Value{ .object = obj };
                const bytes = std.json.Stringify.valueAlloc(scan.allocator, raw, .{}) catch {
                    scan.failed = true;
                    return;
                };
                preview.raw = std.json.parseFromSliceLeaky(std.json.Value, scan.allocator, bytes, .{}) catch {
                    scan.failed = true;
                    return;
                };
            }
            scan.remaining -= 1;
        }
        if (scan.output) |out| {
            if (scan.seen <= scan.start) return;
            var formatted_call: ?[]u8 = null;
            defer if (formatted_call) |text| scan.allocator.free(text);
            if (std.mem.eql(u8, row.kind, "function_call")) {
                if (field(obj.get("item").?.object, "name")) |name| {
                    formatted_call = std.fmt.allocPrint(scan.allocator, "{s}({s})", .{ name, row.text }) catch {
                        scan.failed = true;
                        return;
                    };
                    row.text = formatted_call.?;
                }
            }
            out.write(row) catch {
                scan.failed = true;
            };
            scan.remaining -= 1;
        }
    }
};

pub const Preview = struct {
    index: usize,
    role: []const u8,
    id: ?[]const u8 = null,
    raw: ?std.json.Value = null,
    timestamp: ?i64,
    text: []const u8,
    truncated: bool,
    customType: ?[]const u8,
    toolCalls: ?[]const []const u8 = null,
};

pub const Observation = struct { total: usize, messages: []const Preview };
pub const Window = struct {
    limit: usize = 0,
    width: usize = 0,
    start: ?i64 = null,
    roles: ?[]const []const u8 = null,
};

pub const prefix = @import("../../core/text.zig").prefix;

/// Same branch and message numbering as read(), without materializing a
/// whole tool result for a bounded preview. Caller holds the live log lock.
pub fn observe(a: std.mem.Allocator, j: *journal.Journal, window: Window) !Observation {
    var set = try j.pathSet(a);
    defer set.deinit(a);
    var scan: Scan = .{ .allocator = j.allocator, .role = null, .start = 0, .remaining = 1, .roles = window.roles };
    try j.forEachIn(&set, &scan, Scan.each);
    if (scan.failed) return error.OutOfMemory;
    const total: usize = @intCast(scan.seen);
    const start = window.start orelse -@as(i64, @intCast(window.limit));
    const at: usize = @intCast(if (start < 0) @max(0, scan.seen + start) else @min(start, scan.seen));
    const rows = try a.alloc(Preview, @min(total - at, window.limit));
    if (rows.len != 0) {
        scan = .{ .allocator = a, .role = null, .start = @intCast(at), .remaining = @intCast(rows.len), .previews = rows, .width = window.width, .roles = window.roles };
        try j.forEachIn(&set, &scan, Scan.each);
        if (scan.failed) return error.OutOfMemory;
        if (scan.remaining != 0) return error.TranscriptChanged;
    }
    return .{ .total = total, .messages = rows };
}

/// Caller holds the session file mutex across both scans for a negative start.
pub fn read(j: *journal.Journal, role: ?[]const u8, start: i64, limit: i64) ![]u8 {
    const filter = if (role) |r| std.meta.stringToEnum(Role, r) orelse return error.InvalidRole else null;
    if (limit < 0) return error.InvalidLimit;
    if (limit == 0) return j.allocator.dupe(u8, "[]");
    const a = j.allocator;
    var set = try j.pathSet(a);
    defer set.deinit(a);
    var scan = Scan{ .allocator = a, .role = filter, .start = start, .remaining = limit };
    if (start < 0) {
        try j.forEachIn(&set, &scan, Scan.each);
        scan.start = @max(0, scan.seen + start);
        scan.seen = 0;
    }
    var buffer: std.Io.Writer.Allocating = .init(a);
    defer buffer.deinit();
    var out: std.json.Stringify = .{ .writer = &buffer.writer, .options = .{ .emit_null_optional_fields = false } };
    try out.beginArray();
    scan.output = &out;
    try j.forEachIn(&set, &scan, Scan.each);
    if (scan.failed) return error.OutOfMemory;
    try out.endArray();
    return buffer.toOwnedSlice();
}

const SearchRow = struct {
    entry_id: u64,
    role: Role,
    kind: []const u8,
    snippet: []const u8,
    call_id: ?[]const u8 = null,
};

fn utf8FloorPos(s: []const u8, pos: usize) usize {
    if (pos >= s.len) return s.len;
    var n = pos;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return n;
}

fn utf8CeilPos(s: []const u8, pos: usize) usize {
    var n = @min(pos, s.len);
    while (n < s.len and (s[n] & 0xC0) == 0x80) n += 1;
    return n;
}

fn formatSnippet(a: std.mem.Allocator, text: []const u8, match_pos: usize) ![]u8 {
    const window: usize = 400;
    if (text.len <= window) return a.dupe(u8, text);
    const half = window / 2;
    const raw_start = match_pos -| half;
    const raw_end = @min(text.len, raw_start + window);
    const start = utf8CeilPos(text, raw_start);
    const end = utf8FloorPos(text, raw_end);
    const slice = if (start < end) text[start..end] else "";
    return std.fmt.allocPrint(a, "{s}{s}{s}", .{
        if (start > 0) "…" else "",
        slice,
        if (end < text.len) "…" else "",
    });
}

const SearchScan = struct {
    allocator: std.mem.Allocator,
    tokens: []const []const u8,
    role: ?Role,
    remaining: i64,
    output: *std.json.Stringify,
    failed: bool = false,

    fn each(scan: *SearchScan, id: u64, kind: journal.Kind, obj: std.json.ObjectMap) void {
        if (scan.failed or scan.remaining <= 0) return;
        var buf: std.Io.Writer.Allocating = .init(scan.allocator);
        defer buf.deinit();
        const row = (message(id, kind, obj, &buf) catch {
            scan.failed = true;
            return;
        }) orelse return;
        if (scan.role != null and scan.role.? != row.role) return;
        var formatted_call: ?[]u8 = null;
        defer if (formatted_call) |text| scan.allocator.free(text);
        var text = row.text;
        if (std.mem.eql(u8, row.kind, "function_call")) {
            if (field(obj.get("item").?.object, "name")) |name| {
                formatted_call = std.fmt.allocPrint(scan.allocator, "{s}({s})", .{ name, row.text }) catch {
                    scan.failed = true;
                    return;
                };
                text = formatted_call.?;
            }
        }
        var first_match: ?usize = null;
        for (scan.tokens) |tok| {
            const pos = std.ascii.findIgnoreCase(text, tok) orelse return;
            if (first_match == null or pos < first_match.?) first_match = pos;
        }
        const snippet = formatSnippet(scan.allocator, text, first_match orelse 0) catch {
            scan.failed = true;
            return;
        };
        defer scan.allocator.free(snippet);
        scan.output.write(SearchRow{
            .entry_id = row.entry_id,
            .role = row.role,
            .kind = row.kind,
            .snippet = snippet,
            .call_id = row.call_id,
        }) catch {
            scan.failed = true;
            return;
        };
        scan.remaining -= 1;
    }
};

/// Searches active-branch entries (including pre-compaction history) for all
/// whitespace-separated query tokens (case-insensitive).
pub fn search(j: *journal.Journal, query: []const u8, role: ?[]const u8, limit: i64) ![]u8 {
    const filter = if (role) |r| std.meta.stringToEnum(Role, r) orelse return error.InvalidRole else null;
    if (limit < 0) return error.InvalidLimit;
    const capped = @min(limit, 50);
    if (capped == 0) return j.allocator.dupe(u8, "[]");
    const a = j.allocator;

    var tokens: std.ArrayList([]const u8) = .empty;
    defer tokens.deinit(a);
    var it = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (it.next()) |tok| try tokens.append(a, tok);
    if (tokens.items.len == 0) return a.dupe(u8, "[]");

    var set = try j.pathSet(a);
    defer set.deinit(a);
    var buffer: std.Io.Writer.Allocating = .init(a);
    defer buffer.deinit();
    var out: std.json.Stringify = .{ .writer = &buffer.writer, .options = .{ .emit_null_optional_fields = false } };
    try out.beginArray();
    var scan = SearchScan{
        .allocator = a,
        .tokens = tokens.items,
        .role = filter,
        .remaining = capped,
        .output = &out,
    };
    try j.forEachIn(&set, &scan, SearchScan.each);
    if (scan.failed) return error.OutOfMemory;
    try out.endArray();
    return buffer.toOwnedSlice();
}

test "read pages active branch messages after filtering and across compaction" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "session.jsonl" });
    defer a.free(path);
    var j = try journal.Journal.init(a, io, path);
    defer j.deinit();
    const lines = [_][]const u8{
        \\{"type":"session","id":"test","workspace":"/tmp"}
        ,
        \\{"type":"item","id":1,"item":{"role":"user","content":"hello"}}
        ,
        \\{"type":"item","id":2,"parent_id":1,"item":{"type":"function_call","call_id":"c","name":"python_repl","arguments":"{}"}}
        ,
        \\{"type":"item","id":3,"parent_id":2,"item":{"type":"function_call_output","call_id":"c","output":"result"}}
        ,
        \\{"type":"compaction","id":4,"parent_id":3,"summary":"summary"}
        ,
        \\{"type":"item","id":5,"parent_id":4,"item":{"role":"assistant","content":"off branch"}}
        ,
        \\{"type":"undo","id":6,"parent_id":4,"target":4,"from_leaf":5,"notice":"rewound"}
        ,
        \\{"type":"redo","id":7,"parent_id":6,"undo":6,"notice":"restored"}
        ,
    };
    for (lines) |line| try j.appendLine(line);
    var loaded = try j.load();
    defer loaded.meta.deinit(a);
    defer loaded.header.deinit(a);
    const all = try read(&j, null, std.math.minInt(i64), 10);
    defer a.free(all);
    try std.testing.expectEqualStrings(
        \\[{"entry_id":1,"role":"user","kind":"message","text":"hello"},{"entry_id":2,"role":"assistant","kind":"function_call","text":"python_repl({})","call_id":"c"},{"entry_id":3,"role":"tool","kind":"function_call_output","text":"result","call_id":"c"},{"entry_id":4,"role":"developer","kind":"compaction","text":"summary"},{"entry_id":6,"role":"developer","kind":"notice","text":"rewound"},{"entry_id":7,"role":"developer","kind":"notice","text":"restored"}]
    , all);
    const page = try read(&j, "assistant", -1, 1);
    defer a.free(page);
    try std.testing.expectEqualStrings(
        \\[{"entry_id":2,"role":"assistant","kind":"function_call","text":"python_repl({})","call_id":"c"}]
    , page);
    const past_end = try read(&j, "tool", 1, 10);
    defer a.free(past_end);
    try std.testing.expectEqualStrings("[]", past_end);
    const empty = try read(&j, null, 0, 0);
    defer a.free(empty);
    try std.testing.expectEqualStrings("[]", empty);
    try std.testing.expectError(error.InvalidRole, read(&j, "other", 0, 0));
    try std.testing.expectError(error.InvalidLimit, read(&j, null, 0, -1));

    const found_pre = try search(&j, "HELLO", "user", 10);
    defer a.free(found_pre);
    try std.testing.expect(std.mem.indexOf(u8, found_pre, "\"entry_id\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, found_pre, "\"snippet\":\"hello\"") != null);

    // Off-branch entries undone before redo must not match.
    const off_branch = try search(&j, "off branch", null, 10);
    defer a.free(off_branch);
    try std.testing.expectEqualStrings("[]", off_branch);

    const empty_query = try search(&j, "   ", null, 10);
    defer a.free(empty_query);
    try std.testing.expectEqualStrings("[]", empty_query);
}

test "history snippet can end at the last byte of a long message" {
    var text: [403]u8 = undefined;
    @memset(text[0..400], 'a');
    @memcpy(text[400..], "猫");
    const snippet = try formatSnippet(std.testing.allocator, &text, 400);
    defer std.testing.allocator.free(snippet);
    try std.testing.expect(std.mem.endsWith(u8, snippet, "猫"));
}

test "multimodal messages retain captions and image placeholders without image data" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "session.jsonl" });
    defer a.free(path);
    var j = try journal.Journal.init(a, io, path);
    defer j.deinit();
    try j.appendLine(
        \\{"type":"session","id":"test","workspace":"/tmp"}
    );
    try j.appendLine(
        \\{"type":"item","id":1,"item":{"role":"user","content":[{"type":"input_text","text":"caption"},{"type":"input_image","image_url":"data:image/png;base64,AAAA"}]}}
    );
    var loaded = try j.load();
    defer loaded.meta.deinit(a);
    defer loaded.header.deinit(a);
    const page = try read(&j, "user", -1, 1);
    defer a.free(page);
    const hits = try search(&j, "caption", "user", 5);
    defer a.free(hits);
    for ([_][]const u8{ page, hits }) |result| {
        try std.testing.expect(std.mem.indexOf(u8, result, "caption\\n[image]") != null);
        try std.testing.expect(std.mem.indexOf(u8, result, "base64") == null);
    }
}
