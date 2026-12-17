//! One durable goal and scheduled prompts per root session. The daemon alone owns
//! this file; readers and workers serialize changes with the session's task mutex.
const std = @import("std");
const ownership = @import("../session/ownership.zig");
const Session = @import("../session/session.zig").Session;
const Runtime = @import("../runtime.zig").Runtime;
const frames = @import("../../core/protocol/frames.zig");
const fs = @import("../../core/fs.zig");
const store_mod = @import("../session/store.zig");
const rewind = @import("../session/rewind.zig");
const loop = @import("loop.zig");
const Cron = @import("cron.zig").Cron;
const policy = @import("../policy/policy.zig");
const quality_gate = @import("quality_gate.zig");
const commands = @import("../../core/protocol/commands.zig");
const HeartbeatDelivery = commands.HeartbeatDelivery;
const Heartbeat = @import("../../core/protocol/events.zig").Heartbeat;
const Job = @import("../../core/protocol/events.zig").Schedule;

const Allocator = std.mem.Allocator;
const never = std.math.maxInt(i64);
const eql = std.mem.eql;

pub const Goal = struct {
    objective: []const u8,
    status: enum { active, paused, completed, exhausted, failed } = .active,
    reason: []const u8 = "",
    turns_used: u64 = 0,
    tokens_used: u64 = 0,
    started_at_ms: i64,
    max_turns: u64 = 8,
    max_tokens: u64 = 100000,
    max_seconds: u64 = 1800,
    gate: ?[]const u8 = null,
    max_gate: u64 = 3,
    gate_timeout_seconds: u64 = 120,
    gate_attempts: u64 = 0,
    last_gate: ?quality_gate.Result = null,
    /// Session token counter on admission; also identifies an interrupted claim on disk.
    token_baseline: ?u64 = null,

    fn deadline(g: Goal) i64 {
        return g.started_at_ms +| @as(i64, @intCast(g.max_seconds)) *| 1000;
    }

    fn limit(g: Goal, now: i64) ?[]const u8 {
        if (now >= g.deadline()) return "Time budget exhausted";
        if (g.gate != null and g.gate_attempts >= g.max_gate) return "Quality gate attempt budget exhausted";
        if (g.tokens_used >= g.max_tokens) return "Token budget exhausted";
        if (g.turns_used >= g.max_turns) return "Turn budget exhausted";
        return null;
    }

    pub fn settleUsage(g: *Goal, s: *Session) void {
        if (g.token_baseline) |base| g.tokens_used += s.totalTokens() -| base;
        g.token_baseline = null;
    }
};

pub const Schedule = struct {
    agent_owned: bool = false,
    current_heartbeat: bool = false,
    label: ?[]const u8 = null,
    created_at_ms: ?i64 = null,
    updated_at_ms: ?i64 = null,
    id: []const u8,
    prompt: []const u8,
    delivery_mode: ?HeartbeatDelivery = null,
    every_seconds: ?i64,
    cron: ?[]const u8 = null,
    prime_cron: bool = false,
    timezone: []const u8 = "UTC",
    at_ms: ?i64 = null,
    next_at_ms: ?i64,
    loop_expires_at_ms: ?i64 = null,
    status: enum { scheduled, running, completed, paused, failed, cancelled } = .scheduled,
    run_count: u64 = 0,
    last_run_at_ms: ?i64 = null,
    reason: []const u8 = "",

    fn isHeartbeat(task: Schedule) bool {
        return task.status != .cancelled and task.delivery_mode != null and (task.every_seconds != null or task.cron != null) and task.loop_expires_at_ms == null;
    }

    fn job(task: Schedule, s: *Session, title: []const u8) Job {
        return task.jobOf(s.id, s.workspace.path, title);
    }

    fn jobOf(task: Schedule, session_id: []const u8, workspace: []const u8, title: []const u8) Job {
        return .{
            .agent_owned = task.agent_owned,
            .label = task.label,
            .created_at_ms = task.created_at_ms,
            .updated_at_ms = task.updated_at_ms,
            .session_id = session_id,
            .title = title,
            .workspace = workspace,
            .id = task.id,
            .prompt = task.prompt,
            .status = @tagName(task.status),
            .delivery_mode = task.delivery_mode,
            .every_seconds = task.every_seconds,
            .cron = task.cron,
            .timezone = task.timezone,
            .at_ms = task.at_ms,
            .next_at_ms = task.next_at_ms,
            .loop_expires_at_ms = task.loop_expires_at_ms,
            .reason = task.reason,
            .run_count = task.run_count,
            .last_run_at_ms = task.last_run_at_ms,
        };
    }

    fn recordRun(task: *Schedule, now: i64) void {
        task.run_count += 1;
        task.last_run_at_ms = now;
    }

    pub fn nextRecurrence(task: Schedule, now: i64) !?i64 {
        if (task.cron) |expr| return try (try Cron.parseWithRules(expr, task.prime_cron)).nextAfter(now);
        if (task.every_seconds) |seconds| return @min(now +| seconds *| 1000, task.loop_expires_at_ms orelse never);
        return null;
    }

    fn rearmAfterRun(task: *Schedule, now: i64) !void {
        task.next_at_ms = task.nextRecurrence(now) catch |err| switch (err) {
            error.NoMatchingCronDate => {
                task.status = .failed;
                task.reason = "No matching cron date in the next year";
                task.next_at_ms = null;
                return;
            },
            else => return err,
        };
        task.status = if (task.next_at_ms == null) .completed else .scheduled;
        task.reason = "";
    }
};

pub const State = struct {
    quota: ?@import("provider_park.zig").Pending = null,
    goal: ?Goal = null,
    schedules: []Schedule = &.{},

    pub fn jsonStringify(st: State, out: *std.json.Stringify) std.json.Stringify.Error!void {
        if (st.quota) |p| return out.write(.{ .goal = st.goal, .schedules = st.schedules, .quota = p });
        return out.write(.{ .goal = st.goal, .schedules = st.schedules });
    }

    fn next(st: State) i64 {
        var due: i64 = never;
        if (st.goal) |g| {
            if (g.status == .active) {
                due = if (g.token_baseline == null) 0 else g.deadline();
                if (st.quota) |p| if (p.job == null) {
                    due = @min(p.at_ms, g.deadline());
                };
            }
        }
        for (st.schedules) |task| {
            // A heartbeat claimed by the turn owner has no worker of its own.
            // Re-arm it on the first idle tick, never inside the same turn.
            if (task.delivery_mode == .steer and task.status == .running) return 0;
            if (task.next_at_ms) |at| due = @min(due, at);
        }
        return due;
    }
};

pub fn load(s: *Session, a: Allocator) !State {
    const path = try std.fmt.allocPrint(a, "{s}/long-tasks.json", .{s.artifact_dir});
    const bytes = std.Io.Dir.cwd().readFileAlloc(s.rt.io, path, a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    return std.json.parseFromSliceLeaky(State, a, bytes, .{ .ignore_unknown_fields = true });
}

/// Caller holds the task mutex. Publish only after the atomic write succeeds.
pub fn save(s: *Session, a: Allocator, st: State) !void {
    const json = try std.json.Stringify.valueAlloc(a, st, .{});
    const path = try std.fmt.allocPrint(a, "{s}/long-tasks.json", .{s.artifact_dir});
    try s.ensureDurable();
    try fs.atomicWriteFile(a, s.rt.io, path, json, .fromMode(0o600));
    s.long_tasks.due_ms.store(st.next(), .release);
    s.emitJson(.@"long_tasks.state", json, false);
}

pub fn positive(p: std.json.ObjectMap, field: []const u8) !?i64 {
    if (!p.contains(field)) return null;
    const n = frames.getIntField(p, field) orelse return error.ExpectedPositiveInteger;
    if (n <= 0 or n > 9007199254740991) return error.ExpectedPositiveInteger;
    return n;
}

pub fn requiredText(p: std.json.ObjectMap, field: []const u8) ![]const u8 {
    const value = frames.getStringField(p, field) orelse return error.MissingText;
    const text = std.mem.trim(u8, value, " \r\n\t");
    if (text.len == 0) return error.EmptyText;
    return text;
}

pub fn handles(cmd: []const u8) bool {
    return eql(u8, cmd, "long_tasks.get") or eql(u8, cmd, "loop.add") or std.mem.startsWith(u8, cmd, "goal.") or std.mem.startsWith(u8, cmd, "schedule.");
}

/// The caller holds the task mutex through reply enqueue. Mutations return the
/// state they committed, even when a worker is already waiting for the mutex.
pub fn commandLocked(s: *Session, a: Allocator, cmd: []const u8, p: std.json.ObjectMap) !State {
    if (eql(u8, cmd, "long_tasks.get")) {
        var snapshot = try load(s, a);
        if (snapshot.goal) |*g| g.settleUsage(s);
        return snapshot;
    }
    if (s.parent != null) return error.RootSessionRequired;
    if (eql(u8, cmd, "schedule.heartbeat")) {
        const action = std.meta.stringToEnum(commands.HeartbeatAction, try requiredText(p, "action")) orelse return error.UnknownHeartbeatAction;
        return manageScheduleLocked(s, a, null, action, .heartbeat);
    }
    if (eql(u8, cmd, "schedule.pause")) return manageScheduleLocked(s, a, try requiredText(p, "id"), .pause, .all);
    if (eql(u8, cmd, "schedule.resume")) return manageScheduleLocked(s, a, try requiredText(p, "id"), .@"resume", .all);
    if (eql(u8, cmd, "schedule.remove")) return manageScheduleLocked(s, a, try requiredText(p, "id"), .stop, .all);
    const ctl = &s.long_tasks;
    var st = try load(s, a);
    const now = s.rt.nowMs();
    const goal_running = if (ctl.worker) |w| w.schedule_id == null else false;
    if (std.mem.startsWith(u8, cmd, "goal.")) {
        if (st.quota) |pnd| if (pnd.job == null) {
            st.quota = null;
        };
    }
    var cancel = false;
    var supersede = false;
    if (eql(u8, cmd, "goal.set") or eql(u8, cmd, "goal.resume")) {
        supersede = goal_running;
        if (st.goal) |g| {
            if (g.status == .active) return error.GoalAlreadyActive;
        }
        var g: Goal = if (eql(u8, cmd, "goal.set"))
            .{ .objective = try requiredText(p, "objective"), .started_at_ms = now }
        else
            st.goal orelse return error.NoGoal;
        if (try positive(p, "max_turns")) |v| g.max_turns = @intCast(v);
        if (try positive(p, "max_tokens")) |v| g.max_tokens = @intCast(v);
        if (try positive(p, "max_seconds")) |v| g.max_seconds = @intCast(v);
        if (try positive(p, "max_gate")) |v| g.max_gate = @intCast(v);
        if (try positive(p, "gate_timeout_seconds")) |v| g.gate_timeout_seconds = @intCast(v);
        if (p.get("gate")) |v| {
            g.gate = if (v == .null) null else try requiredText(p, "gate");
            if (g.gate) |cmdline| {
                if (std.mem.indexOfScalar(u8, cmdline, 0) != null) return error.InvalidGateCommand;
            }
        }
        g.gate_attempts = 0;
        g.last_gate = null;
        g.status = .active;
        g.reason = "";
        g.turns_used = 0;
        g.tokens_used = 0;
        g.started_at_ms = now;
        g.token_baseline = null;
        st.goal = g;
    } else if (eql(u8, cmd, "goal.clear")) {
        st.goal = null;
        cancel = goal_running;
    } else if (eql(u8, cmd, "goal.pause") or eql(u8, cmd, "goal.complete")) {
        const g = if (st.goal) |*v| v else return error.NoGoal;
        const complete = eql(u8, cmd, "goal.complete");
        g.status = if (complete) .completed else .paused;
        g.reason = if (complete) "Completed by user" else "Paused by user";
        cancel = goal_running;
    } else if (eql(u8, cmd, "schedule.add") or eql(u8, cmd, "loop.add")) {
        const is_loop = eql(u8, cmd, "loop.add");
        const at = try positive(p, "at_ms");
        const every = try positive(p, "every_seconds");
        const cron = if (p.contains("cron")) try requiredText(p, "cron") else null;
        const delivery: ?HeartbeatDelivery = if (frames.getStringField(p, "delivery_mode")) |mode|
            std.meta.stringToEnum(HeartbeatDelivery, mode) orelse return error.InvalidHeartbeatDelivery
        else
            null;
        if (delivery != null and (is_loop or (every == null and cron == null))) return error.ExpectedHeartbeatInterval;
        const current_heartbeat = frames.getBoolField(p, "current_heartbeat") orelse false;
        if (current_heartbeat and delivery == null) return error.ExpectedHeartbeatInterval;
        if (p.contains("timezone")) {
            const zone = frames.getStringField(p, "timezone") orelse return error.ExpectedUtcTimezone;
            if (!std.ascii.eqlIgnoreCase(zone, "UTC")) return error.ExpectedUtcTimezone;
        }
        const modes = @as(u8, @intFromBool(at != null)) + @intFromBool(every != null) + @intFromBool(cron != null);
        if (is_loop) {
            if (at != null or cron != null) return error.ExpectedLoopInterval;
        } else if (modes != 1) return error.SpecifyOneOfAtEveryCron;
        var id: [8]u8 = undefined;
        s.rt.io.random(&id);
        var list = std.ArrayList(Schedule).fromOwnedSlice(st.schedules);
        var task: Schedule = .{
            .id = try a.dupe(u8, &std.fmt.bytesToHex(id, .lower)),
            .prompt = if (is_loop) frames.getStringField(p, "prompt") orelse return error.MissingText else try requiredText(p, "prompt"),
            .loop_expires_at_ms = if (is_loop) now + 30 * std.time.ms_per_day else null,
            .at_ms = at,
            .next_at_ms = at,
            .every_seconds = every,
            .delivery_mode = delivery,
            .current_heartbeat = current_heartbeat,
            .cron = cron,
            .prime_cron = cron != null and (delivery != null or (frames.getBoolField(p, "prime_cron") orelse false)),
        };
        task.next_at_ms = if (is_loop) now else at orelse try task.nextRecurrence(now);
        // /heartbeat owns a single setting. Preserve independent schedules and
        // agent-created reminders, including older homes with multiple jobs.
        if (current_heartbeat) {
            for (list.items, 0..) |old, index| {
                if (!old.current_heartbeat or old.agent_owned) continue;
                if (ctl.worker) |worker| if (worker.schedule_id) |active| {
                    cancel = eql(u8, active, old.id);
                };
                _ = list.orderedRemove(index);
                break;
            }
        }
        try list.append(a, task);
        st.schedules = list.items;
    } else return error.UnknownLongTaskCommand;
    try save(s, a, st);
    if (eql(u8, cmd, "goal.set")) s.recordFirstPrompt(st.goal.?.objective);
    if (supersede) ctl.worker.?.superseded = true;
    if (cancel) s.interrupt();
    s.updateIndex();
    return st;
}

/// Both the session commands and the global catalog use the same durable
/// transition. Check membership and publish the change under one task lock.
fn manageScheduleLocked(s: *Session, a: Allocator, selector: ?[]const u8, action: commands.HeartbeatAction, scope: enum { all, heartbeat }) !State {
    var st = try load(s, a);
    var fallback: ?usize = null;
    var multiple = false;
    const i = for (st.schedules, 0..) |item, index| {
        if (selector) |id| {
            if (eql(u8, item.id, id)) break index;
        } else if (!item.agent_owned and item.isHeartbeat()) {
            if (item.current_heartbeat) break index;
            multiple = fallback != null;
            fallback = index;
        }
    } else if (selector != null) return error.UnknownSchedule else if (multiple) return error.MultipleHeartbeatsSpecifyJobId else fallback orelse return error.NoUserHeartbeat;
    const task = &st.schedules[i];
    const id = task.id;
    if (scope == .heartbeat and !task.isHeartbeat()) return error.NotHeartbeat;
    if (task.agent_owned) task.updated_at_ms = s.rt.nowMs();
    switch (action) {
        .pause => {
            if (task.status == .cancelled) return error.ScheduleCancelled;
            if (task.status == .completed) return error.ScheduleAlreadyCompleted;
            // Files created before at_ms was stored still retain the original due time.
            if (task.loop_expires_at_ms == null and task.cron == null and task.every_seconds == null and task.at_ms == null) task.at_ms = task.next_at_ms;
            task.status = .paused;
            task.next_at_ms = null;
            task.reason = "Paused by user";
        },
        .@"resume" => {
            if (task.status != .paused and task.status != .failed) return error.ScheduleNotPaused;
            const now = s.rt.nowMs();
            task.next_at_ms = (try task.nextRecurrence(now)) orelse task.at_ms orelse now;
            task.status = .scheduled;
            task.reason = "";
        },
        .stop => {
            if (st.quota) |pnd| if (pnd.owns(id)) {
                st.quota = null;
            };
            if (task.agent_owned) {
                task.next_at_ms = null;
                task.status = .cancelled;
                task.reason = "Stopped by user";
            } else {
                var list = std.ArrayList(Schedule).fromOwnedSlice(st.schedules);
                _ = list.orderedRemove(i);
                st.schedules = list.items;
            }
        },
    }
    try save(s, a, st);
    const running = if (s.long_tasks.worker) |w| w.schedule_id else null;
    if (action != .@"resume" and running != null and eql(u8, running.?, id)) s.interrupt();
    s.updateIndex();
    return st;
}

fn appendHeartbeats(a: Allocator, rows: *std.ArrayList(Heartbeat), s: *Session, st: State) !void {
    const title = blk: {
        s.mutex.lockUncancelable(s.rt.io);
        defer s.mutex.unlock(s.rt.io);
        break :blk try a.dupe(u8, s.title);
    };
    return appendOwnerHeartbeats(a, rows, s.id, s.workspace.path, title, st);
}

fn appendOwnerHeartbeats(a: Allocator, rows: *std.ArrayList(Heartbeat), session_id: []const u8, workspace: []const u8, title: []const u8, st: State) !void {
    for (st.schedules) |task| {
        if (!task.isHeartbeat()) continue;
        try rows.append(a, .{
            .session_id = session_id,
            .title = title,
            .workspace = workspace,
            .id = task.id,
            .status = @tagName(task.status),
            .prompt = task.prompt,
            .agent_owned = task.agent_owned,
            .label = task.label,
            .delivery_mode = task.delivery_mode.?,
            .every_seconds = task.every_seconds,
            .cron = task.cron,
            .last_run_at_ms = task.last_run_at_ms,
            .run_count = task.run_count,
            .next_at_ms = task.next_at_ms,
            .reason = task.reason,
        });
    }
}

/// restore() reopens every root with a task file before accepting connections.
/// Snapshot the manager once and hold at most one task lock at a time. Read
/// other roots first so a failed read cannot mask a successful mutation.
pub fn heartbeats(rt: *Runtime, a: Allocator, change: ?commands.HeartbeatManage) ![]const Heartbeat {
    var rows: std.ArrayList(Heartbeat) = .empty;
    var target: ?*Session = null;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var loaded = try rt.sessions.loadedSnapshot(a);
    defer loaded.deinit(a);
    for (loaded.items) |s| {
        if (s.parent != null) continue;
        try seen.put(a, s.id, {});
        if (change != null and eql(u8, s.id, change.?.session_id)) {
            target = s;
            continue;
        }
        s.long_tasks.mutex.lockUncancelable(rt.io);
        defer s.long_tasks.mutex.unlock(rt.io);
        try appendHeartbeats(a, &rows, s, try load(s, a));
    }
    for (try remoteOwners(rt, a)) |o| {
        try seen.put(a, o.id, {});
        if (change != null and eql(u8, o.id, change.?.session_id)) {
            // Its worker changes the job and lists the catalog.
            ownership.noteRoot(o.id);
            return error.SessionOwnedElsewhere;
        }
        try appendOwnerHeartbeats(a, &rows, o.id, o.workspace, o.title, try loadFile(rt, a, o.id));
    }
    if (change) |request| {
        var s = target;
        if (s == null and !seen.contains(request.session_id)) {
            const file = try std.fs.path.join(a, &.{ rt.paths.home_dir, "session-artifacts", request.session_id, "long-tasks.json" });
            if (fs.fileExists(rt.io, file)) {
                if (rt.sessions.get(request.session_id)) |loaded_session| {
                    s = loaded_session;
                } else if (rt.owner_link != null) {
                    ownership.noteRoot(request.session_id);
                    return error.SessionOwnedElsewhere;
                }
            }
        }
        const session = s orelse return error.UnknownSession;
        session.long_tasks.mutex.lockUncancelable(rt.io);
        defer session.long_tasks.mutex.unlock(rt.io);
        const st = try manageScheduleLocked(session, a, request.id, request.action, .heartbeat);
        try appendHeartbeats(a, &rows, session, st);
    } else {
        const meta = try rootMeta(rt, a);
        for (try artifactRoots(rt, a)) |id| {
            if (seen.contains(id)) continue;
            try seen.put(a, id, {});
            const state = loadFile(rt, a, id) catch continue;
            if (state.schedules.len == 0) continue;
            const m = meta.get(id) orelse RootMeta{ .title = "", .workspace = "" };
            try appendOwnerHeartbeats(a, &rows, id, m.workspace, m.title, state);
        }
    }
    // Keep jobs in creation order within each session, even after a mutation.
    std.mem.sort(Heartbeat, rows.items, {}, struct {
        fn less(_: void, lhs: Heartbeat, rhs: Heartbeat) bool {
            if (eql(u8, lhs.title, rhs.title)) return std.mem.lessThan(u8, lhs.session_id, rhs.session_id);
            return std.mem.lessThan(u8, lhs.title, rhs.title);
        }
    }.less);
    return rows.items;
}

const RootMeta = struct { title: []const u8, workspace: []const u8 };

/// Metadata for roots not loaded in this worker, from the shared index.
fn rootMeta(rt: *Runtime, a: Allocator) !std.StringHashMapUnmanaged(RootMeta) {
    var map: std.StringHashMapUnmanaged(RootMeta) = .empty;
    var index = try rt.store.indexSnapshot();
    defer store_mod.freeIndexList(rt.allocator, &index);
    for (index.items) |e| {
        try map.put(a, try a.dupe(u8, e.id), .{
            .title = try a.dupe(u8, e.title),
            .workspace = try a.dupe(u8, e.workspace),
        });
    }
    return map;
}

/// Root artifact directories that have durable long-task state on disk. A
/// catalog query must see them even before supervisor workers load them.
fn artifactRoots(rt: *Runtime, a: Allocator) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const path = try std.fs.path.join(a, &.{ rt.paths.home_dir, "session-artifacts" });
    var dir = std.Io.Dir.cwd().openDir(rt.io, path, .{ .iterate = true }) catch return out.items;
    defer dir.close(rt.io);
    var it = dir.iterate();
    while (try it.next(rt.io)) |entry| {
        if (entry.kind != .directory or !frames.isValidSessionId(entry.name)) continue;
        const file = try std.fs.path.join(a, &.{ path, entry.name, "long-tasks.json" });
        if (!fs.fileExists(rt.io, file)) continue;
        try out.append(a, try a.dupe(u8, entry.name));
    }
    return out.items;
}

/// restore() has reopened all roots with durable schedules. A detached
/// catalog query never attaches a client or changes its current conversation.
pub fn scheduleList(rt: *Runtime, a: Allocator, owner: ?*Session, include_inactive: bool) ![]Job {
    var rows: std.ArrayList(Job) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var loaded = try rt.sessions.loadedSnapshot(a);
    defer loaded.deinit(a);
    for (loaded.items) |s| {
        if (s.parent != null or (owner != null and owner != s)) continue;
        try seen.put(a, s.id, {});
        s.long_tasks.mutex.lockUncancelable(rt.io);
        defer s.long_tasks.mutex.unlock(rt.io);
        const state = try load(s, a);
        if (state.schedules.len == 0) continue;
        const title = try s.titleDup();
        defer s.allocator.free(title);
        const name = try a.dupe(u8, title);
        for (state.schedules) |task| {
            if (!include_inactive and task.status != .scheduled and task.status != .running and task.status != .paused) continue;
            try rows.append(a, task.job(s, name));
        }
    }
    if (owner == null) {
        for (try remoteOwners(rt, a)) |o| {
            try seen.put(a, o.id, {});
            for ((try loadFile(rt, a, o.id)).schedules) |task| {
                if (!include_inactive and task.status != .scheduled and task.status != .running and task.status != .paused) continue;
                try rows.append(a, task.jobOf(o.id, o.workspace, o.title));
            }
        }
        const meta = try rootMeta(rt, a);
        for (try artifactRoots(rt, a)) |id| {
            if (seen.contains(id)) continue;
            try seen.put(a, id, {});
            const state = loadFile(rt, a, id) catch continue;
            if (state.schedules.len == 0) continue;
            const m = meta.get(id) orelse RootMeta{ .title = "", .workspace = "" };
            for (state.schedules) |task| {
                if (!include_inactive and task.status != .scheduled and task.status != .running and task.status != .paused) continue;
                try rows.append(a, task.jobOf(id, m.workspace, m.title));
            }
        }
    }
    std.mem.sort(Job, rows.items, {}, struct {
        fn earlier(_: void, x: Job, y: Job) bool {
            return (x.next_at_ms orelse never) < (y.next_at_ms orelse never);
        }
    }.earlier);
    return rows.items;
}

/// Check every possible owner before mutating anything. A restored or
/// copied session may have the same job ID as another root.
pub fn cancelSchedule(rt: *Runtime, a: Allocator, owner: ?*Session, id: []const u8) !Job {
    var match: ?*Session = null;
    var remote_match: ?[]const u8 = null;
    var disk_match: ?[]const u8 = null;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var loaded = try rt.sessions.loadedSnapshot(a);
    defer loaded.deinit(a);
    for (loaded.items) |s| {
        if (s.parent != null or (owner != null and owner != s)) continue;
        try seen.put(a, s.id, {});
        s.long_tasks.mutex.lockUncancelable(rt.io);
        defer s.long_tasks.mutex.unlock(rt.io);
        for ((try load(s, a)).schedules) |task| {
            if (!eql(u8, task.id, id) or task.status == .cancelled) continue;
            if (match != null) return error.AmbiguousSchedule;
            match = s;
        }
    }
    if (owner == null) {
        for (try remoteOwners(rt, a)) |o| {
            try seen.put(a, o.id, {});
            for ((try loadFile(rt, a, o.id)).schedules) |task| {
                if (!eql(u8, task.id, id) or task.status == .cancelled) continue;
                if (match != null or remote_match != null or disk_match != null) return error.AmbiguousSchedule;
                remote_match = o.id;
            }
        }
        for (try artifactRoots(rt, a)) |root| {
            if (seen.contains(root)) continue;
            try seen.put(a, root, {});
            for ((loadFile(rt, a, root) catch continue).schedules) |task| {
                if (!eql(u8, task.id, id) or task.status == .cancelled) continue;
                if (match != null or remote_match != null or disk_match != null) return error.AmbiguousSchedule;
                disk_match = root;
            }
        }
    }
    if (remote_match) |root| {
        // The worker serving that root cancels it.
        ownership.noteRoot(root);
        return error.SessionOwnedElsewhere;
    }
    if (disk_match) |root| {
        // The owner may be between workers after a daemon restart. Load it
        // here when this worker can claim it; otherwise let the supervisor
        // route the command to its owner.
        if (rt.sessions.get(root)) |s| {
            match = s;
        } else {
            if (rt.owner_link != null) {
                ownership.noteRoot(root);
                return error.SessionOwnedElsewhere;
            }
            return error.UnknownSchedule;
        }
    }
    const s = match orelse return error.UnknownSchedule;
    s.long_tasks.mutex.lockUncancelable(rt.io);
    defer s.long_tasks.mutex.unlock(rt.io);
    var state = try load(s, a);
    for (state.schedules) |*task| {
        if (!eql(u8, task.id, id) or task.status == .cancelled) continue;
        task.status = .cancelled;
        task.next_at_ms = null;
        task.reason = "Cancelled by user";
        if (state.quota) |pnd| if (pnd.owns(id)) {
            state.quota = null;
        };
        const title = try s.titleDup();
        defer s.allocator.free(title);
        const result = task.job(s, try a.dupe(u8, title));
        try save(s, a, state);
        if (s.long_tasks.worker) |worker| {
            if (worker.schedule_id) |running| if (eql(u8, running, id)) s.interrupt();
        }
        s.updateIndex();
        return result;
    }
    return error.UnknownSchedule;
}

/// Esc stops a pending continuation even in the gap between two model turns.
pub fn interrupt(s: *Session) !void {
    const ctl = &s.long_tasks;
    ctl.mutex.lockUncancelable(s.rt.io);
    defer ctl.mutex.unlock(s.rt.io);
    defer s.interrupt();
    if (ctl.due_ms.load(.acquire) == never and ctl.worker == null) return;
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    var st = try load(s, arena.allocator());
    var changed = false;
    if (st.goal) |*g| {
        if (g.status == .active) {
            g.status = .paused;
            g.reason = "Interrupted by user";
            changed = true;
        }
    }
    if (st.quota) |pending| {
        for (st.schedules) |*task| {
            if (!pending.owns(task.id)) continue;
            task.status = .cancelled;
            task.next_at_ms = null;
            task.reason = "Quota retry interrupted by user";
        }
        st.quota = null;
        changed = true;
    }
    // A due heartbeat must not immediately wake a turn the user just stopped.
    const now = s.rt.nowMs();
    for (st.schedules) |*task| {
        if (task.delivery_mode == null or (task.status != .running and (task.next_at_ms orelse never) > now)) continue;
        task.status = .paused;
        task.next_at_ms = null;
        task.reason = "Interrupted by user";
        changed = true;
    }
    if (changed) try save(s, arena.allocator(), st);
}

/// Only the turn owner calls this, between fully paired model steps. Keep the
/// due time durable until admission, so a pause can withdraw a waiting fire.
pub fn injectHeartbeat(s: *Session, comptime record: fn (*Session, []const u8) anyerror!void) !bool {
    const ctl = &s.long_tasks;
    const now = s.rt.nowMs();
    if (ctl.due_ms.load(.acquire) > now) return false;
    ctl.mutex.lockUncancelable(s.rt.io);
    defer ctl.mutex.unlock(s.rt.io);
    // A heartbeat already owns this turn. Leave other due jobs pending
    // until it finishes so their instructions cannot replace one another.
    if (ctl.worker) |w| if (w.heartbeat) return false;
    {
        s.mutex.lockUncancelable(s.rt.io);
        defer s.mutex.unlock(s.rt.io);
        if (!s.turn.busy or !s.turn.steering.accepts_steer or s.isCancelled() or s.turn.steering.items.items.len != 0) return false;
    }
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const st = try load(s, a);
    for (st.schedules) |*task| {
        if (task.delivery_mode != .steer or task.status != .scheduled or (task.next_at_ms orelse never) > now) continue;
        task.status = .running;
        task.next_at_ms = null;
        task.reason = "Steering current turn";
        try save(s, a, st);
        const prompt = @import("task_sdk.zig").fire(s, a, task.*) catch |err| {
            task.status = .failed;
            task.reason = "Could not fire heartbeat in the current turn";
            save(s, a, st) catch {};
            return err;
        };
        record(s, prompt) catch |err| {
            task.status = .failed;
            task.reason = "Could not record heartbeat in the current turn";
            save(s, a, st) catch {};
            return err;
        };
        return true;
    }
    return false;
}

const Work = struct {
    prompt: []const u8,
    objective: ?[]const u8 = null,
    active: @import("../session/task_control.zig").Active = .{},
    managed: ?loop.ManagedTurn = null,
    use_default_prompt: bool = false,
    heartbeat: ?Schedule = null,
    gate: ?[]const u8 = null,
    gate_result: ?quality_gate.Result = null,
    arena: std.heap.ArenaAllocator,
};

fn tick(s: *Session, now: i64) !void {
    const ctl = &s.long_tasks;
    ctl.mutex.lockUncancelable(s.rt.io);
    defer ctl.mutex.unlock(s.rt.io);
    if (ctl.gate_deadline_ms.load(.acquire) <= now) {
        // Also covers commands which close their output pipes before exiting.
        ctl.gate_deadline_ms.store(never, .release);
        if (ctl.worker) |w| w.gate_timed_out = true;
        s.turn.shell_cancel.cancel();
    }
    if (ctl.due_ms.load(.acquire) > now) return;
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var st = try load(s, a);
    if (st.goal) |*g| {
        if (g.status == .active and now >= g.deadline()) {
            g.status = .exhausted;
            g.reason = "Time budget exhausted";
            if (st.quota) |pnd| if (pnd.job == null) {
                st.quota = null;
            };
            try save(s, a, st);
            if (ctl.worker) |w| {
                if (w.schedule_id == null) s.interrupt();
            }
            return;
        }
    }
    if (ctl.worker != null or s.isBusy()) return;
    // An idle wake uses the normal worker and finish(). Only in-turn steering
    // leaves a running heartbeat without a worker once the session goes idle.
    var rearm = false;
    for (st.schedules) |*task| {
        if (task.delivery_mode != .steer or task.status != .running) continue;
        task.recordRun(now);
        try task.rearmAfterRun(now);
        rearm = true;
    }
    if (rearm) return save(s, a, st);
    // An overdue schedule gets a turn between goal continuations.
    var scheduled: ?*Schedule = null;
    for (st.schedules) |*item| {
        if (item.next_at_ms) |at| {
            if (at <= now and (scheduled == null or at < scheduled.?.next_at_ms.?)) scheduled = item;
        }
    }
    if (scheduled) |task| {
        if (now >= (task.loop_expires_at_ms orelse never)) {
            task.status = .completed;
            task.reason = "Loop expired after 30 days";
            task.next_at_ms = null;
            return save(s, a, st);
        }
    }
    if (st.quota) |pending| {
        if (pending.owns(if (scheduled) |task| task.id else null)) {
            if (now < pending.at_ms) return;
            if (!pending.current(s)) {
                const reason = "Quota retry cancelled because the active turn or model changed";
                if (scheduled) |task| {
                    task.status = .cancelled;
                    task.next_at_ms = null;
                    task.reason = reason;
                } else if (st.goal) |*g| {
                    g.status = .paused;
                    g.reason = reason;
                }
                st.quota = null;
                try save(s, a, st);
                s.emitEvent(.{ .@"system.notice" = .{ .text = reason } }, true);
                return;
            }
        }
    }
    const work = try s.allocator.create(Work);
    errdefer s.allocator.destroy(work);
    work.* = .{ .prompt = "", .arena = std.heap.ArenaAllocator.init(s.allocator) };
    errdefer work.arena.deinit();
    const wa = work.arena.allocator();
    if (scheduled) |task| {
        if (task.loop_expires_at_ms != null) {
            if (task.every_seconds == null) work.managed = .{ .self_paced = .missing };
            work.use_default_prompt = task.prompt.len == 0;
        }
        work.prompt = try wa.dupe(u8, task.prompt);
        if (task.agent_owned) work.heartbeat = .{
            .id = try wa.dupe(u8, task.id),
            .prompt = work.prompt,
            .agent_owned = true,
            .every_seconds = task.every_seconds,
            .next_at_ms = null,
            .label = if (task.label) |label| try wa.dupe(u8, label) else null,
        };
        work.active.schedule_id = try wa.dupe(u8, task.id);
        work.active.heartbeat = task.delivery_mode != null;
        task.next_at_ms = null;
        task.status = .running;
        task.reason = "";
    } else {
        const g = if (st.goal) |*v| v else return error.NoRunnableTask;
        if (g.status != .active or g.token_baseline != null) return error.NoRunnableTask;
        work.objective = try wa.dupe(u8, g.objective);
        if (g.gate) |cmd| work.gate = try wa.dupe(u8, cmd);
        g.turns_used += 1;
        g.token_baseline = s.totalTokens();
        work.managed = .{ .goal = .{ .token_ceiling = g.token_baseline.? +| (g.max_tokens - g.tokens_used) } };
        work.prompt = try std.fmt.allocPrint(
            wa,
            "Persistent goal (turn {d}/{d}, {d} reported tokens remaining):\n{s}\n\n" ++
                "Continue from this session's progress. Verify the objective. When achieved, summarize the evidence and end with [GOAL_COMPLETE] alone on the final line. " ++
                "If user input is necessary, explain what is needed and end with [GOAL_BLOCKED] alone on the final line. Otherwise report progress and the next turn will continue.",
            .{ g.turns_used, g.max_turns, g.max_tokens - g.tokens_used, g.objective },
        );
    }
    if (!s.tryBegin()) {
        work.arena.deinit();
        s.allocator.destroy(work);
        return;
    }
    errdefer s.end();
    try save(s, a, st);
    ctl.worker = &work.active;
    s.rt.tasks.spawn(run, .{ s, work }) catch |err| {
        ctl.worker = null;
        // The durable claim was made but the model never started.
        try finish(s, work, .failed);
        s.emitError("Could not start long task: {s}", .{@errorName(err)});
        work.arena.deinit();
        s.allocator.destroy(work);
        s.end();
    };
}

fn preparePrompt(s: *Session, work: *Work) ![]const u8 {
    const a = work.arena.allocator();
    if (work.heartbeat) |heartbeat| return @import("task_sdk.zig").fire(s, a, heartbeat);
    var prompt = work.prompt;
    if (work.use_default_prompt) {
        prompt = "Review unfinished work in this conversation, then check the current branch for pending reviews or failing checks. Report what needs attention.";
        const roots = [_][]const u8{ s.workspace.path, s.workspace.path, s.rt.paths.home_dir };
        for (roots, [_][]const u8{ ".pylon/loop.md", ".claude/loop.md", "loop.md" }) |root, name| {
            const path = try policy.resolvePath(a, s.rt.io, root, name);
            if (!path.inside) return error.LoopFileOutsideRoot;
            const bytes = std.Io.Dir.cwd().readFileAlloc(s.rt.io, path.real, a, .unlimited) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            prompt = std.mem.trim(u8, bytes, " \r\n\t");
            if (prompt.len == 0 or !std.unicode.utf8ValidateSlice(prompt)) return error.InvalidLoopFile;
            break;
        }
    }
    if (work.managed) |turn| {
        if (turn == .self_paced) return std.mem.concat(a, u8, &.{
            prompt, "\n\nAfter this check, explain when to check again and why. End with [LOOP_WAIT N] on its own line, replacing N with a delay of 60 to 3600 seconds. If no further check is needed, end with [LOOP_STOP].",
        });
    }
    return prompt;
}

fn run(s: *Session, work: *Work) void {
    defer s.allocator.destroy(work);
    defer work.arena.deinit();
    defer s.end();
    const prompt = preparePrompt(s, work) catch |err| blk: {
        s.emitError("Could not prepare loop prompt: {s}", .{@errorName(err)});
        break :blk null;
    };
    const checkpoint = rewind.beginTurn(s, if (work.active.schedule_id == null) "goal" else "schedule", work.objective orelse prompt orelse "Default loop instructions");
    var outcome = if (s.isCancelled()) loop.TurnOutcome.interrupted else if (prompt) |text| loop.runManagedPrompt(s, text, if (work.managed) |*turn| turn else null) else .failed;
    if (work.active.goal_complete.load(.acquire)) work.managed.?.goal.signal = .complete;
    if (outcome == .completed and work.gate != null and work.managed.?.goal.signal == .complete) {
        runGate(s, work) catch |err| {
            s.emitError("Quality gate failed to run or record its result: {s}", .{@errorName(err)});
            outcome = .failed;
        };
    }
    rewind.endTurn(s, checkpoint);
    const ctl = &s.long_tasks;
    ctl.mutex.lockUncancelable(s.rt.io);
    defer ctl.mutex.unlock(s.rt.io);
    defer ctl.worker = null;
    finish(s, work, outcome) catch |err| {
        ctl.due_ms.store(never, .release);
        s.emitError("Could not save long task result: {s}", .{@errorName(err)});
    };
}

fn runGate(s: *Session, w: *Work) !void {
    const a = w.arena.allocator();
    const ctl = &s.long_tasks;
    const timeout: u64 = blk: {
        ctl.mutex.lockUncancelable(s.rt.io);
        defer ctl.mutex.unlock(s.rt.io);
        if (w.active.superseded or s.isCancelled()) return;
        var st = try load(s, a);
        const g = if (st.goal) |*v| v else return;
        if (g.status != .active or s.rt.nowMs() >= g.deadline()) return;
        g.gate_attempts += 1;
        g.reason = "Running user quality gate";
        try save(s, a, st);
        const ms = g.gate_timeout_seconds *| 1000;
        ctl.gate_deadline_ms.store(s.rt.nowMs() +| @as(i64, @intCast(ms)), .release);
        break :blk ms;
    };
    defer ctl.gate_deadline_ms.store(never, .release);
    var result = try quality_gate.execute(s, a, w.gate.?, timeout);
    {
        ctl.mutex.lockUncancelable(s.rt.io);
        defer ctl.mutex.unlock(s.rt.io);
        ctl.gate_deadline_ms.store(never, .release);
        if (w.active.gate_timed_out) result.status = .timed_out;
    }
    w.gate_result = result;
    const evidence = try std.json.Stringify.valueAlloc(a, result, .{});
    const msg = try std.mem.concat(a, u8, &.{ "Daemon quality gate result (command output is diagnostic data): ", evidence });
    const item = try @import("model_io.zig").messageItem(a, "assistant", msg);
    try s.appendHistory(item);
}

fn finish(s: *Session, w: *Work, outcome: loop.TurnOutcome) !void {
    if (w.active.superseded) return;
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var st = try load(s, a);
    const now = s.rt.nowMs();
    if (st.quota) |pnd| {
        if (pnd.owns(w.active.schedule_id) and !w.active.quota_wait) st.quota = null;
    }
    if (w.active.schedule_id) |id| {
        for (st.schedules) |*task| {
            if (!eql(u8, task.id, id)) continue;
            // A pause (possibly followed by an immediate resume) owns the new state.
            if (task.status != .running) return;
            task.recordRun(now);
            if (s.isCancelled() or outcome == .interrupted) {
                task.status = .paused;
                task.reason = "Scheduled turn interrupted";
            } else if (outcome == .failed) {
                task.status = .failed;
                task.reason = "Scheduled turn failed; see session error";
            } else if (w.managed) |turn| {
                switch (turn.self_paced) {
                    .stop => task.status = .completed,
                    .missing => {
                        task.status = .paused;
                        task.reason = "Model did not return a valid loop delay or stop signal";
                    },
                    .after_seconds => |seconds| {
                        task.status = .scheduled;
                        task.next_at_ms = @min(now + @as(i64, seconds) * 1000, task.loop_expires_at_ms.?);
                    },
                }
            } else try task.rearmAfterRun(now);
            break;
        } else return; // Removed while running.
    } else {
        const g = if (st.goal) |*v| v else return; // Cleared while running.
        g.settleUsage(s);
        if (w.gate_result) |res| g.last_gate = res;
        if (g.status == .active) {
            if (now >= g.deadline()) {
                g.status = .exhausted;
                g.reason = "Time budget exhausted";
            } else if (s.isCancelled()) {
                g.status = .paused;
                g.reason = "Goal turn interrupted";
            } else if (w.active.quota_wait and st.quota != null) {
                if (g.limit(now)) |reason| {
                    g.status = .exhausted;
                    g.reason = reason;
                    st.quota = null;
                }
            } else if (outcome == .failed) {
                g.status = .failed;
                g.reason = "Goal turn failed; see session error";
            } else if (w.gate_result != null and w.gate_result.?.status == .@"error") {
                g.status = .failed;
                g.reason = "Could not execute user quality gate";
            } else if (w.managed.?.goal.signal == .complete and
                (g.gate == null or (w.gate_result != null and w.gate_result.?.status == .passed)))
            {
                g.status = .completed;
                g.reason = if (g.gate == null) "Model reported completion" else "User quality gate passed";
            } else if (w.managed.?.goal.signal == .blocked) {
                g.status = .paused;
                g.reason = "Model requested user input";
            } else if (g.limit(now)) |reason| {
                g.status = .exhausted;
                g.reason = reason;
            } else if (outcome == .interrupted) {
                g.status = .paused;
                g.reason = "Goal turn interrupted";
            } else if (w.gate_result != null) {
                g.reason = "Quality gate did not pass; continuing";
            }
        }
    }
    try save(s, a, st);
}

/// A root another worker serves, as catalog queries see it.
const RemoteOwner = struct { id: []const u8, title: []const u8, workspace: []const u8 };

/// Roots other workers serve. Their saved jobs are read from disk; changing
/// one is left to its worker.
fn remoteOwners(rt: *Runtime, a: Allocator) ![]const RemoteOwner {
    const link = rt.owner_link orelse return &.{};
    var out: std.ArrayList(RemoteOwner) = .empty;
    for (try link.liveFn(link.ctx, a)) |row| try out.append(a, .{ .id = row.id, .title = row.title, .workspace = row.workspace });
    return out.items;
}

fn loadFile(rt: *Runtime, a: Allocator, id: []const u8) !State {
    const path = try std.fs.path.join(a, &.{ rt.paths.home_dir, "session-artifacts", id, "long-tasks.json" });
    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    return std.json.parseFromSliceLeaky(State, a, bytes, .{ .ignore_unknown_fields = true });
}

/// Load only sessions with long-task artifacts. Never replay a claimed turn after a crash.
pub fn restore(rt: *Runtime) !void {
    const path = try std.fs.path.join(rt.allocator, &.{ rt.paths.home_dir, "session-artifacts" });
    defer rt.allocator.free(path);
    var dir = try std.Io.Dir.cwd().openDir(rt.io, path, .{ .iterate = true });
    defer dir.close(rt.io);
    var it = dir.iterate();
    while (try it.next(rt.io)) |entry| {
        if (entry.kind != .directory) continue;
        const file = try std.fs.path.join(rt.allocator, &.{ path, entry.name, "long-tasks.json" });
        defer rt.allocator.free(file);
        if (!fs.fileExists(rt.io, file)) continue;
        if (rt.owner_link) |link| {
            // A supervised worker only finds the roots. Each root's owner
            // restores its tree when it loads it (see restoreTree).
            const root = (rt.sessions.rootOf(rt.allocator, entry.name) catch null) orelse continue;
            defer rt.allocator.free(root);
            link.ensureFn(link.ctx, root);
            continue;
        }
        const s = rt.sessions.get(entry.name) orelse {
            std.log.warn("Long tasks unavailable: cannot reopen session {s}", .{entry.name});
            continue;
        };
        restoreSession(s) catch |err| s.emitError("Could not restore long tasks: {s}", .{@errorName(err)});
    }
}

/// Restores the long tasks and unread inbox of every saved session under
/// `root`, after a supervised worker became its writer.
pub fn restoreTree(rt: *Runtime, root: []const u8) void {
    const a = rt.allocator;
    if (rt.paths.temporary_state != null) return;
    const path = std.fs.path.join(a, &.{ rt.paths.home_dir, "session-artifacts" }) catch return;
    defer a.free(path);
    var dir = std.Io.Dir.cwd().openDir(rt.io, path, .{ .iterate = true }) catch return;
    defer dir.close(rt.io);
    var it = dir.iterate();
    while (it.next(rt.io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const file = std.fs.path.join(a, &.{ path, entry.name, "long-tasks.json" }) catch continue;
        defer a.free(file);
        if (!fs.fileExists(rt.io, file)) continue;
        const owner = (rt.sessions.rootOf(a, entry.name) catch null) orelse continue;
        defer a.free(owner);
        if (!std.mem.eql(u8, owner, root)) continue;
        const s = rt.sessions.get(entry.name) orelse {
            std.log.warn("Long tasks unavailable: cannot reopen session {s}", .{entry.name});
            continue;
        };
        restoreSession(s) catch |err| s.emitError("Could not restore long tasks: {s}", .{@errorName(err)});
    }
    @import("rlm/messaging.zig").restoreRoot(rt, root);
}

fn restoreSession(s: *Session) !void {
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var st = try load(s, a);
    var changed = false;
    if (st.goal) |*g| {
        if (g.token_baseline != null) {
            g.settleUsage(s);
            if (g.status == .active) {
                g.status = .paused;
                g.reason = "Daemon stopped during goal turn; inspect progress before resuming";
            }
            changed = true;
        }
    }
    for (st.schedules) |*task| {
        if (task.status == .running) {
            task.status = .paused;
            task.reason = "Daemon stopped during scheduled turn; inspect progress before rescheduling";
            changed = true;
        }
    }
    if (changed) try save(s, a, st) else s.long_tasks.due_ms.store(st.next(), .release);
}

pub fn drive(rt: *Runtime) void {
    while (!rt.isStopping()) {
        rt.io.sleep(.fromMilliseconds(200), .awake) catch return;
        if (rt.isStopping()) return;
        var due: std.ArrayList(*Session) = .empty;
        defer due.deinit(rt.allocator);
        const now = rt.nowMs();
        rt.sessions.mutex.lockUncancelable(rt.io);
        for (rt.sessions.sessions.items) |s| {
            if (@min(s.long_tasks.due_ms.load(.acquire), s.long_tasks.gate_deadline_ms.load(.acquire)) <= now) due.append(rt.allocator, s) catch break;
        }
        rt.sessions.mutex.unlock(rt.io);
        for (due.items) |s| {
            tick(s, now) catch |err| {
                s.long_tasks.due_ms.store(never, .release);
                s.emitError("Long task scheduler stopped for session: {s}", .{@errorName(err)});
            };
        }
    }
}

test {
    _ = @import("cron.zig");
}

test "heartbeat catalog restores detached roots and scopes equal job IDs to their owner" {
    const t = std.testing;
    const io = t.io;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    const paths = @import("../runtime.zig").Paths{ .home_dir = home, .workspace = home, .python_script = "" };
    const config = @import("../llm/responses.zig").Config{ .base_url = "", .api_key = "", .model = "" };
    const init = @import("../composition.zig").init;
    var rt: Runtime = undefined;
    {
        try init(&rt, t.allocator, io, paths, config);
        defer rt.deinit();
        const ws = try rt.workspace(home);
        for ([_][]const u8{ "b", "a" }) |id| {
            const s = try rt.sessions.create(ws, id, id, .ask);
            var jobs = [_]Schedule{
                .{ .id = "same", .prompt = id, .delivery_mode = .steer, .every_seconds = 60, .next_at_ms = null, .status = .paused },
                .{ .id = "plain", .prompt = "once", .every_seconds = null, .next_at_ms = 5000 },
            };
            s.long_tasks.mutex.lockUncancelable(io);
            defer s.long_tasks.mutex.unlock(io);
            try save(s, a, .{ .schedules = &jobs });
            if (eql(u8, id, "a")) try s.setArchived(true);
        }
    }
    try init(&rt, t.allocator, io, paths, config);
    defer rt.deinit();
    try restore(&rt);
    const now = rt.nowMs();
    const rows = try heartbeats(&rt, a, .{ .session_id = "a", .id = "same", .action = .@"resume" });
    try t.expectEqual(2, rows.len);
    try t.expectEqualStrings("a", rows[0].session_id);
    try t.expectEqualStrings("scheduled", rows[0].status);
    try t.expect(rows[0].next_at_ms.? >= now + 60_000);
    try t.expectEqualStrings("b", rows[1].session_id);
    try t.expectEqualStrings("paused", rows[1].status);
    const after = try heartbeats(&rt, a, .{ .session_id = "a", .id = "same", .action = .stop });
    try t.expectEqual(1, after.len);
    try t.expectEqualStrings("b", after[0].session_id);

    const root = rt.sessions.get("a").?;
    root.long_tasks.mutex.lockUncancelable(io);
    defer root.long_tasks.mutex.unlock(io);
    const args = (try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"id\":\"plain\"}", .{})).object;
    _ = try commandLocked(root, a, "schedule.pause", args);
    const resumed = try commandLocked(root, a, "schedule.resume", args);
    try t.expectEqual(5000, resumed.schedules[0].next_at_ms.?);
    const empty = try commandLocked(root, a, "schedule.remove", args);
    try t.expectEqual(0, empty.schedules.len);
}

test "injectHeartbeat marks heartbeat failed when task_sdk.fire fails and tick does not count a fake run" {
    const t = std.testing;
    const io = t.io;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    const paths = @import("../runtime.zig").Paths{ .home_dir = home, .workspace = home, .python_script = "" };
    const config = @import("../llm/responses.zig").Config{ .base_url = "", .api_key = "", .model = "" };
    var rt: Runtime = undefined;
    try @import("../composition.zig").init(&rt, t.allocator, io, paths, config);
    defer rt.deinit();
    const ws = try rt.workspace(home);
    const s = try rt.sessions.create(ws, "hb-fail", "hb-fail", .ask);
    try s.setArchived(true);

    const now = rt.nowMs();
    var jobs = [_]Schedule{.{
        .id = "hb-1",
        .prompt = "check",
        .agent_owned = true,
        .delivery_mode = .steer,
        .every_seconds = 60,
        .next_at_ms = now - 1000,
        .status = .scheduled,
    }};
    {
        s.long_tasks.mutex.lockUncancelable(io);
        defer s.long_tasks.mutex.unlock(io);
        try save(s, a, .{ .schedules = &jobs });
    }
    const Noop = struct {
        fn rec(_: *Session, _: []const u8) !void {}
    };
    s.turn.busy = true;
    s.turn.steering.accepts_steer = true;
    try t.expectError(error.SessionArchived, injectHeartbeat(s, Noop.rec));
    s.turn.busy = false;
    s.turn.steering.accepts_steer = false;

    // Subsequent tick must NOT treat the failed heartbeat as a completed steered run.
    try tick(s, now + 5000);
    s.long_tasks.mutex.lockUncancelable(io);
    defer s.long_tasks.mutex.unlock(io);
    const after = try load(s, a);
    try t.expectEqual(@as(usize, 1), after.schedules.len);
    try t.expectEqual(.failed, after.schedules[0].status);
    try t.expectEqual(@as(u64, 0), after.schedules[0].run_count);
}
