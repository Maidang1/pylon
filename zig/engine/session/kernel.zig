//! Session-facing operations of a persistent execution kernel.
pub const Kernel = struct {
    ptr: *anyopaque,
    ops: *const Ops,

    pub const Action = enum { destroy, stop, discard, interrupt, wait_snapshot, schedule_snapshot };
    pub const Ops = struct {
        action: *const fn (*anyopaque, Action) void,
        alive: *const fn (*anyopaque) bool,
        dirty: *const fn (*anyopaque) bool,
        snapshot: *const fn (*anyopaque) anyerror!void,
        inspect: *const fn (*anyopaque) anyerror![]u8,
        exec: *const fn (*anyopaque, []const u8, ?u64) anyerror![]u8,
    };

    pub fn deinit(self: Kernel) void {
        self.ops.action(self.ptr, .destroy);
    }
    pub fn stop(self: Kernel) void {
        self.ops.action(self.ptr, .stop);
    }
    pub fn stopDiscard(self: Kernel) void {
        self.ops.action(self.ptr, .discard);
    }
    pub fn interrupt(self: Kernel) void {
        self.ops.action(self.ptr, .interrupt);
    }
    pub fn waitSnapshot(self: Kernel) void {
        self.ops.action(self.ptr, .wait_snapshot);
    }
    pub fn scheduleSnapshot(self: Kernel) void {
        self.ops.action(self.ptr, .schedule_snapshot);
    }
    pub fn isAlive(self: Kernel) bool {
        return self.ops.alive(self.ptr);
    }
    pub fn isDirty(self: Kernel) bool {
        return self.ops.dirty(self.ptr);
    }
    pub fn snapshotNow(self: Kernel) !void {
        return self.ops.snapshot(self.ptr);
    }
    pub fn inspectVars(self: Kernel) ![]u8 {
        return self.ops.inspect(self.ptr);
    }
    pub fn execWithSpan(self: Kernel, code: []const u8, span_id: ?u64) ![]u8 {
        return self.ops.exec(self.ptr, code, span_id);
    }
};
