//! Capture permission at the start of each model turn. The transport requires
//! the same permission again just before sending, including for a manual batch.
const std = @import("std");
const settings = @import("../../core/reporting/settings.zig");
const transport = @import("../../core/reporting/transport.zig");
const trace = @import("../../core/reporting/trace.zig");
const usage = @import("../../core/protocol/usage.zig");
const events = @import("../../core/protocol/events.zig");
const api = @import("../../core/protocol/reporting.zig");
const Session = @import("../session/session.zig").Session;
const Runtime = @import("../runtime.zig").Runtime;
const Workspace = @import("../runtime.zig").Workspace;
const S = []const u8;
const A = std.mem.Allocator;
const Nonce = [16]u8;

test {
    _ = settings;
    _ = trace;
}

pub fn context(rt: *Runtime, workspace: *Workspace) settings.Context {
    return .{ .io = rt.io, .home = rt.paths.home_dir, .workspace = workspace.path, .env = rt.environ_map };
}

const Start = struct {
    telemetry: ?Nonce = null,
    traces: ?Nonce = null,
    usage: usage.Totals = .{},
    before: ?u64 = null,
};

fn permission(c: settings.Context, a: A, channel: api.Channel) ?Nonce {
    const ticket = c.ticket(a, channel) catch return null;
    return if (ticket) |t| t.nonce else null;
}

pub fn begin(s: *Session) Start {
    const c = context(s.rt, s.workspace);
    var arena = std.heap.ArenaAllocator.init(s.rt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var start: Start = .{};
    start.telemetry = permission(c, a, .telemetry);
    if (start.telemetry != null) start.usage = s.usageSnapshot().billing.own;
    if (s.parent == null and s.rt.paths.temporary_state == null) {
        start.traces = permission(c, a, .traces);
        if (start.traces != null) start.before = s.leafId();
    }
    return start;
}

pub fn finish(s: *Session, start: Start, event: events.Outcome) void {
    if (start.telemetry == null and start.traces == null) return;
    const rt = s.rt;
    var job = Job{ .rt = rt, .workspace = s.workspace };
    if (start.telemetry) |nonce| {
        const totals = s.usageSnapshot().billing.own;
        job.metrics = .{ .nonce = nonce, .turn = .{
            .outcome = std.meta.stringToEnum(trace.Outcome, event.outcome orelse "") orelse return,
            .child = s.parent != null,
            .duration_ms = @intCast(@max(0, event.duration_ms orelse 0)),
            .model_steps = @intCast(@max(0, event.model_steps orelse 0)),
            .requests = totals.requests -| start.usage.requests,
            .input_tokens = totals.input_tokens -| start.usage.input_tokens,
            .output_tokens = totals.output_tokens -| start.usage.output_tokens,
            .cache_read_tokens = totals.cache_read_tokens -| start.usage.cache_read_tokens,
            .cache_creation_tokens = totals.cache_creation_tokens -| start.usage.cache_creation_tokens,
        } };
    }
    if (start.traces) |nonce| {
        if (s.leafId()) |end| {
            if (start.before != end) job.capture = .{
                .nonce = nonce,
                .session_id = rt.allocator.dupe(u8, s.id) catch return,
                .range = .{ .before = start.before, .end = end },
            };
        }
    }
    rt.tasks.spawn(Job.run, .{job}) catch job.release();
}

const Job = struct {
    rt: *Runtime,
    workspace: *Workspace,
    metrics: ?struct { nonce: Nonce, turn: transport.Turn } = null,
    capture: ?struct { nonce: Nonce, session_id: S, range: trace.Range } = null,

    fn release(job: Job) void {
        if (job.capture) |cap| job.rt.allocator.free(cap.session_id);
    }

    fn run(job: Job) void {
        defer job.release();
        if (job.metrics) |metrics| {
            var arena = std.heap.ArenaAllocator.init(job.rt.allocator);
            defer arena.deinit();
            _ = transport.send(context(job.rt, job.workspace), arena.allocator(), metrics.nonce, .{ .telemetry = metrics.turn }) catch {};
        }
        if (job.capture) |cap| {
            _ = upload(job.rt, job.workspace, cap.session_id, cap.nonce, cap.range) catch {};
        }
    }
};

fn upload(rt: *Runtime, workspace: *Workspace, id: S, nonce: Nonce, range: ?trace.Range) !transport.Delivery {
    var arena = std.heap.ArenaAllocator.init(rt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = try rt.sessions.traceJson(workspace, id, 20 * 1024 * 1024);
    defer rt.allocator.free(raw);
    const projection = try trace.fromJournal(a, raw, range);
    return transport.send(context(rt, workspace), a, nonce, .{ .traces = projection });
}

pub const Manual = struct {
    rt: *Runtime,
    workspace: *Workspace,
    nonce: Nonce,
    session_id: ?S,

    pub fn prepare(rt: *Runtime, workspace: *Workspace, session: ?*Session, request: api.Request, a: A) !Manual {
        if (request.channel != .traces) return error.InvalidAction;
        if (rt.paths.temporary_state != null) return error.TemporarySession;
        const ticket = try context(rt, workspace).ticket(a, .traces) orelse return error.Disabled;
        const id = if (request.action == .upload) blk: {
            const s = session orelse return error.NoSession;
            if (s.parent != null or s.workspace != workspace) return error.NoSession;
            break :blk try a.dupe(u8, s.id);
        } else null;
        return .{ .rt = rt, .workspace = workspace, .nonce = ticket.nonce, .session_id = id };
    }

    pub fn run(job: Manual, a: A) !api.Result {
        if (job.session_id) |id| {
            const result = try upload(job.rt, job.workspace, id, job.nonce, null);
            return .{
                .channel = .traces,
                .action = .upload,
                .ok = result.accepted(),
                .message = if (result.http_status) |code|
                    try a.print("Current branch metadata {s} (HTTP {d}).", .{ if (result.accepted()) "accepted" else "rejected", code })
                else
                    "Trace upload failed. No HTTP response from the collector.",
            };
        }
        var index = try job.rt.store.indexSnapshot();
        defer @import("../session/store.zig").freeIndexList(job.rt.allocator, &index);
        var accepted: usize = 0;
        var failed: usize = 0;
        var skipped: usize = 0;
        var stopped = false;
        for (index.items) |row| {
            if (row.archived or !@import("../session/journal.zig").sameWorkspace(a, job.rt.io, row.workspace, job.workspace.path)) continue;
            if (job.rt.stopping.load(.acquire)) {
                stopped = true;
                break;
            }
            const result = upload(job.rt, job.workspace, row.id, job.nonce, null) catch |err| switch (err) {
                error.Disabled => {
                    stopped = true;
                    break;
                },
                error.NoTrace => {
                    skipped += 1;
                    continue;
                },
                else => {
                    failed += 1;
                    continue;
                },
            };
            if (result.accepted()) accepted += 1 else failed += 1;
        }
        return .{
            .channel = .traces,
            .action = .upload_all,
            .ok = accepted > 0 and failed == 0 and !stopped,
            .message = try a.print("Workspace trace upload{s}. Accepted {d}, failed {d}, empty {d}.", .{ if (stopped) " stopped" else "", accepted, failed, skipped }),
        };
    }
};
