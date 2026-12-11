//! Standalone releases contain the complete runtime, not a JavaScript engine.
//! The build-time manifest is empty for development binaries.
const std = @import("std");
const assets = @import("embedded_assets");

pub const version: []const u8 = assets.version;
pub const history: []const u8 = assets.history;
pub const build_id: []const u8 = assets.build_id;

pub const Runtime = struct {
    runtime_dir: []const u8,
    daemon: []const u8,
    tui: []const u8,
    python: []const u8,
};

/// Materialize this build under <home>/runtime/<buildId>. Allocations belong to
/// the caller's startup arena. Dev builds return null without touching disk.
/// A sibling staging directory keeps an interrupted first launch from exposing
/// partial files. Subsequent launches reuse the immutable extracted runtime.
pub fn extract(a: std.mem.Allocator, io: std.Io, home: []const u8) !?Runtime {
    if (build_id.len == 0) return null;
    const parent = try std.fs.path.join(a, &.{ home, "runtime" });
    const runtime_dir = try std.fs.path.join(a, &.{ parent, build_id });
    const result = Runtime{
        .runtime_dir = runtime_dir,
        .daemon = try std.fs.path.join(a, &.{ runtime_dir, "pylond" }),
        .tui = try std.fs.path.join(a, &.{ runtime_dir, "pylon-tui" }),
        .python = try std.fs.path.join(a, &.{ runtime_dir, "python", "ptc_worker", "runtime.py" }),
    };
    const marker = try std.fs.path.join(a, &.{ runtime_dir, ".ready" });
    if (try ready(io, marker, result)) return result;

    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, parent);
    var random: [12]u8 = undefined;
    io.random(&random);
    const staging = try std.fmt.allocPrint(a, "{s}/.tmp-{s}-{s}", .{ parent, build_id, std.fmt.bytesToHex(random, .lower) });
    try cwd.createDir(io, staging, .fromMode(0o700));
    defer cwd.deleteTree(io, staging) catch {};
    for (assets.files) |asset| {
        const dest = try std.fs.path.join(a, &.{ staging, asset.path });
        if (std.fs.path.dirname(dest)) |dir| try cwd.createDirPath(io, dir);
        const file = try cwd.createFile(io, dest, .{ .exclusive = true, .permissions = .fromMode(if (asset.executable) 0o755 else 0o644) });
        defer file.close(io);
        try file.writeStreamingAll(io, asset.data);
        // File creation modes obey umask; the embedded executables must remain
        // executable even when the caller uses a restrictive creation mask.
        if (asset.executable) try file.setPermissions(io, .fromMode(0o755));
    }
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ staging, ".ready" }), .data = build_id ++ "\n" });
    cwd.rename(staging, cwd, runtime_dir, io) catch |err| {
        // Two local launches may both extract the same build. The winner has
        // already installed a complete runtime; all other failures stay real.
        if (!try ready(io, marker, result)) return err;
    };
    return result;
}

fn exists(io: std.Io, path: []const u8) !bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn ready(io: std.Io, marker: []const u8, runtime: Runtime) !bool {
    for ([_][]const u8{ marker, runtime.daemon, runtime.tui, runtime.python }) |path| {
        if (!try exists(io, path)) return false;
    }
    return true;
}

test "development extraction does not create a runtime directory" {
    if (build_id.len != 0) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    try std.testing.expectEqual(@as(?Runtime, null), try extract(a, std.testing.io, home));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "runtime", .{}));
}

test "embedded extraction installs executable payloads and reuses the build directory" {
    if (build_id.len == 0) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    const first = (try extract(a, io, home)).?;
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ home, "runtime", build_id }), first.runtime_dir);
    for (assets.files) |asset| {
        const dest = try std.fs.path.join(a, &.{ first.runtime_dir, asset.path });
        const contents = try cwd.readFileAlloc(io, dest, a, .unlimited);
        try std.testing.expectEqualStrings(asset.data, contents);
        if (asset.executable) try std.testing.expectEqual(@as(u32, 0o755), (try cwd.statFile(io, dest, .{})).permissions.toMode() & 0o777);
    }
    const marker = try std.fs.path.join(a, &.{ first.runtime_dir, ".ready" });
    const before = try cwd.statFile(io, marker, .{});
    const second = (try extract(a, io, home)).?;
    try std.testing.expectEqualStrings(first.daemon, second.daemon);
    try std.testing.expectEqual(before.mtime, (try cwd.statFile(io, marker, .{})).mtime);
}

test "embedded extraction reports a home that is a file" {
    if (build_id.len == 0) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "not-a-directory", .data = "" });
    const home = try tmp.dir.realPathFileAlloc(io, "not-a-directory", a);
    try std.testing.expectError(error.NotDir, extract(a, io, home));
}
