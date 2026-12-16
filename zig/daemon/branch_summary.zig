//! Opt-in branch navigation. Keep the reader free for cancellation while a
//! tracked worker prepares the summary and commits the selected destination.
const std = @import("std");
const Conn = @import("server.zig").ClientConn;
const wire = @import("../core/protocol/wire.zig");
const Session = @import("../engine/session/session.zig").Session;
const summary = @import("../engine/agent/branch_summary.zig");
const tree = @import("../engine/session/tree.zig");
const archive = @import("../engine/session/archive.zig");
const S = []const u8;

pub fn duringWork(conn: *Conn, cmd: wire.Command) !bool {
    const io = conn.server.rt.io;
    conn.mutex.lockUncancelable(io);
    defer conn.mutex.unlock(io);
    // attach() publishes its snapshot before the final panels. A prompt
    // submitted on receipt belongs to the new session. Serialize only that
    // short handoff, never the provider call or its cancellation.
    while (conn.branch_committing) conn.cond.waitUncancelable(io, &conn.mutex);
    const s = conn.branch_work orelse return false;
    switch (cmd) {
        .@"stream.interrupt", .@"session.branch_summary.abort" => {
            s.turn.cancel.trigger();
            return true;
        },
        .@"rpc.flush" => return false,
        else => return error.WaitForBranchSummaryOrInterrupt,
    }
}

pub fn start(conn: *Conn, s: *Session, id: u64, before: bool, moving: bool, title: ?S, focus: ?S, replace: bool) !void {
    const job = try s.allocator.create(Job);
    errdefer s.allocator.destroy(job);
    job.* = .{ .arena = .init(s.allocator), .conn = conn, .s = s, .id = id, .before = before, .moving = moving };
    errdefer job.arena.deinit();
    const a = job.arena.allocator();
    if (title) |t| job.title = try a.dupe(u8, try @import("../engine/session/actions.zig").validateTitle(t));
    if (focus) |text| {
        const clean = std.mem.trim(u8, text, " \r\n\t");
        if (clean.len != 0) job.options.focus = try a.dupe(u8, clean);
    }
    if (replace and job.options.focus == null) return error.MissingSummaryInstructions;
    job.options.replace = replace;
    if (!s.tryBegin()) return error.WaitForCurrentTurn;
    errdefer s.end();
    if (moving) s.discardAutoRefine();
    conn.mutex.lockUncancelable(s.rt.io);
    defer conn.mutex.unlock(s.rt.io);
    conn.branch_work = s;
    errdefer conn.branch_work = null;
    try s.rt.tasks.spawn(Job.run, .{job});
}

const Job = struct {
    arena: std.heap.ArenaAllocator,
    conn: *Conn,
    s: *Session,
    id: u64,
    before: bool,
    moving: bool,
    title: ?S = null,
    options: summary.Options = .{},

    fn run(job: *Job) void {
        const s = job.s;
        const conn = job.conn;
        defer {
            job.arena.deinit();
            s.allocator.destroy(job);
            s.end();
            conn.mutex.lockUncancelable(s.rt.io);
            conn.branch_work = null;
            conn.branch_committing = false;
            conn.cond.broadcast(s.rt.io);
            conn.mutex.unlock(s.rt.io);
        }
        job.perform() catch |err| {
            job.markCommitting();
            if (err == error.Cancelled or s.isCancelled()) {
                conn.server.replyTyped(conn, s.id, .{ .@"session.tree_switched" = .{
                    .turn_id = job.id,
                    .changed = false,
                    .cancelled = true,
                } });
            } else conn.server.replyError(conn, s.id, "Branch summary failed: {s}", .{@errorName(err)});
        };
    }

    fn markCommitting(job: *Job) void {
        job.conn.mutex.lockUncancelable(job.s.rt.io);
        defer job.conn.mutex.unlock(job.s.rt.io);
        job.conn.branch_committing = true;
    }

    fn perform(job: *Job) !void {
        const s = job.s;
        const conn = job.conn;
        const server = conn.server;
        const a = job.arena.allocator();
        const point: tree.Point = if (job.before) .{ .before = job.id } else .{ .after = job.id };
        const record = try summary.generate(a, s, point, job.moving, job.options);
        if (s.isCancelled()) return error.Cancelled;
        if (job.moving) {
            job.markCommitting();
            if (s.isCancelled()) return error.Cancelled;
            const moved = try tree.navigateWithSummary(a, s, point, record);
            if (moved.changed) {
                try s.event_log.republishPath(s);
                server.emitSnapshot(s);
                s.rt.scheduler.broadcastTree(s);
                s.emitEvent(.{ .@"system.notice" = .{ .text = "Switched conversation branch. Python state and workspace files were kept." } }, false);
            }
            server.replyTyped(conn, s.id, .{ .@"session.tree_switched" = moved });
        } else {
            // We own the busy slot. Prepare the destination in memory so
            // cancellation or provider failure cannot leave a partial copy.
            var doc = try archive.captureFork(a, s, point, false);
            if (record) |r| {
                const rows = try a.alloc(archive.Row, doc.rows.len + 1);
                @memcpy(rows[0..doc.rows.len], doc.rows);
                rows[doc.rows.len] = .{ .branch_summary = r };
                doc.rows = rows;
            }
            const title = job.title orelse try a.print("{s} {s} turn #{d}", .{ doc.title, if (job.before) "before" else "through", job.id });
            job.markCommitting();
            if (s.isCancelled()) return error.Cancelled;
            const copy = try archive.openCopy(a, s, doc, title);
            const note = try a.print("Opened an independent session with a fresh Python kernel. Return with /resume {s}.", .{s.id});
            conn.move_tail = try @import("server.zig").noticeLine(a, copy.id, note);
            const attached = server.attach(conn, copy);
            conn.move_tail = null;
            if (attached) server.replyTyped(conn, copy.id, .{ .@"system.notice" = .{ .text = note } });
        }
    }
};
