const std = @import("std");
const frames = @import("../protocol/frames.zig");
const llm = @import("../llm/responses.zig");
const steering = @import("steering.zig");
const tools = @import("../ptc/tools.zig");
const shell = @import("../ptc/shell.zig");
const harness_mod = @import("../harness/harness.zig");
const skills_mod = @import("../harness/skills.zig");
const hooks_mod = @import("../hooks/hooks.zig");
const session_mod = @import("../session/session.zig");
const Session = session_mod.Session;
const rewind = @import("../session/rewind.zig");
const journal = @import("../session/journal.zig");

const Allocator = std.mem.Allocator;

/// History size (bytes of JSON items) that triggers automatic compaction.
pub const AUTO_COMPACT_BYTES = 400 * 1024;
/// Upper bound of a single tool output fed back to the model.
const MAX_TOOL_OUTPUT = 24 * 1024;
const MAX_SKILL_REINJECT_EACH = 20 * 1024;
const MAX_SKILL_REINJECT_TOTAL = 60 * 1024;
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
    defer rewind.endTurn(s, checkpoint);
    _ = runSkillBody(s, payload_ptr.name, trimmed_args, display);
}

pub const TurnOutcome = enum { completed, interrupted, failed };

/// Thread entry for a user turn; the caller already holds `s.tryBegin()`.
pub fn runTurnThread(s: *Session, prompt: []u8, image_item: ?[]u8, literal_text: bool) void {
    defer if (image_item) |item| s.allocator.free(item);
    defer s.allocator.free(prompt);
    defer s.end();
    const checkpoint = rewind.beginTurn(s, "prompt", prompt);
    const outcome = if (literal_text) blk: {
        s.emitMessage("user.message", "text", prompt, true);
        ensureSessionStartHook(s);
        if (runUserPromptSubmitHook(s, prompt)) |reason| {
            defer s.allocator.free(reason);
            s.emitError("Blocked by UserPromptSubmit hook: {s}", .{reason});
            break :blk TurnOutcome.failed;
        }
        break :blk recordAndRun(s, prompt, image_item, null);
    } else runPrompt(s, prompt, image_item);
    rewind.endTurn(s, checkpoint);
    s.emitMessage("turn.finished", "outcome", @tagName(outcome), false);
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
    ctx.s.emit("shell.output_delta", json, false);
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
    s.emit("shell.exec_end", json, true);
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
    const a = s.allocator;
    const trimmed = std.mem.trim(u8, command, " \r\n\t");
    if (trimmed.len == 0) return .completed;

    const exec_id = std.fmt.allocPrint(a, "sh-{x}-{d}", .{ @as(u64, @intCast(@max(s.rt.nowMs(), 0))), s.takeShellExecId() }) catch {
        s.emitError("Shell exec failed: OutOfMemory", .{});
        return .failed;
    };
    defer a.free(exec_id);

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
        s.emit("shell.exec_start", json, true);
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
        .token = &s.shell_cancel,
        .output = output_cb,
    }) catch |err| blk: {
        if (err == error.FileNotFound and !std.mem.eql(u8, sh_bin, "/bin/sh")) {
            break :blk shell.run(a, s.rt.io, .{
                .argv = &.{ "/bin/sh", "-c", trimmed },
                .cwd = s.workspace.path,
                .timeout_ms = 120_000,
                .token = &s.shell_cancel,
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
    const item = messageItem(a, "user", hist_text) catch |err| {
        s.emitError("Failed to record shell command in history: {s}", .{@errorName(err)});
        return if (res.cancelled) .interrupted else .failed;
    };
    defer a.free(item);
    s.appendHistory(item) catch |err| {
        s.emitError("Failed to record shell command in history: {s}", .{@errorName(err)});
        return if (res.cancelled) .interrupted else .failed;
    };
    emitUsage(s, 0, 0, null, null, 0);

    if (res.cancelled or s.isCancelled()) return interrupted(s);
    return runModelLoop(s);
}

/// Runs one user turn to completion: model → tool calls → tool outputs →
/// model ... until the model answers without calling a tool.
pub fn runTurnBody(s: *Session, prompt: []const u8) TurnOutcome {
    return runPrompt(s, prompt, null);
}

pub fn imageMessageItem(a: Allocator, text: []const u8, images: std.json.Value) ![]u8 {
    if (images != .array or images.array.items.len == 0) return error.InvalidImages;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"role\":\"user\",\"content\":[");
    if (text.len > 0) {
        try std.json.Stringify.value(.{ .type = "input_text", .text = text }, .{}, w);
        try w.writeByte(',');
    }
    for (images.array.items, 0..) |image, i| {
        if (image != .string or !std.mem.startsWith(u8, image.string, "data:image/")) return error.InvalidImage;
        if (i != 0) try w.writeByte(',');
        try std.json.Stringify.value(.{ .type = "input_image", .image_url = image.string }, .{}, w);
    }
    try w.writeAll("]}");
    return out.toOwnedSlice();
}

fn runPrompt(s: *Session, prompt: []const u8, image_item: ?[]const u8) TurnOutcome {
    s.emitMessage("user.message", "text", prompt, true);
    ensureSessionStartHook(s);

    const trimmed = std.mem.trim(u8, prompt, " \r\n\t");
    if (s.parent == null and trimmed.len > 1 and trimmed[0] == '!') {
        // `!<python>` runs code directly, bypassing the model (root sessions only).
        s.executed_code = true;
        const res = s.kernel.exec(trimmed[1..]) catch |err| {
            s.emitError("PTC exec failed: {s}", .{@errorName(err)});
            return .failed;
        };
        defer s.allocator.free(res);
        s.flushNotices();
        if (s.isCancelled()) return .interrupted;
        var result = std.json.parseFromSlice(std.json.Value, s.allocator, res, .{}) catch return .failed;
        defer result.deinit();
        return if (result.value == .object and (frames.getBoolField(result.value.object, "ok") orelse false)) .completed else .failed;
    }

    if (runUserPromptSubmitHook(s, prompt)) |reason| {
        defer s.allocator.free(reason);
        s.emitError("Blocked by UserPromptSubmit hook: {s}", .{reason});
        return .failed;
    }

    return recordAndRun(s, prompt, image_item, null);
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
    s.emitMessage("user.message", "text", prompt, true);
    ensureSessionStartHook(s);
    return recordAndRun(s, prompt, null, managed);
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

    var out = hooks_mod.runEvent(a, s.rt.io, s.hookContext(&s.shell_cancel), .SessionStart, source, &.{}, payload) catch return;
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

    var out = hooks_mod.runEvent(a, s.rt.io, s.hookContext(&s.shell_cancel), .UserPromptSubmit, "", &.{}, aw.written()) catch return null;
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

    var out = hooks_mod.runEvent(a, s.rt.io, s.hookContext(&s.shell_cancel), .Stop, "", &.{}, aw.written()) catch return null;
    defer out.deinit(a);
    s.emitHookRuns(.Stop, null, out.runs.items);
    if (out.additional_context.len > 0) s.queueNotice(out.additional_context);
    if (out.decision == .block) return a.dupe(u8, out.reason) catch null;
    return null;
}

fn syncWindowDelta(s: *Session) !void {
    if (!s.hasFrozenInstructions()) return;
    var instr_res = try instructions(s);
    defer instr_res.deinit(s.allocator);
    var win = try s.resolveWindowInstructions(&instr_res);
    defer win.deinit(s.allocator);
    if (win.delta_notice) |notice| {
        const dev_item = try messageItem(s.allocator, "developer", notice);
        defer s.allocator.free(dev_item);
        try s.appendHistory(dev_item);
    }
}

fn recordAndRun(s: *Session, prompt: []const u8, image_item: ?[]const u8, managed: ?*ManagedTurn) TurnOutcome {
    syncWindowDelta(s) catch |err| {
        s.emitError("Failed to record session update: {s}", .{@errorName(err)});
        return .failed;
    };
    const user_item = image_item orelse (messageItem(s.allocator, "user", prompt) catch return .failed);
    defer if (image_item == null) s.allocator.free(user_item);
    s.appendHistory(user_item) catch |err| {
        s.emitError("Failed to record prompt: {s}", .{@errorName(err)});
        return .failed;
    };

    return runModelLoopBounded(s, managed);
}

fn freeVisibilityRules(a: Allocator, rules: []skills_mod.VisibilityRule) void {
    for (rules) |*r| {
        var rr = r.*;
        rr.deinit(a);
    }
    a.free(rules);
}

fn runSkillBody(s: *Session, name: []const u8, args: []const u8, display: []const u8) TurnOutcome {
    const a = s.allocator;
    s.emitMessage("user.message", "text", display, true);
    ensureSessionStartHook(s);

    const rules = s.copySkillVisibility(a) catch return .failed;
    defer freeVisibilityRules(a, rules);
    var disc = s.workspace.harness.discoverSkills(rules) catch return .failed;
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
            s.emitError("该 Skill '{s}' 只供模型使用。", .{name});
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
        s.emit("skill.loaded", json, true);
    }

    if (sk.context == .fork) {
        const user_item = messageItem(a, "user", display) catch return .failed;
        defer a.free(user_item);
        s.appendHistory(user_item) catch return .failed;

        const fork_json = s.rt.scheduler.spawnSkillFork(s, sk.name, sk.dir, rendered) catch |err| {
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
            const asst_item = messageItem(a, "assistant", result_text) catch return .failed;
            defer a.free(asst_item);
            s.appendHistory(asst_item) catch return .failed;
            s.setLastText(result_text);
            s.emitMessage("llm.text_done", "text", result_text, true);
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
    const user_item = messageItem(a, "user", msg_w.written()) catch return .failed;
    defer a.free(user_item);
    s.appendHistory(user_item) catch |err| {
        s.emitError("Failed to record skill prompt: {s}", .{@errorName(err)});
        return .failed;
    };

    return runModelLoop(s);
}

fn runModelLoop(s: *Session) TurnOutcome {
    return runModelLoopBounded(s, null);
}

/// Runs the model loop and persists how it ended as a `turn.outcome` event, so a
/// trace can tell a completed run from one that failed, was interrupted or ran
/// out of its goal budget.
fn runModelLoopBounded(s: *Session, managed: ?*ManagedTurn) TurnOutcome {
    const started_ms = s.rt.nowMs();
    var steps: u32 = 0;
    const outcome = modelLoop(s, managed, &steps);
    var o = frames.JsonObject.init(s.allocator) catch return outcome;
    defer o.deinit();
    o.str("outcome", @tagName(outcome)) catch return outcome;
    o.int("model_steps", steps) catch return outcome;
    o.int("duration_ms", s.rt.nowMs() - started_ms) catch return outcome;
    if (managed) |turn| switch (turn.*) {
        .goal => |g| {
            o.str("goal_signal", @tagName(g.signal)) catch return outcome;
            o.boolean("budget_exhausted", turn.exhausted(s)) catch return outcome;
        },
        .self_paced => {},
    };
    const json = o.finish() catch return outcome;
    defer s.allocator.free(json);
    s.emit("turn.outcome", json, true);
    return outcome;
}

fn modelLoop(s: *Session, managed: ?*ManagedTurn, steps: *u32) TurnOutcome {
    steering.open(s);
    var stop_hook_blocks: u8 = 0;
    while (true) {
        // Between steps every function call has its output, so queued
        // notices (e.g. a kernel revive) can be added.
        s.flushNotices();
        if (s.isCancelled()) return if (managed != null) .interrupted else interrupted(s);
        if (managed) |turn| {
            // Steering may request a new step after a provisional final answer.
            turn.observeAnswer("");
            if (turn.exhausted(s)) return .interrupted;
        }
        if (s.historyBytes() > AUTO_COMPACT_BYTES) {
            compactHistory(s, .{ .automatic = AUTO_COMPACT_BYTES }) catch |err| s.emitError("Automatic compaction failed: {s}", .{@errorName(err)});
            if (managed) |turn| {
                if (turn.exhausted(s)) return .interrupted;
            }
        }
        _ = steering.inject(s, false) orelse return .failed;
        steps.* += 1;
        switch (modelStep(s, managed)) {
            .done => if (!(steering.inject(s, true) orelse return .failed)) {
                if (s.parent == null and stop_hook_blocks < 5) {
                    if (runStopHook(s, stop_hook_blocks > 0)) |reason| {
                        defer s.allocator.free(reason);
                        stop_hook_blocks += 1;
                        const cont_msg = std.fmt.allocPrint(s.allocator, "Blocked by Stop hook: {s}", .{reason}) catch return .failed;
                        defer s.allocator.free(cont_msg);
                        const item = messageItem(s.allocator, "user", cont_msg) catch return .failed;
                        defer s.allocator.free(item);
                        s.appendHistory(item) catch return .failed;
                        s.emitMessage("system.notice", "text", cont_msg, true);
                        continue;
                    }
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
    s.emitMessage("system.notice", "text", "Interrupted by user.", true);
    return .interrupted;
}

const StepResult = enum { done, more, interrupted, failed };

pub fn instructions(s: *Session) !harness_mod.InstructionsResult {
    const a = s.allocator;
    const mode = s.policy().getMode();
    const rules = try s.copySkillVisibility(a);
    defer freeVisibilityRules(a, rules);
    const mcp_index = try s.workspace.mcp.formatPromptIndex(a);
    defer a.free(mcp_index);
    return s.workspace.harness.buildInstructions(
        s.depth < s.maxDepth(),
        mode,
        s.rt.sandboxProfile(mode),
        rules,
        mcp_index,
        s.skill_dir_note,
    );
}

fn modelStep(s: *Session, managed: ?*ManagedTurn) StepResult {
    const a = s.allocator;
    var settings = s.rt.llmSnapshot() catch return .failed;
    defer settings.deinit(a);
    const model_override = s.modelOverrideDup(a) catch return .failed;
    defer if (model_override) |m| a.free(m);
    var cfg = settings.config();
    if (model_override) |m| cfg.model = m;
    var instr_res = instructions(s) catch return .failed;
    defer instr_res.deinit(a);
    var win = s.resolveWindowInstructions(&instr_res) catch return .failed;
    defer win.deinit(a);
    if (win.delta_notice) |notice| {
        const dev_item = messageItem(a, "developer", notice) catch return .failed;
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
    var outcome = llm.stream(a, s.rt.io, cfg, .{
        .instructions = win.instructions,
        .items = s.historyItems(),
    }, .{
        .ctx = s,
        .on_reasoning = onReasoning,
        .on_text = onText,
    }, &s.cancel) catch |err| {
        if (err == error.Cancelled) return .interrupted;
        s.emitError("LLM request failed: {s}", .{@errorName(err)});
        return .failed;
    };
    defer outcome.deinit(a);

    const r = switch (outcome) {
        .failed => |msg| {
            s.emitMessage("error", "message", msg, true);
            return .failed;
        },
        .ok => |*r| r,
    };

    s.addUsage(r.input_tokens, r.output_tokens, r.cache_read_tokens, r.cache_creation_tokens);
    emitUsage(s, r.input_tokens orelse 0, r.output_tokens orelse 0, r.cache_read_tokens, r.cache_creation_tokens, s.rt.nowMs() - started_ms);
    if (r.reasoning.len > 0) s.emitMessage("llm.reasoning_done", "text", r.reasoning, true);
    if (r.native_history) |item| s.appendHistory(item) catch return .failed;
    if (r.text.len > 0) {
        const item = messageItem(a, "assistant", r.text) catch return .failed;
        defer a.free(item);
        s.appendHistory(item) catch return .failed;
        s.setLastText(r.text);
        s.emitMessage("llm.text_done", "text", r.text, true);
    }
    if (r.calls.items.len == 0) {
        if (managed) |turn| turn.observeAnswer(r.text);
        return .done;
    }
    const tokens_spent = if (managed) |turn| turn.exhausted(s) else false;

    // Record every call first so each one is paired with an output below,
    // even when the turn is interrupted halfway (the API rejects orphans).
    for (r.calls.items) |call| {
        const item = functionCallItem(a, call) catch return .failed;
        defer a.free(item);
        s.appendHistory(item) catch return .failed;
    }
    var was_interrupted = false;
    for (r.calls.items) |call| {
        const output = if (was_interrupted or s.isCancelled()) blk: {
            was_interrupted = true;
            break :blk skipCall(s, call, "interrupted", "Not executed: the user interrupted the turn.") catch return .failed;
        } else if (tokens_spent)
            skipCall(s, call, "budget_exhausted", "Not executed: goal token budget exhausted.") catch return .failed
        else
            executeCall(s, call) catch |err| blk: {
                const msg = std.fmt.allocPrint(a, "Tool execution failed: {s}", .{@errorName(err)}) catch return .failed;
                recordSkipped(s, call, "error", msg);
                break :blk msg;
            };
        defer a.free(output);
        const item = functionOutputItem(a, call.call_id, output) catch return .failed;
        defer a.free(item);
        s.appendHistory(item) catch return .failed;
    }
    s.flushSkillInjections();
    return if (was_interrupted or s.isCancelled()) .interrupted else .more;
}

fn onReasoning(ctx: ?*anyopaque, delta: []const u8) void {
    const s: *Session = @ptrCast(@alignCast(ctx.?));
    s.emitMessage("llm.reasoning_delta", "delta", delta, false);
}

fn onText(ctx: ?*anyopaque, delta: []const u8) void {
    const s: *Session = @ptrCast(@alignCast(ctx.?));
    s.emitMessage("llm.text_delta", "delta", delta, false);
}

fn emitUsage(s: *Session, input: u64, output: u64, cache_read: ?u64, cache_creation: ?u64, elapsed_ms: i64) void {
    const usage = s.usageSnapshot();
    var o = frames.JsonObject.init(s.allocator) catch return;
    defer o.deinit();
    o.int("input_tokens", @intCast(input)) catch return;
    o.int("elapsed_ms", elapsed_ms) catch return;
    o.int("output_tokens", @intCast(output)) catch return;
    if (cache_read) |cr| o.int("cache_read_tokens", @intCast(cr)) catch return;
    if (cache_creation) |cc| o.int("cache_creation_tokens", @intCast(cc)) catch return;
    o.int("total_tokens", @intCast(usage.input_tokens + usage.output_tokens)) catch return;
    o.int("total_input_tokens", @intCast(usage.input_tokens)) catch return;
    o.int("total_output_tokens", @intCast(usage.output_tokens)) catch return;
    o.int("total_cache_read_tokens", @intCast(usage.cache_read_tokens)) catch return;
    o.int("total_cache_creation_tokens", @intCast(usage.cache_creation_tokens)) catch return;
    o.boolean("cache_reported", usage.cache_reported) catch return;
    o.boolean("prefix_frozen", usage.prefix_frozen) catch return;
    o.int("history_bytes", @intCast(s.historyBytes())) catch return;
    o.int("compact_threshold", AUTO_COMPACT_BYTES) catch return;
    const json = o.finish() catch return;
    defer s.allocator.free(json);
    s.emit("llm.usage", json, false);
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
    s.emit("tool.skipped", json, true);
}

fn skipCall(s: *Session, call: llm.FunctionCall, reason: []const u8, output: []const u8) ![]u8 {
    recordSkipped(s, call, reason, output);
    return s.allocator.dupe(u8, output);
}

fn executeCall(s: *Session, call: llm.FunctionCall) ![]u8 {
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

    var effective_code = code_str;
    var updated_parsed: ?std.json.Parsed(std.json.Value) = null;
    defer if (updated_parsed) |*up| up.deinit();
    var effective_input = parsed.value.object;

    if (hooks_mod.buildToolPayloadJson(a, .PreToolUse, s.id, s.workspace.path, "python_repl", parsed.value.object, null, null)) |payload| {
        defer a.free(payload);
        if (hooks_mod.runEvent(a, s.rt.io, s.hookContext(&s.shell_cancel), .PreToolUse, "python_repl", &.{}, payload)) |pre_val| {
            var pre = pre_val;
            defer pre.deinit(a);
            s.emitHookRuns(.PreToolUse, "python_repl", pre.runs.items);
            if (pre.decision == .block) {
                const msg = try std.fmt.allocPrint(a, "Blocked by PreToolUse hook: {s}", .{pre.reason});
                recordSkipped(s, call, "hook_blocked", msg);
                return msg;
            }
            if (pre.additional_context.len > 0) s.queueNotice(pre.additional_context);
            if (pre.updated_input_json) |uj| {
                if (std.json.parseFromSlice(std.json.Value, a, uj, .{})) |p| {
                    if (p.value == .object) {
                        updated_parsed = p;
                        effective_input = p.value.object;
                        if (frames.getStringField(p.value.object, "code")) |new_code| {
                            effective_code = new_code;
                        }
                    } else {
                        var p_mut = p;
                        p_mut.deinit();
                    }
                } else |_| {}
            }
        } else |_| {}
    } else |_| {}

    // Outside the sandbox a cell can do anything, so it is approved first
    // (by the auto-mode reviewer or the user).
    const sandboxed = s.rt.sandboxProfile(s.policy().getMode()) != .none;
    const gate = s.requestApproval(.{ .effect = .cell, .inside = true, .kind = "ptc.exec", .command = effective_code, .sandboxed = sandboxed }) catch |err| switch (err) {
        error.Interrupted => return skipCall(s, call, "interrupted", "Not executed: the user interrupted the turn."),
        else => return err,
    };
    switch (gate) {
        .allowed => {},
        .rejected => |msg| {
            defer a.free(msg);
            recordSkipped(s, call, "rejected", msg);
            return std.fmt.allocPrint(a, "[error] Not executed.\nerror:\n{s}\n", .{msg});
        },
    }

    s.executed_code = true;
    const result_json = try s.kernel.exec(effective_code);
    defer a.free(result_json);
    const out_text = try renderExecResult(a, result_json);
    errdefer a.free(out_text);

    const exec_ok = blk: {
        var rp = std.json.parseFromSlice(std.json.Value, a, result_json, .{}) catch break :blk false;
        defer rp.deinit();
        break :blk if (rp.value == .object) (frames.getBoolField(rp.value.object, "ok") orelse false) else false;
    };
    if (hooks_mod.buildToolPayloadJson(a, .PostToolUse, s.id, s.workspace.path, "python_repl", effective_input, exec_ok, out_text)) |payload| {
        defer a.free(payload);
        if (hooks_mod.runEvent(a, s.rt.io, s.hookContext(&s.shell_cancel), .PostToolUse, "python_repl", &.{}, payload)) |post_val| {
            var post = post_val;
            defer post.deinit(a);
            s.emitHookRuns(.PostToolUse, "python_repl", post.runs.items);
            if (post.additional_context.len > 0) {
                s.queueNotice(post.additional_context);
            } else if (post.decision == .block and post.reason.len > 0) {
                s.queueNotice(post.reason);
            }
        } else |_| {}
    } else |_| {}

    return out_text;
}

/// Formats an `exec_result` frame as the text the model sees.
pub fn renderExecResult(a: Allocator, result_json: []const u8) ![]u8 {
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

// ------------------------------------------------------------- items

pub fn messageItem(a: Allocator, role: []const u8, text: []const u8) ![]u8 {
    var o = try frames.JsonObject.init(a);
    defer o.deinit();
    try o.str("role", role);
    try o.str("content", text);
    return o.finish();
}

fn functionCallItem(a: Allocator, call: llm.FunctionCall) ![]u8 {
    var o = try frames.JsonObject.init(a);
    defer o.deinit();
    try o.str("type", "function_call");
    try o.str("call_id", call.call_id);
    try o.str("name", call.name);
    try o.str("arguments", call.arguments);
    return o.finish();
}

fn functionOutputItem(a: Allocator, call_id: []const u8, output: []const u8) ![]u8 {
    var o = try frames.JsonObject.init(a);
    defer o.deinit();
    try o.str("type", "function_call_output");
    try o.str("call_id", call_id);
    try o.str("output", output);
    return o.finish();
}

// ------------------------------------------------------- compaction

const COMPACT_INSTRUCTIONS =
    \\You compress coding-agent conversations. Start with a concise "## Active Constraints & User Corrections" section listing every standing user constraint, prohibition, preference, and correction (carry forward prior ones unchanged unless superseded).
    \\Then summarize goals, decisions made, files inspected or changed (with paths), important findings, Python REPL variables that hold useful state, open problems, and next steps.
    \\Note that pre-compaction details remain searchable via `harness.search_history(query)` in `python_repl`. Do not call tools. Output only the summary.
;

/// One-shot model call without tools. The caller owns the result.
fn complete(s: *Session, system_text: []const u8, items: []const []const u8, prefer_helper_model: bool) !llm.TurnResult {
    const a = s.allocator;
    var settings = try s.rt.llmSnapshot();
    defer settings.deinit(a);
    const model_override = try s.modelOverrideDup(a);
    defer if (model_override) |m| a.free(m);
    var cfg = settings.config();
    if (model_override) |m| {
        cfg.model = m;
    } else if (prefer_helper_model and settings.subagent_model.len > 0) {
        cfg.model = settings.subagent_model;
    }
    const outcome = try llm.stream(a, s.rt.io, cfg, .{
        .instructions = system_text,
        .items = items,
        .with_tools = false,
    }, .{}, &s.cancel);
    switch (outcome) {
        .failed => |msg| {
            defer a.free(msg);
            s.emitMessage("error", "message", msg, true);
            return error.ModelFailed;
        },
        .ok => |r| {
            s.addUsage(r.input_tokens, r.output_tokens, r.cache_read_tokens, r.cache_creation_tokens);
            return r;
        },
    }
}

/// Appends a model-written summary as a `compaction` entry; the history then
/// starts over from it, re-injecting recently invoked still-visible skills.
/// Caller holds the turn.
fn compactHistory(s: *Session, trigger: session_mod.CompactionTrigger) !void {
    const a = s.allocator;
    const history = s.historyItems();
    if (history.len == 0) return;

    const rules = try s.copySkillVisibility(a);
    defer freeVisibilityRules(a, rules);
    var disc = s.workspace.harness.discoverSkills(rules) catch skills_mod.DiscoveryResult{};
    defer disc.deinit(a);

    // Collect invoked skills (most-recent first), filtering to currently valid & model-visible.
    var seen_names: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = seen_names.keyIterator();
        while (it.next()) |k| a.free(k.*);
        seen_names.deinit(a);
    }
    var reinject: std.ArrayList([]u8) = .empty;
    defer {
        for (reinject.items) |m| a.free(m);
        reinject.deinit(a);
    }
    var omitted: std.ArrayList([]u8) = .empty;
    defer {
        for (omitted.items) |n| a.free(n);
        omitted.deinit(a);
    }

    var total_reinject_bytes: usize = 0;
    var i = history.len;
    while (i > 0) : (i -= 1) {
        const item_json = history[i - 1];
        if (std.mem.indexOf(u8, item_json, "\"role\":\"user\"") == null) continue;
        var p = std.json.parseFromSlice(std.json.Value, a, item_json, .{}) catch continue;
        defer p.deinit();
        if (p.value != .object) continue;
        const c = frames.getStringField(p.value.object, "content") orelse continue;
        const sm = session_mod.parseSkillMessage(c) orelse continue;
        if (seen_names.contains(sm.name)) continue;
        try seen_names.put(a, try a.dupe(u8, sm.name), {});

        const sk = disc.findActive(sm.name) orelse continue;
        if (!sk.valid or !sk.visibility.modelVisible()) continue;

        const body_slice = if (sm.body.len > MAX_SKILL_REINJECT_EACH)
            sm.body[0..utf8Floor(sm.body, MAX_SKILL_REINJECT_EACH)]
        else
            sm.body;
        const trunc_note = if (sm.body.len > MAX_SKILL_REINJECT_EACH) "\n...(truncated)" else "";
        const msg = try std.fmt.allocPrint(a, "<skill name=\"{s}\" source=\"{s}\" dir=\"{s}\">\n{s}{s}\n</skill>", .{
            sk.name,
            sk.source.toString(),
            sk.dir,
            body_slice,
            trunc_note,
        });
        if (total_reinject_bytes + msg.len <= MAX_SKILL_REINJECT_TOTAL) {
            total_reinject_bytes += msg.len;
            try reinject.append(a, msg);
        } else {
            a.free(msg);
            try omitted.append(a, try a.dupe(u8, sm.name));
        }
    }

    const focus = switch (trigger) {
        .automatic => "",
        .manual => |text| text,
    };
    const trigger_str = switch (trigger) {
        .automatic => "auto",
        .manual => "manual",
    };

    var precompact_extra: ?[]u8 = null;
    defer if (precompact_extra) |pe| a.free(pe);
    {
        var pw: std.Io.Writer.Allocating = .init(a);
        defer pw.deinit();
        const w = &pw.writer;
        if (w.writeAll("{\"hook_event_name\":\"PreCompact\",\"session_id\":")) |_| {
            if (frames.writeJsonString(w, s.id)) |_| {
                if (w.writeAll(",\"cwd\":")) |_| {
                    if (frames.writeJsonString(w, s.workspace.path)) |_| {
                        if (w.print(",\"trigger\":\"{s}\",\"custom_instructions\":", .{trigger_str})) |_| {
                            if (hooks_mod.writeBoundedJsonString(w, focus, hooks_mod.MAX_FIELD_STRING_BYTES)) |_| {
                                if (w.writeByte('}')) |_| {
                                    if (hooks_mod.runEvent(a, s.rt.io, s.hookContext(&s.shell_cancel), .PreCompact, trigger_str, &.{}, pw.written())) |pc_val| {
                                        var pc = pc_val;
                                        defer pc.deinit(a);
                                        s.emitHookRuns(.PreCompact, null, pc.runs.items);
                                        if (pc.additional_context.len > 0) {
                                            precompact_extra = a.dupe(u8, pc.additional_context) catch null;
                                        }
                                    } else |_| {}
                                } else |_| {}
                            } else |_| {}
                        } else |_| {}
                    } else |_| {}
                } else |_| {}
            } else |_| {}
        } else |_| {}
    }

    const base_req = if (focus.len == 0) "Summarize the conversation above for your own continuation." else focus;
    const req_text = if (precompact_extra) |pe|
        try std.fmt.allocPrint(a, "{s}\n\n{s}", .{ base_req, pe })
    else
        try a.dupe(u8, base_req);
    defer a.free(req_text);

    const request = try messageItem(a, "user", req_text);
    defer a.free(request);
    const items = try std.mem.concat(a, []const u8, &.{ history, &.{request} });
    defer a.free(items);

    var result = try complete(s, COMPACT_INSTRUCTIONS, items, true);
    defer result.deinit(a);
    const summary = result.text;
    if (std.mem.trim(u8, summary, " \r\n\t").len == 0) return error.EmptySummary;

    var final_summary_w: std.Io.Writer.Allocating = .init(a);
    defer final_summary_w.deinit();
    try final_summary_w.writer.writeAll(summary);
    if (omitted.items.len > 0) {
        try final_summary_w.writer.writeAll("\n\n以下 Skill 已调用但未重新加载：");
        var idx = omitted.items.len;
        while (idx > 0) : (idx -= 1) {
            if (idx < omitted.items.len) try final_summary_w.writer.writeAll(", ");
            try final_summary_w.writer.writeAll(omitted.items[idx - 1]);
        }
        try final_summary_w.writer.writeAll("，需要时重新 invoke");
    }

    try s.appendCompaction(final_summary_w.written(), trigger, result.input_tokens, result.output_tokens);

    var r_idx = reinject.items.len;
    while (r_idx > 0) : (r_idx -= 1) {
        const msg_item = try messageItem(a, "user", reinject.items[r_idx - 1]);
        defer a.free(msg_item);
        try s.appendHistory(msg_item);
    }
}

/// Thread entry for `/compact`; caller holds `s.tryBegin()`.
pub fn compactThread(s: *Session, focus: []u8) void {
    defer s.allocator.free(focus);
    defer s.end();
    if (s.historyItems().len == 0) {
        s.emitMessage("system.notice", "text", "Nothing to compact yet.", false);
        return;
    }
    compactHistory(s, .{ .manual = focus }) catch |err| switch (err) {
        error.Cancelled => s.emitMessage("system.notice", "text", "Compaction interrupted.", false),
        error.ModelFailed => {},
        else => s.emitError("Compaction failed: {s}", .{@errorName(err)}),
    };
}

/// A review sees only the supplied patch. The caller owns the main turn.
pub fn reviewThread(s: *Session, input: []u8) void {
    const a = s.allocator;
    defer a.free(input);
    defer s.end();
    const request = messageItem(a, "user", input) catch |err| {
        s.emitError("Review failed: {s}", .{@errorName(err)});
        return;
    };
    defer a.free(request);
    var answer = complete(s, "Review the supplied Git changes. Report actionable regressions with file and line evidence, highest impact first. Mark omitted or unreviewable files. If there are no findings, say so.", &.{request}, false) catch |err| {
        if (err != error.ModelFailed) s.emitError("Review failed: {s}", .{@errorName(err)});
        return;
    };
    defer answer.deinit(a);
    s.emitMessage("consult.answer", "text", answer.text, false);
}

// ------------------------------------------------------------ refine

const REFINE_INSTRUCTIONS =
    \\You improve the long-term harness of a coding agent. From the transcript, extract durable lessons:
    \\repeated corrections from the user, recurring failures and their fixes, project conventions, useful commands.
    \\Respond with JSON only, no prose and no code fences:
    \\{"proposals":[{"kind":"skill"|"memory"|"prompt"|"subagent","name":"kebab-case-skill-name (skills only)","reason":"why","content":"full new file content in Markdown"}]}
    \\A prompt is a reusable Markdown slash template. A subagent is a skill with context: fork in its frontmatter. Supply a kebab-case name for either.
    \\A skill's content MUST start with YAML frontmatter (---, `name` matching [a-z0-9-]{1,64}, and `description` <=1024 chars explaining what it does and when to use it, ---) followed by Markdown instructions. Memory content replaces the whole user memory file,
    \\so merge it with the current memory shown below. Return {"proposals":[]} if nothing is worth keeping.
;

/// Thread entry for `/refine`; caller holds `s.tryBegin()`.
pub fn refineThread(s: *Session) void {
    defer s.end();
    refine(s) catch |err| switch (err) {
        error.Cancelled => s.emitMessage("system.notice", "text", "Refine interrupted.", false),
        error.ModelFailed => {},
        else => s.emitError("Refine failed: {s}", .{@errorName(err)}),
    };
}

fn refine(s: *Session) !void {
    const a = s.allocator;
    const history = s.historyItems();
    if (history.len == 0) {
        s.emitMessage("system.notice", "text", "No conversation to learn from yet.", false);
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
    defer freeVisibilityRules(a, rules);
    var disc = try s.workspace.harness.discoverSkills(rules);
    defer disc.deinit(a);
    try transcript.writer.writeAll("\nExisting skills:\n");
    for (disc.skills.items) |sk| {
        if (sk.shadowed_by == null) try transcript.writer.print("- {s}: {s}\n", .{ sk.name, sk.description });
    }

    const request = try messageItem(a, "user", transcript.written());
    defer a.free(request);
    var answer = try complete(s, REFINE_INSTRUCTIONS, &.{request}, false);
    defer answer.deinit(a);

    var dropped: std.ArrayList([]u8) = .empty;
    defer {
        for (dropped.items) |d| a.free(d);
        dropped.deinit(a);
    }
    var props = try parseProposals(s, answer.text, &dropped);
    errdefer {
        for (props.items) |*p| p.deinit(a);
        props.deinit(a);
    }
    if (dropped.items.len > 0) {
        var msg_w: std.Io.Writer.Allocating = .init(a);
        defer msg_w.deinit();
        try msg_w.writer.writeAll("Dropped invalid /refine skill proposal(s): ");
        for (dropped.items, 0..) |d, idx| {
            if (idx > 0) try msg_w.writer.writeAll("; ");
            try msg_w.writer.writeAll(d);
        }
        s.emitMessage("system.notice", "text", msg_w.written(), false);
    }
    const json = try s.workspace.harness.proposalsToJson(props.items);
    defer a.free(json);
    s.storeProposals(props);
    s.emit("harness.refine_proposal", json, false);
}

fn parseProposals(s: *Session, answer: []const u8, dropped: *std.ArrayList([]u8)) !std.ArrayList(harness_mod.RefineProposal) {
    const a = s.allocator;
    var out: std.ArrayList(harness_mod.RefineProposal) = .empty;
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
    const list = parsed.value.object.get("proposals") orelse return out;
    if (list != .array) return error.InvalidRefineResponse;

    for (list.array.items, 0..) |item, idx| {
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
        var id_buf: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "ref-{d}", .{idx + 1});
        try out.append(a, try s.workspace.harness.makeProposal(id, kind, name, frames.getStringField(o, "reason") orelse "", content));
    }
    return out;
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
