//! Evidence-only problem classification for branch-local trace steps.
const std = @import("std");
const j = @import("trace_values.zig");
const Value = j.Value;
const Allocator = j.Allocator;

fn flag(a: Allocator, problems: *Value, rule: []const u8, severity: []const u8, step: Value, title: []const u8, detail: ?[]const u8) !void {
    var problem = try j.object(a, .{ .rule = j.s(rule), .severity = j.s(severity), .stepId = j.get(step, "id"), .title = j.s(title) });
    if (detail) |text| try problem.object.put(a, "detail", j.s(text));
    try problems.array.append(problem);
}
fn pathChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '.' or ch == '@' or ch == '+' or ch == '-';
}
fn errorSignature(a: Allocator, text: ?[]const u8) !?[]const u8 {
    const trimmed = j.trim(text orelse return null);
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    var last: ?[]const u8 = null;
    while (lines.next()) |line| if (line.len > 0) {
        last = line;
    };
    const line = last orelse return null;
    var result: std.Io.Writer.Allocating = .init(a);
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == '/' and i + 1 < line.len and pathChar(line[i + 1])) {
            while (i + 1 < line.len and line[i] == '/' and pathChar(line[i + 1])) {
                i += 1;
                while (i < line.len and pathChar(line[i])) i += 1;
            }
            try result.writer.writeAll("<path>");
        } else if (std.ascii.isDigit(line[i])) {
            while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
            try result.writer.writeByte('N');
        } else {
            try result.writer.writeByte(line[i]);
            i += 1;
        }
    }
    return try j.prefix(a, result.written(), 200);
}
fn stepFailure(a: Allocator, step: Value) !?[]const u8 {
    if (j.is(step, "kind", "skipped")) return null;
    if (j.is(step, "status", "failed") or j.is(step, "status", "timeout")) {
        var text: ?[]const u8 = null;
        for (j.items(j.get(step, "fields"))) |field| if (j.is(field, "label", "Error") or j.is(field, "label", "Stderr")) {
            text = j.str(field, "text");
            break;
        };
        return (try errorSignature(a, text)) orelse j.str(step, "status");
    }
    for (j.items(j.get(step, "hostCalls"))) |call| if (j.hostCallFailed(call)) {
        const err = j.get(call, "error");
        const signature = (try errorSignature(a, if (err == .string) err.string else null)) orelse
            if (j.yes(j.get(call, "timedOut"))) "timeout" else try std.fmt.allocPrint(a, "exit {s}", .{if (j.get(call, "exitCode") == .null) "undefined" else try j.string(a, j.get(call, "exitCode"))});
        return try std.fmt.allocPrint(a, "{s}: {s}", .{ j.str(call, "tool"), signature });
    };
    return null;
}
fn normalizedCode(a: Allocator, step: Value) !?[]const u8 {
    const text = j.trim(j.fieldText(step, "Code") orelse return null);
    var output: std.Io.Writer.Allocating = .init(a);
    var whitespace = false;
    var i: usize = 0;
    while (i < text.len) {
        const len = try std.unicode.utf8ByteSequenceLength(text[i]);
        const cp = try std.unicode.utf8Decode(text[i..][0..len]);
        if (j.whitespace(cp)) {
            if (!whitespace) try output.writer.writeByte(' ');
            whitespace = true;
        } else {
            try output.writer.writeAll(text[i..][0..len]);
            whitespace = false;
        }
        i += len;
    }
    return output.written();
}
fn firstField(step: Value) []const u8 {
    const fields = j.items(j.get(step, "fields"));
    return if (fields.len > 0) j.str(fields[0], "text") else "";
}
fn toolStep(step: Value) bool {
    return j.is(step, "kind", "python") or j.is(step, "kind", "mcp") or j.is(step, "kind", "skipped");
}
fn severityOrder(problem: Value) u8 {
    return if (j.is(problem, "severity", "high")) 0 else if (j.is(problem, "severity", "medium")) 1 else 2;
}
fn problemOrder(_: void, left: Value, right: Value) bool {
    const l = severityOrder(left);
    const r = severityOrder(right);
    return if (l != r) l < r else j.int(j.get(left, "stepId")) < j.int(j.get(right, "stepId"));
}

pub fn findProblems(a: Allocator, steps: []const Value) !Value {
    var problems = j.array(a);
    // Preserve first-seen turn order, including turns whose IDs are out of append order.
    var turns: std.ArrayList(i64) = .empty;
    var turn_steps: std.AutoHashMap(i64, std.ArrayList(Value)) = .init(a);
    for (steps) |step| {
        const turn = j.get(step, "turn");
        if (turn == .null) continue;
        const slot = try turn_steps.getOrPut(j.int(turn));
        if (!slot.found_existing) {
            try turns.append(a, j.int(turn));
            slot.value_ptr.* = .empty;
        }
        try slot.value_ptr.append(a, step);
    }
    for (steps) |step| {
        if (j.is(step, "kind", "turn")) {
            for (j.items(j.get(step, "outcomes"))) |result| {
                if (j.is(result, "outcome", "failed")) try flag(a, &problems, "turn_failed", "high", step, "Turn ended in failure", null);
                if (j.yes(j.get(result, "budgetExhausted"))) try flag(a, &problems, "budget_exhausted", "medium", step, "Goal token budget ran out", null);
                if (j.is(result, "goalSignal", "blocked")) try flag(a, &problems, "goal_blocked", "medium", step, "Agent reported the goal as blocked", null);
            }
        }
        if (j.is(step, "kind", "error")) try flag(a, &problems, "error", "high", step, "Error", j.str(step, "title"));
        if (j.is(step, "kind", "undo")) try flag(a, &problems, "rewound", "medium", step, "User rewound the conversation", "The rewound turns are on the reverted branch.");
        if (j.is(step, "kind", "notice") and std.mem.startsWith(u8, j.str(step, "title"), "Interrupted by user")) try flag(a, &problems, "interrupted", "medium", step, "User interrupted the turn", null);
        if (j.is(step, "kind", "notice") and std.mem.startsWith(u8, j.str(step, "title"), "Auto mode blocked")) try flag(a, &problems, "reviewer_blocked", "medium", step, "Auto-mode reviewer blocked an action", j.str(step, "title"));
        if (j.is(step, "kind", "skipped") and !j.same(firstField(step), "Interrupted")) try flag(a, &problems, "not_executed", if (j.same(firstField(step), "Rejected")) "medium" else "high", step, j.str(step, "title"), j.fieldText(step, "Detail"));
        if (j.is(step, "kind", "python")) {
            for (j.items(j.get(step, "fields"))) |field| if (j.is(field, "label", "Error") and std.mem.find(u8, j.str(field, "text"), "Python kernel unavailable") != null) {
                try flag(a, &problems, "kernel_crash", "high", step, "Python kernel crashed during the cell", null);
                break;
            };
            if (j.is(step, "status", "ok")) {
                var failed: usize = 0;
                var detail: std.Io.Writer.Allocating = .init(a);
                for (j.items(j.get(step, "hostCalls"))) |call| if (j.hostCallFailed(call)) {
                    if (failed > 0) try detail.writer.writeByte('\n');
                    try detail.writer.writeAll(j.trim(try std.fmt.allocPrint(a, "{s} {s}", .{ j.str(call, "tool"), j.str(call, "summary") })));
                    failed += 1;
                };
                if (failed > 0) try flag(a, &problems, "hidden_failure", "high", step, try std.fmt.allocPrint(a, "Cell finished OK but {d} SDK call{s} failed", .{ failed, if (failed == 1) "" else "s" }), detail.written());
            }
        }
    }
    for (turns.items) |turn| {
        const list = turn_steps.get(turn).?.items;
        var signatures: std.StringHashMap(usize) = .init(a);
        var failed_code: std.StringHashMap(void) = .init(a);
        var agent_acted = false;
        for (list, 0..) |step, index| {
            if (j.is(step, "kind", "user") and agent_acted) try flag(a, &problems, "steered", "medium", step, "User corrected the agent mid-turn", j.str(step, "title"));
            if (j.agentAction(step)) agent_acted = true;
            const failure = try stepFailure(a, step);
            const code = if (j.is(step, "kind", "python") and !j.yes(j.get(step, "userInitiated"))) try normalizedCode(a, step) else null;
            if (code) |text| if (text.len > 0 and failed_code.contains(text)) {
                try flag(a, &problems, "same_retry", "medium", step, "Retried identical code after it failed", null);
            };
            if (failure) |signature| {
                if (signature.len > 0) {
                    if (code) |text| if (text.len > 0) {
                        try failed_code.put(text, {});
                    };
                    const seen = (signatures.get(signature) orelse 0) + 1;
                    try signatures.put(signature, seen);
                    if (seen == 3) try flag(a, &problems, "repeated_failure", "medium", step, "Same failure three times in one turn", signature);
                }
            }
            if (j.yes(j.get(step, "truncated"))) {
                const read = j.is(step, "kind", "python") and outer: for (list[index + 1 ..]) |later| {
                    if (!j.is(later, "kind", "python")) continue;
                    for (j.items(j.get(later, "fields"))) |field| if (j.is(field, "label", "Code") and std.mem.find(u8, j.str(field, "text"), "_last_overflow_output") != null) break :outer true;
                    if (j.yes(j.get(later, "truncated"))) break :outer false;
                } else false;
                if (!read) try flag(a, &problems, "truncated_unread", "low", step, "Output was truncated and the rest was never read", null);
            }
            if ((failure != null and failure.?.len > 0) or (j.is(step, "kind", "skipped") and !j.same(firstField(step), "Interrupted"))) {
                const rest = list[index + 1 ..];
                for (rest, 0..) |next, next_index| {
                    if (!j.agentAction(next) or j.is(next, "kind", "reasoning")) continue;
                    if (j.is(next, "kind", "assistant")) {
                        const more_tools = for (rest[next_index + 1 ..]) |later| {
                            if (toolStep(later)) break true;
                        } else false;
                        if (!more_tools) try flag(a, &problems, "ended_after_failure", "high", next, "Agent answered right after a failed action", failure orelse j.str(step, "title"));
                    }
                    break;
                }
            }
        }
    }
    // Stable ordering matters when several rules flag the same step.
    std.sort.insertion(Value, problems.array.items, {}, problemOrder);
    return problems;
}
