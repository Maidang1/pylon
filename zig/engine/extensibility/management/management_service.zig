const api = @import("../../../core/protocol/management.zig");
const mcp = @import("manage_mcp.zig");
const package = @import("manage_package.zig");
const plugin = @import("manage_plugin.zig");
pub const service = api.Service{
    .mcp = .{ .help = mcp.help, .run = mcp.run },
    .package = .{ .help = package.help, .run = package.run },
    .plugin = .{ .help = plugin.help, .run = plugin.run },
};

test {
    _ = mcp;
}
