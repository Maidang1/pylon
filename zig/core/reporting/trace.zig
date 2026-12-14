//! This is the only trace schema sent to a collector. Never serialize a
//! journal row, tool result, provider response or open-ended string here.
const std = @import("std");
const Value = std.json.Value;
const A = std.mem.Allocator;
const eq = std.mem.eql;

pub const Outcome = enum { completed, failed, interrupted };
pub const Step = struct {
    kind: enum { user, assistant, usage, python, shell, failure, outcome, compaction },
    duration_ms: ?u64 = null,
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    ok: ?bool = null,
    outcome: ?Outcome = null,
    model_steps: ?u64 = null,
};
pub const Trace = struct {
    schema: u8 = 1,
    kind: enum { trace } = .trace,
    scope: enum { branch, turn },
    steps: []const Step,
};
pub const Range = struct { before: ?u64, end: u64 };

fn get(row: Value, field: []const u8) Value {
    return if (row == .object) row.object.get(field) orelse .null else .null;
}
fn str(row: Value, field: []const u8) []const u8 {
    const value = get(row, field);
    return if (value == .string) value.string else "";
}
fn number(row: Value, field: []const u8) ?u64 {
    const value = get(row, field);
    return if (value == .integer and value.integer >= 0) @intCast(value.integer) else null;
}

fn classify(row: Value) ?Step {
    if (eq(u8, str(row, "type"), "compaction")) return .{ .kind = .compaction };
    // llm.usage is live only. The journal has a separate usage row per call.
    if (eq(u8, str(row, "type"), "usage")) return .{
        .kind = .usage,
        .input_tokens = number(row, "input_tokens"),
        .output_tokens = number(row, "output_tokens"),
    };
    if (!eq(u8, str(row, "type"), "event")) return null;
    const tag = str(row, "event");
    const p = get(row, "payload");
    if (eq(u8, tag, "user.message")) return .{ .kind = .user };
    if (eq(u8, tag, "llm.text_done")) return .{ .kind = .assistant };
    if (eq(u8, tag, "error")) return .{ .kind = .failure };
    if (eq(u8, tag, "turn.outcome")) return .{
        .kind = .outcome,
        .duration_ms = number(p, "duration_ms"),
        .model_steps = number(p, "model_steps"),
        .outcome = std.meta.stringToEnum(Outcome, str(p, "outcome")),
    };
    const python = eq(u8, tag, "ptc.exec_end");
    if (python or eq(u8, tag, "shell.exec_end")) {
        const ok = get(p, "ok");
        return .{
            .kind = if (python) .python else .shell,
            .duration_ms = number(p, "duration_ms"),
            .ok = if (ok == .bool) ok.bool else null,
        };
    }
    return null;
}

/// Journals are append-only, so the parent always precedes its child. Never
/// fall back to the whole branch if the captured turn boundary was lost.
pub fn project(a: A, entries: []const Value, range: ?Range) !Trace {
    if (entries.len == 0) return error.NoTrace;
    const before = if (range) |r| r.before else null;
    var cursor: ?u64 = if (range) |r| r.end else number(entries[entries.len - 1], "id");
    var steps: std.ArrayList(Step) = .empty;
    var model = false;
    var i = entries.len;
    while (i > 0 and cursor != before) {
        i -= 1;
        const entry = entries[i];
        if (cursor == null or number(entry, "id") != cursor) continue;
        cursor = number(entry, "parent_id");
        const step = classify(entry) orelse continue;
        if (step.kind == .usage or step.kind == .assistant or step.kind == .outcome) model = true;
        try steps.append(a, step);
    }
    if (cursor != before) return error.IncompleteAncestry;
    if (!model) return error.NoTrace;
    std.mem.reverse(Step, steps.items);
    return .{ .scope = if (range == null) .branch else .turn, .steps = steps.items };
}

pub fn fromJournal(a: A, journal: []const u8, range: ?Range) !Trace {
    const root = try std.json.parseFromSliceLeaky(Value, a, journal, .{});
    const entries = get(root, "entries");
    if (entries != .array) return error.NoTrace;
    return project(a, entries.array.items, range);
}

test "trace sharing projects a bounded active branch with no untrusted strings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\{"entries":[{"type":"event","id":1,"parent_id":null,"event":"user.message","payload":{"text":"secret"}},
        \\{"type":"usage","id":2,"parent_id":1,"input_tokens":999},
        \\{"type":"event","id":3,"parent_id":1,"event":"ptc.exec_end","payload":{"code":"secret","stdout":"secret","ok":true}},
        \\{"type":"usage","id":4,"parent_id":3,"input_tokens":8,"model":"secret","output_tokens":"secret"},
        \\{"type":"event","id":5,"parent_id":4,"event":"turn.outcome","payload":{"outcome":"secret"}},
        \\{"type":"event","id":6,"parent_id":5,"event":"llm.text_done","payload":{"text":"secret"}}]}
    ;
    const branch = try fromJournal(a, source, null);
    try std.testing.expectEqual(5, branch.steps.len);
    const turn = try fromJournal(a, source, .{ .before = 1, .end = 5 });
    const json = try std.json.Stringify.valueAlloc(a, turn, .{ .emit_null_optional_fields = false });
    try std.testing.expectEqualStrings(
        \\{"schema":1,"kind":"trace","scope":"turn","steps":[{"kind":"python","ok":true},{"kind":"usage","input_tokens":8},{"kind":"outcome"}]}
    , json);
    try std.testing.expectError(error.IncompleteAncestry, fromJournal(a, source, .{ .before = 2, .end = 5 }));
    try std.testing.expectError(error.NoTrace, fromJournal(a, source, .{ .before = 1, .end = 3 }));
}
