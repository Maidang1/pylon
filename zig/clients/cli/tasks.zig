//! Durable goals and scheduled prompts for the native CLI.
const std = @import("std");
const core = @import("../shared/client.zig");
const wire = @import("../../core/protocol/wire.zig");
const parser = @import("tasks_parser.zig");
const integer_arg = @import("commands_args.zig").positiveInteger;
const trim = @import("../../core/text.zig").trim;
const eq = core.eq;
const field = core.field;
const text = core.text;

pub const help =
    \\  pylon-agent --goal OBJECTIVE [--goal-token-budget N]   Start a new goal and open its TUI
    \\  pylon-agent goal [--json] ID [status|pause|complete|clear]
    \\  pylon-agent goal [--json] ID [BUDGET] OBJECTIVE [--gate COMMAND]
    \\  pylon-agent goal [--json] ID resume [BUDGET] [--gate COMMAND]
    \\                           BUDGET: --turns N --tokens N --seconds N --max-gate N --gate-timeout N
    \\  pylon-agent schedule list [-a|--all] [AGENT] [--json]
    \\  pylon-agent schedule [--json] add AGENT <in|at|every|each> TIME -- PROMPT
    \\  pylon-agent schedule [--json] add AGENT [cron] "MIN HOUR DAY MONTH WEEKDAY" -- PROMPT (UTC)
    \\  pylon-agent schedule [--json] add AGENT @hourly|@daily|@weekly|@monthly -- PROMPT
    \\  pylon-agent schedule cancel [AGENT] JOB_ID [--json]
    \\  pylon-agent schedule [--json] pause|resume AGENT JOB_ID
    \\                           TIME: 30s, 5m, 2h or 1d; "at" takes a future ISO timestamp.
    \\  pylon-agent loop [--json] ID [INTERVAL] [PROMPT]   Add a loop (default instructions if empty)
    \\  pylon-agent loop [--json] ID "PROMPT every N minutes"
    \\  pylon-agent heartbeat [--json] ID [--steer|--follow-up] [[--every] INTERVAL] [--] PROMPT
    \\                           Steer at the next safe model step (default) or follow up when idle. Default interval 5m.
    \\  pylon-agent heartbeat [--json] ID list
    \\  pylon-agent heartbeat [--json] ID pause|resume|stop|clear [JOB_ID]
    \\  pylon-agent autonomous [--json] ID [GOAL_ARGS]   Alias for goal; "off" pauses
    \\                           ID may be "latest". Goal status and schedule list also accept trailing --json.
;
const start_usage = "Usage: pylon-agent --goal OBJECTIVE [--goal-token-budget N]";
const Start = struct { objective: []const u8, max_tokens: ?i64 = null };
fn parseStart(args: []const []const u8) !Start {
    if ((args.len != 1 and args.len != 3) or trim(args[0]).len == 0) return error.StartUsage;
    if (args.len == 3 and (!eq(args[1], "--goal-token-budget") or args[2].len == 0)) return error.StartUsage;
    return .{ .objective = args[0], .max_tokens = if (args.len == 3) try integer_arg(args[2]) else null };
}

const Invocation = struct {
    command: parser.Command,
    session: []const u8,
    args: []const u8,
    json: bool,
    include_inactive: bool = false,
    cancel_id: ?[]const u8 = null,
};
const Parsed = union(enum) { help, command: Invocation };

fn parseSchedule(a: std.mem.Allocator, args: []const []const u8, as_json: bool) !Parsed {
    const action = if (args.len == 0) "list" else args[0];
    const tail = args[@min(args.len, 1)..];
    var spec: Invocation = .{ .command = .schedule, .args = "", .session = "", .json = as_json };
    const list = eq(action, "list");
    const cancel = eq(action, "cancel") or eq(action, "delete") or eq(action, "remove");
    if (list or cancel or eq(action, "pause") or eq(action, "resume")) {
        var pos: std.ArrayList([]const u8) = .empty;
        for (tail) |arg| {
            if (eq(arg, "--json")) {
                spec.json = true;
            } else if (list and (eq(arg, "--all") or eq(arg, "-a"))) {
                spec.include_inactive = true;
            } else if (arg.len == 0 or arg[0] == '-') {
                return error.TaskUsage;
            } else try pos.append(a, arg);
        }
        const n = pos.items.len;
        if (list) {
            if (n > 1) return error.TaskUsage;
            if (n == 1) spec.session = pos.items[0];
            spec.args = "list";
        } else {
            if (n != 2 and !(cancel and n == 1)) return error.TaskUsage;
            if (n == 2) spec.session = pos.items[0];
            if (cancel) spec.cancel_id = pos.items[n - 1];
            spec.args = try std.fmt.allocPrint(a, "{s} {s}", .{ if (cancel) "cancel" else action, pos.items[n - 1] });
        }
    } else if (eq(action, "add") or eq(action, "schedule")) {
        var input: std.ArrayList([]const u8) = .empty;
        const split: ?usize = for (tail, 0..) |arg, i| {
            if (eq(arg, "--")) break i;
        } else null;
        for (tail[0 .. split orelse tail.len]) |arg| {
            if (eq(arg, "--json") and (input.items.len == 0 or split != null)) {
                spec.json = true;
                continue;
            }
            try input.append(a, arg);
        }
        if (input.items.len < 2 or input.items[0].len == 0) return error.TaskUsage;
        spec.session = input.items[0];
        const rest = input.items[1..];
        const expr = if (split != null) rest else if (rest.len >= 3) rest[0..2] else return error.TaskUsage;
        const prompt = if (split) |i| tail[i + 1 ..] else rest[2..];
        const body = trim(try std.mem.join(a, " ", prompt));
        if (body.len == 0) return error.TaskUsage;
        const normalized = try parser.scheduleExpression(a, try std.mem.join(a, " ", expr));
        spec.args = try std.fmt.allocPrint(a, "{s} {s}", .{ normalized, body });
    } else return error.TaskUsage;
    return .{ .command = spec };
}

fn parse(a: std.mem.Allocator, argv: []const []const u8) !Parsed {
    if (argv.len == 0) return error.TaskUsage;
    const command = std.meta.stringToEnum(parser.Command, argv[0]) orelse return error.TaskUsage;
    var args = argv[1..];
    var json = args.len > 0 and eq(args[0], "--json");
    if (json) args = args[1..];
    // Only status/list have an unambiguous trailing flag. Elsewhere --json is
    // objective/prompt/gate text and must reach the daemon without alteration.
    if (args.len > 0 and eq(args[args.len - 1], "--json") and
        ((command == .schedule and eq(args[0], "list")) or
            (command == .heartbeat and args.len == 3 and (eq(args[1], "status") or eq(args[1], "list"))) or
            (command == .goal and (args.len == 2 or (args.len > 1 and eq(args[1], "status"))))))
    {
        args = args[0 .. args.len - 1];
        json = true;
    }
    const schedule = command == .schedule;
    for (args) |arg| {
        if ((schedule or command == .heartbeat) and eq(arg, "--")) break;
        if (eq(arg, "--help")) return .help;
    }
    if (schedule) return parseSchedule(a, args, json);
    if (args.len == 0) return error.TaskUsage;
    const leading_mode = command == .heartbeat and @import("../shared/heartbeat.zig").mode(args[0]) != null;
    if (leading_mode and args.len < 2) return error.TaskUsage;
    const session = args[if (leading_mode) @as(usize, 1) else 0];
    if (session.len == 0) return error.TaskUsage;
    var words: std.ArrayList([]const u8) = .empty;
    if (leading_mode) {
        try words.append(a, args[0]);
        try words.appendSlice(a, args[2..]);
    } else try words.appendSlice(a, args[1..]);
    return .{ .command = .{ .command = command, .session = session, .args = try std.mem.join(a, " ", words.items), .json = json } };
}

fn taskSnapshot(conn: *core.Connection, session: ?[]const u8) !@FieldType(wire.EventPayload, "session.snapshot") {
    const restart = "This daemon needs a restart to acknowledge task commands. After active work finishes, run 'pylon-agent daemon restart' and retry.";
    // --goal creates a session to get its snapshot. Check the workspace
    // handshake first so a legacy daemon never receives session.create.
    if (session == null and !conn.supports_long_tasks_result) return conn.ctx.fail(restart);
    const snapshot = try conn.snapshot(session, false);
    const info = (try wire.decodeEvent(conn.ctx.allocator, .@"session.snapshot", field(snapshot, "payload"))).@"session.snapshot";
    if (!info.long_tasks_result) return conn.ctx.fail(restart);
    return info;
}

pub fn run(ctx: *core.Context, argv: []const []const u8) !u8 {
    if (argv.len > 0 and eq(argv[0], "--goal")) {
        const goal = parseStart(argv[1..]) catch |err| return ctx.fail(switch (err) {
            error.StartUsage => start_usage,
            error.InvalidPositiveInteger => "Token budget must be a positive integer.",
        });
        var conn = try ctx.connectOptions(.{ .restart_stale = false });
        defer conn.deinit();
        const snapshot = try taskSnapshot(&conn, null);
        const id = try core.uuid(ctx);
        try conn.sendCommand(.{ .@"goal.set" = .{ .request_id = id, .objective = trim(goal.objective), .max_tokens = goal.max_tokens } });
        _ = try wait(ctx, &conn, id);
        ctx.session_id = snapshot.session_id;
        ctx.open_tui = true;
        return 0;
    }
    const parsed = parse(ctx.allocator, argv) catch |err| switch (err) {
        error.TaskUsage => return ctx.fail(help),
        error.IntervalTooShort => return ctx.fail("Recurring interval must be at least 10 seconds."),
        else => return err,
    };
    if (parsed == .help) {
        try ctx.print("{s}\n", .{help});
        return 0;
    }
    const command = parsed.command;
    var conn = try ctx.connectOptions(.{ .restart_stale = false });
    defer conn.deinit();
    if (command.command == .schedule and (eq(command.args, "list") or command.cancel_id != null)) {
        const owner = if (command.session.len > 0) command.session else null;
        if (conn.supports_schedule_catalog) {
            if (command.cancel_id) |job| {
                try conn.sendCommand(.{ .@"schedule.cancel" = .{ .id = job, .session_id = owner } });
                const payload = field(try conn.waitEvent("schedule.cancelled"), "payload");
                if (command.json) {
                    try ctx.print("{s}\n", .{try core.stringify(ctx.allocator, payload)});
                } else try ctx.print("Cancelled {s}\n", .{text(field(payload, "job"), "id")});
            } else {
                try conn.sendCommand(.{ .@"schedule.list" = .{ .session_id = owner, .include_inactive = command.include_inactive } });
                const payload = field(try conn.waitEvent("schedule.list_result"), "payload");
                try ctx.print("{s}\n", .{if (command.json) try core.stringify(ctx.allocator, payload) else try describe(ctx.allocator, payload)});
            }
            return 0;
        }
        if (owner == null or command.include_inactive) return ctx.fail("Restart pylond to use the schedule catalog.");
    }
    const owner = try taskSnapshot(&conn, command.session);
    const id = try core.uuid(ctx);
    const result = try parser.parse(ctx.io, command.command, command.args, id);
    const frame = switch (result) {
        .invalid => |message| return ctx.fail(message),
        .frame => |frame| frame,
    };
    try conn.sendCommand(frame);
    var state = try wait(ctx, &conn, id);
    if (frame == .@"schedule.add") {
        const list = field(state, "schedules");
        if (list == .array and list.array.items.len > 0) {
            // The daemon returns the state committed by this request. Keep
            // the original state fields for clients consuming schedules[].
            var job = list.array.items[list.array.items.len - 1];
            if (job != .object) return ctx.fail("Daemon returned an invalid scheduled job");
            job.object = try job.object.clone(ctx.allocator);
            try job.object.put(ctx.allocator, "session_id", .{ .string = owner.session_id });
            try state.object.put(ctx.allocator, "job", job);
        }
    }
    try ctx.print("{s}\n", .{if (command.json) try core.stringify(ctx.allocator, state) else try describe(ctx.allocator, state)});
    return 0;
}

fn wait(ctx: *core.Context, conn: *core.Connection, id: []const u8) !std.json.Value {
    const deadline = std.Io.Timestamp.now(ctx.io, .awake).toMilliseconds() + 5000;
    while (true) {
        const remaining = deadline - std.Io.Timestamp.now(ctx.io, .awake).toMilliseconds();
        if (remaining <= 0) break;
        const event = try conn.next(@intCast(remaining)) orelse break;
        const payload = field(event, "payload");
        if (!eq(text(event, "type"), "long_tasks.result") or core.integer(event, "seq") != 0 or !eq(text(payload, "request_id"), id)) continue;
        if (field(payload, "error") == .string) return ctx.fail(text(payload, "error"));
        const state = field(payload, "state");
        if (state != .object) return ctx.fail("Daemon returned an invalid task result");
        return state;
    }
    return ctx.fail("Timed out waiting for daemon event long_tasks.result");
}

pub fn describe(a: std.mem.Allocator, state: std.json.Value) ![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    const goal = field(state, "goal");
    if (goal != .null) {
        const reason = text(goal, "reason");
        try lines.append(a, try std.fmt.allocPrint(a, "Goal ({s}) {s}\n{d}/{d} turns · {d}/{d} tokens · {d}s budget{s}{s}", .{
            text(goal, "status"),              text(goal, "objective"),          core.integer(goal, "turns_used"),  core.integer(goal, "max_turns"),
            core.integer(goal, "tokens_used"), core.integer(goal, "max_tokens"), core.integer(goal, "max_seconds"),
            if (reason.len > 0) " · " else "",
            reason,
        }));
        const gate = text(goal, "gate");
        if (gate.len > 0) {
            const last = field(goal, "last_gate");
            const evidence = if (last == .null) "" else try std.fmt.allocPrint(a, "\n{s} · exit {s} · {s} · {s}\n{s}{s}{s}", .{
                text(last, "status"),
                if (field(last, "exit_code") == .null) "—" else try core.stringify(a, field(last, "exit_code")),
                text(last, "cwd"),
                text(last, "sandbox"),
                text(last, "stdout"),
                text(last, "stderr"),
                if (core.boolean(last, "truncated")) "\n[truncated]" else "",
            });
            try lines.append(a, try std.fmt.allocPrint(a, "Gate ({d}/{d}): {s}{s}", .{ core.integer(goal, "gate_attempts"), core.integer(goal, "max_gate"), gate, evidence }));
        }
    } else if (field(state, "jobs") == .null) try lines.append(a, "No goal set.");
    const schedules = if (field(state, "jobs") == .array) field(state, "jobs") else field(state, "schedules");
    if (schedules == .array and schedules.array.items.len > 0) {
        for (schedules.array.items) |job| {
            const cron = text(job, "cron");
            const every = core.integer(job, "every_seconds");
            const cadence = if (cron.len > 0) try std.fmt.allocPrint(a, "{s} UTC", .{cron}) else if (every != 0)
                try std.fmt.allocPrint(a, "every {d}s", .{every})
            else if (core.integer(job, "loop_expires_at_ms") != 0) "self-paced" else "once";
            var buffer: [128]u8 = undefined;
            const next = parser.localScheduleTime(&buffer, core.integer(job, "next_at_ms"));
            const mode = text(job, "delivery_mode");
            const label = if (eq(mode, "follow_up")) " · follow-up" else if (eq(mode, "steer")) " · steer" else "";
            const prompt = text(job, "prompt");
            const reason = text(job, "reason");
            if (text(job, "session_id").len != 0) {
                var last: [128]u8 = undefined;
                try lines.append(a, try std.fmt.allocPrint(a, "{s} ({s}) · {s} · {s} · {s}{s}\nnext={s}  last={s}  runs={d}\n{s}{s}{s}", .{
                    text(job, "session_id"), text(job, "title"),                                                   text(job, "id"),                text(job, "status"), cadence,                          label,
                    next,                    parser.localScheduleTime(&last, core.integer(job, "last_run_at_ms")), core.integer(job, "run_count"), prompt,              if (reason.len > 0) "\n" else "", reason,
                }));
                continue;
            }
            try lines.append(a, try std.fmt.allocPrint(a, "{s} · {s} · {s}{s} · {s}\n{s}{s}{s}", .{
                text(job, "id"),                  text(job, "status"), cadence, label, next, if (prompt.len > 0) prompt else "Default loop instructions",
                if (reason.len > 0) "\n" else "", reason,
            }));
        }
    } else try lines.append(a, "No scheduled prompts.");
    return std.mem.join(a, "\n\n", lines.items);
}

test "task CLI preserves prompt flags and only consumes unambiguous JSON options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const status = (try parse(a, &.{ "goal", "latest", "status", "--json" })).command;
    try std.testing.expect(status.json);
    try std.testing.expectEqualStrings("status", status.args);
    const objective = (try parse(a, &.{ "goal", "id", "check", "--json" })).command;
    try std.testing.expect(!objective.json);
    try std.testing.expectEqualStrings("check --json", objective.args);
    const cron = (try parse(a, &.{ "schedule", "--json", "add", "id", "cron", "30 9 * * FRI", "--", "inspect", "--json" })).command;
    try std.testing.expect(cron.json);
    try std.testing.expectEqualStrings("cron 30 9 * * FRI inspect --json", cron.args);
    const list = (try parse(a, &.{ "schedule", "list", "id", "--json" })).command;
    try std.testing.expect(list.json);
    try std.testing.expectEqualStrings("list", list.args);
    const cancel = (try parse(a, &.{ "schedule", "cancel", "id", "job" })).command;
    try std.testing.expectEqualStrings("cancel job", cancel.args);
    try std.testing.expect((try parse(a, &.{ "goal", "--help" })) == .help);
    try std.testing.expectError(error.TaskUsage, parse(a, &.{ "schedule", "add", "id", "every", "5m" }));
    try std.testing.expectError(error.TaskUsage, parse(a, &.{ "schedule", "pause", "id", "a", "b" }));
    try std.testing.expectError(error.TaskUsage, parse(a, &.{"goal"}));
}

test "new goals require an objective and accept safe Number-style token budgets" {
    try std.testing.expectEqual(@as(?i64, 100), (try parseStart(&.{ " objective ", "--goal-token-budget", "1e2" })).max_tokens);
    try std.testing.expectEqualStrings(" objective ", (try parseStart(&.{" objective "})).objective);
    try std.testing.expectError(error.StartUsage, parseStart(&.{}));
    try std.testing.expectError(error.StartUsage, parseStart(&.{"　"}));
    try std.testing.expectError(error.StartUsage, parseStart(&.{ "x", "--goal-token-budget" }));
    try std.testing.expectError(error.StartUsage, parseStart(&.{ "x", "--tokens", "1" }));
    try std.testing.expectError(error.InvalidPositiveInteger, parseStart(&.{ "x", "--goal-token-budget", "0" }));
}

test "schedule help stops at the add prompt separator" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect((try parse(a, &.{ "schedule", "--help" })) == .help);
    try std.testing.expect((try parse(a, &.{ "schedule", "add", "id", "in", "--help", "--", "text" })) == .help);
    const cmd = (try parse(a, &.{ "schedule", "--json", "add", "id", "in", "5m", "--", "--help", "--", "--json" })).command;
    try std.testing.expectEqualStrings("in 5m --help -- --json", cmd.args);
}

test "task description includes budgets, gate evidence, reasons and all cadences" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const empty = (try std.json.parseFromSlice(std.json.Value, a, "{\"goal\":null,\"schedules\":[]}", .{})).value;
    try std.testing.expectEqualStrings("No goal set.\n\nNo scheduled prompts.", try describe(a, empty));
    const state = (try std.json.parseFromSlice(std.json.Value, a,
        \\{"goal":{"status":"paused","objective":"Check","turns_used":1,"max_turns":3,"tokens_used":5,"max_tokens":100,"max_seconds":60,"reason":"blocked","gate":"make test","gate_attempts":1,"max_gate":2,"last_gate":{"status":"failed","exit_code":null,"cwd":"/work","sandbox":"none","stdout":"out","stderr":"err","truncated":true}},"schedules":[{"id":"cron","status":"scheduled","cron":"0 9 * * *","prompt":"Check daily"},{"id":"every","status":"paused","every_seconds":30,"reason":"paused by user"},{"id":"loop","status":"scheduled","loop_expires_at_ms":1},{"id":"once","status":"completed"}]}
    , .{})).value;
    const output = try describe(a, state);
    for ([_][]const u8{ "Goal (paused) Check\n1/3 turns · 5/100 tokens · 60s budget · blocked", "Gate (1/2): make test\nfailed · exit — · /work · none\nouterr\n[truncated]", "0 9 * * * UTC", "every 30s", "self-paced", "once · completed · once · —", "Default loop instructions\npaused by user" }) |part|
        try std.testing.expect(std.mem.find(u8, output, part) != null);
}

test {
    _ = parser;
}
