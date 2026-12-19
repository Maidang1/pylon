const std = @import("std");
const ot = @import("opentui");
const view = @import("../view.zig");
const state = @import("../state/state.zig");
const Reply = @import("../terminal_markdown.zig").Reply;
const Colors = @import("../theme.zig").Colors;
const Allocator = std.mem.Allocator;
const Attr = ot.TextAttributes;

const text_utils = @import("../renderer/text.zig");

pub const Context = struct {
    a: Allocator,
    ctx: *ot.Context,
    colors: *const Colors,
    detail_document: ot.context.Handle,
    detail_view: ot.context.Handle,
    replies: []?Reply,
    markdown_scratch: *std.heap.ArenaAllocator,
};

fn fitCells(t: Context, a: Allocator, source: []const u8, max_cells: u32) ![]const u8 {
    if (source.len == 0 or max_cells == 0) return "";
    try t.ctx.textBufferSetText(t.detail_document, source);
    const buffer = (try t.ctx.raw().getTextBuffer(t.detail_document)).buffer;
    if (buffer.measureText(source) <= max_cells) return source;
    if (max_cells == 1) return "…";
    const byte = @min(buffer.byteAtCell(max_cells - 1, false), source.len);
    return a.print("{s}…", .{std.mem.trimEnd(u8, source[0..byte], " ")});
}

pub const Content = struct {
    a: Allocator,
    text: std.ArrayList(u8) = .empty,
    chunks: std.ArrayList(ot.context.StyledTextChunk) = .empty,
    owners: std.ArrayList(view.Hit) = .empty,

    pub fn span(c: *Content, bytes: []const u8, color: ot.RGBA, bg_color: ?ot.RGBA, attrs: u32) !void {
        if (bytes.len == 0) return;
        try c.text.appendSlice(c.a, bytes);
        try c.chunks.append(c.a, .{ .byte_count = @intCast(bytes.len), .foreground = color, .background = bg_color, .attributes = attrs });
    }
    pub fn lineStyled(c: *Content, source: []const u8, color: ot.RGBA, bg_color: ?ot.RGBA, attrs: u32, entry: usize) !void {
        const bytes = try text_utils.normalized(c.a, source);
        try c.text.appendSlice(c.a, bytes);
        try c.text.append(c.a, '\n');
        try c.chunks.append(c.a, .{ .byte_count = @intCast(bytes.len + 1), .foreground = color, .background = bg_color, .attributes = attrs });
        try c.owners.appendNTimes(c.a, .{ .entry = entry }, std.mem.count(u8, bytes, "\n") + 1);
    }
    pub fn line(c: *Content, source: []const u8, color: ot.RGBA, bold: bool, entry: usize) !void {
        try c.lineStyled(source, color, null, if (bold) Attr.BOLD else 0, entry);
    }
    pub fn appendRailLines(c: *Content, source: []const u8, rail_color: ot.RGBA, text_color: ot.RGBA, bg_color: ?ot.RGBA, entry: usize) !void {
        const trimmed = std.mem.trimEnd(u8, try text_utils.normalized(c.a, source), "\n");
        if (trimmed.len == 0) return;
        var lines = std.mem.splitScalar(u8, trimmed, '\n');
        while (lines.next()) |raw_line| {
            try c.span("  │ ", rail_color, null, 0);
            try c.span(raw_line, text_color, bg_color, 0);
            try c.span("\n", text_color, null, 0);
            try c.owners.append(c.a, .{ .entry = entry });
        }
    }
    pub fn preview(c: *Content, t: Context, source: []const u8, width: u32, limit: u32, tail: bool, color: ot.RGBA, bg_color: ?ot.RGBA, entry: usize) !void {
        try c.previewRail(t, source, width, limit, tail, color, bg_color, null, entry);
    }
    pub fn previewRail(c: *Content, t: Context, source: []const u8, width: u32, limit: u32, tail: bool, color: ot.RGBA, bg_color: ?ot.RGBA, rail_color: ?ot.RGBA, entry: usize) !void {
        const bytes = std.mem.trimEnd(u8, try text_utils.normalized(c.a, source), "\n");
        if (bytes.len == 0) return;
        const emit = struct {
            fn call(self: *Content, slice: []const u8, fg: ot.RGBA, bg: ?ot.RGBA, rail: ?ot.RGBA, idx: usize) !void {
                if (rail) |rc| {
                    try self.appendRailLines(slice, rc, fg, bg, idx);
                } else {
                    try self.lineStyled(slice, fg, bg, 0, idx);
                }
            }
        }.call;
        if (limit == 0) return emit(c, bytes, color, bg_color, rail_color, entry);
        const wrap_w = if (rail_color != null) @max(1, width -| 4) else width;
        const ctx = t.ctx;
        try ctx.textBufferSetText(t.detail_document, bytes);
        try ctx.textViewSetViewport(t.detail_view, .{ .x = 0, .y = 0, .width = wrap_w, .height = limit }, false);
        const native = (try ctx.raw().getTextBufferView(t.detail_view)).view;
        const count = native.getVirtualLineCount();
        if (count <= limit) return emit(c, bytes, color, bg_color, rail_color, entry);

        // Cut at the native grapheme/word-wrap boundary, including a long line
        // of CJK output in the middle of a still-running process.
        const cut = if (tail) count - limit else limit;
        try ctx.textViewSetViewport(t.detail_view, .{ .x = 0, .y = cut, .width = wrap_w, .height = 1 }, false);
        const visible = native.getVirtualLines();
        const buffer = (try ctx.raw().getTextBuffer(t.detail_document)).buffer;
        const byte = buffer.byteAtCell(visible[0].document_cell_offset, true);
        const note = try c.a.print("… {d} more {s}", .{ count - limit, if (count - limit == 1) "row" else "rows" });
        if (tail) try emit(c, note, t.colors.dim, null, rail_color, entry);
        const slice = if (tail) bytes[byte..] else std.mem.trimEnd(u8, bytes[0..byte], " \n");
        try emit(c, slice, color, bg_color, rail_color, entry);
        if (!tail) try emit(c, note, t.colors.dim, null, rail_color, entry);
    }
    fn appendSpaces(c: *Content, t: Context, count: u32) !void {
        if (count == 0) return;
        const pad = try c.a.alloc(u8, count);
        @memset(pad, ' ');
        try c.span(pad, t.colors.fg, null, 0);
    }
    pub fn markdownAligned(c: *Content, t: Context, e: state.Entry, i: usize, width: u32, indent: u32) !void {
        const slot = &t.replies[i];
        if (slot.* == null) slot.* = .{ .arena = .init(t.a) };
        const reply = &slot.*.?;
        const wrap_width = width -| indent;
        reply.update(t.markdown_scratch, e.text, e.complete, wrap_width, t.colors) catch |err| switch (err) {
            error.SourceLimit, error.BlockLimit => {
                try appendSpaces(c, t, indent);
                return c.line(e.text, t.colors.fg, false, i);
            },
            else => return err,
        };
        var pos: usize = 0;
        var at_line_start = true;
        for (reply.chunks) |chunk| {
            const chunk_end = @min(reply.text.len, pos + chunk.byte_count);
            const bytes = reply.text[pos..chunk_end];
            pos = chunk_end;
            var offset: usize = 0;
            while (offset < bytes.len) {
                if (at_line_start and bytes[offset] != '\n') try appendSpaces(c, t, indent);
                at_line_start = false;
                const nl = std.mem.indexOfScalarPos(u8, bytes, offset, '\n');
                const line_end = if (nl) |n| n + 1 else bytes.len;
                try c.text.appendSlice(c.a, bytes[offset..line_end]);
                try c.chunks.append(c.a, .{
                    .byte_count = @intCast(line_end - offset),
                    .foreground = chunk.foreground,
                    .background = chunk.background,
                    .attributes = chunk.attributes,
                    .link_url = chunk.link_url,
                });
                if (nl != null) at_line_start = true;
                offset = line_end;
            }
        }
        try c.owners.appendNTimes(c.a, .{ .entry = i }, std.mem.count(u8, reply.text, "\n"));
    }
    pub fn markdown(c: *Content, t: Context, e: state.Entry, i: usize, width: u32, bullet: bool) !void {
        if (bullet) try c.span("• ", t.colors.fg_bright, null, Attr.BOLD);
        try c.markdownAligned(t, e, i, width, 0);
    }
    fn thought(c: *Content, t: Context, f: view.Frame, i: usize, width: u32) !void {
        const e = f.state.entries.items[i];
        if (!e.complete) {
            try c.span(text_utils.spinnerGlyph(f.spinner_frame), t.colors.cyan, null, Attr.BOLD);
            try c.span(" Thinking", t.colors.muted, null, Attr.BOLD | Attr.ITALIC);
            try c.span(" (ctrl+t)\n", t.colors.dim, null, 0);
            try c.owners.append(c.a, .{ .entry = i });
            if (f.thoughtOpen(i)) {
                try c.markdown(t, e, i, width, false);
            } else {
                const trimmed = std.mem.trim(u8, e.text, " \t\r\n");
                if (trimmed.len > 0) try c.previewRail(t, trimmed, width, 3, true, t.colors.dim, null, t.colors.border_dim, i);
            }
        } else if (f.thoughtOpen(i)) {
            try c.span("▾ Thought", t.colors.muted, null, Attr.BOLD | Attr.ITALIC);
            try c.span(" (ctrl+t)\n", t.colors.dim, null, 0);
            try c.owners.append(c.a, .{ .entry = i });
            try c.markdown(t, e, i, width, false);
        } else {
            const first = text_utils.firstNonEmptyLine(e.text);
            const hint = if (width >= 28) " (ctrl+t)" else "";
            try c.span("▸ Thought", t.colors.dim, null, Attr.ITALIC);
            const prefix_w: u32 = 12;
            const hint_w: u32 = @intCast(hint.len);
            if (first.len > 0 and width > prefix_w + hint_w + 3) {
                const fitted = try fitCells(t, c.a, first, width - prefix_w - hint_w);
                try c.span(" · ", t.colors.dim, null, 0);
                try c.span(fitted, t.colors.dim, null, Attr.ITALIC);
            }
            try c.span(hint, t.colors.dim, null, 0);
            try c.span("\n", t.colors.dim, null, 0);
            try c.owners.append(c.a, .{ .entry = i });
        }
    }
    fn pythonCode(c: *Content, t: Context, source: []const u8, i: usize) !void {
        const code = std.mem.trimEnd(u8, try text_utils.normalized(c.a, source), "\n");
        if (code.len == 0) return;
        var lines = std.mem.splitScalar(u8, code, '\n');
        while (lines.next()) |raw_line| {
            try appendSpaces(c, t, 2);
            try c.span("│ ", t.colors.border_dim, null, 0);
            try c.text.appendSlice(c.a, raw_line);
            try @import("../code_highlight.zig").appendBg(c.a, &c.chunks, raw_line, .python, t.colors, null);
            try c.span("\n", t.colors.fg, null, 0);
            try c.owners.append(c.a, .{ .entry = i });
        }
    }
    fn stepDetails(c: *Content, t: Context, e: state.Entry, i: usize, width: u32, open: bool, running: bool) !void {
        if (open) try c.pythonCode(t, e.code, i);
        if (open or running) {
            const trimmed = std.mem.trimEnd(u8, e.stdout, "\r\n");
            if (trimmed.len > 0) {
                try c.previewRail(t, trimmed, width, if (open) 0 else 4, running, if (open) t.colors.muted else t.colors.dim, null, t.colors.border_dim, i);
            }
        }
        if (e.error_text.len > 0) try c.appendRailLines(e.error_text, t.colors.red, t.colors.red, null, i);
        if (e.truncated and open) {
            try appendSpaces(c, t, 2);
            try c.span("│ ", t.colors.amber, null, 0);
            try c.line("[output truncated]", t.colors.amber, false, i);
        }
    }
    fn stepRow(c: *Content, t: Context, e: state.Entry, i: usize, width: u32, running: bool, err: bool, spin: []const u8) !void {
        const summary = @import("../step_summary.zig");
        const parts = try summary.stepParts(c.a, e.code);
        const status_text = if (running) "running" else try text_utils.formatElapsed(c.a, e.duration_ms);
        const glyph = if (running) spin else if (err) "✕" else "✓";
        const glyph_color = if (err) t.colors.red else if (running) t.colors.cyan else t.colors.green;
        const tool_color = if (err) t.colors.red else if (running) t.colors.fg_bright else t.colors.fg;
        const arg_color = if (err) t.colors.red else if (running) t.colors.fg else t.colors.muted;
        const meta_color = if (running) t.colors.cyan else t.colors.dim;
        const indent: u32 = 2;
        const tool_cells = try text_utils.countLineCells(parts.tool);
        const status_cells = try text_utils.countLineCells(status_text);
        const reserve: u32 = indent + 1 + 1 + tool_cells + 1 + status_cells + 2;
        try appendSpaces(c, t, indent);
        try c.span(glyph, glyph_color, null, if (running or err) Attr.BOLD else 0);
        try c.span(" ", arg_color, null, 0);
        try c.span(parts.tool, tool_color, null, 0);
        if (width > reserve + 3) {
            const arg = if (parts.arg.len > 0) try fitCells(t, c.a, parts.arg, width - reserve) else "";
            try c.span(" ", arg_color, null, 0);
            try c.span(arg, arg_color, null, 0);
            const arg_cells = try text_utils.countLineCells(arg);
            const used: u32 = indent + 1 + 1 + tool_cells + 1 + arg_cells;
            const pad: u32 = if (width > used + status_cells) width - used - status_cells else 0;
            try appendSpaces(c, t, pad);
            try c.span(status_text, meta_color, null, 0);
        } else {
            const avail: u32 = width -| (indent + 1 + 1 + tool_cells + 1 + 3 + status_cells);
            const arg = if (parts.arg.len > 0 and avail > 0) try fitCells(t, c.a, parts.arg, avail) else "";
            try c.span(" ", arg_color, null, 0);
            try c.span(arg, arg_color, null, 0);
            try c.span(" · ", meta_color, null, 0);
            try c.span(status_text, meta_color, null, 0);
        }
        try c.span("\n", t.colors.fg, null, 0);
        try c.owners.append(c.a, .{ .entry = i });
    }
    fn pythonGroup(c: *Content, t: Context, f: view.Frame, width: u32, start: usize, folded_thought: bool) !usize {
        const summary = @import("../step_summary.zig");
        const entries = f.state.entries.items;
        const spin = text_utils.spinnerGlyph(f.spinner_frame);
        var end = start;
        var done: usize = 0;
        var elapsed: i64 = 0;
        var any_open = false;
        while (end < entries.len and entries[end].kind == .ptc) : (end += 1) {
            const e = entries[end];
            if (e.ok != null) done += 1;
            elapsed += e.duration_ms;
            any_open = any_open or f.toolOpen(end, start);
        }
        const n = end - start;
        const compact = f.steps == .summary and !any_open;
        if (folded_thought and !compact) try c.thought(t, f, start - 1, width);
        if (!compact and n == 1) {
            const e = entries[start];
            const running = e.ok == null;
            const err = e.ok == false or e.error_text.len != 0;
            const open = f.toolOpen(start, start);
            try stepRow(c, t, e, start, width, running, err, spin);
            try stepDetails(c, t, e, start, width, open, running);
            return end;
        }
        const running_group = done < n;
        const header_color = if (running_group) t.colors.fg_bright else t.colors.dim;
        const glyph = if (running_group) spin else if (compact) "▸" else "▾";
        const elapsed_text = if (elapsed > 0) try text_utils.formatElapsed(c.a, elapsed) else "";
        const head_text = if (running_group)
            try c.a.print("steps · {d}/{d}", .{ done, n })
        else if (compact)
            try c.a.print("steps · {d}{s}{s} · {s}", .{
                n,
                if (elapsed_text.len > 0) " · " else "",
                elapsed_text,
                try summary.group(c.a, entries[start..end], folded_thought),
            })
        else if (elapsed_text.len > 0)
            try c.a.print("steps · {d} · {s}", .{ n, elapsed_text })
        else
            try c.a.print("steps · {d}", .{n});
        const hint = "ctrl+o";
        const head_cells = try text_utils.countLineCells(head_text);
        const hint_cells: u32 = @intCast(hint.len);
        try appendSpaces(c, t, 2);
        try c.span(glyph, if (running_group) t.colors.cyan else t.colors.dim, null, 0);
        try c.span(" ", header_color, null, 0);
        try c.span(head_text, header_color, null, if (running_group) Attr.BOLD else 0);
        if (width > 2 + 1 + 1 + head_cells + hint_cells + 2) {
            try appendSpaces(c, t, width - (2 + 1 + 1 + head_cells + hint_cells));
            try c.span(hint, t.colors.dim, null, 0);
        }
        try c.span("\n", t.colors.dim, null, 0);
        try c.owners.append(c.a, .{ .group = start });

        for (entries[start..end], start..) |e, i| {
            const running = e.ok == null;
            const err = e.ok == false or e.error_text.len != 0;
            if (compact and !running and !err) continue;
            const open = f.toolOpen(i, start);
            try stepRow(c, t, e, i, width, running, err, spin);
            try stepDetails(c, t, e, i, width, open, running);
        }
        return end;
    }
    fn shell(c: *Content, t: Context, f: view.Frame, e: state.Entry, i: usize, width: u32, open: bool) !void {
        const running = e.exit_code == null;
        const failed = e.ok == false;
        const result = if (running)
            try c.a.print("{s} running", .{text_utils.spinnerGlyph(f.spinner_frame)})
        else if (e.cancelled)
            "cancelled"
        else if (e.timed_out)
            "timed out"
        else
            try c.a.print("exit {d}", .{e.exit_code.?});
        const duration = if (running) "" else try c.a.print(" · {d}ms", .{e.duration_ms});
        const bullet = if (running) text_utils.spinnerGlyph(f.spinner_frame) else "•";
        const bullet_color = if (running) t.colors.cyan else if (e.cancelled or e.timed_out) t.colors.amber else if (failed) t.colors.red else t.colors.green;
        const hdr_color = if (running) t.colors.fg_bright else if (e.cancelled or e.timed_out) t.colors.amber else if (failed) t.colors.red else t.colors.muted;
        const hdr_attrs: u32 = if (running or e.cancelled or e.timed_out or failed) Attr.BOLD else 0;
        const meta_color = if (running) t.colors.cyan else if (e.cancelled or e.timed_out) t.colors.amber else if (failed) t.colors.red else t.colors.dim;
        const cmd = try text_utils.normalized(c.a, e.command);
        const tail = try c.a.print(" · {s}{s}\n", .{ result, duration });
        try c.span(bullet, bullet_color, null, Attr.BOLD);
        try c.span(" Ran ", hdr_color, null, hdr_attrs);
        try c.span("! ", t.colors.pink, null, Attr.BOLD);
        try c.span(cmd, hdr_color, null, hdr_attrs);
        try c.span(tail, meta_color, null, 0);
        try c.owners.appendNTimes(c.a, .{ .entry = i }, std.mem.count(u8, cmd, "\n") + 1);
        if (running) {
            try c.previewRail(t, try std.mem.concat(c.a, u8, &.{ e.stdout, e.stderr }), width, if (open) 0 else 6, true, t.colors.dim, null, t.colors.border_dim, i);
        } else {
            const has_out = std.mem.trim(u8, e.stdout, &std.ascii.whitespace).len > 0;
            const has_err = std.mem.trim(u8, e.stderr, &std.ascii.whitespace).len > 0;
            if (!has_out and !has_err) {
                try c.span("  │ ", t.colors.border_dim, null, 0);
                try c.line("(no output)", t.colors.dim, false, i);
            }
            if (has_out) {
                try c.previewRail(t, std.mem.trimEnd(u8, e.stdout, "\r\n"), width, if (open) 0 else 10, false, if (open) t.colors.fg else t.colors.muted, null, t.colors.border_dim, i);
            }
            if (has_err) try c.previewRail(t, e.stderr, width, if (open) 0 else 10, false, t.colors.red, null, t.colors.red, i);
        }
        if (e.truncated) {
            try c.span("  │ ", t.colors.amber, null, 0);
            try c.line("[output truncated]", t.colors.amber, false, i);
        }
    }
    pub fn needsSeparatorBetween(frame: view.Frame, prev_idx: usize, next_idx: usize) bool {
        const entries = frame.state.entries.items;
        if (prev_idx >= entries.len or next_idx >= entries.len) return false;
        // Keep one blank cell row between transcript blocks so dense
        // thought/step sequences stay readable in a terminal grid.
        return true;
    }
    pub fn transcript(c: *Content, terminal: anytype, frame: view.Frame, width: u32) !void {
        try c.renderRange(terminal, frame, width, 0, frame.state.entries.items.len, false);
    }
    pub fn renderRange(c: *Content, terminal: anytype, frame: view.Frame, width: u32, start_idx: usize, end_idx: usize, emit_trailing_sep: bool) !void {
        const t: Context = terminal.entryContext();
        const entries = frame.state.entries.items;
        var i: usize = start_idx;
        while (i < end_idx) {
            const e = entries[i];
            const fold = e.kind == .thinking and frame.steps == .summary and !frame.thoughtOpen(i) and i + 1 < end_idx and entries[i + 1].kind == .ptc;
            if (fold or e.kind == .ptc) {
                i = try c.pythonGroup(t, frame, width, if (fold) i + 1 else i, fold);
            } else {
                switch (e.kind) {
                    .user => {
                        const body = try text_utils.normalized(c.a, e.text);
                        var lines = std.mem.splitScalar(u8, body, '\n');
                        var line_idx: usize = 0;
                        while (lines.next()) |raw_line| : (line_idx += 1) {
                            const prefix = if (line_idx == 0) "› " else "  ";
                            if (line_idx == 0) {
                                try c.span(prefix, t.colors.accent, t.colors.user_bg, Attr.BOLD);
                            } else {
                                try c.span(prefix, t.colors.muted, t.colors.user_bg, 0);
                            }
                            try c.span(raw_line, t.colors.fg_bright, t.colors.user_bg, 0);
                            const cells = try text_utils.countLineCells(prefix) + try text_utils.countLineCells(raw_line);
                            if (cells < width) {
                                const pad = try c.a.alloc(u8, width - cells);
                                @memset(pad, ' ');
                                try c.span(pad, t.colors.fg_bright, t.colors.user_bg, 0);
                            }
                            try c.span("\n", t.colors.fg, null, 0);
                            try c.owners.append(c.a, .{ .entry = i });
                        }
                    },
                    .assistant => {
                        if (e.private) {
                            try c.lineStyled("┆ private (/btw)", t.colors.purple, t.colors.purple_bg, Attr.BOLD, i);
                            try c.markdownAligned(t, e, i, width, 2);
                        } else {
                            try c.markdownAligned(t, e, i, width, 2);
                        }
                    },
                    .thinking => try c.thought(t, frame, i, width),
                    .system => {
                        const tone_color = switch (e.tone) {
                            .warn => t.colors.amber,
                            .@"error" => t.colors.red,
                            .success => t.colors.green,
                            .info => t.colors.dim,
                        };
                        const text_color = switch (e.tone) {
                            .warn, .@"error" => tone_color,
                            .success, .info => t.colors.muted,
                        };
                        const body = try text_utils.normalized(c.a, e.text);
                        try c.span("• ", tone_color, null, Attr.BOLD);
                        try c.span(body, text_color, null, 0);
                        try c.span("\n", text_color, null, 0);
                        try c.owners.appendNTimes(c.a, .{ .entry = i }, std.mem.count(u8, body, "\n") + 1);
                    },
                    .compact => {
                        const body = try text_utils.normalized(c.a, e.text);
                        try c.span("• ", t.colors.purple, null, Attr.BOLD);
                        try c.span(body, t.colors.muted, null, 0);
                        try c.span("\n", t.colors.muted, null, 0);
                        try c.owners.appendNTimes(c.a, .{ .entry = i }, std.mem.count(u8, body, "\n") + 1);
                    },
                    .skill => {
                        try c.span("• ", t.colors.purple, null, Attr.BOLD);
                        try c.span(try c.a.print("Skill loaded: {s}", .{e.text}), t.colors.fg, null, 0);
                        try c.span(try c.a.print(" [{s}, via {s}]\n", .{ e.source, e.via }), t.colors.dim, null, 0);
                        try c.owners.append(c.a, .{ .entry = i });
                    },
                    .shell => try c.shell(t, frame, e, i, width, frame.toolOpen(i, null)),
                    .mcp => {
                        const running = e.ok == null;
                        const failed = e.ok == false;
                        const glyph = if (running) text_utils.spinnerGlyph(frame.spinner_frame) else if (e.ok.?) "•" else "✕";
                        const status_text = if (running) "running" else try c.a.print("{s} · {d}ms", .{ if (e.ok.?) "done" else "failed", e.duration_ms });
                        const glyph_color = if (running) t.colors.cyan else if (failed) t.colors.red else t.colors.green;
                        const hdr_color = if (running) t.colors.fg_bright else if (failed) t.colors.red else t.colors.muted;
                        const hdr_attrs: u32 = if (running or failed) Attr.BOLD else 0;
                        try c.span(glyph, glyph_color, null, Attr.BOLD);
                        try c.span(try c.a.print(" mcp.{s}.{s}", .{ e.server, e.tool }), hdr_color, null, hdr_attrs);
                        try c.span(try c.a.print(" [{s}] · {s}\n", .{ if (e.read_only) "ro" else "rw", status_text }), t.colors.dim, null, 0);
                        try c.owners.append(c.a, .{ .entry = i });
                        if (e.args_summary.len > 0) try c.previewRail(t, try c.a.print("args: {s}", .{e.args_summary}), width, if (frame.toolOpen(i, null)) 0 else 1, false, t.colors.dim, null, t.colors.border_dim, i);
                        if (e.error_text.len > 0) try c.appendRailLines(e.error_text, t.colors.red, t.colors.red, null, i);
                    },
                    .ptc => unreachable,
                }
                i += 1;
            }
            if ((i < end_idx and needsSeparatorBetween(frame, i - 1, i)) or (i == end_idx and emit_trailing_sep)) try c.line("", t.colors.fg, false, i - 1);
        }
    }
};
