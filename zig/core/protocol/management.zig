//! Offline management operations injected by the CLI composition root.
const std = @import("std");
const values = @import("../values.zig");
pub const eq = values.eq;
pub const field = values.field;
pub const text = values.text;
pub const uuid = values.uuid;
pub const stringify = values.stringify;
pub const path = values.path;
pub fn isValidPluginName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    const first = name[0];
    if (!((first >= 'a' and first <= 'z') or (first >= '0' and first <= '9'))) return false;
    for (name[1..]) |c| {
        if (!((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-')) return false;
    }
    return true;
}
pub const Context = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    paths: struct { workspace: []const u8, home: []const u8 },
    last_error: ?[]const u8 = null,
    mute_errors: bool = false,

    pub fn err(self: *Context, bytes: []const u8) !void {
        try std.Io.File.stderr().writeStreamingAll(self.io, bytes);
    }
    pub fn fail(self: *Context, message: []const u8) error{CommandFailed} {
        self.last_error = message;
        if (!self.mute_errors) {
            self.err(message) catch {};
            self.err("\n") catch {};
        }
        return error.CommandFailed;
    }
};
pub const Operation = struct {
    help: []const u8,
    run: *const fn (*Context, []const []const u8) anyerror![]const u8,
};
pub const Service = struct { mcp: Operation, package: Operation, plugin: Operation };
