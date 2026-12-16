//! Saved roots checkpoint human input until the turn owner takes it for delivery.
const std = @import("std");
const Session = @import("../session/session.zig").Session;
const loop = @import("loop.zig");
const long_tasks = @import("long_tasks.zig");
const queue = @import("../session/steering_queue.zig");
const inbox = @import("rlm/inbox.zig");

pub const Delivery = enum { started, steer, queued };
const pending = @import("../../core/protocol/pending.zig");

// Hold the same lock for projection, checkpoint and delivery. A stale edit
// can never turn into input for another turn.
fn changedLocked(s: *Session) void {
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const q = &s.turn.steering;
    const a = arena.allocator();
    if (s.rt.paths.temporary_state == null) {
        q.checkpoint(a, s.rt.io, s.artifact_dir) catch |err| {
            s.emitError("The queue changed in memory but could not be saved ({s}). Check queued-prompts.json before restarting.", .{@errorName(err)});
        };
    }
    s.emitEvent(.{ .@"prompt.queue_state" = q.preview(a) catch return }, false);
}

pub fn snapshot(s: *Session, only_nonempty: bool) !?[]u8 {
    s.mutex.lockUncancelable(s.rt.io);
    defer s.mutex.unlock(s.rt.io);
    if (only_nonempty and s.turn.steering.items.items.len == 0) return null;
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const rows = try s.turn.steering.preview(arena.allocator());
    return try std.json.Stringify.valueAlloc(s.allocator, rows, .{ .emit_null_optional_fields = false });
}

pub fn mutate(s: *Session, request: pending.Change) !bool {
    if (s.parent != null) return error.RootSessionRequired;
    s.mutex.lockUncancelable(s.rt.io);
    defer s.mutex.unlock(s.rt.io);
    if (!try s.turn.steering.change(s.allocator, request)) return false;
    changedLocked(s);
    return true;
}

/// Use the same critical section as delivery, so the reply only includes
/// prompts actually withdrawn. Unread mail still needs its wake.
pub fn clearPending(s: *Session, arena: std.mem.Allocator, interrupt: bool) !pending.Cleared {
    if (s.parent != null) return error.RootSessionRequired;
    var steering: std.ArrayList([]const u8) = .empty;
    var follow_up: std.ArrayList([]const u8) = .empty;
    {
        s.mutex.lockUncancelable(s.rt.io);
        defer s.mutex.unlock(s.rt.io);
        const q = &s.turn.steering;
        for (q.items.items) |row| {
            if (row.inbox != null) continue;
            const lane = if (row.steer) &steering else &follow_up;
            try lane.append(arena, try arena.dupe(u8, row.text));
        }
        var kept: usize = 0;
        for (q.items.items) |row| {
            if (row.inbox != null) {
                q.items.items[kept] = row;
                kept += 1;
            } else row.deinit(s.allocator);
        }
        q.items.shrinkRetainingCapacity(kept);
        q.suspended = false;
        if (interrupt) q.accepts_steer = false;
        changedLocked(s);
    }
    if (interrupt) try long_tasks.interrupt(s);
    return .{ .steering = steering.items, .followUp = follow_up.items };
}

pub fn resumeQueue(s: *Session) !void {
    if (s.parent != null) return error.RootSessionRequired;
    {
        s.mutex.lockUncancelable(s.rt.io);
        defer s.mutex.unlock(s.rt.io);
        const q = &s.turn.steering;
        if (!q.suspended) return error.QueueNotSuspended;
        q.suspended = false;
        changedLocked(s);
        if (s.turn.busy) return;
    }
    // Claim the normal busy slot before handing it to the oldest pending prompt.
    if (s.tryBeginPrompt(false)) finish(s);
}

pub fn retainWakes(s: *Session, lanes: std.EnumSet(queue.Lane)) void {
    s.mutex.lockUncancelable(s.rt.io);
    defer s.mutex.unlock(s.rt.io);
    const rows = &s.turn.steering.items;
    var kept: usize = 0;
    for (rows.items) |item| {
        if (item.inbox) |lane| if (!lanes.contains(lane)) continue;
        rows.items[kept] = item;
        kept += 1;
    }
    if (kept != rows.items.len) {
        rows.shrinkRetainingCapacity(kept);
        changedLocked(s);
    }
}

pub fn acceptsModelInput(s: *Session) bool {
    s.mutex.lockUncancelable(s.rt.io);
    defer s.mutex.unlock(s.rt.io);
    return s.turn.steering.accepts_steer;
}

pub fn receive(s: *Session, text: []const u8, steer: bool) !Delivery {
    if (s.parent != null) return error.RootSessionRequired;
    return receivePrompt(s, .{ .text = text }, steer);
}

pub fn receivePrompt(s: *Session, request: pending.Prompt, steer: bool) !Delivery {
    if (s.parent != null) return error.RootSessionRequired;
    const urls = request.images orelse &.{};
    if (std.mem.trim(u8, request.text, " \r\n\t").len == 0 and urls.len == 0) return error.EmptyMessage;
    const owned = try queue.Input.own(s.allocator, request.text, steer, urls);
    errdefer owned.deinit(s.allocator);
    return admit(s, owned);
}

pub fn wakeInbox(s: *Session, lane: queue.Lane) !Delivery {
    if (s.parent != null) return error.RootSessionRequired;
    return admit(s, .{ .steer = lane == .steer, .inbox = lane });
}

fn admit(s: *Session, input: queue.Input) !Delivery {
    while (!s.tryBeginPrompt(true)) {
        s.mutex.lockUncancelable(s.rt.io);
        defer s.mutex.unlock(s.rt.io);
        if (!s.turn.busy) continue;
        var item = input;
        item.steer = item.steer and s.turn.steering.accepts_steer and (item.inbox != null or !s.turn.steering.suspended);
        if (item.inbox) |lane| {
            for (s.turn.steering.items.items) |queued| {
                if (queued.inbox == lane) return if (queued.steer) .steer else .queued;
            }
        }
        // Preserve FIFO within each origin and lane. Human input goes ahead
        // of background notices in the same lane.
        const queue_items = &s.turn.steering.items;
        if (item.inbox == null) {
            for (queue_items.items, 0..) |queued, i| {
                if (queued.inbox != null and queued.steer == item.steer) {
                    try queue_items.insert(s.allocator, i, item);
                    changedLocked(s);
                    return if (item.steer) .steer else .queued;
                }
            }
        }
        try queue_items.append(s.allocator, item);
        changedLocked(s);
        return if (item.steer) .steer else .queued;
    }
    errdefer s.end();
    try start(s, input);
    return .started;
}

fn start(s: *Session, item: queue.Input) !void {
    if (item.inbox) |lane| return s.rt.tasks.spawn(runInbox, .{ s, lane });
    const images = try imageItem(s.allocator, item);
    errdefer if (images) |bytes| s.allocator.free(bytes);
    try s.rt.tasks.spawn(loop.runTurnThread, .{ s, item.text, images, true, null, false, null });
    item.freeImages(s.allocator);
}

fn imageItem(a: std.mem.Allocator, item: queue.Input) !?[]u8 {
    if (item.images.len == 0) return null;
    var urls = std.json.Array.init(a);
    defer urls.deinit();
    for (item.images) |url| try urls.append(.{ .string = url });
    return try loop.imageMessageItem(a, item.text, .{ .array = urls });
}

fn runInbox(s: *Session, lane: queue.Lane) void {
    defer s.end();
    const notice = (inbox.notice(s, lane) catch |err| {
        s.emitError("Could not load agent messages: {s}", .{@errorName(err)});
        return;
    }) orelse return;
    defer s.allocator.free(notice);
    // A running cell may already have drained the mail while the wake waited.
    _ = loop.runNotification(s, notice);
}

pub fn open(s: *Session) void {
    if (s.parent != null) return;
    s.mutex.lockUncancelable(s.rt.io);
    defer s.mutex.unlock(s.rt.io);
    s.turn.steering.accepts_steer = !s.isCancelled();
}

fn takeSteer(s: *Session, close_if_empty: bool) ?queue.Input {
    s.mutex.lockUncancelable(s.rt.io);
    defer s.mutex.unlock(s.rt.io);
    for (s.turn.steering.items.items, 0..) |msg, i| {
        if (msg.steer and (!s.turn.steering.suspended or msg.inbox != null)) {
            const removed = s.turn.steering.items.orderedRemove(i);
            changedLocked(s);
            return removed;
        }
    }
    if (close_if_empty) s.turn.steering.accepts_steer = false;
    return null;
}

/// Called only between complete model steps, after all call outputs are paired.
/// At the final boundary, close admission under the same lock as receive().
pub fn inject(s: *Session, final: bool) ?bool {
    return injectItems(s, final) catch |err| {
        s.emitError("Could not record steering: {s}", .{@errorName(err)});
        return null;
    };
}

fn recordSteer(s: *Session, text: []const u8) !void {
    try @import("../session/custom.zig").deliver(s);
    s.emitEvent(.{ .@"user.message" = .{ .text = text } }, true);
    const item = try @import("model_io.zig").messageItem(s.allocator, "user", text);
    defer s.allocator.free(item);
    try s.appendHistory(item);
}

fn injectItems(s: *Session, final: bool) !bool {
    if (s.parent != null) {
        const scheduler = @import("rlm/runtime_scheduler.zig").forRuntime(s.rt);
        var had_mail = false;
        while (scheduler.takeChildSteer(s)) |text| {
            defer s.allocator.free(text);
            try recordSteer(s, text);
            had_mail = true;
        }
        if (final and had_mail) s.turn.notification_only = true;
        return had_mail;
    }
    var injected = long_tasks.injectHeartbeat(s, recordSteer) catch |err| blk: {
        s.emitError("Could not deliver heartbeat: {s}", .{@errorName(err)});
        break :blk false;
    };
    var agent_only = !injected;
    while (takeSteer(s, final and !injected)) |item| {
        const text = if (item.inbox) |lane| (try inbox.notice(s, lane)) orelse continue else item.text;
        defer s.allocator.free(text);
        defer item.freeImages(s.allocator);
        if (try imageItem(s.allocator, item)) |image| {
            defer s.allocator.free(image);
            try @import("../session/custom.zig").deliver(s);
            @import("../session/image_replay.zig").emitUser(s, text, image);
            try s.appendHistory(image);
        } else try recordSteer(s, text);
        if (item.inbox == null) agent_only = false;
        injected = true;
    }
    if (injected and (final or !agent_only)) s.turn.notification_only = agent_only;
    return injected;
}

pub fn finish(s: *Session) void {
    // A failed or interrupted model step leaves the wake durable for recovery.
    s.turn.steering.announcing.clearAndFree(s.allocator);
    while (true) {
        const next = blk: {
            s.mutex.lockUncancelable(s.rt.io);
            defer s.mutex.unlock(s.rt.io);
            if (s.rt.isStopping()) s.turn.steering.clear(s.allocator);
            // A turn that failed before another model boundary leaves its
            // remaining input for subsequent turns, in arrival order.
            for (s.turn.steering.items.items) |*message| {
                if (!s.turn.steering.suspended or message.inbox != null) message.steer = false;
            }
            const next = s.turn.steering.next();
            if (next != null) changedLocked(s);
            s.turn.steering.accepts_steer = next != null;
            if (next != null) {
                // Transfer the busy slot directly to the oldest follow-up.
                s.turn.cancel.reset();
                s.turn.shell_cancel.reset();
            } else {
                s.turn.busy = false;
                s.cond.broadcast(s.rt.io);
            }
            break :blk next;
        };
        const item = next orelse {
            // Resolve the pending gate before publishing idle. Otherwise the
            // next command can change settings under the preceding boundary.
            @import("auto_refine.zig").checkpoint(s);
            // A new prompt can claim the busy slot while checkpoint runs.
            // Publish idle under the same lock that guards busy, so a stale
            // idle cannot overwrite the new turn's running status.
            s.mutex.lockUncancelable(s.rt.io);
            defer s.mutex.unlock(s.rt.io);
            if (!s.turn.busy) s.emitEvent(.{ .@"daemon.status" = .{ .state = "idle" } }, false);
            return;
        };
        s.emitEvent(.{ .@"daemon.status" = .{ .state = "running" } }, false);
        start(s, item) catch |err| {
            item.deinit(s.allocator);
            s.emitError("Could not start queued prompt: {s}", .{@errorName(err)});
            continue;
        };
        return;
    }
}

pub const Stop = struct { was_busy: bool, discarded: usize };

pub fn stop(s: *Session) !Stop {
    return stopWorker(s, false);
}

pub fn stopWorker(s: *Session, preserve_schedules: bool) !Stop {
    if (s.parent != null) return error.RootSessionRequired;
    const result: Stop = blk: {
        s.mutex.lockUncancelable(s.rt.io);
        defer s.mutex.unlock(s.rt.io);
        const result: Stop = .{ .was_busy = s.turn.busy, .discarded = s.turn.steering.items.items.len };
        s.turn.steering.clear(s.allocator);
        changedLocked(s);
        s.turn.steering.accepts_steer = false;
        break :blk result;
    };
    if (preserve_schedules) s.interrupt() else try long_tasks.interrupt(s);
    try inbox.clearWakes(s, null);
    return result;
}

test "deferred custom message stays before steered user message on replay" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", t.allocator);
    defer t.allocator.free(home);
    var rt: @import("../runtime.zig").Runtime = undefined;
    try @import("../composition.zig").init(&rt, t.allocator, io, .{ .home_dir = home, .workspace = home, .python_script = "" }, .{ .base_url = "", .api_key = "", .model = "" });
    defer rt.deinit();
    const ws = try rt.workspace(home);
    const s = try rt.sessions.create(ws, "steer-order", "steer-order", .ask);
    try s.ensureDurable();
    s.turn.busy = true;
    defer s.turn.busy = false;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const row = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"customType":"note","content":"deferred-note","display":true}
    , .{});
    try @import("../session/custom.zig").append(s, row);
    try recordSteer(s, "steered-prompt");
    // Live history: deferred custom message comes before steered user prompt.
    try t.expectEqual(@as(usize, 2), s.context.history.items.len);
    try t.expect(std.mem.indexOf(u8, s.context.history.items[0], "deferred-note") != null);
    try t.expect(std.mem.indexOf(u8, s.context.history.items[1], "steered-prompt") != null);
    // Rebuilt history from journal must preserve the exact same order.
    try s.rebuildContext();
    try t.expectEqual(@as(usize, 2), s.context.history.items.len);
    try t.expect(std.mem.indexOf(u8, s.context.history.items[0], "deferred-note") != null);
    try t.expect(std.mem.indexOf(u8, s.context.history.items[1], "steered-prompt") != null);
}
