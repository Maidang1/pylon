//! Factory documents use the same OpenTUI CommonMark parser and table
//! layout as replies. Only real Mermaid fences get a separate renderer.
const std = @import("std");
const ot = @import("opentui");
const Doc = @FieldType(ot.context.MarkdownDoc, "doc");
const Reply = @import("terminal_markdown.zig").Reply;
const mermaid = @import("factory_mermaid.zig");
const Allocator = std.mem.Allocator;
const S = []const u8;

pub fn isMarkdown(name: S) bool {
    return std.ascii.endsWithIgnoreCase(name, ".md") or std.mem.startsWith(u8, name, "MACHINE.md · ");
}

fn prose(a: Allocator, out: *std.Io.Writer.Allocating, source: S, width: usize) !void {
    if (std.mem.trim(u8, source, " \r\n\t").len == 0) return;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var reply: Reply = .{ .arena = .init(a) };
    defer reply.deinit();
    const colors = @import("theme.zig").Theme.dark.colors();
    try reply.update(&scratch, source, true, @intCast(width), colors);
    if (reply.text.len == 0) return;
    if (out.written().len != 0) try out.writer.writeAll("\n\n");
    // Modal details are text. Keep heading hierarchy visible without
    // sending escape sequences to the terminal or changing copyable words.
    const end = std.mem.trimEnd(u8, reply.text, "\n").len;
    var i: usize = 0;
    for (reply.chunks) |chunk| {
        if (i >= end) break;
        if ((i == 0 or reply.text[i - 1] == '\n') and chunk.attributes & ot.TextAttributes.BOLD != 0 and
            chunk.foreground != null and std.meta.eql(chunk.foreground.?, colors.fg_bright))
            try out.writer.writeAll("▌ ");
        try out.writer.writeAll(reply.text[i..@min(i + chunk.byte_count, end)]);
        i += chunk.byte_count;
    }
}

pub fn render(a: Allocator, source: S, panel_width: usize) !S {
    const width = @max(1, panel_width -| 8);
    var out: std.Io.Writer.Allocating = .init(a);
    var offset: usize = 0;
    if (std.ascii.findIgnoreCase(source, "mermaid") != null) {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        var doc = try Doc.init(a, &scratch, .{});
        defer doc.deinit();
        try doc.append(source);
        try doc.finish();
        for (doc.blocks.items, 0..) |block, i| {
            if (block.kind != .code or !block.flags.fenced) continue;
            const info = source[block.payload[0]..block.payload[1]];
            const lang = info[0 .. std.mem.indexOfAny(u8, info, " \t") orelse info.len];
            if (!std.ascii.eqlIgnoreCase(lang, "mermaid")) continue;
            const start = if (std.mem.lastIndexOfScalar(u8, source[0..block.source_start_byte], '\n')) |idx| idx + 1 else 0;
            try prose(a, &out, source[offset..start], width);
            const code = try doc.readLeaf(a, @intCast(i));
            const graph = try mermaid.render(a, code.bytes.items, width);
            if (graph.len > 0) {
                if (out.written().len > 0) try out.writer.writeAll("\n\n");
                try out.writer.writeAll(graph);
            }
            offset = block.source_end_byte;
        }
    }
    try prose(a, &out, source[offset..], width);
    return out.written();
}

test "Factory Markdown uses real fence boundaries and keeps examples as code" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\## Design
        \\
        \\Write the **design** [now](https://example.org).
        \\
        \\- [x] task
        \\
        \\~~~markdown
        \\````mermaid
        \\flowchart TB
        \\A --> B
        \\````
        \\~~~
        \\
        \\~~~mermaid
        \\graph LR
        \\C -->|yes| D
        \\~~~
        \\
        \\> End **quote**
    ;
    const doc = try render(a, text, 92);
    for ([_]S{ "▌ Design", "Write the design now.", "☑ task", "A --> B", "┌", "yes", "│ End quote" }) |expected|
        try t.expect(std.mem.indexOf(u8, doc, expected) != null);
    try t.expect(std.mem.indexOf(u8, doc, "graph LR") == null);
    try t.expect(std.mem.indexOf(u8, doc, "**") == null);
    const compact = try render(a, text, 35);
    try t.expect(std.mem.indexOf(u8, compact, "C → D · yes") != null);
}

test "Factory Markdown renders several blocks and puts generated guards next to the arrow" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\```mermaid
        \\stateDiagram-v2
        \\  build --> gate: report.passed eq true
        \\  gate --> ship
        \\```
        \\
        \\| Output | Status |
        \\| --- | --- |
        \\| ship | **Ready** |
        \\
        \\```mermaid
        \\flowchart TB
        \\  plan -->|ship| review
        \\```
    ;
    const wide = try render(a, source, 100);
    for ([_]S{ "▼ true", "▼ ship", "│ build", "│ review", "Output │ Status", "Ready" }) |part|
        try t.expect(std.mem.indexOf(u8, wide, part) != null);
    try t.expect(std.mem.indexOf(u8, wide, "-->") == null);
    try t.expect(std.mem.indexOf(u8, try render(a, source, 20), "Output  ship") != null);
    try t.expectEqualStrings("", try render(a, "~~~mermaid\nflowchart TB\n~~~", 80));
}
