const std = @import("std");
const Entry = @import("state/state_timeline.zig").Entry;
const python = @import("code_highlight.zig");
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

const Call = struct { name: []const u8, text: []const u8 };
const Calls = struct {
    code: []const u8,
    pos: usize = 0,
    fn next(it: *Calls) ?Call {
        const s = it.code;
        while (it.pos < s.len) {
            const start = it.pos;
            const t = python.token(.python, s, start);
            it.pos = t.end;
            if (t.kind != .text or !std.ascii.isAlphabetic(s[start])) continue;
            const root = s[start..it.pos];
            const known = inline for (.{ "fs", "edit", "search", "sh", "rlm", "harness", "skills", "mcp" }) |name| {
                if (eq(u8, name, root)) break true;
            } else false;
            if (!known) continue;
            var end = it.pos;
            while (end < s.len and s[end] == '.') {
                end += 1;
                const before = end;
                while (end < s.len and (std.ascii.isAlphanumeric(s[end]) or s[end] == '_')) end += 1;
                if (end == before) break;
            }
            const name = s[start..end];
            if (end == it.pos) continue;
            while (end < s.len and (s[end] == ' ' or s[end] == '\t')) end += 1;
            if (end >= s.len or s[end] != '(') continue;
            it.pos = end + 1;
            const suffix = s[it.pos..];
            const n = std.mem.findAny(u8, suffix, ")\r\n") orelse suffix.len;
            return .{ .name = name, .text = s[start .. it.pos + n + @intFromBool(n < suffix.len and suffix[n] == ')')] };
        }
        return null;
    }
};
fn shortened(a: Allocator, s: []const u8, limit: usize) ![]const u8 {
    var count: usize = 0;
    var cut: usize = 0;
    for (s, 0..) |byte, i| {
        if (byte & 0xc0 == 0x80) continue;
        if (count == limit - 1) cut = i;
        count += 1;
        if (count > limit) return a.print("{s}…", .{s[0..cut]});
    }
    return s;
}
pub const StepParts = struct { tool: []const u8, arg: []const u8 };

fn firstArgument(a: Allocator, text: []const u8) ![]const u8 {
    const open = std.mem.indexOfScalar(u8, text, '(') orelse return shortened(a, text, 56);
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse text.len;
    if (close <= open + 1) return "";
    const inner = text[open + 1 .. close];
    var quote: u8 = 0;
    var depth: usize = 0;
    var cut = inner.len;
    for (inner, 0..) |c, i| {
        if (quote != 0) {
            if (c == quote and (i == 0 or inner[i - 1] != '\\')) quote = 0;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            continue;
        }
        if (c == '(' or c == '[' or c == '{') {
            depth += 1;
            continue;
        }
        if (c == ')' or c == ']' or c == '}') {
            if (depth > 0) depth -= 1;
            continue;
        }
        if (c == ',' and depth == 0) {
            cut = i;
            break;
        }
    }
    var arg = std.mem.trim(u8, inner[0..cut], " \t\r\n");
    if (arg.len >= 2 and ((arg[0] == '\'' and arg[arg.len - 1] == '\'') or (arg[0] == '"' and arg[arg.len - 1] == '"'))) arg = arg[1 .. arg.len - 1];
    return shortened(a, arg, 56);
}

pub fn stepParts(a: Allocator, code: []const u8) !StepParts {
    var calls: Calls = .{ .code = code };
    const first = calls.next() orelse return .{ .tool = "python_repl", .arg = try step(a, code) };
    if (calls.next() != null) return .{ .tool = "python_repl", .arg = try step(a, code) };
    if (eq(u8, first.name, "edit.replace") or eq(u8, first.name, "edit.create") or eq(u8, first.name, "fs.write")) {
        return .{ .tool = "edit", .arg = try firstArgument(a, first.text) };
    }
    if (std.mem.startsWith(u8, first.name, "sh.") or std.mem.startsWith(u8, first.name, "fs.") or std.mem.startsWith(u8, first.name, "search.") or std.mem.startsWith(u8, first.name, "rlm.")) {
        return .{ .tool = first.name, .arg = try firstArgument(a, first.text) };
    }
    return .{ .tool = "python_repl", .arg = try step(a, code) };
}

pub fn step(a: Allocator, code: []const u8) ![]const u8 {
    var calls: Calls = .{ .code = code };
    if (calls.next()) |first| {
        const part = try shortened(a, first.text, 48);
        if (calls.next()) |second| return shortened(a, try a.print("{s}, {s}", .{ part, try shortened(a, second.text, 48) }), 72);
        return part;
    }
    var lines = std.mem.tokenizeAny(u8, code, "\r\n");
    while (lines.next()) |line| {
        const s = std.mem.trim(u8, line, &std.ascii.whitespace);
        if (s.len > 0 and s[0] != '#') return shortened(a, s, 68);
    }
    return "python_repl";
}
const Operation = enum { read, search, edit, shell, spawn };
const operations = std.StaticStringMap(Operation).initComptime(.{
    .{ "fs.read", .read }, .{ "fs.list", .read }, .{ "search.glob", .search }, .{ "search.grep", .search }, .{ "search.rg", .search }, .{ "edit.replace", .edit }, .{ "edit.create", .edit }, .{ "fs.write", .edit }, .{ "sh.run", .shell }, .{ "sh.bg", .shell }, .{ "rlm.spawn", .spawn }, .{ "rlm.gather", .spawn },
});
pub fn group(a: Allocator, entries: []const Entry, thought: bool) ![]const u8 {
    var counts: [5]usize = @splat(0);
    var children: i64 = 0;
    var complete = true;
    for (entries) |e| {
        if (e.spawned_subagents) |n| children += n;
        complete = complete and e.ok != null and e.spawned_subagents != null;
        var calls: Calls = .{ .code = e.code };
        while (calls.next()) |call| if (operations.get(call.name)) |op| {
            counts[@backingInt(op)] += 1;
        };
    }
    var parts: std.ArrayList([]const u8) = .empty;
    if (thought) try parts.append(a, "thought");
    inline for (.{ "read", "searched", "edited", "ran" }, .{ "file", "time", "file", "command" }, 0..) |verb, noun, i| {
        if (counts[i] > 0) try parts.append(a, try a.print("{s} {d} {s}{s}", .{ verb, counts[i], noun, if (counts[i] == 1) "" else "s" }));
    }
    if (counts[@backingInt(Operation.spawn)] > 0 or children > 0) try parts.append(a, if (complete) try a.print("spawned {d} subagent{s}", .{ children, if (children == 1) "" else "s" }) else "RLM activity");
    if (parts.items.len == @intFromBool(thought)) try parts.append(a, try a.print("ran {d} python step{s}", .{ entries.len, if (entries.len == 1) "" else "s" }));
    const joined = try std.mem.join(a, ", ", parts.items);
    joined[0] = std.ascii.toUpper(joined[0]);
    return joined;
}
test "Python summaries count completed children and exclude examples in strings and comments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Read 1 file, searched 1 time, spawned 0 subagents", try group(a, &.{.{ .kind = .ptc, .code = "if False: rlm.gather([])\nfs.read('search.glob(x)')\nsearch.rg('dir') # sh.run('x')", .ok = true, .spawned_subagents = 0 }}, false));
    try std.testing.expectEqualStrings("Thought, RLM activity", try group(a, &.{.{ .kind = .ptc, .code = "await rlm.spawn(task)" }}, true));
    try std.testing.expectEqualStrings("fs.list('目录'), sh.run('pwd')", try step(a, "print(fs.list('目录'))\nsh.run('pwd')"));
    const read = try stepParts(a, "fs.read('one')\nprint('first')");
    try std.testing.expectEqualStrings("fs.read", read.tool);
    try std.testing.expectEqualStrings("one", read.arg);
    const edit = try stepParts(a, "edit.replace('zig/daemon/supervisor.zig', old, new)");
    try std.testing.expectEqualStrings("edit", edit.tool);
    try std.testing.expectEqualStrings("zig/daemon/supervisor.zig", edit.arg);
    const sh = try stepParts(a, "sh.run('bun test daemon/supervisor')");
    try std.testing.expectEqualStrings("sh.run", sh.tool);
    try std.testing.expectEqualStrings("bun test daemon/supervisor", sh.arg);
    const pure = try stepParts(a, "print('hello')\nprint('world')");
    try std.testing.expectEqualStrings("python_repl", pure.tool);
    try std.testing.expectEqualStrings("print('hello')", pure.arg);
}
