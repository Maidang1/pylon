//! Native local configuration/package CLI. No daemon or language runtime required.
const std = @import("std");
const core = @import("../client.zig");
const mcp = @import("manage_mcp.zig");
const package = @import("manage_package.zig");
pub const help =
    \\  pylon-agent mcp <add|list|get|remove>              Manage user MCP servers
    \\  pylon-agent package <install|list|remove|update> [--local]   Manage user or project capability packages
;
pub fn run(ctx: *core.Context, args: []const []const u8) !u8 {
    if (args.len == 0 or (!core.eq(args[0], "mcp") and !core.eq(args[0], "package"))) return ctx.fail(help);
    const is_mcp = core.eq(args[0], "mcp");
    var show_help = args.len == 1;
    for (args[1..]) |arg| {
        if (core.eq(arg, "--")) break;
        if (core.eq(arg, "--help") or core.eq(arg, "-h")) show_help = true;
    }
    const message = if (show_help) (if (is_mcp) mcp.help else package.help) else if (is_mcp) try mcp.run(ctx, args[1..]) else try package.run(ctx, args[1..]);
    try ctx.print("{s}\n", .{message});
    return 0;
}
test {
    std.testing.refAllDecls(mcp);
    std.testing.refAllDecls(package);
}
