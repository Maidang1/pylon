const Session = @import("../session/session.zig").Session;
const Kernel = @import("../session/kernel.zig").Kernel;
const PtcBridge = @import("bridge.zig").PtcBridge;

pub fn create(s: *Session) !Kernel {
    const b = try s.allocator.create(PtcBridge);
    b.* = PtcBridge.init(s);
    return .{ .ptr = b, .ops = &ops };
}

const ops: Kernel.Ops = .{
    .action = action,
    .alive = alive,
    .dirty = dirty,
    .snapshot = snapshot,
    .inspect = inspect,
    .bash_activity = bashActivity,
    .load_skills = loadSkills,
    .exec = exec,
};

fn bridge(ptr: *anyopaque) *PtcBridge {
    return @ptrCast(@alignCast(ptr));
}

fn action(ptr: *anyopaque, command: Kernel.Action) void {
    const b = bridge(ptr);
    switch (command) {
        .destroy => {
            const allocator = b.allocator;
            b.deinit();
            allocator.destroy(b);
        },
        .stop => b.stop(),
        .discard => b.stopDiscard(),
        .interrupt => b.interrupt(),
        .wait_snapshot => b.waitSnapshot(),
        .schedule_snapshot => b.scheduleSnapshot(),
    }
}

fn alive(ptr: *anyopaque) bool {
    return bridge(ptr).isAlive();
}
fn dirty(ptr: *anyopaque) bool {
    return bridge(ptr).isDirty();
}
fn snapshot(ptr: *anyopaque) !void {
    return bridge(ptr).snapshotNow();
}
fn inspect(ptr: *anyopaque) ![]u8 {
    return bridge(ptr).inspectVars();
}
fn bashActivity(ptr: *anyopaque, request: @import("../../core/protocol/commands.zig").KernelBash) ![]u8 {
    return bridge(ptr).bashActivity(request);
}
fn loadSkills(ptr: *anyopaque, packages: []const u8) ![]u8 {
    return bridge(ptr).loadSkills(packages);
}
fn exec(ptr: *anyopaque, code: []const u8, span_id: ?u64, native_video: ?bool) ![]u8 {
    if (native_video) |enabled| return bridge(ptr).execWithMedia(code, span_id, enabled);
    return bridge(ptr).execWithSpan(code, span_id);
}
