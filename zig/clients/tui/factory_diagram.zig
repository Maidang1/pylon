//! Layered Factory run diagram. The inspector still has a text list if a
//! layer would need boxes too narrow to read on the current terminal.
const std = @import("std");
const cellWidth = @import("renderer/text.zig").countLineCells;
const Allocator = std.mem.Allocator;
const S = []const u8;

pub const Node = struct {
    id: S,
    entry: bool,
    glyph: S,
    detail: S,
    children: []const S = &.{},
};

pub const Edge = struct {
    from: usize,
    to: usize,
    label: S = "",
    fired: bool = false,
};

pub const Drawing = struct {
    text: S,
    selected_line: usize,
};

const Position = struct {
    layer: usize = 0,
    column: usize = 0,
    center: usize = 0,
    visited: bool = false,
    finished: usize = 0,
};

const Layer = struct {
    count: usize = 0,
    top: usize = 0,
    children: usize = 0,
};

// Reverse postorder keeps a loop's exit downstream even if it is declared
// first. Edges back to ancestors go on the right rail.
fn visit(i: usize, pos: []Position, edges: []const Edge, order: *std.ArrayList(usize)) void {
    if (pos[i].visited) return;
    pos[i].visited = true;
    for (edges) |edge| if (edge.from == i) visit(edge.to, pos, edges, order);
    pos[i].finished = order.items.len;
    order.appendAssumeCapacity(i);
}

// Low control values are connector masks. Ordinary text is written only
// after routing, so crossings and shared stems have a single junction.
const up = 1;
const down = 2;
const left = 4;
const right = 8;
const lines = [_]u21{ ' ', '│', '│', '│', '─', '┘', '┐', '┤', '─', '└', '┌', '├', '─', '┴', '┬', '┼' };

const Canvas = struct {
    width: usize,
    cells: []u21,
    const continuation = 0x110000;

    fn at(c: Canvas, x: usize, y: usize) *u21 {
        return &c.cells[y * c.width + x];
    }

    fn vertical(c: Canvas, x: usize, a: usize, b: usize) void {
        for (@min(a, b)..@max(a, b)) |y| {
            c.at(x, y).* |= down;
            c.at(x, y + 1).* |= up;
        }
    }

    fn horizontal(c: Canvas, a: usize, b: usize, y: usize) void {
        for (@min(a, b)..@max(a, b)) |x| {
            c.at(x, y).* |= right;
            c.at(x + 1, y).* |= left;
        }
    }

    // A wide CJK label occupies two terminal cells per character. Reserve
    // both so the next border remains aligned, including after clipping.
    fn label(c: Canvas, x: usize, y: usize, max: usize, bytes: S) !void {
        var it = std.unicode.Utf8View.initUnchecked(bytes).iterator();
        var i: usize = 0;
        while (it.nextCodepointSlice()) |part| {
            const size = if (part.len == 1) 1 else try cellWidth(part);
            if (size == 0) continue;
            if (i + size > max or (i + size == max and it.i < bytes.len)) {
                if (i < max) c.at(x + i, y).* = '…';
                break;
            }
            c.at(x + i, y).* = try std.unicode.utf8Decode(part);
            if (size == 2) c.at(x + i + 1, y).* = continuation;
            i += size;
        }
    }

    fn box(c: Canvas, a: Allocator, node: Node, x: usize, y: usize, width: usize, selected: bool) !void {
        const border = if (selected) [_]u21{ '╔', '═', '╗', '║', '╚', '╝' } else [_]u21{ '┌', '─', '┐', '│', '└', '┘' };
        const last = 3 + node.children.len;
        for (0..last + 1) |i| {
            @memset(c.cells[(y + i) * c.width + x ..][0..width], if (i == 0 or i == last) border[1] else ' ');
            c.at(x, y + i).* = if (i == 0) border[0] else if (i == last) border[4] else border[3];
            c.at(x + width - 1, y + i).* = if (i == 0) border[2] else if (i == last) border[5] else border[3];
        }
        const title = if (node.glyph.len == 0)
            try a.print(" {s}", .{node.id})
        else
            try a.print("{s}{s} {s}", .{ if (selected) "▸" else " ", node.glyph, node.id });
        try c.label(x + 1, y + 1, width - 3, title);
        try c.label(x + 2, y + 2, width - 4, node.detail);
        for (node.children, 0..) |child, i| try c.label(x + 2, y + 3 + i, width - 4, child);
    }

    fn finish(c: Canvas, a: Allocator) !S {
        var out: std.Io.Writer.Allocating = .init(a);
        var encoded: [4]u8 = undefined;
        for (0..c.cells.len / c.width) |y| {
            const row = c.cells[y * c.width ..][0..c.width];
            var end = row.len;
            while (end > 0 and row[end - 1] == 0) end -= 1;
            if (y != 0) try out.writer.writeByte('\n');
            for (row[0..end]) |cell| {
                if (cell == continuation) continue;
                const len = try std.unicode.utf8Encode(if (cell < lines.len) lines[cell] else cell, &encoded);
                try out.writer.writeAll(encoded[0..len]);
            }
        }
        return std.mem.trimEnd(u8, out.written(), "\n");
    }
};

pub fn draw(a: Allocator, available: usize, nodes: []const Node, edges: []const Edge, selected: ?usize) !?Drawing {
    if (available < 56 or nodes.len == 0) return null;
    const width = @min(available, 144);
    const pos = try a.alloc(Position, nodes.len);
    @memset(pos, .{});
    const layers = try a.alloc(Layer, nodes.len);
    @memset(layers, .{});
    var order = try std.ArrayList(usize).initCapacity(a, nodes.len);
    for (nodes, 0..) |n, i| if (n.entry) visit(i, pos, edges, &order);
    for (0..nodes.len) |i| visit(i, pos, edges, &order);
    var widest: usize = 0;
    var depth: usize = 0;
    while (order.pop()) |i| {
        const p = pos[i];
        depth = @max(depth, p.layer + 1);
        for (edges) |edge| {
            if (edge.from != i or pos[edge.to].finished >= p.finished) continue;
            const dest = &pos[edge.to];
            dest.layer = @max(dest.layer, p.layer + 1);
        }
    }
    for (pos, nodes) |*p, n| {
        const layer = &layers[p.layer];
        layer.children = @max(layer.children, n.children.len);
        p.column = layer.count;
        layer.count += 1;
        widest = @max(widest, layer.count);
    }

    var rails: usize = 0;
    for (edges) |edge| {
        if (pos[edge.from].layer + 1 != pos[edge.to].layer) rails += 1;
    }
    const gutter = if (rails > 0) 2 * rails + 2 else 0;
    const inner = width -| gutter;
    const slot = @min(35, inner / widest);
    if (slot < 19) return null;
    const box_width = slot - 3;
    var height: usize = if (rails > 0) 3 else 0;
    for (layers[0..depth]) |*layer| {
        layer.top = height;
        height += 4 + layer.children + layer.count + @as(usize, if (rails > 0) 3 else 2);
    }
    for (pos) |*p| p.center = (inner - layers[p.layer].count * slot) / 2 + p.column * slot + slot / 2;
    if (width * height > 250_000) return null;
    const canvas = Canvas{ .width = width, .cells = try a.alloc(u21, width * height) };
    @memset(canvas.cells, 0);
    var rail = inner;
    for (edges) |edge| {
        const src = pos[edge.from];
        const dst = pos[edge.to];
        const level = layers[src.layer];
        const bottom = level.top + 3 + nodes[edge.from].children.len;
        const merge = src.layer + 1 == dst.layer and layers[dst.layer].count == 1;
        const channel = level.top + 4 + level.children + (if (merge) 0 else src.column);
        const target = layers[dst.layer].top;
        canvas.vertical(src.center, bottom, channel);
        if (src.layer + 1 == dst.layer) {
            canvas.horizontal(src.center, dst.center, channel);
            canvas.vertical(dst.center, channel, target);
        } else {
            rail += 2;
            canvas.horizontal(src.center, rail, channel);
            canvas.vertical(rail, channel, target - 3);
            canvas.horizontal(rail, dst.center, target - 3);
            canvas.vertical(dst.center, target - 3, target);
        }
    }
    // A guard that fired takes precedence if sibling edges share a port.
    for ([_]bool{ false, true }) |fired| for (edges) |edge| {
        if (edge.fired != fired) continue;
        const src = pos[edge.from];
        const dst = pos[edge.to];
        const y = layers[dst.layer].top;
        const x = dst.center;
        canvas.at(x, y - 1).* = if (selected == null or fired) '▼' else '▽';
        if (src.layer >= dst.layer) canvas.at(x - 2, y - 1).* = '↺';
        const label = if (fired) try a.print("✓ {s}", .{edge.label}) else edge.label;
        const size = @min(slot / 2 - 2, inner - x - 2);
        @memset(canvas.cells[(y - 1) * width + x + 2 ..][0..size], 0);
        try canvas.label(x + 2, y - 1, size, label);
    };
    for (nodes, pos, 0..) |node, p, i| {
        try canvas.box(a, node, p.center - box_width / 2, layers[p.layer].top, box_width, i == selected);
    }
    return .{ .text = try canvas.finish(a), .selected_line = if (selected) |i| layers[pos[i].layer].top else 0 };
}

test "Factory boxes split, rejoin and highlight the exact fired route" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nodes = [_]Node{
        .{ .id = "pick", .entry = true, .glyph = "✓", .detail = "python · done" },
        .{ .id = "left", .entry = false, .glyph = "●", .detail = "agent · active" },
        .{ .id = "right", .entry = false, .glyph = "○", .detail = "agent · pending" },
        .{ .id = "finish", .entry = false, .glyph = "○", .detail = "agent · pending" },
    };
    const edges = [_]Edge{
        .{ .from = 0, .to = 1, .label = "yes", .fired = true },
        .{ .from = 0, .to = 2, .label = "no" },
        .{ .from = 1, .to = 3, .label = "join" },
        .{ .from = 2, .to = 3, .label = "join" },
    };
    const result = (try draw(a, 80, &nodes, &edges, 1)).?;
    for ([_]S{ "╔", "┴", "┬", "▸● left", "right", "✓ yes", "join", "finish" }) |expected| {
        try t.expect(std.mem.indexOf(u8, result.text, expected) != null);
    }
    try t.expect(std.mem.indexOf(u8, result.text, "✓ no") == null);
    const row = std.mem.sliceTo(result.text[std.mem.indexOf(u8, result.text, "▸● left").?..], '\n');
    try t.expect(std.mem.indexOf(u8, row, "right") != null);
    try t.expect(result.selected_line > 0);
    try t.expect(try draw(a, 40, &nodes, &edges, 1) == null);
    const feedback = edges ++ [_]Edge{ .{ .from = 3, .to = 0, .label = "retry" }, .{ .from = 0, .to = 3 } };
    const loop = (try draw(a, 72, &nodes, &feedback, 3)).?;
    try t.expect(std.mem.indexOf(u8, loop.text, "↺") != null);
    try t.expect(loop.selected_line > result.selected_line);
}

test "Factory loop exit follows the cycle even if declared first" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const nodes = [_]Node{
        .{ .id = "exit", .entry = false, .glyph = "○", .detail = "pending" },
        .{ .id = "begin", .entry = true, .glyph = "✓", .detail = "done" },
        .{ .id = "review", .entry = false, .glyph = "●", .detail = "1 run", .children = &.{"#0 · worker"} },
        .{ .id = "revise", .entry = false, .glyph = "○", .detail = "pending" },
    };
    const edges = [_]Edge{
        .{ .from = 1, .to = 2 },
        .{ .from = 2, .to = 3 },
        .{ .from = 3, .to = 2, .label = "retry", .fired = true },
        .{ .from = 3, .to = 0 },
    };
    const pic = (try draw(arena.allocator(), 64, &nodes, &edges, 0)).?;
    var offset: usize = 0;
    for ([_]S{ "begin", "✓ retry", "review", "#0 · worker", "revise", "▸○ exit" }) |part| {
        offset = (std.mem.indexOfPos(u8, pic.text, offset, part) orelse return error.MissingLabel) + part.len;
    }
    try t.expectEqual(1, std.mem.count(u8, pic.text, "↺"));
}
