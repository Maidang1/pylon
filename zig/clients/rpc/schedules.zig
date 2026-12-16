//! Translate the Prime cron and heartbeat commands into native task requests.
//! Catalog commands do not change the controller's attached conversation.
const std = @import("std");
const core = @import("../shared/client.zig");
const parser = @import("../cli/tasks_parser.zig");
const commands = @import("../../core/protocol/commands.zig");
const iso = @import("../acp/acp_protocol.zig").isoDate;
const value = @import("messages.zig").value;
const trim = @import("../../core/text.zig").trim;
const S = []const u8;
const V = core.Value;
const eq = core.eq;
const text = core.text;
const num = core.integer;
const field = core.field;
const boolean = core.boolean;

pub const Method = enum {
    list_schedules,
    cron_list,
    add_schedule,
    cron_add,
    cancel_schedule,
    cron_cancel,
    list_heartbeats,
    heartbeats_list,
    get_heartbeat,
    heartbeat_get,
    set_heartbeat,
    heartbeat_set,
    update_heartbeat,
    heartbeat_update,
    manage_heartbeat,
    heartbeat_manage,
};

fn optional(s: S) ?S {
    return if (s.len == 0) null else s;
}

fn date(a: std.mem.Allocator, row: V, key: S) !?S {
    return if (field(row, key) == .integer) try iso(a, num(row, key)) else null;
}

fn active(row: V) bool {
    const status = text(row, "status");
    return eq(status, "scheduled") or eq(status, "running") or eq(status, "paused");
}

fn job(b: anytype, row: V, owner: S, expression: ?S, stopped: bool) !V {
    const a = b.ctx.allocator;
    const id = text(row, "id");
    if (id.len == 0 or owner.len == 0) return b.fail("Invalid daemon job identity");
    const native = text(row, "status");
    const status: S = if (stopped) "cancelled" else if (eq(native, "scheduled") or eq(native, "running")) "active" else native;
    const mode = optional(text(row, "delivery_mode"));
    const source: S = if (mode == null) "cron" else if (boolean(row, "agent_owned")) "rlm_heartbeat" else "heartbeat";
    const every = num(row, "every_seconds");
    const cron = text(row, "cron");
    const schedule = if (every > 0)
        try value(a, .{ .kind = "interval", .expression = expression orelse try a.print("every {d}s", .{every}), .intervalMs = try std.math.mul(i64, every, 1000) })
    else if (cron.len > 0)
        try value(a, .{ .kind = "cron", .expression = cron })
    else if (expression) |expr|
        try value(a, .{ .kind = "once", .expression = expr })
    else if (try date(a, row, "at_ms") orelse try date(a, row, "next_at_ms")) |at|
        try value(a, .{ .kind = "once", .expression = try a.print("at {s}", .{at}) })
    else
        return b.fail("Pylon did not report a schedule expression");
    const file = if (b.session) |s| if (eq(s.id, owner)) s.path else null else null;
    return value(a, .{
        .id = id,
        .status = status,
        .source = source,
        .deliveryMode = mode,
        .activeSessionId = owner,
        .sessionId = owner,
        .sessionFile = file,
        .cwd = optional(text(row, "workspace")) orelse b.ctx.paths.workspace,
        .label = optional(text(row, "label")),
        .prompt = text(row, "prompt"),
        .schedule = schedule,
        .createdAt = try date(a, row, "created_at_ms"),
        .updatedAt = try date(a, row, "updated_at_ms"),
        .nextRunAt = if (stopped) null else try date(a, row, "next_at_ms"),
        .lastRunAt = try date(a, row, "last_run_at_ms"),
        .runCount = num(row, "run_count"),
        .lastError = if (eq(native, "failed")) optional(text(row, "reason")) else null,
    });
}

fn rows(b: anytype, p: V, key: S) ![]const V {
    const items = field(p, key);
    if (items != .array) return b.fail("Invalid daemon task catalog");
    return items.array.items;
}

fn catalog(b: anytype, owner: ?S, inactive: bool) ![]const V {
    try b.conn.sendCommand(.{ .@"schedule.list" = .{ .session_id = owner, .include_inactive = inactive } });
    const jobs = try rows(b, try b.wait("schedule.list_result"), "jobs");
    // The native catalog accepts aliases and shortened selectors. Prime's
    // activeSessionId is an identity, including for cross-session updates.
    if (owner) |id| for (jobs) |item| {
        if (!eq(text(item, "session_id"), id)) return b.fail("Expected the full activeSessionId");
    };
    return jobs;
}

fn list(b: anytype, owner: ?S, inactive: bool, hearts: bool) !void {
    const a = b.ctx.allocator;
    var out: std.ArrayList(V) = .empty;
    for (try catalog(b, owner, !hearts and inactive)) |row| {
        if (hearts and (field(row, "delivery_mode") != .string or !active(row))) continue;
        const converted = try job(b, row, text(row, "session_id"), null, false);
        if (hearts) {
            try out.append(a, try value(a, .{ .job = converted, .sessionName = optional(text(row, "title")) }));
        } else try out.append(a, converted);
    }
    if (hearts) return b.send(.{ .heartbeats = out.items });
    return b.send(.{ .jobs = out.items });
}

/// Pylon autonomous continuations end with their owning turn. The only
/// continuation that can outlive an interrupted run is the durable goal.
pub fn retire(b: anytype) !void {
    const s = b.session.?;
    // A live turn can belong to a different client. Only retire the
    // durable goal. Native goal.pause decides whether its own turn is running.
    const id = try core.uuid(b.ctx);
    const state = try taskState(b, .{ .@"long_tasks.get" = .{ .request_id = id } }, id);
    if (eq(text(field(state, "goal"), "status"), "active")) {
        const pause = try core.uuid(b.ctx);
        const paused = try taskState(b, .{ .@"goal.pause" = .{ .request_id = pause } }, pause);
        s.goal = try value(s.a(), field(paused, "goal"));
    }
    return b.ok();
}

fn task(b: anytype, frame: commands.Command, id: S) ![]const V {
    return rows(b, try taskState(b, frame, id), "schedules");
}

fn taskState(b: anytype, frame: commands.Command, id: S) !V {
    try b.conn.sendCommand(frame);
    const reply = try b.wait("long_tasks.result");
    if (!eq(text(reply, "request_id"), id)) return b.fail("Mismatched daemon task response");
    if (field(reply, "error") == .string) return b.fail(text(reply, "error"));
    return field(reply, "state");
}

// The default heartbeat is distinct from a model's RLM reminders. A legacy
// home can have one unmarked user heartbeat, as in schedule.heartbeat.
fn current(b: anytype, jobs: []const V) !?V {
    var fallback: ?V = null;
    var ambiguous = false;
    for (jobs) |row| {
        if (!active(row) or boolean(row, "agent_owned") or field(row, "delivery_mode") != .string) continue;
        if (boolean(row, "current_heartbeat")) return row;
        ambiguous = fallback != null;
        fallback = row;
    }
    if (ambiguous) return b.fail("Multiple user heartbeats. Specify a jobId with manage_heartbeat.");
    return fallback;
}

fn find(jobs: []const V, owner: S, id: S) ?V {
    for (jobs) |row| {
        if (text(row, "session_id").len != 0 and !eq(text(row, "session_id"), owner)) continue;
        if (eq(text(row, "id"), id)) return row;
    }
    return null;
}

fn get(b: anytype, owner: S) !?V {
    if (b.session == null or !eq(b.session.?.id, owner)) return current(b, try catalog(b, owner, false));
    const rid = try core.uuid(b.ctx);
    return current(b, try task(b, .{ .@"long_tasks.get" = .{ .request_id = rid } }, rid));
}

fn add(b: anytype, p: V, owner: S, heartbeat: bool) !void {
    const a = b.ctx.allocator;
    const body = trim(text(p, "prompt"));
    if (body.len == 0) return b.fail(if (heartbeat) "Heartbeat instruction cannot be empty" else "Cron job prompt cannot be empty");
    var expression = trim(text(p, "schedule"));
    if (field(p, "schedule") != .null and field(p, "schedule") != .string) return b.fail("Expected a schedule string");
    if (expression.len == 0) {
        if (!heartbeat) return b.fail("Cron schedule cannot be empty");
        expression = "every 5m";
    }
    if (expression.len >= 2 and (expression[0] == '\'' or expression[0] == '"') and expression[0] == expression[expression.len - 1])
        expression = trim(expression[1 .. expression.len - 1]);
    if (expression.len == 0) return b.fail("Cron schedule cannot be empty");
    if (heartbeat and std.ascii.isDigit(expression[0])) {
        const words = parser.words(expression);
        if (parser.words(words.rest).rest.len == 0) expression = try a.print("every {s}", .{expression});
    }
    const op = parser.words(expression);
    if ((std.ascii.eqlIgnoreCase(op.first, "each") or std.ascii.eqlIgnoreCase(op.first, "every")) and
        op.rest.len > 0 and std.ascii.isDigit(op.rest[op.rest.len - 1])) return b.fail("Recurring intervals require a unit");
    const normalized = parser.scheduleExpression(a, expression) catch |err| switch (err) {
        error.IntervalTooShort => return b.fail("Recurring interval must be at least 10 seconds"),
        error.TaskUsage => return b.fail("Invalid schedule. Use every 5m, in 1h, at <ISO date> or five cron fields."),
        else => return err,
    };
    if (std.mem.startsWith(u8, normalized, "in ") and std.mem.endsWith(u8, normalized, "s"))
        return b.fail("One-shot delays require minutes, hours or days");
    const rid = try core.uuid(b.ctx);
    // Keep prompt tokens (including a leading time) out of schedule parsing.
    const parsed = try parser.parse(b.ctx.io, .schedule, try a.print("{s} --", .{normalized}), rid);
    var frame = switch (parsed) {
        .invalid => |why| return b.fail(why),
        .frame => |cmd| cmd,
    };
    if (frame != .@"schedule.add") return b.fail("Invalid schedule");
    const spec = &frame.@"schedule.add";
    spec.prompt = body;
    if (spec.cron != null) spec.prime_cron = true;
    if (heartbeat) {
        if (spec.at_ms != null) return b.fail("Heartbeat schedule must be recurring");
        if (spec.every_seconds == null and spec.cron == null) return b.fail("Heartbeat schedule must be recurring");
        if (field(p, "deliveryMode") != .null) {
            spec.delivery_mode = std.meta.stringToEnum(commands.HeartbeatDelivery, text(p, "deliveryMode")) orelse
                return b.fail("Heartbeat delivery mode must be \"steer\" or \"follow_up\"");
        } else {
            const previous = try get(b, owner);
            spec.delivery_mode = if (previous) |old| std.meta.stringToEnum(commands.HeartbeatDelivery, text(old, "delivery_mode")) orelse return b.fail("Unknown heartbeat delivery mode") else .steer;
        }
        spec.current_heartbeat = true;
    }
    const committed = try task(b, frame, rid);
    if (committed.len == 0) return b.fail("Missing job in daemon task result");
    const saved = committed[committed.len - 1];
    if (heartbeat and !boolean(saved, "current_heartbeat")) return b.fail("Daemon saved a job without the default heartbeat marker. Upgrade pylond before retrying.");
    const result = try job(b, saved, owner, expression, false);
    if (heartbeat) return b.send(.{ .heartbeat = result });
    return b.send(.{ .job = result });
}

fn withdraw(b: anytype, owner: S, id: S, heartbeat: bool) !void {
    const s = b.session orelse return;
    if (!eq(owner, s.id) or s.queue.local.count() == 0) return;
    const key = try b.ctx.allocator.print("{s}:{s}", .{ if (heartbeat) "heartbeat" else "scheduled", id });
    if (s.queue.local.withdraw(key)) {
        s.queue.releaseLocalIfEmpty();
        try b.actionsChanged();
    }
}

pub fn observe(b: anytype, state: V) !void {
    const tasks = field(state, "schedules");
    if (tasks != .array or b.session.?.queue.local.count() == 0) return;
    for (tasks.array.items) |task_row| {
        const status = text(task_row, "status");
        if (eq(status, "running") or eq(status, "cancelled") or eq(status, "paused"))
            try withdraw(b, b.session.?.id, text(task_row, "id"), field(task_row, "delivery_mode") == .string);
    }
}

fn manage(b: anytype, owner: S, before: V, action: commands.HeartbeatAction, by_id: bool) !void {
    const id = text(before, "id");
    const after = if (by_id) blk: {
        try b.conn.sendCommand(.{ .@"heartbeat.manage" = .{ .session_id = owner, .id = id, .action = action } });
        break :blk try rows(b, try b.wait("heartbeat.list_result"), "heartbeats");
    } else blk: {
        const rid = try core.uuid(b.ctx);
        break :blk try task(b, .{ .@"schedule.heartbeat" = .{ .action = action, .request_id = rid } }, rid);
    };
    var row = find(after, owner, id);
    if (action != .stop and row == null) return b.fail("Missing updated heartbeat in daemon reply");
    if (action == .stop and row != null and active(row.?)) return b.fail("Daemon did not stop the heartbeat");
    // heartbeat.manage returns a smaller projection. Preserve reported run
    // counts, timestamps and labels from the full job catalog.
    if (by_id and row != null) {
        var merged = before;
        var it = row.?.object.iterator();
        while (it.next()) |entry| try merged.object.put(b.ctx.allocator, entry.key_ptr.*, entry.value_ptr.*);
        row = merged;
    }
    if (action != .@"resume") try withdraw(b, owner, id, true);
    return b.send(.{ .heartbeat = try job(b, row orelse before, owner, null, action == .stop) });
}

pub fn handle(b: anytype, p: V, method: Method) !void {
    const a = b.ctx.allocator;
    const selector = optional(text(p, "activeSessionId"));
    if (field(p, "activeSessionId") != .null and selector == null) return b.fail("Invalid activeSessionId");
    const job_id = text(p, "jobId");
    switch (method) {
        .cron_list, .list_schedules => {
            if (field(p, "includeInactive") != .null and field(p, "includeInactive") != .bool) return b.fail("Expected a boolean includeInactive");
            return list(b, selector, boolean(p, "includeInactive"), false);
        },
        .heartbeats_list, .list_heartbeats => return list(b, selector, false, true),
        .cancel_schedule, .cron_cancel => {
            if (job_id.len == 0) return b.fail("cancel_schedule requires a jobId");
            if (selector) |id| {
                if (find(try catalog(b, id, true), id, job_id) == null)
                    return b.fail(try a.print("No cron job found: {s}", .{job_id}));
            }
            try b.conn.sendCommand(.{ .@"schedule.cancel" = .{ .session_id = selector, .id = job_id } });
            const response = b.wait("schedule.cancelled") catch |err| {
                if (std.mem.endsWith(u8, b.ctx.last_error orelse "", "UnknownSchedule")) return b.fail(try a.print("No cron job found: {s}", .{job_id}));
                return err;
            };
            const row = field(response, "job");
            try withdraw(b, text(row, "session_id"), text(row, "id"), field(row, "delivery_mode") == .string);
            return b.send(.{ .job = try job(b, row, text(row, "session_id"), null, false) });
        },
        else => {},
    }
    const setting = method == .set_heartbeat or method == .heartbeat_set;
    const adding = method == .add_schedule or method == .cron_add;
    if (method == .manage_heartbeat or method == .heartbeat_manage) {
        if (job_id.len == 0) return b.fail("manage_heartbeat requires a jobId");
        const action = @import("../shared/heartbeat.zig").action(text(p, "action")) orelse return b.fail("Expected pause, resume or stop");
        if (selector == null and b.session == null and b.initial != null) try b.initialize();
        const selected = selector orelse if (b.session) |s| s.id else null;
        var match: ?V = null;
        for (try catalog(b, selected, false)) |row| {
            if (field(row, "delivery_mode") != .string or !eq(text(row, "id"), job_id)) continue;
            if (match != null) return b.fail("Ambiguous heartbeat. Specify activeSessionId.");
            match = row;
        }
        const before = match orelse return b.fail(try a.print("No active heartbeat found: {s}", .{job_id}));
        return manage(b, text(before, "session_id"), before, action, true);
    }
    if (b.session == null and selector == null) try b.initialize();
    const owner = selector orelse b.session.?.id;
    const attached = b.session != null and eq(owner, b.session.?.id);
    if (setting or adding) return add(b, p, owner, setting);
    const reading = method == .get_heartbeat or method == .heartbeat_get;
    const action = if (reading) null else @import("../shared/heartbeat.zig").action(text(p, "action")) orelse return b.fail("Expected pause, resume or clear");
    const existing = try get(b, owner) orelse return b.send(.{ .heartbeat = @as(V, .null) });
    if (action) |change| return manage(b, owner, existing, change, !attached);
    return b.send(.{ .heartbeat = try job(b, existing, owner, null, false) });
}
