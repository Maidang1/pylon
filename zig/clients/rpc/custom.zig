//! Project committed native rows. Both live clients and reattaches see the
//! daemon's timestamp and content, never a bridge-local copy of the request.
const core = @import("../shared/client.zig");
const messages = @import("messages.zig");
const Command = @import("../../core/protocol/commands.zig").Command;

pub const Method = @FieldType(@FieldType(Command, "session.custom"), "action");

pub fn handle(b: anytype, p: core.Value, method: Method) !void {
    const message = core.field(p, "message");
    const batch = core.field(p, "messages");
    if (method == .append_custom_message and message != .object)
        return b.fail("append_custom_message requires a custom message");
    if (method == .restore_next_turn) {
        if (batch != .array) return b.fail("restore_next_turn requires a messages array");
        for (batch.array.items) |row| {
            if (row != .object) return b.fail("restore_next_turn requires custom messages");
        }
    }
    try b.conn.sendCommand(.{ .@"session.custom" = .{
        .action = method,
        .message = if (method == .append_custom_message) message else null,
        .messages = if (method == .restore_next_turn) batch.array.items else null,
    } });
    _ = try b.wait("session.custom_result");
    try b.ok();
}

pub fn event(s: anytype, ctx: *core.Context, ev: core.Value, live: bool) !bool {
    const kind = core.text(ev, "type");
    if (core.eq(kind, "session.anthropic_warning_shown")) {
        s.anthropic_warning_shown = true;
        return true;
    }
    if (!core.eq(kind, "session.custom_message")) return false;
    const row = try messages.value(s.a(), core.field(core.field(ev, "payload"), "message"));
    try s.history.rows.append(s.a(), row);
    if (live) {
        try messages.write(ctx, .{ .type = "message_start", .message = row });
        try messages.write(ctx, .{ .type = "message_end", .message = row });
    }
    return true;
}
