//! Offline management operations injected by the CLI composition root.
const std = @import("std");
const values = @import("../values.zig");
pub const eq = values.eq;
pub const field = values.field;
pub const text = values.text;
pub const uuid = values.uuid;
pub const stringify = values.stringify;
pub const path = values.path;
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
