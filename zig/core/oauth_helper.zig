//! Credential naming and the standalone MCP authorization helper shared by the CLI and daemon.
const std = @import("std");

pub const script = @embedFile("oauth.py");

pub fn credentialPath(a: std.mem.Allocator, home: []const u8, name: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(name, &digest, .{});
    return a.print("{s}/mcp-oauth/{s}.json", .{ home, std.fmt.bytesToHex(digest, .lower) });
}

extern "c" fn flock(fd: c_int, operation: c_int) c_int;

/// Use the same directory lock as oauth.py so a refresh cannot restore a
/// discarded grant. Registration itself does not need Python on PATH.
pub fn discardGrant(a: std.mem.Allocator, io: std.Io, home: []const u8, name: []const u8) !void {
    _ = try removeGrant(a, io, home, name);
}

pub fn lockedDirectory(io: std.Io, path: []const u8) !std.Io.Dir {
    var dir = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(path).?, .{ .iterate = true });
    errdefer dir.close(io);
    const lock_ex = 2;
    if (flock(dir.handle, lock_ex) != 0) return error.CredentialLockFailed;
    return dir;
}

pub fn removeGrant(a: std.mem.Allocator, io: std.Io, home: []const u8, name: []const u8) !bool {
    const path = try credentialPath(a, home, name);
    defer a.free(path);
    var dir = lockedDirectory(io, path) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer dir.close(io);
    dir.deleteFile(io, std.fs.path.basename(path)) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}
