const std = @import("std");
const llm = @import("../llm/responses.zig");
const process = @import("../../core/process.zig");
const Queue = @import("steering_queue.zig").Queue;

pub const TurnController = struct {
    pub const Phase = enum(u8) { busy, model, tool, compacting };

    io: std.Io,
    /// Also held by steering when handing the busy slot to a follow-up turn.
    mutex: *std.Io.Mutex,
    busy: bool = false,
    /// Set while session.close waits for the tree to drain and stops kernels;
    /// new turns are refused instead of racing the teardown.
    closing: bool = false,
    phase: std.atomic.Value(Phase) = .init(.busy),
    /// Written only by the current turn, never inferred from prompt text.
    notification_only: bool = false,
    steering: Queue = .{},
    cancel: llm.Cancel,
    codex_socket: llm.SocketCache = .{},
    auto_refine: @import("auto_refine.zig").Control,
    shell_cancel: process.CancelToken = .{},
    schema: ?[]const u8 = null,
    search: bool = false,
    gate: ?[]const u8 = null,
    autonomous: ?@import("../../core/protocol/autonomous.zig").Config = null,
    /// The driver cell may return normally with a failed or over-budget machine.
    factory_failed: std.atomic.Value(bool) = .init(false),
    compact_focus: ?[]u8 = null,
    end_cell: std.atomic.Value(bool) = .init(false),
    next_shell_exec: u64 = 1,

    pub fn init(io: std.Io, mutex: *std.Io.Mutex) TurnController {
        return .{ .io = io, .mutex = mutex, .cancel = llm.Cancel.init(io), .auto_refine = .init(io) };
    }

    pub fn deinit(self: *TurnController, a: std.mem.Allocator) void {
        self.codex_socket.clear();
        if (self.compact_focus) |focus| a.free(focus);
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
        if (self.busy or self.closing) return false;
        self.busy = true;
        self.steering.accepts_steer = accepts_steer;
        self.cancel.reset();
        self.shell_cancel.reset();
        self.factory_failed.store(false, .release);
        return true;
    }

    /// Atomically refuses the close when a turn is already running.
    pub fn tryBeginClose(self: *TurnController) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.busy or self.closing) return false;
        self.closing = true;
        return true;
    }

    pub fn beginClose(self: *TurnController) void {
        self.mutex.lockUncancelable(self.io);
        self.closing = true;
        self.mutex.unlock(self.io);
    }

    pub fn cancelClose(self: *TurnController) void {
        self.mutex.lockUncancelable(self.io);
        self.closing = false;
        self.mutex.unlock(self.io);
    }

    pub fn isBusy(self: *TurnController) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.busy;
    }

    pub fn interrupt(self: *TurnController) void {
        self.auto_refine.cancel.trigger();
        self.cancel.trigger();
        self.shell_cancel.cancel();
    }
};
