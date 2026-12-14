//! Non-interactive turns and local Factory workflows. The acceptance boundary
//! separates replay from this turn, and completion waits for the daemon handoff.
const std = @import("std");
const core = @import("../shared/client.zig");
const wire = @import("../../core/protocol/wire.zig");
const factory = @import("streaming_factory.zig");
const files = @import("session_files.zig");
const autonomous = @import("autonomous.zig");
const AutonomousConfig = @import("../../core/protocol/autonomous.zig").Config;
const Ctx = core.Context;
const Value = std.json.Value;
const eq = core.eq;

pub const effort_usage = "--subagent-effort requires off, low, medium or high";
pub const effort_new_session = "--subagent-effort only applies to a new interactive or exec session";

pub fn run(ctx: *Ctx, args: []const []const u8) !u8 {
    if (args.len > 0 and eq(args[0], "factory")) return factoryCommand(ctx, args[1..]);
    const opts = parseWithLaunch(ctx.allocator, if (args.len > 0) args[1..] else args, ctx.autonomous) catch |err| return ctx.fail(switch (err) {
        error.InvalidAutonomousOption => autonomous.usage,
        error.SessionConflict => "Select one session to resume",
        error.InvalidSubagentEffort => effort_usage,
        error.MissingValue => "Option requires a value",
        error.UnknownOption => "Unknown headless option",
        else => return err,
    });
    if (opts.gate != null and opts.autonomous != null) return ctx.fail("Use --autonomous-gate instead of --gate with autonomous mode.");
    ctx.autonomous = opts.autonomous;
    if (opts.subagent_effort) |level| ctx.subagent_effort = level;
    if (ctx.subagent_effort != null and opts.session != null) return ctx.fail(effort_new_session);
    const from_stdin = (opts.words.len == 1 and eq(opts.words[0], "-")) or
        (opts.words.len == 0 and !try std.Io.File.stdin().isTty(ctx.io));
    const prompt = if (from_stdin) try core.readStdin(ctx) else try std.mem.join(ctx.allocator, " ", opts.words);
    if (std.mem.trim(u8, prompt, " \t\r\n").len == 0) return ctx.fail("Provide a prompt as an argument or on stdin");
    const schema: ?Value = if (opts.schema) |file| blk: {
        const raw = try std.Io.Dir.cwd().readFileAlloc(ctx.io, try core.path(ctx, file), ctx.allocator, .limited(4 * 1024 * 1024));
        const value = std.json.parseFromSliceLeaky(Value, ctx.allocator, raw, .{}) catch return ctx.fail("Output schema must be valid JSON");
        if (value != .object) return ctx.fail("Output schema must be a JSON object");
        break :blk value;
    } else null;
    const turn_options: TurnOptions = .{ .gate = opts.gate, .session = opts.session, .fork = opts.fork, .jsonl = opts.jsonl, .schema = schema, .output = opts.output, .search = opts.search or eq(ctx.env.get("PYLON_WEB_SEARCH") orelse "", "1") };
    if (opts.ephemeral or ctx.no_session) {
        if (opts.session != null) return ctx.fail("--ephemeral starts a new session and cannot resume a saved one");
        return privateTurn(ctx, prompt, turn_options);
    }
    return (try turn(ctx, prompt, turn_options)).code;
}

// A one-shot daemon shares configuration but never opens the user's session store.
fn privateTurn(ctx: *Ctx, prompt: []const u8, options: TurnOptions) !u8 {
    const cwd = std.Io.Dir.cwd();
    const dir = try ctx.allocator.print("/tmp/pylon-{s}", .{try core.uuid(ctx)});
    try cwd.createDir(ctx.io, dir, .fromMode(0o700));
    defer cwd.deleteTree(ctx.io, dir) catch |err| std.log.warn("Could not remove temporary state: {s}", .{@errorName(err)});
    var local = ctx.*;
    local.private_daemon = true;
    local.paths.socket = try ctx.allocator.print("{s}/d.sock", .{dir});
    var child = try std.process.spawn(ctx.io, .{
        .argv = &.{ ctx.paths.binary, "--home", ctx.paths.home, "--workspace", ctx.paths.workspace, "--python-script", ctx.paths.python, "--temporary-state", dir, "--socket", local.paths.socket },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .environ_map = ctx.env,
        .pgid = 0,
    });
    defer {
        std.posix.kill(child.id.?, .TERM) catch {};
        _ = child.wait(ctx.io) catch {};
    }
    return (try turn(&local, prompt, options)).code;
}

const HeadlessOptions = struct {
    autonomous: ?AutonomousConfig = null,
    ephemeral: bool = false,
    gate: ?[]const u8 = null,
    schema: ?[]const u8 = null,
    output: ?[]const u8 = null,
    search: bool = false,
    session: ?[]const u8 = null,
    fork: bool = false,
    subagent_effort: ?core.SubagentEffort = null,
    jsonl: bool = false,
    words: []const []const u8,
};

fn parseHeadless(a: std.mem.Allocator, args: []const []const u8) !HeadlessOptions {
    return parseWithLaunch(a, args, null);
}

fn parseWithLaunch(a: std.mem.Allocator, args: []const []const u8, launch: ?AutonomousConfig) !HeadlessOptions {
    var result: HeadlessOptions = .{ .words = &.{}, .autonomous = launch };
    var words: std.ArrayList([]const u8) = .empty;
    var selected: u4 = 0;
    var positional = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!positional and eq(arg, "--")) {
            positional = true;
        } else if (!positional and autonomous.isOption(arg)) {
            i += (try autonomous.consume(a, &result.autonomous, args[i..])) - 1;
        } else if (!positional and (eq(arg, "-p") or eq(arg, "--print"))) {
            // --mode json -p PROMPT already selected the headless runner.
            continue;
        } else if (!positional and eq(arg, "--ephemeral")) {
            result.ephemeral = true;
        } else if (!positional and eq(arg, "--search")) {
            result.search = true;
        } else if (!positional and eq(arg, "--subagent-effort")) {
            i += 1;
            if (i == args.len) return error.InvalidSubagentEffort;
            result.subagent_effort = std.meta.stringToEnum(core.SubagentEffort, args[i]) orelse return error.InvalidSubagentEffort;
        } else if (!positional and (eq(arg, "--gate") or eq(arg, "--output-schema") or eq(arg, "-o") or eq(arg, "--output-last-message"))) {
            i += 1;
            if (i == args.len or args[i].len == 0) return error.MissingValue;
            if (eq(arg, "--gate")) result.gate = args[i] else if (eq(arg, "--output-schema")) result.schema = args[i] else result.output = args[i];
        } else if (!positional and (eq(arg, "--jsonl") or eq(arg, "--json"))) {
            result.jsonl = true;
        } else if (!positional and (eq(arg, "--continue") or eq(arg, "-c"))) {
            selected |= 4;
            result.session = "latest";
        } else if (!positional and eq(arg, "--fork")) {
            selected |= 8;
            i += 1;
            if (i >= args.len or args[i].len == 0 or args[i][0] == '-') return error.MissingValue;
            result.fork = true;
            result.session = args[i];
        } else if (!positional and (eq(arg, "--session") or eq(arg, "--resume") or eq(arg, "-r"))) {
            selected |= if (eq(arg, "--session")) @as(u3, 1) else 2;
            i += 1;
            if (i >= args.len or (args[i].len > 1 and args[i][0] == '-')) return error.MissingValue;
            result.session = args[i];
        } else if (!positional and (std.mem.startsWith(u8, arg, "--session=") or std.mem.startsWith(u8, arg, "--resume="))) {
            selected |= if (std.mem.startsWith(u8, arg, "--session=")) @as(u3, 1) else 2;
            result.session = arg[std.mem.indexOfScalar(u8, arg, '=').? + 1 ..];
        } else if (!positional and std.mem.startsWith(u8, arg, "-r") and arg.len > 2) {
            selected |= 2;
            result.session = arg[2..];
        } else if (!positional and std.mem.startsWith(u8, arg, "-") and !eq(arg, "-")) {
            return error.UnknownOption;
        } else try words.append(a, arg);
    }
    if (@popCount(selected) > 1) return error.SessionConflict;
    result.words = try words.toOwnedSlice(a);
    return result;
}

var interrupted = std.atomic.Value(bool).init(false);
fn onInterrupt(_: std.posix.SIG) callconv(.c) void {
    interrupted.store(true, .release);
}

const TurnOptions = struct { gate: ?[]const u8 = null, schema: ?Value = null, output: ?[]const u8 = null, search: bool = false, session: ?[]const u8 = null, fork: bool = false, jsonl: bool = false, factory: bool = false };
const TurnResult = struct { code: u8, session_id: []const u8, report: ?Value = null };

fn cloneValue(a: std.mem.Allocator, value: Value) !Value {
    const encoded = try core.stringify(a, value);
    defer a.free(encoded);
    return std.json.parseFromSliceLeaky(Value, a, encoded, .{ .allocate = .alloc_always });
}

/// Pure state transition, also used by the sequence tests below.
const TurnState = struct {
    accepted: bool = false,
    released: bool = false,
    answer: []const u8 = "",
    outcome: ?[]const u8 = null,
    error_message: []const u8 = "",
    report: ?Value = null,

    fn observe(self: *TurnState, event: Value) bool {
        return self.observeAlloc(null, event) catch unreachable;
    }

    fn observeAlloc(self: *TurnState, owned: ?std.mem.Allocator, event: Value) !bool {
        const kind = core.text(event, "type");
        const p = core.field(event, "payload");
        if (eq(kind, "daemon.status")) self.released = eq(core.text(p, "state"), "idle") or self.outcome != null;
        if (self.outcome != null) return false;
        if (eq(kind, "llm.usage")) self.answer = "";
        if (eq(kind, "llm.text_done")) {
            const txt = core.text(p, "text");
            self.answer = if (owned) |a| try a.dupe(u8, txt) else txt;
        }
        if (eq(kind, "turn.finished")) {
            const out = core.text(p, "outcome");
            self.outcome = if (owned) |a| try a.dupe(u8, out) else out;
        }
        if (eq(kind, "error")) {
            const msg = core.text(p, "message");
            self.error_message = if (owned) |a| try a.dupe(u8, msg) else msg;
        }
        if (eq(kind, "factory.report")) {
            self.report = if (owned) |a| try cloneValue(a, p) else p;
        }
        return true;
    }
};

fn turn(ctx: *Ctx, prompt: []const u8, opts: TurnOptions) !TurnResult {
    const path = if (opts.session != null and files.isPath(opts.session.?)) try files.sourcePath(ctx, opts.session.?, !opts.fork) else null;
    var conn = try ctx.connect();
    defer conn.deinit();
    var id_to_open = opts.session;
    if (path) |source| {
        const imported = try files.importFile(&conn, source, !opts.fork, null);
        id_to_open = core.text(core.field(imported, "payload"), "session_id");
    } else if (opts.fork) {
        const forked = try files.forkIntoWorkspace(&conn, opts.session.?, null, null);
        id_to_open = core.text(core.field(forked, "payload"), "session_id");
    }
    const snapshot = try conn.snapshot(id_to_open, opts.factory);
    const p = (try wire.decodeEvent(ctx.allocator, .@"session.snapshot", core.field(snapshot, "payload"))).@"session.snapshot";
    if (opts.factory and !p.factory_cli) return ctx.fail("Restart pylond with a version that supports Factory CLI");
    if (ctx.subagent_effort != null and p.subagent_effort != ctx.subagent_effort) return ctx.fail("Restart pylond to use --subagent-effort");
    const id = p.session_id;
    if (p.busy) return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Session {s} is busy", .{id}));
    const trimmed = std.mem.trim(u8, prompt, " \t\r\n");
    const direct = ctx.autonomous == null and opts.gate == null and opts.schema == null and !opts.search and p.parent_id == null and trimmed.len > 1 and trimmed[0] == '!';
    if (opts.factory) try ctx.err(try std.fmt.allocPrint(ctx.allocator, "Factory session: {s}\n", .{id}));
    if (opts.jsonl) try jsonLine(ctx, snapshot);

    interrupted.store(false, .release);
    var old: std.posix.Sigaction = undefined;
    const act: std.posix.Sigaction = .{ .handler = .{ .handler = onInterrupt }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &act, &old);
    defer std.posix.sigaction(.INT, &old, null);
    var sent_interrupt = false;
    var state: TurnState = .{};
    var pending: std.ArrayList(Value) = .empty;
    var approvals = factory.Approvals.init(ctx, opts.factory and try std.Io.File.stdin().isTty(ctx.io) and try std.Io.File.stderr().isTty(ctx.io));
    defer approvals.deinit();
    if (opts.gate != null and !p.turn_gate) return ctx.fail("Restart pylond to use --gate");
    if (ctx.autonomous != null and !p.turn_autonomous) return ctx.fail("Restart pylond to use --autonomous");
    const turn_options = opts.schema != null or opts.search or opts.gate != null or ctx.autonomous != null;
    if (turn_options and !p.turn_options) return ctx.fail("Restart pylond to use structured output or web search");
    try conn.sendCommand(.{ .@"prompt.submit" = .{ .text = prompt, .literal = turn_options, .output_schema = opts.schema, .web_search = opts.search, .gate = opts.gate, .autonomous = ctx.autonomous } });
    var frame_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer frame_arena.deinit();
    while (!(state.accepted and state.released)) {
        _ = frame_arena.reset(.retain_capacity);
        if (interrupted.load(.acquire)) {
            approvals.cancel();
            if (state.accepted and state.outcome == null and !sent_interrupt) {
                try conn.sendCommand(.{ .@"stream.interrupt" = .{} });
                sent_interrupt = true;
            }
        }
        try approvals.poll(&conn);
        const event = try conn.nextAlloc(frame_arena.allocator(), 50) orelse continue;
        const kind = core.text(event, "type");
        if (eq(kind, "error") and core.integer(event, "seq") == 0) return ctx.fail(try ctx.allocator.dupe(u8, core.text(core.field(event, "payload"), "message")));
        if (!eq(core.text(event, "session_id"), id)) continue;
        if (eq(kind, "turn.accepted")) {
            state.accepted = true;
            if (opts.jsonl) try jsonLine(ctx, event);
            for (pending.items) |frame| try consume(frame_arena.allocator(), ctx, &conn, &state, &approvals, frame, opts.jsonl, direct);
            pending.clearRetainingCapacity();
        } else if (core.integer(event, "seq") > 0) {
            if (state.accepted) try consume(frame_arena.allocator(), ctx, &conn, &state, &approvals, event, opts.jsonl, direct) else try pending.append(ctx.allocator, try cloneValue(ctx.allocator, event));
        }
    }
    const code: u8 = blk: {
        if (interrupted.load(.acquire) or eq(state.outcome orelse "", "interrupted")) break :blk 130;
        const failed = eq(state.outcome orelse "", "failed");
        if (failed and (ctx.autonomous == null or state.answer.len == 0)) {
            if (state.error_message.len == 0 and state.report == null) try ctx.err("Turn failed\n");
            break :blk 1;
        }
        if (!failed and !eq(state.outcome orelse "", "completed")) return ctx.fail("Missing turn outcome. Restart pylond with this installation.");
        if (!failed) {
            if (opts.schema != null) _ = std.json.parseFromSliceLeaky(Value, ctx.allocator, state.answer, .{}) catch return ctx.fail("Provider did not return a JSON answer");
            if (opts.output) |file| try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = try core.path(ctx, file), .data = state.answer });
        }
        if (!opts.jsonl and state.answer.len > 0) {
            try ctx.out(state.answer);
            if (!std.mem.endsWith(u8, state.answer, "\n")) try ctx.out("\n");
        }
        break :blk if (failed) 1 else 0;
    };
    return .{ .code = code, .session_id = id, .report = state.report };
}

fn consume(scratch: std.mem.Allocator, ctx: *Ctx, conn: *core.Connection, state: *TurnState, approvals: *factory.Approvals, event: Value, jsonl: bool, direct: bool) !void {
    if (!try state.observeAlloc(ctx.allocator, event)) return;
    if (jsonl) try jsonLine(ctx, event);
    const kind = core.text(event, "type");
    const p = core.field(event, "payload");
    if (eq(kind, "ptc.exec_end") and direct) {
        const cell = (wire.decodeEvent(scratch, .@"ptc.exec_end", p) catch |err| switch (err) {
            error.OutOfMemory => return err,
            // A legacy id or variable descriptor need not be understood to show cell output.
            else => wire.EventPayload{ .@"ptc.exec_end" = .{
                .stdout = core.text(p, "stdout"),
                .subprocess_output = core.text(p, "subprocess_output"),
                .stderr = core.text(p, "stderr"),
                .ok = if (core.field(p, "ok") == .bool) core.boolean(p, "ok") else null,
                .@"error" = core.text(p, "error"),
            } },
        }).@"ptc.exec_end";
        if (!jsonl) {
            try ctx.out(cell.stdout);
            try ctx.out(cell.subprocess_output);
            try ctx.err(cell.stderr);
        }
        const message = cell.@"error" orelse "";
        if (cell.ok == false and message.len > 0) {
            state.error_message = try ctx.allocator.dupe(u8, message);
            try ctx.err(state.error_message);
            try ctx.err("\n");
        }
    } else if (eq(kind, "system.notice") and !jsonl and (core.boolean(p, "reset_stream") or std.mem.startsWith(u8, core.text(p, "text"), "Verification "))) {
        try ctx.err(core.text(p, "text"));
        try ctx.err("\n");
    } else if (eq(kind, "search.activity") and !jsonl) {
        try ctx.err(core.text(p, "text"));
        try ctx.err("\n");
    } else if (eq(kind, "error")) {
        try ctx.err(state.error_message);
        try ctx.err("\n");
    } else if (eq(kind, "question.request")) {
        try conn.sendCommand(.{ .@"question.resolve" = .{ .call_id = core.text(p, "call_id"), .answer = null } });
        try ctx.err("Question cancelled in headless mode\n");
    } else if (eq(kind, "approval.request")) try approvals.request(conn, p);
}

fn jsonLine(ctx: *Ctx, value: anytype) !void {
    try ctx.out(try core.stringify(ctx.allocator, value));
    try ctx.out("\n");
}

fn factoryCommand(ctx: *Ctx, args: []const []const u8) !u8 {
    const opts = try factory.parse(ctx, args);
    if (opts.help) {
        try ctx.out(factory.help ++ "\n");
        return 0;
    }
    if (@import("factory_runs.zig").accepts(opts.command)) return @import("factory_runs.zig").run(ctx, opts);
    if (factory.isLibraryCommand(opts.command)) return factory.libraryCommand(ctx, opts);
    const request = try factory.request(ctx, opts);
    if (eq(opts.command, "list")) {
        const library = try factory.validate(ctx, request);
        try factory.printLibrary(ctx, library, opts.json);
        return 0;
    }
    if (eq(opts.command, "validate")) {
        const plan = try factory.validate(ctx, request);
        try factory.printPlan(ctx, plan, opts.json);
        return 0;
    }
    const result = try turn(ctx, try factory.prompt(ctx.allocator, request), .{ .factory = true });
    if (result.code == 130) return result.code;
    const report = result.report orelse {
        if (result.code != 0) return result.code;
        return ctx.fail("Factory finished without a report");
    };
    try factory.printReport(ctx, report, result.session_id, opts.json);
    return if (eq(core.text(report, "status"), "done")) result.code else 1;
}

test {
    _ = factory;
    _ = autonomous;
}

test "headless options preserve words and select exactly one resume source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const opts = try parseHeadless(a, &.{ "--jsonl", "--session=id", "one", "--", "-two" });
    try std.testing.expect(opts.jsonl);
    try std.testing.expectEqualStrings("id", opts.session.?);
    try std.testing.expectEqualSlices([]const u8, &.{ "one", "-two" }, opts.words);
    try std.testing.expectError(error.SessionConflict, parseHeadless(a, &.{ "-r", "id", "-c" }));
    const forked = try parseHeadless(a, &.{ "--fork", "prime file.jsonl", "next" });
    try std.testing.expect(forked.fork);
    try std.testing.expectEqualStrings("prime file.jsonl", forked.session.?);
    try std.testing.expectError(error.SessionConflict, parseHeadless(a, &.{ "--fork", "id", "--resume", "other" }));
    try std.testing.expectError(error.MissingValue, parseHeadless(a, &.{"--fork"}));
    try std.testing.expectError(error.MissingValue, parseHeadless(a, &.{"--session"}));
    try std.testing.expectError(error.MissingValue, parseHeadless(a, &.{ "--session", "--jsonl" }));
    try std.testing.expectError(error.MissingValue, parseHeadless(a, &.{ "-r", "-c" }));
    try std.testing.expectEqualStrings("-id", (try parseHeadless(a, &.{"--session=-id"})).session.?);
    try std.testing.expectEqualStrings("-", (try parseHeadless(a, &.{ "--session", "-" })).session.?);
    try std.testing.expectError(error.UnknownOption, parseHeadless(a, &.{"--unknown"}));
}

test "subagent effort parses all four levels and respects literal prompt text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (std.enums.values(core.SubagentEffort)) |level| {
        const opts = try parseHeadless(a, &.{ "--jsonl", "--subagent-effort", @tagName(level), "hello" });
        try std.testing.expectEqual(level, opts.subagent_effort.?);
        try std.testing.expectEqualStrings("hello", opts.words[0]);
    }
    const raw = try parseHeadless(a, &.{ "--", "--subagent-effort", "high" });
    try std.testing.expect(raw.subagent_effort == null);
    try std.testing.expectEqualStrings("--subagent-effort", raw.words[0]);
    try std.testing.expectError(error.InvalidSubagentEffort, parseHeadless(a, &.{"--subagent-effort"}));
    try std.testing.expectError(error.InvalidSubagentEffort, parseHeadless(a, &.{ "--subagent-effort", "xhigh" }));
}

test "headless completion waits for idle or queued handoff and ignores next turn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var state: TurnState = .{};
    const events = [_][]const u8{
        "{\"type\":\"llm.text_done\",\"payload\":{\"text\":\"intermediate\"}}",
        "{\"type\":\"llm.usage\",\"payload\":{}}",
        "{\"type\":\"llm.text_done\",\"payload\":{\"text\":\"final\"}}",
        "{\"type\":\"turn.finished\",\"payload\":{\"outcome\":\"completed\"}}",
        "{\"type\":\"daemon.status\",\"payload\":{\"state\":\"running\"}}",
        "{\"type\":\"llm.text_done\",\"payload\":{\"text\":\"queued turn\"}}",
    };
    for (events, 0..) |line, i| {
        const ev = try std.json.parseFromSliceLeaky(Value, arena.allocator(), line, .{});
        _ = state.observe(ev);
        try std.testing.expectEqual(i >= 4, state.released);
    }
    try std.testing.expectEqualStrings("final", state.answer);
    try std.testing.expectEqualStrings("completed", state.outcome.?);
}

test "autonomous flags combine before and after print and respect the separator" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parseWithLaunch(arena.allocator(), &.{
        "--jsonl",                        "-p",                      "fix",                          "--autonomous-gate", "test -e done",
        "--autonomous-max-continuations", "4",                       "--autonomous-gate-timeout-ms", "100",               "--autonomous-timeout-ms",
        "300",                            "--autonomous-max-tokens", "4000",                         "--",                "--autonomous-max-turns",
    }, .{ .gates = &.{"true"} });
    const cfg = parsed.autonomous.?;
    try std.testing.expectEqual(2, cfg.gates.len);
    try std.testing.expectEqualStrings("test -e done", cfg.gates[1]);
    try std.testing.expectEqual(4, cfg.max_continuations);
    try std.testing.expectEqual(100, cfg.gate_timeout_ms);
    try std.testing.expectEqual(300, cfg.timeout_ms);
    try std.testing.expectEqual(4000, cfg.max_tokens);
    try std.testing.expectEqualStrings("--autonomous-max-turns", parsed.words[1]);
    try std.testing.expect(parsed.jsonl);
}
