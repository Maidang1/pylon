const std = @import("std");
const delivery = @import("../engine/agent/rlm/delivery.zig");
const Request = @FieldType(@import("../core/protocol/commands.zig").Command, "rlm.deliver");

pub fn handle(server: anytype, conn: anytype, p: Request) !void {
    const root = server.attachedSession(conn) orelse return error.NoSession;
    var arena = std.heap.ArenaAllocator.init(server.allocator);
    defer arena.deinit();
    const receipt = try delivery.deliver(arena.allocator(), root, p);
    server.replyTyped(conn, root.id, .{ .@"rlm.sent" = receipt });
}
