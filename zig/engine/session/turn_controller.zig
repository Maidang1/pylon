const std = @import("std");
const llm = @import("../llm/responses.zig");
const process = @import("../../core/process.zig");
const Queue = @import("steering_queue.zig").Queue;

pub const TurnController = struct {
    io: std.Io,
    /// Also held by steering when handing the busy slot to a follow-up turn.
    mutex: *std.Io.Mutex,
    busy: bool = false,
    steering: Queue = .{},
    cancel: llm.Cancel,
    shell_cancel: process.CancelToken = .{},
    schema: ?[]const u8 = null,
    search: bool = false,
    gate: ?[]const u8 = null,
    next_shell_exec: u64 = 1,

    pub fn init(io: std.Io, mutex: *std.Io.Mutex) TurnController {
        return .{ .io = io, .mutex = mutex, .cancel = llm.Cancel.init(io) };
    }

    pub fn deinit(self: *TurnController, a: std.mem.Allocator) void {
        self.steering.clear(a);
    }

    pub fn takeShellExecId(self: *TurnController) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const id = self.next_shell_exec;
        self.next_shell_exec += 1;
        return id;
    }

    pub fn tryBeginPrompt(self: *TurnController, accepts_steer: bool) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.busy) return false;
        self.busy = true;
        self.steering.accepts_steer = accepts_steer;
        self.cancel.reset();
        self.shell_cancel.reset();
        return true;
    }

    pub fn isBusy(self: *TurnController) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.busy;
    }

    pub fn interrupt(self: *TurnController) void {
        self.cancel.trigger();
        self.shell_cancel.cancel();
    }
};
