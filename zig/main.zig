//! Daemon module root shared with the native build and test runner.
pub const main = @import("daemon/main.zig").main;
test {
    _ = @import("daemon/main.zig");
    _ = @import("engine/kernel/bridge.zig");
}
