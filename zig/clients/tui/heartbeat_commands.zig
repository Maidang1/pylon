//! Keep the schedule boundary separate from the instruction. In particular a
//! time at the start of an instruction must survive an explicit -- separator.
const std = @import("std");
const heartbeat = @import("../shared/heartbeat.zig");
const parser = @import("../cli/tasks_parser.zig");
const trim = @import("../../core/text.zig").trim;
const S = []const u8;
const words = parser.words;
const same = std.ascii.eqlIgnoreCase;
const Parts = struct { expression: S, prompt: S };

pub const usage = "Use /cron [add] <every 5m | in 1h | at ISO | @daily | five UTC fields> [--] <prompt> or /cron list|pause ID|resume ID|cancel ID.";

fn split(input: S) !Parts {
    const lead = words(input);
    const raw = if (same(lead.first, "add")) lead.rest else input;
    if (raw.len == 0) return error.TaskUsage;
    if (raw[0] == '"' or raw[0] == '\'') {
        const pair = heartbeat.quoted(raw) orelse return error.TaskUsage;
        const body = words(pair.rest);
        return .{ .expression = pair.value, .prompt = if (same(body.first, "--")) body.rest else pair.rest };
    }
    var rest = raw;
    while (rest.len != 0) {
        const item = words(rest);
        if (same(item.first, "--")) return .{ .expression = trim(raw[0 .. raw.len - rest.len]), .prompt = item.rest };
        rest = item.rest;
    }
    const head = words(raw);
    rest = head.rest;
    if (same(head.first, "in") or same(head.first, "every") or same(head.first, "each")) {
        const n = words(rest);
        rest = n.rest;
        if (n.first.len == 0) return error.TaskUsage;
        if (std.ascii.isDigit(n.first[n.first.len - 1])) rest = words(rest).rest;
    } else if (same(head.first, "at")) {
        rest = words(rest).rest;
    } else if (head.first[0] != '@') {
        if (!same(head.first, "cron")) rest = raw;
        for (0..5) |_| rest = words(rest).rest;
    }
    return .{ .expression = trim(raw[0 .. raw.len - rest.len]), .prompt = rest };
}

pub fn parseCron(a: std.mem.Allocator, input: S) !Parts {
    const pair = try split(input);
    if (pair.prompt.len == 0) return error.TaskUsage;
    const head = words(pair.expression);
    const once = same(head.first, "in");
    if (once or same(head.first, "every") or same(head.first, "each")) {
        if (head.rest.len == 0 or std.ascii.isDigit(head.rest[head.rest.len - 1])) return error.TaskUsage;
    }
    var expression = try parser.scheduleExpression(a, pair.expression);
    if (once and std.mem.endsWith(u8, expression, "s")) return error.TaskUsage;
    if (same(head.first, "at")) {
        const t = std.mem.findScalar(u8, head.rest, 'T') orelse return error.TaskUsage;
        if (std.mem.indexOfAny(u8, head.rest[t + 1 ..], "+-Zz") == null)
            expression = try a.print("{s}Z", .{expression});
    }
    return .{ .expression = expression, .prompt = pair.prompt };
}
