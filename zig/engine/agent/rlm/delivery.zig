//! Incoming worker mail. A peer endpoint is metadata, never a selector for
//! another local session or permission to send on behalf of that session.
const std = @import("std");
const values = @import("../../../core/values.zig");
const messaging = @import("messaging.zig");
const Request = @FieldType(@import("../../../core/protocol/commands.zig").Command, "rlm.deliver");
const S = []const u8;
const V = std.json.Value;

fn first(sender: V, keys: []const S) S {
    for (keys) |key| {
        const value = values.text(sender, key);
        if (value.len != 0) return value;
    }
    return "unknown";
}

fn headerName(a: std.mem.Allocator, name: S) !S {
    var tokens = std.mem.tokenizeAny(u8, name, " \r\n\t\x0b\x0c,:[]");
    var label: std.ArrayList(u8) = .empty;
    while (tokens.next()) |word| {
        if (label.items.len > 0) try label.append(a, ' ');
        try label.appendSlice(a, word);
    }
    return if (label.items.len == 0) "unknown" else label.items;
}

pub fn handle(server: anytype, conn: anytype, p: Request) !void {
    const root = server.attachedSession(conn) orelse return error.NoSession;
    if (root.parent != null) return error.RootSessionRequired;
    if (!std.mem.eql(u8, root.id, p.session_id)) return error.WrongDeliveryTarget;
    _ = try messaging.normalize(p.message);
    var arena = std.heap.ArenaAllocator.init(server.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sender = p.sender;
    const name = first(sender, &.{ "sessionName", "sessionId", "activeSessionId", "clientId" });
    const child = std.mem.eql(u8, root.id, values.text(sender, "parentSessionId")) or
        std.mem.eql(u8, root.id, values.text(sender, "parentActiveSessionId")) or
        std.mem.eql(u8, root.event_log.journal.path, values.text(sender, "parentSessionPath"));
    const prompt = try a.print("[agent-message from {s}{s}]\n\n{s}", .{
        if (child) "child:" else "", try headerName(a, name), p.message,
    });
    // Wake acknowledgements use fixed 32-byte IDs. Keep a single ID across
    // the receipt, inbox, restart and acknowledgement.
    var random: [12]u8 = undefined;
    root.rt.io.random(&random);
    const id: S = "agentmsg_" ++ std.fmt.bytesToHex(random, .lower)[0..23].*;
    const receipt = try messaging.deliver(root, null, .{
        .id = id,
        .sender = name,
        .sender_session_id = first(sender, &.{ "sessionId", "activeSessionId", "clientId" }),
        .sender_kind = if (child) "child" else "external",
        .arrived_at_ms = @intCast(root.rt.nowMs()),
        .message = p.message,
        .text = prompt,
        .meta = .{ .id = id, .from = sender, .relationship = if (child) "child" else null },
    }, if (p.delivery_mode == .follow_up) .follow_up else .steer);
    server.replyTyped(conn, root.id, .{ .@"rlm.sent" = receipt });
}
