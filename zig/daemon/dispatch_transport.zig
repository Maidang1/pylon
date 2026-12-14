const std = @import("std");
const server = @import("server.zig");
const wire = @import("../core/protocol/wire.zig");
const Transport = @import("../core/protocol/transport.zig").Transport;

pub fn handle(self: *server.DaemonServer, conn: *server.ClientConn, comptime tag: wire.Command, p: @FieldType(wire.CommandPayload, @tagName(tag))) !void {
    const mode = switch (tag) {
        .@"config.transport.get" => self.rt.transport.load(.acquire),
        .@"config.transport.set" => blk: {
            const mode = std.meta.stringToEnum(Transport, p.transport) orelse return error.InvalidTransport;
            try self.rt.saveTransport(mode);
            break :blk mode;
        },
        else => unreachable,
    };
    self.replyTyped(conn, null, .{ .@"config.transport" = .{ .transport = @tagName(mode) } });
}
