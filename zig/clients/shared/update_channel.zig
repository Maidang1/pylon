//! CLI and terminal share one update preference, independent of provider keys.
const std = @import("std");
const fs = @import("../../core/fs.zig");
const S = []const u8;

pub const Channel = enum {
    stable,
    nightly,

    pub fn tag(self: Channel) S {
        return if (self == .stable) "latest" else "nightly";
    }

    pub fn read(a: std.mem.Allocator, io: std.Io, home: S) !Channel {
        const path = try std.fs.path.join(a, &.{ home, "update-channel" });
        defer a.free(path);
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64)) catch |err| switch (err) {
            error.FileNotFound => return .stable,
            else => return err,
        };
        defer a.free(data);
        return std.meta.stringToEnum(Channel, std.mem.trim(u8, data, " \r\n\t")) orelse error.InvalidUpdateChannel;
    }

    pub fn write(self: Channel, a: std.mem.Allocator, io: std.Io, home: S) !void {
        const path = try std.fs.path.join(a, &.{ home, "update-channel" });
        defer a.free(path);
        try fs.atomicWriteFile(a, io, path, @tagName(self), .fromMode(0o600));
    }
};
