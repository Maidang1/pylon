const std = @import("std");
const llm = @import("../engine/llm/responses.zig");
const Runtime = @import("../engine/runtime.zig").Runtime;
const DaemonServer = @import("server.zig").DaemonServer;
const sandbox = @import("../engine/policy/sandbox/sandbox.zig");

comptime {
    _ = @import("server.zig");
    _ = @import("../engine/runtime.zig");
    _ = @import("../core/protocol/frames.zig");
    _ = @import("../core/tasks.zig");
    _ = @import("../core/sse.zig");
    _ = @import("../engine/llm/responses.zig");
    _ = @import("../engine/llm/models.zig");
    _ = @import("../engine/policy/policy.zig");
    _ = @import("../engine/policy/sandbox/sandbox.zig");
    _ = @import("../engine/session/store.zig");
    _ = @import("../engine/session/journal.zig");
    _ = @import("../engine/session/messages.zig");
    _ = @import("../engine/session/shadow_git.zig");
    _ = @import("../engine/extensibility/harness/harness.zig");
    _ = @import("../engine/extensibility/harness/skills.zig");
    _ = @import("../engine/extensibility/harness/agents.zig");
    _ = @import("../engine/extensibility/plugins/store.zig");
    _ = @import("../engine/extensibility/hooks/hooks.zig");
    _ = @import("../engine/mcp/jsonrpc.zig");
    _ = @import("../engine/mcp/stdio.zig");
    _ = @import("../engine/mcp/http.zig");
    _ = @import("../engine/mcp/client.zig");
    _ = @import("../engine/mcp/registry.zig");
    _ = @import("../core/diff.zig");
    _ = @import("../core/process.zig");
    _ = @import("../engine/kernel/tools.zig");
    _ = @import("../engine/agent/loop.zig");
    _ = @import("../engine/agent/compaction.zig");
    _ = @import("../engine/agent/reviewer.zig");
}

var signal_target: std.atomic.Value(?*DaemonServer) = .init(null);

extern "c" fn flock(fd: c_int, operation: c_int) c_int;
const LOCK_EX = 2;
const LOCK_NB = 4;

/// Holds `<home>/pylond.lock` for the life of the process: two daemons on one
/// home would append to the same session files and index.
fn lockHome(alloc: std.mem.Allocator, io: std.Io, home_dir: []const u8) !std.Io.File {
    try std.Io.Dir.cwd().createDirPath(io, home_dir);
    const path = try std.fmt.allocPrint(alloc, "{s}/pylond.lock", .{home_dir});
    defer alloc.free(path);
    var file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .permissions = .fromMode(0o600) });
    errdefer file.close(io);
    if (flock(file.handle, LOCK_EX | LOCK_NB) != 0) return error.HomeLocked;
    var pbuf: [32]u8 = undefined;
    if (std.fmt.bufPrint(&pbuf, "{d}\n", .{std.c.getpid()})) |pid_str| {
        file.setLength(io, 0) catch {};
        file.writePositionalAll(io, pid_str, 0) catch {};
    } else |_| {}
    return file;
}

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    if (signal_target.load(.acquire)) |srv| srv.requestStop();
}

fn installSignalHandlers() void {
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.TERM, &act, null);
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.HUP, &act, null);
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;

    const cwd = try std.process.currentPathAlloc(io, alloc);
    defer alloc.free(cwd);

    const env_home = init.environ_map.get("HOME") orelse "/tmp";
    const claude_home = try std.fmt.allocPrint(alloc, "{s}/.claude", .{env_home});
    defer alloc.free(claude_home);
    var home_dir: []const u8 = if (init.environ_map.get("PYLON_HOME")) |h|
        try alloc.dupe(u8, h)
    else
        try std.fmt.allocPrint(alloc, "{s}/.pylon", .{env_home});
    defer alloc.free(home_dir);
    var temporary_state: ?[]const u8 = null;
    defer if (temporary_state) |dir| alloc.free(dir);
    var socket_path: ?[]const u8 = null;
    defer if (socket_path) |p| alloc.free(p);
    var workspace: []const u8 = try alloc.dupe(u8, cwd);
    defer alloc.free(workspace);
    var python_script: ?[]const u8 = null;
    defer if (python_script) |p| alloc.free(p);

    // CLI flags: --socket, --home, --workspace, --python-script
    var args_it = init.minimal.args.iterate();
    _ = args_it.next();
    while (args_it.next()) |arg| {
        const value = args_it.next() orelse {
            std.log.err("{s} requires a value", .{arg});
            return error.InvalidArguments;
        };
        const dup = try alloc.dupe(u8, value);
        if (std.mem.eql(u8, arg, "--socket")) {
            if (socket_path) |p| alloc.free(p);
            socket_path = dup;
        } else if (std.mem.eql(u8, arg, "--temporary-state")) {
            if (temporary_state) |dir| alloc.free(dir);
            temporary_state = dup;
        } else if (std.mem.eql(u8, arg, "--home")) {
            alloc.free(home_dir);
            home_dir = dup;
        } else if (std.mem.eql(u8, arg, "--workspace")) {
            alloc.free(workspace);
            workspace = dup;
        } else if (std.mem.eql(u8, arg, "--python-script")) {
            if (python_script) |p| alloc.free(p);
            python_script = dup;
        } else {
            alloc.free(dup);
            std.log.err("unknown flag: {s}", .{arg});
            return error.InvalidArguments;
        }
    }
    if (socket_path == null) socket_path = try std.fmt.allocPrint(alloc, "{s}/pylond.sock", .{home_dir});
    if (python_script == null) python_script = try findPythonScript(alloc, io, cwd, workspace);

    const session_dir = if (temporary_state == null) init.environ_map.get("PYLON_SESSION_DIR") else null;
    var home_lock = lockHome(alloc, io, temporary_state orelse session_dir orelse home_dir) catch |err| {
        if (err == error.HomeLocked) std.log.err("another pylond is already using {s}", .{home_dir});
        return err;
    };
    defer home_lock.close(io);

    const rt = try alloc.create(Runtime);
    defer alloc.destroy(rt);
    const provider = llm.Provider.alias(init.environ_map.get("PYLON_PROVIDER") orelse "responses") orelse return error.InvalidProvider;
    try @import("../engine/composition.zig").init(rt, alloc, io, .{
        .home_dir = home_dir,
        .temporary_state = temporary_state,
        .session_dir = session_dir,
        .workspace = workspace,
        .python_script = python_script.?,
        .claude_home = claude_home,
        .environ_map = init.environ_map,
    }, llm.providerDefaults(provider, init.environ_map));
    // PYLON_SANDBOX=off runs as if no sandbox were installed.
    const sandbox_off = if (init.environ_map.get("PYLON_SANDBOX")) |v| std.mem.eql(u8, v, "off") else false;
    rt.sandbox = if (sandbox_off) .unavailable else sandbox.detect(alloc, io);
    std.log.info("sandbox: {s}", .{rt.sandbox.toString()});

    const srv = DaemonServer.init(alloc, rt, socket_path.?) catch |err| {
        rt.deinit();
        return err;
    };
    signal_target.store(srv, .release);
    installSignalHandlers();

    const served = srv.listenAndServe();
    // Orderly shutdown: stop accepting, drop clients, stop sessions and
    // kernels, join every worker thread, then free.
    signal_target.store(null, .release);
    srv.requestStop();
    srv.closeAllClients();
    rt.deinit();
    srv.deinit();
    served catch |err| {
        if (err == error.AlreadyRunning) std.log.err("another pylond is already listening on {s}", .{socket_path.?});
        return err;
    };
}

/// Locates python/ptc_worker/runtime.py next to the cwd or the workspace.
fn findPythonScript(alloc: std.mem.Allocator, io: std.Io, cwd: []const u8, workspace: []const u8) ![]const u8 {
    for ([_][]const u8{ cwd, workspace }) |base| {
        const candidate = try std.fmt.allocPrint(alloc, "{s}/python/ptc_worker/runtime.py", .{base});
        if (std.Io.Dir.cwd().statFile(io, candidate, .{})) |_| return candidate else |_| alloc.free(candidate);
    }
    return std.fmt.allocPrint(alloc, "{s}/python/ptc_worker/runtime.py", .{cwd});
}
