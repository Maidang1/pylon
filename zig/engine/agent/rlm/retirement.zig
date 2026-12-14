//! Deletion retires parent-owned lifecycle handles. Keep the original
//! journals for history and billing. A receipt makes retries idempotent.
const std = @import("std");
const family = @import("family.zig");
const Session = @import("../../session/session.zig").Session;
const Runtime = @import("../../runtime.zig").Runtime;
const history = @import("history.zig");
const fs = @import("../../../core/fs.zig");
const Allocator = std.mem.Allocator;
const S = []const u8;
const eq = std.mem.eql;

pub const Entry = struct { owner: S, subagent: family.Subagent };

fn file(a: Allocator, rt: *Runtime, root_id: S) !S {
    return std.fs.path.join(a, &.{ rt.store.home_dir, "session-artifacts", root_id, "retired-subagents.json" });
}

pub fn load(a: Allocator, rt: *Runtime, root_id: S) ![]Entry {
    const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, try file(a, rt, root_id), a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    return std.json.parseFromSliceLeaky([]Entry, a, bytes, .{});
}

pub fn previous(rows: []const Entry, caller: *Session, target: S) !family.Subagent {
    var matched: ?family.Subagent = null;
    for (rows) |entry| {
        if (!eq(u8, entry.owner, caller.id)) continue;
        const sub = entry.subagent;
        if (eq(u8, sub.id, target) or eq(u8, sub.session_id, target)) return sub;
        if (!eq(u8, sub.session_name, target)) continue;
        if (matched != null) return error.AmbiguousSession;
        matched = sub;
    }
    return matched orelse error.UnknownTask;
}

pub fn save(a: Allocator, caller: *Session, entries: []const Entry) !void {
    const bytes = try std.json.Stringify.valueAlloc(a, entries, .{});
    try fs.atomicWriteFile(a, caller.rt.io, try file(a, caller.rt, caller.root().id), bytes, .fromMode(0o600));
}

/// Remove retired branches even when a descendant's journal sorts first.
pub fn visible(a: Allocator, nodes: anytype, entries: []const Entry, live_branch: []const S) ![]std.meta.Elem(@TypeOf(nodes)) {
    if (entries.len == 0) return nodes;
    var hidden: std.StringHashMapUnmanaged(void) = .empty;
    for (entries) |entry| try hidden.put(a, entry.subagent.session_id, {});
    // A previously resumed intermediate node is no longer in the passive
    // index. Its still-sleeping descendants must disappear with it.
    for (live_branch) |id| try hidden.put(a, id, {});
    while (true) {
        const before = hidden.count();
        for (nodes) |node| {
            if (hidden.contains(node.parent_session_id)) try hidden.put(a, node.session_id, {});
        }
        if (hidden.count() == before) break;
    }
    var n: usize = 0;
    for (nodes) |node| {
        if (hidden.contains(node.session_id)) continue;
        nodes[n] = node;
        n += 1;
    }
    return nodes[0..n];
}

test "rlm coordination retirement hides sleeping descendants below a resumed intermediate session" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const entries = [_]Entry{.{ .owner = "root", .subagent = .{
        .id = "rlm-1",
        .rlm_child_id = "rlm-1",
        .session_id = "retired",
        .session_name = "review",
        .session_dir = "/review",
        .active_session_id = "retired",
        .status = "completed",
    } }};
    const node = struct {
        fn saved(id: S, parent: S) history.TreeNode {
            return .{
                .id = id,
                .session_id = id,
                .parent_session_id = parent,
                .name = id,
                .task = "",
                .status = "done",
                .result = "",
                .duration = "",
                .tokens = "",
            };
        }
    }.saved;
    var rows = [_]history.TreeNode{
        node("leaf", "passive"),
        node("sibling", "root"),
        node("passive", "resumed"),
        node("other", "retired"),
    };
    const kept = try visible(arena.allocator(), &rows, &entries, &.{"resumed"});
    try std.testing.expectEqual(1, kept.len);
    try std.testing.expectEqualStrings("sibling", kept[0].session_id);
}
