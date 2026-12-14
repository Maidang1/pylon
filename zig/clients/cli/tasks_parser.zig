//! Durable task command parsing, matching the native TUI task grammar.
const std = @import("std");
const heartbeat = @import("../shared/heartbeat.zig");
const wire = @import("../../core/protocol/wire.zig");
const core = @import("../shared/client.zig");
const eq = core.eq;
const trim = @import("../../core/text.zig").trim;
const max_safe_integer: i64 = (1 << 53) - 1;
pub const Command = enum { goal, autonomous, loop, schedule, heartbeat };
const Collector = struct {
    request_id: ?[]const u8,
    io: std.Io,
    frame: ?wire.CommandPayload = null,
    message: ?[]const u8 = null,

    fn request(self: *Collector, comptime tag: wire.Command, payload: @FieldType(wire.CommandPayload, @tagName(tag))) void {
        var body = payload;
        body.request_id = self.request_id;
        self.frame = @unionInit(wire.CommandPayload, @tagName(tag), body);
    }

    pub fn notice(self: *@This(), message: []const u8) !void {
        self.message = message;
    }
};
pub const Result = union(enum) { frame: wire.CommandPayload, invalid: []const u8 };
pub fn parse(io: std.Io, command: Command, args: []const u8, request_id: ?[]const u8) !Result {
    var collector: Collector = .{ .request_id = request_id, .io = io };
    try taskCommand(&collector, command, if (command == .loop) trim(args) else args);
    if (collector.message) |message| return .{ .invalid = message };
    return .{ .frame = collector.frame orelse return error.MissingTaskCommand };
}

const Words = struct { first: []const u8, rest: []const u8 };
pub fn words(input: []const u8) Words {
    var end = input.len;
    var it = std.unicode.Utf8View.initUnchecked(input).iterator();
    while (it.nextCodepointSlice()) |bytes| {
        const at = it.i - bytes.len;
        const space = if (bytes.len == 1) std.ascii.isWhitespace(bytes[0]) else trim(bytes).len == 0;
        if (space) {
            end = @min(end, at);
        } else if (end != input.len) return .{ .first = input[0..end], .rest = input[at..] };
    }
    return .{ .first = input[0..end], .rest = "" };
}

fn digits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}
fn positive(text: []const u8) ?i64 {
    if (!digits(text)) return null;
    const value = std.fmt.parseInt(i64, text, 10) catch return null;
    return if (value > 0 and value <= max_safe_integer) value else null;
}

fn goalCommand(s: *Collector, cmd: Command, args: []const u8) !void {
    if (eq(args, "pause") or (cmd == .autonomous and eq(args, "off"))) return s.request(.@"goal.pause", .{});
    if (eq(args, "complete")) return s.request(.@"goal.complete", .{});
    if (eq(args, "clear")) return s.request(.@"goal.clear", .{});
    const first = words(args);
    const resuming = eq(first.first, "resume");
    var rest = if (resuming) trim(first.rest) else args;
    var goal: @FieldType(wire.CommandPayload, "goal.set") = .{};
    while (std.mem.startsWith(u8, rest, "--")) {
        const flag = words(rest);
        if (eq(flag.first, "--gate") and flag.rest.len != 0) break;
        const flags = .{ .turns = "max_turns", .tokens = "max_tokens", .seconds = "max_seconds", .@"max-gate" = "max_gate", .@"gate-timeout" = "gate_timeout_seconds" };
        const arg = words(flag.rest);
        const usage = "Expected --turns N, --tokens N or --seconds N before the objective.";
        inline for (comptime std.meta.fieldNames(@TypeOf(flags))) |name| {
            if (eq(flag.first, "--" ++ name)) {
                if (!digits(arg.first)) return s.notice(usage);
                @field(goal, @field(flags, name)) = positive(arg.first) orelse return s.notice("Budget must be a positive integer.");
                break;
            }
        } else return s.notice(usage);
        rest = arg.rest;
    }
    // Split at the literal --gate token; shell quoting and whitespace in the gate are significant.
    var tail = rest;
    while (tail.len > 0) {
        const token = words(tail);
        if (eq(token.first, "--gate") and token.rest.len != 0) {
            goal.gate = trim(token.rest);
            rest = trim(rest[0 .. rest.len - tail.len]);
            break;
        }
        tail = token.rest;
    }
    if (resuming) {
        if (rest.len != 0) return s.notice("Use /goal resume [--turns N --tokens N --seconds N].");
        return s.request(.@"goal.resume", goal);
    }
    if (rest.len == 0) return s.notice("Provide a goal objective after the budget.");
    goal.objective = rest;
    return s.request(.@"goal.set", goal);
}

const DurationError = error{ InvalidDuration, NonpositiveDuration };
fn unitSeconds(unit: u8) i64 {
    return switch (unit) {
        's' => 1,
        'm' => 60,
        'h' => 3600,
        'd' => 86400,
        else => unreachable,
    };
}
fn scaledSeconds(number: []const u8, unit: u8) DurationError!i64 {
    if (!digits(number)) return error.InvalidDuration;
    const value = positive(number) orelse return error.NonpositiveDuration;
    const scale = unitSeconds(unit);
    if (value > @divTrunc(max_safe_integer, scale)) return error.NonpositiveDuration;
    return value * scale;
}
fn seconds(raw: []const u8) DurationError!i64 {
    if (raw.len == 0) return error.InvalidDuration;
    const last = raw[raw.len - 1];
    if (std.mem.findScalar(u8, "smhd", last) != null) return scaledSeconds(raw[0 .. raw.len - 1], last);
    return scaledSeconds(raw, 's');
}
fn durationNotice(s: *Collector, err: DurationError) !void {
    return s.notice(switch (err) {
        error.InvalidDuration => "Expected a duration such as 30s, 10m, 2h or 1d.",
        error.NonpositiveDuration => "Duration must be positive.",
    });
}
fn spelledUnit(text: []const u8) ?u8 {
    const no_plural = if (text.len > 1 and std.ascii.toLower(text[text.len - 1]) == 's') text[0 .. text.len - 1] else text;
    if (std.ascii.eqlIgnoreCase(no_plural, "sec")) return 's';
    if (std.ascii.eqlIgnoreCase(no_plural, "min")) return 'm';
    if (std.ascii.eqlIgnoreCase(no_plural, "hr")) return 'h';
    for ([_][]const u8{ "second", "minute", "hour", "day" }) |word| {
        if ((text.len == 1 and std.ascii.toLower(text[0]) == word[0]) or std.ascii.eqlIgnoreCase(no_plural, word)) return word[0];
    }
    return null;
}

/// With an explicit delimiter, parse the whole expression first. An invalid
/// sixth cron field must never silently become the first word of the prompt.
pub fn scheduleExpression(a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var expr = trim(raw);
    if (expr.len >= 2 and (expr[0] == '\'' or expr[0] == '"') and expr[0] == expr[expr.len - 1])
        expr = trim(expr[1 .. expr.len - 1]);
    const op = words(expr);
    if (std.ascii.eqlIgnoreCase(op.first, "at")) {
        const date = words(op.rest);
        const time = words(date.rest);
        if (date.first.len == 0 or time.rest.len != 0 or (time.first.len != 0 and !isTimeToken(time.first))) return error.TaskUsage;
        return std.fmt.allocPrint(a, "at {s}", .{op.rest});
    }
    const once = std.ascii.eqlIgnoreCase(op.first, "in");
    if (once or std.ascii.eqlIgnoreCase(op.first, "every") or std.ascii.eqlIgnoreCase(op.first, "each")) {
        var n: usize = 0;
        while (n < op.rest.len and std.ascii.isDigit(op.rest[n])) n += 1;
        if (n == 0) return error.TaskUsage;
        const suffix = trim(op.rest[n..]);
        const unit = if (suffix.len == 0) 's' else spelledUnit(suffix) orelse return error.TaskUsage;
        const interval = scaledSeconds(op.rest[0..n], unit) catch return error.TaskUsage;
        if (!once and interval < 10) return error.IntervalTooShort;
        return std.fmt.allocPrint(a, "{s} {s}{c}", .{ if (once) "in" else "every", op.rest[0..n], unit });
    }
    if (std.ascii.eqlIgnoreCase(op.first, "cron")) expr = op.rest;
    expr = heartbeat.cronAlias(expr) orelse expr;
    var fields = std.mem.tokenizeAny(u8, expr, " \t\r\n");
    for (0..5) |_| _ = fields.next() orelse return error.TaskUsage;
    if (fields.next() != null) return error.TaskUsage;
    return std.fmt.allocPrint(a, "cron {s}", .{expr});
}
fn loopCommand(s: *Collector, args: []const u8) !void {
    const lead = words(args);
    if (std.ascii.eqlIgnoreCase(lead.first, "every") and lead.rest.len > 0) {
        const second = words(lead.rest);
        if (second.first.len >= 2) {
            const last = second.first.len - 1;
            if (digits(second.first[0..last]) and std.mem.findScalar(u8, "smhd", second.first[last]) != null) {
                const interval = seconds(second.first) catch |err| return durationNotice(s, err);
                return s.request(.@"loop.add", .{ .every_seconds = interval, .prompt = second.rest });
            }
        }
        if (digits(second.first) and second.rest.len > 0) {
            const third = words(second.rest);
            if (spelledUnit(third.first)) |unit| {
                const interval = scaledSeconds(second.first, unit) catch |err| return durationNotice(s, err);
                return s.request(.@"loop.add", .{ .every_seconds = interval, .prompt = third.rest });
            }
        }
    }
    if (lead.first.len >= 2) {
        const last = lead.first.len - 1;
        if (digits(lead.first[0..last]) and std.mem.findScalar(u8, "smhd", lead.first[last]) != null) {
            const interval = seconds(lead.first) catch |err| return durationNotice(s, err);
            return s.request(.@"loop.add", .{ .every_seconds = interval, .prompt = lead.rest });
        }
    }
    var tail = args;
    while (tail.len > 0) {
        const w = words(tail);
        if (std.ascii.eqlIgnoreCase(w.first, "every")) {
            var n: usize = 0;
            while (n < w.rest.len and std.ascii.isDigit(w.rest[n])) n += 1;
            if (n > 0) if (spelledUnit(trim(w.rest[n..]))) |unit| {
                const interval = scaledSeconds(w.rest[0..n], unit) catch |err| return durationNotice(s, err);
                const prompt = trim(args[0 .. args.len - tail.len]);
                return s.request(.@"loop.add", .{ .every_seconds = interval, .prompt = prompt });
            };
        }
        tail = w.rest;
    }
    return s.request(.@"loop.add", .{ .prompt = args });
}

fn isTimeToken(tok: []const u8) bool {
    if (tok.len < 5) return false;
    return digits(tok[0..2]) and tok[2] == ':' and digits(tok[3..5]);
}

fn taskCommand(s: *Collector, cmd: Command, args: []const u8) !void {
    if (cmd == .loop) return loopCommand(s, args);
    if (args.len == 0 or eq(args, "status") or eq(args, "list")) return s.request(.@"long_tasks.get", .{});
    if (cmd == .goal or cmd == .autonomous) return goalCommand(s, cmd, args);
    if (cmd == .heartbeat) if (heartbeat.action(args)) |change| return s.request(.@"schedule.heartbeat", .{ .action = change });
    const op = words(args);
    if (op.rest.len != 0 and words(op.rest).rest.len == 0) {
        if (eq(op.first, "pause")) return s.request(.@"schedule.pause", .{ .id = op.rest });
        if (eq(op.first, "resume")) return s.request(.@"schedule.resume", .{ .id = op.rest });
        if (eq(op.first, "remove") or eq(op.first, "cancel") or eq(op.first, "stop") or (cmd == .heartbeat and eq(op.first, "clear"))) return s.request(.@"schedule.remove", .{ .id = op.rest });
    }
    if (cmd == .schedule and eq(op.first, "cron")) {
        var fields = op.rest;
        var end: usize = 0;
        for (0..5) |_| {
            const field = words(fields);
            end = op.rest.len - fields.len + field.first.len;
            fields = field.rest;
        }
        if (fields.len == 0) return s.notice("Use /schedule cron MIN HOUR DAY MONTH WEEKDAY <prompt> (UTC).");
        return s.request(.@"schedule.add", .{ .cron = op.rest[0..end], .prompt = fields });
    }
    if (cmd == .heartbeat) {
        const spec = heartbeat.parse(args, words, spelledUnit) orelse return s.notice(heartbeat.usage);
        if (spec.cron) |expr| return s.request(.@"schedule.add", .{ .cron = expr, .prompt = spec.prompt, .delivery_mode = spec.delivery_mode });
        const interval = (if (spec.unit) |unit| scaledSeconds(spec.interval, unit) else seconds(spec.interval)) catch |err| return durationNotice(s, err);
        return s.request(.@"schedule.add", .{ .every_seconds = interval, .prompt = spec.prompt, .delivery_mode = spec.delivery_mode });
    }
    const arg = words(op.rest);
    const every = eq(op.first, "every");
    if (arg.rest.len == 0 or (!every and !eq(op.first, "in") and !eq(op.first, "at")))
        return s.notice("Use /schedule in 5m <prompt>, every 1h <prompt>, at <ISO time> <prompt>, or remove <id>.");
    if (every) {
        const interval = seconds(arg.first) catch |err| return durationNotice(s, err);
        return s.request(.@"schedule.add", .{ .every_seconds = interval, .prompt = arg.rest });
    }
    const io = s.io;
    const now = std.Io.Clock.real.now(io).toMilliseconds();
    const future = "Scheduled time must be in the future.";
    var prompt_text = arg.rest;
    const at = if (eq(op.first, "at")) blk: {
        var time_str = arg.first;
        var combined_buf: [64]u8 = undefined;
        if (arg.first.len == 10 and std.mem.indexOfAny(u8, arg.first, "TtZz+") == null and std.mem.indexOfScalar(u8, arg.first, ':') == null) {
            const next_tok = words(arg.rest);
            if (isTimeToken(next_tok.first)) {
                if (next_tok.rest.len == 0) {
                    return s.notice("Use /schedule in 5m <prompt>, every 1h <prompt>, at <ISO time> <prompt>, or remove <id>.");
                }
                time_str = std.fmt.bufPrint(&combined_buf, "{s}T{s}", .{ arg.first, next_tok.first }) catch "";
                prompt_text = next_tok.rest;
            }
        }
        break :blk isoMillis(time_str) orelse return s.notice("Invalid scheduled time. Use an ISO timestamp such as 2099-01-01T09:00:00.");
    } else at: {
        const interval = seconds(arg.first) catch |err| return durationNotice(s, err);
        if (interval > @divTrunc(max_safe_integer - now, 1000)) return s.notice(future);
        break :at now + interval * 1000;
    };
    if (at <= now) return s.notice(future);
    return s.request(.@"schedule.add", .{ .at_ms = at, .prompt = prompt_text });
}

// libc resolves local wall-clock times using the host's timezone and DST rules.
// The native terminal client targets macOS and Linux, which share these tm fields.
const Calendar = extern struct {
    sec: c_int = 0,
    min: c_int = 0,
    hour: c_int = 0,
    mday: c_int = 1,
    mon: c_int = 0,
    year: c_int = 0,
    wday: c_int = 0,
    yday: c_int = 0,
    isdst: c_int = -1,
    gmtoff: c_long = 0,
    zone: ?[*:0]const u8 = null,
};
extern "c" fn mktime(*Calendar) std.c.time_t;
extern "c" fn timegm(*Calendar) std.c.time_t;
extern "c" fn localtime_r(*const std.c.time_t, *Calendar) ?*Calendar;
extern "c" fn strftime([*]u8, usize, [*:0]const u8, *const Calendar) usize;

pub fn localScheduleTime(buffer: []u8, millis: i64) []const u8 {
    if (millis == 0) return "—";
    const sec = std.math.cast(std.c.time_t, @divFloor(millis, 1000)) orelse return "—";
    var date: Calendar = undefined;
    _ = localtime_r(&sec, &date) orelse return "—";
    const n = strftime(buffer.ptr, buffer.len, "%Y-%m-%d %H:%M:%S %Z", &date);
    return if (n > 0) buffer[0..n] else "—";
}
fn fixedInt(text: *[]const u8, count: usize) ?i32 {
    if (text.*.len < count or !digits(text.*[0..count])) return null;
    const n = std.fmt.parseInt(i32, text.*[0..count], 10) catch return null;
    text.* = text.*[count..];
    return n;
}
fn consume(text: *[]const u8, byte: u8) bool {
    if (text.*.len == 0 or text.*[0] != byte) return false;
    text.* = text.*[1..];
    return true;
}
fn isoMillis(input: []const u8) ?i64 {
    var text = input;
    const year = fixedInt(&text, 4) orelse return null;
    const month = if (consume(&text, '-')) fixedInt(&text, 2) orelse return null else 1;
    const day = if (consume(&text, '-')) fixedInt(&text, 2) orelse return null else 1;
    if (month < 1 or month > 12 or day < 1) return null;
    const epoch = std.time.epoch;
    if (day > epoch.getDaysInMonth(@intCast(year), @fromBackingInt(@intCast(month)))) return null;
    var date: Calendar = .{ .year = year - 1900, .mon = month - 1, .mday = day };
    var fraction: i64 = 0;
    const has_time = consume(&text, 'T') or consume(&text, 't');
    if (has_time) {
        date.hour = fixedInt(&text, 2) orelse return null;
        if (!consume(&text, ':')) return null;
        date.min = fixedInt(&text, 2) orelse return null;
        if (consume(&text, ':')) {
            date.sec = fixedInt(&text, 2) orelse return null;
            if (consume(&text, '.')) {
                var len: usize = 0;
                while (len < text.len and std.ascii.isDigit(text[len])) : (len += 1) {
                    if (len < 3) fraction = fraction * 10 + text[len] - '0';
                }
                if (len == 0) return null;
                if (len == 1) fraction *= 100 else if (len == 2) fraction *= 10;
                text = text[len..];
            }
        }
        if (date.hour > 24 or date.min >= 60 or date.sec >= 60 or (date.hour == 24 and (date.min != 0 or date.sec != 0 or fraction != 0))) return null;
    }
    if (text.len == 0) return mktime(&date) * 1000 + fraction;
    var offset: i64 = 0;
    if (!consume(&text, 'Z') and !consume(&text, 'z') and text.len > 0) {
        const minus = consume(&text, '-');
        if (!minus and !consume(&text, '+')) return null;
        const hours = fixedInt(&text, 2) orelse return null;
        _ = consume(&text, ':');
        const minutes = fixedInt(&text, 2) orelse return null;
        if (hours >= 24 or minutes >= 60) return null;
        offset = (hours * 60 + minutes) * 60;
        if (minus) offset = -offset;
    }
    if (text.len != 0) return null;
    return (timegm(&date) - offset) * 1000 + fraction;
}

fn expectFrame(a: std.mem.Allocator, command: Command, args: []const u8, kind: []const u8, payload: []const u8) !void {
    const result = try parse(std.testing.io, command, args, null);
    try std.testing.expect(result == .frame);
    try std.testing.expectEqualStrings(kind, @tagName(result.frame));
    const encoded = try wire.encodeCommand(a, result.frame);
    const actual_payload = core.field(try std.json.parseFromSliceLeaky(std.json.Value, a, encoded, .{}), "payload");
    const expected = try std.json.parseFromSlice(std.json.Value, a, payload, .{});
    try std.testing.expect(actual_payload == .object);
    try std.testing.expectEqual(expected.value.object.count(), actual_payload.object.count());
    var fields = expected.value.object.iterator();
    while (fields.next()) |entry| {
        const actual = actual_payload.object.get(entry.key_ptr.*) orelse return error.MissingPayloadField;
        try std.testing.expectEqualStrings(try core.stringify(a, entry.value_ptr.*), try core.stringify(a, actual));
    }
}
fn expectInvalid(_: std.mem.Allocator, command: Command, args: []const u8, message: []const u8) !void {
    const result = try parse(std.testing.io, command, args, null);
    try std.testing.expect(result == .invalid);
    try std.testing.expectEqualStrings(message, result.invalid);
}

test "goal commands preserve objectives, budgets and shell gate quoting" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Command{ .goal, .autonomous, .schedule, .heartbeat }) |command| {
        for ([_][]const u8{ "", "status", "list" }) |arg| try expectFrame(a, command, arg, "long_tasks.get", "{}");
    }
    for ([_][]const u8{ "pause", "complete", "clear" }) |op|
        try expectFrame(a, .goal, op, try std.fmt.allocPrint(a, "goal.{s}", .{op}), "{}");
    try expectFrame(a, .autonomous, "off", "goal.pause", "{}");
    try expectFrame(a, .goal, "off", "goal.set", "{\"objective\":\"off\"}");
    try expectFrame(a, .goal, "--turns 2 --tokens 9007199254740991 --seconds 4 --max-gate 5 --gate-timeout 6 Check  all\nchanges --gate printf 'ok  yes' && test -f marker  ", "goal.set",
        \\{"objective":"Check  all\nchanges","max_turns":2,"max_tokens":9007199254740991,"max_seconds":4,"max_gate":5,"gate_timeout_seconds":6,"gate":"printf 'ok  yes' && test -f marker"}
    );
    try expectFrame(a, .goal, "resume  --turns 3 --gate echo 'a b'  ", "goal.resume", "{\"max_turns\":3,\"gate\":\"echo 'a b'\"}");
    try expectFrame(a, .goal, "resume  ", "goal.resume", "{}");
    try expectFrame(a, .goal, "keep --json as text", "goal.set", "{\"objective\":\"keep --json as text\"}");
    try expectInvalid(a, .goal, "resume objective", "Use /goal resume [--turns N --tokens N --seconds N].");
    try expectInvalid(a, .goal, "--turns 1", "Provide a goal objective after the budget.");
    for ([_][]const u8{ "--turns 0 x", "--tokens 9007199254740992 x", "--seconds 999999999999999999999999 x" }) |arg|
        try expectInvalid(a, .goal, arg, "Budget must be a positive integer.");
    for ([_][]const u8{ "--unknown 1 x", "--turns -1 x", "--tokens 1e3 x", "--seconds 1.5 x" }) |arg|
        try expectInvalid(a, .goal, arg, "Expected --turns N, --tokens N or --seconds N before the objective.");
}

test "schedule grammar covers controls, UTC cron, intervals and future timestamps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "pause", "resume", "remove", "cancel", "stop" }, [_][]const u8{ "pause", "resume", "remove", "remove", "remove" }) |op, kind|
        try expectFrame(a, .schedule, try std.fmt.allocPrint(a, "{s} job", .{op}), try std.fmt.allocPrint(a, "schedule.{s}", .{kind}), "{\"id\":\"job\"}");
    try expectFrame(a, .schedule, "cron 30 9 * * FRI inspect build", "schedule.add", "{\"cron\":\"30 9 * * FRI\",\"prompt\":\"inspect build\"}");
    try expectFrame(a, .schedule, "every 2h check  twice", "schedule.add", "{\"every_seconds\":7200,\"prompt\":\"check  twice\"}");
    try expectFrame(a, .heartbeat, "30 ping", "schedule.add", "{\"every_seconds\":30,\"prompt\":\"ping\",\"delivery_mode\":\"steer\"}");
    try expectFrame(a, .heartbeat, "every 1d ping", "schedule.add", "{\"every_seconds\":86400,\"prompt\":\"ping\",\"delivery_mode\":\"steer\"}");
    try expectFrame(a, .schedule, "at 2099-01-01T00:00:00Z check", "schedule.add", "{\"at_ms\":4070908800000,\"prompt\":\"check\"}");
    try expectFrame(
        a,
        .schedule,
        "at 2099-01-01 09:30 check",
        "schedule.add",
        try std.fmt.allocPrint(a, "{{\"at_ms\":{d},\"prompt\":\"check\"}}", .{isoMillis("2099-01-01T09:30").?}),
    );
    try expectInvalid(a, .schedule, "at 2099-01-01 09:30", "Use /schedule in 5m <prompt>, every 1h <prompt>, at <ISO time> <prompt>, or remove <id>.");
    const before = std.Io.Clock.real.now(std.testing.io).toMilliseconds();
    const relative = try parse(std.testing.io, .schedule, "in 5m check later", null);
    const after = std.Io.Clock.real.now(std.testing.io).toMilliseconds();
    try std.testing.expect(relative == .frame);
    const at = relative.frame.@"schedule.add".at_ms.?;
    try std.testing.expect(at >= before + 300000 and at <= after + 300000);
    try expectInvalid(a, .schedule, "cron * * * * x", "Use /schedule cron MIN HOUR DAY MONTH WEEKDAY <prompt> (UTC).");
    try expectInvalid(a, .schedule, "at nonsense x", "Invalid scheduled time. Use an ISO timestamp such as 2099-01-01T09:00:00.");
    try expectInvalid(a, .schedule, "at 2099-02-29T09:00:00Z x", "Invalid scheduled time. Use an ISO timestamp such as 2099-01-01T09:00:00.");
    for ([_][]const u8{ "at 2000-01-01T00:00:00Z x", "in 9007199254740991d x" }) |arg| {
        const result = try parse(std.testing.io, .schedule, arg, null);
        try std.testing.expect(result == .invalid);
    }
    try expectInvalid(a, .schedule, "every 0 x", "Duration must be positive.");
    try expectInvalid(a, .schedule, "every 1.5h x", "Expected a duration such as 30s, 10m, 2h or 1d.");
    try expectInvalid(a, .schedule, "every 5m", "Use /schedule in 5m <prompt>, every 1h <prompt>, at <ISO time> <prompt>, or remove <id>.");
}

test "loop grammar supports default, leading intervals and natural trailing cadence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectFrame(a, .loop, "", "loop.add", "{\"prompt\":\"\"}");
    try expectFrame(a, .loop, "  5m check builds  ", "loop.add", "{\"every_seconds\":300,\"prompt\":\"check builds\"}");
    try expectFrame(a, .loop, "1h", "loop.add", "{\"every_seconds\":3600,\"prompt\":\"\"}");
    try expectFrame(a, .loop, "check builds   EVERY 2 HOURS", "loop.add", "{\"every_seconds\":7200,\"prompt\":\"check builds\"}");
    try expectFrame(a, .loop, "every 30s", "loop.add", "{\"every_seconds\":30,\"prompt\":\"\"}");
    try expectFrame(a, .loop, "every 30 minutes ping", "loop.add", "{\"every_seconds\":1800,\"prompt\":\"ping\"}");
    try expectFrame(a, .loop, "every 10m ping", "loop.add", "{\"every_seconds\":600,\"prompt\":\"ping\"}");
    try expectFrame(a, .loop, "status", "loop.add", "{\"prompt\":\"status\"}");
    try expectFrame(a, .loop, "run every time", "loop.add", "{\"prompt\":\"run every time\"}");
    try expectInvalid(a, .loop, "0s x", "Duration must be positive.");
}

test "ISO times support UTC, fractions and explicit timezone offsets" {
    try std.testing.expectEqual(@as(?i64, 4070908800000), isoMillis("2099-01-01T00:00:00Z"));
    try std.testing.expectEqual(isoMillis("2099-01-01T00:00:00Z"), isoMillis("2099-01-01T01:00:00+01:00"));
    try std.testing.expectEqual(isoMillis("2099-01-01T00:00:00Z"), isoMillis("2098-12-31T19:00:00-0500"));
    try std.testing.expectEqual(@as(?i64, 4070908800123), isoMillis("2099-01-01T00:00:00.1234Z"));
    try std.testing.expectEqual(@as(?i64, 4070908800100), isoMillis("2099-01-01T00:00:00.1Z"));
    try std.testing.expectEqual(isoMillis("2099-01-01T00:00:00"), isoMillis("2099-01-01"));
    for ([_][]const u8{ "not-a-date", "2099-13-01", "2099-01-01T25:00Z", "2099-01-01T00:60Z", "2099-01-01T00:00:00Zjunk" }) |raw|
        try std.testing.expectEqual(@as(?i64, null), isoMillis(raw));
}

test "heartbeat parses delivery flags around the interval and preserves literal instructions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "--follow-up --every 1m check  CI", "every 1m --follow-up check  CI", "1m check  CI --follow-up", "every 1 minute --deliver follow_up check  CI" }) |args| {
        try expectFrame(a, .heartbeat, args, "schedule.add",
            \\{"every_seconds":60,"prompt":"check  CI","delivery_mode":"follow_up"}
        );
    }
    try expectFrame(a, .heartbeat, "--steer -- print --follow-up", "schedule.add",
        \\{"every_seconds":300,"prompt":"print --follow-up","delivery_mode":"steer"}
    );
    try expectFrame(a, .schedule, "every 1m --steer verbatim", "schedule.add",
        \\{"every_seconds":60,"prompt":"--steer verbatim"}
    );
    try expectFrame(a, .heartbeat, "pause", "schedule.heartbeat", "{\"action\":\"pause\"}");
    try expectFrame(a, .heartbeat, "clear", "schedule.heartbeat", "{\"action\":\"stop\"}");
    for ([_][]const u8{ "--steer", "--every 2m", "--deliver", "pause x y", "resume a b", "--steer --follow-up ping", "1m --steer ping --follow-up", "--typo ping", "-1m ping" }) |args|
        try expectInvalid(a, .heartbeat, args, heartbeat.usage);
    try expectInvalid(a, .heartbeat, "--follow-up 0m ping", "Duration must be positive.");
}
