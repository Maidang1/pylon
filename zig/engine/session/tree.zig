// A turn entry is a checkpoint immediately before the user's input. Undo and
// redo append entries pointing at an older parent. All original turns remain
// addressable, including turns outside the path that's currently replayed.
const std = @import("std");
const journal = @import("journal.zig");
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

fn parentTurn(j: *const journal.Journal, start: ?u64) ?u64 {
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

pub fn list(a: std.mem.Allocator, s: *Session) ![]u8 {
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
    }, .{});
}
