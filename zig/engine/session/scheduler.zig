//! Scheduler operations needed to maintain sessions and shut down the runtime.
const std = @import("std");
const Session = @import("session.zig").Session;
const SessionChild = @import("../../core/protocol/events.zig").SessionChild;

pub const Scheduler = struct {
    ptr: *anyopaque,
    ops: *const Ops,

    pub const Ops = struct {
        notify: *const fn (*anyopaque) void,
        publishActivity: *const fn (*anyopaque, *Session, *Session, []const u8, []const u8) void,
        sessionRows: *const fn (*anyopaque, std.mem.Allocator, []const u8, ?*Session) anyerror![]const SessionChild,
        broadcastTree: *const fn (*anyopaque, *Session) void,
        killAll: *const fn (*anyopaque) void,
        deinit: *const fn (*anyopaque) void,
    };

    pub fn notify(self: Scheduler) void {
        self.ops.notify(self.ptr);
    }

    pub fn publishActivity(self: Scheduler, child: *Session, parent: *Session, line: []const u8, json: []const u8) void {
        self.ops.publishActivity(self.ptr, child, parent, line, json);
    }

    pub fn sessionRows(self: Scheduler, arena: std.mem.Allocator, id: []const u8, loaded: ?*Session) ![]const SessionChild {
        return self.ops.sessionRows(self.ptr, arena, id, loaded);
    }

    pub fn broadcastTree(self: Scheduler, root: *Session) void {
        self.ops.broadcastTree(self.ptr, root);
    }

    pub fn killAll(self: Scheduler) void {
        self.ops.killAll(self.ptr);
    }

    pub fn deinit(self: Scheduler) void {
        self.ops.deinit(self.ptr);
    }
};
