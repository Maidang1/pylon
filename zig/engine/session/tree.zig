// A turn entry is a checkpoint immediately before the user's input. Undo and
// redo append entries pointing at an older parent. All original turns remain
// addressable, including turns outside the path that's currently replayed.
const std = @import("std");
const journal = @import("journal.zig");
const frames = @import("../../core/protocol/frames.zig");
const wire = @import("../../core/protocol/wire.zig");
const Session = @import("session.zig").Session;

pub const Point = union(enum) { current, before: u64, after: u64 };

pub fn leafAt(j: *const journal.Journal, point: Point) !?u64 {
    const id = switch (point) {
        .current => return j.leaf(),
        .before, .after => |id| id,
    };
    const index = j.by_id.get(id) orelse return error.UnknownTurn;
    const turn = j.nodes.items[index];
    if (turn.kind != .turn) return error.ExpectedTurnId;
    if (point == .before) return turn.parent;

    // A turn has no journal end marker. Its consecutive descendants up to
    // the next turn or path change include the final reply and tool outputs.
    var last = turn.id;
    for (j.nodes.items[index + 1 ..]) |node| {
        if (node.parent != last or node.kind == .turn or node.kind == .undo or node.kind == .redo) break;
        last = node.id;
    }
    return last;
}

pub fn parentTurn(j: *const journal.Journal, start: ?u64) ?u64 {
    var parent = start;
    var traversed: usize = 0;
    while (parent) |id| : (traversed += 1) {
        if (traversed >= j.nodes.items.len) break;
        const node = j.get(id) orelse break;
        if (node.kind == .turn) return id;
        parent = node.parent;
    }
    return null;
}

// A turn's label is a short first-line preview. Only the first user.message
// belongs in the editor: later messages can be steering or a heartbeat.
fn promptAt(a: std.mem.Allocator, j: *journal.Journal, id: u64) ![]const u8 {
    const Prompt = struct {
        alloc: std.mem.Allocator,
        text: ?[]const u8 = null,
        failed: bool = false,

        fn read(self: *@This(), _: u64, kind: journal.Kind, obj: std.json.ObjectMap) void {
            if (self.text != null or self.failed or kind != .event) return;
            if (!std.mem.eql(u8, frames.getStringField(obj, "event") orelse "", "user.message")) return;
            const payload = frames.getObjectField(obj, "payload") orelse return;
            const text = frames.getStringField(payload, "text") orelse return;
            self.text = self.alloc.dupe(u8, text) catch {
                self.failed = true;
                return;
            };
        }
    };
    var prompt = Prompt{ .alloc = a };
    var events: journal.IdSet = .empty;
    defer events.deinit(a);
    const end = (try leafAt(j, .{ .after = id })).?;
    for (j.nodes.items[j.by_id.get(id).? .. j.by_id.get(end).? + 1]) |node| {
        if (node.kind == .event) try events.put(a, node.id, {});
    }
    try j.forEachIn(&events, &prompt, Prompt.read);
    if (prompt.failed) return error.OutOfMemory;
    return prompt.text orelse error.NoUserMessageToEdit;
}

pub const Switched = @FieldType(wire.EventPayload, "session.tree_switched");

/// Caller owns the turn slot and the result arena. A move changes only the
/// conversation path. A regular developer item makes that boundary durable,
/// cuts off redo, and tells the model what is still live after a restart.
pub fn navigate(a: std.mem.Allocator, s: *Session, point: Point) !Switched {
    return navigateWithSummary(a, s, point, null);
}

pub fn navigateWithSummary(a: std.mem.Allocator, s: *Session, point: Point, summary: ?journal.BranchSummary) !Switched {
    const id = switch (point) {
        .before, .after => |id| id,
        .current => unreachable,
    };
    const log = &s.event_log;
    const result: Switched = blk: {
        log.mutex.lockUncancelable(s.rt.io);
        defer log.mutex.unlock(s.rt.io);
        const j = &log.journal;
        const dest = try leafAt(j, point);
        const current = parentTurn(j, j.leaf());
        if (point == .after and current == id)
            return .{ .turn_id = id, .current_turn_id = current, .changed = false };
        const draft = if (point == .before) try promptAt(a, j, id) else null;
        const target = parentTurn(j, dest);
        const extra = try std.json.Stringify.valueAlloc(a, .{
            .item = .{
                .role = "developer",
                .content = "[pylon] The user switched conversation branches. The Python namespace and workspace were not rewound and may include changes from another branch. Verify live state before relying on earlier results.",
            },
        }, .{});
        const parent = if (summary) |record|
            try log.appendEntryLocked(s, .{ .kind = .branch_summary }, try std.json.Stringify.valueAlloc(a, record, .{}), .{ .at = dest })
        else
            dest;
        _ = try log.appendEntryLocked(s, .{ .kind = .item }, extra, .{ .at = parent });
        break :blk .{ .turn_id = id, .current_turn_id = target, .changed = true, .editor_text = draft, .summarized = summary != null };
    };
    try s.rebuildContext();
    s.setLastText("");
    return result;
}

pub fn list(a: std.mem.Allocator, s: *Session) ![]u8 {
    return listWithLabel(a, s, null);
}

pub fn listWithLabel(a: std.mem.Allocator, s: *Session, change: ?@import("../../core/protocol/commands.zig").TreeLabel) ![]u8 {
    s.event_log.mutex.lockUncancelable(s.rt.io);
    defer s.event_log.mutex.unlock(s.rt.io);
    const j = &s.event_log.journal;
    var active = try j.pathSet(a);
    defer active.deinit(a);
    const Turn = struct { id: u64, parent_turn_id: ?u64, label: []const u8, active: bool };
    var turns: std.ArrayList(Turn) = .empty;
    defer turns.deinit(a);
    for (j.nodes.items) |node| {
        if (node.kind == .turn) try turns.append(a, .{
            .id = node.id,
            .parent_turn_id = parentTurn(j, node.parent),
            .label = node.label orelse "",
            .active = active.contains(node.id),
        });
    }
    return std.json.Stringify.valueAlloc(a, .{
        .session_id = s.id,
        .current_turn_id = parentTurn(j, j.leaf()),
        .turns = turns.items,
        .entries = try @import("tree_entries.zig").list(a, s, &active, change),
        .label_entry_id = if (change) |edit| edit.entry_id else null,
    }, .{});
}
