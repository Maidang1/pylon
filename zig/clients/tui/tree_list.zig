//! Journal entries arrive in append order. Reparent through hidden entries
//! before walking the active branch first, without indenting every message.
const std = @import("std");
const j = @import("state/state_json.zig");
const S = []const u8;
const A = std.mem.Allocator;
const V = j.Value;
const eq = std.mem.eql;

pub const Filter = enum {
    default,
    @"no-tools",
    @"user-only",
    @"labeled-only",
    all,

    pub fn cycle(self: Filter, back: bool) Filter {
        const n = std.enums.values(Filter).len;
        return @fromBackingInt(@intCast((@as(usize, @backingInt(self)) + if (back) n - 1 else @as(usize, 1)) % n));
    }

    fn passes(self: Filter, entry: V, query: S) bool {
        const kind = j.text(entry, "kind");
        const label = j.text(entry, "label");
        const visible = switch (self) {
            .default => !eq(u8, kind, "settings"),
            .@"no-tools" => !eq(u8, kind, "settings") and !eq(u8, kind, "tool"),
            .@"user-only" => eq(u8, kind, "user"),
            .@"labeled-only" => label.len != 0,
            .all => true,
        };
        if (!visible) return false;
        var words = std.mem.tokenizeAny(u8, query, " \t");
        while (words.next()) |word| {
            if (std.ascii.findIgnoreCase(kind, word) == null and
                std.ascii.findIgnoreCase(label, word) == null and
                std.ascii.findIgnoreCase(j.text(entry, "text"), word) == null) return false;
        }
        return true;
    }
};

pub const Folds = std.AutoHashMapUnmanaged(i64, void);
pub const Row = struct {
    entry: V,
    prefix: S = "",
    parent: ?usize = null,
    branch_start: bool = false,
    children: usize = 0,
    folded: bool = false,

    pub fn id(self: Row) i64 {
        return j.int(self.entry, "id");
    }

    pub fn foldable(self: Row) bool {
        return self.branch_start and self.children != 0;
    }
};

pub const View = struct {
    rows: []const Row,
    selected: usize = 0,
    current: i64 = 0,
    legacy: bool = false,

    pub fn segment(self: View, down: bool) usize {
        var pos = self.selected;
        if (down) {
            // The first child immediately follows its parent in DFS order.
            while (self.rows[pos].children > 0 and !self.rows[pos].folded) {
                pos += 1;
                if (self.rows[pos].branch_start) break;
            }
        } else {
            while (self.rows[pos].parent) |parent| {
                pos = parent;
                if (self.rows[pos].branch_start) break;
            }
        }
        return pos;
    }
};

const Node = struct {
    entry: V,
    children: std.ArrayList(usize) = .empty,
};
const Pending = struct { node: usize, parent: ?usize, prefix: S, last: bool, split: bool };

/// All scratch data belongs to the frame. Keep only ids across refreshed results.
pub fn build(a: A, payload: V, filter: Filter, query: S, folds: *const Folds, selected: ?i64) !View {
    const entries = j.items(j.get(payload, "entries"));
    if (entries.len == 0) {
        // Older daemons supply only turns, already formatted by state_session.
        const old = j.items(j.get(payload, "rows"));
        const rows = try a.alloc(Row, old.len);
        var pos: usize = @intCast(j.int(payload, "selected"));
        for (old, 0..) |row, i| {
            rows[i] = .{ .entry = row };
            if (selected == j.int(row, "id")) pos = i;
        }
        return .{ .rows = rows, .selected = pos, .legacy = true };
    }

    var nodes: std.ArrayList(Node) = .empty;
    try nodes.append(a, .{ .entry = .null }); // virtual root
    var nearest: std.AutoHashMapUnmanaged(i64, usize) = .empty;
    var current: i64 = 0;
    for (entries) |entry| {
        const id = j.int(entry, "id");
        const parent = nearest.get(j.int(entry, "parent_id")) orelse 0;
        const active = j.flag(entry, "active");
        if (active) current = id;
        if (!filter.passes(entry, query)) {
            try nearest.put(a, id, parent);
            continue;
        }
        const index = nodes.items.len;
        try nearest.put(a, id, index);
        try nodes.append(a, .{ .entry = entry });
        const children = &nodes.items[parent].children;
        if (active) try children.insert(a, 0, index) else try children.append(a, index);
    }
    const target = nearest.get(selected orelse current) orelse 0;
    var stack: std.ArrayList(Pending) = .empty;
    var rows: std.ArrayList(Row) = .empty;
    var cursor: ?usize = null;
    try pushChildren(a, &stack, nodes.items[0].children.items, null, "");
    while (stack.pop()) |next| {
        const node = nodes.items[next.node];
        const pos = rows.items.len;
        if (next.node == target) cursor = pos;
        const folded = folds.contains(j.int(node.entry, "id"));
        try rows.append(a, .{
            .entry = node.entry,
            .parent = next.parent,
            .prefix = if (next.split) try std.mem.concat(a, u8, &.{ next.prefix, if (next.last) "└─ " else "├─ " }) else next.prefix,
            .branch_start = next.parent == null or next.split,
            .children = node.children.items.len,
            .folded = folded,
        });
        if (folded or node.children.items.len == 0) continue;
        const prefix = if (next.split) try std.mem.concat(a, u8, &.{ next.prefix, if (next.last) "   " else "│  " }) else next.prefix;
        try pushChildren(a, &stack, node.children.items, pos, prefix);
    }
    const active_node = nearest.get(current) orelse 0;
    return .{ .rows = rows.items, .selected = cursor orelse (rows.items.len -| 1), .current = j.int(nodes.items[active_node].entry, "id") };
}

fn pushChildren(a: A, stack: *std.ArrayList(Pending), children: []const usize, parent: ?usize, prefix: S) !void {
    var count = children.len;
    while (count > 0) {
        count -= 1;
        try stack.append(a, .{ .node = children[count], .parent = parent, .prefix = prefix, .last = count + 1 == children.len, .split = children.len > 1 });
    }
}

test "tree filter reparents through tools, follows active sibling first and keeps nearest selection" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const payload = try std.json.parseFromSliceLeaky(V, a,
        \\{"entries":[
        \\ {"id":1,"kind":"user","active":true,"text":"Root"},
        \\ {"id":2,"kind":"tool","parent_id":1,"active":true,"text":"read"},
        \\ {"id":3,"kind":"assistant","parent_id":2,"active":true,"text":"base"},
        \\ {"id":4,"kind":"user","parent_id":3,"text":"old branch","label":"保留"},
        \\ {"id":5,"kind":"assistant","parent_id":4,"text":"old result"},
        \\ {"id":6,"kind":"user","parent_id":3,"active":true,"text":"new branch"},
        \\ {"id":7,"kind":"assistant","parent_id":6,"active":true,"text":"new result"},
        \\ {"id":8,"kind":"settings","parent_id":7,"active":true,"text":"mode"}]}
    , .{});
    var folds: Folds = .empty;
    var list = try build(a, payload, .default, "", &folds, null);
    try t.expectEqual(7, list.rows.len);
    try t.expectEqual(7, list.rows[list.selected].id());
    try t.expectEqual(6, list.rows[list.segment(false)].id());
    try t.expectEqual(4, list.rows[5].id());
    try t.expectEqualStrings("├─ ", list.rows[3].prefix);
    try t.expectEqualStrings("└─ ", list.rows[5].prefix);
    try t.expect(list.rows[0].foldable() and !list.rows[2].foldable() and list.rows[3].foldable());
    list.selected = 0;
    try t.expectEqual(6, list.rows[list.segment(true)].id());
    list = try build(a, payload, .@"no-tools", "", &folds, 2);
    try t.expectEqual(6, list.rows.len);
    try t.expectEqual(1, list.rows[list.selected].id());
    list = try build(a, payload, .@"user-only", "", &folds, 7);
    try t.expectEqual(3, list.rows.len);
    try t.expectEqual(6, list.rows[list.selected].id());
    try t.expectEqual(0, list.rows[1].parent.?);
    list = try build(a, payload, .@"labeled-only", "BRANch 保留", &folds, null);
    try t.expectEqual(1, list.rows.len);
    try t.expectEqual(4, list.rows[0].id());
    try t.expectEqualStrings("", list.rows[0].prefix);
    try t.expectEqual(8, (try build(a, payload, .all, "", &folds, null)).rows.len);
    try folds.put(a, 6, {});
    list = try build(a, payload, .all, "", &folds, 6);
    try t.expectEqual(6, list.rows.len);
    try t.expect(list.rows[list.selected].folded);
    try t.expectEqual(list.selected, list.segment(true));
    try t.expectEqual(Filter.default, Filter.all.cycle(false));
    try t.expectEqual(Filter.all, Filter.default.cycle(true));
}
