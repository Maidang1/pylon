//! A long quota reset releases the stream. The regular scheduler owns the wake,
//! including cancellation and restart. Never infer a reset from prose.
const std = @import("std");
const llm = @import("../llm/responses.zig");
const tasks = @import("long_tasks.zig");
const Session = @import("../session/session.zig").Session;
const S = []const u8;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;
const marker = "<provider_quota_resumed>\nResume the interrupted task from the last completed step. Check existing results before repeating any actions.\n</provider_quota_resumed>";

pub const Pending = struct {
    // An absent job ID means the goal owns this wake and its original budgets.
    job: ?S,
    at_ms: i64,
    turn: u64,
    endpoint: u64,
    count: u32,

    pub fn owns(p: Pending, id: ?S) bool {
        const job = p.job orelse return id == null;
        return eq(u8, job, id orelse return false);
    }

    pub fn current(p: Pending, s: *Session) bool {
        if (p.turn != (turnId(s) orelse return false)) return false;
        var settings = s.rt.providerSettings(s.launchOptions() orelse .{}, false) catch return false;
        defer settings.deinit(s.allocator);
        const model = s.effectiveModelDup(s.allocator, settings.model) catch return false;
        defer s.allocator.free(model);
        var cfg = settings.config();
        cfg.model = model;
        return p.endpoint == endpointId(cfg);
    }
};

fn turnId(s: *Session) ?u64 {
    const log = &s.event_log;
    log.mutex.lockUncancelable(s.rt.io);
    defer log.mutex.unlock(s.rt.io);
    return if (log.journal.turnOnPath(null)) |node| node.id else null;
}

fn endpointId(cfg: llm.Config) u64 {
    var hash = std.hash.Wyhash.init(0);
    for ([_]S{ @tagName(cfg.provider), cfg.profile orelse "", cfg.base_url, cfg.model }) |part| {
        hash.update(part);
        hash.update("\x00");
    }
    return hash.final();
}

const Policy = struct {
    pauseUntilReset: bool = true,
    maxPauseMs: u64 = std.time.ms_per_day,
    maxParks: u32 = 8,

    fn delay(p: Policy, reset_ms: u32, count: u32) ?i64 {
        if (!p.pauseUntilReset or p.maxPauseMs == 0 or count >= p.maxParks or reset_ms == 0) return null;
        return @intCast(@min(@as(u64, reset_ms) + 30_000, p.maxPauseMs, 7 * std.time.ms_per_day));
    }
};

fn policy(s: *Session, a: Allocator) !Policy {
    const Provider = struct { waitForUsage: Policy = .{} };
    const Retry = struct { provider: Provider = .{} };
    const Config = struct { retry: Retry = .{} };
    const path = try std.fs.path.join(a, &.{ s.rt.paths.home_dir, "config.json" });
    const raw = std.Io.Dir.cwd().readFileAlloc(s.rt.io, path, a, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    const config = try std.json.parseFromSliceLeaky(Config, a, raw, .{ .ignore_unknown_fields = true });
    return config.retry.provider.waitForUsage;
}

pub fn park(s: *Session, cfg: llm.Config, reset_ms: u32) !bool {
    if (s.parent != null or s.factory_cli or s.rt.paths.temporary_state != null or s.turn.notification_only or
        s.turn.autonomous != null or s.turn.gate != null or s.turn.schema != null or s.turn.search) return false;
    if (s.launchOptions()) |opts| if (opts.api_key != null or opts.offline) return false;
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rules = try policy(s, a);
    const ctl = &s.long_tasks;
    ctl.mutex.lockUncancelable(s.rt.io);
    defer ctl.mutex.unlock(s.rt.io);
    if (s.isCancelled()) return false;
    const turn = turnId(s) orelse return false;
    var st = try tasks.load(s, a);
    var count: u32 = 0;
    var job: ?S = null;
    if (ctl.worker) |worker| {
        if (worker.superseded) return false;
        job = worker.schedule_id;
        if (job) |id| {
            // A recurring job has its own cadence and must not replay a prompt.
            const previous = st.quota orelse return false;
            if (!previous.owns(id)) return false;
            for (st.schedules) |task| {
                if (eq(u8, task.id, id) and task.status == .running) break;
            } else return false;
        } else if (st.goal == null or st.goal.?.status != .active) return false;
        if (st.quota) |previous| {
            if (!previous.owns(job)) return false;
            count = previous.count;
        }
    } else {
        if (st.goal) |g| if (g.status == .active) return false;
        if (st.quota) |old| {
            for (st.schedules) |*task| {
                if (!old.owns(task.id) or task.status != .scheduled) continue;
                task.status = .cancelled;
                task.reason = "Superseded by a new turn";
                task.next_at_ms = null;
            }
        }
        var bytes: [8]u8 = undefined;
        s.rt.io.random(&bytes);
        job = try a.dupe(u8, &std.fmt.bytesToHex(bytes, .lower));
    }
    const delay = rules.delay(reset_ms, count) orelse return false;
    const now = s.rt.nowMs();
    const at = now + delay;
    const detail = try a.print("Provider quota reset pending. Automatic retry in {d} ms ({d}/{d}).", .{ delay, count + 1, rules.maxParks });
    if (job) |id| {
        if (ctl.worker == null) {
            var list = std.ArrayList(tasks.Schedule).fromOwnedSlice(st.schedules);
            try list.append(a, .{ .id = id, .created_at_ms = now, .label = "quota-resume", .prompt = marker, .every_seconds = null, .at_ms = at, .next_at_ms = at, .reason = detail });
            st.schedules = list.items;
        } else {
            for (st.schedules) |*task| {
                if (!eq(u8, task.id, id)) continue;
                task.status = .scheduled;
                task.reason = detail;
                task.at_ms = at;
                task.next_at_ms = at;
            }
        }
    } else st.goal.?.reason = detail;
    st.quota = .{ .job = job, .turn = turn, .endpoint = endpointId(cfg), .count = count + 1, .at_ms = at };
    try tasks.save(s, a, st);
    if (ctl.worker) |worker| worker.quota_wait = true;
    const notice = if (job) |id| try a.print("{s} Cancel with /schedule remove {s}.", .{ detail, id }) else try a.print("{s} Pause with /goal pause.", .{detail});
    s.emitEvent(.{ .@"system.notice" = .{ .text = notice } }, true);
    return true;
}

test "quota waits use only the reported reset and obey the configured horizon and episode budget" {
    const p = Policy{};
    try std.testing.expectEqual(@as(?i64, 45_000), p.delay(15_000, 0));
    try std.testing.expectEqual(@as(?i64, std.time.ms_per_day), p.delay(200_000_000, 1));
    try std.testing.expectEqual(@as(?i64, null), p.delay(1, 8));
    try std.testing.expectEqual(@as(?i64, null), p.delay(0, 0));
    try std.testing.expectEqual(@as(?i64, null), (Policy{ .pauseUntilReset = false }).delay(100_000, 0));
}
