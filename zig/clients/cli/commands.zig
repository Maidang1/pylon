//! Session lifecycle, control and dispatch for the native command-line client.
const std = @import("std");
const core = @import("../shared/client.zig");
const sessionSummary = @import("../shared/session_row.zig").sessionSummary;
const wire = @import("../../core/protocol/wire.zig");
const arg_parser = @import("commands_args.zig");
const tasks = @import("tasks.zig");
const inspect = @import("inspect.zig");
const eq = core.eq;
const field = core.field;
const text = core.text;

pub fn run(ctx: *core.Context, args: []const []const u8) !u8 {
    if (args.len == 0) {
        ctx.open_tui = true;
        return 0;
    }
    const cmd = args[0];
    if (eq(cmd, "session") or eq(cmd, "sessions")) {
        var sub: []const u8 = if (args.len > 1) args[1] else "list";
        var rest = args[@min(args.len, 2)..];
        if (eq(cmd, "sessions") and std.mem.startsWith(u8, sub, "-")) {
            sub = "list";
            rest = args[1..];
        }
        if (eq(sub, "archive") or eq(sub, "unarchive")) return setArchived(ctx, sub, rest);
        if (eq(sub, "export") or eq(sub, "import") or eq(sub, "fork") or eq(sub, "rename")) return archive(ctx, sub, rest, false);
        if (eq(sub, "list") or eq(sub, "status") or eq(sub, "resume") or eq(sub, "attach")) return session(ctx, sub, rest);
        return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Unknown session command: {s}", .{sub}));
    }
    if (eq(cmd, "archive") or eq(cmd, "unarchive")) return setArchived(ctx, cmd, args[1..]);
    if (eq(cmd, "list") or eq(cmd, "agents")) return session(ctx, "list", args[1..]);
    if (eq(cmd, "status") or eq(cmd, "resume") or eq(cmd, "attach")) return session(ctx, cmd, args[1..]);
    if (eq(cmd, "send") or eq(cmd, "stop")) return control(ctx, cmd, args[1..]);
    if (eq(cmd, "--fork")) return archive(ctx, "fork", args[1..], true);
    if (eq(cmd, "-r") or eq(cmd, "--resume") or eq(cmd, "-c") or eq(cmd, "--continue")) {
        const by_id = (eq(cmd, "-r") or eq(cmd, "--resume")) and args.len > 1 and !std.mem.startsWith(u8, args[1], "-");
        if (args.len > @as(usize, if (by_id) 2 else 1)) return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Unexpected arguments to {s}", .{cmd}));
        return session(ctx, "resume", &.{if (by_id) args[1] else "latest"});
    }
    if (eq(cmd, "--goal") or eq(cmd, "goal") or eq(cmd, "autonomous") or eq(cmd, "schedule") or eq(cmd, "loop") or eq(cmd, "heartbeat")) return tasks.run(ctx, args);
    if (eq(cmd, "diff") or eq(cmd, "review") or eq(cmd, "prompt") or eq(cmd, "skills") or eq(cmd, "model")) return inspect.run(ctx, args);
    return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Unknown command: {s}. See pylon-agent --help.", .{cmd}));
}

fn options(ctx: *core.Context, args: []const []const u8, allowed: arg_parser.Options) !arg_parser.Parsed {
    return arg_parser.parse(ctx.allocator, args, allowed) catch |err| switch (err) {
        error.UnknownOption => ctx.fail("Unknown option"),
        error.MissingOptionValue => ctx.fail("Option requires an argument"),
        else => err,
    };
}

pub fn json(ctx: *core.Context, value: anytype) !void {
    try ctx.print("{s}\n", .{try core.stringify(ctx.allocator, value)});
}

fn request(conn: *core.Connection, command: wire.CommandPayload, reply: wire.Event) !std.json.Value {
    try conn.sendCommand(command);
    return conn.waitEvent(@tagName(reply));
}

fn setArchived(ctx: *core.Context, cmd: []const u8, args: []const []const u8) !u8 {
    const opts = try options(ctx, args, .{ .json = true });
    if (opts.positionals.len != 1) return ctx.fail("Usage: session archive|unarchive ID [--json]");
    var conn = try ctx.connect();
    defer conn.deinit();
    const id = opts.positionals[0];
    const reply = try request(&conn, if (eq(cmd, "archive")) .{ .@"session.archive" = .{ .session_id = id } } else .{ .@"session.unarchive" = .{ .session_id = id } }, .@"session.archive_changed");
    if (opts.json) try json(ctx, field(reply, "payload")) else try ctx.print("{s}\n", .{opts.positionals[0]});
    return 0;
}

fn session(ctx: *core.Context, cmd: []const u8, args: []const []const u8) !u8 {
    const listing = eq(cmd, "list");
    const resuming = eq(cmd, "resume") or eq(cmd, "attach");
    const opts = try options(ctx, args, .{ .json = !resuming, .all = listing });
    if (opts.positionals.len > @as(usize, if (listing) 0 else 1)) return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Unexpected arguments to {s}", .{cmd}));
    var conn = try ctx.connect();
    defer conn.deinit();
    if (listing) {
        const result = try request(&conn, .{ .@"session.list" = .{ .scope = if (opts.all) "all" else "workspace", .archived = opts.archived } }, .@"session.list_result");
        const payload = field(result, "payload");
        const sessions = field(payload, "sessions");
        if (opts.json) try json(ctx, sessions) else if (sessions == .array) {
            for (sessions.array.items) |row| {
                const s = try sessionSummary(ctx.allocator, row);
                try ctx.print("{s}\t{s}\t{d}\t{s}\n", .{ s.id, s.title, s.turn_count orelse 0, s.workspace orelse "" });
            }
        }
        return 0;
    }
    const id = if (opts.positionals.len > 0) opts.positionals[0] else "latest";
    const payload = field(try conn.snapshot(id, false), "payload");
    if (opts.json) {
        try json(ctx, payload);
        return 0;
    }
    const snap = (try wire.decodeEvent(ctx.allocator, .@"session.snapshot", payload)).@"session.snapshot";
    if (resuming) {
        ctx.session_id = snap.session_id;
        ctx.open_tui = true;
    } else {
        try ctx.print("Session  {s} ({s})\nWorkspace  {s}\nState  {s}\nMode  {s}\nModel  {s}\n", .{
            snap.session_id, snap.title, snap.workspace, if (snap.busy) "running" else "idle", snap.mode, snap.model,
        });
    }
    return 0;
}

const archive_usage = "Usage: session export ID [PATH] | import PATH | fork ID [TITLE] [--turn N] | rename ID TITLE";

fn archive(ctx: *core.Context, cmd: []const u8, args: []const []const u8, open_fork: bool) !u8 {
    const opts = try options(ctx, args, .{ .json = true, .turn = eq(cmd, "fork") });
    if (opts.positionals.len == 0 or opts.positionals.len > 2 or (eq(cmd, "import") and opts.positionals.len > 1)) return ctx.fail(archive_usage);
    const source = opts.positionals[0];
    const destination: ?[]const u8 = if (opts.positionals.len > 1) opts.positionals[1] else null;
    if (source.len == 0) return ctx.fail(archive_usage);
    if (eq(cmd, "rename") and (destination == null or destination.?.len == 0)) return ctx.fail("Usage: session rename ID TITLE");
    const turn: ?i64 = if (opts.turn) |raw| arg_parser.positiveInteger(raw) catch return ctx.fail("--turn requires a positive turn ID") else null;
    var conn = try ctx.connect();
    defer conn.deinit();
    if (eq(cmd, "import")) {
        // Unlike selecting latest for resume, the daemon's implicit latest attach
        // creates the destination workspace's initial session if necessary.
        _ = try request(&conn, .{ .@"session.attach" = .{ .session_id = "latest" } }, .@"session.snapshot");
    } else _ = try conn.snapshot(source, false);
    const reply = if (eq(cmd, "export"))
        try request(&conn, .{ .@"session.export" = .{ .path = if (destination) |dest| try core.path(ctx, dest) else null } }, .@"session.exported")
    else if (eq(cmd, "rename"))
        try request(&conn, .{ .@"session.rename" = .{ .title = destination.? } }, .@"session.renamed")
    else if (eq(cmd, "import"))
        try request(&conn, .{ .@"session.import" = .{ .path = try core.path(ctx, source) } }, .@"session.snapshot")
    else
        try request(&conn, .{ .@"session.fork" = .{ .turn_id = turn, .title = destination } }, .@"session.snapshot");
    const payload = field(reply, "payload");
    if (open_fork) {
        ctx.session_id = text(payload, "session_id");
        ctx.open_tui = true;
    } else if (opts.json) {
        try json(ctx, payload);
    } else {
        try ctx.print("{s}\n", .{text(payload, if (eq(cmd, "export")) "path" else if (eq(cmd, "rename")) "title" else "session_id")});
    }
    return 0;
}

fn control(ctx: *core.Context, cmd: []const u8, args: []const []const u8) !u8 {
    const send = eq(cmd, "send");
    const opts = try options(ctx, args, .{ .json = true, .delivery = send });
    if (opts.positionals.len == 0 or opts.positionals[0].len == 0) return ctx.fail(if (send) "Usage: pylon-agent send SESSION MESSAGE" else "Usage: pylon-agent stop SESSION");
    if (!send and opts.positionals.len > 1) return ctx.fail("Usage: pylon-agent stop SESSION");
    var message: []const u8 = "";
    if (send) {
        if (opts.steer and opts.follow_up) return ctx.fail("Select one delivery mode");
        if (opts.message != null and opts.positionals.len > 1) return ctx.fail("Provide one message");
        message = opts.message orelse try std.mem.join(ctx.allocator, " ", opts.positionals[1..]);
        if (@import("../../core/text.zig").trim(message).len == 0) return ctx.fail("Provide a message to send");
    }
    var conn = try ctx.connect();
    defer conn.deinit();
    const id = text(field(try conn.snapshot(opts.positionals[0], false), "payload"), "session_id");
    const reply = if (send)
        try request(&conn, if (opts.follow_up) .{ .@"prompt.queue" = .{ .text = message } } else .{ .@"prompt.steer" = .{ .text = message } }, .@"prompt.received")
    else
        try request(&conn, .{ .@"prompt.stop" = .{} }, .@"prompt.stopped");
    const payload = field(reply, "payload");
    if (opts.json) {
        var result: std.json.Value = .{ .object = .empty };
        try result.object.put(ctx.allocator, "session_id", .{ .string = id });
        if (payload == .object) {
            var entries = payload.object.iterator();
            while (entries.next()) |entry| try result.object.put(ctx.allocator, entry.key_ptr.*, entry.value_ptr.*);
        }
        try json(ctx, result);
    } else if (send) {
        const received = (try wire.decodeEvent(ctx.allocator, .@"prompt.received", payload)).@"prompt.received";
        try ctx.print("{s}: {s}\n", .{ id, received.delivery });
    } else {
        const stopped = (try wire.decodeEvent(ctx.allocator, .@"prompt.stopped", payload)).@"prompt.stopped";
        try ctx.print("{s}: {s}; discarded {d} pending\n", .{ id, if (stopped.was_busy) "stop requested" else "idle", stopped.discarded });
    }
    return 0;
}

test {
    _ = arg_parser;
    _ = tasks;
    _ = inspect;
}
