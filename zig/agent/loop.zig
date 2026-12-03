const std = @import("std");
const frames = @import("../protocol/frames.zig");
const llm = @import("../llm/responses.zig");
const tools = @import("../ptc/tools.zig");
const shell = @import("../ptc/shell.zig");
const harness_mod = @import("../harness/harness.zig");
const Session = @import("../session/session.zig").Session;
const rewind = @import("../session/rewind.zig");

const Allocator = std.mem.Allocator;

/// Hard cap on model round-trips per user turn.
pub const MAX_STEPS = 40;
/// History size (bytes of JSON items) that triggers automatic compaction.
pub const AUTO_COMPACT_BYTES = 400 * 1024;
/// Upper bound of a single tool output fed back to the model.
const MAX_TOOL_OUTPUT = 24 * 1024;

pub const TurnOutcome = enum { completed, interrupted, failed };

/// Thread entry for a user turn; the caller already holds `s.tryBegin()`.
pub fn runTurnThread(s: *Session, prompt: []u8) void {
    defer s.allocator.free(prompt);
    defer s.end();
    const checkpoint = rewind.beginTurn(s, "prompt", prompt);
    defer rewind.endTurn(s, checkpoint);
    _ = runTurnBody(s, prompt);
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

    return truncateToolOutput(a, try aw.toOwnedSlice(), "\n...(shell output truncated)\n");
}

/// Caps model-visible tool output at MAX_TOOL_OUTPUT bytes without splitting a
/// UTF-8 sequence (a split character would put invalid UTF-8 into history).
fn truncateToolOutput(a: Allocator, out: []u8, note: []const u8) ![]u8 {
    if (out.len <= MAX_TOOL_OUTPUT) return out;
    defer a.free(out);
    const keep = utf8Floor(out, MAX_TOOL_OUTPUT);
    const shrunk = try a.alloc(u8, keep + note.len);
    @memcpy(shrunk[0..keep], out[0..keep]);
    @memcpy(shrunk[keep..], note);
    return shrunk;
}

/// Largest cut point <= `max` that does not fall inside a UTF-8 sequence.
fn utf8Floor(s: []const u8, max: usize) usize {
    if (s.len <= max) return s.len;
    var n = max;
    // Back off over continuation bytes (at most 3 for valid UTF-8).
    while (n > 0 and max - n < 3 and (s[n] & 0xC0) == 0x80) n -= 1;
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

    const item = messageItem(a, "user", hist_text) catch |err| {
        s.emitError("Failed to record shell command in history: {s}", .{@errorName(err)});
        return if (res.cancelled) .interrupted else .failed;
    };
    defer a.free(item);
    s.appendHistory(item) catch |err| {
        s.emitError("Failed to record shell command in history: {s}", .{@errorName(err)});
        return if (res.cancelled) .interrupted else .failed;
    };
    emitUsage(s, 0, 0);

    if (res.cancelled or s.isCancelled()) return interrupted(s);
    return runModelLoop(s);
}

/// Runs one user turn to completion: model → tool calls → tool outputs →
/// model ... until the model answers without calling a tool.
pub fn runTurnBody(s: *Session, prompt: []const u8) TurnOutcome {
    s.emitMessage("user.message", "text", prompt, true);

    const trimmed = std.mem.trim(u8, prompt, " \r\n\t");
    if (s.parent == null and trimmed.len > 1 and trimmed[0] == '!') {
        // `!<python>` runs code directly, bypassing the model (root sessions only).
        s.executed_code = true;
        const res = s.kernel.exec(trimmed[1..]) catch |err| {
            s.emitError("PTC exec failed: {s}", .{@errorName(err)});
            return .failed;
        };
        s.allocator.free(res);
        s.flushNotices();
        return .completed;
    }

    const user_item = messageItem(s.allocator, "user", prompt) catch return .failed;
    defer s.allocator.free(user_item);
    s.appendHistory(user_item) catch |err| {
        s.emitError("Failed to record prompt: {s}", .{@errorName(err)});
        return .failed;
    };

    return runModelLoop(s);
}

fn runModelLoop(s: *Session) TurnOutcome {
    var step: usize = 0;
    while (step < MAX_STEPS) : (step += 1) {
        // Between steps every function call has its output, so queued
        // notices (e.g. a kernel revive) can be added.
        s.flushNotices();
        if (s.isCancelled()) return interrupted(s);
        if (s.historyBytes() > AUTO_COMPACT_BYTES) {
            compactHistory(s) catch |err| s.emitError("Automatic compaction failed: {s}", .{@errorName(err)});
        }
        switch (modelStep(s)) {
            .done => return .completed,
            .more => {},
            .interrupted => return interrupted(s),
            .failed => return .failed,
        }
    }
    s.emitError("Stopped after {d} model steps without a final answer.", .{MAX_STEPS});
    return .failed;
}

fn interrupted(s: *Session) TurnOutcome {
    s.emitMessage("system.notice", "text", "Interrupted by user.", true);
    return .interrupted;
}

const StepResult = enum { done, more, interrupted, failed };

fn modelStep(s: *Session) StepResult {
    const a = s.allocator;
    var settings = s.rt.llmSnapshot() catch return .failed;
    defer settings.deinit(a);
    const mode = s.policy().getMode();
    const instructions = s.workspace.harness.buildInstructions(s.depth < tools.MAX_RLM_DEPTH, mode, s.rt.sandboxProfile(mode)) catch return .failed;
    defer a.free(instructions);

    var outcome = llm.stream(a, s.rt.io, settings.config(), .{
        .instructions = instructions,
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

    s.addUsage(r.input_tokens, r.output_tokens);
    emitUsage(s, r.input_tokens, r.output_tokens);
    if (r.reasoning.len > 0) s.emitMessage("llm.reasoning_done", "text", r.reasoning, true);
    if (r.text.len > 0) {
        const item = messageItem(a, "assistant", r.text) catch return .failed;
        defer a.free(item);
        s.appendHistory(item) catch return .failed;
        s.setLastText(r.text);
        s.emitMessage("llm.text_done", "text", r.text, true);
    }
    if (r.calls.items.len == 0) return .done;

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
            break :blk a.dupe(u8, "Not executed: the user interrupted the turn.") catch return .failed;
        } else executeCall(s, call) catch |err|
            std.fmt.allocPrint(a, "Tool execution failed: {s}", .{@errorName(err)}) catch return .failed;
        defer a.free(output);
        const item = functionOutputItem(a, call.call_id, output) catch return .failed;
        defer a.free(item);
        s.appendHistory(item) catch return .failed;
    }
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

fn emitUsage(s: *Session, input: u64, output: u64) void {
    var o = frames.JsonObject.init(s.allocator) catch return;
    defer o.deinit();
    o.int("input_tokens", @intCast(input)) catch return;
    o.int("output_tokens", @intCast(output)) catch return;
    o.int("total_tokens", @intCast(s.totalTokens())) catch return;
    o.int("history_bytes", @intCast(s.historyBytes())) catch return;
    o.int("compact_threshold", AUTO_COMPACT_BYTES) catch return;
    const json = o.finish() catch return;
    defer s.allocator.free(json);
    s.emit("llm.usage", json, false);
}

/// Executes one model function call and renders its result as text.
fn executeCall(s: *Session, call: llm.FunctionCall) ![]u8 {
    const a = s.allocator;
    if (!std.mem.eql(u8, call.name, "python_repl")) {
        return std.fmt.allocPrint(a, "Unknown tool `{s}`. The only tool is python_repl.", .{call.name});
    }
    var parsed = std.json.parseFromSlice(std.json.Value, a, call.arguments, .{}) catch
        return a.dupe(u8, "Invalid arguments: expected JSON object {\"code\": \"...\"}.");
    defer parsed.deinit();
    const code = if (parsed.value == .object) frames.getStringField(parsed.value.object, "code") else null;
    const code_str = code orelse return a.dupe(u8, "Invalid arguments: missing string field `code`.");

    // Outside the sandbox a cell can do anything, so it is approved first
    // (by the auto-mode reviewer or the user).
    const sandboxed = s.rt.sandboxProfile(s.policy().getMode()) != .none;
    const gate = s.requestApproval(.{ .effect = .cell, .inside = true, .kind = "ptc.exec", .command = code_str, .sandboxed = sandboxed }) catch |err| switch (err) {
        error.Interrupted => return a.dupe(u8, "Not executed: the user interrupted the turn."),
        else => return err,
    };
    switch (gate) {
        .allowed => {},
        .rejected => |msg| {
            defer a.free(msg);
            return std.fmt.allocPrint(a, "[error] Not executed.\nerror:\n{s}\n", .{msg});
        },
    }

    s.executed_code = true;
    const result_json = try s.kernel.exec(code_str);
    defer a.free(result_json);
    return renderExecResult(a, result_json);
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

    return truncateToolOutput(a, try aw.toOwnedSlice(), "\n...(tool output truncated)\n");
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
    \\You compress coding-agent conversations. Write a dense summary of the conversation so far that lets the agent continue seamlessly:
    \\the user's goals and constraints, decisions made, files inspected or changed (with paths), important findings, Python REPL variables
    \\that hold useful state, open problems, and the next steps. Do not call tools. Output only the summary.
;

/// One-shot model call without tools; returns the owned response text.
fn complete(s: *Session, instructions: []const u8, items: []const []const u8) ![]u8 {
    const a = s.allocator;
    var settings = try s.rt.llmSnapshot();
    defer settings.deinit(a);
    var outcome = try llm.stream(a, s.rt.io, settings.config(), .{
        .instructions = instructions,
        .items = items,
        .with_tools = false,
    }, .{}, &s.cancel);
    defer outcome.deinit(a);
    switch (outcome) {
        .failed => |msg| {
            s.emitMessage("error", "message", msg, true);
            return error.ModelFailed;
        },
        .ok => |r| {
            s.addUsage(r.input_tokens, r.output_tokens);
            return a.dupe(u8, r.text);
        },
    }
}

/// Appends a model-written summary as a `compaction` entry; the history then
/// starts over from it. Caller holds the turn.
pub fn compactHistory(s: *Session) !void {
    const a = s.allocator;
    const history = s.historyItems();
    if (history.len == 0) return;
    const request = try messageItem(a, "user", "Summarize the conversation above for your own continuation.");
    defer a.free(request);
    const items = try std.mem.concat(a, []const u8, &.{ history, &.{request} });
    defer a.free(items);

    const summary = try complete(s, COMPACT_INSTRUCTIONS, items);
    defer a.free(summary);
    if (std.mem.trim(u8, summary, " \r\n\t").len == 0) return error.EmptySummary;

    try s.appendCompaction(summary);
}

/// Thread entry for `/compact`; caller holds `s.tryBegin()`.
pub fn compactThread(s: *Session) void {
    defer s.end();
    if (s.historyItems().len == 0) {
        s.emitMessage("system.notice", "text", "Nothing to compact yet.", false);
        return;
    }
    compactHistory(s) catch |err| switch (err) {
        error.Cancelled => s.emitMessage("system.notice", "text", "Compaction interrupted.", false),
        error.ModelFailed => {},
        else => s.emitError("Compaction failed: {s}", .{@errorName(err)}),
    };
}

// ------------------------------------------------------------ refine

const REFINE_INSTRUCTIONS =
    \\You improve the long-term harness of a coding agent. From the transcript, extract durable lessons:
    \\repeated corrections from the user, recurring failures and their fixes, project conventions, useful commands.
    \\Respond with JSON only, no prose and no code fences:
    \\{"proposals":[{"kind":"skill"|"memory","name":"kebab-case-skill-name (skills only)","reason":"why","content":"full new file content in Markdown"}]}
    \\A skill's content must start with a '# Title' line followed by instructions. Memory content replaces the whole user memory file,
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
    while (start > 0 and bytes + history[start - 1].len < 60 * 1024) {
        start -= 1;
        bytes += history[start].len;
    }
    var transcript: std.Io.Writer.Allocating = .init(a);
    defer transcript.deinit();
    try transcript.writer.writeAll("Transcript (JSON items, oldest first):\n");
    for (history[start..]) |h| {
        try transcript.writer.writeAll(h);
        try transcript.writer.writeByte('\n');
    }
    const memory = try s.workspace.harness.readMemory();
    defer a.free(memory);
    try transcript.writer.print("\nCurrent user memory:\n{s}\n", .{memory});
    var skills = try s.workspace.harness.discoverSkills();
    defer {
        for (skills.items) |*sk| sk.deinit(a);
        skills.deinit(a);
    }
    try transcript.writer.writeAll("\nExisting skills:\n");
    for (skills.items) |sk| try transcript.writer.print("- {s}: {s}\n", .{ sk.name, sk.description });

    const request = try messageItem(a, "user", transcript.written());
    defer a.free(request);
    const answer = try complete(s, REFINE_INSTRUCTIONS, &.{request});
    defer a.free(answer);

    var props = try parseProposals(s, answer);
    errdefer {
        for (props.items) |*p| p.deinit(a);
        props.deinit(a);
    }
    const json = try s.workspace.harness.proposalsToJson(props.items);
    defer a.free(json);
    s.storeProposals(props);
    s.emit("harness.refine_proposal", json, false);
}

fn parseProposals(s: *Session, answer: []const u8) !std.ArrayList(harness_mod.RefineProposal) {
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
        const kind: harness_mod.ProposalKind = if (std.ascii.eqlIgnoreCase(kind_s, "skill")) .skill else if (std.ascii.eqlIgnoreCase(kind_s, "memory")) .memory else continue;
        const name = frames.getStringField(o, "name") orelse "";
        if (kind == .skill and !frames.isValidSessionId(name)) continue;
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
    const clamped = try formatShellHistory(alloc, "cat big", 0, 10, big, "", false, false, true);
    defer alloc.free(clamped);
    try std.testing.expect(clamped.len <= MAX_TOOL_OUTPUT + 64);
    try std.testing.expect(std.mem.indexOf(u8, clamped, "...(shell output truncated)") != null);
}

test "utf8Floor never cuts inside a multibyte character" {
    const s = "ab中文"; // 'a' 'b' then two 3-byte characters
    try std.testing.expectEqual(@as(usize, 2), utf8Floor(s, 2));
    try std.testing.expectEqual(@as(usize, 2), utf8Floor(s, 3));
    try std.testing.expectEqual(@as(usize, 2), utf8Floor(s, 4));
    try std.testing.expectEqual(@as(usize, 5), utf8Floor(s, 5));
    try std.testing.expectEqual(s.len, utf8Floor(s, 100));
}
