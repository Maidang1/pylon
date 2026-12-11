//! Native terminal entry point, rooted here to share client infrastructure.
const tui = @import("clients/tui/main.zig");
pub const io = tui.io;
pub const main = tui.main;
test {
    _ = tui;
}
