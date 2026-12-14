//! Native terminal entry point, rooted here to share client infrastructure.
const tui = @import("clients/tui/main.zig");
const std = @import("std");
pub const io = tui.io;
pub fn main(init: std.process.Init) !void {
    return tui.main(init, discover);
}

// Discovery is injected here, like the CLI's offline management services.
// Only load service descriptions. Live registrations belong to the daemon.
fn discover(a: std.mem.Allocator, runtime: std.Io, home: []const u8) ![]u8 {
    var group = @import("core/tasks.zig").TaskGroup.init(runtime);
    var registry: @import("engine/mcp/registry.zig").McpRegistry = .{
        .allocator = a,
        .io = runtime,
        .tasks = &group,
        .workspace = &.{},
        .home_dir = try a.dupe(u8, home),
        .base_env = null,
        .env_lookup = .{ .get_fn = struct {
            fn none(_: ?*const anyopaque, _: []const u8) ?[]const u8 {
                return null;
            }
        }.none },
    };
    defer a.free(registry.home_dir);
    var cancel: @import("core/process.zig").CancelToken = .{};
    var args: std.json.ObjectMap = .empty;
    defer args.deinit(a);
    // Includes the three built-ins and up to 50 user descriptions.
    try args.put(a, "limit", .{ .integer = 200 });
    return @import("engine/mcp/discovery.zig").run(&registry, a, &cancel, "mcp.list_plugins", args);
}
test {
    _ = tui;
}
