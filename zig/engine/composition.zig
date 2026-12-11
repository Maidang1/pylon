//! Production engine services shared by the daemon and integration tests.
const std = @import("std");
const runtime = @import("runtime.zig");
const llm = @import("llm/responses.zig");
const RlmScheduler = @import("agent/rlm/scheduler.zig").RlmScheduler;
const runtime_scheduler = @import("agent/rlm/runtime_scheduler.zig");

pub fn init(rt: *runtime.Runtime, allocator: std.mem.Allocator, io: std.Io, paths: runtime.Paths, defaults: llm.Config) !void {
    const scheduler = try allocator.create(RlmScheduler);
    errdefer allocator.destroy(scheduler);
    scheduler.* = RlmScheduler.init(rt);
    try rt.init(allocator, io, paths, defaults, .{
        .createKernel = @import("kernel/session_kernel.zig").create,
        .reviewAction = @import("agent/reviewer.zig").review,
        .finishTurn = @import("agent/steering.zig").finish,
    }, runtime_scheduler.port(scheduler));
}

test {
    _ = @import("runtime_test.zig");
    _ = @import("session/session_components_test.zig");
}
