//! Native Pylon CLI. Runtime code is Zig; npm is only a distribution wrapper.
const std = @import("std");
const core = @import("../shared/client.zig");
const host = @import("host.zig");
const embedded = @import("embedded.zig");
const streaming = @import("streaming.zig");
const autonomous = @import("autonomous.zig");
const eq = core.eq;

const Management = @import("../../core/protocol/management.zig").Service;
const Inspection = @import("../../core/protocol/hook_inspection.zig").Service;

pub fn run(init: std.process.Init, management: Management, inspection: Inspection, comptime session_file: type) void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env = init.environ_map.clone(a) catch {
        std.process.exit(1);
    };
    var ctx = core.Context{
        .allocator = a,
        .io = init.io,
        .env = &env,
        .paths = core.Paths.init(a, init.io, &env) catch |err| {
            report(init.io, err);
            std.process.exit(1);
        },
    };
    const code = start(&ctx, init.minimal.args, management, inspection, session_file) catch |err| blk: {
        if (err != error.CommandFailed) report(init.io, err);
        break :blk @as(u8, 1);
    };
    if (code != 0) std.process.exit(code);
}
fn report(io: std.Io, err: anyerror) void {
    var buf: [256]u8 = undefined;
    const message = std.fmt.bufPrint(&buf, "pylon: {s}\n", .{@errorName(err)}) catch return;
    std.Io.File.stderr().writeStreamingAll(io, message) catch {};
}
fn start(ctx: *core.Context, process_args: std.process.Args, management: Management, inspection: Inspection, comptime session_file: type) !u8 {
    // Children may run in --cwd, a worktree, or an ACP session's workspace.
    try ctx.env.put("PYLON_HOME", ctx.paths.home);
    ctx.version = embedded.version;
    ctx.changelog = embedded.history;
    const bin_dir = try std.process.executableDirPathAlloc(ctx.io, ctx.allocator);
    ctx.tui_binary = try std.fs.path.join(ctx.allocator, &.{ bin_dir, "pylon-tui" });
    var argv: std.ArrayList([]const u8) = .empty;
    var iter = process_args.iterate();
    _ = iter.next();
    while (iter.next()) |arg| try argv.append(ctx.allocator, arg);
    const launch = @import("launch.zig");
    var args: []const []const u8 = argv.items;
    while (args.len > 0) {
        const flag = args[0];
        const launch_count = try launch.consume(ctx, args);
        if (launch_count != 0) {
            args = args[launch_count..];
            continue;
        }
        if (autonomous.isOption(flag)) {
            const used = autonomous.consume(ctx.allocator, &ctx.autonomous, args) catch return ctx.fail(autonomous.usage);
            args = args[used..];
            continue;
        }
        if (eq(flag, "--subagent-effort")) {
            if (args.len < 2) return ctx.fail(streaming.effort_usage);
            ctx.subagent_effort = std.meta.stringToEnum(core.SubagentEffort, args[1]) orelse return ctx.fail(streaming.effort_usage);
            args = args[2..];
            continue;
        }
        if (eq(flag, "--search")) {
            try ctx.env.put("PYLON_WEB_SEARCH", "1");
            args = args[1..];
            continue;
        }
        if (!eq(flag, "--cwd") and !eq(flag, "--worktree") and !eq(flag, "--daemon-socket")) break;
        if (args.len < 2 or std.mem.startsWith(u8, args[1], "-")) return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Missing argument to {s}", .{flag}));
        if (eq(flag, "--daemon-socket")) {
            ctx.paths.socket = try core.path(ctx, args[1]);
            try ctx.env.put("PYLON_SOCK", ctx.paths.socket);
        } else {
            const dir = if (eq(flag, "--cwd")) try core.path(ctx, args[1]) else blk: {
                var diagnostic: []const u8 = "";
                break :blk @import("../../core/worktree.zig").open(&.{ .allocator = ctx.allocator, .io = ctx.io, .env = ctx.env, .workspace = ctx.paths.workspace, .home = ctx.paths.home, .diagnostic = &diagnostic }, args[1]) catch |err| {
                    if (err == error.WorktreeFailed) return ctx.fail(diagnostic);
                    return err;
                };
            };
            std.process.setCurrentPath(ctx.io, dir) catch |err|
                return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Could not switch workspace to {s}: {s}", .{ dir, @errorName(err) }));
            ctx.paths.workspace = try std.process.currentPathAlloc(ctx.io, ctx.allocator);
            ctx.workspace_override = true;
        }
        args = args[2..];
    }
    if (args.len > 0 and (eq(args[0], "help") or eq(args[0], "--help") or eq(args[0], "-h")))
        return @import("help.zig").show(ctx, args[1..]);
    const a2a_mode = args.len >= 2 and eq(args[0], "--mode") and eq(args[1], "a2a");
    const rpc_mode = args.len >= 2 and eq(args[0], "--mode") and eq(args[1], "rpc");
    const prime_print = args.len >= 3 and eq(args[0], "--mode") and (eq(args[1], "json") or eq(args[1], "text")) and eq(args[2], "--prime");
    if (!a2a_mode and !prime_print and args.len >= 2 and eq(args[0], "--mode")) {
        var rewritten: std.ArrayList([]const u8) = .empty;
        const mode = args[1];
        if (eq(mode, "text") or eq(mode, "json")) {
            try rewritten.append(ctx.allocator, "exec");
            if (eq(mode, "json")) try rewritten.append(ctx.allocator, "--jsonl");
        } else if (eq(mode, "rpc") or eq(mode, "acp")) {
            try rewritten.append(ctx.allocator, mode);
        } else if (eq(mode, "daemon")) {
            try rewritten.append(ctx.allocator, "--foreground-daemon");
        } else return ctx.fail("--mode must be text, json, rpc, acp, a2a or daemon");
        try rewritten.appendSlice(ctx.allocator, args[2..]);
        args = rewritten.items;
    }
    args = try launch.prepare(ctx, args);
    if (args.len == 1 and (eq(args[0], "--version") or eq(args[0], "-v"))) {
        try ctx.print("pylon {s}\n", .{ctx.version});
        return 0;
    }
    if (args.len == 1 and (eq(args[0], "--help") or eq(args[0], "-h"))) {
        return @import("help.zig").show(ctx, &.{});
    }
    if (!a2a_mode and !prime_print and ctx.subagent_effort != null and args.len > 0 and !eq(args[0], "rpc") and !isHeadless(args[0]) and ctx.autonomous == null) return ctx.fail(streaming.effort_new_session);
    if (args.len > 0 and (eq(args[0], "telemetry") or eq(args[0], "traces")))
        return @import("telemetry.zig").run(ctx, if (eq(args[0], "telemetry")) .telemetry else .traces, args[1..]);
    if (args.len > 0 and eq(args[0], "memory")) return @import("memory.zig").run(ctx, args[1..]);
    if (args.len > 0 and (eq(args[0], "auth") or eq(args[0], "login") or eq(args[0], "logout")))
        return @import("provider_login.zig").run(ctx, args);
    if (try embedded.extract(ctx.allocator, ctx.io, ctx.paths.home)) |runtime| {
        if (ctx.env.get("PYLON_DAEMON_BIN") == null) ctx.paths.binary = runtime.daemon;
        if (ctx.env.get("PYLON_PYTHON_SCRIPT") == null) ctx.paths.python = runtime.python;
        ctx.tui_binary = runtime.tui;
    }
    if (args.len > 0 and eq(args[0], "--foreground-daemon")) {
        if (args.len != 1) return ctx.fail("Use global options before --mode daemon");
        return std.process.replace(ctx.io, .{ .argv = &.{ ctx.paths.binary, "--socket", ctx.paths.socket, "--home", ctx.paths.home, "--workspace", ctx.paths.workspace, "--python-script", ctx.paths.python }, .environ_map = ctx.env });
    }
    if (args.len > 0 and eq(args[0], "--")) {
        if (args.len > 1) try ctx.env.put("PYLON_INITIAL_MESSAGE", try std.mem.join(ctx.allocator, " ", args[1..]));
        return launchTui(ctx);
    }
    if (ctx.autonomous != null and args.len > 0 and eq(args[0], "--goal"))
        return ctx.fail("Use --goal for a durable goal or --autonomous for a prompt.");
    if (a2a_mode) return @import("../a2a/a2a.zig").run(ctx, args[2..]);
    if (rpc_mode) return @import("rpc.zig").mode(ctx, args);
    if (prime_print) return @import("rpc.zig").printMode(ctx, args[2..], eq(args[1], "json"));
    if (args.len == 0) return launchTui(ctx);
    if (eq(args[0], "incident") or eq(args[0], "shutdown") or
        (eq(args[0], "status") and (args.len == 1 or (std.mem.startsWith(u8, args[1], "-") and
            !(eq(args[1], "--json") and args.len > 2 and !std.mem.startsWith(u8, args[2], "-")))))) return host.run(ctx, args);
    if (eq(args[0], "update") or eq(args[0], "daemon") or eq(args[0], "doctor")) return host.run(ctx, args);
    if (eq(args[0], "-r") or eq(args[0], "--resume") or eq(args[0], "--fork") or eq(args[0], "-c") or eq(args[0], "--continue")) {
        const fork = eq(args[0], "--fork");
        const by_id = (fork or eq(args[0], "-r") or eq(args[0], "--resume")) and args.len > 1 and !std.mem.startsWith(u8, args[1], "-");
        if (fork and !by_id) return ctx.fail("--fork requires a session file or ID");
        const id = if (by_id) args[1] else "latest";
        const rest = args[if (by_id) @as(usize, 2) else 1..];
        if (rest.len > 0 and isHeadless(rest[0])) {
            var rewritten: std.ArrayList([]const u8) = .empty;
            try rewritten.appendSlice(ctx.allocator, &.{ "exec", if (fork) "--fork" else "--session", id });
            try rewritten.appendSlice(ctx.allocator, rest[1..]);
            return streaming.run(ctx, rewritten.items);
        }
    }
    if (isHeadless(args[0]) or eq(args[0], "factory")) return streaming.run(ctx, args);
    if (eq(args[0], "config")) return @import("resource_config.zig").run(ctx, args[1..]);
    if (eq(args[0], "mcp") or eq(args[0], "package") or eq(args[0], "plugin") or eq(args[0], "plugins") or eq(args[0], "hooks")) return @import("manage.zig").run(ctx, management, inspection, args);
    if (eq(args[0], "trace")) return @import("../trace/trace.zig").run(ctx, args);
    if (eq(args[0], "rpc")) return @import("rpc.zig").run(ctx, args);
    if (eq(args[0], "acp")) {
        if (ctx.no_session) return ctx.fail("--no-session is not supported with ACP.");
        return @import("../acp/acp.zig").run(ctx, args);
    }
    const commands = [_][]const u8{ "session", "sessions", "archive", "unarchive", "list", "agents", "status", "resume", "attach", "-r", "--resume", "-c", "--continue", "--fork", "--goal", "send", "stop", "rename", "goal", "autonomous", "loop", "schedule", "heartbeat", "prompt", "skills", "model", "diff", "review" };
    for (commands) |cmd| if (eq(args[0], cmd)) {
        const code = try @import("commands.zig").run(ctx, args, session_file);
        if (ctx.open_tui and code == 0) return launchTui(ctx);
        return code;
    };
    // A real command must never become an implicit model message.
    if (ctx.autonomous != null) {
        const message = autonomous.initialMessage(ctx.allocator, &ctx.autonomous, args) catch return ctx.fail(autonomous.usage);
        try ctx.env.put("PYLON_INITIAL_MESSAGE", message);
        return launchTui(ctx);
    }
    return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Unknown command: {s}. See pylon-agent --help.", .{args[0]}));
}
fn launchTui(ctx: *core.Context) !u8 {
    std.Io.Dir.cwd().access(ctx.io, ctx.tui_binary, .{}) catch return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Missing {s}. Build it with bun run build:zig.", .{ctx.tui_binary}));
    try ctx.env.put("PYLON_DAEMON_BIN", ctx.paths.binary);
    try ctx.env.put("PYLON_PYTHON_SCRIPT", ctx.paths.python);
    // Development history belongs to this checkout, never to the user's cwd.
    if (embedded.build_id.len == 0) {
        const checkout = try std.fs.path.resolve(ctx.allocator, &.{ std.fs.path.dirname(ctx.tui_binary).?, "../../.." });
        if (@import("../../core/process.zig").run(ctx.allocator, ctx.io, .{
            .argv = &.{ "git", "log", "-20", "--format=%h  %s" },
            .cwd = checkout,
            .timeout_ms = 3_000,
            .token = null,
            .environ_map = ctx.env,
        })) |result| {
            if (!result.timed_out and result.exit_code == 0) ctx.changelog = std.mem.trim(u8, result.stdout, " \r\n");
        } else |_| {}
    }
    try ctx.env.put("PYLON_CLI_PATH", try std.process.executablePathAlloc(ctx.io, ctx.allocator));
    if (ctx.launch_options) |opts| try ctx.env.put("PYLON_LAUNCH_OPTIONS", try core.stringify(ctx.allocator, opts));
    try ctx.env.put("PYLON_VERSION", ctx.version);
    try ctx.env.put("PYLON_CHANGELOG", if (ctx.changelog.len == 0)
        "This build has no recorded commit history."
    else
        try std.fmt.allocPrint(ctx.allocator, "Pylon {s} · recent commits\n{s}", .{ ctx.version, ctx.changelog }));
    try ctx.env.put("PYLON_SOCK", ctx.paths.socket);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(ctx.allocator, ctx.tui_binary);
    if (ctx.browse_sessions) try argv.append(ctx.allocator, "--browse-sessions");
    if (ctx.session_id) |id| try argv.appendSlice(ctx.allocator, &.{ "--session", id });
    if (ctx.subagent_effort) |level| try argv.appendSlice(ctx.allocator, &.{ "--subagent-effort", @tagName(level) });
    if (ctx.autonomous) |options| {
        try argv.appendSlice(ctx.allocator, &.{ "--autonomous-config", try core.stringify(ctx.allocator, options) });
    }
    if (ctx.no_session) {
        if (ctx.session_id != null or ctx.browse_sessions) return ctx.fail("--no-session starts a fresh chat");
        return @import("launch.zig").privateTerminal(ctx, argv.items);
    }
    return std.process.replace(ctx.io, .{ .argv = argv.items, .cwd = .{ .path = ctx.paths.workspace }, .environ_map = ctx.env });
}
fn isHeadless(arg: []const u8) bool {
    return eq(arg, "exec") or eq(arg, "print") or eq(arg, "-p") or eq(arg, "--print");
}
test {
    _ = core;
    _ = host;
    _ = embedded;
    _ = @import("commands.zig");
    _ = @import("manage.zig");
    _ = streaming;
    _ = @import("rpc.zig");
    _ = @import("../rpc/image_dimensions.zig");
    _ = @import("../acp/acp.zig");
    _ = @import("../a2a/a2a.zig");
    _ = @import("provider_login.zig");
    _ = @import("../trace/trace.zig");
}
