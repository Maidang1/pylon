//! Explicit Prime daemon operations. Keep these separate from the in-process
//! stdio contract, whose catalogs are deliberately empty.
const std = @import("std");
const core = @import("../shared/client.zig");
const messages = @import("messages.zig");
const schedules = @import("schedules.zig");
const iso = @import("../acp/acp_protocol.zig").isoDate;
const S = []const u8;
const V = core.Value;
const eq = core.eq;
const text = core.text;
const num = core.integer;
const field = core.field;
const heap = std.heap.smp_allocator;

/// Prime 35ca7fa accepts protocol 7. The response ID belongs to the
/// envelope, even if its nested command also has an id.
pub fn unwrap(b: anytype, frame: V) !V {
    if (field(frame, "id") != .string) return b.fail("Invalid daemon command: command envelope is missing id");
    const protocol = field(frame, "protocol");
    if (!eq(text(protocol, "name"), "prime-agent.daemon") or num(protocol, "version") != 7)
        return b.fail("Daemon commands require protocol 7 or newer");
    const client = field(frame, "clientId");
    if (client != .null and client != .string) return b.fail("Invalid daemon command: clientId must be a string");
    const command = field(frame, "command");
    if (command != .object) return b.fail("Invalid daemon command: command envelope is missing command");
    if (field(command, "type") != .string) return b.fail("Unknown daemon command: unknown");
    return command;
}

pub fn catalog(b: anytype, saved: bool) ![]const V {
    try b.conn.sendCommand(.{ .@"session.list" = .{ .view = if (saved) "catalog" else "active" } });
    const rows = field(try b.wait("session.list_result"), "sessions");
    if (rows != .array) return b.fail("Invalid daemon session catalog");
    return rows.array.items;
}

pub fn lookup(rows: []const V, id: S) ?V {
    for (rows) |row| if (eq(text(row, "id"), id)) return row;
    return null;
}

/// Resolve only exact root journals in this workspace. The native selector
/// also accepts titles and prefixes, which are ambiguous for a saved path.
pub fn savedId(b: anytype, input: S) !S {
    if (input.len == 0) return b.fail("rename_saved_session requires a sessionPath");
    const current = b.session.?.path orelse return b.fail("No session journal");
    const path = try @import("../cli/session_files.zig").absolute(b.ctx, input);
    if (eq(path, current)) return b.session.?.id;
    const directory = std.fs.path.dirname(current) orelse return b.fail("No session directory");
    if (eq(std.fs.path.dirname(path) orelse "", directory) and eq(std.fs.path.extension(path), ".jsonl")) {
        const id = std.fs.path.stem(path);
        if (lookup(try catalog(b, true), id) != null) return id;
    }
    return b.fail("Unknown session journal in this workspace");
}

pub fn sessionSummary(a: std.mem.Allocator, row: V) !V {
    return messages.value(a, .{
        .activeSessionId = text(row, "id"),
        .sessionId = text(row, "id"),
        .cwd = text(row, "workspace"),
        .sessionName = text(row, "title"),
        .firstMessage = optional(text(row, "first_prompt")),
        .isStreaming = eq(text(row, "status"), "running"),
        .status = text(row, "status"),
    });
}

pub fn renamed(b: anytype) !void {
    const row = lookup(try catalog(b, false), b.session.?.id) orelse return b.fail("Session no longer active");
    try b.send(try sessionSummary(b.ctx.allocator, row));
}

fn optional(s: S) ?S {
    return if (s.len == 0) null else s;
}

fn endpoint(a: std.mem.Allocator, rows: []const V, id: S) !V {
    if (std.mem.startsWith(u8, id, "client:")) return messages.value(a, .{ .clientId = id });
    const row = lookup(rows, id) orelse V{ .string = "" };
    return messages.value(a, .{
        .activeSessionId = id,
        .sessionId = id,
        .sessionName = optional(text(row, "title")),
        .cwd = optional(text(row, "workspace")),
    });
}

fn sendMessage(b: anytype, p: V) !void {
    const a = b.ctx.allocator;
    const target = text(p, "targetActiveSessionId");
    const from = optional(text(p, "fromActiveSessionId"));
    const body = std.mem.trim(u8, text(p, "message"), " \t\n\r");
    if (target.len == 0) return b.fail("send_message requires a targetActiveSessionId");
    if (body.len == 0) return b.fail("send_message requires a message");
    if (field(p, "fromActiveSessionId") != .null and from == null) return b.fail("Invalid fromActiveSessionId");
    const mode = text(p, "deliveryMode");
    if (field(p, "deliveryMode") != .null and !eq(mode, "steer") and !eq(mode, "follow_up")) return b.fail("Expected steer or follow_up");
    const rows = try catalog(b, true);
    if (from) |source| {
        const sender = lookup(rows, source);
        if (sender == null or !core.boolean(sender.?, "loaded")) return b.fail(try a.print("Unknown active session: {s}", .{source}));
        if (eq(source, target)) return b.fail("Agent messaging cannot target the sending session");
    }
    // The native resolver also accepts saved IDs and family selectors. Map
    // a live child session ID back to its owner's local handle.
    var destination = target;
    if (b.session) |s| {
        if (from != null and eq(from.?, s.id) and s.children == .array) {
            for (s.children.array.items) |row| {
                if (eq(text(row, "session_id"), target) and !eq(target, s.id)) destination = text(row, "id");
            }
        }
    }
    try b.conn.sendCommand(.{ .@"rlm.send" = .{
        .target = destination,
        .from = from,
        .message = body,
        .delivery_mode = if (eq(mode, "follow_up")) .follow_up else .steer,
    } });
    const receipt = b.wait("rlm.sent") catch |err| {
        const why = b.ctx.last_error orelse "";
        if (std.mem.endsWith(u8, why, "UnknownSession")) return b.fail(try a.print("Unknown active session: {s}", .{target}));
        if (std.mem.endsWith(u8, why, "CannotMessageSelf")) return b.fail("Agent messaging cannot target the sending session");
        return err;
    };
    const status = text(receipt, "delivery_status");
    const queued = eq(status, "queued");
    if ((!queued and !eq(status, "delivered")) or text(receipt, "id").len == 0) return b.fail("Invalid delivery receipt from pylond");
    const stamp = try iso(a, num(receipt, "arrived_at_ms"));
    try b.send(.{
        .id = text(receipt, "id"),
        .source = "agent_message",
        .target = try endpoint(a, rows, text(receipt, "session_id")),
        .from = try endpoint(a, rows, text(receipt, "sender_session_id")),
        .message = body,
        .deliveryMode = text(receipt, "delivery_mode"),
        .deliveryStatus = status,
        .queuedAt = if (queued) @as(?S, stamp) else null,
        .deliveredAt = if (!queued) @as(?S, stamp) else null,
        .wakeError = optional(text(receipt, "wake_error")),
    });
}

const Watch = struct {
    id: S,
    child: bool = false,
    cursor: i64 = 0,
    updated: i64 = -1,
};

fn publish(ctx: *core.Context, id: S, event: anytype) !void {
    try messages.write(ctx, .{ .type = "session_event", .activeSessionId = id, .event = event });
}

// An extra session.attach would reset the target's invocation options. Read
// the committed trace through the daemon instead. Never replay old history
// when an observer first subscribes.
fn trace(b: anytype, watch: *Watch, initial: bool) !void {
    try b.conn.sendCommand(.{ .@"session.trace" = .{ .session_id = watch.id } });
    const entries = field(try b.wait("session.trace_result"), "entries");
    if (entries != .array) return b.fail("Invalid session trace from pylond");
    for (entries.array.items) |row| {
        const sequence = num(row, "id");
        if (sequence <= watch.cursor) continue;
        watch.cursor = sequence;
        if (initial) continue;
        const kind = text(row, "event");
        const p = field(row, "payload");
        // Journal turn markers are branch points and are absent on an
        // inbox wake. The outer span also covers those background turns.
        if (eq(kind, "trace.span_start") and eq(text(p, "kind"), "Turn")) {
            try publish(b.ctx, watch.id, .{ .type = "turn_start" });
        } else if (eq(kind, "user.message") or eq(kind, "llm.text_done") or eq(kind, "llm.reasoning_done")) {
            const thinking = eq(kind, "llm.reasoning_done");
            const role: S = if (eq(kind, "user.message")) "user" else "assistant";
            const part = if (thinking)
                try messages.value(b.ctx.allocator, .{ .type = "thinking", .thinking = text(p, "text") })
            else
                try messages.value(b.ctx.allocator, .{ .type = "text", .text = text(p, "text") });
            try publish(b.ctx, watch.id, .{ .type = "message_end", .message = .{ .role = role, .content = .{part}, .timestamp = num(row, "ts_ms") } });
        } else if (eq(kind, "turn.outcome")) {
            try publish(b.ctx, watch.id, .{ .type = "turn_end", .outcome = text(p, "outcome") });
        } else if (eq(kind, "error")) {
            try publish(b.ctx, watch.id, .{ .type = "error", .message = text(p, "message") });
        } else if (eq(kind, "ptc.exec_start")) {
            try publish(b.ctx, watch.id, .{ .type = "tool_execution_start", .toolCallId = text(p, "id"), .toolName = "python_repl", .args = .{ .code = text(p, "code") } });
        } else if (eq(kind, "ptc.exec_end")) {
            try publish(b.ctx, watch.id, .{ .type = "tool_execution_end", .toolCallId = text(p, "id"), .toolName = "python_repl", .result = p, .isError = !core.boolean(p, "ok") });
        }
    }
}

pub const Transport = struct {
    models: @import("model_catalog.zig").ModelCatalog = .{},
    factory: @import("factory_activity.zig").Watches = .{},
    navigation: @import("tree_rpc.zig").Navigation = .{},
    watches: std.ArrayList(Watch) = .empty,
    next_poll_ms: i64 = 0,

    pub fn deinit(d: *Transport) void {
        for (d.watches.items) |watch| heap.free(watch.id);
        d.watches.deinit(heap);
        d.models.reset();
        d.navigation.reset();
        d.factory.deinit();
    }

    fn remove(d: *Transport, index: usize) void {
        const old = d.watches.swapRemove(index);
        heap.free(old.id);
    }

    pub fn detachChildren(d: *Transport, ctx: *core.Context) !void {
        var i = d.watches.items.len;
        while (i > 0) {
            i -= 1;
            const watch = d.watches.items[i];
            if (!watch.child) continue;
            try messages.write(ctx, .{ .type = "session_closed", .activeSessionId = watch.id, .reason = "replaced" });
            d.remove(i);
        }
    }

    fn observe(d: *Transport, b: anytype, p: V, subscribe: bool) !void {
        const target = text(p, "activeSessionId");
        if (target.len == 0) return b.fail("Expected activeSessionId");
        for (d.watches.items, 0..) |watch, i| {
            if (eq(watch.id, target)) {
                if (!subscribe) d.remove(i);
                return b.ok();
            }
        }
        if (!subscribe) return b.ok();
        var watch: Watch = .{ .id = target };
        if (lookup(try catalog(b, false), target)) |row| {
            watch.updated = num(row, "updated_at_ms");
            try trace(b, &watch, true);
        } else {
            if (b.session == null and b.initial != null) try b.initialize();
            if (b.session) |s| {
                if (s.children == .array) for (s.children.array.items) |child| {
                    if (eq(text(child, "session_id"), target)) watch.child = true;
                };
            }
            if (!watch.child) return b.fail(try b.ctx.allocator.print("Unknown active session: {s}", .{target}));
        }
        try d.watches.ensureUnusedCapacity(heap, 1);
        watch.id = try heap.dupe(u8, target);
        d.watches.appendAssumeCapacity(watch);
        try b.ok();
    }

    pub fn poll(d: *Transport, b: anytype) !void {
        if (d.navigation.busy()) return;
        try b.pollCompletion();
        try d.factory.poll(b);
        for (d.watches.items) |watch| {
            if (!watch.child) break;
        } else return;
        const now = std.Io.Timestamp.now(b.ctx.io, .awake).toMilliseconds();
        if (now < d.next_poll_ms) return;
        d.next_poll_ms = now + 300;
        const sessions = try catalog(b, false);
        var i: usize = 0;
        while (i < d.watches.items.len) {
            const watch = &d.watches.items[i];
            if (!watch.child) {
                const row = lookup(sessions, watch.id) orelse {
                    try publish(b.ctx, watch.id, .{ .type = "error", .message = "Observed session is no longer active in this workspace" });
                    d.remove(i);
                    continue;
                };
                const updated = num(row, "updated_at_ms");
                if (updated != watch.updated) {
                    trace(b, watch, false) catch |err| {
                        if (err != error.CommandFailed) return err;
                        try publish(b.ctx, watch.id, .{ .type = "error", .message = b.ctx.last_error orelse "Could not read session events" });
                        d.remove(i);
                        continue;
                    };
                    watch.updated = updated;
                }
            }
            i += 1;
        }
    }

    pub fn childEvent(d: *Transport, b: anytype, kind: S, p: V) !void {
        if (!eq(kind, "rlm.child_event") and !eq(kind, "rlm.task_state")) return;
        for (d.watches.items) |watch| {
            if (watch.child and eq(text(p, "session_id"), watch.id)) try publish(b.ctx, watch.id, .{ .type = kind, .payload = p });
        }
    }

    pub fn handle(d: *Transport, b: anytype, p: V) !bool {
        const cmd = b.command;
        const a = b.ctx.allocator;
        if (d.navigation.busy() and !eq(cmd, "abort_branch_summary") and !eq(cmd, "get_state") and !(eq(cmd, "get_messages") and field(p, "page") == .null))
            return b.fail("Wait for navigation or use abort_branch_summary");
        inline for (.{
            @import("tree_rpc.zig"), @import("resources_rpc.zig"), @import("stats_rpc.zig"),
            @import("custom.zig"),   @import("connections.zig"),   @import("delivery.zig"),
            @import("edges.zig"),    @import("transport.zig"),     @import("deletion.zig"),
        }) |module| {
            if (std.meta.stringToEnum(module.Method, cmd)) |method| {
                if (module == @import("delivery.zig") and field(p, "activeSessionId") == .null and field(p, "targetActiveSessionId") != .null and b.session == null) {
                    try select(b, try messages.value(a, .{ .activeSessionId = text(p, "targetActiveSessionId") }));
                } else if (module != @import("edges.zig") or field(p, "activeSessionId") == .null) try select(b, p);
                try module.handle(b, p, method);
                return true;
            }
        }
        if (std.meta.stringToEnum(schedules.Method, cmd)) |method| {
            switch (method) {
                .set_heartbeat, .heartbeat_set, .add_schedule, .cron_add => try select(b, p),
                else => {},
            }
            try schedules.handle(b, p, method);
        } else if (eq(cmd, "get_model_catalog")) {
            try select(b, p);
            try d.models.reply(b, p);
        } else if (eq(cmd, "get_rlm_max_depth_status") or eq(cmd, "set_rlm_max_depth")) {
            try select(b, p);
            const set = eq(cmd, "set_rlm_max_depth");
            const depth = field(p, "maxDepth");
            const global = field(p, "global");
            if (set and (depth != .integer or std.math.cast(u32, depth.integer) == null))
                return b.fail("set_rlm_max_depth requires a non-negative 32-bit integer maxDepth");
            if (set and global != .null and global != .bool) return b.fail("global must be a boolean");
            try b.conn.sendCommand(.{ .@"rlm.depth" = .{ .depth = if (set) depth.integer else null, .global = set and core.boolean(p, "global") } });
            const result = try b.wait("rlm.depth_result");
            try b.send(.{
                .maxDepth = num(result, "depth"),
                .source = text(result, "source"),
                .globalSaved = if (set) @as(?bool, core.boolean(result, "global_saved")) else null,
                .globalError = optional(text(result, "global_error")),
            });
        } else if (eq(cmd, "cancel_rlm_child") or eq(cmd, "delete_rlm_subagent")) {
            try select(b, p);
            const child = text(p, "childId");
            if (child.len == 0) return b.fail("Missing childId");
            const cancel = eq(cmd, "cancel_rlm_child");
            try b.conn.sendCommand(.{ .@"rlm.child_control" = .{ .child_id = child, .action = if (cancel) .cancel else .delete } });
            const result = try b.wait("rlm.child_controlled");
            if (cancel) {
                try b.send(.{ .cancelled = core.boolean(result, "changed") });
            } else {
                try b.send(.{ .deleted = core.boolean(result, "changed"), .reason = optional(text(result, "reason")) });
            }
        } else if (eq(cmd, "reload")) {
            try select(b, p);
            try b.conn.sendCommand(.{ .@"workspace.reload" = .{} });
            _ = try b.wait("workspace.reloaded");
            try b.conn.sendCommand(.{ .@"skills.list" = .{} });
            const result = try b.wait("skills.state");
            const s = b.session.?;
            s.skills = try messages.value(s.a(), field(result, "skills"));
            try d.models.reload(b);
            try b.ok();
        } else if (eq(cmd, "send_message")) {
            try sendMessage(b, p);
        } else if (eq(cmd, "observe") or eq(cmd, "unobserve")) {
            try d.observe(b, p, eq(cmd, "observe"));
        } else if (eq(cmd, "list")) {
            var sessions: std.ArrayList(V) = .empty;
            for (try catalog(b, core.boolean(p, "all"))) |row| {
                try sessions.append(a, try sessionSummary(a, row));
            }
            try b.send(.{ .sessions = sessions.items });
        } else if (eq(cmd, "get_rlm_children")) {
            try select(b, p);
            const s = b.session.?;
            if (s.children != .array) return b.fail("Daemon did not return a session tree");
            var children: std.ArrayList(V) = .empty;
            for (s.children.array.items) |row| {
                if (eq(text(row, "session_id"), s.id)) continue;
                try children.append(a, try messages.value(a, .{ .id = text(row, "id"), .activeSessionId = text(row, "session_id"), .name = text(row, "name"), .status = text(row, "status"), .task = text(row, "task"), .result = text(row, "result") }));
            }
            try b.send(.{ .children = children.items, .eventSequence = s.event_sequence });
        } else if (eq(cmd, "agent_messages_status") or eq(cmd, "agent_messages_pause") or eq(cmd, "agent_messages_resume") or eq(cmd, "agent_messages_clear")) {
            const selector = optional(text(p, "activeSessionId"));
            if (field(p, "activeSessionId") != .null and selector == null) return b.fail("Invalid activeSessionId");
            const target = if (selector) |id| try a.print("session:{s}", .{id}) else null;
            const clearing = eq(cmd, "agent_messages_clear");
            if (clearing and target == null and b.session == null) try b.initialize();
            try b.conn.sendCommand(.{ .@"rlm.messages" = .{
                .target = target,
                .action = if (clearing) .clear else if (eq(cmd, "agent_messages_pause")) .pause else if (eq(cmd, "agent_messages_resume")) .@"resume" else .status,
            } });
            const result = try b.wait("rlm.messages_result");
            if (clearing) {
                try b.send(.{ .steering = field(result, "steering"), .followUp = field(result, "followUp") });
            } else if (num(result, "sessions") == 0) {
                if (eq(cmd, "agent_messages_status")) try b.send(.{ .paused = false, .limits = struct {}{} }) else try b.send(V.null);
            } else {
                try b.send(.{
                    .paused = core.boolean(result, "paused"),
                    .maxMessageChars = num(result, "maxMessageChars"),
                    .maxPendingPerSession = num(result, "maxPendingPerSession"),
                    .rateLimitCapacity = num(result, "rateLimitCapacity"),
                    .rateLimitRefillMs = num(result, "rateLimitRefillMs"),
                });
            }
        } else return false;
        return true;
    }
};

/// Do not silently redirect a targeted command to the controller's current
/// session. A first command can select an existing root without --session.
pub fn select(b: anytype, p: V) !void {
    if (field(p, "activeSessionId") == .null) {
        if (b.session == null) try b.initialize();
        return;
    }
    const id = text(p, "activeSessionId");
    if (id.len == 0) return b.fail("Invalid activeSessionId");
    if (b.session == null) {
        if (b.initial == null) {
            if (lookup(try catalog(b, true), id) == null) return b.fail(try b.ctx.allocator.print("Unknown active session: {s}", .{id}));
            b.initial = id;
            defer b.initial = null;
            try b.initialize();
        } else try b.initialize();
    }
    if (!eq(b.session.?.id, id)) return b.fail("Use switch_session or --session to select the target session first.");
}
