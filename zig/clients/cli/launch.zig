//! Per-invocation flags. Session overrides go over the local socket even when
//! the daemon was started by another client. They never edit the user's config.
const std = @import("std");
const core = @import("../shared/client.zig");
const Launch = @import("../../core/protocol/launch.zig").Options;
const S = []const u8;
const eq = core.eq;
const Ctx = core.Context;

fn append(a: std.mem.Allocator, values: *[]const S, value: S) !void {
    const all = try a.alloc(S, values.len + 1);
    @memcpy(all[0..values.len], values.*);
    all[values.len] = value;
    values.* = all;
}

fn known(key: S) bool {
    inline for (.{ "--provider", "--model", "--api-key", "--thinking", "--skill", "--prompt-template", "--system-prompt", "--append-system-prompt", "--theme", "--session-dir" }) |flag| {
        if (eq(key, flag)) return true;
    }
    return false;
}

fn flagOnly(key: S) bool {
    inline for (.{ "--offline", "--verbose", "--no-themes", "--no-skills", "-ns", "--no-prompt-templates", "-np", "--no-context-files", "-nc", "--no-session" }) |flag| {
        if (eq(key, flag)) return true;
    }
    return false;
}

pub fn consume(ctx: *Ctx, args: []const S) !usize {
    const key = args[0];
    if (eq(key, "--verbose")) {
        ctx.verbose = true;
        return 1;
    }
    if (eq(key, "--no-session")) {
        ctx.no_session = true;
        return 1;
    }
    if (eq(key, "--no-themes")) {
        try ctx.env.put("PYLON_NO_THEMES", "1");
        return 1;
    }
    const has_value = known(key);
    if (!has_value and !flagOnly(key)) return 0;
    if (has_value and (args.len < 2 or args[1].len == 0 or std.mem.startsWith(u8, args[1], "--"))) return ctx.fail(try ctx.allocator.print("Missing argument to {s}", .{key}));
    const value = if (has_value) args[1] else "";
    if (eq(key, "--session-dir")) {
        ctx.session_dir = value;
        return 2;
    }
    if (eq(key, "--theme")) {
        // Keep each explicit file available in the picker. The last option selects the active palette.
        const env = ctx.env;
        var requested: []const S = if (env.get("PYLON_THEME_OPTIONS")) |json|
            try std.json.parseFromSliceLeaky([]const S, ctx.allocator, json, .{ .allocate = .alloc_always })
        else
            &.{};
        try append(ctx.allocator, &requested, value);
        try env.put("PYLON_THEME_OPTIONS", try core.stringify(ctx.allocator, requested));
        try env.put("PYLON_THEME", value);
        return 2;
    }
    var opts = ctx.launch_options orelse Launch{};
    const resources = &opts.resources;
    if (eq(key, "--provider")) {
        opts.provider = if (@import("../../core/provider_auth.zig").Protocol.alias(value)) |p| @tagName(p) else blk: {
            const store = @import("../../core/provider_auth.zig").Store{ .a = ctx.allocator, .io = ctx.io, .home = ctx.paths.home };
            if (!(try store.state()).credentials.map.contains(value)) return ctx.fail("--provider requires responses, anthropic, chat_completions, google, bedrock or a stored provider ID (see auth list)");
            break :blk value;
        };
    } else if (eq(key, "--model")) {
        opts.model = value;
    } else if (eq(key, "--api-key")) {
        opts.api_key = value;
    } else if (eq(key, "--thinking")) {
        opts.thinking = @import("../../core/protocol/launch.zig").thinkingLevel(value) orelse return ctx.fail("Unsupported --thinking level");
    } else if (eq(key, "--skill")) {
        try append(ctx.allocator, &resources.skills, value);
    } else if (eq(key, "--prompt-template")) {
        try append(ctx.allocator, &resources.templates, value);
    } else if (eq(key, "--system-prompt")) {
        resources.system_prompt = value;
    } else if (eq(key, "--append-system-prompt")) {
        try append(ctx.allocator, &resources.append, value);
    } else if (eq(key, "--offline")) {
        opts.offline = true;
        try ctx.env.put("PYLON_OFFLINE", "1");
    } else if (eq(key, "-ns") or eq(key, "--no-skills")) {
        resources.no_skills = true;
    } else if (eq(key, "-np") or eq(key, "--no-prompt-templates")) {
        resources.no_templates = true;
    } else resources.no_context = true;
    ctx.launch_options = opts;
    return if (has_value) 2 else 1;
}

fn resolvePaths(ctx: *Ctx, paths: []const S) ![]const S {
    if (paths.len == 0) return &.{};
    const result = try ctx.allocator.alloc(S, paths.len);
    for (paths, 0..) |raw, i| {
        result[i] = try core.path(ctx, raw);
        std.Io.Dir.cwd().access(ctx.io, result[i], .{}) catch |err| return ctx.fail(try ctx.allocator.print("Cannot access {s} ({s})", .{ raw, @errorName(err) }));
    }
    return result;
}

/// Accept launch options immediately following the headless and inspection
/// commands, stopping at a prompt or the literal '--' boundary.
pub fn prepare(ctx: *Ctx, args: []const S) ![]const S {
    var result = args;
    if (args.len > 0 and (eq(args[0], "exec") or eq(args[0], "print") or eq(args[0], "-p") or eq(args[0], "--print") or eq(args[0], "prompt") or eq(args[0], "skills"))) {
        var out: std.ArrayList(S) = .empty;
        try out.append(ctx.allocator, args[0]);
        var i: usize = 1;
        while (i < args.len) {
            if (eq(args[i], "--") or !std.mem.startsWith(u8, args[i], "-")) break;
            if (eq(args[i], "--cwd")) {
                if (i + 1 >= args.len) return ctx.fail("Missing directory after --cwd");
                const path = try core.path(ctx, args[i + 1]);
                try std.process.setCurrentPath(ctx.io, path);
                ctx.paths.workspace = try std.process.currentPathAlloc(ctx.io, ctx.allocator);
                ctx.workspace_override = true;
                i += 2;
                continue;
            }
            const n = try consume(ctx, args[i..]);
            if (n > 0) {
                i += n;
                continue;
            }
            if (!eq(args[i], "--json") and !eq(args[i], "--jsonl") and !eq(args[i], "--search") and !eq(args[i], "--ephemeral")) break;
            try out.append(ctx.allocator, args[i]);
            i += 1;
        }
        try out.appendSlice(ctx.allocator, args[i..]);
        result = out.items;
    }
    if (ctx.launch_options) |*opts| {
        opts.resources.skills = try resolvePaths(ctx, opts.resources.skills);
        opts.resources.templates = try resolvePaths(ctx, opts.resources.templates);
    }
    if (ctx.session_dir) |raw| {
        if (ctx.no_session) return ctx.fail("--session-dir conflicts with --no-session");
        const dir = try core.path(ctx, raw);
        try ctx.env.put("PYLON_SESSION_DIR", dir);
        ctx.paths.socket = try std.fs.path.join(ctx.allocator, &.{ dir, "pylond.sock" });
        try ctx.env.put("PYLON_SOCK", ctx.paths.socket);
    }
    if (ctx.verbose) try ctx.err(try ctx.allocator.print("pylon {s} · workspace {s} · socket {s} · {s}\n", .{ ctx.version, ctx.paths.workspace, ctx.paths.socket, if (ctx.no_session) "temporary session" else "saved sessions" }));
    return result;
}

pub fn privateTerminal(ctx: *Ctx, argv: []const S) !u8 {
    const dir = try ctx.allocator.print("/tmp/pylon-{s}", .{try core.uuid(ctx)});
    try std.Io.Dir.cwd().createDir(ctx.io, dir, .fromMode(0o700));
    defer std.Io.Dir.cwd().deleteTree(ctx.io, dir) catch {};
    const sock = try ctx.allocator.print("{s}/d.sock", .{dir});
    try ctx.env.put("PYLON_SOCK", sock);
    try ctx.env.put("PYLON_PRIVATE_DAEMON", "1");
    var env = try ctx.env.clone(ctx.allocator);
    defer env.deinit();
    _ = env.swapRemove("PYLON_LAUNCH_OPTIONS");
    var daemon = try std.process.spawn(ctx.io, .{
        .argv = &.{ ctx.paths.binary, "--home", ctx.paths.home, "--workspace", ctx.paths.workspace, "--python-script", ctx.paths.python, "--temporary-state", dir, "--socket", sock },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .environ_map = &env,
        .pgid = 0,
    });
    defer {
        std.posix.kill(daemon.id.?, .TERM) catch {};
        _ = daemon.wait(ctx.io) catch {};
    }
    return @import("host.zig").inherit(ctx, argv);
}
