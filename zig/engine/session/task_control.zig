//! State shared between the goal scheduler and a session's active long task.
const std = @import("std");
const never = std.math.maxInt(i64);

pub const Active = struct {
    schedule_id: ?[]const u8 = null,
    heartbeat: bool = false,
    quota_wait: bool = false,
    superseded: bool = false,
    goal_complete: std.atomic.Value(bool) = .init(false),
    gate_timed_out: bool = false,
};

pub const Control = struct {
    mutex: std.Io.Mutex = .init,
    due_ms: std.atomic.Value(i64) = .init(never),
    gate_deadline_ms: std.atomic.Value(i64) = .init(never),
    /// Borrowed from the worker until it commits its result.
    worker: ?*Active = null,
};
