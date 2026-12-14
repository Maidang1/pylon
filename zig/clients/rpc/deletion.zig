//! Prime daemon deletion always names the saved journal independently of
//! the activeSessionId that selected the controller.
const std = @import("std");
const core = @import("../shared/client.zig");

pub const Method = enum { delete_saved_session };

pub fn handle(b: anytype, p: core.Value, method: Method) !void {
    switch (method) {
        .delete_saved_session => {
            const path = core.text(p, "sessionPath");
            if (!std.fs.path.isAbsolute(path)) return b.fail("delete_saved_session requires an absolute sessionPath");
            const current = b.session.?.path orelse return b.fail("Saved sessions require a persistent daemon");
            if (core.eq(path, current)) return b.fail("Cannot delete the currently active session");
            try b.conn.sendCommand(.{ .@"session.delete_saved" = .{ .session_path = path } });
            try b.send(try b.wait("session.deleted"));
        },
    }
}
