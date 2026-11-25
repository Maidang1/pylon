const std = @import("std");
const DaemonServer = @import("daemon/server.zig").DaemonServer;

comptime {
    _ = @import("protocol/frames.zig");
    _ = @import("session/store.zig");
    _ = @import("harness/harness.zig");
    _ = @import("ptc/bridge.zig");
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;

    const cwd = try std.process.currentPathAlloc(io, alloc);
    defer alloc.free(cwd);

    const env_home = init.environ_map.get("HOME") orelse "/tmp";
    const env_agent_home = init.environ_map.get("ZIG_AGENT_HOME");
    var home_dir: []const u8 = if (env_agent_home) |h|
        try alloc.dupe(u8, h)
    else
        try std.fmt.allocPrint(alloc, "{s}/.zig-agent", .{env_home});
    defer alloc.free(home_dir);

    var socket_path: []const u8 = try std.fmt.allocPrint(alloc, "{s}/agentd.sock", .{home_dir});
    defer alloc.free(socket_path);

    var workspace: []const u8 = try alloc.dupe(u8, cwd);
    defer alloc.free(workspace);

    var python_script: []const u8 = try std.fmt.allocPrint(alloc, "{s}/python/ptc_worker/runtime.py", .{cwd});
    defer alloc.free(python_script);

    // Parse CLI flags: --socket, --home, --workspace, --python-script
    var args_it = init.minimal.args.iterate();
    _ = args_it.next(); // skip argv[0]
    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--socket")) {
            if (args_it.next()) |v| {
                alloc.free(socket_path);
                socket_path = try alloc.dupe(u8, v);
            }
        } else if (std.mem.eql(u8, arg, "--home")) {
            if (args_it.next()) |v| {
                alloc.free(home_dir);
                home_dir = try alloc.dupe(u8, v);
            }
        } else if (std.mem.eql(u8, arg, "--workspace")) {
            if (args_it.next()) |v| {
                alloc.free(workspace);
                workspace = try alloc.dupe(u8, v);
            }
        } else if (std.mem.eql(u8, arg, "--python-script")) {
            if (args_it.next()) |v| {
                alloc.free(python_script);
                python_script = try alloc.dupe(u8, v);
            }
        }
    }

    // Fallback check if launched from zig/ subdirectory
    const script_exists = blk: {
        var f = std.Io.Dir.cwd().openFile(io, python_script, .{}) catch break :blk false;
        f.close(io);
        break :blk true;
    };
    if (!script_exists) {
        const alt = try std.fmt.allocPrint(alloc, "{s}/python/ptc_worker/runtime.py", .{workspace});
        alloc.free(python_script);
        python_script = alt;
    }

    const base_url = init.environ_map.get("OPENAI_BASE_URL") orelse "https://api.openai.com/v1";
    const api_key = init.environ_map.get("OPENAI_API_KEY") orelse "";
    const model = init.environ_map.get("OPENAI_MODEL") orelse "gpt-5.2-codex";

    const srv = try DaemonServer.init(alloc, io, .{
        .socket_path = socket_path,
        .home_dir = home_dir,
        .workspace = workspace,
        .python_script = python_script,
        .base_url = base_url,
        .api_key = api_key,
        .model = model,
    });
    defer srv.deinit();

    try srv.listenAndServe();
}
