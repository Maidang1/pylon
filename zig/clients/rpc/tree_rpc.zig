//! Prime daemon tree operations. Native turn checkpoints are the durable
//! user entry IDs also understood by the Prime bridge's fork command.
const std = @import("std");
const core = @import("../shared/client.zig");
const iso = @import("../acp/acp_protocol.zig").isoDate;
const V = std.json.Value;
const S = []const u8;
const A = std.mem.Allocator;
const field = core.field;
const text = core.text;
const num = core.integer;
const eq = core.eq;

pub const Method = enum {
    get_session_tree,
    set_session_entry_label,
    get_user_messages_for_forking,
    navigate_tree,
    abort_branch_summary,
};

const Tree = struct {
    rows: []const V,
    leaf: i64 = 0,

    fn read(b: anytype) !Tree {
        try b.conn.sendCommand(.{ .@"session.tree" = .{} });
        const entries = field(try b.wait("session.tree_result"), "entries");
        if (entries != .array) return b.fail("Missing session tree entries from pylond");
        var tree = Tree{ .rows = entries.array.items };
        for (tree.rows) |row| {
            if (core.boolean(row, "active")) tree.leaf = num(row, "id");
        }
        return tree;
    }
};

fn stringId(a: A, id: i64) !V {
    return if (id > 0) .{ .string = try a.print("{d}", .{id}) } else .null;
}

const Message = struct { role: S, content: S, timestamp: i64 };
const Entry = struct {
    type: S,
    id: S,
    parentId: V,
    timestamp: S,
    message: ?Message = null,
    customType: ?S = null,
    data: ?S = null,
    summary: ?S = null,
    fromId: ?S = null,
};
const Node = struct { entry: Entry, label: ?S = null, labelTimestamp: ?S = null };
const Fork = struct { entryId: S, text: S };

// Match tree.promptAt: only the first user.message in this turn is an
// editable prompt. Neither a checkpoint preview nor steering is a fork point.
fn prompt(rows: []const V) ?S {
    var parent = num(rows[0], "id");
    for (rows[1..]) |row| {
        const kind = text(row, "type");
        if (num(row, "parent_id") != parent or eq(kind, "turn") or eq(kind, "undo") or eq(kind, "redo")) break;
        if (eq(text(row, "event"), "user.message")) return text(field(row, "payload"), "text");
        parent = num(row, "id");
    }
    return null;
}

const Projection = struct { messages: []const Fork, nodes: []const Node, leaf: i64 };

fn project(b: anytype, forks: bool) !Projection {
    const a = b.ctx.allocator;
    const tree = try Tree.read(b);
    // Both projections are in journal order. Tree supplies visible parents
    // and active labels, trace supplies timestamps and unabridged messages.
    try b.conn.sendCommand(.{ .@"session.trace" = .{ .session_id = b.session.?.id } });
    const trace = field(try b.wait("session.trace_result"), "entries");
    if (trace != .array) return b.fail("Missing session trace from pylond");
    var rows: []const V = trace.array.items;
    var nodes: std.ArrayList(Node) = .empty;
    var messages: std.ArrayList(Fork) = .empty;
    for (tree.rows) |row| {
        const key = num(row, "id");
        while (rows.len > 0 and num(rows[0], "id") != key) rows = rows[1..];
        if (rows.len == 0) return b.fail("Session tree entry missing from trace");
        const source = rows[0];
        const kind = text(row, "kind");
        const user = if (eq(kind, "user")) prompt(rows) else null;
        const id = try a.print("{d}", .{key});
        if (forks) {
            if (user) |body| {
                if (body.len > 0) try messages.append(a, .{ .entryId = id, .text = body });
            }
            continue;
        }
        const ms = num(source, "ts_ms");
        var entry = Entry{ .id = id, .type = "message", .parentId = try stringId(a, num(row, "parent_id")), .timestamp = try iso(a, ms) };
        if (user != null or eq(kind, "assistant")) {
            entry.message = .{ .role = kind, .content = user orelse text(field(source, "payload"), "text"), .timestamp = ms };
        } else if (eq(text(source, "type"), "branch_summary")) {
            entry.type = "branch_summary";
            entry.summary = text(source, "summary");
            const from = num(source, "from_id");
            entry.fromId = if (from > 0) try a.print("{d}", .{from}) else "root";
        } else {
            // A native preview (usage, settings, tool output, etc.) does
            // not contain the fields needed to reconstruct a full message.
            entry.type = "custom";
            entry.customType = try a.print("pylon.{s}", .{kind});
            entry.data = if (field(source, "summary") == .string) text(source, "summary") else text(row, "text");
        }
        var node = Node{ .entry = entry };
        if (field(row, "label") == .string) {
            node.label = text(row, "label");
            node.labelTimestamp = try iso(a, num(row, "label_ts_ms"));
        }
        try nodes.append(a, node);
    }
    return .{ .messages = messages.items, .nodes = nodes.items, .leaf = tree.leaf };
}

fn list(b: anytype, forks: bool) !void {
    const view = try project(b, forks);
    if (forks) return b.send(.{ .messages = view.messages });
    return b.send(.{ .flatNodes = view.nodes, .leafId = try stringId(b.ctx.allocator, view.leaf) });
}

fn target(b: anytype, p: V, key: S) !i64 {
    const id = text(p, key);
    if (id.len == 0) return b.fail(try b.ctx.allocator.print("Expected {s}", .{key}));
    const n = std.fmt.parseInt(i64, id, 10) catch 0;
    if (n > 0 and eq(id, try b.ctx.allocator.print("{d}", .{n}))) return n;
    return b.fail(try b.ctx.allocator.print("Entry {s} not found", .{id}));
}

fn labelValue(b: anytype, p: V) !?S {
    if (field(p, "label") == .null) return null;
    if (field(p, "label") != .string) return b.fail("Expected a string or null label");
    const label = std.mem.trim(u8, text(p, "label"), " \r\n\t");
    for (label) |c| if (c < 32 or c == 127) return b.fail("ExpectedSingleLineLabel");
    return label;
}

fn setLabel(b: anytype, id: i64, label: ?S) !void {
    try b.conn.sendCommand(.{ .@"session.tree" = .{ .set_label = .{ .entry_id = @intCast(id), .label = label } } });
    const result = try b.wait("session.tree_result");
    if (num(result, "label_entry_id") != id) return b.fail("pylond did not confirm the label change");
}

/// Retained on the controller because a successful switch replaces its Session.
pub const Navigation = struct {
    request: @import("operations.zig").Request = .{},
    turn: i64 = 0,
    target_id: i64 = 0,
    label: ?S = null,

    pub fn busy(self: *Navigation) bool {
        return self.turn != 0;
    }

    pub fn reset(self: *Navigation) void {
        self.request.arena.deinit();
        self.* = .{};
    }

    pub fn abort(self: *Navigation, b: anytype) !void {
        if (self.busy()) try b.conn.sendCommand(.{ .@"session.branch_summary.abort" = .{ .if_running = true } });
    }

    pub fn finish(self: *Navigation, b: anytype, ev: V) !void {
        // Clear the pending flag before a flush, history reload or label request.
        defer self.reset();
        const turn = self.turn;
        self.turn = 0;
        const data = field(ev, "payload");
        if (eq(text(ev, "type"), "error")) return self.request.failure(b.ctx, text(data, "message"));
        const prev_command = b.command;
        const prev_id = b.id;
        b.command = self.request.command;
        b.id = self.request.id;
        b.ctx.last_error = null;
        defer {
            b.command = prev_command;
            b.id = prev_id;
        }
        complete(b, data, turn, self.target_id, self.label) catch |err| switch (err) {
            error.Disconnected, error.WriteFailed, error.Canceled, error.OutOfMemory => return err,
            else => try self.request.failure(b.ctx, b.ctx.last_error orelse @errorName(err)),
        };
    }
};

fn navigate(b: anytype, p: V) !void {
    const id = try target(b, p, "targetId");
    const summarize = field(p, "summarize");
    const replace = field(p, "replaceInstructions");
    const focus = field(p, "customInstructions");
    if ((summarize != .null and summarize != .bool) or (replace != .null and replace != .bool) or
        (focus != .null and focus != .string)) return b.fail("Invalid branch summary options");
    const with_summary = core.boolean(p, "summarize");
    if (!with_summary and (core.boolean(p, "replaceInstructions") or focus != .null))
        return b.fail("Branch instructions require summarize: true");
    const label = try labelValue(b, p);
    const tree = try Tree.read(b);
    if (id == tree.leaf) return b.send(.{ .cancelled = false });
    const index = for (tree.rows, 0..) |row, i| {
        if (num(row, "id") == id) break i;
    } else return b.fail(try b.ctx.allocator.print("Entry {d} not found", .{id}));
    const row = tree.rows[index];
    const turn = num(row, "turn_id");
    const edit = eq(text(row, "kind"), "user");
    if (turn <= 0 or (!edit and !eq(text(row, "kind"), "assistant")))
        return b.fail("Select a user prompt or the final assistant message of a turn");
    if (!edit) {
        for (tree.rows[index + 1 ..]) |later| {
            if (num(later, "turn_id") != turn) break;
            if (!eq(text(later, "kind"), "settings")) return b.fail("Cannot switch to an intermediate message within a turn");
        }
    }
    const s = b.session.?;
    if (s.active or s.maintenance.busy() or s.side.busy() or s.bash.busy() or b.waitingForReply() or s.resume_pending)
        return b.fail("Wait for the active operation before switching branches");
    const pending = &b.daemon.?.navigation;
    errdefer if (with_summary) pending.reset();
    if (with_summary) {
        try pending.request.capture(b);
        pending.turn = turn;
        pending.target_id = id;
        if (label) |value| pending.label = try pending.request.arena.allocator().dupe(u8, value);
    }
    try b.conn.sendCommand(.{ .@"session.tree" = .{
        .turn_id = turn,
        .action = if (edit) .edit else .@"switch",
        .summarize = with_summary,
        .replace_instructions = core.boolean(p, "replaceInstructions"),
        .custom_instructions = if (focus == .string) focus.string else null,
    } });
    if (!with_summary) try complete(b, try b.wait("session.tree_switched"), turn, id, label);
}

fn complete(b: anytype, result: V, turn: i64, id: i64, label: ?S) !void {
    if (core.boolean(result, "cancelled")) return b.send(.{ .cancelled = true, .aborted = true });
    const s = b.session.?;
    if (num(result, "turn_id") != turn or field(result, "changed") != .bool)
        return b.fail("pylond did not confirm the requested turn");
    if (core.boolean(result, "changed")) {
        // dispatch_sessions replies before its deferred s.end(). Finish that
        // dispatch before a second connection checks the snapshot's busy bit.
        try b.conn.sendCommand(.{ .@"rpc.flush" = .{ .request_id = "tree" } });
        _ = try b.wait("rpc.flushed");
        b.replace(.{ .attach = s.id }) catch |err| {
            if (err != error.CommandFailed) return err;
            return b.fail(try b.ctx.allocator.print("Branch switched but history reload failed: {s}", .{b.ctx.last_error orelse "unknown error"}));
        };
    }
    if (label) |value| setLabel(b, id, value) catch |err| {
        if (err != error.CommandFailed) return err;
        return b.fail(try b.ctx.allocator.print("Navigation completed but label update failed: {s}", .{b.ctx.last_error orelse "unknown error"}));
    };
    const draft = field(result, "editor_text");
    var summary: ?Entry = null;
    if (core.boolean(result, "summarized")) {
        const view = try project(b, false);
        for (view.nodes) |node| {
            if (eq(node.entry.type, "branch_summary")) summary = node.entry;
        }
    }
    return b.send(.{ .cancelled = false, .editorText = if (draft == .string) @as(?S, draft.string) else null, .summaryEntry = summary });
}

pub fn handle(b: anytype, p: std.json.Value, method: Method) !void {
    switch (method) {
        .get_session_tree => try list(b, false),
        .get_user_messages_for_forking => try list(b, true),
        .set_session_entry_label => {
            try setLabel(b, try target(b, p, "entryId"), try labelValue(b, p));
            try b.ok();
        },
        .navigate_tree => try navigate(b, p),
        .abort_branch_summary => {
            try b.daemon.?.navigation.abort(b);
            try b.ok();
        },
    }
}
