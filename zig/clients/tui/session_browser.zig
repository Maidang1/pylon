const std = @import("std");
const j = @import("state/state_json.zig");
const State = @import("state/state.zig").State;
const Key = @import("prompt.zig").Key;
const Modal = @import("view.zig").Modal;
const content = @import("session_content.zig");
const actions = @import("session_actions.zig");
const Allocator = std.mem.Allocator;
const S = []const u8;
const text = j.text;
const eq = std.mem.eql;

pub const Kind = enum { heading, root, summary, child };
pub const Row = struct {
    kind: Kind,
    label: S,
    id: S = "",
    root: S = "",
    parent: S = "",
    inactive: bool = false,
    status: S = "",
    model: S = "",
    updated: i64 = 0,
    depth: usize = 0,
    open: bool = false,
    children: bool = false,
};
pub const Page = struct {
    rows: []const Row,
    selected: usize,
    counts: [3]usize,
    input: S,
    editing: bool,
    confirming: bool,
    field: S,
    empty: S,
    hint: S,
    extra: S,
    message: S,
    top: *usize,
    page_size: *usize,
};

pub const Browser = struct {
    query: std.ArrayList(u8) = .empty,
    title: std.ArrayList(u8) = .empty,
    selected_id: std.ArrayList(u8) = .empty,
    selected_kind: Kind = .root,
    navigating_results: bool = false,
    expanded: std.StringHashMapUnmanaged(bool) = .empty,
    editing: bool = false,
    replying: bool = false,
    confirming: bool = false,
    top: usize = 0,
    page_size: usize = 10,
    full_text: bool = false,
    search: ?*content.Search = null,
    ready: bool = false,
    due: ?std.Io.Timestamp = null,
    watch: ?content.Mode = null,
    preview_updated: i64 = 0,
    details: std.ArrayList(u8) = .empty,
    scroll: usize = 0,
    follow: bool = true,
    runs: ?actions.Runs = null,
    notice: std.ArrayList(u8) = .empty,

    pub fn deinit(b: *Browser, a: Allocator) void {
        b.query.deinit(a);
        b.title.deinit(a);
        b.selected_id.deinit(a);
        b.notice.deinit(a);
        b.details.deinit(a);
        if (b.runs) |*runs| runs.arena.deinit();
        b.clearExpansion(a);
        b.expanded.deinit(a);
        b.resetSearch();
        b.* = .{};
    }

    fn resetSearch(b: *Browser) void {
        if (b.search) |job| job.stop();
        b.search = null;
        b.ready = false;
        b.due = null;
    }

    fn queryChanged(b: *Browser, a: Allocator) void {
        b.navigating_results = false;
        b.resetSearch();
        b.clearExpansion(a);
        b.notice.clearRetainingCapacity();
        b.confirming = false;
    }

    fn needle(b: *const Browser) S {
        return std.mem.trim(u8, b.query.items, " ");
    }

    fn searching(b: *const Browser) bool {
        return b.full_text and b.needle().len > 0 and !b.ready;
    }

    // Driven only while the picker is visible. Nothing polls a closed view.
    pub fn poll(b: *Browser, s: *State, now: std.Io.Timestamp) !bool {
        if (b.searching() and s.panels.get(.sessions) != .null) {
            if (b.search) |job| {
                if (!job.done.load(.acquire)) return false;
                b.ready = true;
                return true;
            }
            if (b.due == null) b.due = now.addDuration(.fromMilliseconds(150));
            if (now.compare(.lt, b.due.?)) return false;
            b.search = content.Search.start(s.io.?, s.paths.?, s.panels.rows(.sessions), b.needle()) catch |err| {
                b.ready = true;
                s.session_browser_error = try s.a().print("Message search failed: {s}", .{@errorName(err)});
                return true;
            };
        }
        if (b.editing or b.confirming or b.runs != null or b.watch == .program or (b.query.items.len != 0 and b.watch == null) or s.connection != .connected or s.sessions_in_flight) return false;
        if (b.due != null and now.compare(.lt, b.due.?)) return false;
        b.due = now.addDuration(.fromMilliseconds(900));
        if (b.watch == .messages) {
            try s.refreshSessions();
            var arena = std.heap.ArenaAllocator.init(s.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const v = try b.page(s, a);
            if (b.target(v)) |row| {
                if (row.updated == b.preview_updated and !active(row.status)) return false;
                try b.readPreview(s, a, row);
                return true;
            }
        } else if (s.session_browser_error.len == 0) {
            for (s.panels.rows(.sessions)) |root| {
                if (active(text(root, "status"))) break;
                for (j.items(j.get(root, "children"))) |child| {
                    if (active(text(child, "status"))) break;
                } else continue;
                break;
            } else return false;
            try s.refreshSessions();
        }
        return false;
    }

    fn active(status: S) bool {
        return eq(u8, status, "running") or eq(u8, status, "queued");
    }

    pub fn select(b: *Browser, a: Allocator, row: Row) !void {
        if (row.kind == .heading) return;
        b.confirming = false;
        b.notice.clearRetainingCapacity();
        b.selected_id.clearRetainingCapacity();
        try b.selected_id.appendSlice(a, row.id);
        b.selected_kind = row.kind;
        b.navigating_results = true;
    }

    pub fn click(b: *Browser, s: *State, a: Allocator, index: usize) !void {
        if (b.runs) |*runs| {
            if (index < (try runs.filtered(a)).len) runs.selected = index;
            return;
        }
        b.confirming = false;
        const v = try b.page(s, a);
        if (!b.editing and index < v.rows.len) try b.select(s.allocator, v.rows[index]);
    }

    // Actions that span multiple frames never fall back to a nearby row if
    // the original target disappears or moves while the user is typing.
    fn target(b: *const Browser, v: Page) ?Row {
        if (v.rows.len == 0) return null;
        const row = v.rows[v.selected];
        return if (row.kind == b.selected_kind and eq(u8, b.selected_id.items, row.id)) row else null;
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

    pub fn paste(b: *Browser, a: Allocator, bytes: S) !void {
        if (!b.editing) {
            if (b.runs != null or b.watch != null) return;
            b.queryChanged(a);
        }
        const field = if (b.editing) &b.title else &b.query;
        for (bytes) |c| {
            if (c >= ' ' and c != 127) try field.append(a, c) else if (c == '\n' or c == '\t') try field.append(a, ' ');
        }
    }

    fn matches(b: *Browser, id: S, title: S, prompt: S, workspace: S) bool {
        if (b.needle().len == 0) return true;
        if (b.full_text) return b.ready and b.search != null and b.search.?.hits.contains(id);
        var words = std.mem.tokenizeScalar(u8, b.needle(), ' ');
        while (words.next()) |word| {
            for ([_]S{ title, id, prompt, workspace }) |field| {
                if (std.ascii.findIgnoreCase(field, word) != null) break;
            } else return false;
        }
        return true;
    }

    fn appendRoot(b: *Browser, a: Allocator, root: j.Value, rows: *std.ArrayList(Row), s: *State) !void {
        const id = text(root, "id");
        const title = text(root, "title");
        const prompt = text(root, "first_prompt");
        const root_matches = b.matches(id, title, prompt, s.workspace);
        const children = j.items(j.get(root, "children"));
        const filtered = b.needle().len > 0;
        const tree = try @import("panel_rows.zig").tree(a, children);
        var running: usize = 0;
        var visible: std.StringHashMapUnmanaged(void) = .empty;
        var parents: std.StringHashMapUnmanaged(void) = .empty;
        // Mark the ancestor chain of every matching child (or the current
        // attachment). Each parent keeps its own expansion state.
        var i = tree.len;
        while (i > 0) {
            i -= 1;
            const node = tree[i].row;
            const child = text(node, "session_id");
            if (eq(u8, text(node, "status"), "running")) running += 1;
            const hit = if (filtered) b.matches(child, text(node, "name"), "", s.workspace) else eq(u8, s.session_id, child) or (b.selected_kind == .child and eq(u8, b.selected_id.items, child));
            if (hit or parents.contains(child)) {
                try visible.put(a, child, {});
                try parents.put(a, text(node, "parent_session_id"), {});
            }
        }
        if (!root_matches and visible.count() == 0) return;
        const show_all = !filtered or (root_matches and !b.full_text);
        const has_children = children.len != 0 and (show_all or visible.count() != 0);
        const open = b.expanded.get(id) orelse (visible.count() != 0);
        const inactive = eq(u8, text(root, "status"), "inactive");
        try rows.append(a, .{
            .kind = .root,
            .id = id,
            .root = id,
            .inactive = inactive,
            .label = if (title.len > 0) title else if (prompt.len > 0) prompt else "(no messages)",
            .model = text(root, "model"),
            .status = text(root, "status"),
            .updated = j.int(root, "updated_at_ms"),
            .children = has_children,
            .open = open,
        });
        if (!has_children) return;
        try rows.append(a, .{ .kind = .summary, .id = id, .root = id, .children = true, .open = open, .depth = 1, .label = try a.print("{s} {d} subagent{s} · {d} running", .{
            if (open) "▾" else "▸",
            children.len,
            if (children.len == 1) "" else "s",
            running,
        }) });
        if (!open) return;
        var skip_below: ?usize = null;
        for (tree, 0..) |node, index| {
            if (skip_below) |depth| {
                if (node.depth > depth) continue;
                skip_below = null;
            }
            const child = text(node.row, "session_id");
            if (!show_all and !visible.contains(child)) continue;
            const nested = index + 1 < tree.len and tree[index + 1].depth > node.depth and (show_all or parents.contains(child));
            const expanded = b.expanded.get(child) orelse parents.contains(child);
            if (nested and !expanded) skip_below = node.depth;
            try rows.append(a, .{
                .kind = .child,
                .id = child,
                .root = id,
                .parent = text(node.row, "parent_session_id"),
                .inactive = inactive,
                .label = text(node.row, "name"),
                .depth = node.depth + 2,
                .children = nested,
                .open = expanded,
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
        for ([_]S{ "running", "idle", "inactive" }, [_]S{ "Running", "Idle", "Inactive" }, 0..) |group, name, i| {
            const start = rows.items.len;
            var matched: usize = 0;
            for (roots) |root| {
                const status = text(root, "status");
                if (!eq(u8, if (status.len == 0) "inactive" else status, group)) continue;
                counts[i] += 1;
                const before = rows.items.len;
                if (!b.searching()) try b.appendRoot(a, root, &rows, s);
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
        const cur: Row = if (rows.items.len > 0) rows.items[selected] else .{ .kind = .heading, .label = "" };
        const same = cur.kind == b.selected_kind and eq(u8, cur.id, b.selected_id.items);
        const querying = b.query.items.len > 0 and !b.navigating_results;
        const hint: S = if (b.editing)
            (if (b.replying) "Enter send   Ctrl+U clear   Esc cancel" else "Enter save   Ctrl+U clear   Esc cancel")
        else if (b.confirming)
            "y confirm archive   Esc cancel"
        else if (querying)
            "Enter/→ open   ↓ select   Ctrl+W watch   Ctrl+G switch search   Esc clear"
        else switch (cur.kind) {
            .root => if (s.show_archived) "Enter open   Ctrl+A restore   Ctrl+L active sessions   Esc back" else "Enter/→ open   Ctrl+R rename   Ctrl+X archive   Ctrl+L archived   Ctrl+N new   Esc back",
            .summary => if (cur.open) "Enter/→ collapse   Ctrl+O program   ← parent   Esc back" else "Enter/→ expand   Ctrl+O program   ← parent   Esc back",
            .child => "Enter/→ open   ← parent   Ctrl+O program   Ctrl+N new   Esc back",
            .heading => "Ctrl+N new   Ctrl+L switch archive   Esc back",
        };
        const extra: S = if (b.editing or b.confirming or querying or cur.kind == .heading) "" else if (s.show_archived)
            "Ctrl+G messages   Ctrl+W watch   Alt+→ expand"
        else if (cur.kind == .summary or cur.children)
            "Ctrl+G messages   Alt+→ expand   Space reply   Ctrl+W watch   Ctrl+F Factory"
        else
            "Ctrl+G messages   Space reply   Ctrl+W watch   Ctrl+F Factory";
        const field: S = if (b.editing)
            (if (b.replying) try a.print("Reply to {s}", .{if (same) cur.label else b.selected_id.items}) else "Rename")
        else if (b.confirming)
            try a.print("Archive {s}?", .{if (same) cur.label else b.selected_id.items})
        else if (b.full_text) "Search messages" else if (s.show_archived) "Search archived sessions" else "Search sessions";
        const message: S = if (s.connection != .connected) "Daemon disconnected" else if (s.session_browser_error.len > 0) s.session_browser_error else if ((b.editing or b.confirming) and !same)
            "Session unavailable · Esc cancel"
        else if (b.ready and b.search != null and b.search.?.failed > 0)
            try a.print("Could not read {d} session journals", .{b.search.?.failed})
        else if (b.notice.items.len > 0) b.notice.items else if (cur.kind == .child) try childDetail(s, a, cur) else "";
        return .{
            .rows = rows.items,
            .selected = selected,
            .counts = counts,
            .input = if (b.editing) b.title.items else b.query.items,
            .editing = b.editing,
            .confirming = b.confirming,
            .field = field,
            .hint = hint,
            .extra = extra,
            .message = message,
            .top = &b.top,
            .page_size = &b.page_size,
            .empty = if (s.panels.get(.sessions) == .null) "Loading sessions…" else if (b.searching()) "Searching messages…" else if (querying) "No matching sessions" else "No sessions",
        };
    }

    fn childDetail(s: *State, a: Allocator, row: Row) !S {
        for (s.panels.rows(.rlm)) |node| {
            if (!eq(u8, text(node, "session_id"), row.id)) continue;
            const detail = text(node, if (active(row.status)) "progress_note" else "result");
            const replied: S = if (j.flag(node, "replied_since_task")) "replied · " else "";
            return a.print("{s}{s}", .{ replied, if (detail.len != 0) detail else text(node, "task") });
        }
        return "";
    }

    fn readPreview(b: *Browser, s: *State, a: Allocator, row: Row) !void {
        const page_body = if (s.paths != null and s.io != null)
            content.preview(a, s.io.?, s.paths.?, row.id, row.parent, b.watch.?) catch |err| try a.print("Could not read session: {s}", .{@errorName(err)})
        else
            "Session journal unavailable";
        b.details.clearRetainingCapacity();
        try b.details.appendSlice(s.allocator, page_body);
        b.preview_updated = row.updated;
        if (b.follow) b.scroll = std.math.maxInt(usize);
    }

    pub fn render(b: *Browser, s: *State, a: Allocator) !Modal {
        if (b.runs) |*runs| {
            const matches_run = try runs.filtered(a);
            const rows = try a.alloc(S, matches_run.len);
            for (matches_run, 0..) |run, i| rows[i] = try a.print("{s} · {s} · {s}", .{ run.name, run.state, run.id });
            return .{
                .title = try a.print("Factory · {s} ({d})", .{ if (runs.all) "workspace" else runs.scope, rows.len }),
                .details = if (rows.len == 0) (if (runs.all) "No Factory runs in this workspace" else "No Factory runs for this session") else "",
                .rows = rows,
                .selected = runs.selected,
                .hint = if (runs.all) "Enter graph   → driver   Ctrl+F selected session   Esc back" else "Enter graph   → driver   Ctrl+F workspace   Esc back",
            };
        }
        const v = try b.page(s, a);
        if (!b.editing) if (b.watch) |mode| {
            const title = if (mode == .program) "Spawn program" else "Watching";
            const current = b.target(v);
            return .{
                .title = try a.print("{s} · {s}", .{ title, if (current) |row| row.label else b.selected_id.items }),
                .right_hint = if (current) |row| try a.print("{s} · read only", .{row.status}) else "Unavailable",
                .placement = .main_pane,
                .details = b.details.items,
                .scroll = &b.scroll,
                .hint = if (mode == .program) "↑/↓ scroll   Ctrl+O/Esc back" else if (s.show_archived) "↑/↓ scroll   End follow   Enter open   Esc back" else "↑/↓ scroll   End follow   Space reply   Enter open   Esc back",
            };
        };
        return .{ .title = "Sessions", .browser = v };
    }

    fn move(k: Key, index: usize, n: usize, page_size: usize, rows: ?[]const Row) usize {
        if (n == 0) return 0;
        const first: usize = if (rows == null) 0 else 1;
        const up = k.is("up") or k.is("pageup");
        const step = if (k.is("pageup") or k.is("pagedown")) page_size else 1;
        var next = if (k.is("home")) first else if (k.is("end")) n - 1 else if (up) @max(first, index -| step) else if (k.is("down") or k.is("pagedown")) @min(n - 1, index + step) else return index;
        if (rows) |list| {
            if (list[next].kind == .heading) next = if (up) next - 1 else next + 1;
        }
        return next;
    }

    fn runsKey(b: *Browser, s: *State, a: Allocator, k: Key, enter: bool) !void {
        const runs = &b.runs.?;
        if (k.is("escape") or k.is("left")) {
            runs.arena.deinit();
            b.runs = null;
            return;
        }
        if (k.ctrl and k.is("f")) {
            runs.all = !runs.all;
            runs.selected = 0;
            return;
        }
        const list = try runs.filtered(a);
        if (list.len == 0) return;
        const run = list[runs.selected];
        if (enter and s.connection == .connected) {
            return @import("state/factory.zig").manage(s, .graph, run.id);
        } else if (k.is("right") and run.driver.len > 0 and s.connection == .connected) {
            try s.request("session.attach", .{ .session_id = run.driver });
            s.panel = .none;
        } else runs.selected = move(k, runs.selected, list.len, b.page_size, null);
    }

    fn startReply(b: *Browser, s: *State, row: Row) !void {
        if (s.show_archived) return;
        if (row.kind == .child) {
            if (eq(u8, row.status, "killed") or eq(u8, row.status, "failed")) {
                b.watch = null;
                s.session_browser_error = "Task closed · cannot queue a reply";
                return;
            }
        }
        try b.select(s.allocator, row);
        b.title.clearRetainingCapacity();
        b.editing = true;
        b.replying = true;
    }

    fn submitEdit(b: *Browser, s: *State, a: Allocator) !void {
        const body = std.mem.trim(u8, b.title.items, " ");
        if (body.len == 0 or s.connection != .connected) return;
        const row = b.target(try b.page(s, a)) orelse return;
        if (b.replying) {
            s.session_browser_error = "";
            const receipt = actions.reply(s, a, row, body) catch |err| {
                if (s.session_browser_error.len == 0) s.session_browser_error = try s.a().print("Reply failed: {s}", .{@errorName(err)});
                return;
            };
            try s.refreshSessions();
            try b.notice.appendSlice(s.allocator, receipt);
            b.watch = null;
        } else {
            try s.request("session.rename", .{ .session_id = row.id, .title = body });
        }
        b.editing = false;
    }

    fn erase(b: *Browser, a: Allocator, clear: bool) void {
        if (!b.editing) b.queryChanged(a);
        const field = if (b.editing) &b.title else &b.query;
        if (clear) {
            field.clearRetainingCapacity();
        } else if (field.items.len > 0) {
            var i = field.items.len - 1;
            while (i > 0 and field.items[i] & 0xc0 == 0x80) i -= 1;
            field.shrinkRetainingCapacity(i);
        }
    }

    pub fn key(b: *Browser, s: *State, k: Key, a: Allocator) !void {
        const enter = k.is("enter") or k.is("kpenter") or k.is("return");
        const alloc = s.allocator;
        if (b.runs != null) return b.runsKey(s, a, k, enter);
        if (b.confirming) {
            b.confirming = false;
            if (k.plain() and k.is("y") and !s.show_archived and s.connection == .connected) {
                const row = b.target(try b.page(s, a)) orelse return;
                if (row.kind == .root) try s.request("session.archive", .{ .session_id = row.id });
            }
            return;
        }
        if (k.is("escape")) {
            s.session_browser_error = "";
            if (b.editing) b.editing = false else if (b.watch != null) b.watch = null else if (b.query.items.len > 0) b.erase(alloc, true) else s.panel = .none;
            return;
        }
        if (b.editing) {
            if (k.is("backspace") or (k.ctrl and k.is("u"))) return b.erase(alloc, k.ctrl);
            if (enter) return b.submitEdit(s, a);
            if (k.plain()) try b.paste(alloc, k.text);
            return;
        }
        if (b.watch) |mode| {
            if (k.is("left") or (k.ctrl and (k.is("w") or k.is("o")))) {
                b.watch = null;
            } else if (k.is("up") or k.is("pageup") or k.is("home")) {
                b.follow = false;
                b.scroll = if (k.is("home")) 0 else b.scroll -| @as(usize, if (k.is("up")) 1 else 10);
            } else if (k.is("down") or k.is("pagedown") or k.is("end")) {
                b.follow = k.is("end");
                b.scroll = if (b.follow) std.math.maxInt(usize) else b.scroll +| @as(usize, if (k.is("down")) 1 else 10);
            } else if (mode == .messages) {
                const row = b.target(try b.page(s, a)) orelse return;
                if (k.is("space")) return b.startReply(s, row);
                if (enter or k.is("right")) return attach(s, row);
            }
            return;
        }
        if (k.is("backspace") or (k.ctrl and k.is("u"))) return b.erase(alloc, k.ctrl);
        if (k.ctrl and k.is("g")) {
            b.full_text = !b.full_text;
            b.queryChanged(alloc);
            return;
        }
        if (k.ctrl and k.is("l") and s.connection == .connected) {
            s.show_archived = !s.show_archived;
            b.queryChanged(alloc);
            try s.panels.set(.sessions, .null);
            return s.refreshSessions();
        }
        if (k.ctrl and k.is("n") and s.connection == .connected) {
            try s.request("session.create", .{ .title = "New PTC Session" });
            s.panel = .none;
            return;
        }
        if (k.plain() and !enter and k.text.len > 0 and k.text[0] >= ' ') return b.paste(alloc, k.text);
        const v = try b.page(s, a);
        if (v.rows.len == 0) {
            if (k.is("left") and b.query.items.len == 0) s.panel = .none;
            return;
        }
        const row = v.rows[v.selected];
        const next = move(k, v.selected, v.rows.len, b.page_size, v.rows);
        if (next != v.selected) {
            s.session_browser_error = "";
            return b.select(alloc, v.rows[next]);
        }
        if (k.meta and k.is("right") or (row.kind == .summary and (enter or k.is("right")))) {
            if (row.children) {
                try b.select(alloc, row);
                try b.toggle(alloc, row);
            }
            return;
        }
        if (enter or k.is("right")) return attach(s, row);
        if (b.query.items.len > 0 and !b.navigating_results and !(k.ctrl and (k.is("w") or k.is("o")))) return;
        if (k.is("left")) {
            if (row.kind == .root) {
                if (row.open) try b.toggle(alloc, row) else s.panel = .none;
            } else return b.select(alloc, parent(v, row));
            return;
        }
        s.session_browser_error = "";
        if (k.ctrl and (k.is("a") or k.is("x")) and row.kind == .root and s.connection == .connected) {
            if (s.show_archived) {
                if (k.is("a")) try s.request("session.unarchive", .{ .session_id = row.id });
                return;
            }
            try b.select(alloc, row);
            b.confirming = true;
        } else if (k.ctrl and k.is("r") and row.kind == .root and s.connection == .connected) {
            try b.select(alloc, row);
            b.title.clearRetainingCapacity();
            try b.title.appendSlice(alloc, row.label);
            b.replying = false;
            b.editing = true;
        } else if (k.ctrl and k.is("f") and s.connection == .connected) {
            try b.select(alloc, row);
            b.runs = actions.Runs.load(s, a, row.root) catch |err| {
                s.session_browser_error = try s.a().print("Factory: {s}", .{@errorName(err)});
                return;
            };
        } else if (k.ctrl and (k.is("w") or k.is("o"))) {
            const program = k.is("o");
            const target_row = if (row.kind == .summary or (program and row.kind == .child)) parent(v, row) else row;
            try b.select(alloc, if (program) row else target_row);
            b.watch = if (program) .program else .messages;
            b.follow = !program;
            b.scroll = 0;
            b.due = null;
            try b.readPreview(s, a, target_row);
        } else if (k.is("space")) {
            try b.startReply(s, if (row.kind == .summary) parent(v, row) else row);
        }
    }

    fn parent(v: Page, row: Row) Row {
        const id = if (row.kind == .summary) row.id else row.parent;
        for (v.rows[0..v.selected]) |candidate| {
            if ((candidate.kind == .root or candidate.kind == .child) and eq(u8, id, candidate.id)) return candidate;
        }
        return row;
    }

    fn attach(s: *State, row: Row) !void {
        if (s.connection != .connected) return;
        if (!eq(u8, row.id, s.session_id)) try s.request("session.attach", .{ .session_id = row.id });
        s.panel = .none;
    }
};

test "agents expand selected levels independently and keep match ancestors" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = State.init(t.allocator);
    defer s.deinit();
    s.session_id = "root";
    s.panel = .sessions;
    var b: Browser = .{};
    defer b.deinit(t.allocator);
    const rows = try std.json.parseFromSliceLeaky(j.Value, a,
        \\{"sessions":[{"id":"root","status":"idle","title":"Root","children":[
        \\{"session_id":"parent","parent_session_id":"root","name":"Research"},
        \\{"session_id":"leaf","parent_session_id":"parent","name":"Deep check"},
        \\{"session_id":"other","parent_session_id":"root","name":"Unrelated"}]}]}
    , .{});
    try s.panels.set(.sessions, rows);
    const expand: Key = .{ .name = "right", .meta = true };
    try b.key(&s, expand, a);
    try t.expectEqual(5, (try b.page(&s, a)).rows.len);
    try b.key(&s, .{ .name = "down" }, a);
    try b.key(&s, .{ .name = "down" }, a);
    try b.key(&s, expand, a);
    try t.expectEqualStrings("leaf", (try b.page(&s, a)).rows[4].id);
    try b.key(&s, expand, a);
    try t.expectEqualStrings("other", (try b.page(&s, a)).rows[4].id);
    try b.paste(t.allocator, "deep check");
    const filtered = try b.page(&s, a);
    try t.expectEqual(5, filtered.rows.len);
    try t.expectEqualStrings("parent", filtered.rows[3].id);
    try t.expectEqualStrings("leaf", filtered.rows[4].id);
    try b.key(&s, .{ .name = "escape" }, a);
    try t.expectEqual(.sessions, s.panel);
    try b.key(&s, .{ .name = "left" }, a);
    try t.expectEqualStrings("root", b.selected_id.items);
    try t.expectEqual(0, s.outbound.items.len);
}

test "agents archive is root-only, confirmed and bound to the original selection" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = State.init(t.allocator);
    defer s.deinit();
    s.connection = .connected;
    s.panel = .sessions;
    var b: Browser = .{};
    defer b.deinit(t.allocator);
    const initial = try std.json.parseFromSliceLeaky(j.Value, a,
        \\{"sessions":[{"id":"first","status":"idle","children":[{"session_id":"c","parent_session_id":"first","name":"task"}]}]}
    , .{});
    try s.panels.set(.sessions, initial);
    const archive: Key = .{ .name = "x", .ctrl = true };
    try b.key(&s, .{ .name = "right", .meta = true }, a);
    try b.key(&s, .{ .name = "end" }, a);
    try b.key(&s, archive, a);
    try t.expect(!b.confirming);
    try b.key(&s, .{ .name = "home" }, a);
    try b.key(&s, archive, a);
    try t.expect(b.confirming);
    try b.key(&s, .{ .name = "escape" }, a);
    try b.key(&s, .{ .name = "a", .ctrl = true }, a);
    try t.expect(b.confirming);
    try s.panels.set(.sessions, try std.json.parseFromSliceLeaky(j.Value, a,
        \\{"sessions":[{"id":"replacement","status":"idle"}]}
    , .{}));
    try b.key(&s, .{ .name = "y" }, a);
    try t.expectEqual(0, s.outbound.items.len);
    try b.key(&s, archive, a);
    try b.key(&s, .{ .name = "y" }, a);
    try t.expect(std.mem.indexOf(u8, s.outbound.items, "session.archive") != null);
    try t.expect(std.mem.indexOf(u8, s.outbound.items, "replacement") != null);
    try t.expect(std.mem.indexOf(u8, s.outbound.items, "delete") == null);
}

test "session browser deduplicates in-flight background and tree refreshes until reply or error" {
    const t = std.testing;
    var s = State.init(t.allocator);
    defer s.deinit();
    s.connection = .connected;
    s.session_attached = true;
    s.session_id = "root";
    s.panel = .sessions;
    var b: Browser = .{};
    defer b.deinit(t.allocator);

    try s.panels.set(.sessions, try std.json.parseFromSliceLeaky(j.Value, s.a(),
        \\{"sessions":[{"id":"root","status":"running"}]}
    , .{}));
    try s.refreshSessions();
    try t.expect(s.sessions_in_flight);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, s.outbound.items, "session.list"));

    // rlm.tree_update and Browser.poll do not enqueue duplicate session.list while in flight.
    _ = try s.applyLine("{\"type\":\"rlm.tree_update\",\"session_id\":\"root\",\"payload\":{\"nodes\":[]}}");
    const t0 = std.Io.Timestamp.fromNanoseconds(1_000_000_000);
    try t.expect(!try b.poll(&s, t0));
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, s.outbound.items, "session.list"));

    // session.list_result clears in_flight and lets Browser.poll resume after its interval.
    _ = try s.applyLine("{\"type\":\"session.list_result\",\"payload\":{\"sessions\":[{\"id\":\"root\",\"status\":\"running\"}]}}");
    try t.expect(!s.sessions_in_flight);
    const t1 = t0.addDuration(.fromMilliseconds(1000));
    try t.expect(!try b.poll(&s, t1));
    try t.expect(s.sessions_in_flight);
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, s.outbound.items, "session.list"));

    // session.list failed also clears in_flight so polling / retries are not wedged.
    _ = try s.applyLine("{\"type\":\"error\",\"seq\":0,\"payload\":{\"message\":\"session.list failed: Boom\"}}");
    try t.expect(!s.sessions_in_flight);
    try t.expectEqualStrings("session.list failed: Boom", s.session_browser_error);
}
