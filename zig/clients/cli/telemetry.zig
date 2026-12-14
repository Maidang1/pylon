//! Local user settings shared with the daemon. No connection or model required.
const core = @import("../shared/client.zig");
const api = @import("../../core/protocol/reporting.zig");
const settings = @import("../../core/reporting/settings.zig");

const usage =
    \\pylon-agent telemetry [status|on|off]
    \\pylon-agent traces [status|on|off|login]
    \\Both are off by default. Choose telemetry.endpoint or traces.endpoint in
    \\PYLON_HOME/config.json, or set PYLON_TELEMETRY_URL or PYLON_TRACES_URL.
    \\on allows anonymous turn counters or automatic trace metadata to this
    \\collector only. off removes consent. login stores PYLON_TRACES_TOKEN.
    \\In the TUI use /traces preview, upload-current or upload-all.
;

pub fn run(ctx: *core.Context, channel: api.Channel, args: []const []const u8) !u8 {
    if (args.len > 1) return ctx.fail(usage);
    const arg = if (args.len == 0) "status" else args[0];
    if (core.eq(arg, "-h") or core.eq(arg, "--help")) {
        try ctx.print("{s}\n", .{usage});
        return 0;
    }
    const action = api.parse(channel, arg) orelse return ctx.fail(usage);
    if (action == .upload or action == .upload_all) return ctx.fail(usage);
    const c = settings.Context{ .io = ctx.io, .home = ctx.paths.home, .workspace = ctx.paths.workspace, .env = ctx.env };
    const result = c.control(ctx.allocator, .{ .channel = channel, .action = action }) catch |err| return ctx.fail(settings.message(err));
    try ctx.print("{s}\n", .{result});
    return 0;
}
