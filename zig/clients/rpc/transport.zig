const std = @import("std");
const core = @import("../shared/client.zig");
const Transport = @import("../../core/protocol/transport.zig").Transport;

pub const Method = enum { set_transport };

pub fn handle(b: anytype, p: core.Value, method: Method) !void {
    switch (method) {
        .set_transport => {
            const mode = std.meta.stringToEnum(Transport, core.text(p, "transport")) orelse
                return b.fail("set_transport requires a transport");
            try b.conn.sendCommand(.{ .@"config.transport.set" = .{ .transport = @tagName(mode) } });
            _ = try b.wait("config.transport");
            try b.ok();
        },
    }
}

pub fn current(b: anytype) ![]const u8 {
    try b.conn.sendCommand(.{ .@"config.transport.get" = .{} });
    return core.text(try b.wait("config.transport"), "transport");
}
