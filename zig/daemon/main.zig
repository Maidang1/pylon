const std = @import("std");
const llm = @import("../engine/llm/responses.zig");
const Runtime = @import("../engine/runtime.zig").Runtime;
const DaemonServer = @import("server.zig").DaemonServer;
const sandbox = @import("../engine/policy/sandbox/sandbox.zig");
const Supervisor = @import("supervisor.zig").Supervisor;
const WorkerLink = @import("worker_link.zig").WorkerLink;

comptime {
    _ = @import("server.zig");
    _ = @import("supervisor.zig");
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

    var flags: Flags = .{};
    defer flags.deinit(alloc);
    var args_it = init.minimal.args.iterate();
    _ = args_it.next();
    while (args_it.next()) |arg| {
        const value = args_it.next() orelse {
            std.log.err("{s} requires a value", .{arg});
            return error.InvalidArguments;
        };
        flags.set(alloc, arg, value) catch |err| {
            if (err == error.InvalidArguments) std.log.err("unknown flag: {s}", .{arg});
            return err;
        };
    }
    if (flags.home == null) flags.home = if (init.environ_map.get("PYLON_HOME")) |h|
        try alloc.dupe(u8, h)
    else
        try std.fmt.allocPrint(alloc, "{s}/.pylon", .{env_home});
    if (flags.workspace == null) flags.workspace = try alloc.dupe(u8, cwd);
    const workspace = flags.workspace.?;
    if (flags.socket == null) flags.socket = try std.fmt.allocPrint(alloc, "{s}/pylond.sock", .{flags.home.?});
    if (flags.python_script == null) flags.python_script = try findPythonScript(alloc, io, cwd, workspace);

    if (flags.worker_socket != null) return runWorker(init, &flags, claude_home);

    const session_dir = if (flags.temporary_state == null) init.environ_map.get("PYLON_SESSION_DIR") else null;
    var home_lock = lockHome(alloc, io, flags.temporary_state orelse session_dir orelse flags.home.?) catch |err| {
        if (err == error.HomeLocked) std.log.err("another pylond is already using {s}", .{flags.home.?});
        return err;
    };
    defer home_lock.close(io);

    // PYLON_SANDBOX=off runs as if no sandbox were installed.
    const sandbox_off = if (init.environ_map.get("PYLON_SANDBOX")) |v| std.mem.eql(u8, v, "off") else false;
    const backend: sandbox.Backend = if (sandbox_off) .unavailable else sandbox.detect(alloc, io);
    std.log.info("sandbox: {s}", .{backend.toString()});

    // A private exec keeps its history in memory, so it stays one process.
    if (flags.temporary_state != null) return runStandalone(init, &flags, claude_home, backend);
    return runSupervisor(init, &flags, backend);
}

const Flags = struct {
    home: ?[]const u8 = null,
    temporary_state: ?[]const u8 = null,
    socket: ?[]const u8 = null,
    workspace: ?[]const u8 = null,
    python_script: ?[]const u8 = null,
    sandbox: ?[]const u8 = null,
    worker_socket: ?[]const u8 = null,
    worker_id: ?[]const u8 = null,
    supervisor_socket: ?[]const u8 = null,
    worker_restore: bool = false,

    fn set(self: *Flags, a: std.mem.Allocator, arg: []const u8, value: []const u8) !void {
        if (std.mem.eql(u8, arg, "--worker-restore")) {
            self.worker_restore = std.mem.eql(u8, value, "1");
            return;
        }
        inline for (.{
            .{ "--socket", "socket" },
            .{ "--temporary-state", "temporary_state" },
            .{ "--home", "home" },
            .{ "--workspace", "workspace" },
            .{ "--python-script", "python_script" },
            .{ "--sandbox", "sandbox" },
            .{ "--worker-socket", "worker_socket" },
            .{ "--worker-id", "worker_id" },
            .{ "--supervisor-socket", "supervisor_socket" },
        }) |entry| {
            if (std.mem.eql(u8, arg, entry[0])) {
                if (@field(self, entry[1])) |old| a.free(old);
                @field(self, entry[1]) = try a.dupe(u8, value);
                return;
            }
        }
        return error.InvalidArguments;
    }

    fn deinit(self: *Flags, a: std.mem.Allocator) void {
        inline for (.{ "home", "temporary_state", "socket", "workspace", "python_script", "sandbox", "worker_socket", "worker_id", "supervisor_socket" }) |name| {
            if (@field(self, name)) |v| a.free(v);
        }
    }
};

fn initRuntime(init: std.process.Init, rt: *Runtime, flags: *const Flags, claude_home: []const u8, backend: sandbox.Backend) !void {
    const session_dir = if (flags.temporary_state == null) init.environ_map.get("PYLON_SESSION_DIR") else null;
    const provider = llm.Provider.alias(init.environ_map.get("PYLON_PROVIDER") orelse "responses") orelse return error.InvalidProvider;
    try @import("../engine/composition.zig").init(rt, init.gpa, init.io, .{
        .home_dir = flags.home.?,
        .temporary_state = flags.temporary_state,
        .session_dir = session_dir,
        .workspace = flags.workspace.?,
        .python_script = flags.python_script.?,
        .claude_home = claude_home,
        .environ_map = init.environ_map,
    }, llm.providerDefaults(provider, init.environ_map));
    rt.sandbox = backend;
}

/// One process serving every session (private `exec --ephemeral` daemons).
fn runStandalone(init: std.process.Init, flags: *const Flags, claude_home: []const u8, backend: sandbox.Backend) !void {
    const alloc = init.gpa;
    const rt = try alloc.create(Runtime);
    defer alloc.destroy(rt);
    try initRuntime(init, rt, flags, claude_home, backend);
    const srv = DaemonServer.init(alloc, rt, flags.socket.?) catch |err| {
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
        if (err == error.AlreadyRunning) std.log.err("another pylond is already listening on {s}", .{flags.socket.?});
        return err;
    };
}

var supervisor_target: std.atomic.Value(?*Supervisor) = .init(null);

fn onSupervisorSignal(_: std.posix.SIG) callconv(.c) void {
    if (supervisor_target.load(.acquire)) |sv| sv.requestStop();
}

/// Routes clients to one worker process per root session (see supervisor.zig).
fn runSupervisor(init: std.process.Init, flags: *const Flags, backend: sandbox.Backend) !void {
    const alloc = init.gpa;
    const io = init.io;
    const exe = try std.process.executablePathAlloc(io, alloc);
    defer alloc.free(exe);
    const worker_args = [_][]const u8{
        "--home",          flags.home.?,
        "--socket",        flags.socket.?,
        "--workspace",     flags.workspace.?,
        "--python-script", flags.python_script.?,
        "--sandbox",       backend.toString(),
    };
    const sv = try Supervisor.init(alloc, io, .{
        .socket_path = flags.socket.?,
        .exe_path = exe,
        .worker_args = &worker_args,
        .environ_map = init.environ_map,
        .restore = true,
    });
    supervisor_target.store(sv, .release);
    const act: std.posix.Sigaction = .{ .handler = .{ .handler = onSupervisorSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.TERM, &act, null);
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.HUP, &act, null);

    const served = sv.listenAndServe();
    supervisor_target.store(null, .release);
    sv.shutdown();
    sv.deinit();
    served catch |err| {
        if (err == error.AlreadyRunning) std.log.err("another pylond is already listening on {s}", .{flags.socket.?});
        return err;
    };
}

/// Hosts the sessions the supervisor assigns, on a private socket.
fn runWorker(init: std.process.Init, flags: *const Flags, claude_home: []const u8) !void {
    const alloc = init.gpa;
    const token = init.environ_map.get("PYLON_WORKER_TOKEN") orelse return error.MissingWorkerToken;
    const id = std.fmt.parseInt(u64, flags.worker_id orelse return error.MissingWorkerId, 10) catch return error.InvalidArguments;
    const backend = std.meta.stringToEnum(sandbox.Backend, flags.sandbox orelse "unavailable") orelse .unavailable;

    const rt = try alloc.create(Runtime);
    defer alloc.destroy(rt);
    try initRuntime(init, rt, flags, claude_home, backend);
    const srv = DaemonServer.init(alloc, rt, flags.worker_socket.?) catch |err| {
        rt.deinit();
        return err;
    };
    var link: WorkerLink = .{
        .rt = rt,
        .id = id,
        .token = token,
        .supervisor_socket = flags.supervisor_socket orelse flags.socket.?,
        .on_close = DaemonServer.stopFromLink,
        .on_config = DaemonServer.configReloaded,
        .ctx = srv,
    };
    defer link.deinit();
    srv.link = &link;
    srv.restore_on_start = flags.worker_restore;
    rt.owner_link = link.ownershipLink();
    signal_target.store(srv, .release);
    installSignalHandlers();

    const served = srv.listenAndServe();
    signal_target.store(null, .release);
    srv.requestStop();
    srv.closeAllClients();
    link.shutdown();
    rt.deinit();
    srv.deinit();
    try served;
}

/// Locates python/ptc_worker/runtime.py next to the cwd or the workspace.
fn findPythonScript(alloc: std.mem.Allocator, io: std.Io, cwd: []const u8, workspace: []const u8) ![]const u8 {
    for ([_][]const u8{ cwd, workspace }) |base| {
        const candidate = try std.fmt.allocPrint(alloc, "{s}/python/ptc_worker/runtime.py", .{base});
        if (std.Io.Dir.cwd().statFile(io, candidate, .{})) |_| return candidate else |_| alloc.free(candidate);
    }
    return std.fmt.allocPrint(alloc, "{s}/python/ptc_worker/runtime.py", .{cwd});
}
