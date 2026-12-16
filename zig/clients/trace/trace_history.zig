//! Reconstruct the selected journal ancestry before pairing calls or replaying
//! context. All returned data borrows from entries or the caller's arena.
const std = @import("std");
const j = @import("trace_values.zig");
const wire = @import("../../core/protocol/wire.zig");
const tools = @import("../../core/protocol/tool_events.zig");
const problems = @import("trace_problems.zig");
const Value = j.Value;
const Allocator = j.Allocator;

pub fn buildTrace(a: Allocator, entries: []const Value, requested_leaf: ?i64) !Value {
    var by_id: std.AutoHashMap(i64, Value) = .init(a);
    var parents: std.AutoHashMap(i64, void) = .init(a);
    for (entries) |entry| {
        try by_id.put(j.int(j.get(entry, "id")), entry);
        const parent = j.get(entry, "parent_id");
        if (parent != .null) try parents.put(j.int(parent), {});
    }
    const current = if (entries.len > 0) j.get(entries[entries.len - 1], "id") else .null;
    const selected = if (requested_leaf) |id| j.n(id) else current;
    var branches = j.array(a);
    var valid_leaf = requested_leaf == null;
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const id = j.get(entries[i], "id");
        if (parents.contains(j.int(id))) continue;
        try branches.array.append(try j.object(a, .{ .leaf = id, .current = j.b(current != .null and j.int(id) == j.int(current)) }));
        if (requested_leaf != null and j.int(id) == requested_leaf.?) valid_leaf = true;
    }
    if (!valid_leaf) return error.InvalidLeaf;
    var path: std.ArrayList(Value) = .empty;
    var id = selected;
    while (id != .null) {
        const entry = by_id.get(j.int(id)) orelse return error.IncompleteAncestry;
        if (path.items.len == entries.len) return error.IncompleteAncestry;
        try path.append(a, entry);
        id = j.get(entry, "parent_id");
    }
    std.mem.reverse(Value, path.items);
    const steps = try stepsOnPath(a, path.items);
    const context = try analyzeContext(a, path.items, steps.array.items);
    var trace = try j.object(a, .{ .currentLeaf = current, .selectedLeaf = selected, .branches = branches, .steps = steps, .context = context, .problems = try problems.findProblems(a, steps.array.items) });
    const spans = try @import("trace_spans.zig").project(a, path.items);
    if (spans.array.items.len > 0) try trace.object.put(a, "spans", spans);
    return trace;
}

fn fields(a: Allocator, values: anytype) !Value {
    var result = j.array(a);
    inline for (@typeInfo(@TypeOf(values)).@"struct".field_names) |field| {
        const value: Value = @field(values, field);
        if ((value == .string and value.string.len > 0) or j.number(value)) {
            try result.array.append(try j.object(a, .{ .label = j.s(field), .text = j.s(try j.string(a, value)) }));
        }
    }
    return result;
}
fn headline(a: Allocator, text: []const u8, fallback: []const u8) ![]const u8 {
    const trimmed = j.trim(text);
    const first = trimmed[0 .. std.mem.findScalar(u8, trimmed, '\n') orelse trimmed.len];
    return if (first.len > 0) j.prefix(a, first, 140) else fallback;
}
fn addStep(a: Allocator, steps: *Value, entry: Value, turn: Value, kind: []const u8, title: []const u8, data: Value) !usize {
    const index = steps.array.items.len;
    try steps.array.append(try j.object(a, .{ .id = j.get(entry, "id"), .turn = turn, .time = j.get(entry, "ts_ms"), .kind = j.s(kind), .title = j.s(title), .fields = data }));
    return index;
}
fn scalar(value: anytype) Value {
    if (@TypeOf(value) == Value) return value;
    return switch (@typeInfo(@TypeOf(value))) {
        .optional => if (value) |v| scalar(v) else .null,
        .int => j.n(@intCast(value)),
        .bool => j.b(value),
        .pointer => j.s(value),
        .@"enum" => j.s(@tagName(value)),
        else => @compileError("Unexpected trace field"),
    };
}

const ToolEvent = struct {
    tool: []const u8,
    start: bool,
    id: []const u8,
    parent: ?[]const u8 = null,
    title: []const u8,
    fields: Value,
};
fn toolEvent(a: Allocator, event: wire.EventPayload) !?ToolEvent {
    return switch (event) {
        inline .@"ptc.exec_start", .@"ptc.exec_end" => |p, tag| .{ .tool = "python", .start = tag == .@"ptc.exec_start", .id = p.id, .title = p.code, .fields = try fields(a, .{ .Code = j.s(p.code) }) },
        inline .@"shell.exec_start", .@"shell.exec_end" => |p, tag| .{ .tool = "shell", .start = tag == .@"shell.exec_start", .id = p.id, .title = p.command, .fields = try fields(a, .{ .Command = j.s(p.command), .Directory = scalar(p.cwd) }) },
        .@"mcp.call_start", .@"mcp.call_end" => |p| .{
            .tool = "mcp",
            .start = event == .@"mcp.call_start",
            .parent = p.exec_id,
            .id = p.id,
            .title = if (p.server.len > 0 and p.tool.len > 0) try a.print("{s} / {s}", .{ p.server, p.tool }) else if (p.server.len > 0) p.server else p.tool,
            .fields = try fields(a, .{ .Server = j.s(p.server), .Tool = j.s(p.tool), .@"Argument summary" = j.s(p.args_summary), .@"Requested call" = scalar(p.requested_summary) }),
        },
        else => null,
    };
}

fn finishTool(a: Allocator, step: *Value, entry: Value, p: anytype) !void {
    try step.object.put(a, "endId", j.get(entry, "id"));
    try j.optional(a, step, "durationMs", scalar(p.duration_ms));
    const shell = @TypeOf(p) == tools.ShellResult;
    const cell = @TypeOf(p) == tools.CellResult;
    if (cell and (p.spawned_subagents orelse 0) > 0) try step.object.put(a, "spawnedSubagents", scalar(p.spawned_subagents));
    const cancelled = (shell or cell) and p.cancelled;
    const truncated = (shell or cell) and p.truncated;
    const status: []const u8 = if ((shell or cell) and p.timed_out) "timeout" else if (cancelled or p.ok == false) "failed" else if (shell and p.exit_code != null) (if (p.exit_code.? == 0) "ok" else "failed") else if (p.ok == true) "ok" else "incomplete";
    try step.object.put(a, "status", j.s(status));
    const data = try fields(a, .{
        .@"Exit code" = if (shell) scalar(p.exit_code) else Value.null,
        .Stdout = if (shell or cell) scalar(p.stdout) else Value.null,
        .Stderr = if (shell or cell) scalar(p.stderr) else Value.null,
        .Value = if (cell) scalar(p.value) else Value.null,
        .@"Subprocess output" = if (cell) scalar(p.subprocess_output) else Value.null,
        .Error = scalar(p.@"error"),
        .Cancellation = if (cancelled) j.s("Cancelled") else Value.null,
        .Output = if (truncated) j.s("Recorded output was truncated.") else Value.null,
    });
    try step.object.getPtr("fields").?.array.appendSlice(data.array.items);
    if (truncated) try step.object.put(a, "truncated", j.b(true));
}
fn hostCall(a: Allocator, id: Value, p: tools.HostCall) !Value {
    var result = try j.object(a, .{ .id = id, .tool = j.s(if (p.tool.len == 0) "unknown" else p.tool), .ok = j.b(p.ok) });
    inline for (.{ .{ "summary", "summary" }, .{ "requested_summary", "requestedSummary" }, .{ "error", "error" } }) |pair| {
        if (@field(p, pair[0])) |text| if (text.len > 0) {
            try result.object.put(a, pair[1], j.s(text));
        };
    }
    try j.optional(a, &result, "durationMs", scalar(p.duration_ms));
    try j.optional(a, &result, "exitCode", scalar(p.exit_code));
    if (p.input_rewritten == true) try result.object.put(a, "inputRewritten", j.b(true));
    if (p.timed_out == true) try result.object.put(a, "timedOut", j.b(true));
    return result;
}
fn skipReason(reason: []const u8) []const u8 {
    inline for (.{ .{ "rejected", "Rejected" }, .{ "interrupted", "Interrupted" }, .{ "budget_exhausted", "Goal budget exhausted" }, .{ "invalid_arguments", "Invalid arguments" }, .{ "unknown_tool", "Unknown tool" }, .{ "error", "Execution error" } }) |pair| if (j.same(reason, pair[0])) return pair[1];
    return reason;
}
fn outcome(a: Allocator, p: @import("../../core/protocol/events.zig").Outcome) !Value {
    var result = try j.object(a, .{ .outcome = j.s(p.outcome orelse "unknown") });
    try j.optional(a, &result, "modelSteps", scalar(p.model_steps));
    try j.optional(a, &result, "verification", scalar(p.verification));
    try j.optional(a, &result, "verificationAttempts", scalar(p.verification_attempts));
    try j.optional(a, &result, "durationMs", scalar(p.duration_ms));
    try j.optional(a, &result, "goalSignal", scalar(p.goal_signal));
    try j.optional(a, &result, "budgetExhausted", scalar(p.budget_exhausted));
    return result;
}
fn stepsOnPath(a: Allocator, path: []const Value) !Value {
    var steps = j.array(a);
    var pending: std.StringHashMap(usize) = .init(a);
    var cells: std.StringHashMap(usize) = .init(a);
    var turn: Value = .null;
    var direct_python = false;
    for (path) |entry| {
        const kind = j.str(entry, "type");
        if (j.same(kind, "turn") or j.same(kind, "undo") or j.same(kind, "redo") or j.same(kind, "item")) direct_python = false;
        if (j.same(kind, "turn")) turn = j.get(entry, "id");
        if (j.same(kind, "undo") or j.same(kind, "redo")) turn = .null;
        if (j.same(kind, "turn")) {
            const label = j.str(entry, "label");
            _ = try addStep(a, &steps, entry, turn, "turn", if (label.len > 0) label else "Untitled turn", try fields(a, .{ .Label = j.get(entry, "label") }));
        }
        if (j.same(kind, "undo") or j.same(kind, "redo")) _ = try addStep(a, &steps, entry, turn, kind, if (j.same(kind, "undo")) "Conversation rewound" else "Conversation restored", try fields(a, .{ .Notice = j.get(entry, "notice") }));
        if (j.same(kind, "compaction")) _ = try addStep(a, &steps, entry, turn, "compaction", "Context compacted", try fields(a, .{ .Summary = j.get(entry, "summary") }));
        if (j.same(kind, "branch_summary")) {
            const summary = j.str(entry, "summary");
            _ = try addStep(a, &steps, entry, turn, "branch_summary", try headline(a, summary, "Branch summary"), try fields(a, .{ .Summary = j.get(entry, "summary") }));
        }
        if (!j.same(kind, "event")) continue;
        const tag = std.meta.stringToEnum(wire.Event, j.str(entry, "event")) orelse continue;
        const event = wire.decodeEvent(a, tag, j.get(entry, "payload")) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        if (try toolEvent(a, event)) |tool_event| {
            const tool = tool_event.tool;
            const key: ?[]const u8 = if (tool_event.id.len > 0) try std.fmt.allocPrint(a, "{s}/{s}", .{ tool, tool_event.id }) else null;
            var index: ?usize = if (!tool_event.start and key != null) pending.get(key.?) else null;
            if (index == null) {
                const data = tool_event.fields;
                const title = tool_event.title;
                index = try addStep(a, &steps, entry, turn, tool, try headline(a, title, if (j.same(tool, "python")) "Python execution" else if (j.same(tool, "shell")) "Shell command" else "MCP call"), data);
                if (direct_python and (j.same(tool, "python") or j.same(tool, "mcp"))) try steps.array.items[index.?].object.put(a, "userInitiated", j.b(true));
            }
            const step = &steps.array.items[index.?];
            if (tool_event.parent) |parent_id| {
                if (cells.get(parent_id)) |parent| {
                    try step.object.put(a, "parentStepId", j.get(steps.array.items[parent], "id"));
                    if (tool_event.start) try j.append(&steps.array.items[parent], "mcpCalls", a, j.get(step.*, "id"));
                }
            }
            if (tool_event.start) {
                try step.object.put(a, "status", j.s("incomplete"));
                if (key) |k| {
                    try pending.put(k, index.?);
                    if (j.same(tool, "python")) try cells.put(tool_event.id, index.?);
                }
            } else {
                switch (event) {
                    inline .@"ptc.exec_end", .@"shell.exec_end", .@"mcp.call_end" => |p| try finishTool(a, step, entry, p),
                    else => unreachable,
                }
                if (key) |k| _ = pending.remove(k);
            }
            continue;
        }
        switch (event) {
            .@"host.call" => |p| if (p.exec_id) |cell| {
                if (cells.get(cell)) |index| try j.append(&steps.array.items[index], "hostCalls", a, try hostCall(a, j.get(entry, "id"), p));
            },
            .@"tool.skipped" => |p| {
                const reason = skipReason(p.reason);
                const index = try addStep(a, &steps, entry, turn, "skipped", try a.print("Not executed · {s}", .{reason}), try fields(a, .{ .Reason = j.s(reason), .Detail = scalar(p.detail), .Code = scalar(p.code), .Arguments = scalar(p.arguments) }));
                try steps.array.items[index].object.put(a, "status", j.s("skipped"));
            },
            .@"turn.outcome" => |p| for (steps.array.items) |*step| {
                if (j.is(step.*, "kind", "turn") and turn != .null and j.int(j.get(step.*, "id")) == j.int(turn)) {
                    try j.append(step, "outcomes", a, try outcome(a, p));
                    break;
                }
            },
            .@"user.message", .@"llm.text_done", .@"llm.reasoning_done", .@"system.notice" => |p| {
                const text = p.text orelse "";
                const labels: [3][]const u8 = switch (tag) {
                    .@"user.message" => .{ "user", "User message", "Message" },
                    .@"llm.text_done" => .{ "assistant", "Agent response", "Response" },
                    .@"llm.reasoning_done" => .{ "reasoning", "Reasoning", "Reasoning" },
                    else => .{ "notice", "System notice", "Notice" },
                };
                if (tag == .@"user.message") direct_python = std.mem.startsWith(u8, j.trimStart(text), "!");
                var data = j.array(a);
                if (text.len > 0) try data.array.append(try j.object(a, .{ .label = j.s(labels[2]), .text = j.s(text) }));
                _ = try addStep(a, &steps, entry, turn, labels[0], try headline(a, text, labels[1]), data);
            },
            .@"error" => |p| {
                const index = try addStep(a, &steps, entry, turn, "error", try headline(a, p.message, "Error"), try fields(a, .{ .Error = j.s(p.message) }));
                try steps.array.items[index].object.put(a, "status", j.s("failed"));
            },
            .@"approval.resolved" => |p| {
                const title = try a.print("{s} · {s} ({s})", .{ p.kind, p.decision, @tagName(p.source) });
                _ = try addStep(a, &steps, entry, turn, "notice", title, try fields(a, .{ .Tool = j.s(p.kind), .Command = j.s(p.command), .Path = scalar(p.path), .Decision = j.s(p.decision), .Source = scalar(p.source) }));
            },
            .@"review.result" => |p| _ = try addStep(a, &steps, entry, turn, "notice", "Code review", try fields(a, .{ .Review = j.s(p.text) })),
            .@"mode.changed" => |p| _ = try addStep(a, &steps, entry, turn, "notice", "Permission mode changed", try fields(a, .{ .Mode = j.s(p.mode) })),
            .@"skill.loaded" => |p| _ = try addStep(a, &steps, entry, turn, "notice", "Skill loaded", try fields(a, .{ .Skill = j.s(p.name), .Source = j.s(p.source), .Via = scalar(p.via) })),
            .@"ptc.kernel_started" => |p| _ = try addStep(a, &steps, entry, turn, "notice", "Python kernel started", try fields(a, .{ .Sandbox = scalar(p.sandbox), .PID = scalar(p.pid) })),
            .@"session.custom_message" => {
                const epayload = j.get(entry, "payload");
                const message = j.get(epayload, "message");
                const content = j.get(message, "content");
                const body = if (content == .string) content.string else j.string(a, content) catch "";
                const index = try addStep(a, &steps, entry, turn, "custom", try headline(a, body, "Custom message"), try fields(a, .{ .Message = j.s(body), .Deferred = if (j.yes(j.get(epayload, "deferred"))) j.s("queued until next boundary") else Value.null, .Primary = if (j.yes(j.get(epayload, "primary"))) j.s("true") else Value.null, .Restored = if (j.yes(j.get(epayload, "restored"))) j.s("true") else Value.null }));
                try steps.array.items[index].object.put(a, "status", j.s("ok"));
            },
            else => {},
        }
    }
    var completed: std.AutoHashMap(i64, usize) = .init(a);
    var started: std.AutoHashMap(i64, usize) = .init(a);
    for (steps.array.items, 0..) |step, i| {
        const end = j.get(step, "endId");
        try completed.put(j.int(if (end == .null) j.get(step, "id") else end), i);
        try started.put(j.int(j.get(step, "id")), i);
    }
    var next_action: Value = .null;
    var i = path.len;
    while (i > 0) {
        i -= 1;
        const id = j.int(j.get(path[i], "id"));
        if (completed.get(id)) |index| {
            const done = &steps.array.items[index];
            if (!j.is(done.*, "status", "incomplete")) try j.optional(a, done, "nextActionId", next_action);
        }
        if (started.get(id)) |index| {
            const step = steps.array.items[index];
            if (j.agentAction(step)) next_action = j.n(id) else {
                inline for (.{ "user", "turn", "shell", "undo", "redo" }) |kind| if (j.is(step, "kind", kind)) {
                    next_action = .null;
                };
            }
        }
    }
    return steps;
}

fn contextLabel(kind: []const u8) []const u8 {
    inline for (.{ .{ "user", "User-role messages" }, .{ "assistant", "Assistant messages" }, .{ "developer", "Developer messages" }, .{ "system", "System messages" }, .{ "function_call", "Tool calls" }, .{ "function_call_output", "Tool outputs" }, .{ "pylon_anthropic_content", "Provider content" }, .{ "reasoning", "Reasoning items" } }) |pair| if (j.same(kind, pair[0])) return pair[1];
    return "Other items";
}
const History = struct {
    items: i64 = 0,
    bytes: Value = j.n(0),
    contributors: std.json.ObjectMap,
    fn init(_: Allocator) History {
        return .{ .contributors = .empty };
    }
    fn add(self: *History, a: Allocator, label: []const u8, bytes: Value) !void {
        try self.addCount(a, label, 1, bytes);
    }
    fn addCount(self: *History, a: Allocator, label: []const u8, count: i64, bytes: Value) !void {
        if (count <= 0) return;
        const slot = try self.contributors.getOrPut(a, label);
        if (!slot.found_existing) slot.value_ptr.* = try j.object(a, .{ .label = j.s(label), .items = j.n(0), .bytes = j.n(0) });
        const group = slot.value_ptr;
        try group.object.put(a, "items", j.n(j.int(j.get(group.*, "items")) + count));
        try group.object.put(a, "bytes", j.add(j.get(group.*, "bytes"), bytes));
        self.items += count;
        self.bytes = j.add(self.bytes, bytes);
    }
};
fn contributorOrder(_: void, left: Value, right: Value) bool {
    const l = j.get(left, "bytes");
    const r = j.get(right, "bytes");
    return (if (l == .null) -1 else j.numeric(l)) > (if (r == .null) -1 else j.numeric(r));
}
fn analyzeContext(a: Allocator, path: []const Value, steps: []Value) !Value {
    var by_id: std.AutoHashMap(i64, usize) = .init(a);
    for (steps, 0..) |step, i| try by_id.put(j.int(j.get(step, "id")), i);
    var history = History.init(a);
    var user_ids = j.array(a);
    var previous: ?usize = null;
    var compactions: i64 = 0;
    var deferred_bytes: Value = j.n(0);
    var deferred_items: i64 = 0;
    var usage_rows: usize = 0;
    var input_tokens = j.n(0);
    var output_tokens = j.n(0);
    for (path) |entry| {
        const kind = j.str(entry, "type");
        if (j.same(kind, "usage")) {
            usage_rows += 1;
            input_tokens = j.add(input_tokens, j.get(entry, "input_tokens"));
            output_tokens = j.add(output_tokens, j.get(entry, "output_tokens"));
        }
        if (j.same(kind, "item")) try history.add(a, contextLabel(j.str(entry, "context_kind")), j.get(entry, "context_bytes")) else if ((j.same(kind, "undo") or j.same(kind, "redo")) and j.get(entry, "notice") != .null) try history.add(a, "Developer messages", j.get(entry, "context_bytes")) else if (j.same(kind, "branch_summary")) {
            const bytes = if (j.get(entry, "context_bytes") != .null) j.get(entry, "context_bytes") else j.n(@intCast(j.str(entry, "summary").len));
            try history.add(a, "User-role messages", bytes);
        }
        if (j.same(kind, "event") and j.same(j.str(entry, "event"), "session.custom_message")) {
            const epayload = j.get(entry, "payload");
            const flush = j.yes(j.get(epayload, "primary")) or j.yes(j.get(epayload, "restored"));
            if (flush and deferred_items > 0) {
                try history.addCount(a, "User-role messages", deferred_items, deferred_bytes);
                deferred_items = 0;
                deferred_bytes = j.n(0);
            }
            const bytes = if (j.get(entry, "context_bytes") != .null) j.get(entry, "context_bytes") else j.n(0);
            if (j.yes(j.get(epayload, "deferred"))) {
                deferred_items += 1;
                deferred_bytes = j.add(deferred_bytes, bytes);
            } else try history.add(a, "User-role messages", bytes);
        }
        if (j.same(kind, "event") and j.same(j.str(entry, "event"), "user.message") and deferred_items > 0) {
            try history.addCount(a, "User-role messages", deferred_items, deferred_bytes);
            deferred_items = 0;
            deferred_bytes = j.n(0);
        }
        const index = by_id.get(j.int(j.get(entry, "id"))) orelse continue;
        const step = &steps[index];
        if (j.is(step.*, "kind", "compaction")) {
            const before = if (j.get(entry, "before_bytes") != .null) j.get(entry, "before_bytes") else history.bytes;
            const after = if (j.get(entry, "after_bytes") != .null) j.get(entry, "after_bytes") else j.get(entry, "context_bytes");
            var contributors = j.array(a);
            try contributors.array.appendSlice(history.contributors.values());
            std.sort.insertion(Value, contributors.array.items, {}, contributorOrder);
            var compaction = try j.object(a, .{ .beforeItems = if (j.get(entry, "before_items") != .null) j.get(entry, "before_items") else j.n(history.items), .contributors = contributors, .sizeSource = j.s(if (j.get(entry, "before_bytes") != .null and j.get(entry, "after_bytes") != .null) "recorded" else if (before != .null or after != .null) "reconstructed" else "unavailable"), .sourceUserIds = user_ids });
            inline for (.{ .{ "trigger", "trigger" }, .{ "focus", "focus" }, .{ "threshold_bytes", "thresholdBytes" }, .{ "threshold_tokens", "thresholdTokens" }, .{ "estimated_tokens", "estimatedTokens" }, .{ "summary_input_tokens", "inputTokens" }, .{ "summary_output_tokens", "outputTokens" } }) |pair| try j.optional(a, &compaction, pair[1], j.get(entry, pair[0]));
            try j.optional(a, &compaction, "beforeBytes", before);
            try j.optional(a, &compaction, "afterBytes", after);
            inline for (.{ .{ "after_items", "afterItems" }, .{ "retained_items", "retainedItems" }, .{ "retained_bytes", "retainedBytes" }, .{ "native_bytes", "nativeBytes" }, .{ "summary_bytes", "summaryBytes" } }) |pair| try j.optional(a, &compaction, pair[1], j.get(entry, pair[0]));
            if (previous) |prev| try compaction.object.put(a, "previousId", j.get(steps[prev], "id"));
            try step.object.put(a, "compaction", compaction);
            previous = index;
            user_ids = j.array(a);
            compactions += 1;
            history = History.init(a);
            // Deferred custom items only enter history at a delivery boundary.
            deferred_items = 0;
            deferred_bytes = j.n(0);
            const summary_bytes = if (j.get(entry, "summary_bytes") != .null) j.get(entry, "summary_bytes") else after;
            try history.add(a, "Previous summary", summary_bytes);
            if (j.get(entry, "retained_items") != .null and j.int(j.get(entry, "retained_items")) > 0)
                try history.addCount(a, "Retained context", j.int(j.get(entry, "retained_items")), j.get(entry, "retained_bytes"));
            if (j.get(entry, "native_bytes") != .null and j.int(j.get(entry, "native_bytes")) > 0)
                try history.addCount(a, "Provider content", 1, j.get(entry, "native_bytes"));
        } else {
            if (j.is(step.*, "kind", "user")) try user_ids.array.append(j.get(step.*, "id"));
            if (previous) |prev| {
                try step.object.put(a, "contextCompactionId", j.get(steps[prev], "id"));
                const compaction = steps[prev].object.getPtr("compaction").?;
                if (j.get(compaction.*, "followingActionId") == .null and j.agentAction(step.*)) try compaction.object.put(a, "followingActionId", j.get(step.*, "id"));
            }
        }
    }
    return j.object(a, .{ .compactions = j.n(compactions), .historyItems = j.n(history.items), .historyBytes = history.bytes, .usage = try j.object(a, .{ .inputTokens = if (usage_rows > 0) input_tokens else @as(Value, .null), .outputTokens = if (usage_rows > 0) output_tokens else @as(Value, .null) }) });
}

fn expectJson(expected: Value, actual: Value) !void {
    try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    switch (expected) {
        .object => |object| {
            try std.testing.expectEqual(object.count(), actual.object.count());
            var it = object.iterator();
            while (it.next()) |entry| {
                const found = actual.object.get(entry.key_ptr.*) orelse return error.MissingJsonField;
                try expectJson(entry.value_ptr.*, found);
            }
        },
        .array => |array| {
            try std.testing.expectEqual(array.items.len, actual.array.items.len);
            for (array.items, actual.array.items) |left, right| try expectJson(left, right);
        },
        .string, .number_string => |text| try std.testing.expectEqualStrings(text, switch (actual) {
            .string => |s| s,
            .number_string => |s| s,
            else => unreachable,
        }),
        .integer => |n| try std.testing.expectEqual(n, actual.integer),
        .float => |n| try std.testing.expectEqual(n, actual.float),
        .bool => |b| try std.testing.expectEqual(b, actual.bool),
        .null => {},
    }
}

test "native trace history matches all eight exact oracle fixtures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixtures = try std.json.parseFromSlice(Value, a, @embedFile("trace_history_fixtures.json"), .{});
    try std.testing.expectEqual(@as(usize, 8), fixtures.value.array.items.len);
    for (fixtures.value.array.items) |fixture| {
        const leaf = fixture.object.get("leaf");
        const actual = try buildTrace(a, fixture.object.get("entries").?.array.items, if (leaf) |v| v.integer else null);
        expectJson(fixture.object.get("expected").?, actual) catch |err| {
            std.debug.print("Fixture: {s}\nActual: {s}\n", .{ fixture.object.get("name").?.string, try std.json.Stringify.valueAlloc(a, actual, .{ .whitespace = .indent_2 }) });
            return err;
        };
    }
}

fn parseTestJson(a: Allocator, text: []const u8) !Value {
    return (try std.json.parseFromSlice(Value, a, text, .{})).value;
}

test "native trace classifies recorded problems and preserves evidence in severity order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = try parseTestJson(a,
        \\[
        \\{"type":"turn","label":"Inspect failures","id":1,"parent_id":null},
        \\{"type":"event","event":"user.message","payload":{"text":"Run tests"},"id":2,"parent_id":1},
        \\{"type":"event","event":"ptc.exec_start","payload":{"id":"hidden","code":"await sh.run(\"bad\")"},"id":3,"parent_id":2},
        \\{"type":"event","event":"host.call","payload":{"exec_id":"orphan","tool":"ignored","ok":false},"id":4,"parent_id":3},
        \\{"type":"event","event":"host.call","payload":{"exec_id":"hidden","tool":"sh.run","summary":"bad","ok":true,"exit_code":3,"duration_ms":0},"id":5,"parent_id":4},
        \\{"type":"event","event":"host.call","payload":{"exec_id":"hidden","tool":"mcp.call","summary":"query","ok":true,"timed_out":true,"error":"timeout 8"},"id":6,"parent_id":5},
        \\{"type":"event","event":"ptc.exec_end","payload":{"id":"hidden","ok":true,"truncated":true,"stdout":"partial"},"id":7,"parent_id":6},
        \\{"type":"event","event":"user.message","payload":{"text":"Use the local environment"},"id":8,"parent_id":7},
        \\{"type":"event","event":"ptc.exec_start","payload":{"id":"one","code":"  retry(1)\n"},"id":9,"parent_id":8},
        \\{"type":"event","event":"ptc.exec_end","payload":{"id":"one","ok":false,"stderr":"Traceback\nError 12 at /tmp/a.py","error":"different"},"id":10,"parent_id":9},
        \\{"type":"event","event":"ptc.exec_start","payload":{"id":"two","code":"retry(1)"},"id":11,"parent_id":10},
        \\{"type":"event","event":"ptc.exec_end","payload":{"id":"two","timed_out":true,"stderr":"Traceback\nError 34 at /home/b.py"},"id":12,"parent_id":11},
        \\{"type":"event","event":"ptc.exec_start","payload":{"id":"three","code":"retry(1)"},"id":13,"parent_id":12},
        \\{"type":"event","event":"ptc.exec_end","payload":{"id":"three","cancelled":true,"stderr":"Traceback\nError 56 at /work/c.py","error":"Python kernel unavailable"},"id":14,"parent_id":13},
        \\{"type":"event","event":"tool.skipped","payload":{"reason":"rejected","detail":"Reviewer refused","code":"danger()"},"id":15,"parent_id":14},
        \\{"type":"event","event":"tool.skipped","payload":{"reason":"interrupted","code":"stopped()"},"id":16,"parent_id":15},
        \\{"type":"event","event":"system.notice","payload":{"text":"Interrupted by user while working"},"id":17,"parent_id":16},
        \\{"type":"event","event":"system.notice","payload":{"text":"Auto mode blocked dangerous operation"},"id":18,"parent_id":17},
        \\{"type":"event","event":"error","payload":{"message":"  API failed\nretry later"},"id":19,"parent_id":18},
        \\{"type":"event","event":"llm.reasoning_done","payload":{"text":"Explain the outcome"},"id":20,"parent_id":19},
        \\{"type":"event","event":"llm.text_done","payload":{"text":"Done"},"id":21,"parent_id":20},
        \\{"type":"event","event":"turn.outcome","payload":{"outcome":"failed","model_steps":3,"duration_ms":0,"goal_signal":"blocked","budget_exhausted":true},"id":22,"parent_id":21},
        \\{"type":"undo","notice":"User rewound","id":23,"parent_id":22},
        \\{"type":"redo","notice":"User restored","id":24,"parent_id":23}
        \\]
    );
    // Frozen from the original history.ts oracle, not computed by these rules.
    const expected = try parseTestJson(a,
        \\[
        \\{"rule":"turn_failed","severity":"high","stepId":1,"title":"Turn ended in failure"},
        \\{"rule":"hidden_failure","severity":"high","stepId":3,"title":"Cell finished OK but 2 SDK calls failed","detail":"sh.run bad\nmcp.call query"},
        \\{"rule":"kernel_crash","severity":"high","stepId":13,"title":"Python kernel crashed during the cell"},
        \\{"rule":"error","severity":"high","stepId":19,"title":"Error","detail":"API failed"},
        \\{"rule":"ended_after_failure","severity":"high","stepId":21,"title":"Agent answered right after a failed action","detail":"retry later"},
        \\{"rule":"budget_exhausted","severity":"medium","stepId":1,"title":"Goal token budget ran out"},
        \\{"rule":"goal_blocked","severity":"medium","stepId":1,"title":"Agent reported the goal as blocked"},
        \\{"rule":"steered","severity":"medium","stepId":8,"title":"User corrected the agent mid-turn","detail":"Use the local environment"},
        \\{"rule":"same_retry","severity":"medium","stepId":11,"title":"Retried identical code after it failed"},
        \\{"rule":"same_retry","severity":"medium","stepId":13,"title":"Retried identical code after it failed"},
        \\{"rule":"repeated_failure","severity":"medium","stepId":13,"title":"Same failure three times in one turn","detail":"Error N at <path>"},
        \\{"rule":"not_executed","severity":"medium","stepId":15,"title":"Not executed · Rejected","detail":"Reviewer refused"},
        \\{"rule":"interrupted","severity":"medium","stepId":17,"title":"User interrupted the turn"},
        \\{"rule":"reviewer_blocked","severity":"medium","stepId":18,"title":"Auto-mode reviewer blocked an action","detail":"Auto mode blocked dangerous operation"},
        \\{"rule":"rewound","severity":"medium","stepId":23,"title":"User rewound the conversation","detail":"The rewound turns are on the reverted branch."},
        \\{"rule":"truncated_unread","severity":"low","stepId":3,"title":"Output was truncated and the rest was never read"}
        \\]
    );
    const trace = try buildTrace(a, entries.array.items, null);
    try expectJson(expected, j.get(trace, "problems"));
    const steps = j.items(j.get(trace, "steps"));
    const expected_calls = try parseTestJson(a,
        \\[
        \\{"id":5,"tool":"sh.run","summary":"bad","ok":true,"exitCode":3,"durationMs":0},
        \\{"id":6,"tool":"mcp.call","summary":"query","ok":true,"timedOut":true,"error":"timeout 8"}
        \\]
    );
    try expectJson(expected_calls, j.get(steps[2], "hostCalls"));
    const expected_outcomes = try parseTestJson(a,
        \\[
        \\{"outcome":"failed","modelSteps":3,"durationMs":0,"goalSignal":"blocked","budgetExhausted":true}
        \\]
    );
    try expectJson(expected_outcomes, j.get(steps[0], "outcomes"));
}

test "native trace does not flag recovered failures direct Python or read overflow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = try parseTestJson(a,
        \\[
        \\{"type":"turn","id":1,"parent_id":null},
        \\{"type":"event","event":"user.message","payload":{"text":"!direct()"},"id":2,"parent_id":1},
        \\{"type":"event","event":"ptc.exec_start","payload":{"id":"direct","code":"retry()"},"id":3,"parent_id":2},
        \\{"type":"event","event":"ptc.exec_end","payload":{"id":"direct","ok":false,"error":"Error 1"},"id":4,"parent_id":3},
        \\{"type":"event","event":"user.message","payload":{"text":"This is a real prompt"},"id":5,"parent_id":4},
        \\{"type":"item","context_kind":"user","context_bytes":5,"id":6,"parent_id":5},
        \\{"type":"event","event":"ptc.exec_start","payload":{"id":"one","code":"retry()"},"id":7,"parent_id":6},
        \\{"type":"event","event":"ptc.exec_end","payload":{"id":"one","ok":false,"error":"Error 2","truncated":true},"id":8,"parent_id":7},
        \\{"type":"event","event":"llm.text_done","payload":{"text":"Let me investigate"},"id":9,"parent_id":8},
        \\{"type":"event","event":"ptc.exec_start","payload":{"id":"two","code":"print(_last_overflow_output)"},"id":10,"parent_id":9},
        \\{"type":"event","event":"ptc.exec_end","payload":{"id":"two","ok":true},"id":11,"parent_id":10},
        \\{"type":"event","event":"tool.skipped","payload":{"reason":"interrupted"},"id":12,"parent_id":11},
        \\{"type":"event","event":"llm.text_done","payload":{"text":"Stopped"},"id":13,"parent_id":12},
        \\{"type":"event","event":"turn.outcome","payload":{"outcome":"completed","goal_signal":"","budget_exhausted":false},"id":14,"parent_id":13},
        \\{"type":"turn","label":"New turn","id":15,"parent_id":14},
        \\{"type":"event","event":"ptc.exec_start","payload":{"id":"fresh","code":"retry()"},"id":16,"parent_id":15},
        \\{"type":"event","event":"ptc.exec_end","payload":{"id":"fresh","ok":true},"id":17,"parent_id":16}
        \\]
    );
    const trace = try buildTrace(a, entries.array.items, null);
    try std.testing.expectEqual(@as(usize, 0), j.items(j.get(trace, "problems")).len);
    const steps = j.items(j.get(trace, "steps"));
    try std.testing.expect(j.yes(j.get(steps[2], "userInitiated")));
    try std.testing.expect(!j.yes(j.get(steps[4], "userInitiated")));
}

test "native trace rejects stale leaves missing ancestors and cyclic ancestry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = try parseTestJson(a,
        \\[ {"type":"turn","id":1,"parent_id":null}, {"type":"usage","id":2,"parent_id":1} ]
    );
    try std.testing.expectError(error.InvalidLeaf, buildTrace(a, entries.array.items, 1));
    try std.testing.expectError(error.InvalidLeaf, buildTrace(a, entries.array.items, 99));
    try std.testing.expectError(error.InvalidLeaf, buildTrace(a, &.{}, 1));
    const missing = try parseTestJson(a,
        \\[ {"type":"turn","id":2,"parent_id":1} ]
    );
    try std.testing.expectError(error.IncompleteAncestry, buildTrace(a, missing.array.items, null));
    const cycle = try parseTestJson(a,
        \\[ {"type":"turn","id":1,"parent_id":2}, {"type":"usage","id":2,"parent_id":1} ]
    );
    try std.testing.expectError(error.IncompleteAncestry, buildTrace(a, cycle.array.items, null));
}

test "native trace never pairs a completion from a sibling branch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = try parseTestJson(a,
        \\[
        \\ {"type":"turn","id":1,"parent_id":null},
        \\ {"type":"event","id":2,"parent_id":1,"event":"ptc.exec_start","payload":{"id":"same","code":"run()"}},
        \\ {"type":"event","id":3,"parent_id":2,"event":"ptc.exec_end","payload":{"id":"same","ok":true}},
        \\ {"type":"event","id":4,"parent_id":2,"event":"system.notice","payload":{"text":"Other branch"}}
        \\]
    );
    const current = try buildTrace(a, entries.array.items, null);
    const call = j.items(j.get(current, "steps"))[1];
    try std.testing.expect(j.is(call, "status", "incomplete"));
    try std.testing.expect(j.get(call, "endId") == .null);
    try std.testing.expect(j.get(call, "nextActionId") == .null);
    const previous = try buildTrace(a, entries.array.items, 3);
    try std.testing.expect(j.is(j.items(j.get(previous, "steps"))[1], "status", "ok"));
}

test "MCP calls and rewritten host commands appear under their originating cell" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = try parseTestJson(a,
        \\[
        \\ {"type":"event","id":1,"parent_id":null,"event":"ptc.exec_start","payload":{"id":"cell","code":"work()"}},
        \\ {"type":"event","id":5,"parent_id":1,"event":"ptc.exec_end","payload":{"id":"cell","ok":true}},
        \\ {"type":"event","id":6,"parent_id":5,"event":"mcp.call_start","payload":{"id":"req","exec_id":"cell","server":"local","tool":"read"}},
        \\ {"type":"event","id":7,"parent_id":6,"event":"mcp.call_end","payload":{"id":"req","exec_id":"cell","ok":true}},
        \\ {"type":"event","id":8,"parent_id":7,"event":"host.call","payload":{"exec_id":"cell","tool":"sh.run","summary":"echo new","requested_summary":"echo old","ok":true}}
        \\]
    );
    const trace = try buildTrace(a, entries.array.items, null);
    const steps = j.items(j.get(trace, "steps"));
    try std.testing.expectEqual(2, steps.len);
    try std.testing.expectEqual(1, j.int(j.get(steps[1], "parentStepId")));
    try std.testing.expectEqual(6, j.int(j.items(j.get(steps[0], "mcpCalls"))[0]));
    const host = j.items(j.get(steps[0], "hostCalls"))[0];
    try std.testing.expect(j.is(host, "requestedSummary", "echo old"));
    try std.testing.expect(j.is(host, "summary", "echo new"));
}

test "reading overflow after two truncations only consumes the second" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const steps = try parseTestJson(a,
        \\[
        \\{"turn":1,"id":2,"kind":"python","truncated":true,"fields":[{"label":"Code","text":"first()"}]},
        \\{"turn":1,"id":3,"kind":"python","truncated":true,"fields":[{"label":"Code","text":"second()"}]},
        \\{"turn":1,"id":4,"kind":"python","fields":[{"label":"Code","text":"print(_last_overflow_output)"}]}
        \\]
    );
    const issues = j.items(try problems.findProblems(a, steps.array.items));
    try std.testing.expectEqual(1, issues.len);
    try std.testing.expect(j.is(issues[0], "rule", "truncated_unread"));
    try std.testing.expectEqual(2, j.int(j.get(issues[0], "stepId")));
}
