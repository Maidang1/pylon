//! The state diagrams and flowcharts emitted by Prime Factory. Only parse
//! labels and topology. Directives, embedded HTML and callbacks never run.
const std = @import("std");
const diagram = @import("factory_diagram.zig");
const Allocator = std.mem.Allocator;
const S = []const u8;
const eq = std.mem.eql;
const starts = std.mem.startsWith;

fn trim(s: S) S {
    return std.mem.trim(u8, s, " \r\n\t");
}

fn unquote(s: S) S {
    return if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') trim(s[1 .. s.len - 1]) else s;
}

fn entity(s: S) ?u21 {
    for ([_]S{ "quot", "amp", "lt", "gt", "nbsp" }, "\"&<> ") |word, c| {
        if (eq(u8, word, s)) return c;
    }
    if (s.len == 0) return null;
    const hex = s[0] == 'x' or s[0] == 'X';
    const digits = if (hex) s[1..] else s;
    for (digits) |c| if (!std.ascii.isHex(c)) return null;
    const cp = std.fmt.parseInt(u21, digits, if (hex) 16 else 10) catch return null;
    if (cp > 0x10ffff or (cp >= 0xd800 and cp <= 0xdfff)) return null;
    return if (cp < 32 or (cp >= 127 and cp <= 159)) ' ' else cp;
}

fn decode(a: Allocator, source: S) !S {
    if (std.mem.indexOfAny(u8, source, "#<") == null) return source;
    var out: std.Io.Writer.Allocating = .init(a);
    var i: usize = 0;
    while (i < source.len) {
        if (starts(u8, source[i..], "<br/>")) {
            try out.writer.writeByte(' ');
            i += 5;
            continue;
        }
        if (source[i] == '#') {
            if (std.mem.indexOfAnyPos(u8, source, i + 1, ";#")) |end| {
                if (source[end] == ';') {
                    if (entity(source[i + 1 .. end])) |cp| {
                        var buf: [4]u8 = undefined;
                        try out.writer.writeAll(buf[0..try std.unicode.utf8Encode(cp, &buf)]);
                        i = end + 1;
                        continue;
                    }
                }
            }
        }
        try out.writer.writeByte(source[i]);
        i += 1;
    }
    return out.written();
}

const Graph = struct {
    a: Allocator,
    ids: std.StringHashMapUnmanaged(usize) = .empty,
    nodes: std.ArrayList(diagram.Node) = .empty,
    edges: std.ArrayList(diagram.Edge) = .empty,

    fn node(g: *Graph, id: S) !usize {
        const slot = try g.ids.getOrPut(g.a, id);
        if (!slot.found_existing) {
            slot.value_ptr.* = g.nodes.items.len;
            try g.nodes.append(g.a, .{ .id = try decode(g.a, id), .glyph = "", .entry = false, .detail = "" });
        }
        return slot.value_ptr.*;
    }

    fn connect(g: *Graph, from: usize, to: usize, label: S) !void {
        const decoded = try decode(g.a, label);
        const short = if (std.mem.lastIndexOf(u8, decoded, " eq ")) |at| unquote(decoded[at + 4 ..]) else decoded;
        try g.edges.append(g.a, .{ .from = from, .to = to, .label = short });
    }

    fn state(g: *Graph, line: S) !void {
        if (starts(u8, line, "state ")) {
            const at = std.mem.lastIndexOf(u8, line, " as ") orelse return;
            if (at < 6) return;
            const label = unquote(trim(line[6..at]));
            const id = trim(line[at + 4 ..]);
            if (label.len == 0 or id.len == 0) return;
            const i = try g.node(id);
            g.nodes.items[i].id = try decode(g.a, label);
            return;
        }
        const arrow = std.mem.indexOf(u8, line, "-->") orelse return;
        const left = trim(line[0..arrow]);
        const rest = trim(line[arrow + 3 ..]);
        const to = std.mem.sliceTo(rest, ':');
        const right = trim(to);
        if (left.len == 0 or right.len == 0 or eq(u8, right, "[*]")) return;
        if (eq(u8, left, "[*]")) {
            const i = try g.node(right);
            g.nodes.items[i].entry = true;
            return;
        }
        const label = if (to.len == rest.len) "" else trim(rest[to.len + 1 ..]);
        try g.connect(try g.node(left), try g.node(right), label);
    }

    fn flowNode(g: *Graph, text: S) !?usize {
        const end = std.mem.indexOfAny(u8, text, " \t[({>") orelse text.len;
        if (end == 0) return null;
        const id = text[0..end];
        const shape = trim(text[end..]);
        if (shape.len == 0) return try g.node(id);
        for ([_][2]S{
            .{ "((", "))" }, .{ "([", "])" }, .{ "[(", ")]" }, .{ "{{", "}}" },
            .{ "[", "]" },   .{ ">", "]" },   .{ "(", ")" },   .{ "{", "}" },
        }) |pair| {
            if (!starts(u8, shape, pair[0])) continue;
            const body = shape[pair[0].len..];
            const close = std.mem.lastIndexOf(u8, body, pair[1]) orelse return null;
            const i = try g.node(id);
            g.nodes.items[i].detail = try decode(g.a, unquote(trim(body[0..close])));
            return i;
        }
        return null;
    }

    fn flow(g: *Graph, line: S) !void {
        var parts = std.mem.splitSequence(u8, std.mem.trimEnd(u8, line, ";"), "-->");
        var prev: ?usize = null;
        while (parts.next()) |part| {
            var token = trim(part);
            var label: S = "";
            if (starts(u8, token, "|")) {
                const end = std.mem.indexOfScalarPos(u8, token, 1, '|') orelse return;
                label = unquote(trim(token[1..end]));
                token = trim(token[end + 1 ..]);
            }
            const next = try g.flowNode(token);
            if (prev != null and next != null) try g.connect(prev.?, next.?, label);
            prev = next;
        }
    }

    fn compact(g: Graph) !S {
        var out: std.Io.Writer.Allocating = .init(g.a);
        for (g.nodes.items) |n| {
            try out.writer.print("□ {s}", .{n.id});
            if (n.detail.len != 0) try out.writer.print(" · {s}", .{n.detail});
            try out.writer.writeByte('\n');
        }
        for (g.edges.items) |edge| {
            try out.writer.print("{s} → {s}", .{ g.nodes.items[edge.from].id, g.nodes.items[edge.to].id });
            if (edge.label.len > 0) try out.writer.print(" · {s}", .{edge.label});
            try out.writer.writeByte('\n');
        }
        return std.mem.trimEnd(u8, out.written(), "\n");
    }
};

pub fn render(a: Allocator, text: S, width: usize) !S {
    var g = Graph{ .a = a };
    var lines = std.mem.splitScalar(u8, text, '\n');
    var states: ?bool = null;
    while (lines.next()) |raw| {
        const line = trim(raw);
        if (line.len == 0 or starts(u8, line, "%%")) continue;
        if (states == null) {
            const kind = line[0 .. std.mem.indexOfAny(u8, line, " \t") orelse line.len];
            states = eq(u8, kind, "stateDiagram-v2") or eq(u8, kind, "stateDiagram");
            if (!states.? and !eq(u8, kind, "flowchart") and !eq(u8, kind, "graph"))
                return a.print("[mermaid {s} not rendered]", .{kind});
            continue;
        }
        if (states.?) try g.state(line) else try g.flow(line);
    }
    if (g.nodes.items.len == 0) return "";
    if (try diagram.draw(a, width, g.nodes.items, g.edges.items, null)) |drawing| return drawing.text;
    return g.compact();
}

test "Factory Mermaid flowchart shapes and labels survive wide and compact layouts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const graph =
        \\%% generated
        \\flowchart TB
        \\a((开始)) -->|审核| b(["plan<br/>foreach: over items"])
        \\b --> c[(cylinder)] --> d{{hexagon}}
        \\d --> e[box] --> f>flag]
    ;
    const wide = try render(a, graph, 84);
    for ([_]S{ "开始", "审核", "plan foreach: over items", "cylinder", "hexagon", "box", "flag", "┌" }) |label|
        try std.testing.expect(std.mem.indexOf(u8, wide, label) != null);
    try std.testing.expect(std.mem.indexOf(u8, wide, "╔") == null);
    var rows = std.mem.splitScalar(u8, wide, '\n');
    const width = @import("renderer/text.zig").countLineCells;
    const border = try width(rows.next().?);
    try std.testing.expectEqual(border, try width(rows.next().?));
    try std.testing.expectEqual(border, try width(rows.next().?));
    const compact = try render(a, graph, 35);
    try std.testing.expect(std.mem.indexOf(u8, compact, "a → b · 审核") != null);
    try std.testing.expect(std.mem.indexOf(u8, compact, "b → c\nc → d") != null);
}

test "Factory Mermaid state diagram aliases, terminal markers, controls and unsupported diagrams" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\stateDiagram-v2
        \\state "Review#59; done" as r
        \\[*] --> r
        \\r --> result: Issue #123: #quot;yes#x22;#27;done
        \\result --> [*]
    ;
    const compact = try render(a, text, 44);
    try t.expectEqualStrings("□ Review; done\n□ result\nReview; done → result · Issue #123: \"yes\" done", compact);
    try t.expectEqualStrings("", try render(a, "graph TB\n%% nothing", 70));
    try t.expectEqualStrings("[mermaid sequenceDiagram not rendered]", try render(a, "sequenceDiagram\nA->>B: Hi", 70));
}
