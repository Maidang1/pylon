//! One worker drains a conversation's FIFO. A fresh daemon attachment per
//! turn keeps replay separate from live output and releases idle connections.
const std = @import("std");
const core = @import("../shared/client.zig");
const tasks = @import("tasks.zig");
const eq = core.eq;
const text = core.text;
const S = []const u8;

pub fn drain(base: *core.Context, table: *tasks.Table, context: *tasks.Context) void {
    table.lock();
    defer table.unlock();
    defer context.worker = false;
    while (table.next(context)) |task| {
        task.refs += 1;
        table.unlock();
        var arena = std.heap.ArenaAllocator.init(tasks.gpa);
        defer arena.deinit();
        var ctx = base.*;
        ctx.allocator = arena.allocator();
        ctx.mute_errors = true;
        ctx.last_error = null;
        run(&ctx, task) catch |err| {
            const detail = ctx.last_error orelse @errorName(err);
            table.lock();
            defer table.unlock();
            const msg = if (task.cancel_requested.load(.acquire))
                std.fmt.allocPrint(ctx.allocator, "the cancel did not complete: {s}", .{detail}) catch detail
            else
                detail;
            task.settle(.TASK_STATE_FAILED, msg);
        };
        table.lock();
        task.release();
    }
}

fn run(ctx: *core.Context, task: *tasks.Task) !void {
    const context = task.context;
    const table = task.table;
    // The listener owns startup and monitors the original daemon. A lost
    // worker socket must not spawn a replacement or silently reset history.
    var conn = try core.Connection.open(ctx);
    defer conn.deinit();
    try conn.sendCommand(.{ .@"workspace.select" = .{ .path = ctx.paths.workspace, .launch = ctx.launch_options } });
    _ = try conn.waitTyped(.@"workspace.selected");
    if (context.created) {
        try conn.sendCommand(.{ .@"session.attach" = .{ .session_id = context.session } });
    } else {
        try conn.sendCommand(.{ .@"session.create" = .{ .session_id = context.session, .title = "A2A conversation", .subagent_effort = ctx.subagent_effort } });
    }
    const snapshot = try conn.waitTyped(.@"session.snapshot");
    if (!eq(snapshot.session_id, context.session)) return error.UnexpectedSession;
    context.created = true;
    if (!snapshot.turn_options) return ctx.fail("Restart pylond to support literal prompts");
    if (snapshot.subagent_effort != ctx.subagent_effort) return ctx.fail("Restart pylond to support the requested subagent effort");
    if (snapshot.busy) return ctx.fail("The conversation already has another active turn");
    // Finish the attach replay including its initial background task list.
    try conn.sendCommand(.{ .@"rpc.flush" = .{ .request_id = task.id } });
    _ = try conn.waitTyped(.@"rpc.flushed");
    {
        table.lock();
        defer table.unlock();
        if (task.terminal()) return;
        task.change(.TASK_STATE_WORKING);
    }
    try conn.sendCommand(.{ .@"prompt.submit" = .{
        .text = task.prompt,
        .literal = true,
        .web_search = eq(ctx.env.get("PYLON_WEB_SEARCH") orelse "", "1"),
    } });
    var turn: Turn = .{};
    var arena = std.heap.ArenaAllocator.init(tasks.gpa);
    defer arena.deinit();
    while (true) {
        _ = arena.reset(.retain_capacity);
        if (turn.accepted and !turn.stopping and task.cancel_requested.load(.acquire)) {
            try conn.sendCommand(.{ .@"prompt.stop" = .{} });
            turn.stopping = true;
            turn.checked = false;
        }
        const event = try conn.nextAlloc(arena.allocator(), 40) orelse continue;
        try turn.observe(&conn, task, event);
        if (!turn.accepted or turn.outcome == null or !turn.released) continue;
        if (turn.stopping and !turn.stopped) continue;
        if (!turn.checked) {
            try conn.sendCommand(.{ .@"bg.list" = .{} });
            turn.checked = true;
            continue;
        }
        if (!turn.quiet) continue;
        table.lock();
        defer table.unlock();
        if (task.cancel_requested.load(.acquire) and !turn.stopping) continue;
        if (turn.stopped or eq(turn.outcome.?, "interrupted")) {
            task.settle(.TASK_STATE_CANCELED, null);
        } else if (!eq(turn.outcome.?, "completed")) {
            task.settle(.TASK_STATE_FAILED, turn.failure orelse "The turn failed");
        } else if (@import("../../core/text.zig").trim(task.response.items).len == 0) {
            task.settle(.TASK_STATE_FAILED, "The model ended its reply without a visible answer.");
        } else {
            task.settle(.TASK_STATE_COMPLETED, null);
        }
        return;
    }
}

const Turn = struct {
    accepted: bool = false,
    started: bool = false,
    outcome: ?S = null,
    failure: ?S = null,
    released: bool = false,
    stopping: bool = false,
    stopped: bool = false,
    checked: bool = false,
    quiet: bool = false,

    fn observe(self: *Turn, conn: *core.Connection, task: *tasks.Task, event: core.Value) !void {
        const ctx = conn.ctx;
        const kind = text(event, "type");
        const p = core.field(event, "payload");
        const direct = core.integer(event, "seq") == 0;
        if (direct and eq(kind, "error")) return ctx.fail(try ctx.allocator.dupe(u8, text(p, "message")));
        if (!eq(text(event, "session_id"), task.context.session)) return;
        if (direct and eq(kind, "turn.accepted")) {
            self.accepted = true;
        } else if (direct and eq(kind, "prompt.stopped")) {
            self.stopped = true;
            self.quiet = false;
        } else if (eq(kind, "approval.request")) {
            // Background children keep asking after the root turn answered.
            try conn.sendCommand(.{ .@"approval.resolve" = .{ .call_id = text(p, "call_id"), .decision = .reject } });
        } else if (eq(kind, "question.request")) {
            try conn.sendCommand(.{ .@"question.resolve" = .{ .call_id = text(p, "call_id"), .answer = null } });
        } else if (eq(kind, "bg.task_update") and self.checked) {
            // Only the direct bg.list response establishes a barrier. A live
            // update can wake us for a fresh query when the last child exits.
            if (!direct) {
                if (!self.stopping) self.checked = false;
                return;
            }
            const rows = core.field(p, "tasks");
            if (rows != .array) return error.InvalidBackgroundTaskList;
            self.quiet = true;
            for (rows.array.items) |row| {
                const status = text(row, "status");
                if (!eq(status, "queued") and !eq(status, "running")) continue;
                self.quiet = false;
                if (self.stopping) try conn.sendCommand(.{ .@"bg.kill" = .{ .task_id = text(row, "id") } });
            }
            if (!self.quiet and self.stopping) self.checked = false;
        } else if (self.outcome != null) {
            // A direct hand-off to another queued prompt also releases our
            // turn. Its model output must never enter this task.
            if (eq(kind, "daemon.status")) {
                const state = text(p, "state");
                self.released = eq(state, "idle") or eq(state, "running");
            }
        } else if (eq(kind, "user.message")) {
            if (eq(text(p, "text"), task.prompt)) self.started = true;
        } else if (self.started) {
            if (eq(kind, "turn.finished")) {
                self.outcome = try ctx.allocator.dupe(u8, text(p, "outcome"));
            } else if (eq(kind, "error")) {
                self.failure = try ctx.allocator.dupe(u8, text(p, "message"));
            } else if (eq(kind, "llm.text_delta") or eq(kind, "llm.text_done") or (eq(kind, "system.notice") and core.boolean(p, "reset_stream"))) {
                task.table.lock();
                defer task.table.unlock();
                if (eq(kind, "llm.text_delta")) {
                    try task.delta(text(p, "delta"));
                } else {
                    try task.done(if (eq(kind, "llm.text_done")) text(p, "text") else "");
                }
            }
        }
    }
};
