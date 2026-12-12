const std = @import("std");
const process = @import("../../core/process.zig");

pub const Budget = struct {
    deadline_ms: i64,
    token: ?*process.CancelToken,
    closed: ?*const std.atomic.Value(bool) = null,

    pub fn init(io: std.Io, timeout_ms: u64, token: ?*process.CancelToken, closed: ?*const std.atomic.Value(bool)) Budget {
        return .{
            .deadline_ms = std.Io.Clock.awake.now(io).toMilliseconds() + @as(i64, @intCast(timeout_ms)),
            .token = token,
            .closed = closed,
        };
    }

    pub fn remaining(self: Budget, io: std.Io) !u64 {
        if (self.closed) |flag| if (flag.load(.acquire)) return error.ClientClosed;
        if (self.token) |t| if (t.isCancelled()) return error.Cancelled;
        const ms = self.deadline_ms - std.Io.Clock.awake.now(io).toMilliseconds();
        if (ms <= 0) return error.TimedOut;
        return @intCast(ms);
    }

    pub fn wait(self: Budget, io: std.Io, done: *std.Io.Event) !void {
        while (!done.isSet()) {
            const ms = try self.remaining(io);
            const slice = if (self.token == null and self.closed == null) ms else @min(25, ms);
            done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(@intCast(slice)), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => continue,
                else => return err,
            };
        }
    }
};
