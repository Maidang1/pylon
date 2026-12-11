//! Native local configuration/package CLI. No daemon or language runtime required.
const std = @import("std");
const core = @import("../shared/client.zig");
const management = @import("../../core/protocol/management.zig");
const hooks = @import("manage_hooks.zig");
pub const help =
    \\  pylon-agent mcp <add|list|get|remove>              Manage user MCP servers
    \\  pylon-agent mcp login|logout NAME               Manage OAuth credentials
    \\  pylon-agent package <install|list|remove|update> [--local]   Manage user or project capability packages
    \\  pylon-agent plugin <validate|install|list|enable|disable|update|remove|search|marketplace>   Manage plugins and marketplaces
    \\  pylon-agent hooks <list|test>                      Inspect and test lifecycle hooks
;
pub fn run(ctx: *core.Context, services: management.Service, inspection: @import("../../core/protocol/hook_inspection.zig").Service, args: []const []const u8) !u8 {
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
    var local = management.Context{
        .allocator = ctx.allocator,
        .io = ctx.io,
        .env = ctx.env,
        .paths = .{ .workspace = ctx.paths.workspace, .home = ctx.paths.home },
        .mute_errors = ctx.mute_errors,
    };
    defer if (local.last_error) |message| {
        ctx.last_error = message;
    };
    const message = if (is_hooks)
        (if (show_help) hooks.help else try hooks.run(ctx, inspection, args[1..]))
    else blk: {
        const op = if (is_mcp) services.mcp else if (is_pkg) services.package else services.plugin;
        break :blk if (show_help) op.help else try op.run(&local, args[1..]);
    };
    try ctx.print("{s}\n", .{message});
    return 0;
}
test {
    std.testing.refAllDecls(hooks);
}
