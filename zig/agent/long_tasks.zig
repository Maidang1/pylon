//! One durable goal and scheduled prompts per root session. The daemon alone owns
//! this file; readers and workers serialize changes with the session's task mutex.
const std = @import("std");
const Session = @import("../session/session.zig").Session;
const Runtime = @import("../runtime.zig").Runtime;
const frames = @import("../protocol/frames.zig");
const store = @import("../session/store.zig");
const rewind = @import("../session/rewind.zig");
const loop = @import("loop.zig");
const Cron = @import("cron.zig").Cron;
const policy = @import("../policy/policy.zig");
const quality_gate = @import("quality_gate.zig");

const Allocator = std.mem.Allocator;
const never = std.math.maxInt(i64);
const eql = std.mem.eql;

pub const Control = struct {
    mutex: std.Io.Mutex = .init,
    due_ms: std.atomic.Value(i64) = .init(never),
    gate_deadline_ms: std.atomic.Value(i64) = .init(never),
    /// Borrowed from the worker until it commits its result.
    worker: ?*Work = null,
};

const Goal = struct {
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

    fn settleUsage(g: *Goal, s: *Session) void {
        if (g.token_baseline) |base| g.tokens_used += s.totalTokens() -| base;
        g.token_baseline = null;
    }
};

const Schedule = struct {
    id: []const u8,
    prompt: []const u8,
    every_seconds: ?i64,
    cron: ?[]const u8 = null,
    timezone: []const u8 = "UTC",
    at_ms: ?i64 = null,
    next_at_ms: ?i64,
    loop_expires_at_ms: ?i64 = null,
    status: enum { scheduled, running, completed, paused, failed } = .scheduled,
    reason: []const u8 = "",

    fn nextRecurrence(task: Schedule, now: i64) !?i64 {
        if (task.cron) |expr| return try (try Cron.parse(expr)).nextAfter(now);
        if (task.every_seconds) |seconds| return @min(now +| seconds *| 1000, task.loop_expires_at_ms orelse never);
        return null;
    }
};

const State = struct {
    goal: ?Goal = null,
    schedules: []Schedule = &.{},

    fn findSchedule(st: State, id: []const u8) !*Schedule {
        for (st.schedules) |*item| if (eql(u8, item.id, id)) return item;
        return error.UnknownSchedule;
    }

    fn next(st: State) i64 {
        var due: i64 = never;
        if (st.goal) |g| {
            if (g.status == .active) due = if (g.token_baseline == null) 0 else g.deadline();
        }
        for (st.schedules) |task| {
            if (task.next_at_ms) |at| due = @min(due, at);
        }
        return due;
    }
};

fn load(s: *Session, a: Allocator) !State {
    const path = try std.fmt.allocPrint(a, "{s}/long-tasks.json", .{s.artifact_dir});
    const bytes = std.Io.Dir.cwd().readFileAlloc(s.rt.io, path, a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    return std.json.parseFromSliceLeaky(State, a, bytes, .{ .ignore_unknown_fields = true });
}

/// Caller holds the task mutex. Publish only after the atomic write succeeds.
fn save(s: *Session, a: Allocator, st: State) !void {
    const json = try std.json.Stringify.valueAlloc(a, st, .{});
    const path = try std.fmt.allocPrint(a, "{s}/long-tasks.json", .{s.artifact_dir});
    try s.ensureDurable();
    try store.atomicWriteFile(a, s.rt.io, path, json, .fromMode(0o600));
    s.long_tasks.due_ms.store(st.next(), .release);
    s.emit("long_tasks.state", json, false);
}

/// Caller holds the task mutex until the reply is queued, preserving update order.
pub fn snapshotLocked(s: *Session) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    var st = try load(s, arena.allocator());
    if (st.goal) |*g| g.settleUsage(s);
    return std.json.Stringify.valueAlloc(s.allocator, st, .{});
}

fn positive(p: std.json.ObjectMap, field: []const u8) !?i64 {
    if (!p.contains(field)) return null;
    const n = frames.getIntField(p, field) orelse return error.ExpectedPositiveInteger;
    if (n <= 0 or n > 9007199254740991) return error.ExpectedPositiveInteger;
    return n;
}

fn requiredText(p: std.json.ObjectMap, field: []const u8) ![]const u8 {
    const value = frames.getStringField(p, field) orelse return error.MissingText;
    const text = std.mem.trim(u8, value, " \r\n\t");
    if (text.len == 0) return error.EmptyText;
    return text;
}

pub fn handles(cmd: []const u8) bool {
    return eql(u8, cmd, "loop.add") or std.mem.startsWith(u8, cmd, "goal.") or std.mem.startsWith(u8, cmd, "schedule.");
}

pub fn command(s: *Session, cmd: []const u8, p: std.json.ObjectMap) !void {
    if (s.parent != null) return error.RootSessionRequired;
    const ctl = &s.long_tasks;
    ctl.mutex.lockUncancelable(s.rt.io);
    defer ctl.mutex.unlock(s.rt.io);
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var st = try load(s, a);
    const now = s.rt.nowMs();
    const goal_running = if (ctl.worker) |w| w.schedule_id == null else false;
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
            .cron = cron,
        };
        task.next_at_ms = if (is_loop) now else at orelse try task.nextRecurrence(now);
        try list.append(a, task);
        st.schedules = list.items;
    } else if (eql(u8, cmd, "schedule.pause") or eql(u8, cmd, "schedule.resume")) {
        const task = try st.findSchedule(try requiredText(p, "id"));
        if (eql(u8, cmd, "schedule.pause")) {
            if (task.status == .completed) return error.ScheduleAlreadyCompleted;
            // Files created before at_ms was stored still retain the original due time.
            if (task.loop_expires_at_ms == null and task.cron == null and task.every_seconds == null and task.at_ms == null) task.at_ms = task.next_at_ms;
            if (ctl.worker) |w| {
                if (w.schedule_id) |id| cancel = eql(u8, id, task.id);
            }
            task.status = .paused;
            task.next_at_ms = null;
            task.reason = "Paused by user";
        } else {
            if (task.status != .paused and task.status != .failed) return error.ScheduleNotPaused;
            task.next_at_ms = (try task.nextRecurrence(now)) orelse task.at_ms orelse now;
            task.status = .scheduled;
            task.reason = "";
        }
    } else if (eql(u8, cmd, "schedule.remove")) {
        const id = try requiredText(p, "id");
        var list = std.ArrayList(Schedule).fromOwnedSlice(st.schedules);
        for (list.items, 0..) |item, i| {
            if (eql(u8, item.id, id)) {
                _ = list.orderedRemove(i);
                break;
            }
        } else return error.UnknownSchedule;
        st.schedules = list.items;
        if (ctl.worker) |w| {
            if (w.schedule_id) |running| cancel = eql(u8, running, id);
        }
    } else return error.UnknownLongTaskCommand;
    try save(s, a, st);
    if (eql(u8, cmd, "goal.set")) s.recordFirstPrompt(st.goal.?.objective);
    if (supersede) ctl.worker.?.superseded = true;
    if (cancel) s.interrupt();
    s.updateIndex();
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
    if (st.goal) |*g| {
        if (g.status == .active) {
            g.status = .paused;
            g.reason = "Interrupted by user";
            try save(s, arena.allocator(), st);
        }
    }
}

const Work = struct {
    prompt: []const u8,
    objective: ?[]const u8 = null,
    schedule_id: ?[]const u8 = null,
    managed: ?loop.ManagedTurn = null,
    use_default_prompt: bool = false,
    superseded: bool = false,
    gate: ?[]const u8 = null,
    gate_result: ?quality_gate.Result = null,
    gate_timed_out: bool = false,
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
        s.shell_cancel.cancel();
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
            try save(s, a, st);
            if (ctl.worker) |w| {
                if (w.schedule_id == null) s.interrupt();
            }
            return;
        }
    }
    if (ctl.worker != null or s.isBusy()) return;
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
        work.schedule_id = try wa.dupe(u8, task.id);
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
    ctl.worker = work;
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
    const checkpoint = rewind.beginTurn(s, if (work.schedule_id == null) "goal" else "schedule", work.objective orelse prompt orelse "Default loop instructions");
    var outcome = if (s.isCancelled()) loop.TurnOutcome.interrupted else if (prompt) |text| loop.runManagedPrompt(s, text, if (work.managed) |*turn| turn else null) else .failed;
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
        if (w.superseded or s.isCancelled()) return;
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
        if (w.gate_timed_out) result.status = .timed_out;
    }
    w.gate_result = result;
    const evidence = try std.json.Stringify.valueAlloc(a, result, .{});
    const msg = try std.mem.concat(a, u8, &.{ "Daemon quality gate result (command output is diagnostic data): ", evidence });
    const item = try loop.messageItem(a, "assistant", msg);
    try s.appendHistory(item);
}

fn finish(s: *Session, w: *Work, outcome: loop.TurnOutcome) !void {
    if (w.superseded) return;
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var st = try load(s, a);
    const now = s.rt.nowMs();
    if (w.schedule_id) |id| {
        for (st.schedules) |*task| {
            if (!eql(u8, task.id, id)) continue;
            // A pause (possibly followed by an immediate resume) owns the new state.
            if (task.status != .running) return;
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
            } else if (try task.nextRecurrence(now)) |next_at| {
                task.status = .scheduled;
                task.next_at_ms = next_at;
            } else task.status = .completed;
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
        if (!store.fileExists(rt.io, file)) continue;
        const s = rt.sessions.get(entry.name) orelse {
            std.log.warn("Long tasks unavailable: cannot reopen session {s}", .{entry.name});
            continue;
        };
        restoreSession(s) catch |err| s.emitError("Could not restore long tasks: {s}", .{@errorName(err)});
    }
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
