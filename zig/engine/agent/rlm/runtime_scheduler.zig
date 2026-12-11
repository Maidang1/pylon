//! Binds the session scheduler port to the runtime's RLM task registry.
const std = @import("std");
const RlmScheduler = @import("scheduler.zig").RlmScheduler;
const Runtime = @import("../../runtime.zig").Runtime;
const Scheduler = @import("../../session/scheduler.zig").Scheduler;
const Session = @import("../../session/session.zig").Session;

pub fn port(scheduler: *RlmScheduler) Scheduler {
    return .{ .ptr = scheduler, .ops = &ops };
}

/// The task API used by tools, the agent loop and daemon dispatch.
pub fn forRuntime(rt: *Runtime) *RlmScheduler {
    std.debug.assert(rt.scheduler.ops == &ops);
    return impl(rt.scheduler.ptr);
}

const ops: Scheduler.Ops = .{
    .notify = notify,
    .publishActivity = publishActivity,
    .sessionRows = sessionRows,
    .broadcastTree = broadcastTree,
    .killAll = killAll,
    .deinit = deinit,
};

fn impl(ptr: *anyopaque) *RlmScheduler {
    return @ptrCast(@alignCast(ptr));
}

fn notify(ptr: *anyopaque) void {
    impl(ptr).notify();
}

fn publishActivity(ptr: *anyopaque, child: *Session, parent: *Session, line: []const u8, json: []const u8) void {
    impl(ptr).publishActivity(child, parent, line, json);
}

fn sessionRows(ptr: *anyopaque, arena: std.mem.Allocator, id: []const u8, loaded: ?*Session) ![]const RlmScheduler.SessionRow {
    return impl(ptr).sessionRows(arena, id, loaded);
}

fn broadcastTree(ptr: *anyopaque, root: *Session) void {
    impl(ptr).broadcastTree(root);
}

fn killAll(ptr: *anyopaque) void {
    impl(ptr).killAll();
}

fn deinit(ptr: *anyopaque) void {
    const scheduler = impl(ptr);
    const allocator = scheduler.rt.allocator;
    scheduler.deinit();
    allocator.destroy(scheduler);
}
