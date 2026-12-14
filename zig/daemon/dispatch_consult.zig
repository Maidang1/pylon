const std = @import("std");
const server = @import("server.zig");
const wire = @import("../core/protocol/wire.zig");

pub fn handle(self: *server.DaemonServer, conn: *server.ClientConn, comptime tag: wire.Command, p: @FieldType(wire.CommandPayload, @tagName(tag))) !void {
    const rt = self.rt;
    const s = self.targetSession(conn) orelse return error.NoSession;
    switch (tag) {
        .@"consult.ask", .@"consult.bash" => {
            const request: @import("../engine/agent/consult.zig").Request = if (tag == .@"consult.ask")
                .{ .question = p }
            else
                .{ .bash = p };
            conn.consult.start(s, request, conn, server.DaemonServer.replyConsult) catch |err| self.replyTyped(conn, s.id, .{ .@"consult.error" = .{ .text = switch (err) {
                error.EmptyQuestion => "Provide a side question.",
                error.InvalidCommand => "Provide a nonempty Bash command without NUL bytes.",
                error.ConsultationAlreadyRunning => "A side question is running. Wait for it or use /btw cancel.",
                else => @errorName(err),
            } } });
            return;
        },
        .@"consult.bash.resolve" => {
            if (!conn.consult.resolve(s, p.call_id, p.allow))
                self.replyTyped(conn, s.id, .{ .@"consult.error" = .{ .text = "No matching private Bash approval." } });
        },
        .@"consult.clear" => {
            conn.consult.clear(rt.io, self.allocator);
            return self.replyTyped(conn, s.id, .{ .@"consult.cleared" = .{ .text = "Side conversation cleared." } });
        },
        .@"consult.cancel" => {
            if (conn.consult.cancel(rt.io)) |kind| {
                const text = if (kind == .bash) "Side Bash cancelled." else "Side question cancelled.";
                return self.replyTyped(conn, s.id, .{ .@"consult.cancelled" = .{ .text = text } });
            }
            return self.replyTyped(conn, s.id, .{ .@"consult.error" = .{ .text = "No side question is running." } });
        },
        .@"review.run" => {
            if (!p.valid()) {
                return self.replyError(conn, s.id, "Invalid review revision.", .{});
            }
            if (!s.tryBegin()) {
                return self.replyError(conn, s.id, "A turn is already running.", .{});
            }
            errdefer s.end();
            const request = try ownedReview(self.allocator, p);
            errdefer request.deinit();
            try rt.tasks.spawn(@import("../engine/agent/review.zig").reviewThread, .{ s, request });
            return;
        },
        else => @compileError("Unexpected consult command " ++ @tagName(tag)),
    }
}

fn ownedReview(a: std.mem.Allocator, p: wire.ReviewRequest) !std.json.Parsed(wire.ReviewRequest) {
    const arena = try a.create(std.heap.ArenaAllocator);
    arena.* = .init(a);
    var owned: std.json.Parsed(wire.ReviewRequest) = .{ .arena = arena, .value = p };
    errdefer owned.deinit();
    owned.value.focus = try arena.allocator().dupe(u8, p.focus);
    owned.value.revision = try arena.allocator().dupe(u8, p.revision);
    return owned;
}
