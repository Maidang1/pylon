//! Non-interactive turns and local Factory workflows. The acceptance boundary
//! separates replay from this turn, and completion waits for the daemon handoff.
const std = @import("std");
const core = @import("../client.zig");
const factory = @import("streaming_factory.zig");
const Ctx = core.Context;
const Value = std.json.Value;
const eq = core.eq;

pub fn run(ctx: *Ctx, args: []const []const u8) !u8 {
    if (args.len > 0 and eq(args[0], "factory")) return factoryCommand(ctx, args[1..]);
    const opts = parseHeadless(ctx.allocator, if (args.len > 0) args[1..] else args) catch |err| return ctx.fail(switch (err) {
        error.SessionConflict => "Select one session to resume",
        error.MissingValue => "Session option requires a value",
        error.UnknownOption => "Unknown headless option",
        else => return err,
    });
    const from_stdin = (opts.words.len == 1 and eq(opts.words[0], "-")) or
        (opts.words.len == 0 and !try std.Io.File.stdin().isTty(ctx.io));
    const prompt = if (from_stdin) try core.readStdin(ctx) else try std.mem.join(ctx.allocator, " ", opts.words);
    if (std.mem.trim(u8, prompt, " \t\r\n").len == 0) return ctx.fail("Provide a prompt as an argument or on stdin");
    return (try turn(ctx, prompt, .{ .session = opts.session, .jsonl = opts.jsonl })).code;
}

const HeadlessOptions = struct {
    session: ?[]const u8 = null,
    jsonl: bool = false,
    words: []const []const u8,
};

fn parseHeadless(a: std.mem.Allocator, args: []const []const u8) !HeadlessOptions {
    var result: HeadlessOptions = .{ .words = &.{} };
    var words: std.ArrayList([]const u8) = .empty;
    var selected: u3 = 0;
    var positional = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!positional and eq(arg, "--")) {
            positional = true;
        } else if (!positional and (eq(arg, "--jsonl") or eq(arg, "--json"))) {
            result.jsonl = true;
        } else if (!positional and (eq(arg, "--continue") or eq(arg, "-c"))) {
            selected |= 4;
            result.session = "latest";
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

const TurnOptions = struct { session: ?[]const u8 = null, jsonl: bool = false, factory: bool = false };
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
    var conn = try ctx.connect();
    defer conn.deinit();
    const snapshot = try conn.snapshot(opts.session, opts.factory);
    const p = core.field(snapshot, "payload");
    if (opts.factory and !core.boolean(p, "factory_cli")) return ctx.fail("Restart pylond with a version that supports Factory CLI");
    const id = core.text(p, "session_id");
    if (core.boolean(p, "busy")) return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Session {s} is busy", .{id}));
    const trimmed = std.mem.trim(u8, prompt, " \t\r\n");
    const direct = core.field(p, "parent_id") == .null and trimmed.len > 1 and trimmed[0] == '!';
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
    try conn.send("prompt.submit", .{ .text = prompt });
    var frame_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer frame_arena.deinit();
    while (!(state.accepted and state.released)) {
        _ = frame_arena.reset(.retain_capacity);
        if (interrupted.load(.acquire)) {
            approvals.cancel();
            if (state.accepted and state.outcome == null and !sent_interrupt) {
                try conn.send("stream.interrupt", .{});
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
            for (pending.items) |frame| try consume(ctx, &conn, &state, &approvals, frame, opts.jsonl, direct);
            pending.clearRetainingCapacity();
        } else if (core.integer(event, "seq") > 0) {
            if (state.accepted) try consume(ctx, &conn, &state, &approvals, event, opts.jsonl, direct) else try pending.append(ctx.allocator, try cloneValue(ctx.allocator, event));
        }
    }
    const code: u8 = blk: {
        if (interrupted.load(.acquire) or eq(state.outcome orelse "", "interrupted")) break :blk 130;
        if (eq(state.outcome orelse "", "failed")) {
            if (state.error_message.len == 0) try ctx.err("Turn failed\n");
            break :blk 1;
        }
        if (!eq(state.outcome orelse "", "completed")) return ctx.fail("Missing turn outcome. Restart pylond with this installation.");
        if (!opts.jsonl and state.answer.len > 0) {
            try ctx.out(state.answer);
            if (!std.mem.endsWith(u8, state.answer, "\n")) try ctx.out("\n");
        }
        break :blk 0;
    };
    return .{ .code = code, .session_id = id, .report = state.report };
}

fn consume(ctx: *Ctx, conn: *core.Connection, state: *TurnState, approvals: *factory.Approvals, event: Value, jsonl: bool, direct: bool) !void {
    if (!try state.observeAlloc(ctx.allocator, event)) return;
    if (jsonl) try jsonLine(ctx, event);
    const kind = core.text(event, "type");
    const p = core.field(event, "payload");
    if (eq(kind, "ptc.exec_end") and direct) {
        if (!jsonl) {
            try ctx.out(core.text(p, "stdout"));
            try ctx.out(core.text(p, "subprocess_output"));
            try ctx.err(core.text(p, "stderr"));
        }
        if (core.field(p, "ok") == .bool and !core.boolean(p, "ok") and core.text(p, "error").len > 0) {
            state.error_message = try ctx.allocator.dupe(u8, core.text(p, "error"));
            try ctx.err(state.error_message);
            try ctx.err("\n");
        }
    } else if (eq(kind, "error")) {
        try ctx.err(state.error_message);
        try ctx.err("\n");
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
    const request = try factory.request(ctx, opts);
    if (eq(opts.command, "validate")) {
        const plan = try factory.validate(ctx, request);
        try factory.printPlan(ctx, plan, opts.json);
        return 0;
    }
    const result = try turn(ctx, try factory.prompt(ctx.allocator, request), .{ .factory = true });
    if (result.code != 0) return result.code;
    const report = result.report orelse return ctx.fail("Factory finished without a report");
    try factory.printReport(ctx, report, result.session_id, opts.json);
    return if (eq(core.text(report, "status"), "done")) 0 else 1;
}

test {
    _ = factory;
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
    try std.testing.expectError(error.MissingValue, parseHeadless(a, &.{"--session"}));
    try std.testing.expectError(error.MissingValue, parseHeadless(a, &.{ "--session", "--jsonl" }));
    try std.testing.expectError(error.MissingValue, parseHeadless(a, &.{ "-r", "-c" }));
    try std.testing.expectEqualStrings("-id", (try parseHeadless(a, &.{"--session=-id"})).session.?);
    try std.testing.expectEqualStrings("-", (try parseHeadless(a, &.{ "--session", "-" })).session.?);
    try std.testing.expectError(error.UnknownOption, parseHeadless(a, &.{"--unknown"}));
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
