//! Prime worker-side delivery to the session selected by the daemon bridge.
const std = @import("std");
const core = @import("../shared/client.zig");
const isoDate = @import("../acp/acp_protocol.zig").isoDate;
const S = []const u8;
const eq = core.eq;
const text = core.text;
const field = core.field;
const suspended = "Cannot admit a session action while queued session input is suspended.";

pub const Method = enum { worker_deliver_message };

pub fn handle(b: anytype, p: core.Value, method: Method) !void {
    switch (method) {
        .worker_deliver_message => try deliver(b, p),
    }
}

fn deliver(b: anytype, p: core.Value) !void {
    const s = b.session.?;
    const a = b.ctx.allocator;
    if (field(p, "targetActiveSessionId") != .null and !eq(text(p, "targetActiveSessionId"), s.id))
        return b.fail("targetActiveSessionId must match the selected session");
    const body = text(p, "message");
    const trimmed = std.mem.trim(u8, body, " \r\n\t");
    if (trimmed.len == 0) return b.fail("Agent session message cannot be empty");
    const count = try std.unicode.utf8CountCodepoints(trimmed);
    if (count > 16_384) return b.fail(try a.print("Agent session message is too long: {d} chars exceeds 16384", .{count}));
    const sender = field(p, "sender");
    if (sender != .null and sender != .object) return b.fail("Invalid sender endpoint");
    if (!s.active and (s.parked or s.queue.pauses.held() or s.queue.suspended)) return b.fail(suspended);
    const follow = eq(text(p, "deliveryMode"), "follow_up");
    try b.conn.sendCommand(.{ .@"rlm.deliver" = .{
        .session_id = s.id,
        .message = body,
        .sender = sender,
        .delivery_mode = if (follow) .follow_up else .steer,
    } });
    const receipt = b.wait("rlm.sent") catch |err| {
        const why = b.ctx.last_error orelse "";
        if (std.mem.endsWith(u8, why, "AgentMessagesPaused")) return b.fail("Agent messaging is paused");
        if (std.mem.endsWith(u8, why, "QueuedInputSuspended")) return b.fail(suspended);
        if (std.mem.endsWith(u8, why, "SessionArchived")) return b.fail("Target session is closed");
        if (std.mem.endsWith(u8, why, "AgentMessageQueueFull")) return b.fail("Target session has too many pending messages: 20 unfinished, limit is 20");
        return err;
    };
    const status = text(receipt, "delivery_status");
    const queued = eq(status, "queued");
    const stamp = core.integer(receipt, "arrived_at_ms");
    const mode = text(receipt, "delivery_mode");
    if ((!queued and !eq(status, "delivered")) or text(receipt, "id").len == 0 or stamp <= 0 or
        !eq(text(receipt, "session_id"), s.id) or !eq(mode, if (follow) "follow_up" else "steer"))
        return b.fail("Invalid delivery receipt from pylond");
    const timestamp = try isoDate(a, stamp);
    const wake_error = text(receipt, "wake_error");
    try b.send(.{
        .id = text(receipt, "id"),
        .source = "agent_message",
        .target = .{ .activeSessionId = s.id, .sessionId = s.id, .runtimeKind = "top-level", .sessionName = s.name },
        .from = if (sender == .null) null else @as(?core.Value, sender),
        .message = body,
        .deliveryMode = mode,
        .deliveryStatus = status,
        .queuedAt = if (queued) @as(?S, timestamp) else null,
        .deliveredAt = if (!queued) @as(?S, timestamp) else null,
        .wakeError = if (wake_error.len == 0) null else @as(?S, wake_error),
    });
}
