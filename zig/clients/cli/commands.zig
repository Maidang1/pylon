//! Session lifecycle, control and dispatch for the native command-line client.
const std = @import("std");
const core = @import("../shared/client.zig");
const sessionSummary = @import("../shared/session_row.zig").sessionSummary;
const wire = @import("../../core/protocol/wire.zig");
const arg_parser = @import("commands_args.zig");
const files = @import("session_files.zig");
const tasks = @import("tasks.zig");
const inspect = @import("inspect.zig");
const eq = core.eq;
const field = core.field;
const text = core.text;

pub fn run(ctx: *core.Context, args: []const []const u8, comptime session_file: type) !u8 {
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
        if (eq(sub, "board")) return board(ctx, rest);
        if (eq(sub, "export") or eq(sub, "import") or eq(sub, "fork") or eq(sub, "rename")) return archive(ctx, sub, rest, false, session_file);
        if (eq(sub, "list") and eq(cmd, "session")) return session(ctx, "catalog", rest);
        if (eq(sub, "list") or eq(sub, "status") or eq(sub, "resume") or eq(sub, "attach")) return session(ctx, sub, rest);
        return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Unknown session command: {s}", .{sub}));
    }
    if (eq(cmd, "archive") or eq(cmd, "unarchive")) return setArchived(ctx, cmd, args[1..]);
    if (eq(cmd, "agents") and args.len == 1 and try std.Io.File.stdin().isTty(ctx.io) and try std.Io.File.stdout().isTty(ctx.io)) {
        ctx.browse_sessions = true;
        ctx.open_tui = true;
        return 0;
    }
    if (eq(cmd, "list") or eq(cmd, "agents")) return session(ctx, "list", args[1..]);
    if (eq(cmd, "status") or eq(cmd, "resume") or eq(cmd, "attach")) return session(ctx, cmd, args[1..]);
    if (eq(cmd, "send") or eq(cmd, "stop")) return control(ctx, cmd, args[1..]);
    if (eq(cmd, "rename")) return archive(ctx, cmd, args[1..], false, session_file);
    if (eq(cmd, "--fork")) return archive(ctx, "fork", args[1..], true, session_file);
    if (eq(cmd, "-r") or eq(cmd, "--resume") or eq(cmd, "-c") or eq(cmd, "--continue")) {
        if (args.len == 1 and (eq(cmd, "-r") or eq(cmd, "--resume"))) {
            ctx.browse_sessions = true;
            ctx.open_tui = true;
            return 0;
        }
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

fn board(ctx: *core.Context, args: []const []const u8) !u8 {
    const opts = try options(ctx, args, .{ .json = true });
    if (opts.positionals.len > 2) return ctx.fail("Usage: session board [ID [TOPIC]] [--json]");
    var conn = try ctx.connect();
    defer conn.deinit();
    _ = try conn.snapshot(if (opts.positionals.len == 0) "latest" else opts.positionals[0], false);
    const topic = if (opts.positionals.len == 2) opts.positionals[1] else null;
    const result = try request(&conn, .{ .@"rlm.board" = .{ .topic = topic } }, .@"rlm.board_result");
    const payload = field(result, "payload");
    if (opts.json) {
        try json(ctx, payload);
    } else {
        const summary = try @import("../shared/board.zig").format(ctx.allocator, payload);
        try ctx.print("{s}\n", .{summary});
    }
    return 0;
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
    const listing = eq(cmd, "list") or eq(cmd, "catalog");
    const resuming = eq(cmd, "resume") or eq(cmd, "attach");
    const opts = try options(ctx, args, .{ .json = !resuming, .all = listing });
    if (opts.positionals.len > @as(usize, if (listing) 0 else 1)) return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Unexpected arguments to {s}", .{cmd}));
    const selector = if (opts.positionals.len > 0) opts.positionals[0] else "latest";
    const path = if (resuming and files.isPath(selector)) try files.sourcePath(ctx, selector, true) else null;
    var conn = try ctx.connect();
    defer conn.deinit();
    if (listing) {
        const active_only = eq(cmd, "list") and !opts.all and !opts.archived;
        const result = try request(&conn, .{ .@"session.list" = .{
            .scope = if (opts.all) "all" else "workspace",
            .view = if (active_only) "active" else "catalog",
            .archived = opts.archived,
        } }, .@"session.list_result");
        const payload = field(result, "payload");
        const sessions = field(payload, "sessions");
        if (opts.json) try json(ctx, sessions) else if (sessions == .array) {
            if (sessions.array.items.len == 0) try ctx.print("{s}\n", .{if (active_only) "No active agents." else "No agents."});
            for (sessions.array.items) |row| {
                const s = try sessionSummary(ctx.allocator, row);
                try ctx.print("{s}\t{s}\t{s}\t{d}\t{s}\n", .{ s.id, text(row, "status"), s.title, s.turn_count orelse 0, s.workspace orelse "" });
            }
        }
        return 0;
    }
    const id = if (path) |file| text(field(try files.importFile(&conn, file, true, null), "payload"), "session_id") else selector;
    const payload = field(try conn.snapshot(id, false), "payload");
    if (opts.json) {
        try json(ctx, payload);
        return 0;
    }
    const snap = (try wire.decodeEvent(ctx.allocator, .@"session.snapshot", payload)).@"session.snapshot";
    if (resuming) {
        ctx.session_id = snap.session_id;
        if (!ctx.workspace_override and snap.workspace.len > 0) ctx.paths.workspace = snap.workspace;
        ctx.open_tui = true;
    } else {
        try ctx.print("Session  {s} ({s})\nWorkspace  {s}\nState  {s}\nMode  {s}\nModel  {s}\n", .{
            snap.session_id, snap.title, snap.workspace, if (snap.busy) "running" else "idle", snap.mode, snap.model,
        });
    }
    return 0;
}

const archive_usage = "Usage: session export FILE|ID [PATH] | import PATH [--list-branches | --branch ID | --all-branches] | fork FILE|ID [TITLE] [--turn N] | rename ID TITLE";

fn archive(ctx: *core.Context, cmd: []const u8, args: []const []const u8, open_fork: bool, comptime session_file: type) !u8 {
    const opts = try options(ctx, args, .{ .json = true, .turn = eq(cmd, "fork"), .branches = eq(cmd, "import") });
    if (opts.positionals.len == 0 or (opts.positionals.len > 2 and !eq(cmd, "rename")) or (eq(cmd, "import") and opts.positionals.len > 1)) return ctx.fail(archive_usage);
    const source = opts.positionals[0];
    const destination: ?[]const u8 = if (opts.positionals.len > 1) try std.mem.join(ctx.allocator, " ", opts.positionals[1..]) else null;
    if (source.len == 0) return ctx.fail(archive_usage);
    if (eq(cmd, "rename") and (destination == null or destination.?.len == 0)) return ctx.fail("Usage: session rename ID TITLE");
    const turn: ?i64 = if (opts.turn) |raw| arg_parser.positiveInteger(raw) catch return ctx.fail("--turn requires a positive turn ID") else null;
    if (eq(cmd, "export") and files.isPath(source)) {
        const input = try files.absolute(ctx, source);
        const dest = destination orelse try ctx.allocator.print("pylon-session-{s}.html", .{std.fs.path.stem(source)});
        const output = try files.absolute(ctx, dest);
        session_file.exportFile(ctx.allocator, ctx.io, input, output) catch |err|
            return ctx.fail(try ctx.allocator.print("Could not export {s} to {s}: {s}", .{ input, output, @errorName(err) }));
        if (opts.json) try json(ctx, .{ .path = output }) else try ctx.print("{s}\n", .{output});
        return 0;
    }
    if ((opts.list_branches and opts.branch != null) or (opts.all_branches and (opts.list_branches or opts.branch != null)))
        return ctx.fail("Use --list-branches, --branch ID or --all-branches separately");
    if (opts.list_branches) {
        const path = try files.absolute(ctx, source);
        const branches = session_file.listBranches(ctx.allocator, ctx.io, path) catch |err|
            return ctx.fail(try ctx.allocator.print("Could not list branches in {s}: {s}", .{ path, @errorName(err) }));
        if (opts.json) {
            try json(ctx, .{ .branches = branches });
        } else {
            if (branches.len == 0) try ctx.print("No branches\n", .{});
            for (branches) |branch| {
                try ctx.print("{s} {s}  {f}", .{ if (branch.active) "*" else " ", branch.id, std.json.fmt(branch.preview, .{}) });
                for (branch.labels) |label| try ctx.print("  [{s} {f}]", .{ label.target_id, std.json.fmt(label.label, .{}) });
                try ctx.print("\n", .{});
            }
        }
        return 0;
    }
    const from_file = eq(cmd, "import") or (eq(cmd, "fork") and files.isPath(source));
    if (from_file and turn != null) return ctx.fail("--turn requires a Pylon session ID");
    var conn = try ctx.connect();
    defer conn.deinit();
    if (!from_file and !open_fork) _ = try conn.snapshot(source, false);
    const reply = if (from_file)
        try request(&conn, .{ .@"session.import" = .{ .path = try files.absolute(ctx, source), .title = destination, .branch_id = opts.branch, .all_branches = opts.all_branches } }, .@"session.snapshot")
    else if (open_fork)
        try files.forkIntoWorkspace(&conn, source, destination, turn)
    else if (eq(cmd, "export"))
        try request(&conn, .{ .@"session.export" = .{ .path = if (destination) |dest| try core.path(ctx, dest) else null } }, .@"session.exported")
    else if (eq(cmd, "rename"))
        try request(&conn, .{ .@"session.rename" = .{ .title = destination.? } }, .@"session.renamed")
    else
        try request(&conn, .{ .@"session.fork" = .{ .turn_id = turn, .title = destination } }, .@"session.snapshot");
    const payload = field(reply, "payload");
    if (open_fork) {
        ctx.session_id = text(payload, "session_id");
        _ = try conn.snapshot(ctx.session_id, false);
        ctx.open_tui = true;
    } else if (opts.json and eq(cmd, "rename")) {
        try json(ctx, .{ .session_id = text(reply, "session_id"), .title = text(payload, "title") });
    } else if (opts.json) {
        try json(ctx, payload);
    } else {
        try ctx.print("{s}\n", .{text(payload, if (eq(cmd, "export")) "path" else if (eq(cmd, "rename")) "title" else "session_id")});
    }
    return 0;
}

test {
    _ = files;
}

fn control(ctx: *core.Context, cmd: []const u8, args: []const []const u8) !u8 {
    const send = eq(cmd, "send");
    const opts = try options(ctx, args, .{ .json = true, .delivery = send });
    if (opts.positionals.len == 0 or opts.positionals[0].len == 0) return ctx.fail(if (send) "Usage: pylon-agent send [--from AGENT] SESSION MESSAGE" else "Usage: pylon-agent stop SESSION");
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
    if (opts.from) |sender| {
        const sent = try request(&conn, .{ .@"rlm.send" = .{
            .from = sender,
            .target = opts.positionals[0],
            .message = message,
            .delivery_mode = if (opts.follow_up) .follow_up else .steer,
        } }, .@"rlm.sent");
        const payload = field(sent, "payload");
        const receipt = (try wire.decodeEvent(ctx.allocator, .@"rlm.sent", payload)).@"rlm.sent";
        if (opts.json) {
            try json(ctx, payload);
        } else {
            try ctx.print("{s}: {s} ({s})\n", .{ receipt.session_id, receipt.delivery_status, receipt.delivery_mode });
        }
        if (receipt.wake_error) |reason| return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Message saved, wake failed: {s}", .{reason}));
        return 0;
    }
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
