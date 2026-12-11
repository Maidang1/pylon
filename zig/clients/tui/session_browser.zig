const std = @import("std");
const j = @import("state/state_json.zig");
const State = @import("state/state.zig").State;
const Key = @import("prompt.zig").Key;
const Allocator = std.mem.Allocator;
const text = j.text;
const eq = std.mem.eql;

pub const Kind = enum { heading, root, summary, child };
pub const Row = struct {
    kind: Kind,
    label: []const u8,
    id: []const u8 = "",
    status: []const u8 = "",
    model: []const u8 = "",
    updated: i64 = 0,
    depth: usize = 0,
    open: bool = false,
};
pub const Page = struct {
    rows: []const Row,
    selected: usize,
    counts: [3]usize,
    input: []const u8,
    editing: bool,
    empty: []const u8,
    hint: []const u8,
    message: []const u8,
    top: *usize,
};

pub const Browser = struct {
    query: std.ArrayList(u8) = .empty,
    title: std.ArrayList(u8) = .empty,
    selected_id: std.ArrayList(u8) = .empty,
    selected_kind: Kind = .root,
    expanded: std.StringHashMapUnmanaged(bool) = .empty,
    editing: bool = false,
    top: usize = 0,

    pub fn deinit(b: *Browser, a: Allocator) void {
        b.query.deinit(a);
        b.title.deinit(a);
        b.selected_id.deinit(a);
        b.clearExpansion(a);
        b.expanded.deinit(a);
        b.* = .{};
    }

    pub fn select(b: *Browser, a: Allocator, row: Row) !void {
        if (row.kind == .heading) return;
        b.selected_id.clearRetainingCapacity();
        try b.selected_id.appendSlice(a, row.id);
        b.selected_kind = row.kind;
    }

    fn clearExpansion(b: *Browser, a: Allocator) void {
        var keys = b.expanded.keyIterator();
        while (keys.next()) |id| a.free(id.*);
        b.expanded.clearRetainingCapacity();
    }

    fn toggle(b: *Browser, a: Allocator, row: Row) !void {
        if (b.expanded.getPtr(row.id)) |open| {
            open.* = !row.open;
        } else {
            const copy = try a.dupe(u8, row.id);
            errdefer a.free(copy);
            try b.expanded.put(a, copy, !row.open);
        }
    }

    pub fn paste(b: *Browser, a: Allocator, bytes: []const u8) !void {
        if (!b.editing) b.clearExpansion(a);
        const field = if (b.editing) &b.title else &b.query;
        for (bytes) |c| if (c >= ' ' and c != 127) {
            try field.append(a, c);
        };
    }

    fn matches(value: []const u8, query: []const u8) bool {
        return std.ascii.findIgnoreCase(value, query) != null;
    }

    fn appendRoot(b: *Browser, a: Allocator, root: j.Value, rows: *std.ArrayList(Row), s: *State) !void {
        const id = text(root, "id");
        const title = text(root, "title");
        const prompt = text(root, "first_prompt");
        const query = std.mem.trim(u8, b.query.items, " ");
        const root_matches = query.len == 0 or matches(title, query) or matches(prompt, query);
        const children = j.items(j.get(root, "children"));
        var running: usize = 0;
        var child_matches = false;
        var current_child = false;
        for (children) |child| {
            if (eq(u8, text(child, "status"), "running")) running += 1;
            if (query.len > 0 and matches(text(child, "name"), query)) child_matches = true;
            if (eq(u8, text(child, "session_id"), s.session_id)) current_child = true;
        }
        if (!root_matches and !child_matches) return;
        try rows.append(a, .{
            .kind = .root,
            .id = id,
            .label = if (title.len > 0) title else if (prompt.len > 0) prompt else "(no messages)",
            .model = text(root, "model"),
            .status = text(root, "status"),
            .updated = j.int(root, "updated_at_ms"),
        });
        if (children.len == 0) return;
        const open = b.expanded.get(id) orelse (current_child or child_matches);
        try rows.append(a, .{ .kind = .summary, .id = id, .open = open, .depth = 1, .label = try a.print("{s} {d} subagent{s} · {d} running", .{
            if (open) "▾" else "▸",
            children.len,
            if (children.len == 1) "" else "s",
            running,
        }) });
        if (!open) return;
        const tree = try @import("panel_rows.zig").tree(a, children);
        // Include ancestors of matching descendants in the filtered tree.
        var visible: std.StringHashMapUnmanaged(void) = .empty;
        if (!root_matches) {
            var i = tree.len;
            while (i > 0) {
                i -= 1;
                const node = tree[i].row;
                if (matches(text(node, "name"), query) or visible.contains(text(node, "session_id"))) {
                    try visible.put(a, text(node, "session_id"), {});
                    try visible.put(a, text(node, "parent_session_id"), {});
                }
            }
        }
        for (tree) |node| {
            const child_id = text(node.row, "session_id");
            if (!root_matches and !visible.contains(child_id)) continue;
            try rows.append(a, .{
                .kind = .child,
                .id = child_id,
                .label = text(node.row, "name"),
                .depth = node.depth + 2,
                .model = text(node.row, "model"),
                .status = text(node.row, "status"),
                .updated = j.int(node.row, "updated_at_ms"),
            });
        }
    }

    pub fn page(b: *Browser, s: *State, a: Allocator) !Page {
        var rows: std.ArrayList(Row) = .empty;
        var counts: [3]usize = @splat(0);
        const roots = s.panels.rows(.sessions);
        for ([_][]const u8{ "running", "idle", "inactive" }, [_][]const u8{ "Running", "Idle", "Inactive" }, 0..) |group, name, i| {
            const start = rows.items.len;
            var matched: usize = 0;
            for (roots) |root| {
                const status = text(root, "status");
                if (!eq(u8, if (status.len == 0) "inactive" else status, group)) continue;
                counts[i] += 1;
                const before = rows.items.len;
                try b.appendRoot(a, root, &rows, s);
                if (rows.items.len > before) matched += 1;
            }
            if (rows.items.len > start) try rows.insert(a, start, .{ .kind = .heading, .label = try a.print("{s} ({d})", .{ name, matched }) });
        }
        const initial = b.selected_id.items.len == 0;
        const wanted = if (initial) s.session_id else b.selected_id.items;
        var selected: usize = if (rows.items.len > 1) 1 else 0;
        for (rows.items, 0..) |row, i| {
            if ((row.kind == b.selected_kind or (initial and row.kind == .child)) and eq(u8, wanted, row.id)) {
                selected = i;
                break;
            }
        }
        const kind: ?Kind = if (rows.items.len > 0) rows.items[selected].kind else null;
        const hint: []const u8 = if (b.editing) "Enter save   Ctrl+U clear   Esc cancel" else switch (kind orelse .heading) {
            .root => if (s.show_archived) "Enter open   Ctrl+A restore   Ctrl+L active sessions   Esc back" else "Enter open   Ctrl+R rename   Ctrl+A archive   Ctrl+L archived   Ctrl+N new   Esc back",
            .summary => if (rows.items[selected].open) "↑/↓ navigate   Home/End   Enter/→ collapse   Ctrl+N new   Esc back" else "↑/↓ navigate   Home/End   Enter/→ expand   Ctrl+N new   Esc back",
            .child => "↑/↓ navigate   Home/End   Enter/→ open   Ctrl+N new   Esc back",
            .heading => "Ctrl+N new   Esc back",
        };
        return .{
            .rows = rows.items,
            .selected = selected,
            .counts = counts,
            .input = if (b.editing) b.title.items else b.query.items,
            .editing = b.editing,
            .hint = hint,
            .message = if (s.connection == .connected) s.session_browser_error else "Daemon disconnected",
            .top = &b.top,
            .empty = if (s.panels.get(.sessions) == .null) "Loading sessions…" else if (b.query.items.len != 0) "No matching sessions" else "No sessions",
        };
    }

    pub fn key(b: *Browser, s: *State, k: Key, a: Allocator) !void {
        const enter = k.is("enter") or k.is("kpenter") or k.is("return");
        const alloc = s.allocator;
        if (k.is("escape")) {
            if (b.editing) b.editing = false else s.panel = .none;
            return;
        }
        if (k.is("backspace") or (k.ctrl and k.is("u"))) {
            if (!b.editing) b.clearExpansion(alloc);
            const field = if (b.editing) &b.title else &b.query;
            if (k.ctrl and k.is("u")) {
                field.clearRetainingCapacity();
            } else if (field.items.len > 0) {
                var i = field.items.len - 1;
                while (i > 0 and field.items[i] & 0xc0 == 0x80) i -= 1;
                field.shrinkRetainingCapacity(i);
            }
            return;
        }
        if (b.editing) {
            if (enter) {
                const title = std.mem.trim(u8, b.title.items, " ");
                if (title.len == 0 or s.connection != .connected) return;
                try s.request("session.rename", .{ .session_id = b.selected_id.items, .title = title });
                b.editing = false;
            } else if (k.plain()) try b.paste(alloc, k.text);
            return;
        }
        if (k.ctrl and k.is("l") and s.connection == .connected) {
            s.show_archived = !s.show_archived;
            return s.refreshSessions();
        }
        if (k.ctrl and k.is("n") and s.connection == .connected) {
            try s.request("session.create", .{ .title = "New PTC Session" });
            s.panel = .none;
            return;
        }
        if (k.plain() and !enter and k.text.len > 0 and k.text[0] >= ' ') return b.paste(alloc, k.text);
        const v = try b.page(s, a);
        if (v.rows.len == 0) return;
        const row = v.rows[v.selected];
        if (k.ctrl and k.is("a") and row.kind == .root and s.connection == .connected) {
            if (s.show_archived) return s.request("session.unarchive", .{ .session_id = row.id });
            return s.request("session.archive", .{ .session_id = row.id });
        }
        if (k.ctrl and k.is("r") and row.kind == .root and s.connection == .connected) {
            try b.select(alloc, row);
            b.title.clearRetainingCapacity();
            try b.title.appendSlice(alloc, row.label);
            b.editing = true;
        } else if (enter or k.is("right")) {
            if (row.kind == .summary) {
                try b.select(alloc, row);
                try b.toggle(alloc, row);
            } else if (s.connection == .connected) {
                if (!eq(u8, row.id, s.session_id)) try s.request("session.attach", .{ .session_id = row.id });
                s.panel = .none;
            }
        } else {
            var index = v.selected;
            if (k.is("home")) index = 1 else if (k.is("end")) index = v.rows.len - 1 else if (k.is("up") and index > 1) {
                index -= 1;
                if (v.rows[index].kind == .heading) index -= 1;
            } else if (k.is("down") and index + 1 < v.rows.len) {
                index += 1;
                if (v.rows[index].kind == .heading) index += 1;
            } else return;
            try b.select(alloc, v.rows[index]);
        }
    }
};
