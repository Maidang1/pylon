const std = @import("std");
const ot = @import("opentui");
const Doc = @FieldType(ot.context.MarkdownDoc, "doc");
const Allocator = std.mem.Allocator;
const Attr = ot.TextAttributes;
const Leaf = @typeInfo(@typeInfo(@TypeOf(Doc.readLeaf)).@"fn".return_type.?).error_union.payload;
const Colors = @import("theme.zig").Colors;

/// Keep the native parser for the streaming reply. Completed entries retain their
/// display text and styles, so typing into the prompt does not revisit Markdown.
pub const Reply = struct {
    arena: std.heap.ArenaAllocator,
    text: []const u8 = "",
    chunks: []const ot.context.StyledTextChunk = &.{},
    source: []const u8 = "",
    width: u32 = 0,
    colors: ?*const Colors = null,
    finished: bool = false,
    doc: ?Doc = null,

    pub fn deinit(r: *Reply) void {
        if (r.doc) |*doc| doc.deinit();
        r.arena.deinit();
    }

    /// Pass the accumulated source for this entry. It may grow in place or be
    /// replaced by the final reply. Keep scratch at a stable address while the
    /// parser is open. The reply owns text and chunks until its next update.
    pub fn update(r: *Reply, scratch: *std.heap.ArenaAllocator, source: []const u8, finished: bool, width: u32, colors: *const Colors) !void {
        if (r.colors == colors and r.width == width and r.finished == finished and r.source.ptr == source.ptr and r.source.len == source.len) return;
        const a = r.arena.child_allocator;
        if (r.doc == null) r.doc = try Doc.init(a, scratch, .{});
        const doc = &r.doc.?;
        const old = doc.source.items;
        if (std.mem.startsWith(u8, source, old)) {
            if (source.len > old.len) try doc.append(source[old.len..]);
        } else try doc.set(source);
        if (finished) try doc.finish();
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        var out: Output = .{ .a = arena.allocator(), .colors = colors };
        _ = scratch.reset(.retain_capacity);
        const tmp = scratch.allocator();
        const ordinals = try tmp.alloc(u32, doc.blocks.items.len);
        @memset(ordinals, 0);
        var i: usize = 0;
        var prev_was_heading = false;
        while (i < doc.blocks.items.len) : (i += 1) {
            const b = doc.blocks.items[i];
            if (b.parent_index >= doc.blocks.items.len) {
                if (out.text.items.len > 0 and !prev_was_heading) try out.span("\n", .{});
                prev_was_heading = b.kind == .heading;
            }
            switch (b.kind) {
                .list => ordinals[i] = b.payload[0],
                .item => {
                    ordinals[i] = ordinals[b.parent_index];
                    ordinals[b.parent_index] += 1;
                },
                .paragraph, .heading, .html, .code => {
                    try out.containerPrefix(doc, i, ordinals, tmp);
                    const value = try doc.readLeaf(tmp, @intCast(i));
                    if (b.kind == .code and b.flags.fenced) {
                        const lang = source[b.payload[0]..b.payload[1]];
                        try out.span("  ", .{});
                        try out.span(if (lang.len > 0) lang else "code", .{ .foreground = out.colors.dim });
                        try out.span("\n", .{});
                        const code = @import("code_highlight.zig");
                        const body = std.mem.trimEnd(u8, value.bytes.items, "\n");
                        var lines = std.mem.splitScalar(u8, body, '\n');
                        while (lines.next()) |line| {
                            try out.span("  ", .{});
                            try code.append(out.a, &out.chunks, line, code.language(lang), colors);
                            try out.text.appendSlice(out.a, line);
                            try out.span("\n", .{});
                        }
                    } else try out.leaf(value, false);
                    if (out.text.getLastOrNull() != '\n') try out.span("\n", .{});
                },
                .table => i = try out.table(doc, i, tmp, width),
                .rule => try out.span("────────────────\n", .{ .foreground = out.colors.dim }),
                else => {},
            }
        }
        r.arena.deinit();
        r.arena = arena;
        r.text = out.text.items;
        r.chunks = out.chunks.items;
        r.source = source;
        r.width = width;
        r.colors = colors;
        r.finished = finished;
        if (finished) {
            doc.deinit();
            r.doc = null;
        }
    }
};
const Style = struct { foreground: ?ot.RGBA = null, background: ?ot.RGBA = null, attributes: u32 = 0, link_url: ?[]const u8 = null };
const Output = struct {
    a: Allocator,
    colors: *const Colors,
    text: std.ArrayList(u8) = .empty,
    chunks: std.ArrayList(ot.context.StyledTextChunk) = .empty,

    fn span(out: *Output, bytes: []const u8, style: Style) !void {
        if (bytes.len == 0) return;
        try out.text.appendSlice(out.a, bytes);
        try out.chunks.append(out.a, .{ .byte_count = @intCast(bytes.len), .foreground = style.foreground, .background = style.background, .attributes = style.attributes, .link_url = style.link_url });
    }

    fn containerPrefix(out: *Output, doc: *const Doc, index: usize, ordinals: []const u32, tmp: Allocator) !void {
        const blocks = doc.blocks.items;
        const b = blocks[index];
        if (b.parent_index >= blocks.len) return;
        const parent = blocks[b.parent_index];
        try out.containerPrefix(doc, b.parent_index, ordinals, tmp);
        switch (parent.kind) {
            .item => {
                if (b.parent_index + 1 != index) {
                    try out.span("  ", .{});
                    return;
                }
                const list = blocks[parent.parent_index];
                const marker = if (parent.flags.task) (if (parent.flags.checked) "☑ " else "☐ ") else if (list.flags.ordered) try tmp.print("{d}. ", .{ordinals[b.parent_index]}) else "• ";
                try out.span(marker, .{ .foreground = out.colors.dim });
            },
            .quote => try out.span("│ ", .{ .foreground = out.colors.dim }),
            else => {},
        }
    }

    fn leaf(out: *Output, value: Leaf, bold: bool) !void {
        var pos: usize = 0;
        for (value.chunks.items) |chunk| {
            const s = chunk.scope;
            const code = s.raw or chunk.span.code;
            try out.span(value.bytes.items[pos..][0..chunk.byte_count], .{
                .foreground = if (s.heading_level > 0) out.colors.fg_bright else if (s.link) out.colors.accent else if (code) out.colors.inline_code else null,
                .background = if (code) out.colors.code_bg else null,
                .attributes = @as(u32, if (bold or s.strong or s.heading_level > 0) Attr.BOLD else 0) |
                    @as(u32, if (s.italic) Attr.ITALIC else 0) | @as(u32, if (s.strikethrough) Attr.STRIKETHROUGH else 0) |
                    @as(u32, if (s.link) Attr.UNDERLINE else 0),
                .link_url = if (chunk.link_byte_count == 0) null else try out.a.dupe(u8, value.urls.items[chunk.link_offset..][0..chunk.link_byte_count]),
            });
            pos += chunk.byte_count;
        }
    }

    fn table(out: *Output, doc: *Doc, start: usize, tmp: Allocator, width: u32) !usize {
        const blocks = doc.blocks.items;
        const cols = blocks[start].payload[0];
        if (cols == 0) return start;
        const widths = try tmp.alloc(u32, cols);
        @memset(widths, 0);
        const Cell = struct { value: Leaf, width: u32, col: u32, header: bool };
        var cells: std.ArrayList(Cell) = .empty;
        var i = start + 1;
        while (i < blocks.len) : (i += 1) {
            const b = blocks[i];
            if (b.kind == .table_row) continue;
            if (b.kind != .table_cell) break;
            const col = b.payload[0];
            const value = try doc.readLeaf(tmp, @intCast(i));
            const w = try ot.Context.measureEditText(value.bytes.items, 4, .hidden, .unicode);
            widths[col] = @max(widths[col], w);
            try cells.append(tmp, .{ .value = value, .width = w, .col = col, .header = blocks[b.parent_index].flags.header });
        }
        var total: usize = (cols - 1) * 3;
        for (widths) |w| total += w;
        const stacked = total > width;
        const has_rows = cells.items.len > cols;
        for (cells.items, 0..) |cell, n| {
            if (stacked and cell.header and has_rows) continue;
            if (stacked and !cell.header and cell.col < cells.items.len) {
                if (cell.col == 0 and n > cols) try out.span("\n", .{});
                try out.span(cells.items[cell.col].value.bytes.items, .{ .foreground = out.colors.muted });
                try out.span("  ", .{});
            }
            try out.leaf(cell.value, cell.header);
            if (stacked or n + 1 == cells.items.len or cells.items[n + 1].col == 0) {
                try out.span("\n", .{});
            } else {
                const padding = try tmp.alloc(u8, widths[cell.col] - cell.width);
                @memset(padding, ' ');
                try out.span(padding, .{});
                try out.span(" │ ", .{ .foreground = out.colors.dim });
            }
        }
        return i - 1;
    }
};

test "stream Markdown, finish, reflow table cells and replace a reply" {
    const a = std.testing.allocator;
    const colors = @import("theme.zig").Theme.dark.colors();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var reply: Reply = .{ .arena = .init(a) };
    defer reply.deinit();
    const first = "# 中文\n\n**回";
    const source = first ++ "答** [来源](https://example.com)\n\n| 城市 | 值 |\n|---|---|\n| 上海 | 17 |\n\n```zig\nconst x = 1;\n```";
    try reply.update(&scratch, first, false, 80, colors);
    try std.testing.expect(reply.doc != null);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "中文") != null);
    const second = first ++ "答** [来源](https://example.com)\n\n";
    try reply.update(&scratch, second, false, 80, colors);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "回答 来源") != null);
    var offset: usize = 0;
    var live_bold = false;
    var live_link = false;
    for (reply.chunks) |chunk| {
        const bytes = reply.text[offset..][0..chunk.byte_count];
        if (std.mem.eql(u8, bytes, "回答")) live_bold = chunk.attributes & Attr.BOLD != 0;
        if (std.mem.eql(u8, bytes, "来源")) live_link = std.mem.eql(u8, chunk.link_url orelse "", "https://example.com");
        offset += chunk.byte_count;
    }
    try std.testing.expect(live_bold and live_link);
    try reply.update(&scratch, source, true, 80, colors);
    try std.testing.expect(reply.doc == null);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "回答 来源") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, " │ ") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "const x = 1;") != null);
    var bytes: usize = 0;
    var linked = false;
    var fenced_keyword = false;
    for (reply.chunks) |span| {
        if (std.mem.eql(u8, reply.text[bytes..][0..span.byte_count], "const") and span.attributes & Attr.BOLD != 0) fenced_keyword = true;
        bytes += span.byte_count;
        if (span.link_url) |url| linked = linked or std.mem.eql(u8, url, "https://example.com");
    }
    try std.testing.expect(linked and fenced_keyword);
    try std.testing.expectEqual(reply.text.len, bytes);
    try reply.update(&scratch, source, true, 5, colors);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "城市  上海") != null);
    try reply.update(&scratch, "替换", true, 5, colors);
    try std.testing.expectEqualStrings("替换\n", reply.text);
}

test "numbered and nested Markdown lists and styled table cells" {
    const a = std.testing.allocator;
    const colors = @import("theme.zig").Theme.dark.colors();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var reply: Reply = .{ .arena = .init(a) };
    defer reply.deinit();
    const source = "3. first\n1. second\n   - inner\n\n| Page | Value |\n|---|---|\n| [site](https://example.com) | **bold** `code` |";
    try reply.update(&scratch, source, true, 64, colors);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "3. first\n4. second\n  • inner") != null);
    var linked = false;
    var bold = false;
    var code = false;
    var offset: usize = 0;
    for (reply.chunks) |chunk| {
        const bytes = reply.text[offset..][0..chunk.byte_count];
        if (std.mem.eql(u8, bytes, "site")) linked = std.mem.eql(u8, chunk.link_url orelse "", "https://example.com");
        if (std.mem.eql(u8, bytes, "bold")) bold = chunk.attributes & Attr.BOLD != 0;
        if (std.mem.eql(u8, bytes, "code")) code = chunk.background != null;
        offset += chunk.byte_count;
    }
    try std.testing.expect(linked and bold and code);
}

test "headings bind tightly to following content while separating from preceding blocks" {
    const a = std.testing.allocator;
    const colors = @import("theme.zig").Theme.dark.colors();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var reply: Reply = .{ .arena = .init(a) };
    defer reply.deinit();
    const source = "intro paragraph\n\n# Heading\n\n- item one\n- item two\n\n```zig\nconst v = 1;\n```";
    try reply.update(&scratch, source, true, 80, colors);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "intro paragraph\n\nHeading\n• item one") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply.text, "  zig\n  const v = 1;\n") != null);
}
