const std = @import("std");
const core = @import("../shared/client.zig");
const resources = @import("../../core/resource_settings.zig");
const eq = core.eq;
const S = []const u8;
const help =
    \\Usage:
    \\  pylon-agent config                         Toggle resources interactively
    \\  pylon-agent config [list] [--json]         Show resources and their IDs
    \\  pylon-agent config enable|disable|toggle ID
    \\
    \\Example: pylon-agent config disable builtin/skills/review-evidence
;

pub fn run(ctx: *core.Context, args: []const S) !u8 {
    return manage(ctx, args) catch |err| {
        if (err == error.CommandFailed) return err;
        return ctx.fail(try ctx.allocator.print("Could not manage resources: {s}", .{@errorName(err)}));
    };
}

fn manage(ctx: *core.Context, args: []const S) !u8 {
    const a = ctx.allocator;
    const io = ctx.io;
    const stdin = std.Io.File.stdin();
    const home = ctx.paths.home;
    const workspace = ctx.paths.workspace;
    const action = if (args.len == 0) "list" else args[0];
    if (eq(action, "--help") or eq(action, "-h")) {
        try ctx.print("{s}\n", .{help});
        return 0;
    }
    const rows = try resources.list(a, io, home, workspace);
    if ((args.len == 1 and eq(action, "--json")) or (args.len == 2 and eq(action, "list") and eq(args[1], "--json"))) {
        try ctx.print("{s}\n", .{try core.stringify(a, .{ .resources = rows })});
        return 0;
    }
    if (args.len == 2 and (eq(action, "enable") or eq(action, "disable") or eq(action, "toggle"))) {
        for (rows) |r| {
            if (!eq(r.id, args[1])) continue;
            const enabled = if (eq(action, "toggle")) !r.enabled else eq(action, "enable");
            try resources.set(a, io, home, workspace, r.id, enabled);
            try ctx.print("{s} {s}\n", .{ if (enabled) "Enabled" else "Disabled", r.id });
            return 0;
        }
        return ctx.fail(try a.print("Unknown resource {s}. Use 'pylon-agent config list' for available IDs.", .{args[1]}));
    }
    if (!eq(action, "list") or args.len > 1) return ctx.fail(help);
    const interactive = args.len == 0 and try stdin.isTty(io) and try std.Io.File.stdout().isTty(io);
    var buf: [128]u8 = undefined;
    var reader = stdin.readerStreaming(io, &buf);
    while (true) {
        for (rows, 1..) |r, i| try ctx.print("{d}. [{s}] {s} · {s}\n", .{ i, if (r.enabled) "x" else " ", r.id, r.source });
        if (!interactive) break;
        try ctx.out("Toggle a number, or press Enter to finish > ");
        const line = (try reader.interface.takeDelimiter('\n')) orelse break;
        const answer = std.mem.trim(u8, line, " \t\r");
        if (answer.len == 0 or eq(answer, "q")) break;
        const index = std.fmt.parseInt(usize, answer, 10) catch 0;
        if (index == 0 or index > rows.len) {
            try ctx.err("Select a listed resource number.\n");
            continue;
        }
        const item = &rows[index - 1];
        try resources.set(a, io, home, workspace, item.id, !item.enabled);
        item.enabled = !item.enabled;
    }
    return 0;
}
