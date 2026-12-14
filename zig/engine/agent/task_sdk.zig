//! Kernel-side task operations share the daemon scheduler and its durable state.
//! The SDK cannot supply a gate command or take over a user heartbeat.
const std = @import("std");
const tasks = @import("long_tasks.zig");
const Session = @import("../session/session.zig").Session;
const frames = @import("../../core/protocol/frames.zig");
const Delivery = @import("../../core/protocol/commands.zig").HeartbeatDelivery;
const inbox = @import("rlm/inbox.zig");
const Schedule = tasks.Schedule;
const Allocator = std.mem.Allocator;
const S = []const u8;
const eq = std.mem.eql;
const text = tasks.requiredText;
const json = std.json.Stringify.valueAlloc;

pub fn call(s: *Session, cmd: S, p: std.json.ObjectMap) ![]u8 {
    if (s.parent != null or s.factory_cli) return error.RootSessionRequired;
    const ctl = &s.long_tasks;
    ctl.mutex.lockUncancelable(s.rt.io);
    defer ctl.mutex.unlock(s.rt.io);
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var state = try tasks.load(s, a);
    if (std.mem.startsWith(u8, cmd, "goal.")) return goal(s, a, &state, cmd, p);
    return heartbeat(s, a, &state, cmd, p);
}

fn goal(s: *Session, a: Allocator, state: *tasks.State, cmd: S, p: std.json.ObjectMap) ![]u8 {
    const now = s.rt.nowMs();
    const complete = eq(u8, cmd, "goal.complete");
    var gate_pending = false;
    if (eq(u8, cmd, "goal.create")) {
        if (state.goal) |g| switch (g.status) {
            .completed, .failed => {},
            else => return error.GoalAlreadyPending,
        };
        if (s.long_tasks.worker) |worker| if (worker.schedule_id == null) return error.GoalTurnInProgress;
        var g: tasks.Goal = .{ .objective = try text(p, "objective"), .started_at_ms = now };
        if (try tasks.positive(p, "token_budget")) |n| g.max_tokens = @intCast(n);
        state.goal = g;
        try tasks.save(s, a, state.*);
        s.recordFirstPrompt(g.objective);
        s.updateIndex();
    } else if (complete) {
        const g = if (state.goal) |*value| value else return error.NoGoal;
        if (g.status != .active) return error.GoalNotActive;
        const worker = s.long_tasks.worker;
        const running = if (worker) |w| w.schedule_id == null else false;
        // Completion from inside the current cell must not interrupt itself.
        // A user's quality gate still decides whether the objective is met.
        if (g.gate != null) {
            if (!running) return error.GoalNeedsQualityGate;
            gate_pending = true;
        } else {
            g.status = .completed;
            g.reason = "Completed by agent";
            if (state.quota) |pending| if (pending.job == null) {
                state.quota = null;
            };
            try tasks.save(s, a, state.*);
        }
        if (running) worker.?.goal_complete.store(true, .release);
    } else if (!eq(u8, cmd, "goal.get")) return error.UnknownGoalCommand;
    var g = state.goal orelse return s.allocator.dupe(u8, "{\"goal\":null,\"remaining_tokens\":null,\"completion_budget_report\":null}");
    g.settleUsage(s);
    const status: S = switch (g.status) {
        .exhausted => "budget_limited",
        .failed => "error",
        .completed => "complete",
        else => @tagName(g.status),
    };
    const remaining = g.max_tokens -| g.tokens_used;
    const elapsed = @divTrunc(@max(0, now - g.started_at_ms), 1000);
    return json(s.allocator, .{
        .goal = .{ .objective = g.objective, .status = status, .token_budget = g.max_tokens, .tokens_used = g.tokens_used, .time_used_seconds = elapsed, .created_at = g.started_at_ms },
        .remaining_tokens = remaining,
        .completion_budget_report = if (complete and !gate_pending) try a.print("Used {d} of {d} tokens in {d}s.", .{ g.tokens_used, g.max_tokens, elapsed }) else null,
        .gate_pending = gate_pending,
    }, .{});
}

const Row = struct {
    id: S,
    label: ?S,
    instruction: S,
    delivery_mode: Delivery,
    schedule: struct { kind: S = "every", every_ms: i64 },
    status: S,
    run_count: u64,
    last_error: ?S,
    created_at_ms: ?i64,
    updated_at_ms: ?i64,
    next_run_at_ms: ?i64,
    last_run_at_ms: ?i64,

    fn from(t: Schedule) Row {
        return .{
            .id = t.id,
            .label = t.label,
            .instruction = t.prompt,
            .delivery_mode = t.delivery_mode.?,
            .schedule = .{ .every_ms = t.every_seconds.? * 1000 },
            .status = switch (t.status) {
                .scheduled, .running => "active",
                .failed => "paused",
                else => @tagName(t.status),
            },
            .run_count = t.run_count,
            .last_error = if (t.status == .failed) t.reason else null,
            .created_at_ms = t.created_at_ms,
            .updated_at_ms = t.updated_at_ms,
            .next_run_at_ms = t.next_at_ms,
            .last_run_at_ms = t.last_run_at_ms,
        };
    }
};

fn heartbeat(s: *Session, a: Allocator, state: *tasks.State, cmd: S, p: std.json.ObjectMap) ![]u8 {
    const now = s.rt.nowMs();
    if (eq(u8, cmd, "rlm_heartbeat.list")) {
        const all = frames.getBoolField(p, "include_inactive") orelse false;
        var rows: std.ArrayList(Row) = .empty;
        for (state.schedules) |t| {
            if (!t.agent_owned or (!all and (t.status == .cancelled or t.status == .completed))) continue;
            try rows.append(a, Row.from(t));
        }
        return json(s.allocator, .{ .heartbeats = rows.items }, .{});
    }
    const create = eq(u8, cmd, "rlm_heartbeat.create");
    const delete = eq(u8, cmd, "rlm_heartbeat.delete");
    if (!create and !delete and !eq(u8, cmd, "rlm_heartbeat.update")) return error.UnknownHeartbeatCommand;
    const task = if (create) blk: {
        var id: [8]u8 = undefined;
        s.rt.io.random(&id);
        var list = std.ArrayList(Schedule).fromOwnedSlice(state.schedules);
        try list.append(a, .{
            .id = try a.dupe(u8, &std.fmt.bytesToHex(id, .lower)),
            .agent_owned = true,
            .prompt = try text(p, "instruction"),
            .delivery_mode = .steer,
            .every_seconds = 300,
            .created_at_ms = now,
            .next_at_ms = null,
        });
        state.schedules = list.items;
        break :blk &state.schedules[state.schedules.len - 1];
    } else blk: {
        const id = try text(p, "id");
        for (state.schedules) |*t| {
            if (t.agent_owned and t.status != .cancelled and eq(u8, t.id, id)) break :blk t;
        }
        if (delete) return s.allocator.dupe(u8, "{\"heartbeat\":null}");
        return error.UnknownAgentHeartbeat;
    };
    if (delete) {
        task.status = .cancelled;
        task.next_at_ms = null;
    } else {
        if (!create and p.count() <= 1) return error.NoHeartbeatChanges;
        if (p.contains("instruction")) task.prompt = try text(p, "instruction");
        if (frames.getStringField(p, "label")) |label| task.label = if (label.len > 0) label else null;
        if (frames.getStringField(p, "delivery_mode")) |mode| task.delivery_mode = std.meta.stringToEnum(Delivery, mode) orelse return error.InvalidHeartbeatDelivery;
        if (try tasks.positive(p, "every_seconds")) |every| task.every_seconds = every;
        if (frames.getStringField(p, "status")) |status| {
            if (eq(u8, status, "pause")) {
                task.status = .paused;
                task.next_at_ms = null;
            } else if (eq(u8, status, "resume")) {
                task.status = .scheduled;
                task.reason = "";
            } else return error.InvalidHeartbeatStatus;
        }
        if (task.status == .scheduled and (create or p.contains("every_seconds") or p.contains("status")))
            task.next_at_ms = try task.nextRecurrence(now);
    }
    task.updated_at_ms = now;
    try tasks.save(s, a, state.*);
    return json(s.allocator, .{ .heartbeat = Row.from(task.*) }, .{});
}

pub fn fire(s: *Session, a: Allocator, task: Schedule) !S {
    if (!task.agent_owned) return task.prompt;
    var id: [16]u8 = undefined;
    s.rt.io.random(&id);
    const notice = try a.print("[inbox heartbeat {s}] Read the scheduled instruction with await rlm.inbox_read(inbox_class=\"heartbeat\").", .{task.id});
    try inbox.append(s, null, .{
        .id = &std.fmt.bytesToHex(id, .lower),
        .inbox_class = "heartbeat",
        .sender_kind = "rlm_heartbeat",
        .sender = task.label orelse task.id,
        .sender_session_id = s.id,
        .arrived_at_ms = @intCast(s.rt.nowMs()),
        .message = task.prompt,
    });
    return notice;
}
