//! Native local configuration/package CLI. No daemon or language runtime required.
const std = @import("std");
const core = @import("../client.zig");
const mcp = @import("manage_mcp.zig");
const package = @import("manage_package.zig");
const plugin = @import("manage_plugin.zig");
const hooks = @import("manage_hooks.zig");
pub const help =
    \\  pylon-agent mcp <add|list|get|remove>              Manage user MCP servers
    \\  pylon-agent package <install|list|remove|update> [--local]   Manage user or project capability packages
    \\  pylon-agent plugin <validate|install|list|enable|disable|update|remove|search|marketplace>   Manage plugins and marketplaces
    \\  pylon-agent hooks <list|test>                      Inspect and test lifecycle hooks
;
pub fn run(ctx: *core.Context, args: []const []const u8) !u8 {
    if (args.len == 0) return ctx.fail(help);
    const cmd = args[0];
    const is_mcp = core.eq(cmd, "mcp");
    const is_pkg = core.eq(cmd, "package");
    const is_plugin = core.eq(cmd, "plugin") or core.eq(cmd, "plugins");
    const is_hooks = core.eq(cmd, "hooks");
    if (!is_mcp and !is_pkg and !is_plugin and !is_hooks) return ctx.fail(help);
    var show_help = args.len == 1;
    for (args[1..]) |arg| {
        if (core.eq(arg, "--")) break;
        if (core.eq(arg, "--help") or core.eq(arg, "-h")) show_help = true;
    }
    const message = if (show_help)
        (if (is_mcp) mcp.help else if (is_pkg) package.help else if (is_plugin) plugin.help else hooks.help)
    else if (is_mcp)
        try mcp.run(ctx, args[1..])
    else if (is_pkg)
        try package.run(ctx, args[1..])
    else if (is_plugin)
        try plugin.run(ctx, args[1..])
    else
        try hooks.run(ctx, args[1..]);
    try ctx.print("{s}\n", .{message});
    return 0;
}
test {
    std.testing.refAllDecls(mcp);
    std.testing.refAllDecls(package);
    std.testing.refAllDecls(plugin);
    std.testing.refAllDecls(hooks);
}
