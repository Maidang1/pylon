//! Local provider management. No daemon startup or session is needed.
const std = @import("std");
const core = @import("../shared/client.zig");
const auth = @import("../../core/provider_auth.zig");
const S = []const u8;
const eq = core.eq;
const Ctx = core.Context;

const usage =
    \\pylon-agent login [ID] [--device | --oauth | --api-key-stdin] [--json]
    \\pylon-agent logout [ID] [--json]
    \\pylon-agent auth list | status [ID] | use ID | refresh [ID] [--json]
    \\login without an ID lists providers. Configure public OAuth clients in
    \\PYLON_HOME/providers.json. Use "auth use config" for the API Config panel.
    \\API keys must come from a pipe. Logout removes local managed credentials.
;

fn progress(ptr: ?*anyopaque, bytes: S) void {
    const ctx: *Ctx = @ptrCast(@alignCast(ptr.?));
    ctx.err(bytes) catch {};
}

pub fn run(ctx: *Ctx, args: []const S) !u8 {
    return execute(ctx, args) catch |err| switch (err) {
        error.CommandFailed => err,
        error.UnknownProvider, error.InvalidProviderId => ctx.fail("Unknown provider. Use 'pylon-agent auth list' and check providers.json."),
        error.NoStoredCredential => ctx.fail("No stored provider credential. Use 'pylon-agent auth status'. API Config keys are managed with /config or /logout."),
        error.OAuthNotConfigured => ctx.fail("OAuth is not configured for this provider. Set client_id and endpoints in providers.json or use --api-key-stdin."),
        else => ctx.fail(try ctx.allocator.print("Provider authentication failed ({s}).", .{@errorName(err)})),
    };
}

fn execute(ctx: *Ctx, args: []const S) !u8 {
    const store = auth.Store{ .a = ctx.allocator, .io = ctx.io, .home = ctx.paths.home, .env = ctx.env, .progress = .{ .ctx = ctx, .write = progress } };
    var command: ?S = if (eq(args[0], "auth")) null else args[0];
    var json = false;
    var key = false;
    var flow: auth.Flow = .auto;
    var name: ?S = null;
    for (args[1..]) |arg| {
        if (eq(arg, "--json")) {
            json = true;
        } else if (eq(arg, "--help") or eq(arg, "-h")) {
            try ctx.print("{s}\n", .{usage});
            return 0;
        } else if (eq(arg, "--api-key-stdin") or eq(arg, "--device") or eq(arg, "--oauth")) {
            if (key or flow != .auto or !eq(command orelse "", "login")) return ctx.fail(usage);
            if (eq(arg, "--api-key-stdin")) key = true else flow = if (eq(arg, "--device")) .device else .oauth;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return ctx.fail(usage);
        } else if (command == null) {
            command = arg;
        } else if (name == null) {
            name = arg;
        } else return ctx.fail(usage);
    }
    const action = command orelse "status";
    if (eq(action, "list") or eq(action, "status") or (eq(action, "login") and name == null)) {
        if (key or flow != .auto) return ctx.fail(usage);
        var rows: std.ArrayList(auth.Row) = .empty;
        for (try store.rows()) |row| {
            if (name) |id| if (!eq(id, row.id)) continue;
            try rows.append(ctx.allocator, row);
        }
        if (rows.items.len == 0) return error.UnknownProvider;
        if (json) {
            try ctx.print("{s}\n", .{try core.stringify(ctx.allocator, rows.items)});
        } else {
            for (rows.items) |row| {
                try ctx.print("{s} {s} ({s})  {s} · {s} {s}{s}{s}{s}", .{ if (row.selected) "*" else " ", row.id, @tagName(row.provider), @tagName(row.status), @tagName(row.source), row.type orelse "", if (row.device) " · device" else "", if (row.oauth) " · oauth" else "", if (row.refreshable) " · refreshable" else "" });
                if (row.expires) |expires| try ctx.print(" · expires {s}", .{try @import("../acp/acp_protocol.zig").isoDate(ctx.allocator, expires)});
                try ctx.out("\n");
            }
            try ctx.out("Use login ID --api-key-stdin, --device or --oauth. * marks the selected provider.\n");
        }
        return 0;
    }
    const id: S = if (eq(action, "login")) blk: {
        if (key and try std.Io.File.stdin().isTty(ctx.io)) return ctx.fail("Pipe the key on stdin or use the masked /config field.");
        try store.login(name.?, flow, if (key) try core.readStdin(ctx) else null);
        break :blk name.?;
    } else if (eq(action, "logout")) try store.logout(name) else if (eq(action, "use")) blk: {
        try store.select(name orelse return ctx.fail(usage));
        break :blk name.?;
    } else if (eq(action, "refresh")) blk: {
        const target = name orelse (try store.state()).selected orelse return error.NoStoredCredential;
        _ = try store.refresh(target, false);
        break :blk target;
    } else return ctx.fail(usage);
    if (json) {
        try ctx.print("{s}\n", .{try core.stringify(ctx.allocator, .{ .action = action, .id = id })});
    } else {
        try ctx.print("Provider {s}: {s}.\n", .{ id, if (eq(action, "logout")) "local credential removed" else if (eq(action, "refresh")) "refreshed" else if (eq(action, "login")) "credential saved and selected" else "selected" });
    }
    return 0;
}

test {
    _ = auth;
}
