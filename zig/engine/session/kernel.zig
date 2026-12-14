//! Session-facing operations of a persistent execution kernel.
const KernelBash = @import("../../core/protocol/commands.zig").KernelBash;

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
        bash_activity: ?*const fn (*anyopaque, KernelBash) anyerror![]u8 = null,
        load_skills: ?*const fn (*anyopaque, []const u8) anyerror![]u8 = null,
        exec: *const fn (*anyopaque, []const u8, ?u64, ?bool) anyerror![]u8,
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
    pub fn bashActivity(self: Kernel, request: KernelBash) ![]u8 {
        const call = self.ops.bash_activity orelse return error.KernelBashUnavailable;
        return call(self.ptr, request);
    }
    pub fn loadSkills(self: Kernel, packages: []const u8) ![]u8 {
        const load = self.ops.load_skills orelse return error.PythonSkillLoadingUnavailable;
        return load(self.ptr, packages);
    }
    pub fn execWithSpan(self: Kernel, code: []const u8, span_id: ?u64) ![]u8 {
        return self.ops.exec(self.ptr, code, span_id, null);
    }
    pub fn execWithMedia(self: Kernel, code: []const u8, span_id: ?u64, native_video: bool) ![]u8 {
        return self.ops.exec(self.ptr, code, span_id, native_video);
    }
};
