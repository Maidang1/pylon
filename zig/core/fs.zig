//! Local filesystem operations shared by the daemon and command-line tools.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn fileExists(io: std.Io, path: []const u8) bool {
    var f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    f.close(io);
    return true;
}

extern "c" fn flock(fd: c_int, operation: c_int) c_int;

/// Holds an exclusive advisory lock on `<path>.lock` until `unlock`. Daemon
/// workers are separate processes, so files they all rewrite take this lock
/// around each read-modify-write.
pub const FileLock = struct {
    file: std.Io.File,

    pub fn acquire(allocator: Allocator, io: std.Io, path: []const u8) !FileLock {
        const lock_path = try std.fmt.allocPrint(allocator, "{s}.lock", .{path});
        defer allocator.free(lock_path);
        const file = try std.Io.Dir.cwd().createFile(io, lock_path, .{ .truncate = false, .permissions = .fromMode(0o600) });
        errdefer file.close(io);
        const lock_ex = 2;
        while (flock(file.handle, lock_ex) != 0) {
            if (std.posix.errno(-1) != .INTR) return error.LockFailed;
        }
        return .{ .file = file };
    }

    /// Closing the descriptor releases the lock.
    pub fn unlock(self: FileLock, io: std.Io) void {
        self.file.close(io);
    }
};

pub fn chmodPath(allocator: Allocator, path: []const u8, mode: std.posix.mode_t) void {
    const z = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(z);
    _ = std.c.chmod(z, mode);
}

/// Writes `content` to a sibling temp file and renames it over `path`, so a
/// crash never leaves a half-written file behind.
pub fn atomicWriteFile(
    allocator: Allocator,
    io: std.Io,
    path: []const u8,
    content: []const u8,
    permissions: std.Io.File.Permissions,
) !void {
    return publishFile(allocator, io, path, content, permissions, true);
}

pub fn atomicCreateFile(allocator: Allocator, io: std.Io, path: []const u8, content: []const u8, permissions: std.Io.File.Permissions) !void {
    return publishFile(allocator, io, path, content, permissions, false);
}

fn publishFile(allocator: Allocator, io: std.Io, path: []const u8, content: []const u8, permissions: std.Io.File.Permissions, replace: bool) !void {
    const dir = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
    const tmp = try std.fmt.allocPrint(allocator, "{s}.tmp-{d}", .{ path, std.Io.Clock.real.now(io).toNanoseconds() });
    defer allocator.free(tmp);
    var file = try dir.createFile(io, tmp, .{ .exclusive = true, .permissions = permissions });
    errdefer dir.deleteFile(io, tmp) catch {};
    {
        defer file.close(io);
        try file.writeStreamingAll(io, content);
    }
    if (replace) {
        try dir.rename(tmp, dir, path, io);
    } else {
        try dir.renamePreserve(tmp, dir, path, io);
    }
}

pub fn canonical(a: std.mem.Allocator, io: std.Io, path: []const u8) anyerror![]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, path, a) catch |err| switch (err) {
        error.FileNotFound => try std.fs.path.join(a, &.{ try canonical(a, io, std.fs.path.dirname(path) orelse "/"), std.fs.path.basename(path) }),
        else => return err,
    };
}

/// Canonicalizes a workspace path for deduplication and matching, falling back
/// to lexical resolution when the directory cannot be opened.
pub fn canonicalWorkspace(a: Allocator, io: std.Io, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) {
        if (std.Io.Dir.realPathFileAbsoluteAlloc(io, path, a)) |real| {
            defer a.free(real);
            return a.dupe(u8, real);
        } else |_| {}
    }
    return std.fs.path.resolve(a, &.{path});
}

pub fn sameWorkspace(a: Allocator, io: std.Io, a_path: []const u8, b_path: []const u8) bool {
    if (std.mem.eql(u8, a_path, b_path)) return true;
    const ca = canonicalWorkspace(a, io, a_path) catch return false;
    defer a.free(ca);
    const cb = canonicalWorkspace(a, io, b_path) catch return false;
    defer a.free(cb);
    return std.mem.eql(u8, ca, cb);
}
