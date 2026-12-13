//! Pending human input is transient. Only the turn owner appends it to history.
const std = @import("std");
const Session = @import("../session/session.zig").Session;
const loop = @import("loop.zig");
const long_tasks = @import("long_tasks.zig");

pub const Delivery = enum { started, steer, queued };
pub fn receive(s: *Session, text: []const u8, steer: bool) !Delivery {
    if (s.parent != null) return error.RootSessionRequired;
    if (std.mem.trim(u8, text, " \r\n\t").len == 0) return error.EmptyMessage;
    const owned = try s.allocator.dupe(u8, text);
    errdefer s.allocator.free(owned);
    while (!s.tryBeginPrompt(true)) {
        s.mutex.lockUncancelable(s.rt.io);
        defer s.mutex.unlock(s.rt.io);
        if (!s.turn.busy) continue;
        const in_turn = steer and s.turn.steering.accepts_steer;
        try s.turn.steering.items.append(s.allocator, .{ .text = owned, .steer = in_turn });
        return if (in_turn) .steer else .queued;
    }
    errdefer s.end();
    try s.rt.tasks.spawn(loop.runTurnThread, .{ s, owned, null, true, null, false, null });
    return .started;
}

pub fn open(s: *Session) void {
    if (s.parent != null) return;
    s.mutex.lockUncancelable(s.rt.io);
    defer s.mutex.unlock(s.rt.io);
    s.turn.steering.accepts_steer = !s.isCancelled();
}

fn takeSteer(s: *Session, close_if_empty: bool) ?[]u8 {
    s.mutex.lockUncancelable(s.rt.io);
    defer s.mutex.unlock(s.rt.io);
    for (s.turn.steering.items.items, 0..) |msg, i| {
        if (msg.steer) return s.turn.steering.items.orderedRemove(i).text;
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

fn injectItems(s: *Session, final: bool) !bool {
    if (s.parent != null) return false;
    var injected = false;
    while (takeSteer(s, final and !injected)) |text| {
        defer s.allocator.free(text);
        const item = try @import("model_io.zig").messageItem(s.allocator, "user", text);
        defer s.allocator.free(item);
        try s.appendHistory(item);
        s.emitEvent(.{ .@"user.message" = .{ .text = text } }, true);
        injected = true;
    }
    return injected;
}

pub fn finish(s: *Session) void {
    while (true) {
        const next = blk: {
            s.mutex.lockUncancelable(s.rt.io);
            defer s.mutex.unlock(s.rt.io);
            if (s.rt.isStopping()) s.turn.steering.clear(s.allocator);
            // A turn that failed before another model boundary leaves its
            // remaining input for subsequent turns, in arrival order.
            for (s.turn.steering.items.items) |*message| message.steer = false;
            const next = s.turn.steering.next();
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
        const text = next orelse {
            s.emitEvent(.{ .@"daemon.status" = .{ .state = "idle" } }, false);
            return;
        };
        s.emitEvent(.{ .@"daemon.status" = .{ .state = "running" } }, false);
        s.rt.tasks.spawn(loop.runTurnThread, .{ s, text, null, true, null, false, null }) catch |err| {
            s.allocator.free(text);
            s.emitError("Could not start queued prompt: {s}", .{@errorName(err)});
            continue;
        };
        return;
    }
}

pub const Stop = struct { was_busy: bool, discarded: usize };

pub fn stop(s: *Session) !Stop {
    if (s.parent != null) return error.RootSessionRequired;
    const result: Stop = blk: {
        s.mutex.lockUncancelable(s.rt.io);
        defer s.mutex.unlock(s.rt.io);
        const result: Stop = .{ .was_busy = s.turn.busy, .discarded = s.turn.steering.items.items.len };
        s.turn.steering.clear(s.allocator);
        s.turn.steering.accepts_steer = false;
        break :blk result;
    };
    try long_tasks.interrupt(s);
    return result;
}
