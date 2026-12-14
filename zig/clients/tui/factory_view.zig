//! Read-only Factory inspector. Live reports and on-demand templates share a run ID.
//! The UI keeps selectors, never slices borrowed from a previous refresh.
const std = @import("std");
const j = @import("state/state_json.zig");
const Modal = @import("view.zig").Modal;
const Key = @import("keybindings.zig").Key;
const diagram = @import("factory_diagram.zig");
const files = @import("factory_files.zig");
const markdown = @import("factory_markdown.zig");
const Allocator = std.mem.Allocator;
const Value = j.Value;
const S = []const u8;
const text = j.text;
const get = j.get;
const items = j.items;
const clean = files.clean;

fn eq(a: S, b: S) bool {
    return std.mem.eql(u8, a, b);
}

fn first(a: S, b: S) S {
    return if (a.len > 0) a else b;
}

pub fn name(a: Allocator, run: Value) !S {
    return clean(a, first(text(run, "name"), first(text(run, "spec_id"), text(run, "path"))), false);
}

fn live(run: Value) bool {
    return eq(text(run, "state"), "running") or eq(text(run, "state"), "stopping");
}

fn status(run: Value, row: Value) S {
    const value = text(row, "status");
    if (!live(run) and eq(value, "active")) return "interrupted";
    return first(value, "pending");
}

fn mark(state: S) S {
    if (eq(state, "active")) return "●";
    if (eq(state, "failed")) return "✗";
    if (eq(state, "done")) return "✓";
    if (eq(state, "skipped")) return "–";
    if (eq(state, "interrupted") or eq(state, "cancelled")) return "■";
    return "○";
}

fn json(a: Allocator, value: Value) !S {
    return std.json.Stringify.valueAlloc(a, value, .{});
}

fn duration(a: Allocator, ms: i64) !S {
    if (ms < 1000) return a.print("{d}ms", .{ms});
    if (ms < 60000) return a.print("{d}.{d}s", .{ @divTrunc(ms, 1000), @mod(@divTrunc(ms, 100), 10) });
    return a.print("{d}m {d}s", .{ @divTrunc(ms, 60000), @mod(@divTrunc(ms, 1000), 60) });
}

fn counter(a: Allocator, used: i64, limits: Value, key: S) !S {
    return if (get(limits, key) == .integer) a.print("{d}/{d}", .{ used, j.int(limits, key) }) else a.print("{d}", .{used});
}

fn sources(a: Allocator, value: Value, separator: S) !S {
    if (value == .string) return value.string;
    var out: std.Io.Writer.Allocating = .init(a);
    for (items(value)) |v| if (v == .string) {
        if (out.written().len != 0) try out.writer.writeAll(separator);
        try out.writer.writeAll(v.string);
    };
    return out.written();
}

fn sourceContains(source: Value, id: S) bool {
    if (source == .string) return eq(source.string, id);
    for (items(source)) |v| if (v == .string and eq(v.string, id)) return true;
    return false;
}

fn edgeText(a: Allocator, edge: Value) !S {
    const from = get(edge, "from");
    const guard = get(edge, "when");
    var buf: std.Io.Writer.Allocating = .init(a);
    const w = &buf.writer;
    try w.print("{s} → {s}", .{ try sources(a, from, " + "), text(edge, "to") });
    if (from == .array) try w.writeAll("  [join]");
    if (guard == .object) {
        const op = text(guard, "op");
        const path = text(guard, "path");
        try w.print("  if {s}", .{text(guard, "output")});
        if (path.len > 0) try w.print(".{s}", .{path});
        const symbol = for ([_][2]S{ .{ "eq", "==" }, .{ "ne", "!=" }, .{ "lt", "<" }, .{ "lte", "<=" }, .{ "gt", ">" }, .{ "gte", ">=" } }) |pair| {
            if (eq(op, pair[0])) break pair[1];
        } else op;
        try w.print(" {s}", .{symbol});
        if (!eq(op, "exists")) try w.print(" {s}", .{try json(a, get(guard, "value"))});
    }
    return buf.written();
}

const Node = struct {
    id: S,
    spec: Value,
    row: Value,

    fn occupancy(n: Node, a: Allocator, run: Value) !S {
        if (!live(run)) return "";
        var running: usize = 0;
        var queued: usize = 0;
        for (items(get(n.row, "instances"))) |item| {
            if (eq(text(item, "status"), "active")) running += 1;
            if (eq(text(item, "status"), "pending")) queued += 1;
        }
        if (running + queued == 0) return "";
        return a.print("{d} run · {d} queued", .{ running, queued });
    }

    fn children(n: Node, a: Allocator, run: Value) ![]const S {
        const instances = get(n.row, "instances");
        var labels: std.ArrayList(S) = .empty;
        const entry = @max(1, j.int(n.row, "entries_used")) - 1;
        for (if (instances == .array) items(instances) else &[_]Value{n.row}, 0..) |item, i| {
            const session = text(item, "session_id");
            if (session.len == 0) continue;
            try labels.append(a, try a.print("↳ #{d} · e{d} {s} {s}", .{ i, entry, mark(status(run, item)), session }));
        }
        return labels.items;
    }
};

const Graph = struct {
    run: Value,
    states: Value,
    specs: []const Value,
    edges: []const Value,
    events: []const Value,

    fn init(run: Value) Graph {
        const machine = get(run, "machine");
        return .{
            .run = run,
            .states = get(get(run, "report"), "states"),
            .specs = items(get(machine, "states")),
            .edges = items(get(machine, "transitions")),
            .events = items(get(run, "events")),
        };
    }

    fn count(g: Graph) usize {
        if (g.specs.len > 0) return g.specs.len;
        return if (g.states == .object) g.states.object.count() else 0;
    }

    fn node(g: Graph, index: usize) Node {
        // Pre-graph records still have ordered report states and dependencies.
        const spec = if (g.specs.len > 0) g.specs[index] else Value.null;
        const id = if (spec == .null) g.states.object.keys()[index] else text(spec, "id");
        return .{ .id = id, .spec = spec, .row = get(g.states, id) };
    }

    fn line(g: Graph, a: Allocator, n: Node) !S {
        var incoming: std.Io.Writer.Allocating = .init(a);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        if (j.flag(n.spec, "entry")) try incoming.writer.writeAll("Start");
        for (g.edges) |edge| {
            if (!eq(text(edge, "to"), n.id)) continue;
            const source = try sources(a, get(edge, "from"), " + ");
            if ((try seen.getOrPut(a, source)).found_existing) continue;
            if (incoming.written().len > 0) try incoming.writer.writeAll(" | ");
            try incoming.writer.writeAll(source);
        }
        const deps = if (incoming.written().len > 0) incoming.written() else try sources(a, get(get(g.run, "dependencies"), n.id), " + ");
        const state = status(g.run, n.row);
        var out: std.Io.Writer.Allocating = .init(a);
        try out.writer.print("{s}  {s} → {s}  {s}", .{ mark(state), first(deps, "Start"), n.id, state });
        if (get(n.row, "instances") == .array) {
            const rows = items(get(n.row, "instances"));
            var done: usize = 0;
            for (rows) |item| if (eq(text(item, "status"), "done")) {
                done += 1;
            };
            try out.writer.print("  foreach {d}/{d}", .{ done, rows.len });
            const occupancy = try n.occupancy(a, g.run);
            if (occupancy.len > 0) try out.writer.print("  {s}", .{occupancy});
        }
        if (j.int(n.row, "entries_used") > 1) try out.writer.print("  ×{d}", .{j.int(n.row, "entries_used")});
        return clean(a, out.written(), false);
    }

    fn stats(g: Graph, a: Allocator, w: *std.Io.Writer) !void {
        const limits = get(get(g.run, "machine"), "run");
        const report = get(g.run, "report");
        const reason = first(text(g.run, "reason"), text(report, "reason"));
        if (reason.len > 0) try w.print("⚠ {s}\n", .{reason});
        var active: std.Io.Writer.Allocating = .init(a);
        var running: i64 = 0;
        if (live(g.run)) for (0..g.count()) |i| {
            const n = g.node(i);
            const instances = get(n.row, "instances");
            const before = running;
            for (if (instances == .array) items(instances) else &[_]Value{n.row}) |row| {
                if (eq(text(row, "status"), "active")) running += 1;
            }
            if (running == before) continue;
            if (before > 0) try active.writer.writeAll(", ");
            try active.writer.writeAll(n.id);
            if (running - before > 1) try active.writer.print(" ×{d}", .{running - before});
        };
        const elapsed = try duration(a, j.int(g.run, "elapsed_ms"));
        if (get(limits, "budget_ms") == .integer) {
            try w.print("Budget {s}/{s}", .{ elapsed, try duration(a, j.int(limits, "budget_ms")) });
        } else try w.print("Elapsed {s}", .{elapsed});
        try w.print(" · {s} parallel · {d} settled · {s} children · {s} transitions\nActive · {s}", .{
            try counter(a, running, limits, "max_parallel"),                   j.int(g.run, "settled"),
            try counter(a, j.int(report, "children"), limits, "max_children"), try counter(a, j.int(report, "transitions"), limits, "max_transitions"),
            first(active.written(), "none"),
        });
    }

    fn recent(g: Graph, a: Allocator) !std.StringHashMapUnmanaged(i64) {
        // A pair of states can have several guards. Include the predicate
        // (and JSON type of its value) when matching the latest fired edge.
        var fired: std.StringHashMapUnmanaged(i64) = .empty;
        var i = g.events.len;
        while (i > 0 and fired.count() < 10) {
            i -= 1;
            const event = g.events[i];
            if (!eq(text(event, "kind"), "transition_fired")) continue;
            const entry = try fired.getOrPut(a, try edgeText(a, event));
            if (!entry.found_existing) entry.value_ptr.* = j.int(event, "seq");
        }
        return fired;
    }

    fn drawing(g: Graph, a: Allocator, width: usize, selected_index: usize) !?diagram.Drawing {
        if (width < 64 or g.specs.len == 0) return null;
        var indices: std.StringHashMapUnmanaged(usize) = .empty;
        const nodes = try a.alloc(diagram.Node, g.count());
        for (nodes, 0..) |*box, i| {
            const n = g.node(i);
            try indices.put(a, n.id, i);
            const state = status(g.run, n.row);
            const kind = first(text(n.spec, "kind"), "agent");
            const instances = get(n.row, "instances");
            const occupancy = try n.occupancy(a, g.run);
            const detail = if (occupancy.len > 0)
                try a.print("{s} · {s}", .{ state, occupancy })
            else if (instances == .array)
                try a.print("{s} · {d} items", .{ state, items(instances).len })
            else
                try a.print("{s} · {s}", .{ state, kind });
            box.* = .{ .id = n.id, .entry = j.flag(n.spec, "entry"), .detail = detail, .glyph = mark(state), .children = try n.children(a, g.run) };
        }
        const fired = try g.recent(a);
        var connections: std.ArrayList(diagram.Edge) = .empty;
        for (g.edges) |edge| {
            const to = indices.get(text(edge, "to")) orelse continue;
            const from = get(edge, "from");
            const guard = get(edge, "when");
            const label = if (from == .array) "join" else if (eq(text(guard, "op"), "eq"))
                try json(a, get(guard, "value"))
            else
                text(guard, "op");
            const hit = fired.contains(try edgeText(a, edge));
            for (if (from == .array) items(from) else &[_]Value{from}) |source| {
                if (source != .string) continue;
                const idx = indices.get(source.string) orelse continue;
                try connections.append(a, .{ .from = idx, .to = to, .label = label, .fired = hit });
            }
        }
        // Leave the native modal's outer margin and text padding untouched.
        return diagram.draw(a, width - 8, nodes, connections.items, selected_index);
    }

    fn links(g: Graph, a: Allocator, w: *std.Io.Writer, n: Node) !void {
        const deps = try sources(a, get(get(g.run, "dependencies"), n.id), ", ");
        if (deps.len != 0) try w.print("\nDepends on · {s}", .{deps});
        const fired = try g.recent(a);
        for (g.edges) |edge| {
            const outgoing = sourceContains(get(edge, "from"), n.id);
            if (!outgoing and !eq(text(edge, "to"), n.id)) continue;
            const label = try edgeText(a, edge);
            try w.print("\n  {s} {s}", .{ if (outgoing) "↳" else "↱", label });
            if (fired.get(label)) |seq| try w.print("  ✓ fired #{d}", .{seq});
        }
    }
};

fn message(a: Allocator, row: Value) !S {
    const outputs = get(row, "outputs");
    if (outputs == .object and outputs.object.count() != 0) return json(a, outputs);
    return text(row, "result");
}

pub fn summary(a: Allocator, run: Value) !S {
    if (run == .null) return "No runs. Press m to browse machines or use /factory start NAME.";
    const g = Graph.init(run);
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try g.stats(a, w);
    try w.print("\nRun {s}\nSession {s}", .{ text(run, "run_id"), text(run, "session_id") });
    const path = text(run, "path");
    if (path.len > 0 and !eq(path, try name(a, run))) try w.print("\nPath: {s}", .{path});
    for (0..g.count()) |i| {
        const n = g.node(i);
        try w.print("\n{s}", .{try g.line(a, n)});
        const err = text(n.row, "error");
        if (err.len != 0) {
            try w.print("\nerror: {s}", .{err});
        } else {
            const value = try message(a, n.row);
            if (value.len > 0) {
                const line = std.mem.sliceTo(value, '\n');
                var end = @min(140, line.len);
                while (end < line.len and line[end] & 0xc0 == 0x80) end -= 1;
                try w.print("\n  {s}{s}", .{ line[0..end], if (end < value.len) "…  (g to inspect)" else "" });
            }
        }
    }
    return clean(a, out.written(), true);
}

fn eventNode(event: Value) S {
    return first(text(event, "node"), text(event, "to"));
}

fn eventLabel(a: Allocator, event: Value) !S {
    const kind = text(event, "kind");
    const target = if (eq(kind, "transition_fired")) try edgeText(a, event) else first(text(event, "node"), text(event, "milestone"));
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.print("#{d}  {s}  {s}", .{ j.int(event, "seq"), kind, target });
    if (get(event, "instance") == .integer) try out.writer.print("[{d}]", .{j.int(event, "instance")});
    if (text(event, "status").len != 0) try out.writer.print(" · {s}", .{text(event, "status")});
    return clean(a, out.written(), false);
}

fn eventDocument(a: Allocator, event: Value) !S {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.print("{s}\nStage · {s}", .{ try eventLabel(a, event), text(event, "stage") });
    for ([_]S{ "entry", "instance", "attempt" }) |field| {
        if (get(event, field) == .integer) try w.print(" · {s} {d}", .{ field, j.int(event, field) });
    }
    if (text(event, "child_id").len > 0) try w.print("\nChild · {s}", .{text(event, "child_id")});
    for ([_]S{ "error", "detail", "answer" }) |field| {
        if (text(event, field).len > 0) try w.print("\n{s}: {s}", .{ field, text(event, field) });
    }
    return clean(a, out.written(), true);
}

fn describe(w: *std.Io.Writer, run: Value, n: Node) !void {
    const kind = text(n.spec, "kind");
    try w.print("{s}  {s} · {s}", .{ mark(status(run, n.row)), n.id, status(run, n.row) });
    if (kind.len > 0) try w.print(" · {s}", .{kind});
    const label = first(text(n.spec, "python"), text(n.spec, "subagent"));
    if (label.len > 0 and !eq(label, n.id)) try w.print(" · {s}", .{label});
    if (j.flag(n.spec, "entry")) try w.writeAll(" · entry");
    if (get(n.spec, "max_entries") == .integer) try w.print(" · entries {d}/{d}", .{ j.int(n.row, "entries_used"), j.int(n.spec, "max_entries") });
    if (j.int(n.spec, "retries") > 0) try w.print(" · retries {d}", .{j.int(n.spec, "retries")});
    const each = get(n.spec, "foreach");
    if (each == .object) {
        try w.print("\nForeach · {s} · max {d}", .{ text(each, "over"), j.int(each, "max") });
        const expansion = get(n.row, "foreach");
        if (expansion == .object) try w.print(" · {d} items · {d} truncated", .{ j.int(expansion, "total"), j.int(expansion, "truncated") });
    }
}

fn record(a: Allocator, w: *std.Io.Writer, run: Value, row: Value, width: usize) !void {
    if (j.int(row, "attempt") > 0) try w.print(" · attempt {d}", .{j.int(row, "attempt")});
    if (text(row, "session_id").len > 0) try w.print("\nSession {s}", .{text(row, "session_id")});
    if (text(row, "error").len > 0) try w.print("\nerror: {s}", .{text(row, "error")});
    const outputs = get(row, "outputs");
    if (outputs == .object and outputs.object.count() > 0) {
        try w.writeAll("\nOutputs");
        var it = outputs.object.iterator();
        while (it.next()) |entry| {
            const value = entry.value_ptr.*;
            try w.print("\n  {s} = {s}", .{ entry.key_ptr.*, if (value == .string) value.string else try json(a, value) });
        }
    }
    const result = text(row, "result");
    if (result.len > 0) try w.print("\nResult\n{s}", .{try markdown.render(a, try clean(a, result, true), width)});
    for (items(get(row, "attempts")), 1..) |attempt, i| {
        const err = text(attempt, "error");
        const detail = if (err.len > 0) err else try markdown.render(a, try clean(a, text(attempt, "result"), true), width);
        try w.print("\nPrevious attempt {d} · {s}\n{s}", .{ i, status(run, attempt), detail });
    }
}

const Page = enum { runs, graph, node, events };

pub const Inspector = struct {
    page: Page = .runs,
    event_origin: Page = .runs,
    node_index: usize = 0,
    // Zero selects the aggregate. Foreach instances occupy positions 1..N.
    instance: usize = 0,
    // A null selector follows the head of the newest-first event window.
    event_seq: ?i64 = null,
    browser: files.Browser = .{},
    diagram_width: usize = 0,
    diagram_line: usize = 0,

    pub fn showing(self: Inspector) bool {
        return self.page != .runs;
    }

    pub fn sync(self: *Inspector, run: Value, graph_reply: bool) void {
        if (graph_reply) self.* = .{ .page = .graph };
        const g = Graph.init(run);
        if (g.count() == 0) {
            self.browser = .{};
            self.instance = 0;
        }
        self.node_index = @min(self.node_index, g.count() -| 1);
        if (g.count() > 0) self.instance = @min(self.instance, items(get(g.node(self.node_index).row, "instances")).len);
    }

    fn eventIndex(self: Inspector, events: []const Value) usize {
        const seq = self.event_seq orelse return 0;
        for (events, 0..) |event, i| if (j.int(event, "seq") == seq) return events.len - 1 - i;
        return events.len -| 1;
    }

    pub fn select(self: *Inspector, run: Value, index: usize) void {
        if (self.browser.open) {
            self.browser.select(index);
            return;
        }
        const g = Graph.init(run);
        if (self.page == .events and index < g.events.len) {
            self.event_seq = if (index == 0) null else j.int(g.events[g.events.len - 1 - index], "seq");
        } else if (self.page == .graph and index < g.count()) {
            self.node_index = index;
            self.instance = 0;
            self.diagram_width = 0;
        }
    }

    fn selected(self: Inspector, n: Node) Value {
        return if (self.instance == 0) n.row else items(get(n.row, "instances"))[self.instance - 1];
    }

    pub fn child(self: Inspector, run: Value) S {
        const g = Graph.init(run);
        if (self.page != .node or g.count() == 0) return "";
        return text(self.selected(g.node(self.node_index)), "session_id");
    }

    pub fn key(self: *Inspector, run: Value, k: Key, enter: bool, scroll: *usize) void {
        const g = Graph.init(run);
        if (self.browser.open) {
            if (k.is("g") or k.is("l") or k.is("e")) {
                self.browser = .{};
            } else return self.browser.key(k, enter, scroll);
        }
        if ((self.page == .node and (enter or k.is("f"))) or (self.page == .graph and k.is("f"))) {
            if (g.count() == 0) return;
            self.browser = .{ .open = true, .return_scroll = scroll.* };
            scroll.* = 0;
            return;
        }
        if (k.is("escape")) {
            self.page = switch (self.page) {
                .events => self.event_origin,
                .node => .graph,
                else => .runs,
            };
        } else if (k.is("l")) {
            self.page = .runs;
        } else if (k.is("g")) {
            self.page = .graph;
        } else if (k.is("e")) {
            if (self.page != .events) self.event_origin = self.page;
            self.page = .events;
            self.event_seq = null;
        } else if (k.is("n") or (enter and (self.page == .graph or self.page == .events))) {
            if (g.count() == 0) return;
            if (self.page == .events) {
                if (g.events.len == 0) return;
                const event = g.events[g.events.len - 1 - self.eventIndex(g.events)];
                self.node_index = for (0..g.count()) |i| {
                    if (eq(eventNode(event), g.node(i).id)) break i;
                } else return;
                const row = g.node(self.node_index).row;
                const instance: usize = @intCast(@max(0, j.int(event, "instance")));
                self.instance = if (get(event, "instance") == .integer and instance < items(get(row, "instances")).len) instance + 1 else 0;
            }
            self.page = .node;
        } else if (self.page == .node and (k.is("left") or k.is("right")) and g.count() != 0) {
            const count = 1 + items(get(g.node(self.node_index).row, "instances")).len;
            self.instance = (self.instance + if (k.is("left")) count - 1 else @as(usize, 1)) % count;
        } else if (self.page == .node) {
            if (k.is("up")) scroll.* -|= 1 else if (k.is("down")) scroll.* +|= 1 else if (k.is("home")) scroll.* = 0 else if (k.is("end")) scroll.* = std.math.maxInt(usize);
            return;
        } else if (k.is("up") or k.is("down") or k.is("home") or k.is("end")) {
            const events = self.page == .events;
            const count = if (events) g.events.len else g.count();
            if (count == 0) return;
            const idx = if (events) self.eventIndex(g.events) else self.node_index;
            self.select(run, if (k.is("home")) 0 else if (k.is("end")) count - 1 else if (k.is("up")) idx -| 1 else @min(count - 1, idx + 1));
        } else return;
        if (self.page == .graph) self.diagram_width = 0;
        scroll.* = 0;
    }

    pub fn renderFiles(self: *Inspector, a: Allocator, run: Value, documents: Value, width: usize, scroll: *usize) !Modal {
        const g = Graph.init(run);
        const n = g.node(self.node_index);
        const item = self.selected(n);
        var modal = try self.browser.render(a, documents, n.id, item, status(run, item), width, scroll);
        if (self.instance > 0) modal.title = try a.print("{s} · [{d}]", .{ modal.title, self.instance - 1 });
        return modal;
    }

    pub fn render(self: *Inspector, a: Allocator, run: Value, width: usize, scroll: *usize) !Modal {
        const g = Graph.init(run);
        var modal: Modal = .{
            .placement = .main_pane,
            .title = try a.print("Factory · {s} · {s} · {s}", .{ @tagName(self.page), try name(a, run), text(run, "state") }),
            .rows_first = true,
            .max_rows = 8,
            .scroll = scroll,
            .hint = "g graph · e events · Esc back",
        };
        if (self.page == .events) {
            if (g.events.len == 0) {
                modal.details = "No events recorded yet.";
                return modal;
            }
            const rows = try a.alloc(S, g.events.len);
            for (g.events, 0..) |event, i| rows[rows.len - i - 1] = try eventLabel(a, event);
            modal.rows = rows;
            modal.selected = self.eventIndex(g.events);
            const current = g.events[g.events.len - 1 - modal.selected];
            modal.details = try eventDocument(a, current);
            modal.right_hint = try a.print("{d} events · {s}", .{ rows.len, if (self.event_seq == null) "latest" else "pinned" });
            modal.hint = if (eventNode(current).len == 0)
                "↑↓ events · Home latest · g graph · Esc back"
            else if (width < 85)
                "↑↓ events · Home latest · Enter node · Esc back"
            else
                "↑/↓ events · Home latest · Enter current node · PgUp/Dn scroll · g graph · Esc back";
            return modal;
        }
        var buf: std.Io.Writer.Allocating = .init(a);
        const w = &buf.writer;
        if (g.count() == 0) {
            try g.stats(a, w);
            try w.writeAll(if (live(run)) "\nWaiting for the first machine snapshot." else "\nNo node data recorded.");
        } else {
            const n = g.node(self.node_index);
            if (self.page == .graph) {
                const rows = try a.alloc(S, g.count());
                for (rows, 0..) |*row, i| row.* = try g.line(a, g.node(i));
                modal.rows = rows;
                modal.selected = self.node_index;
                if (try g.drawing(a, width, self.node_index)) |picture| {
                    modal.max_rows = 3;
                    try w.print("{s}\n", .{picture.text});
                    if (self.diagram_width != width or self.diagram_line != picture.selected_line) scroll.* = picture.selected_line -| 3;
                    self.diagram_line = picture.selected_line;
                } else if (self.diagram_width != width) scroll.* = 0;
                self.diagram_width = width;
                try g.stats(a, w);
                modal.right_hint = try a.print("Node {d}/{d}", .{ self.node_index + 1, rows.len });
                modal.hint = if (width < 84) "↑↓ nodes · Enter inspect · f files · e events · Esc" else "↑/↓ nodes · Enter inspect · f files · e events · PgUp/Dn scroll · l runs · Esc back";
                try w.writeAll("\n\n");
                try describe(w, run, n);
                try g.links(a, w, n);
                if (text(n.row, "error").len > 0) try w.print("\nerror: {s}", .{text(n.row, "error")});
            } else {
                try describe(w, run, n);
                const instances = items(get(n.row, "instances"));
                if (instances.len > 0) {
                    if (self.instance == 0) try w.writeAll("\nAll instances") else try w.print("\nInstance [{d}] · {s}", .{ self.instance - 1, status(run, self.selected(n)) });
                }
                try record(a, w, run, self.selected(n), width);
                if (self.instance == 0) {
                    for (instances, 0..) |item, i| try w.print("\n  [{d}] {s}  {s}", .{ i, status(run, item), text(item, "error") });
                    for (items(get(n.row, "history")), 1..) |previous, i| {
                        try w.print("\n\nPrevious entry {d} · {s}", .{ i, status(run, previous) });
                        try record(a, w, run, previous, width);
                    }
                }
                try g.links(a, w, n);
                modal.hint = try a.print("Enter files · {s}{s}↑↓ scroll · e events · Esc graph", .{
                    if (instances.len > 0) "←/→ instance · " else "",
                    if (self.child(run).len > 0) "o child · " else "",
                });
            }
        }
        modal.details = try clean(a, buf.written(), true);
        return modal;
    }
};

test "Factory graph uses committed state, actual fan-out and exact guard identity" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = try std.json.parseFromSliceLeaky(Value, a,
        \\{"run_id":"r","state":"running","name":"Review","elapsed_ms":1250,"settled":2,
        \\ "machine":{"run":{"max_parallel":4,"budget_ms":60000,"max_transitions":5,"max_children":6},
        \\ "states":[{"id":"pick","kind":"python","python":"choose.py:main","entry":true,"max_entries":3},
        \\ {"id":"review","kind":"agent","foreach":{"over":"item","max":3}},{"id":"join"}],
        \\ "transitions":[{"from":"pick","to":"review","when":{"output":"result","path":"ok","op":"eq","value":true}},
        \\ {"from":"pick","to":"review","when":{"output":"result","path":"ok","op":"eq","value":false}},
        \\ {"from":["pick","review"],"to":"join"}]},
        \\ "dependencies":{"review":["pick"],"join":["pick","review"]},
        \\ "report":{"children":3,"transitions":1,"states":{"pick":{"status":"done","entries_used":2,
        \\ "history":[{"status":"done","outputs":{"result":{"ok":false}}}],"outputs":{"result":{"ok":true}}},
        \\ "review":{"status":"active","foreach":{"total":7,"truncated":4},"instances":[
        \\ {"status":"done","outputs":{"summary":"all good"},"session_id":"child"},
        \\ {"status":"active","attempt":2,"attempts":[{"status":"failed","error":"bad data"}]},
        \\ {"status":"active"}]},"join":{"status":"pending"}}},
        \\ "events":[{"seq":12,"kind":"transition_fired","from":"pick","to":"review",
        \\ "when":{"path":"ok","op":"eq","value":true,"output":"result"}},
        \\ {"seq":13,"kind":"spawned","node":"review","entry":0,"instance":1,"attempt":2,"stage":"recorded"}]}
    , .{});
    var inspector: Inspector = .{};
    var scroll: usize = 0;
    inspector.sync(run, true);
    const graph = try inspector.render(a, run, 100, &scroll);
    try t.expect(std.mem.indexOf(u8, graph.details, "╔") != null);
    try t.expect(std.mem.indexOf(u8, graph.details, "▸✓ pick") != null);
    try t.expectEqualStrings("✓  Start → pick  done  ×2", graph.rows[0]);
    try t.expectEqualStrings("●  pick → review  active  foreach 1/3  2 run · 0 queued", graph.rows[1]);
    try t.expect(std.mem.indexOf(u8, graph.details, "↳ #0 · e0 ✓ child") != null);
    try t.expect(std.mem.indexOf(u8, graph.details, "active · 2 run · 0 queued") != null);
    try t.expectEqual(1, std.mem.count(u8, graph.details, "↳ #"));
    try t.expectEqualStrings("○  pick + review → join  pending", graph.rows[2]);
    for ([_]S{ "Budget 1.2s/1m 0s", "2/4 parallel", "3/6 children", "1/5 transitions", "Active · review ×2", "choose.py:main", "result.ok == true  ✓ fired #12", "result.ok == false" }) |expected| {
        try t.expect(std.mem.indexOf(u8, graph.details, expected) != null);
    }
    try t.expectEqual(1, std.mem.count(u8, graph.details, "✓ fired"));
    inspector.key(run, .{ .name = "enter" }, true, &scroll);
    const history = (try inspector.render(a, run, 90, &scroll)).details;
    try t.expect(std.mem.indexOf(u8, history, "Previous entry 1") != null);
    try t.expect(std.mem.indexOf(u8, history, "result = {\"ok\":false}") != null);
    inspector.key(run, .{ .name = "escape" }, false, &scroll);
    inspector.key(run, .{ .name = "down" }, false, &scroll);
    const selected = try inspector.render(a, run, 60, &scroll);
    try t.expect(std.mem.indexOf(u8, selected.details, "╔") == null);
    try t.expectEqual(1, selected.selected);
    const wide = try inspector.render(a, run, 100, &scroll);
    try t.expect(std.mem.indexOf(u8, wide.details, "▸● review") != null);
    try t.expect(scroll > 0);
    scroll = 1;
    _ = try inspector.render(a, run, 100, &scroll);
    try t.expectEqual(1, scroll);
    try t.expect(std.mem.indexOf(u8, selected.details, "Depends on · pick") != null);
    try t.expect(std.mem.indexOf(u8, selected.details, "pick + review → join  [join]") != null);
    try t.expect(std.mem.indexOf(u8, selected.details, "7 items · 4 truncated") != null);
    inspector.key(run, .{ .name = "e" }, false, &scroll);
    inspector.key(run, .{ .name = "enter" }, true, &scroll);
    const retry = (try inspector.render(a, run, 90, &scroll)).details;
    try t.expect(std.mem.indexOf(u8, retry, "Instance [1] · active · attempt 2") != null);
    try t.expect(std.mem.indexOf(u8, retry, "bad data") != null);
    inspector.key(run, .{ .name = "left" }, false, &scroll);
    try t.expectEqualStrings("child", inspector.child(run));
    try t.expect(std.mem.indexOf(u8, (try inspector.render(a, run, 90, &scroll)).details, "summary = all good") != null);
    inspector.key(run, .{ .name = "enter" }, true, &scroll);
    const doc = try inspector.renderFiles(a, run, run, 80, &scroll);
    try t.expect(std.mem.indexOf(u8, doc.title, "review · done · [0]") != null);
    try t.expectEqualStrings("Artifact  outputs/summary.txt", doc.rows[0]);
    try t.expect(std.mem.endsWith(u8, doc.details, "all good"));
}

test "Factory legacy stops show errors and inactive snapshots without claiming live work" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = try std.json.parseFromSliceLeaky(Value, a,
        \\{"state":"stopped","reason":"operator hold","dependencies":{"review":["check"]},"report":{"states":{
        \\ "check":{"status":"failed","error":"\u001b]0;unsafe\u0007bad input"},"review":{"status":"active"}}}}
    , .{});
    const result = try summary(a, run);
    for ([_]S{ "operator hold", "Active · none", "Start → check  failed", "bad input", "check → review  interrupted" }) |s| {
        try t.expect(std.mem.indexOf(u8, result, s) != null);
    }
    try t.expect(std.mem.indexOfAny(u8, result, "\x1b\x07") == null);
    var scroll: usize = 0;
    var inspector: Inspector = .{};
    inspector.sync(run, true);
    inspector.key(run, .{ .name = "e" }, false, &scroll);
    try t.expectEqualStrings("No events recorded yet.", (try inspector.render(a, run, 55, &scroll)).details);
    inspector.key(run, .{ .name = "escape" }, false, &scroll);
    const failed = try std.json.parseFromSliceLeaky(Value, a,
        \\{"state":"failed","reason":"missing Python source"}
    , .{});
    const no_nodes = try inspector.render(a, failed, 55, &scroll);
    try t.expect(std.mem.indexOf(u8, no_nodes.details, "missing Python source") != null);
    try t.expect(std.mem.indexOf(u8, no_nodes.details, "No node data recorded") != null);
}
