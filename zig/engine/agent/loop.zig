const context_budget = @import("context_budget.zig");
const model_routing = @import("model_routing.zig");
const recall = @import("../extensibility/harness/memory.zig");
const verification = @import("verification.zig");
const Autonomous = @import("autonomous.zig").Run;
const reporting = @import("reporting.zig");
test {
    _ = model_io;
    _ = model_routing;
    _ = Autonomous;
    _ = @import("factory_runs.zig");
    _ = @import("../kernel/bash_notices.zig");
    _ = reporting;
}
const model_io = @import("model_io.zig");
const std = @import("std");
const schedulerFor = @import("rlm/runtime_scheduler.zig").forRuntime;
const frames = @import("../../core/protocol/frames.zig");
const llm = @import("../llm/responses.zig");
const steering = @import("steering.zig");
const tools = @import("../kernel/tools.zig");
const shell = @import("../../core/process.zig");
const spans = @import("../session/spans.zig");
const Span = spans.Span;
const harness_mod = @import("../extensibility/harness/harness.zig");
const refinement = @import("../extensibility/harness/review.zig");
const skill_notices = @import("../extensibility/harness/skill_notices.zig");
const RefineScope = @import("../extensibility/harness/continual.zig").Scope;
const skills_mod = @import("../extensibility/harness/skills.zig");
const hooks_mod = @import("../extensibility/hooks/hooks.zig");
const tool_use = @import("../extensibility/hooks/tool_use.zig");
const session_mod = @import("../session/session.zig");
const Session = session_mod.Session;
const rewind = @import("../session/rewind.zig");
const journal = @import("../session/journal.zig");

const Allocator = std.mem.Allocator;

/// Legacy byte reference for clients that predate token budgeting.
pub const AUTO_COMPACT_BYTES = @import("../session/context_window.zig").AUTO_COMPACT_BYTES;
/// Upper bound of a single tool output fed back to the model.
const MAX_TOOL_OUTPUT = 24 * 1024;
/// Bytes of a skipped call's reason or unparsable arguments kept in its trace event.
const MAX_SKIPPED_DETAIL = 1024;

pub const SkillInvokePayload = struct {
    name: []u8,
    args: []u8,

    pub fn deinit(self: *SkillInvokePayload, a: Allocator) void {
        a.free(self.name);
        a.free(self.args);
        self.* = undefined;
    }
};

pub fn runSkillThread(s: *Session, payload_ptr: *SkillInvokePayload) void {
    const a = s.allocator;
    defer {
        payload_ptr.deinit(a);
        a.destroy(payload_ptr);
        s.end();
    }
    const trimmed_args = std.mem.trim(u8, payload_ptr.args, " \r\n\t");
    const display = if (trimmed_args.len > 0)
        std.fmt.allocPrint(a, "/{s} {s}", .{ payload_ptr.name, trimmed_args }) catch return
    else
        std.fmt.allocPrint(a, "/{s}", .{payload_ptr.name}) catch return;
    defer a.free(display);

    const checkpoint = rewind.beginTurn(s, "skill", display);
    const turn = Span.begin(s, .Turn, null, display, null);
    const outcome = finishTurn(turn, runSkillBody(s, payload_ptr.name, trimmed_args, display, turn.id));
    rewind.endTurn(s, checkpoint);
    s.emitEvent(.{ .@"turn.finished" = .{ .outcome = @tagName(outcome) } }, false);
}

pub const TurnOutcome = enum { completed, interrupted, failed };

fn deliverPrefix(s: *Session) bool {
    @import("../session/custom.zig").deliver(s) catch |err| {
        s.emitError("Could not deliver custom messages: {s}", .{@errorName(err)});
        return false;
    };
    return true;
}

fn finishTurn(turn: Span, outcome: TurnOutcome) TurnOutcome {
    turn.finish(switch (outcome) {
        .completed => .completed,
        .failed => .failed,
        .interrupted => .interrupted,
    });
    return outcome;
}

/// Thread entry for a user turn; the caller already holds `s.tryBegin()`.
pub fn runTurnThread(s: *Session, prompt: []u8, image_item: ?[]u8, literal_text: bool, schema: ?[]u8, search: bool, gate: ?[]u8) void {
    runSubmittedThread(s, prompt, image_item, literal_text, schema, search, gate, null);
}

pub fn runSubmittedThread(s: *Session, prompt: []u8, image_item: ?[]u8, literal_text: bool, schema: ?[]u8, search: bool, gate: ?[]u8, custom: ?[]const u8) void {
    defer if (custom) |bytes| s.allocator.free(bytes);
    defer if (image_item) |item| s.allocator.free(item);
    defer s.allocator.free(prompt);
    defer s.end();
    s.turn.schema = schema;
    s.turn.search = search;
    s.turn.gate = gate;
    defer {
        s.turn.schema = null;
        s.turn.search = false;
        s.turn.gate = null;
        if (s.turn.autonomous) |config| config.deinit(s.allocator);
        s.turn.autonomous = null;
        if (gate) |raw| s.allocator.free(raw);
        if (schema) |raw| s.allocator.free(raw);
    }
    const checkpoint = rewind.beginTurn(s, "prompt", prompt);
    const turn = Span.begin(s, .Turn, null, "Prompt", null);
    const outcome = if (custom) |bytes| blk: {
        if (!deliverPrefix(s)) break :blk TurnOutcome.failed;
        ensureSessionStartHook(s);
        syncWindowDelta(s) catch |err| {
            s.emitError("Failed to record session update: {s}", .{@errorName(err)});
            break :blk TurnOutcome.failed;
        };
        @import("../session/custom.zig").primary(s, bytes) catch |err| {
            s.emitError("Could not deliver custom action: {s}", .{@errorName(err)});
            break :blk TurnOutcome.failed;
        };
        break :blk runModelLoopBounded(s, null, turn.id);
    } else if (literal_text) blk: {
        if (!deliverPrefix(s)) break :blk TurnOutcome.failed;
        @import("../session/image_replay.zig").emitUser(s, prompt, image_item);
        ensureSessionStartHook(s);
        if (runUserPromptSubmitHook(s, prompt)) |reason| {
            defer s.allocator.free(reason);
            s.emitError("Blocked by UserPromptSubmit hook: {s}", .{reason});
            break :blk TurnOutcome.failed;
        }
        break :blk recordAndRun(s, prompt, image_item, null, turn.id);
    } else runPrompt(s, prompt, image_item, turn);
    _ = finishTurn(turn, outcome);
    rewind.endTurn(s, checkpoint);
    const direct = !literal_text and image_item == null and std.mem.startsWith(u8, std.mem.trim(u8, prompt, " \t\r\n"), "!");
    if (outcome == .completed and !direct and s.policy().getMode() == .plan) s.emitEvent(.{ .@"plan.ready" = .{} }, true);
    s.emitEvent(.{ .@"turn.finished" = .{ .outcome = @tagName(outcome) } }, false);
    if (s.parent == null) s.fireNotificationHook("idle_prompt", @tagName(outcome));
}

/// Thread entry for a direct `!` shell execution; the caller already holds `s.tryBegin()`.
pub fn runShellThread(s: *Session, command: []u8) void {
    defer s.allocator.free(command);
    defer s.end();
    const checkpoint = rewind.beginTurn(s, "shell", command);
    defer rewind.endTurn(s, checkpoint);
    _ = runShellBody(s, command);
}

const ShellStreamCtx = struct {
    s: *Session,
    id: []const u8,
};

fn onShellChunk(ctx_opt: ?*anyopaque, stream: shell.StreamKind, chunk: []const u8) void {
    const ctx: *ShellStreamCtx = @ptrCast(@alignCast(ctx_opt.?));
    var o = frames.JsonObject.init(ctx.s.allocator) catch return;
    defer o.deinit();
    o.str("id", ctx.id) catch return;
    o.str("stream", switch (stream) {
        .stdout => "stdout",
        .stderr => "stderr",
    }) catch return;
    o.str("chunk", chunk) catch return;
    const json = o.finish() catch return;
    defer ctx.s.allocator.free(json);
    ctx.s.emitJson(.@"shell.output_delta", json, false);
}

fn defaultShellBin() []const u8 {
    if (std.c.getenv("SHELL")) |ptr| {
        const span = std.mem.span(ptr);
        if (span.len > 0) return span;
    }
    return "/bin/sh";
}

fn emitShellEnd(
    s: *Session,
    id: []const u8,
    command: []const u8,
    exit_code: i64,
    stdout: []const u8,
    stderr: []const u8,
    duration_ms: i64,
    timed_out: bool,
    cancelled: bool,
    truncated: bool,
) void {
    var o = frames.JsonObject.init(s.allocator) catch return;
    defer o.deinit();
    o.str("id", id) catch return;
    o.str("command", command) catch return;
    o.int("exit_code", exit_code) catch return;
    o.str("stdout", stdout) catch return;
    o.str("stderr", stderr) catch return;
    o.int("duration_ms", duration_ms) catch return;
    o.boolean("timed_out", timed_out) catch return;
    o.boolean("cancelled", cancelled) catch return;
    o.boolean("truncated", truncated) catch return;
    const json = o.finish() catch return;
    defer s.allocator.free(json);
    s.emitJson(.@"shell.exec_end", json, true);
}

/// Formats a completed direct shell execution as a user message for model history.
pub fn formatShellHistory(
    a: Allocator,
    command: []const u8,
    exit_code: i64,
    duration_ms: i64,
    stdout: []const u8,
    stderr: []const u8,
    timed_out: bool,
    cancelled: bool,
    truncated: bool,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.print("[User ran shell command]\n$ {s}\nexit_code: {d} ({d} ms)\n", .{ command, exit_code, duration_ms });
    if (timed_out) try w.writeAll("status: timed out\n");
    if (cancelled) try w.writeAll("status: interrupted by user\n");
    if (stdout.len > 0) try w.print("stdout:\n{s}\n", .{stdout});
    if (stderr.len > 0) try w.print("stderr:\n{s}\n", .{stderr});
    if (truncated) try w.writeAll("(output truncated)\n");
    if (stdout.len == 0 and stderr.len == 0) try w.writeAll("(no output)\n");

    return truncateToolOutput(a, try aw.toOwnedSlice(), "rerun with head/tail/rg to inspect omitted output");
}

/// Caps model-visible tool output at MAX_TOOL_OUTPUT bytes using a UTF-8-safe
/// head+tail window with an actionable recovery hint when content is omitted.
fn truncateToolOutput(a: Allocator, out: []u8, recovery_hint: []const u8) ![]u8 {
    if (out.len <= MAX_TOOL_OUTPUT) return out;
    defer a.free(out);
    const head_budget = (MAX_TOOL_OUTPUT * 2) / 3;
    const tail_budget = MAX_TOOL_OUTPUT - head_budget;
    const head_len = utf8Floor(out, head_budget);
    const tail_start = utf8Ceil(out, out.len -| tail_budget);
    if (tail_start <= head_len) return a.dupe(u8, out);
    const omitted = tail_start - head_len;
    return std.fmt.allocPrint(a, "{s}\n...({d} bytes omitted; showing head+tail — {s})...\n{s}", .{
        out[0..head_len],
        omitted,
        recovery_hint,
        out[tail_start..],
    });
}

/// Largest cut point <= `max` that does not fall inside a UTF-8 sequence.
fn utf8Floor(s: []const u8, max: usize) usize {
    if (s.len <= max) return s.len;
    var n = max;
    // Back off over continuation bytes (at most 3 for valid UTF-8).
    while (n > 0 and max - n < 3 and (s[n] & 0xC0) == 0x80) n -= 1;
    return n;
}

/// Smallest cut point >= `min` that does not fall inside a UTF-8 sequence.
fn utf8Ceil(s: []const u8, min: usize) usize {
    if (min >= s.len) return s.len;
    var n = min;
    while (n < s.len and n - min < 3 and (s[n] & 0xC0) == 0x80) n += 1;
    return n;
}

/// Runs a user-submitted shell command directly in the workspace, streaming output
/// to clients, appending the result to conversation history, and triggering an LLM
/// turn when the command completes without cancellation.
pub fn runShellBody(s: *Session, command: []const u8) TurnOutcome {
    const turn = Span.begin(s, .Turn, null, "Shell", null);
    return finishTurn(turn, runShellInTurn(s, command, turn.id));
}

fn runShellInTurn(s: *Session, command: []const u8, turn_id: spans.Id) TurnOutcome {
    const a = s.allocator;
    const trimmed = std.mem.trim(u8, command, " \r\n\t");
    if (trimmed.len == 0) return .completed;

    const exec_id = std.fmt.allocPrint(a, "sh-{x}-{d}", .{ @as(u64, @intCast(@max(s.rt.nowMs(), 0))), s.takeShellExecId() }) catch {
        s.emitError("Shell exec failed: OutOfMemory", .{});
        return .failed;
    };
    defer a.free(exec_id);
    const tool = Span.begin(s, .ToolExecution, turn_id, "Shell", exec_id);
    var tool_status: ?spans.Status = null;
    defer if (tool_status == null) tool.finish(.failed);

    {
        var o = frames.JsonObject.init(a) catch {
            s.emitError("Shell exec failed: OutOfMemory", .{});
            return .failed;
        };
        defer o.deinit();
        o.str("id", exec_id) catch return .failed;
        o.str("command", trimmed) catch return .failed;
        o.str("cwd", s.workspace.path) catch return .failed;
        const json = o.finish() catch return .failed;
        defer a.free(json);
        s.emitJson(.@"shell.exec_start", json, true);
    }

    var stream_ctx: ShellStreamCtx = .{ .s = s, .id = exec_id };
    const output_cb: shell.OutputCallback = .{ .ctx = &stream_ctx, .on_chunk = onShellChunk };
    const sh_bin = defaultShellBin();
    const start = std.Io.Clock.awake.now(s.rt.io);

    s.executed_code = true;
    var res = shell.run(a, s.rt.io, .{
        .argv = &.{ sh_bin, "-c", trimmed },
        .cwd = s.workspace.path,
        .timeout_ms = 120_000,
        .token = &s.turn.shell_cancel,
        .output = output_cb,
    }) catch |err| blk: {
        if (err == error.FileNotFound and !std.mem.eql(u8, sh_bin, "/bin/sh")) {
            break :blk shell.run(a, s.rt.io, .{
                .argv = &.{ "/bin/sh", "-c", trimmed },
                .cwd = s.workspace.path,
                .timeout_ms = 120_000,
                .token = &s.turn.shell_cancel,
                .output = output_cb,
            }) catch |err2| {
                const dur: i64 = @max(start.durationTo(std.Io.Clock.awake.now(s.rt.io)).toMilliseconds(), 0);
                const msg = std.fmt.allocPrint(a, "Failed to run shell command: {s}", .{@errorName(err2)}) catch "Failed to run shell command";
                defer if (msg.ptr != "Failed to run shell command".ptr) a.free(msg);
                emitShellEnd(s, exec_id, trimmed, -1, "", msg, dur, false, false, false);
                return .failed;
            };
        }
        const dur: i64 = @max(start.durationTo(std.Io.Clock.awake.now(s.rt.io)).toMilliseconds(), 0);
        const msg = std.fmt.allocPrint(a, "Failed to run shell command: {s}", .{@errorName(err)}) catch "Failed to run shell command";
        defer if (msg.ptr != "Failed to run shell command".ptr) a.free(msg);
        emitShellEnd(s, exec_id, trimmed, -1, "", msg, dur, false, false, false);
        return .failed;
    };
    defer res.deinit(a);

    const duration_ms: i64 = @max(start.durationTo(std.Io.Clock.awake.now(s.rt.io)).toMilliseconds(), 0);
    emitShellEnd(
        s,
        exec_id,
        trimmed,
        res.exit_code,
        res.stdout,
        res.stderr,
        duration_ms,
        res.timed_out,
        res.cancelled,
        res.truncated,
    );

    tool_status = if (res.cancelled) .interrupted else if (res.exit_code != 0 or res.timed_out) .failed else .completed;
    tool.finish(tool_status.?);

    const hist_text = formatShellHistory(
        a,
        trimmed,
        res.exit_code,
        duration_ms,
        res.stdout,
        res.stderr,
        res.timed_out,
        res.cancelled,
        res.truncated,
    ) catch return if (res.cancelled) .interrupted else .failed;
    defer a.free(hist_text);

    syncWindowDelta(s) catch |err| {
        s.emitError("Failed to record session update: {s}", .{@errorName(err)});
        return if (res.cancelled) .interrupted else .failed;
    };
    const item = model_io.messageItem(a, "user", hist_text) catch |err| {
        s.emitError("Failed to record shell command in history: {s}", .{@errorName(err)});
        return if (res.cancelled) .interrupted else .failed;
    };
    defer a.free(item);
    s.appendHistory(item) catch |err| {
        s.emitError("Failed to record shell command in history: {s}", .{@errorName(err)});
        return if (res.cancelled) .interrupted else .failed;
    };
    emitUsage(s, 0, null, 0);

    if (res.cancelled or s.isCancelled()) return interrupted(s);
    return runModelLoopBounded(s, null, turn_id);
}

/// Runs one user turn to completion: model → tool calls → tool outputs →
/// model ... until the model answers without calling a tool.
pub fn runTurnBody(s: *Session, prompt: []const u8) TurnOutcome {
    const turn = Span.begin(s, .Turn, null, "Prompt", null);
    return finishTurn(turn, runPrompt(s, prompt, null, turn));
}

/// A literal agent notice can be acknowledged with a clean, silent stop.
/// Initial tasks, human prompts and tool failures retain ordinary recovery.
pub fn runNotification(s: *Session, prompt: []const u8) TurnOutcome {
    s.turn.notification_only = true;
    defer s.turn.notification_only = false;
    const turn = Span.begin(s, .Turn, null, "Agent notification", null);
    if (!deliverPrefix(s)) return finishTurn(turn, .failed);
    s.emitEvent(.{ .@"user.message" = .{ .text = prompt } }, true);
    ensureSessionStartHook(s);
    return finishTurn(turn, recordAndRun(s, prompt, null, null, turn.id));
}

pub fn imageMessageItem(a: Allocator, text: []const u8, images: std.json.Value) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"role\":\"user\",\"content\":[");
    if (text.len > 0) {
        try std.json.Stringify.value(.{ .type = "input_text", .text = text }, .{}, w);
    }
    try model_io.writeImages(w, images, text.len > 0);
    try w.writeAll("]}");
    return out.toOwnedSlice();
}

fn runPrompt(s: *Session, prompt: []const u8, image_item: ?[]const u8, turn: Span) TurnOutcome {
    if (!deliverPrefix(s)) return .failed;
    @import("../session/image_replay.zig").emitUser(s, prompt, image_item);
    ensureSessionStartHook(s);

    const trimmed = std.mem.trim(u8, prompt, " \r\n\t");
    if (s.parent == null and trimmed.len > 1 and trimmed[0] == '!') {
        // `!<python>` runs code directly, bypassing the model (root sessions only).
        s.executed_code = true;
        const tool = Span.begin(s, .ToolExecution, turn.id, "python_repl", null);
        s.turn.phase.store(.tool, .release);
        defer s.turn.phase.store(.busy, .release);
        var status: spans.Status = .failed;
        defer tool.finish(status);
        defer @import("compaction.zig").finishBatch(s, turn.id, status == .completed);
        const res = s.kernel.execWithSpan(trimmed[1..], tool.id) catch |err| {
            s.emitError("PTC exec failed: {s}", .{@errorName(err)});
            return .failed;
        };
        defer s.allocator.free(res);
        s.flushNotices();
        if (s.isCancelled()) {
            status = .interrupted;
            return .interrupted;
        }
        var result = std.json.parseFromSlice(std.json.Value, s.allocator, res, .{}) catch return .failed;
        defer result.deinit();
        if (result.value == .object and (frames.getBoolField(result.value.object, "ok") orelse false)) {
            status = .completed;
            if (s.factory_cli and s.turn.factory_failed.load(.acquire)) return .failed;
            return .completed;
        }
        return .failed;
    }

    if (runUserPromptSubmitHook(s, prompt)) |reason| {
        defer s.allocator.free(reason);
        s.emitError("Blocked by UserPromptSubmit hook: {s}", .{reason});
        return .failed;
    }

    return recordAndRun(s, prompt, image_item, null, turn.id);
}

pub const LoopWake = union(enum) {
    missing,
    stop,
    after_seconds: u32,

    fn parse(line: []const u8) LoopWake {
        if (std.mem.eql(u8, line, "[LOOP_STOP]")) return .stop;
        const prefix = "[LOOP_WAIT ";
        if (!std.mem.startsWith(u8, line, prefix) or !std.mem.endsWith(u8, line, "]")) return .missing;
        const value = std.fmt.parseInt(u32, line[prefix.len .. line.len - 1], 10) catch return .missing;
        return if (value >= 60 and value <= 3600) .{ .after_seconds = value } else .missing;
    }
};

pub const ManagedTurn = union(enum) {
    goal: struct {
        token_ceiling: u64,
        signal: enum { none, complete, blocked } = .none,
    },
    self_paced: LoopWake,

    fn exhausted(self: ManagedTurn, s: *Session) bool {
        return self == .goal and s.totalTokens() >= self.goal.token_ceiling;
    }

    fn observeAnswer(self: *ManagedTurn, answer: []const u8) void {
        const text = std.mem.trimEnd(u8, answer, " \r\n\t");
        const last = if (std.mem.lastIndexOfScalar(u8, text, '\n')) |nl| text[nl + 1 ..] else text;
        switch (self.*) {
            .goal => |*g| {
                g.signal = if (std.mem.eql(u8, last, "[GOAL_COMPLETE]")) .complete else if (std.mem.eql(u8, last, "[GOAL_BLOCKED]")) .blocked else .none;
            },
            .self_paced => self.self_paced = LoopWake.parse(last),
        }
    }
};

/// A scheduled prompt always goes through the model, including prompts starting with '!'.
pub fn runManagedPrompt(s: *Session, prompt: []const u8, managed: ?*ManagedTurn) TurnOutcome {
    const turn = Span.begin(s, .Turn, null, "Scheduled prompt", null);
    if (!deliverPrefix(s)) return finishTurn(turn, .failed);
    s.emitEvent(.{ .@"user.message" = .{ .text = prompt } }, true);
    ensureSessionStartHook(s);
    return finishTurn(turn, recordAndRun(s, prompt, null, managed, turn.id));
}

fn ensureSessionStartHook(s: *Session) void {
    if (s.parent != null or s.session_start_hook_fired) return;
    s.session_start_hook_fired = true;
    const a = s.allocator;
    const source = if (s.historyItems().len == 0) "startup" else "resume";
    var o = frames.JsonObject.init(a) catch return;
    defer o.deinit();
    o.str("hook_event_name", "SessionStart") catch return;
    o.str("session_id", s.id) catch return;
    o.str("cwd", s.workspace.path) catch return;
    o.str("source", source) catch return;
    const payload = o.finish() catch return;
    defer a.free(payload);

    var out = hooks_mod.runEvent(a, s.rt.io, s.hookContext(&s.turn.shell_cancel), .SessionStart, source, &.{}, payload) catch return;
    defer out.deinit(a);
    s.emitHookRuns(.SessionStart, null, out.runs.items);
    if (out.additional_context.len > 0) s.queueNotice(out.additional_context);
}

fn runUserPromptSubmitHook(s: *Session, prompt: []const u8) ?[]u8 {
    if (s.parent != null) return null;
    const a = s.allocator;
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    const w = &aw.writer;
    w.writeAll("{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":") catch return null;
    frames.writeJsonString(w, s.id) catch return null;
    w.writeAll(",\"cwd\":") catch return null;
    frames.writeJsonString(w, s.workspace.path) catch return null;
    w.writeAll(",\"prompt\":") catch return null;
    hooks_mod.writeBoundedJsonString(w, prompt, hooks_mod.MAX_FIELD_STRING_BYTES) catch return null;
    w.writeByte('}') catch return null;

    var out = hooks_mod.runEvent(a, s.rt.io, s.hookContext(&s.turn.shell_cancel), .UserPromptSubmit, "", &.{}, aw.written()) catch return null;
    defer out.deinit(a);
    s.emitHookRuns(.UserPromptSubmit, null, out.runs.items);
    if (out.additional_context.len > 0) s.queueNotice(out.additional_context);
    if (out.decision == .block) return a.dupe(u8, out.reason) catch null;
    return null;
}

fn runStopHook(s: *Session, stop_hook_active: bool) ?[]u8 {
    const a = s.allocator;
    const last_text = s.lastTextDup() catch return null;
    defer a.free(last_text);

    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    const w = &aw.writer;
    w.writeAll("{\"hook_event_name\":\"Stop\",\"session_id\":") catch return null;
    frames.writeJsonString(w, s.id) catch return null;
    w.writeAll(",\"cwd\":") catch return null;
    frames.writeJsonString(w, s.workspace.path) catch return null;
    w.print(",\"stop_hook_active\":{s},\"last_assistant_message\":", .{if (stop_hook_active) "true" else "false"}) catch return null;
    hooks_mod.writeBoundedJsonString(w, last_text, hooks_mod.MAX_FIELD_STRING_BYTES) catch return null;
    w.writeByte('}') catch return null;

    var out = hooks_mod.runEvent(a, s.rt.io, s.hookContext(&s.turn.shell_cancel), .Stop, "", &.{}, aw.written()) catch return null;
    defer out.deinit(a);
    s.emitHookRuns(.Stop, null, out.runs.items);
    if (out.additional_context.len > 0) s.queueNotice(out.additional_context);
    if (out.decision == .block) return a.dupe(u8, out.reason) catch null;
    return null;
}

fn syncWindowDelta(s: *Session) !void {
    try skill_notices.admit(s);
    if (!s.hasFrozenInstructions()) return;
    var instr_res = try baseInstructions(s, null, false);
    defer instr_res.deinit(s.allocator);
    var win = try s.resolveWindowInstructions(&instr_res);
    defer win.deinit(s.allocator);
    if (win.delta_notice) |notice| {
        const dev_item = try model_io.messageItem(s.allocator, "developer", notice);
        defer s.allocator.free(dev_item);
        try s.appendHistory(dev_item);
    }
}

fn recordAndRun(s: *Session, prompt: []const u8, image_item: ?[]const u8, managed: ?*ManagedTurn, turn_id: spans.Id) TurnOutcome {
    syncWindowDelta(s) catch |err| {
        s.emitError("Failed to record session update: {s}", .{@errorName(err)});
        return .failed;
    };
    const user_item = image_item orelse (model_io.messageItem(s.allocator, "user", prompt) catch return .failed);
    defer if (image_item == null) s.allocator.free(user_item);
    s.appendHistory(user_item) catch |err| {
        s.emitError("Failed to record prompt: {s}", .{@errorName(err)});
        return .failed;
    };

    if (managed == null) {
        if (recall.notice(s, prompt) catch |err| blk: {
            memoryDiagnostic(s, "lookup", err);
            break :blk null;
        }) |notice| {
            defer s.allocator.free(notice);
            s.queueNotice(notice);
        }
    }
    const outcome = runModelLoopBounded(s, managed, turn_id);
    if (managed == null and outcome == .completed) recall.completed(s, prompt, turn_id) catch |err| memoryDiagnostic(s, "extraction", err);
    return outcome;
}

fn memoryDiagnostic(s: *Session, action: []const u8, err: anyerror) void {
    var buf: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "Memory {s} failed: {s}", .{ action, @errorName(err) }) catch return;
    s.emitEvent(.{ .@"system.notice" = .{ .text = text } }, true);
}

fn runSkillBody(s: *Session, name: []const u8, args: []const u8, display: []const u8, turn_id: spans.Id) TurnOutcome {
    const a = s.allocator;
    if (!deliverPrefix(s)) return .failed;
    s.emitEvent(.{ .@"user.message" = .{ .text = display } }, true);
    ensureSessionStartHook(s);

    const rules = s.copySkillVisibility(a) catch return .failed;
    defer skills_mod.freeVisibilityRules(a, rules);
    var disc = s.harness().discoverSkills(rules) catch return .failed;
    defer disc.deinit(a);

    const sk = disc.findActive(name) orelse {
        s.emitError("Skill '{s}' not found.", .{name});
        return .failed;
    };
    if (!sk.valid) {
        s.emitError("Skill '{s}' is invalid: {s}", .{ name, sk.error_msg orelse "parse error" });
        return .failed;
    }
    if (!sk.visibility.userVisible()) {
        if (sk.visibility == .model) {
            s.emitError("Skill '{s}' can only be invoked by the model.", .{name});
        } else {
            s.emitError("Skill '{s}' is disabled (visibility: {s}).", .{ name, sk.visibility.toString() });
        }
        return .failed;
    }

    const rendered = skills_mod.render(a, sk.kind, sk.body, args, sk.dir, s.id) catch return .failed;
    defer a.free(rendered);

    {
        var o = frames.JsonObject.init(a) catch return .failed;
        defer o.deinit();
        o.str("name", sk.name) catch return .failed;
        o.str("source", sk.source.toString()) catch return .failed;
        o.str("via", "user") catch return .failed;
        const json = o.finish() catch return .failed;
        defer a.free(json);
        s.emitJson(.@"skill.loaded", json, true);
    }

    if (sk.context == .fork) {
        const user_item = model_io.messageItem(a, "user", display) catch return .failed;
        defer a.free(user_item);
        s.appendHistory(user_item) catch return .failed;

        const fork_json = schedulerFor(s.rt).spawnSkillFork(s, sk.name, sk.dir, rendered, &s.turn.shell_cancel) catch |err| {
            if (err == error.Interrupted) return interrupted(s);
            s.emitError("Skill fork failed: {s}", .{@errorName(err)});
            return .failed;
        };
        defer a.free(fork_json);

        var parsed = std.json.parseFromSlice(std.json.Value, a, fork_json, .{}) catch return .failed;
        defer parsed.deinit();
        if (parsed.value != .object) return .failed;
        const ok = frames.getBoolField(parsed.value.object, "ok") orelse false;
        const result_text = frames.getStringField(parsed.value.object, "result") orelse "";
        if (result_text.len > 0) {
            const asst_item = model_io.messageItem(a, "assistant", result_text) catch return .failed;
            defer a.free(asst_item);
            s.appendHistory(asst_item) catch return .failed;
            s.setLastText(result_text);
            s.emitEvent(.{ .@"llm.text_done" = .{ .text = result_text } }, true);
        }
        return if (ok) .completed else if (s.isCancelled()) .interrupted else .failed;
    }

    var msg_w: std.Io.Writer.Allocating = .init(a);
    defer msg_w.deinit();
    msg_w.writer.print("<skill name=\"{s}\" source=\"{s}\" dir=\"{s}\" via=\"user\" invoke=\"", .{
        sk.name,
        sk.source.toString(),
        sk.dir,
    }) catch return .failed;
    session_mod.writeEscapedAttr(&msg_w.writer, display) catch return .failed;
    msg_w.writer.print("\">\n{s}\n</skill>", .{rendered}) catch return .failed;

    syncWindowDelta(s) catch |err| {
        s.emitError("Failed to record session update: {s}", .{@errorName(err)});
        return .failed;
    };
    const user_item = model_io.messageItem(a, "user", msg_w.written()) catch return .failed;
    defer a.free(user_item);
    s.appendHistory(user_item) catch |err| {
        s.emitError("Failed to record skill prompt: {s}", .{@errorName(err)});
        return .failed;
    };

    return runModelLoopBounded(s, null, turn_id);
}

/// Runs the model loop and persists how it ended as a `turn.outcome` event, so a
/// trace can tell a completed run from one that failed, was interrupted or ran
/// out of its goal budget.
fn runModelLoopBounded(s: *Session, managed: ?*ManagedTurn, turn_id: spans.Id) TurnOutcome {
    const start = reporting.begin(s);
    const started_ms = s.rt.nowMs();
    var steps: u32 = 0;
    var check: verification.Check = .{};
    var autonomous: ?Autonomous = if (s.turn.autonomous) |config|
        Autonomous.init(s.allocator, config, started_ms) catch return .failed
    else
        null;
    defer if (autonomous) |run| run.deinit(s.allocator);
    const outcome = modelLoop(s, managed, &steps, turn_id, &check, if (autonomous) |*run| run else null);
    if (autonomous) |*run| {
        run.elapsed(s.rt.nowMs());
        if (std.mem.eql(u8, run.status.reason, "running")) run.status.reason = @tagName(outcome);
    }
    var event = @import("../../core/protocol/events.zig").Outcome{
        .outcome = @tagName(outcome),
        .model_steps = steps,
        .autonomous = if (autonomous) |run| run.status else null,
        .verification = if (s.turn.gate != null) check.status else null,
        .verification_attempts = if (s.turn.gate != null) check.attempts else null,
        .duration_ms = s.rt.nowMs() - started_ms,
    };
    if (managed) |turn| switch (turn.*) {
        .goal => |goal| {
            event.goal_signal = @tagName(goal.signal);
            event.budget_exhausted = turn.exhausted(s);
        },
        .self_paced => {},
    };
    s.emitEvent(.{ .@"turn.outcome" = event }, true);
    reporting.finish(s, start, event);
    return outcome;
}

/// A clean stop can still owe the user an answer. The allowance belongs to
/// this turn, independent of transport retries and the acceptance command.
const EmptyReplyRecovery = struct {
    const max_retries = 3;
    retries: u8 = 0,
    compacted: bool = false,

    fn heavy(tokens: u64, window: u64) bool {
        return tokens >= 200_000 or (window > 0 and tokens >= window / 2);
    }

    fn next(self: *EmptyReplyRecovery, large: bool) enum { retry, compact, exhausted } {
        if (self.retries == max_retries) return .exhausted;
        self.retries += 1;
        if (large and !self.compacted) {
            self.compacted = true;
            return .compact;
        }
        return .retry;
    }
};

fn modelLoop(s: *Session, managed: ?*ManagedTurn, steps: *u32, turn_id: spans.Id, check: *verification.Check, autonomous: ?*Autonomous) TurnOutcome {
    var batch = model_routing.Batch.begin(s.historyItems());
    const launch = s.launchOptions();
    const auto_compact = if (launch) |opts| opts.auto_compaction orelse true else true;
    const auto_retry = if (launch) |opts| opts.auto_retry orelse true else true;
    defer s.turn.notification_only = false;
    steering.open(s);
    var stop_hook_blocks: u8 = 0;
    var previous: StepResult = .more;
    var empty: EmptyReplyRecovery = .{};
    var pending_commentary = false;
    if (s.turn.gate) |cmd| verification.announce(s, cmd) catch return .failed;
    while (true) {
        // Between steps every function call has its output, so queued
        // notices (e.g. a kernel revive) can be added.
        s.flushNotices();
        if (s.isCancelled()) return if (managed != null) .interrupted else interrupted(s);
        if (autonomous) |run| {
            if (run.spent(s.rt.nowMs())) {
                run.stop(s);
                return .failed;
            }
        }
        if (managed) |turn| {
            // Steering may request a new step after a provisional final answer.
            turn.observeAnswer("");
            if (turn.exhausted(s)) return .interrupted;
        }
        _ = steering.inject(s, false) orelse return .failed;
        // Recovery performs its own compaction. Do not immediately compact
        // the same input again when the summary failed or was still large.
        if (auto_compact and previous != .overflow and previous != .empty and context_budget.shouldCompact(s)) {
            @import("compaction.zig").compactHistory(s, .{ .automatic = AUTO_COMPACT_BYTES }, turn_id) catch |err| s.emitError("Automatic compaction failed: {s}", .{@errorName(err)});
            if (managed) |turn| {
                if (turn.exhausted(s)) return .interrupted;
            }
        }
        steps.* += 1;
        var label: [40]u8 = undefined;
        const step = Span.begin(s, .ModelStep, turn_id, std.fmt.bufPrint(&label, "Model step {d}", .{steps.*}) catch unreachable, null);
        const result = modelStep(s, managed, step.id, auto_compact and previous != .overflow, autonomous, &batch);
        @import("compaction.zig").finishBatch(s, turn_id, result == .more or result == .done);
        if (result == .done or result == .more or result == .commentary) {
            @import("rlm/inbox.zig").acknowledge(s) catch |err|
                s.emitError("Could not acknowledge agent message notice: {s}", .{@errorName(err)});
        }
        step.finish(switch (result) {
            .done, .more, .commentary => .completed,
            .overflow, .empty, .failed => .failed,
            .interrupted => .interrupted,
        });
        previous = result;
        if (result == .done or result == .more) pending_commentary = false;
        switch (result) {
            .empty => |large| {
                if (s.isCancelled()) return .interrupted;
                if (managed) |turn| if (turn.exhausted(s)) return .interrupted;
                if (!auto_retry) {
                    s.emitError("Model completed without a final answer or tool call. Automatic retries are disabled.", .{});
                    return .failed;
                }
                const action = empty.next(large and auto_compact);
                if (action == .exhausted) {
                    s.emitError("Model completed without a final answer or tool call after {d} empty reply retries.", .{EmptyReplyRecovery.max_retries});
                    return .failed;
                }
                var buf: [160]u8 = undefined;
                const notice = std.fmt.bufPrint(&buf, "Empty model reply. {s}Retrying the current step ({d}/{d}).", .{
                    if (action == .compact) "Compacting long context first. " else "", empty.retries, EmptyReplyRecovery.max_retries,
                }) catch unreachable;
                onRetry(s, notice);
                if (action == .compact) {
                    @import("compaction.zig").compactHistory(s, .{ .automatic = AUTO_COMPACT_BYTES }, turn_id) catch |err| {
                        if (s.isCancelled()) return .interrupted;
                        const failure = std.fmt.bufPrint(&buf, "Empty reply compaction failed ({s}). Retrying with the current history.", .{@errorName(err)}) catch return .failed;
                        s.emitEvent(.{ .@"system.notice" = .{ .text = failure } }, true);
                    };
                }
            },
            .overflow => {
                s.emitEvent(.{ .@"system.notice" = .{ .text = "Context window exceeded. Compacting before retry." } }, true);
                @import("compaction.zig").compactHistory(s, .{ .automatic = AUTO_COMPACT_BYTES }, turn_id) catch |err| {
                    if (s.isCancelled()) return .interrupted;
                    s.emitError("Context limit exceeded and compaction failed: {s}", .{@errorName(err)});
                    return .failed;
                };
            },
            .commentary => {
                if (pending_commentary) {
                    s.emitError("Model only sent progress updates without a final answer or tool call.", .{});
                    return .failed;
                }
                pending_commentary = true;
                s.queueNotice("The last response was a progress update. Continue working or send your final answer.");
            },
            .done => if (!(steering.inject(s, true) orelse return .failed)) {
                if (s.parent == null and stop_hook_blocks < 5) {
                    if (runStopHook(s, stop_hook_blocks > 0)) |reason| {
                        defer s.allocator.free(reason);
                        stop_hook_blocks += 1;
                        const cont_msg = std.fmt.allocPrint(s.allocator, "Blocked by Stop hook: {s}", .{reason}) catch return .failed;
                        defer s.allocator.free(cont_msg);
                        const item = model_io.messageItem(s.allocator, "user", cont_msg) catch return .failed;
                        defer s.allocator.free(item);
                        s.appendHistory(item) catch return .failed;
                        s.emitEvent(.{ .@"system.notice" = .{ .text = cont_msg } }, true);
                        steering.open(s);
                        continue;
                    }
                }
                if (s.turn.gate) |cmd| {
                    steering.open(s);
                    const decision = check.run(s, cmd) catch |err| {
                        s.emitError("Verification failed: {s}", .{@errorName(err)});
                        return .failed;
                    };
                    if (s.isCancelled()) return .interrupted;
                    if (decision == .failed) return .failed;
                    if (decision == .retry or (steering.inject(s, true) orelse return .failed)) continue;
                }
                if (autonomous) |run| {
                    steering.open(s);
                    const decision = run.afterAnswer(s) catch |err| {
                        if (s.isCancelled()) return .interrupted;
                        s.emitError("Autonomous evaluation failed: {s}", .{@errorName(err)});
                        return .failed;
                    };
                    if (s.isCancelled() or decision == .interrupted) return .interrupted;
                    if (decision == .failed) return .failed;
                    if (decision == .again or (steering.inject(s, true) orelse return .failed)) continue;
                }
                return .completed;
            },
            .more => {},
            .interrupted => return if (managed != null) .interrupted else interrupted(s),
            .failed => return .failed,
        }
    }
}

fn interrupted(s: *Session) TurnOutcome {
    s.flushNotices();
    s.emitEvent(.{ .@"system.notice" = .{ .text = "Interrupted by user." } }, true);
    return .interrupted;
}

const StepResult = union(enum) { done, more, commentary, empty: bool, overflow, interrupted, failed };

fn baseInstructions(s: *Session, cfg: ?llm.Config, inspect: bool) !harness_mod.InstructionsResult {
    const opts = s.launchOptions() orelse @import("../../core/protocol/launch.zig").Options{};
    var preview = if (cfg == null) try s.rt.providerSettings(opts, false) else null;
    defer if (preview) |*settings| settings.deinit(s.allocator);
    const model = if (cfg == null) try s.effectiveModelDup(s.allocator, preview.?.model) else null;
    defer if (model) |m| s.allocator.free(m);
    const provider = if (cfg) |c| c.profile orelse @tagName(c.provider) else preview.?.providerId();
    const selector = try s.allocator.print("{s}/{s}", .{ provider, model orelse cfg.?.model });
    defer s.allocator.free(selector);
    if (inspect) {
        if (try s.context.frozenPrompt(selector)) |prompt| return prompt;
    }
    const a = s.allocator;
    const mode = s.policy().getMode();
    const rules = try s.copySkillVisibility(a);
    defer skills_mod.freeVisibilityRules(a, rules);
    const mcp_index = try s.mcp.formatPromptIndex(a);
    defer a.free(mcp_index);
    return s.harness().buildInstructions(
        s.depth < s.maxDepth(),
        mode,
        s.rt.sandboxProfile(mode),
        rules,
        mcp_index,
        .{ .skill_dir_note = s.skill_dir_note, .subagent_effort = s.subagentEffort(), .selector = selector },
    );
}

pub fn instructions(s: *Session) !harness_mod.InstructionsResult {
    var result = try baseInstructions(s, null, true);
    errdefer result.deinit(s.allocator);
    try skill_notices.appendContext(s, &result.text);
    try result.breakdown.mark(s.allocator, result.text, "python_skills", "kernel imports", false);
    try refinement.appendContext(s, &result.text);
    try result.breakdown.mark(s.allocator, result.text, "refine", "continual harness", false);
    return result;
}

fn retryInstructions(ctx: ?*anyopaque, a: Allocator, base: []const u8) ![]const u8 {
    const s: *Session = @ptrCast(@alignCast(ctx.?));
    const extra = try refinement.context(a, s, false);
    return if (extra.len == 0) base else try std.mem.concat(a, u8, &.{ base, extra });
}

fn modelStep(s: *Session, managed: ?*ManagedTurn, step_id: spans.Id, allow_compact: bool, autonomous: ?*Autonomous, batch: *model_routing.Batch) StepResult {
    const a = s.allocator;
    var settings = s.llmSnapshot() catch |err| {
        s.emitError("Could not load provider credentials ({s}). Check 'pylon-agent auth status' or /login.", .{@errorName(err)});
        return .failed;
    };
    defer settings.deinit(a);
    const model_override = s.modelOverrideDup(a) catch return .failed;
    defer if (model_override) |m| a.free(m);
    var cfg = settings.config();
    if (s.launchOptions()) |opts| cfg.auto_retry = opts.auto_retry orelse true;
    if (model_override) |m| cfg.model = m;
    var media_arena = std.heap.ArenaAllocator.init(a);
    defer media_arena.deinit();
    var route = batch.forStep(media_arena.allocator(), s, cfg) catch |err| {
        s.emitError("Cannot use imageModel ({s}). Check the model's image input, allowedModels and provider credentials before resending.", .{@errorName(err)});
        return .failed;
    };
    defer route.deinit(a);
    cfg = route.cfg;
    var instr_res = baseInstructions(s, cfg, false) catch return .failed;
    defer instr_res.deinit(a);
    var win = s.resolveWindowInstructions(&instr_res) catch return .failed;
    defer win.deinit(a);
    skill_notices.appendContext(s, &win.instructions) catch return .failed;
    const base_len = win.instructions.len;
    // Keep editable entries outside the cached prefix so removal and rollback take
    // effect on the very next model call, including in an already open session.
    refinement.appendContext(s, &win.instructions) catch |err| {
        s.emitError("Cannot load continual harness: {s}", .{@errorName(err)});
        return .failed;
    };
    {
        // Character shares only; llm.usage scales them to the reported input total.
        const prompt_chars = std.unicode.utf8CountCodepoints(win.instructions) catch win.instructions.len;
        const counts = instr_res.breakdown.charCounts(prompt_chars);
        const schema_chars = std.unicode.utf8CountCodepoints(@import("../llm/responses.zig").PTC_TOOL_SCHEMA_JSON) catch 0;
        s.context.setPromptChars(counts.system, counts.tools + schema_chars);
    }
    if (win.delta_notice) |notice| {
        const dev_item = model_io.messageItem(a, "developer", notice) catch return .failed;
        defer a.free(dev_item);
        s.appendHistory(dev_item) catch return .failed;
    }

    var mcp_diags = s.workspace.mcp.copyDiagnostics(a) catch std.ArrayList([]u8).empty;
    defer {
        for (mcp_diags.items) |d| a.free(d);
        mcp_diags.deinit(a);
    }
    var all_diags: std.ArrayList([]const u8) = .empty;
    defer all_diags.deinit(a);
    for (instr_res.diagnostics.items) |d| all_diags.append(a, d) catch {};
    for (mcp_diags.items) |d| all_diags.append(a, d) catch {};
    s.syncDiagnostics(all_diags.items);

    const started_ms = s.rt.nowMs();
    s.turn.phase.store(.model, .release);
    defer s.turn.phase.store(.busy, .release);
    const request_items = model_io.projectMedia(media_arena.allocator(), route, s.historyItems()) catch |err| {
        s.emitError("Cannot prepare media for this provider ({s}).", .{@errorName(err)});
        return .failed;
    };
    var quota_reset_ms: u32 = 0;
    const semantic = @import("semantic_edges.zig");
    var identity = semantic.request(s, false);
    var outcome = llm.stream(a, s.rt.io, cfg, .{
        .instructions = win.instructions,
        .output_schema = s.turn.schema,
        .web_search = s.turn.search,
        .items = request_items,
    }, .{
        .ctx = s,
        .on_reasoning = onReasoning,
        .on_search = onSearch,
        .on_text = onText,
        .on_retry = onRetry,
        .on_retry_progress = onRetryProgress,
        .retry_instructions = .{ .base = win.instructions[0..base_len], .refresh = retryInstructions },
        .codex_socket = &s.turn.codex_socket,
        .on_failed_usage = onFailedUsage,
        .session_id = s.id,
        .failover_home = s.rt.paths.home_dir,
        .semantic = &identity,
        .quota_reset_ms = &quota_reset_ms,
    }, &s.turn.cancel) catch |err| {
        if (err == error.Cancelled) return .interrupted;
        s.emitError("LLM request failed: {s}", .{@errorName(err)});
        return .failed;
    };
    defer outcome.deinit(a);

    const r = switch (outcome) {
        .failed => |msg| {
            if (quota_reset_ms > 0) {
                const parked = @import("provider_park.zig").park(s, cfg, quota_reset_ms) catch |err| blk: {
                    s.emitError("Could not schedule a quota retry ({s}).", .{@errorName(err)});
                    break :blk false;
                };
                if (parked) return .failed;
            }
            if (allow_compact and s.historyItems().len > 1 and
                (std.mem.indexOf(u8, msg, "context_length_exceeded") != null or
                    std.mem.indexOf(u8, msg, "model_context_window_exceeded") != null or
                    std.mem.indexOf(u8, msg, "prompt is too long") != null or
                    std.mem.indexOf(u8, msg, "exceeds the context window") != null)) return .overflow;
            s.emitEvent(.{ .@"error" = .{ .message = msg } }, true);
            return .failed;
        },
        .ok => |*r| r,
    };

    semantic.finish(s, &identity);
    const served = r.usageConfig(cfg);
    context_budget.observe(s, served, r, win.instructions);
    const charged = s.addUsage(served, r.meter());
    if (autonomous) |run| run.account(r.input_tokens orelse 0, r.output_tokens orelse 0, r.cache_read_tokens orelse 0);
    const limits = context_budget.limits(served, s.rt.paths.environ_map);
    emitUsage(s, limits.threshold, charged, s.rt.nowMs() - started_ms);
    const reply = r.reply();
    // Account for the attempt, but never put its empty assistant message or
    // opaque reasoning in the retry input or a compaction summary.
    if (reply == .empty) {
        if (s.turn.notification_only and !s.isCancelled()) return .done;
        const input = r.input_tokens orelse (context_budget.estimatedTokens(s, cfg) catch 0);
        return .{ .empty = EmptyReplyRecovery.heavy(input +| (r.output_tokens orelse 0), limits.window) };
    }
    if (reply == .missing_tool_result) {
        s.emitError("Model stopped after tool activity without an answer or a usable call. The request was not retried to avoid repeating the tool.", .{});
        return .failed;
    }
    if (r.reasoning.len > 0) s.emitEvent(.{ .@"llm.reasoning_done" = .{ .text = r.reasoning } }, true);
    if (r.native_history) |item| s.appendHistory(item) catch return .failed;
    if (r.text.len > 0) {
        const item = model_io.messageItem(a, "assistant", r.text) catch return .failed;
        defer a.free(item);
        s.appendHistory(item) catch return .failed;
        if (reply == .answer) s.setLastText(r.text);
        s.emitEvent(.{ .@"llm.text_done" = .{ .text = r.text } }, true);
    }
    if (reply != .tool) {
        if (reply == .continuation) return .more;
        if (reply == .commentary) return .commentary;
        if (managed) |turn| turn.observeAnswer(r.text);
        return .done;
    }
    const tokens_spent = if (managed) |turn| turn.exhausted(s) else false;
    s.turn.phase.store(.tool, .release);

    // Record every call first so each one is paired with an output below,
    // even when the turn is interrupted halfway (the API rejects orphans).
    for (r.calls.items) |call| {
        const item = model_io.functionCallItem(a, call) catch return .failed;
        defer a.free(item);
        s.appendHistory(item) catch return .failed;
    }
    var was_interrupted = false;
    var ended = false;
    for (r.calls.items) |call| {
        s.turn.end_cell.store(false, .release);
        const tool = Span.begin(s, .ToolExecution, step_id, call.name, call.call_id);
        var status: spans.Status = .skipped;
        defer tool.finish(status);
        var images: ?[]u8 = null;
        defer if (images) |data| a.free(data);
        const output = if (was_interrupted or s.isCancelled()) blk: {
            was_interrupted = true;
            status = .interrupted;
            break :blk skipCall(s, call, "interrupted", "Not executed: the user interrupted the turn.") catch return .failed;
        } else if (autonomous != null and autonomous.?.spent(s.rt.nowMs()))
            skipCall(s, call, "budget_exhausted", "Not executed: autonomous budget exhausted.") catch return .failed
        else if (tokens_spent)
            skipCall(s, call, "budget_exhausted", "Not executed: goal token budget exhausted.") catch return .failed
        else
            executeCall(s, call, tool.id, &status, &images, served.provider == .google and !route.block) catch |err| blk: {
                status = if (s.isCancelled()) .interrupted else .failed;
                const msg = std.fmt.allocPrint(a, "Tool execution failed: {s}", .{@errorName(err)}) catch return .failed;
                recordSkipped(s, call, "error", msg);
                break :blk msg;
            };
        defer a.free(output);
        if (status == .completed and s.turn.end_cell.swap(false, .acq_rel)) ended = true;
        const item = model_io.toolOutput(a, call.call_id, output, images) catch return .failed;
        defer a.free(item);
        if (images != null) batch.toolOutput(item);
        s.appendHistory(item) catch return .failed;
    }
    s.flushSkillInjections();
    if (was_interrupted or s.isCancelled()) return .interrupted;
    return if (ended) .done else .more;
}

fn onFailedUsage(ctx: ?*anyopaque, cfg: llm.Config, counts: llm.Meter) void {
    const s: *Session = @ptrCast(@alignCast(ctx.?));
    emitUsage(s, context_budget.limits(cfg, s.rt.paths.environ_map).threshold, s.addUsage(cfg, counts), 0);
}

fn onRetryProgress(ctx: ?*anyopaque, progress: llm.RetryProgress) void {
    const s: *Session = @ptrCast(@alignCast(ctx.?));
    s.emitEvent(.{ .@"llm.retry" = progress }, false);
}

fn onRetry(ctx: ?*anyopaque, notice: []const u8) void {
    const s: *Session = @ptrCast(@alignCast(ctx.?));
    s.emitEvent(.{ .@"system.notice" = .{ .text = notice, .reset_stream = true } }, true);
}

fn onSearch(ctx: ?*anyopaque, notice: []const u8) void {
    const s: *Session = @ptrCast(@alignCast(ctx.?));
    s.emitEvent(.{ .@"search.activity" = .{ .text = notice } }, true);
}

fn onReasoning(ctx: ?*anyopaque, delta: []const u8) void {
    const s: *Session = @ptrCast(@alignCast(ctx.?));
    s.emitEvent(.{ .@"llm.reasoning_delta" = .{ .delta = delta } }, false);
}

fn onText(ctx: ?*anyopaque, delta: []const u8) void {
    const s: *Session = @ptrCast(@alignCast(ctx.?));
    s.emitEvent(.{ .@"llm.text_delta" = .{ .delta = delta } }, false);
}

fn emitUsage(s: *Session, threshold: u64, row: ?@import("../llm/pricing.zig").Record, elapsed_ms: i64) void {
    var scratch = std.heap.ArenaAllocator.init(s.allocator);
    defer scratch.deinit();
    const usage = s.context.usageDetails(scratch.allocator()) catch return;
    s.emitEvent(.{ .@"llm.usage" = .{
        .billing = usage.billing,
        .provider = if (row) |r| r.provider else null,
        .model = if (row) |r| r.model else null,
        .service_tier = if (row) |r| @tagName(r.service_tier) else null,
        .price_source = if (row) |r| @tagName(r.price_source) else null,
        .cost_usd = if (row) |r| r.cost_usd else null,
        .input_tokens = if (row) |r| @intCast(r.input_tokens orelse 0) else 0,
        .output_tokens = if (row) |r| @intCast(r.output_tokens orelse 0) else 0,
        .elapsed_ms = elapsed_ms,
        .cache_read_tokens = if (row != null and row.?.cache_read_tokens != null) @intCast(row.?.cache_read_tokens.?) else null,
        .cache_creation_tokens = if (row != null and row.?.cache_creation_tokens != null) @intCast(row.?.cache_creation_tokens.?) else null,
        .cache_write_1h_tokens = if (row != null and row.?.cache_write_1h_tokens != null) @intCast(row.?.cache_write_1h_tokens.?) else null,
        .total_tokens = @intCast(usage.input_tokens + usage.output_tokens),
        .total_input_tokens = @intCast(usage.input_tokens),
        .total_output_tokens = @intCast(usage.output_tokens),
        .total_cache_read_tokens = @intCast(usage.cache_read_tokens),
        .total_cache_creation_tokens = @intCast(usage.cache_creation_tokens),
        .cache_reported = usage.cache_reported,
        .prefix_frozen = usage.prefix_frozen,
        .history_bytes = @intCast(s.historyBytes()),
        .compact_threshold = AUTO_COMPACT_BYTES,
        .context_input_tokens = if (usage.last_input) |n| @intCast(n) else null,
        .compact_threshold_tokens = @intCast(threshold),
        .context_breakdown = s.context.contextBreakdown(),
    } }, false);
}

/// Executes one model function call and renders its result as text.
/// Persists a model tool call that never reached the kernel as a `tool.skipped`
/// event. Such calls emit no `ptc.exec_*` events, so without this a trace would
/// not show rejected, malformed or interrupted calls at all.
fn recordSkipped(s: *Session, call: llm.FunctionCall, reason: []const u8, detail: []const u8) void {
    const a = s.allocator;
    var o = frames.JsonObject.init(a) catch return;
    defer o.deinit();
    o.str("call_id", call.call_id) catch return;
    o.str("tool", call.name) catch return;
    o.str("reason", reason) catch return;
    o.str("detail", journal.utf8Prefix(detail, MAX_SKIPPED_DETAIL)) catch return;
    if (std.json.parseFromSlice(std.json.Value, a, call.arguments, .{})) |parsed| {
        defer parsed.deinit();
        if (parsed.value == .object) {
            if (frames.getStringField(parsed.value.object, "code")) |code| o.str("code", code) catch return;
        }
    } else |_| {
        o.str("arguments", journal.utf8Prefix(call.arguments, MAX_SKIPPED_DETAIL)) catch return;
    }
    const json = o.finish() catch return;
    defer a.free(json);
    s.emitJson(.@"tool.skipped", json, true);
}

fn skipCall(s: *Session, call: llm.FunctionCall, reason: []const u8, output: []const u8) ![]u8 {
    recordSkipped(s, call, reason, output);
    return s.allocator.dupe(u8, output);
}

fn executeCall(s: *Session, call: llm.FunctionCall, tool_id: spans.Id, status: *spans.Status, images: *?[]u8, native_video: bool) ![]u8 {
    if (s.parent != null) _ = s.child_tool_uses.fetchAdd(1, .monotonic);
    const a = s.allocator;
    if (!std.mem.eql(u8, call.name, "python_repl")) {
        const msg = try std.fmt.allocPrint(a, "Unknown tool `{s}`. The only tool is python_repl.", .{call.name});
        recordSkipped(s, call, "unknown_tool", msg);
        return msg;
    }
    var parsed = std.json.parseFromSlice(std.json.Value, a, call.arguments, .{}) catch
        return skipCall(s, call, "invalid_arguments", "Invalid arguments: expected JSON object {\"code\": \"...\"}.");
    defer parsed.deinit();
    const code = if (parsed.value == .object) frames.getStringField(parsed.value.object, "code") else null;
    const code_str = code orelse return skipCall(s, call, "invalid_arguments", "Invalid arguments: missing string field `code`.");

    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var input = tool_use.Invocation.Arguments{ .value = parsed.value.object };
    return tool_use.ToolPipeline.run(.{ .session = s, .token = &s.turn.shell_cancel, .name = call.name, .input = &input }, scratch.allocator(), CellExecutor{
        .call = call,
        .requested_code = code_str,
        .images = images,
        .native_video = native_video,
        .tool_id = tool_id,
        .status = status,
    });
}

const CellExecutor = struct {
    call: llm.FunctionCall,
    requested_code: []const u8,
    images: *?[]u8,
    native_video: bool,
    tool_id: spans.Id,
    status: *spans.Status,

    pub const Result = []u8;

    pub fn blocked(self: CellExecutor, inv: tool_use.Invocation, reason: []const u8) !Result {
        return skipCall(inv.session, self.call, "hook_blocked", reason);
    }

    pub fn execute(self: CellExecutor, inv: tool_use.Invocation, post: *?tool_use.ToolPipeline.Response) !Result {
        const s = inv.session;
        const a = s.allocator;
        const effective_code = frames.getStringField(inv.input.value, "code") orelse self.requested_code;

        // Outside the sandbox a cell can do anything, so it is approved first
        // (by the auto-mode reviewer or the user).
        const sandboxed = s.rt.sandboxProfile(s.policy().getMode()) != .none;
        const gate = s.requestApproval(.{ .effect = .cell, .inside = true, .kind = "ptc.exec", .command = effective_code, .sandboxed = sandboxed }) catch |err| switch (err) {
            error.Interrupted => {
                self.status.* = .interrupted;
                return skipCall(s, self.call, "interrupted", "Not executed: the user interrupted the turn.");
            },
            else => return err,
        };
        switch (gate) {
            .allowed => {},
            .rejected => |msg| {
                defer a.free(msg);
                recordSkipped(s, self.call, "rejected", msg);
                return std.fmt.allocPrint(a, "[error] Not executed.\nerror:\n{s}\n", .{msg});
            },
        }

        s.executed_code = true;
        const result_json = try s.kernel.execWithMedia(effective_code, self.tool_id, self.native_video);
        defer a.free(result_json);
        const out_text = try formatCell(a, result_json, self.images);

        const exec_ok = blk: {
            var rp = std.json.parseFromSlice(@import("../../core/protocol/tool_events.zig").ExecEnd, a, result_json, .{ .ignore_unknown_fields = true }) catch break :blk false;
            defer rp.deinit();
            break :blk rp.value.ok;
        };
        self.status.* = if (s.isCancelled()) .interrupted else if (exec_ok) .completed else .failed;
        post.* = .{ .ok = exec_ok, .output = out_text };
        return out_text;
    }
};

/// Formats an `exec_result` frame as the text the model sees.
pub fn renderExecResult(a: Allocator, result_json: []const u8) ![]u8 {
    return formatCell(a, result_json, null);
}

fn formatCell(a: Allocator, result_json: []const u8, images: ?*?[]u8) ![]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, a, result_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return a.dupe(u8, result_json);
    const obj = parsed.value.object;
    const ok = frames.getBoolField(obj, "ok") orelse false;
    const duration = frames.getIntField(obj, "duration_ms") orelse 0;
    const stdout = frames.getStringField(obj, "stdout") orelse "";
    const stderr = frames.getStringField(obj, "stderr") orelse "";
    const err_text = frames.getStringField(obj, "error") orelse "";
    const value = frames.getStringField(obj, "value") orelse "";
    const subprocess = frames.getStringField(obj, "subprocess_output") orelse "";
    if (images) |dest| if (obj.get("display_images")) |list| {
        var blocks: std.Io.Writer.Allocating = .init(a);
        defer blocks.deinit();
        try model_io.writeImages(&blocks.writer, list, true);
        dest.* = try blocks.toOwnedSlice();
    };
    const truncated = frames.getBoolField(obj, "truncated") orelse false;

    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.print("[{s}] ({d} ms)\n", .{ if (ok) "ok" else "error", duration });
    if (stdout.len > 0) try w.print("stdout:\n{s}\n", .{stdout});
    if (stderr.len > 0) try w.print("stderr:\n{s}\n", .{stderr});
    if (value.len > 0) try w.print("value: {s}\n", .{value});
    if (subprocess.len > 0) try w.print("subprocess output (child processes writing to the terminal):\n{s}\n", .{subprocess});
    if (err_text.len > 0) try w.print("error:\n{s}\n", .{err_text});
    if (truncated) try w.writeAll("(output truncated; the full text is in the variable `_last_overflow_output`)\n");
    if (stdout.len == 0 and stderr.len == 0 and value.len == 0 and err_text.len == 0 and subprocess.len == 0) try w.writeAll("(no output)\n");

    return truncateToolOutput(a, try aw.toOwnedSlice(), "inspect _last_overflow_output or filter/slice in python_repl");
}

// ------------------------------------------------------------ refine

/// Thread entry for `/refine`; caller holds `s.tryBegin()`.
pub fn refineThread(s: *Session, global: bool, focus: []u8) void {
    defer s.end();
    defer s.allocator.free(focus);
    const turn = Span.begin(s, .Turn, null, "Refine", null);
    var status: spans.Status = .completed;
    defer turn.finish(status);
    refine(s, turn.id, if (global) .global else .local, focus) catch |err| {
        status = spans.errorStatus(err);
        switch (err) {
            error.Cancelled => s.emitEvent(.{ .@"system.notice" = .{ .text = "Refine interrupted." } }, false),
            error.ModelFailed => {},
            else => s.emitError("Refine failed: {s}", .{@errorName(err)}),
        }
    };
}

fn refine(s: *Session, turn_id: spans.Id, scope: RefineScope, focus: []const u8) !void {
    const a = s.allocator;
    const history = s.historyItems();
    if (history.len == 0) {
        s.emitEvent(.{ .@"system.notice" = .{ .text = "No conversation to learn from yet." } }, false);
        return;
    }
    // Feed the most recent ~60KB of the transcript.
    var start = history.len;
    var bytes: usize = 0;
    while (start > 0) {
        const item = history[start - 1];
        const size = if (llm.isNativeHistory(item)) 0 else item.len;
        if (bytes + size >= 60 * 1024) break;
        start -= 1;
        bytes += size;
    }
    var transcript: std.Io.Writer.Allocating = .init(a);
    defer transcript.deinit();
    try transcript.writer.writeAll("Transcript (JSON items, oldest first):\n");
    for (history[start..]) |h| {
        if (llm.isNativeHistory(h)) continue;
        try transcript.writer.writeAll(h);
        try transcript.writer.writeByte('\n');
    }
    const memory = try s.workspace.harness.readMemory();
    defer a.free(memory);
    try transcript.writer.print("\nCurrent user memory:\n{s}\n", .{memory});
    const rules = try s.copySkillVisibility(a);
    defer skills_mod.freeVisibilityRules(a, rules);
    var disc = try s.harness().discoverSkills(rules);
    defer disc.deinit(a);
    try transcript.writer.writeAll("\nExisting skills:\n");
    for (disc.skills.items) |sk| {
        if (sk.shadowed_by == null) try transcript.writer.print("- {s}: {s}\n", .{ sk.name, sk.description });
    }

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try transcript.writer.writeAll(try refinement.context(arena.allocator(), s, true));
    try transcript.writer.print("\nRequested refinement scope: {s}\n", .{@tagName(scope)});
    if (focus.len != 0) {
        try transcript.writer.print("\n<user_refine_instructions>\n{s}\n</user_refine_instructions>\n", .{focus});
    }
    const request = try model_io.messageItem(a, "user", transcript.written());
    defer a.free(request);
    var answer = try model_io.complete(s, refinement.instructions, &.{request}, false, turn_id, "Refine harness");
    defer answer.deinit(a);

    var dropped: std.ArrayList([]u8) = .empty;
    defer {
        for (dropped.items) |d| a.free(d);
        dropped.deinit(a);
    }
    var props = try parseProposals(s, scope, answer.text, &dropped);
    errdefer {
        for (props.items) |*p| p.deinit(a);
        props.deinit(a);
    }
    if (dropped.items.len > 0) {
        var msg_w: std.Io.Writer.Allocating = .init(a);
        defer msg_w.deinit();
        try msg_w.writer.writeAll("Dropped invalid /refine proposal(s): ");
        for (dropped.items, 0..) |d, idx| {
            if (idx > 0) try msg_w.writer.writeAll("; ");
            try msg_w.writer.writeAll(d);
        }
        s.emitEvent(.{ .@"system.notice" = .{ .text = msg_w.written() } }, false);
    }
    const json = try refinement.json(arena.allocator(), props.items);
    s.storeProposals(props);
    s.emitJson(.@"harness.refine_proposal", json, false);
}

fn parseProposals(s: *Session, scope: RefineScope, answer: []const u8, dropped: *std.ArrayList([]u8)) !std.ArrayList(refinement.Proposal) {
    const a = s.allocator;
    var out: std.ArrayList(refinement.Proposal) = .empty;
    errdefer {
        for (out.items) |*p| p.deinit(a);
        out.deinit(a);
    }
    const open = std.mem.indexOfScalar(u8, answer, '{') orelse return error.InvalidRefineResponse;
    const close = std.mem.lastIndexOfScalar(u8, answer, '}') orelse return error.InvalidRefineResponse;
    if (close < open) return error.InvalidRefineResponse;
    var parsed = std.json.parseFromSlice(std.json.Value, a, answer[open .. close + 1], .{}) catch return error.InvalidRefineResponse;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidRefineResponse;
    if (parsed.value.object.get("edits")) |edits| return refinement.structured(s, scope, parsed.value, edits, dropped);
    // Compatibility with existing file-based responses. They have no scope selector.
    if (scope == .global) return error.ExpectedScopedEdits;
    const list = parsed.value.object.get("proposals") orelse return error.InvalidRefineResponse;
    if (list != .array) return error.InvalidRefineResponse;

    for (list.array.items) |item| {
        if (item != .object) continue;
        const o = item.object;
        const kind_s = frames.getStringField(o, "kind") orelse continue;
        const content = frames.getStringField(o, "content") orelse continue;
        const kind: harness_mod.ProposalKind = if (std.ascii.eqlIgnoreCase(kind_s, "skill")) .skill else if (std.ascii.eqlIgnoreCase(kind_s, "memory")) .memory else if (std.ascii.eqlIgnoreCase(kind_s, "prompt")) .prompt else if (std.ascii.eqlIgnoreCase(kind_s, "subagent")) .subagent else continue;
        const name = frames.getStringField(o, "name") orelse "";
        if (kind != .memory and !skills_mod.isValidSkillName(name)) {
            try dropped.append(a, try a.dupe(u8, "invalid capability name"));
            continue;
        }
        if (kind == .subagent) {
            var doc = skills_mod.parseSkillDocument(a, name, content, .{ .require_frontmatter = true });
            defer doc.deinit(a);
            if (doc != .ok or doc.ok.context != .fork) {
                try dropped.append(a, try std.fmt.allocPrint(a, "{s}: subagent requires context: fork", .{name}));
                continue;
            }
        }
        if (kind == .skill or kind == .subagent) {
            if (try s.workspace.harness.validateSkillProposal(name, content)) |reason| {
                defer a.free(reason);
                try dropped.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ if (name.len > 0) name else "(unnamed)", reason }));
                continue;
            }
        }
        const id = try @import("../extensibility/harness/continual.zig").uid(a, s.rt.io, "ref-");
        defer a.free(id);
        try out.ensureUnusedCapacity(a, 1);
        out.appendAssumeCapacity(.{ .file = try s.workspace.harness.makeProposal(id, kind, name, frames.getStringField(o, "reason") orelse "", content) });
    }
    return out;
}

test "empty reply recovery retries three times with at most one heavy-context compaction" {
    try std.testing.expect(!EmptyReplyRecovery.heavy(63_999, 128_000));
    try std.testing.expect(EmptyReplyRecovery.heavy(64_000, 128_000));
    try std.testing.expect(!EmptyReplyRecovery.heavy(199_999, 0));
    try std.testing.expect(EmptyReplyRecovery.heavy(200_000, 1_000_000));
    var recovery: EmptyReplyRecovery = .{};
    try std.testing.expectEqual(.retry, recovery.next(false));
    try std.testing.expectEqual(.compact, recovery.next(true));
    try std.testing.expectEqual(.retry, recovery.next(true));
    try std.testing.expectEqual(.exhausted, recovery.next(true));
}

test "renderExecResult formats output for the model" {
    const alloc = std.testing.allocator;
    const out = try renderExecResult(alloc,
        \\{"type":"exec_result","id":"x","ok":false,"duration_ms":5,"stdout":"hi\n","error":"Traceback: boom","truncated":true}
    );
    defer alloc.free(out);
    try std.testing.expect(std.mem.startsWith(u8, out, "[error] (5 ms)\nstdout:\nhi\n"));
    try std.testing.expect(std.mem.indexOf(u8, out, "Traceback: boom") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "_last_overflow_output") != null);
}

test "formatShellHistory captures command, status, streams, and truncation" {
    const alloc = std.testing.allocator;
    const out = try formatShellHistory(alloc, "git status", 1, 42, "M a.txt\n", "warn\n", false, true, false);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "[User ran shell command]\n$ git status\nexit_code: 1 (42 ms)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "status: interrupted by user\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "stdout:\nM a.txt\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "stderr:\nwarn\n") != null);

    const big = try alloc.alloc(u8, MAX_TOOL_OUTPUT + 512);
    defer alloc.free(big);
    @memset(big, 'x');
    @memcpy(big[big.len - 12 ..], "TAIL_MARKER!");
    const clamped = try formatShellHistory(alloc, "cat big", 0, 10, big, "", false, false, true);
    defer alloc.free(clamped);
    try std.testing.expect(clamped.len <= MAX_TOOL_OUTPUT + 160);
    try std.testing.expect(std.mem.indexOf(u8, clamped, "showing head+tail") != null);
    try std.testing.expect(std.mem.indexOf(u8, clamped, "rerun with head/tail/rg") != null);
    try std.testing.expect(std.mem.endsWith(u8, clamped, "TAIL_MARKER!\n(output truncated)\n"));
}

test "utf8Floor and utf8Ceil never cut inside a multibyte character" {
    const s = "ab中文"; // 'a' 'b' then two 3-byte characters
    try std.testing.expectEqual(@as(usize, 2), utf8Floor(s, 2));
    try std.testing.expectEqual(@as(usize, 2), utf8Floor(s, 3));
    try std.testing.expectEqual(@as(usize, 2), utf8Floor(s, 4));
    try std.testing.expectEqual(@as(usize, 5), utf8Floor(s, 5));
    try std.testing.expectEqual(s.len, utf8Floor(s, 100));
    try std.testing.expectEqual(@as(usize, 2), utf8Ceil(s, 2));
    try std.testing.expectEqual(@as(usize, 5), utf8Ceil(s, 3));
    try std.testing.expectEqual(@as(usize, 5), utf8Ceil(s, 4));
    try std.testing.expectEqual(@as(usize, 5), utf8Ceil(s, 5));
}
