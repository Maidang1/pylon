//! Synchronous handoff of the foreground terminal. The TUI event loop is the
//! only stdin reader, so the child owns keyboard input until it exits.
const std = @import("std");
const Host = @import("terminal_io.zig").Host;
const Prompt = @import("prompt.zig").Prompt;
const Env = std.process.Environ.Map;
const S = []const u8;

fn command(env: *const Env) ?S {
    for ([_]S{ "VISUAL", "EDITOR" }) |name| {
        const value = std.mem.trim(u8, env.get(name) orelse "", " \t");
        if (value.len != 0) return value;
    }
    return null;
}

fn ignoreInterrupt(_: std.posix.SIG) callconv(.c) void {}

fn launch(io: std.Io, argv: []const S, env: *const Env) !std.process.Child.Term {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    return child.wait(io);
}

fn run(host: *Host, argv: []const S, env: *const Env) !std.process.Child.Term {
    // The editor shares our process group. A caught SIGINT resets to its
    // default disposition on exec, whereas SIG_IGN would also silence the child.
    var old: std.posix.Sigaction = undefined;
    const action: std.posix.Sigaction = .{ .handler = .{ .handler = ignoreInterrupt }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &action, &old);
    defer std.posix.sigaction(.INT, &old, null);
    // The TUI installs a SIGTSTP handler that only sets a flag for its event
    // loop. While the editor owns the terminal, Ctrl+Z must stop the whole
    // foreground job so the shell can resume it with `fg`.
    var old_tstp: std.posix.Sigaction = undefined;
    const stop_default: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.TSTP, &stop_default, &old_tstp);
    defer std.posix.sigaction(.TSTP, &old_tstp, null);
    try host.releaseTerminal();
    const outcome = launch(host.io, argv, env);
    try host.resumeTerminal();
    return outcome;
}

pub fn edit(a: std.mem.Allocator, host: *Host, env: *const Env, p: *Prompt) !std.process.Child.Term {
    const cmd = command(env) orelse return error.NoEditorConfigured;
    const io = host.io;
    var random: [12]u8 = undefined;
    io.random(&random);
    const name = try a.print("pylon-editor-{x}.md", .{&random});
    const tmp = env.get("TMPDIR") orelse "";
    const path = try std.fs.path.join(a, &.{ if (tmp.len == 0) "/tmp" else tmp, name });
    const dir = std.Io.Dir.cwd();
    const file = try dir.createFile(io, path, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer dir.deleteFile(io, path) catch {};
    {
        defer file.close(io);
        try file.writeStreamingAll(io, try p.externalText(a));
    }
    var args: std.ArrayList(S) = .empty;
    var tokens = std.mem.tokenizeAny(u8, cmd, " \t");
    while (tokens.next()) |arg| try args.append(a, arg);
    try args.append(a, path);
    const status = try run(host, args.items, env);
    if (!status.success()) return status;
    const saved = try dir.readFileAlloc(io, path, a, .unlimited);
    if (!std.unicode.utf8ValidateSlice(saved)) return error.InvalidUtf8;
    const value = if (std.mem.endsWith(u8, saved, "\n")) saved[0 .. saved.len - 1] else saved;
    try p.applyExternalEdit(try @import("prompt_paste.zig").clean(a, value));
    return status;
}

test "external editor prefers VISUAL, falls back to EDITOR and has no implicit command" {
    var env = Env.init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expect(command(&env) == null);
    try env.put("VISUAL", "");
    try env.put("EDITOR", "vi");
    try std.testing.expectEqualStrings("vi", command(&env).?);
    try env.put("VISUAL", "code --wait");
    try std.testing.expectEqualStrings("code --wait", command(&env).?);
}
