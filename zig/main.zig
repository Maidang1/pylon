//! Daemon module root shared with the native build and test runner.
pub const main = @import("daemon/main.zig").main;
test {
    _ = @import("daemon/main.zig");
    _ = @import("project_memory_test.zig");
    _ = @import("engine/agent/rlm/scheduler.zig");
    _ = @import("engine/agent/rlm/history.zig");
    _ = @import("engine/agent/rlm/delegation.zig");
    _ = @import("engine/agent/rlm/board.zig");
    _ = @import("engine/agent/rlm/verification.zig");
    _ = @import("engine/llm/provider_retry.zig");
    _ = @import("engine/kernel/bridge.zig");
}
