//! Evidence from one reconstructed branch. Only constants, counts and journal
//! references cross the reporting boundary. Never copy a problem's detail.
const std = @import("std");
const j = @import("trace_values.zig");
const Allocator = j.Allocator;
const Value = j.Value;
const S = []const u8;

pub const Hint = struct {
    rule: S,
    stepId: i64,
    action: S,
    relatedStepId: ?i64 = null,
    compactionId: ?i64 = null,
    outputBytes: ?usize = null,
};

pub const Check = struct {
    stepId: i64,
    callId: ?i64,
    runner: S,
    result: enum { passed, failed, unknown },
    exitCode: ?i64,
    source: enum { agent, user, gate },
    attempts: ?i64 = null,
};

pub const Delegation = struct { stepId: i64, callId: i64, operation: S, ok: bool };
pub const Workflow = struct {
    turn: i64,
    started: i64 = 0,
    inspect: ?i64 = null,
    collected: ?i64 = null,
    edit: ?i64 = null,
    surface: S = "project",
    runner: S = "",
    check: i64 = 0,
    checkCall: i64 = 0,
};

pub const Analysis = struct {
    hints: std.ArrayList(Hint) = .empty,
    checks: std.ArrayList(Check) = .empty,
    delegations: std.ArrayList(Delegation) = .empty,
    workflows: std.ArrayList(Workflow) = .empty,
};

const Turn = struct {
    flow: Workflow,
    completed: bool = false,
    clean: bool = true,
    gate_passed: bool = false,
    // Journal entry ids of the latest edit and passing check. Cell display
    // order can differ from journal order for cross-cell async host calls.
    last_edit_id: i64 = 0,
    last_check_id: i64 = 0,

    fn finish(t: Turn, a: Allocator, out: *Analysis) !void {
        var f = t.flow;
        if (!t.completed) return;
        if (t.gate_passed and f.check == 0) {
            f.check = f.turn;
            f.checkCall = 0;
            f.runner = "acceptance";
        }
        if (f.edit != null and f.check == 0) try out.hints.append(a, .{
            .rule = "unverified_edit",
            .stepId = f.edit.?,
            .action = "The final change or child result lacks a passing check. Run a focused check and report its result.",
        });
        if (f.collected != null and f.check == 0) try out.hints.append(a, .{
            .rule = "unverified_delegation",
            .stepId = f.collected.?,
            .action = "A child result call returned without a subsequent passing parent check. Inspect child acceptance and verify the combined result.",
        });
        if (t.clean and f.check != 0 and (f.edit != null or f.inspect != null or f.collected != null))
            try out.workflows.append(a, f);
    }
};

fn surface(path: S) S {
    const ext = std.fs.path.extension(path);
    for ([_][2]S{
        .{ ".ts", "typescript" }, .{ ".tsx", "react" },   .{ ".jsx", "react" }, .{ ".js", "javascript" },
        .{ ".zig", "zig" },       .{ ".py", "python" },   .{ ".go", "go" },     .{ ".rs", "rust" },
        .{ ".css", "css" },       .{ ".md", "markdown" },
    }) |pair| if (j.same(ext, pair[0])) return pair[1];
    return "project";
}

// The bridge records at most 240 UTF-8 bytes. A compound command's final
// exit code need not be the verifier's. Keep ambiguous summaries out.
fn verifier(command: S) ?S {
    if (command.len >= 237 or std.mem.findAny(u8, command, "\n\r;&|$><\u{60}()") != null) return null;
    const cmd = j.trim(command);
    var words = std.mem.tokenizeAny(u8, cmd, " \t");
    while (words.next()) |word| {
        for ([_]S{ "--help", "-h", "--version", "--list", "--collect-only", "--dry-run", "--showConfig", "--listTests" }) |flag|
            if (j.same(word, flag)) return null;
    }
    for ([_][2]S{
        .{ "bun test", "bun-test" },             .{ "bun run test", "bun-test" },       .{ "bun run test:zig", "zig-build-test" },
        .{ "bun run test:py", "python-test" },   .{ "bun run typecheck", "typecheck" }, .{ "bun run lint", "lint" },
        .{ "npm test", "npm-test" },             .{ "npm run test", "npm-test" },       .{ "pnpm test", "pnpm-test" },
        .{ "yarn test", "yarn-test" },           .{ "node --test", "node-test" },       .{ "vitest", "vitest" },
        .{ "npx vitest", "vitest" },             .{ "jest", "jest" },                   .{ "npx jest", "jest" },
        .{ "npm run typecheck", "typecheck" },   .{ "pnpm typecheck", "typecheck" },    .{ "tsc --noEmit", "typecheck" },
        .{ "npm run lint", "lint" },             .{ "pnpm lint", "lint" },              .{ "zig test", "zig-test" },
        .{ "zig build test", "zig-build-test" }, .{ "pytest", "pytest" },               .{ "python -m pytest", "pytest" },
        .{ "python3 -m pytest", "pytest" },      .{ "python3.12 -m pytest", "pytest" }, .{ "python -m unittest", "unittest" },
        .{ "python3 -m unittest", "unittest" },  .{ "go test", "go-test" },             .{ "cargo test", "cargo-test" },
        .{ "cargo check", "cargo-check" },       .{ "make test", "make-test" },
    }) |pair| {
        const prefix = pair[0];
        if (std.mem.startsWith(u8, cmd, prefix) and (cmd.len == prefix.len or std.ascii.isWhitespace(cmd[prefix.len]))) return pair[1];
    }
    return null;
}

const Seen = struct { step: i64, compact: ?i64 };

/// Uses the same arena lifetime as trace_history.buildTrace.
pub fn analyze(a: Allocator, trace: Value) !Analysis {
    var out: Analysis = .{};
    var reads = std.StringHashMap(Seen).init(a);
    var outputs = std.StringHashMap(i64).init(a);
    var passes = std.StringHashMap(Seen).init(a);
    var tasks = std.StringHashMap(i64).init(a);
    var compact: ?i64 = null;
    var turn = Turn{ .flow = .{ .turn = 0 } };
    for (j.items(j.get(trace, "steps"))) |step| {
        const id = j.int(j.get(step, "id"));
        if (j.is(step, "kind", "turn")) {
            try turn.finish(a, &out);
            turn = .{ .flow = .{ .turn = id, .started = j.int(j.get(step, "time")) } };
            const results = j.items(j.get(step, "outcomes"));
            for (results) |result| {
                if (j.get(result, "verification") != .null) {
                    const passed = j.is(result, "verification", "passed");
                    const unknown = j.is(result, "verification", "pending");
                    const attempts = j.get(result, "verificationAttempts");
                    try out.checks.append(a, .{
                        .stepId = id,
                        .callId = null,
                        .runner = "acceptance",
                        .result = if (passed) .passed else if (unknown) .unknown else .failed,
                        .source = .gate,
                        .exitCode = null,
                        .attempts = if (attempts == .integer) attempts.integer else null,
                    });
                    turn.gate_passed = passed;
                    if (!passed) turn.clean = false;
                    if (j.int(attempts) > 1) try out.hints.append(a, .{ .rule = "verification_retries", .stepId = id, .action = "Acceptance required multiple attempts. Run the focused verifier earlier and keep the failing case as a regression test." });
                }
                if (j.is(result, "outcome", "completed") and !j.is(result, "goalSignal", "blocked") and !j.yes(j.get(result, "budgetExhausted"))) {
                    turn.completed = true;
                } else {
                    turn.clean = false;
                    try out.hints.append(a, .{ .rule = "unsuccessful_task", .stepId = id, .action = "Turn did not complete cleanly. Check the failure, interruption or budget before retrying." });
                }
            }
            const task = j.trim(j.fieldText(step, "Label") orelse "");
            if (task.len > 0 and task[0] != '!') {
                const prior = try tasks.getOrPut(task);
                if (prior.found_existing) try out.hints.append(a, .{ .rule = "repeated_task", .stepId = id, .relatedStepId = prior.value_ptr.*, .action = "Same turn label. Compare the earlier outcome and reuse verified work before starting over." });
                prior.value_ptr.* = id;
            }
            continue;
        }
        if (j.is(step, "kind", "compaction")) {
            compact = id;
            const sizes = j.get(step, "compaction");
            const before = j.int(j.get(sizes, "beforeBytes"));
            if (before > 0 and j.int(j.get(sizes, "afterBytes")) >= before)
                try out.hints.append(a, .{ .rule = "ineffective_compaction", .stepId = id, .action = "Compaction did not shrink history. Retain decisions and checks, drop bulky output." });
            continue;
        }
        const user = j.yes(j.get(step, "userInitiated")) or j.is(step, "kind", "shell");
        if (user or j.is(step, "kind", "error") or j.is(step, "kind", "skipped") or
            (j.agentAction(step) and j.get(step, "status") != .null and !j.is(step, "status", "ok"))) turn.clean = false;
        if (!user and j.is(step, "kind", "python")) {
            for ([_]S{ "Stdout", "Value", "Subprocess output" }) |field| {
                const content = j.fieldText(step, field) orelse continue;
                if (content.len < 1024) continue;
                const prior = try outputs.getOrPut(content);
                if (prior.found_existing and prior.value_ptr.* != id) try out.hints.append(a, .{
                    .rule = "duplicate_output",
                    .stepId = id,
                    .relatedStepId = prior.value_ptr.*,
                    .outputBytes = content.len,
                    .action = "Identical recorded output. Keep it in a Python variable and return only the relevant lines.",
                });
                prior.value_ptr.* = id;
            }
        }
        const shell = j.is(step, "kind", "shell");
        const calls = j.items(j.get(step, "hostCalls"));
        for (if (shell) @as([]const Value, &.{step}) else calls) |call| {
            const tool = if (shell) "sh.run" else j.str(call, "tool");
            const summary = if (shell) j.fieldText(step, "Command") orelse "" else j.str(call, "summary");
            const call_id = j.int(j.get(call, "id"));
            const failed = if (shell) j.is(step, "status", "failed") or j.is(step, "status", "timeout") else j.hostCallFailed(call);
            if (failed) turn.clean = false;
            if (j.same(tool, "sh.run")) {
                const runner = verifier(summary) orelse continue;
                const code: ?i64 = if (shell) std.fmt.parseInt(i64, j.fieldText(step, "Exit code") orelse "", 10) catch null else if (j.get(call, "exitCode") == .integer) j.int(j.get(call, "exitCode")) else null;
                const check = Check{
                    .stepId = id,
                    .callId = if (shell) null else call_id,
                    .runner = runner,
                    .result = if (failed) .failed else if (code == 0) .passed else .unknown,
                    .exitCode = code,
                    .source = if (user) .user else .agent,
                };
                try out.checks.append(a, check);
                if (user) continue;
                if (check.result == .passed) {
                    try passes.put(summary, .{ .step = id, .compact = compact });
                    if (call_id > turn.last_check_id) turn.last_check_id = call_id;
                    // A check only verifies an edit that happened before it in
                    // the journal; a late check from another cell must not
                    // certify an edit recorded after it.
                    if (call_id > turn.last_edit_id) {
                        turn.flow.check = id;
                        turn.flow.checkCall = call_id;
                        turn.flow.runner = runner;
                    }
                } else {
                    turn.clean = false;
                    if (passes.fetchRemove(summary)) |previous| {
                        const prior = previous.value;
                        if (failed and prior.compact != compact) try out.hints.append(a, .{
                            .rule = "check_regression_after_compaction",
                            .stepId = id,
                            .relatedStepId = prior.step,
                            .compactionId = compact,
                            .action = "Same check passed before compaction and now fails. Compare intervening changes and restore missing assumptions.",
                        });
                    }
                }
                continue;
            }
            if (user) continue;
            for ([_]S{ "rlm.spawn", "rlm.gather", "rlm.collect", "rlm.wait", "rlm.messages" }) |op| {
                if (j.same(tool, op)) try out.delegations.append(a, .{ .stepId = id, .callId = call_id, .operation = op, .ok = !failed });
            }
            if (failed) continue;
            if (j.same(tool, "rlm.gather") or j.same(tool, "rlm.collect") or j.same(tool, "rlm.wait")) {
                turn.flow.collected = id;
                turn.flow.check = 0;
            }
            if (j.same(tool, "fs.read") and summary.len > 0 and summary.len < 237) {
                const slot = try reads.getOrPut(summary);
                if (slot.found_existing) {
                    const crossed = slot.value_ptr.compact != compact;
                    try out.hints.append(a, .{
                        .rule = if (crossed) "reread_after_compaction" else "repeated_read",
                        .stepId = id,
                        .relatedStepId = slot.value_ptr.step,
                        .compactionId = if (crossed) compact else null,
                        .action = if (crossed) "File read again after compaction. Save the relevant symbols and line ranges in the next summary." else "Same path read again. Reuse the prior value if unchanged or request only the missing range.",
                    });
                }
                slot.value_ptr.* = .{ .step = id, .compact = compact };
                if (turn.flow.edit == null and turn.flow.check == 0) {
                    turn.flow.inspect = id;
                    turn.flow.surface = surface(summary);
                }
            }
            if (j.same(tool, "edit.replace") or j.same(tool, "edit.create") or j.same(tool, "fs.write")) {
                _ = reads.remove(summary);
                if (call_id > turn.last_edit_id) {
                    turn.last_edit_id = call_id;
                    turn.flow.edit = id;
                    turn.flow.surface = surface(summary);
                    if (call_id > turn.last_check_id) turn.flow.check = 0;
                }
            }
        }
    }
    try turn.finish(a, &out);
    for (j.items(j.get(trace, "problems"))) |problem| {
        for ([_][2]S{
            .{ "repeated_failure", "Same failure three times. Isolate the failing precondition before the next run." },
            .{ "same_retry", "Identical code retried after failure. Change the inputs or test one assumption first." },
            .{ "truncated_unread", "Truncated output left unread. Filter at source before sending results to the model." },
            .{ "hidden_failure", "A successful cell masked a failed SDK call. Check the call result before claiming completion." },
        }) |pair| if (j.is(problem, "rule", pair[0])) {
            try out.hints.append(a, .{ .rule = pair[0], .stepId = j.int(j.get(problem, "stepId")), .action = pair[1] });
        };
    }
    return out;
}

test "trace improvement distinguishes verification from user actions, failed calls and stale checks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const trace = try std.json.parseFromSliceLeaky(Value, a,
        \\{"steps":[
        \\{"kind":"turn","id":1,"outcomes":[{"outcome":"completed"}]},
        \\{"kind":"python","id":2,"status":"ok","hostCalls":[{"id":3,"tool":"fs.read","summary":"private.ts","ok":true},{"id":4,"tool":"edit.replace","summary":"private.ts","ok":true},{"id":5,"tool":"sh.run","summary":"bun test private","ok":true,"exitCode":0}]},
        \\{"kind":"turn","id":6,"outcomes":[{"outcome":"completed"}]},
        \\{"kind":"python","id":7,"status":"ok","hostCalls":[{"id":8,"tool":"fs.read","summary":"private.ts","ok":true},{"id":9,"tool":"sh.run","summary":"bun test private","ok":true,"exitCode":0},{"id":10,"tool":"edit.replace","summary":"private.ts","ok":true}]},
        \\{"kind":"compaction","id":11},
        \\{"kind":"turn","id":12,"outcomes":[{"outcome":"completed"}]},
        \\{"kind":"python","id":13,"status":"ok","hostCalls":[{"id":14,"tool":"fs.read","summary":"private.ts","ok":true},{"id":15,"tool":"sh.run","summary":"bun test private","ok":true,"exitCode":1},{"id":16,"tool":"sh.run","summary":"pytest","ok":true}]},
        \\{"kind":"shell","id":17,"status":"ok","fields":[{"label":"Command","text":"zig build test"},{"label":"Exit code","text":"0"}]},
        \\{"kind":"turn","id":18,"outcomes":[{"outcome":"failed"}]},
        \\{"kind":"python","id":19,"status":"ok","hostCalls":[{"id":20,"tool":"fs.read","summary":"private.ts","ok":true},{"id":21,"tool":"sh.run","summary":"bun test private","ok":true,"exitCode":0}]}]}
    , .{});
    const result = try analyze(a, trace);
    try std.testing.expectEqual(1, result.workflows.items.len);
    try std.testing.expectEqual(1, result.workflows.items[0].turn);
    try std.testing.expectEqualStrings("typescript", result.workflows.items[0].surface);
    try std.testing.expectEqualStrings("unverified_edit", result.hints.items[0].rule);
    try std.testing.expectEqualStrings("check_regression_after_compaction", result.hints.items[1].rule);
    try std.testing.expectEqual(11, result.hints.items[1].compactionId.?);
    try std.testing.expectEqual(7, result.hints.items[1].relatedStepId.?);
    try std.testing.expectEqual(.unknown, result.checks.items[3].result);
    try std.testing.expectEqual(.user, result.checks.items[4].source);
    for ([_]S{ "echo pytest", "pytest || true", "bun test --help", "go testing", "pytest --collect-only", "npm test; echo ok" }) |cmd| try std.testing.expect(verifier(cmd) == null);
}
