//! Local diagnostics. The TUI lists file names and sizes, never message contents.
const std = @import("std");
const Paths = @import("paths.zig").Paths;
const S = []const u8;
const A = std.mem.Allocator;
const cwd = std.Io.Dir.cwd();

pub fn daemonPath(a: A, paths: Paths) !S {
    if (paths.environ_map) |env| {
        if (env.get("PYLON_DAEMON_LOG")) |raw| return std.fs.path.resolve(a, &.{ paths.workspace, raw });
    }
    return std.fs.path.join(a, &.{ paths.home, "pylond.log" });
}

fn openAppend(io: std.Io, path: S) !std.Io.File {
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
    const file = try cwd.createFile(io, path, .{ .truncate = false, .permissions = .fromMode(0o600) });
    errdefer file.close(io);
    const flags = std.c.fcntl(file.handle, std.posix.F.GETFL);
    const append = @as(c_int, 1 << @bitOffsetOf(std.posix.O, "APPEND"));
    if (flags < 0 or std.c.fcntl(file.handle, std.posix.F.SETFL, flags | append) < 0) return error.CannotAppendLog;
    return file;
}

pub fn daemon(io: std.Io, paths: Paths) !std.Io.File {
    const a = std.heap.page_allocator;
    const path = try daemonPath(a, paths);
    defer a.free(path);
    return openAppend(io, path);
}

pub fn clientError(io: std.Io, paths: Paths, operation: S, err: anyerror) void {
    const a = std.heap.page_allocator;
    const path = std.fs.path.join(a, &.{ paths.home, "logs/client-errors.log" }) catch return;
    defer a.free(path);
    const file = openAppend(io, path) catch return;
    defer file.close(io);
    var buffer: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&buffer, "{d} {s} {s}\n", .{ std.Io.Clock.real.now(io).toMilliseconds(), operation, @errorName(err) }) catch return;
    file.writeStreamingAll(io, line) catch {};
}

pub fn inventory(a: A, io: std.Io, paths: Paths, journal: S, artifacts: S) !S {
    var out = std.Io.Writer.Allocating.init(a);
    defer out.deinit();
    const w = &out.writer;
    const base = try std.fs.path.join(a, &.{ paths.home, "logs" });
    try w.print("Directory: {s}\n", .{base});
    var entries: std.ArrayList(S) = .empty;
    if (cwd.openDir(io, base, .{ .iterate = true })) |handle| {
        var dir = handle;
        defer dir.close(io);
        var iterator = dir.iterate();
        while (try iterator.next(io)) |entry| {
            if (entry.kind != .file or entry.name[0] == '.') continue;
            const info = try dir.statFile(io, entry.name, .{});
            try entries.append(a, try a.print("{s} ({d:.1} KB)", .{ entry.name, @as(f64, @floatFromInt(info.size)) / 1024.0 }));
        }
    } else |err| if (err != error.FileNotFound) return err;
    std.mem.sort(S, entries.items, {}, struct {
        fn less(_: void, x: S, y: S) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.less);
    if (entries.items.len == 0) try w.writeAll("No client logs yet.\n");
    for (entries.items) |row| try w.print("• {s}\n", .{row});
    const path = try daemonPath(a, paths);
    try w.print("\nDaemon: {s}", .{path});
    if (cwd.statFile(io, path, .{})) |info| {
        try w.print(" ({d:.1} KB)", .{@as(f64, @floatFromInt(info.size)) / 1024.0});
    } else |err| try w.print(" ({s})", .{@errorName(err)});
    try w.print("\nSession journal: {s}\nArtifacts: {s}\n\nUse pylon-agent daemon logs --lines 50 to read the latest daemon output.", .{ journal, artifacts });
    return out.toOwnedSlice();
}

test "append diagnostics and show sorted sizes without disclosing contents" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    const paths: Paths = .{ .home = home, .workspace = home, .socket = "", .binary = "", .python = "" };
    clientError(io, paths, "connect", error.Unavailable);
    clientError(io, paths, "spawn", error.SpawnFailed);
    try tmp.dir.writeFile(io, .{ .sub_path = "logs/a.log", .data = "test private data" });
    const log = try tmp.dir.readFileAlloc(io, "logs/client-errors.log", a, .unlimited);
    try std.testing.expect(std.mem.indexOf(u8, log, "connect Unavailable") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "spawn SpawnFailed") != null);
    const details = try inventory(a, io, paths, "journal", "artifacts");
    try std.testing.expect(std.mem.indexOf(u8, details, "a.log").? < std.mem.indexOf(u8, details, "client-errors.log").?);
    try std.testing.expect(std.mem.indexOf(u8, details, "private data") == null);
}
