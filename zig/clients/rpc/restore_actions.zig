//! Prime v1 action recovery for the controller's two user-input lanes.
const std = @import("std");
const core = @import("../shared/client.zig");
const queue = @import("queue.zig");
const V = core.Value;
const S = []const u8;
const eq = core.eq;
const field = core.field;
const text = core.text;

pub fn handle(b: anytype, p: V) !bool {
    if (!eq(b.command, "restore_actions")) return false;
    const s = b.session orelse return b.fail("restore_actions requires a session");
    const a = b.ctx.allocator;
    const snapshot = field(p, "snapshot");
    if (snapshot != .object) return b.fail("restore_actions requires a snapshot");
    const version = @max(0, core.integer(snapshot, "formatVersion"));
    if (version != 1) return b.fail(try a.print("Unsupported session action recovery format version: {d}", .{version}));
    const actions = field(snapshot, "actions");
    if (actions != .array) return b.fail("restore_actions requires a snapshot actions array");

    var ids: std.StringHashMapUnmanaged(void) = .empty;
    var staged: queue.Lanes = .{};
    // Prime restores by appending in snapshot order. Keep explicit replacement
    // available to local editors that manage the complete queue.
    if (!core.boolean(p, "replace")) {
        try staged.steering.appendSlice(a, s.queue.local.steering.items);
        try staged.followUp.appendSlice(a, s.queue.local.followUp.items);
    }
    for (actions.array.items) |action| {
        const id = text(action, "id");
        if (std.mem.trim(u8, id, " \t\r\n").len == 0) return b.fail("restore_actions requires an action id");
        if ((try ids.getOrPut(a, id)).found_existing) return b.fail(try a.print("Duplicate session action id: {s}", .{id}));
        const delivery = text(action, "delivery");
        const lane = if (eq(delivery, "next_turn_boundary")) &staged.steering else if (eq(delivery, "when_run_idle")) &staged.followUp else return b.fail(try a.print("Invalid delivery for session action {s}", .{id}));
        try lane.append(a, try parseTurn(b, action, id));
    }

    if (s.active or s.resume_pending or s.maintenance.busy())
        return b.fail("Wait for the current turn or session operation before restoring actions");
    // A native prefix can include a recovered checkpoint or an inbox wake.
    // There is no atomic native replace. Never clear or resume it here.
    try b.conn.sendCommand(.{ .@"prompt.queue_list" = .{} });
    try s.queue.update(try b.wait("prompt.queue_state"));
    if (s.queue.remote.count() != 0 or s.queue.internal != 0 or s.queue.suspended)
        return b.fail("Cannot replace a native queue with restore_actions");

    if (staged.count() != 0) try @import("lifecycle.zig").reserve(b);
    try s.queue.replaceLocal(s.a(), staged);
    // pollCompletion drives the same deferred resume as abort_and_send_queued.
    // An explicit abort keeps the local lanes parked until a normal resume.
    s.resume_pending = !s.parked and actions.array.items.len != 0;
    try b.actionsChanged();
    try b.send(.{ .restored = actions.array.items.len });
    return true;
}

fn optionalTag(v: V, key: S, allowed: []const S) bool {
    const tag = field(v, key);
    if (tag == .null) return true;
    if (tag == .string) for (allowed) |name| {
        if (eq(tag.string, name)) return true;
    };
    return false;
}

fn flag(v: V, key: S, expected: bool) bool {
    const x = field(v, key);
    return x == .null or (x == .bool and x.bool == expected);
}

fn unsupportedField(v: V, allowed: []const S) ?S {
    for (v.object.keys(), v.object.values()) |key, value| {
        if (value == .null) continue;
        for (allowed) |name| {
            if (eq(key, name)) break;
        } else return key;
    }
    return null;
}

fn queuedPolicy(policy: V) bool {
    if (policy == .null) return true;
    if (policy != .object or !optionalTag(policy, "nextTurnContextTiming", &.{ "commit", "preparation" })) return false;
    const preparation = field(policy, "preparation");
    if (preparation != .null and (preparation != .object or preparation.object.count() != 0)) return false;
    return unsupportedField(policy, &.{ "preparation", "nextTurnContextTiming" }) == null;
}

fn parseTurn(b: anytype, action: V, id: S) !queue.Item {
    const a = b.ctx.allocator;
    const payload = field(action, "payload");
    if (!eq(text(payload, "kind"), "turn")) return b.fail(try a.print("Session action {s} must be a turn", .{id}));
    const records = field(payload, "records");
    if (records != .null and records != .array) return b.fail("restore_actions requires an array of delivery records");
    if (records == .array) for (records.array.items) |record| {
        if (!eq(text(record, "ownerActionId"), id))
            return b.fail(try a.print("Session action {s} has invalid delivery correlation", .{id}));
    };

    const custom = field(payload, "customMessage");
    if (custom != .null) {
        if (@import("../../core/custom_message.zig").invalid(custom, "Invalid customMessage")) |why| return b.fail(why);
        const content = field(custom, "content");
        if (content == .array) for (content.array.items) |part| {
            if (part == .string) continue;
            const kind = text(part, "type");
            if (eq(kind, "image")) {
                _ = @import("../../core/image_url.zig").Image.fromParts(text(part, "mimeType"), text(part, "data")) catch return b.fail("Invalid customMessage image");
            } else if (!(eq(kind, "text") or eq(kind, "input_text")) or field(part, "text") != .string) return b.fail("Invalid customMessage content");
        };
    }
    const queue_key = text(action, "queueKey");
    if (field(action, "queueKey") != .null and (queue_key.len == 0 or eq(queue_key, "inbox:arrival") or eq(queue_key, "inbox:reminder")))
        return b.fail(try a.print("Invalid queueKey: empty or reserved inbox key (action {s})", .{id}));
    if (unsupportedField(action, &.{ "id", "delivery", "payload", "source", "priority", "wake", "agentMessageId", "queueKey", "createdAt", "timestamp" })) |key|
        return b.fail(try a.print("Unsupported action field {s} (action {s})", .{ key, id }));
    if (unsupportedField(payload, &.{ "kind", "text", "images", "preview", "records", "executionPolicy", "queueVisible", "customMessage", "acceptedAgentMessage", "acceptedBeforeCompletion" })) |key|
        return b.fail(try a.print("Unsupported turn field {s} (action {s})", .{ key, id }));
    const agent_id = text(action, "agentMessageId");
    const source = text(action, "source");
    const visibility = field(payload, "queueVisible");
    if ((field(action, "agentMessageId") != .null and !std.mem.startsWith(u8, agent_id, "agentmsg_")) or
        (field(action, "source") != .null and field(action, "source") != .string) or
        !optionalTag(action, "priority", &.{ "user", "pinned", "background" }) or !optionalTag(action, "wake", &.{ "wake", "immediate" }) or
        (visibility != .null and visibility != .bool) or !flag(payload, "acceptedAgentMessage", false) or
        !flag(payload, "acceptedBeforeCompletion", false) or !queuedPolicy(field(payload, "executionPolicy")))
        return b.fail(try a.print("Session action {s} is not an ordinary queued user turn", .{id}));

    const body = text(payload, "text");
    if (field(payload, "text") != .string and !(custom != .null and field(payload, "text") == .null)) return b.fail(try a.print("Session action {s} requires text", .{id}));
    if (field(payload, "preview") != .null and field(payload, "preview") != .string) return b.fail("Expected a string preview");
    const images = field(payload, "images");
    if (images != .null and images != .array) return b.fail("restore_actions requires an images array");
    const parts: []const V = if (images == .array) images.array.items else &.{};
    if (custom != .null and parts.len != 0) return b.fail("Place customMessage images inside its content");
    if (custom == .null and parts.len == 0 and std.mem.trim(u8, body, " \r\t\n").len == 0) return b.fail("Cannot queue an empty message");
    const urls = queue.Item.encodeImages(a, parts) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return b.fail(try a.print("Invalid queued image for session action {s}", .{id})),
    };
    for (parts) |part| {
        if (unsupportedField(part, &.{ "type", "mimeType", "data" })) |key|
            return b.fail(try a.print("Unsupported image field {s} (action {s})", .{ key, id }));
    }
    if (records == .array and records.array.items.len != 0) {
        if (records.array.items.len != 1 or !try matchesPrimary(a, records.array.items[0], body, parts, custom))
            return b.fail(try a.print("Cannot restore delivery records for session action {s} without losing content", .{id}));
    }
    const priority = text(action, "priority");
    // Prime uses agentMessageId only for the fallback priority here. It
    // does not create inbox mail or grant sender identity to a restored row.
    const background = custom != .null or agent_id.len != 0 or !(eq(source, "interactive") or eq(source, "rpc"));
    return .{
        .body = body,
        .visible = visibility == .null or visibility.bool,
        .direct = eq(text(field(payload, "executionPolicy"), "nextTurnContextTiming"), "preparation"),
        .key = queue_key,
        .custom_json = if (custom == .null) "" else try core.stringify(a, custom),
        .images = urls,
        .label = text(payload, "preview"),
        .priority = if (eq(priority, "pinned")) .pinned else if (eq(priority, "background") or (priority.len == 0 and background)) .background else .user,
    };
}

// A record can repeat the user input. Never flatten extra messages or
// conflicting content into the payload's text.
fn matchesPrimary(a: std.mem.Allocator, record: V, body: S, images: []const V, custom: V) !bool {
    if (!optionalTag(record, "role", &.{"primary"})) return false;
    if (unsupportedField(record, &.{ "id", "role", "ownerActionId", "message", "timestamp" }) != null) return false;
    const message = field(record, "message");
    if (message == .null) return true;
    if (custom != .null) {
        if (!eq(text(message, "role"), "custom") or !eq(text(message, "customType"), text(custom, "customType"))) return false;
        for ([_]S{ "content", "details", "display" }) |key| {
            if (!eq(try core.stringify(a, field(message, key)), try core.stringify(a, field(custom, key)))) return false;
        }
        return true;
    }
    if (!eq(text(message, "role"), "user")) return false;
    if (unsupportedField(message, &.{ "role", "content", "timestamp" }) != null) return false;
    const content = field(message, "content");
    if (content == .string) return eq(content.string, body);
    if (content != .array) return false;
    var parts: []const V = content.array.items;
    if (parts.len != 0 and eq(text(parts[0], "type"), "text")) {
        if (field(parts[0], "text") != .string or !eq(text(parts[0], "text"), body)) return false;
        parts = parts[1..];
    } else if (body.len != 0) return false;
    if (parts.len != images.len) return false;
    for (parts, images) |part, image| {
        if (!eq(text(part, "type"), "image") or !eq(text(part, "mimeType"), text(image, "mimeType")) or
            !eq(text(part, "data"), text(image, "data"))) return false;
    }
    return true;
}
