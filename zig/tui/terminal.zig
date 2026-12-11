const std = @import("std");
const ot = @import("opentui");
const view = @import("view.zig");
const state = @import("state.zig");
const Reply = @import("terminal_markdown.zig").Reply;
const Host = @import("terminal_io.zig").Host;
const Allocator = std.mem.Allocator;
const Handle = ot.context.Handle;
const Attr = ot.TextAttributes;

const Appearance = @import("theme.zig");
const Theme = Appearance.Theme;

const spinner_frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

fn spinnerGlyph(frame: usize) []const u8 {
    return spinner_frames[frame % spinner_frames.len];
}

fn hasRunningEntry(s: *const state.State) bool {
    for (s.entries.items) |e| switch (e.kind) {
        .thinking => if (!e.complete) return true,
        .ptc, .mcp => if (e.ok == null) return true,
        .shell => if (e.exit_code == null) return true,
        else => {},
    };
    return false;
}

fn firstNonEmptyLine(bytes: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (trimmed.len > 0) return trimmed;
    }
    return "";
}

fn formatDurationSec(a: Allocator, total_s: u64) ![]const u8 {
    if (total_s < 60) return a.print("{d}s", .{total_s});
    if (total_s < 3600) return a.print("{d}m {d}s", .{ total_s / 60, total_s % 60 });
    return a.print("{d}h {d}m", .{ total_s / 3600, (total_s % 3600) / 60 });
}

fn activeActivity(a: Allocator, s: *const state.State) !struct { label: []const u8, amber: bool } {
    if (s.panels.approval() != null or s.panels.trust() != null) {
        return .{ .label = "Waiting for approval", .amber = true };
    }
    var i = s.entries.items.len;
    while (i > 0) {
        i -= 1;
        const e = s.entries.items[i];
        switch (e.kind) {
            .user => break,
            .ptc => if (e.ok == null) {
                const step = try @import("step_summary.zig").step(a, e.code);
                return .{
                    .label = if (step.len > 0) try a.print("Running Python · {s}", .{step}) else "Running Python",
                    .amber = false,
                };
            },
            .shell => if (e.exit_code == null) {
                const cmd = firstNonEmptyLine(e.command);
                return .{
                    .label = if (cmd.len > 0) try a.print("Running ! {s}", .{cmd}) else "Running shell",
                    .amber = false,
                };
            },
            .mcp => if (e.ok == null) {
                return .{
                    .label = try a.print("Calling mcp.{s}.{s}", .{ e.server, e.tool }),
                    .amber = false,
                };
            },
            .thinking => if (!e.complete) {
                return .{ .label = "Thinking", .amber = false };
            },
            .assistant => if (!e.complete) {
                return .{ .label = "Responding", .amber = false };
            },
            else => {},
        }
    }
    return .{ .label = "Working", .amber = false };
}

// OpenTUI's rope treats CR, CRLF and LF as one logical line break. Use the
// same representation for text ranges, visual previews and mouse hit mapping.
fn normalized(a: Allocator, bytes: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, bytes, '\r') == null) return bytes;
    const copy = try std.mem.replaceOwned(u8, a, bytes, "\r\n", "\n");
    std.mem.replaceScalar(u8, copy, '\r', '\n');
    return copy;
}

fn countLineCells(line: []const u8) !u32 {
    return ot.Context.measureEditText(line, 4, .hidden, .unicode);
}

fn fitCells(t: *Terminal, a: Allocator, source: []const u8, max_cells: u32) ![]const u8 {
    if (source.len == 0 or max_cells == 0) return "";
    try t.ctx.textBufferSetText(t.detail_document, source);
    const buffer = (try t.ctx.raw().getTextBuffer(t.detail_document)).buffer;
    if (buffer.measureText(source) <= max_cells) return source;
    if (max_cells == 1) return "…";
    const byte = @min(buffer.byteAtCell(max_cells - 1, false), source.len);
    return a.print("{s}…", .{std.mem.trimEnd(u8, source[0..byte], " ")});
}

const Content = struct {
    a: Allocator,
    text: std.ArrayList(u8) = .empty,
    chunks: std.ArrayList(ot.context.StyledTextChunk) = .empty,
    owners: std.ArrayList(view.Hit) = .empty,

    fn span(c: *Content, bytes: []const u8, color: ot.RGBA, bg_color: ?ot.RGBA, attrs: u32) !void {
        if (bytes.len == 0) return;
        try c.text.appendSlice(c.a, bytes);
        try c.chunks.append(c.a, .{ .byte_count = @intCast(bytes.len), .foreground = color, .background = bg_color, .attributes = attrs });
    }
    fn lineStyled(c: *Content, source: []const u8, color: ot.RGBA, bg_color: ?ot.RGBA, attrs: u32, entry: usize) !void {
        const bytes = try normalized(c.a, source);
        try c.text.appendSlice(c.a, bytes);
        try c.text.append(c.a, '\n');
        try c.chunks.append(c.a, .{ .byte_count = @intCast(bytes.len + 1), .foreground = color, .background = bg_color, .attributes = attrs });
        try c.owners.appendNTimes(c.a, .{ .entry = entry }, std.mem.count(u8, bytes, "\n") + 1);
    }
    fn line(c: *Content, source: []const u8, color: ot.RGBA, bold: bool, entry: usize) !void {
        try c.lineStyled(source, color, null, if (bold) Attr.BOLD else 0, entry);
    }
    fn preview(c: *Content, t: *Terminal, source: []const u8, width: u32, limit: u32, tail: bool, color: ot.RGBA, bg_color: ?ot.RGBA, entry: usize) !void {
        const bytes = std.mem.trimEnd(u8, try normalized(c.a, source), "\n");
        if (bytes.len == 0) return;
        if (limit == 0) return c.lineStyled(bytes, color, bg_color, 0, entry);
        const ctx = t.ctx;
        try ctx.textBufferSetText(t.detail_document, bytes);
        try ctx.textViewSetViewport(t.detail_view, .{ .x = 0, .y = 0, .width = width, .height = limit }, false);
        const native = (try ctx.raw().getTextBufferView(t.detail_view)).view;
        const count = native.getVirtualLineCount();
        if (count <= limit) return c.lineStyled(bytes, color, bg_color, 0, entry);

        // Cut at the native grapheme/word-wrap boundary, including a long line
        // of CJK output in the middle of a still-running process.
        const cut = if (tail) count - limit else limit;
        try ctx.textViewSetViewport(t.detail_view, .{ .x = 0, .y = cut, .width = width, .height = 1 }, false);
        const visible = native.getVirtualLines();
        const buffer = (try ctx.raw().getTextBuffer(t.detail_document)).buffer;
        const byte = buffer.byteAtCell(visible[0].document_cell_offset, true);
        const note = try c.a.print("… {d} more {s}", .{ count - limit, if (count - limit == 1) "row" else "rows" });
        if (tail) try c.line(note, t.colors.dim, false, entry);
        try c.lineStyled(if (tail) bytes[byte..] else std.mem.trimEnd(u8, bytes[0..byte], " \n"), color, bg_color, 0, entry);
        if (!tail) try c.line(note, t.colors.dim, false, entry);
    }
    fn markdown(c: *Content, t: *Terminal, e: state.Entry, i: usize, width: u32, bullet: bool) !void {
        const slot = &t.replies.items[i];
        if (slot.* == null) slot.* = .{ .arena = .init(t.a) };
        const reply = &slot.*.?;
        reply.update(&t.markdown_scratch, e.text, e.complete, width, t.colors) catch |err| switch (err) {
            error.SourceLimit, error.BlockLimit => {
                if (bullet and e.text.len > 0) try c.span("• ", t.colors.fg_bright, null, Attr.BOLD);
                return c.line(e.text, t.colors.fg, false, i);
            },
            else => return err,
        };
        if (bullet and reply.text.len > 0) try c.span("• ", t.colors.fg_bright, null, Attr.BOLD);
        try c.text.appendSlice(c.a, reply.text);
        try c.chunks.appendSlice(c.a, reply.chunks);
        try c.owners.appendNTimes(c.a, .{ .entry = i }, std.mem.count(u8, reply.text, "\n"));
    }
    fn thought(c: *Content, t: *Terminal, f: view.Frame, i: usize, width: u32) !void {
        const e = f.state.entries.items[i];
        if (!e.complete) {
            try c.span(spinnerGlyph(f.spinner_frame), t.colors.cyan, null, Attr.BOLD);
            try c.span(" Thinking", t.colors.fg_bright, null, Attr.BOLD | Attr.ITALIC);
            try c.span(" (ctrl+t)\n", t.colors.dim, null, 0);
            try c.owners.append(c.a, .{ .entry = i });
            if (f.thoughtOpen(i)) {
                try c.markdown(t, e, i, width, false);
            } else {
                const trimmed = std.mem.trim(u8, e.text, " \t\r\n");
                if (trimmed.len > 0) try c.preview(t, trimmed, width, 4, true, t.colors.muted, null, i);
            }
        } else if (f.thoughtOpen(i)) {
            try c.span("▾ Thought", t.colors.muted, null, Attr.BOLD | Attr.ITALIC);
            try c.span(" (ctrl+t)\n", t.colors.dim, null, 0);
            try c.owners.append(c.a, .{ .entry = i });
            try c.markdown(t, e, i, width, false);
        } else {
            const first = firstNonEmptyLine(e.text);
            try c.span("▸ Thought", t.colors.muted, null, Attr.ITALIC);
            if (first.len > 0) {
                try c.span(" · ", t.colors.dim, null, 0);
                try c.span(first, t.colors.muted, null, Attr.ITALIC);
            }
            try c.span(" (ctrl+t)\n", t.colors.dim, null, 0);
            try c.owners.append(c.a, .{ .entry = i });
        }
    }
    fn pythonCode(c: *Content, t: *Terminal, source: []const u8, i: usize) !void {
        const code = try normalized(c.a, source);
        try c.text.appendSlice(c.a, code);
        try @import("code_highlight.zig").append(c.a, &c.chunks, code, .python, t.colors);
        try c.owners.appendNTimes(c.a, .{ .entry = i }, std.mem.count(u8, code, "\n"));
        try c.line("", t.colors.fg, false, i);
    }
    fn pythonGroup(c: *Content, t: *Terminal, f: view.Frame, width: u32, start: usize, folded_thought: bool) !usize {
        const summary = @import("step_summary.zig");
        const entries = f.state.entries.items;
        const spin = spinnerGlyph(f.spinner_frame);
        var end = start;
        var done: usize = 0;
        var elapsed: i64 = 0;
        var failed = false;
        var any_open = false;
        while (end < entries.len and entries[end].kind == .ptc) : (end += 1) {
            const e = entries[end];
            if (e.ok != null) done += 1;
            elapsed += e.duration_ms;
            failed = failed or e.ok == false or e.error_text.len != 0;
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
            const status_text = if (running) "running" else try c.a.print("{d}ms", .{e.duration_ms});
            const step_glyph = if (running) spin else if (err) "✕" else "✓";
            const raw_step = try summary.step(c.a, e.code);
            const reserve: u32 = @intCast(5 + status_text.len);
            const step_text = if (!open and width > reserve + 4) try fitCells(t, c.a, raw_step, width -| reserve) else raw_step;
            try c.span(step_glyph, if (err) t.colors.red else if (running) t.colors.cyan else t.colors.green, null, Attr.BOLD);
            try c.span(try c.a.print(" {s}", .{step_text}), if (err) t.colors.red else t.colors.fg, null, 0);
            try c.span(try c.a.print(" · {s}\n", .{status_text}), if (running) t.colors.cyan else t.colors.dim, null, 0);
            try c.owners.append(c.a, .{ .entry = start });
            if (open) try c.pythonCode(t, e.code, start);
            if (open or running) {
                const trimmed = std.mem.trimEnd(u8, e.stdout, "\r\n");
                if (trimmed.len > 0) {
                    try c.preview(t, trimmed, width, if (open) 0 else 4, running, t.colors.muted, null, start);
                }
            }
            if (e.error_text.len > 0) try c.lineStyled(e.error_text, t.colors.red, t.colors.red_bg, 0, start);
            if (e.truncated and open) try c.line("[output truncated]", t.colors.amber, false, start);
            return end;
        }
        const bullet_color = if (done < n) t.colors.cyan else if (failed) t.colors.red else t.colors.green;
        const hint = if (width < 64) "" else if (f.steps == .code) " (ctrl+o to fold)" else " (ctrl+o to expand)";
        try c.span(if (done < n) spin else "•", bullet_color, null, Attr.BOLD);
        if (compact) {
            try c.span(try c.a.print(" Python · {s}", .{try summary.group(c.a, entries[start..end], folded_thought)}), t.colors.fg_bright, null, Attr.BOLD);
            if (elapsed != 0) try c.span(try c.a.print(" · {d}ms", .{elapsed}), t.colors.dim, null, 0);
        } else if (done < n) {
            try c.span(try c.a.print(" Python · running ({d}/{d})", .{ done, n }), t.colors.fg_bright, null, Attr.BOLD);
        } else {
            try c.span(try c.a.print(" Python ({d} {s}", .{ n, if (n == 1) "step" else "steps" }), t.colors.fg_bright, null, Attr.BOLD);
            try c.span(try c.a.print(" · {d}ms)", .{elapsed}), t.colors.dim, null, 0);
        }
        try c.span(hint, t.colors.dim, null, 0);
        try c.span("\n", t.colors.dim, null, 0);
        try c.owners.append(c.a, .{ .group = start });

        var last_visible: ?usize = null;
        for (entries[start..end], start..) |e, i| {
            const running = e.ok == null;
            const err = e.ok == false or e.error_text.len != 0;
            if (!compact or running or err) last_visible = i;
        }
        for (entries[start..end], start..) |e, i| {
            const running = e.ok == null;
            const err = e.ok == false or e.error_text.len != 0;
            if (compact and !running and !err) continue;
            const open = f.toolOpen(i, start);
            const status_text = if (running) "running" else try c.a.print("{d}ms", .{e.duration_ms});
            const step_glyph = if (running) spin else if (err) "✕" else "✓";
            const branch = if (last_visible != null and i == last_visible.?) "  └ " else "  ├ ";
            const raw_step = try summary.step(c.a, e.code);
            const reserve: u32 = @intCast(9 + status_text.len);
            const step_text = if (!open and width > reserve + 4) try fitCells(t, c.a, raw_step, width -| reserve) else raw_step;
            try c.span(branch, t.colors.dim, null, 0);
            try c.span(step_glyph, if (err) t.colors.red else if (running) t.colors.cyan else t.colors.green, null, Attr.BOLD);
            try c.span(try c.a.print(" {s}", .{step_text}), if (err) t.colors.red else t.colors.fg, null, 0);
            try c.span(try c.a.print(" · {s}\n", .{status_text}), if (running) t.colors.cyan else t.colors.dim, null, 0);
            try c.owners.append(c.a, .{ .entry = i });
            if (open) try c.pythonCode(t, e.code, i);
            if (open or running) {
                const trimmed = std.mem.trimEnd(u8, e.stdout, "\r\n");
                if (trimmed.len > 0) {
                    const out = if (open or running) trimmed else try c.a.print("    └ {s}", .{trimmed});
                    try c.preview(t, out, width, if (open) 0 else 4, running, t.colors.muted, null, i);
                }
            }
            if (e.error_text.len > 0) try c.lineStyled(e.error_text, t.colors.red, t.colors.red_bg, 0, i);
            if (e.truncated and open) try c.line("[output truncated]", t.colors.amber, false, i);
        }
        return end;
    }
    fn shell(c: *Content, t: *Terminal, f: view.Frame, e: state.Entry, i: usize, width: u32, open: bool) !void {
        const running = e.exit_code == null;
        const result = if (running)
            try c.a.print("{s} running", .{spinnerGlyph(f.spinner_frame)})
        else if (e.cancelled)
            "cancelled"
        else if (e.timed_out)
            "timed out"
        else
            try c.a.print("exit {d}", .{e.exit_code.?});
        const duration = if (running) "" else try c.a.print(" · {d}ms", .{e.duration_ms});
        const bullet = if (running) spinnerGlyph(f.spinner_frame) else "•";
        const bullet_color = if (running) t.colors.cyan else if (e.cancelled or e.timed_out) t.colors.amber else if (e.ok == false) t.colors.red else t.colors.green;
        const meta_color = if (running) t.colors.cyan else if (e.cancelled or e.timed_out) t.colors.amber else if (e.ok == false) t.colors.red else t.colors.dim;
        const cmd = try normalized(c.a, e.command);
        const tail = try c.a.print(" · {s}{s}\n", .{ result, duration });
        try c.span(bullet, bullet_color, null, Attr.BOLD);
        try c.span(" Ran ", t.colors.fg_bright, null, Attr.BOLD);
        try c.span("! ", t.colors.pink, null, Attr.BOLD);
        try c.span(cmd, t.colors.fg_bright, null, Attr.BOLD);
        try c.span(tail, meta_color, null, 0);
        try c.owners.appendNTimes(c.a, .{ .entry = i }, std.mem.count(u8, cmd, "\n") + 1);
        if (running) {
            try c.preview(t, try std.mem.concat(c.a, u8, &.{ e.stdout, e.stderr }), width, if (open) 0 else 6, true, t.colors.muted, null, i);
        } else {
            const has_out = std.mem.trim(u8, e.stdout, &std.ascii.whitespace).len > 0;
            const has_err = std.mem.trim(u8, e.stderr, &std.ascii.whitespace).len > 0;
            if (!has_out and !has_err) try c.line("  └ (no output)", t.colors.dim, false, i);
            if (has_out) {
                const out = try c.a.print("  └ {s}", .{std.mem.trimEnd(u8, e.stdout, "\r\n")});
                try c.preview(t, out, width, if (open) 0 else 10, false, if (open) t.colors.fg else t.colors.muted, null, i);
            }
            if (has_err) try c.preview(t, e.stderr, width, if (open) 0 else 10, false, t.colors.red, t.colors.red_bg, i);
        }
        if (e.truncated) try c.line("[output truncated]", t.colors.amber, false, i);
    }
    fn transcript(c: *Content, t: *Terminal, frame: view.Frame, width: u32) !void {
        try c.renderRange(t, frame, width, 0, frame.state.entries.items.len, false);
    }
    fn renderRange(c: *Content, t: *Terminal, frame: view.Frame, width: u32, start_idx: usize, end_idx: usize, emit_trailing_sep: bool) !void {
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
                        const body = try normalized(c.a, e.text);
                        try c.span(" › ", t.colors.muted, t.colors.user_bg, Attr.BOLD);
                        try c.span(body, t.colors.fg_bright, t.colors.user_bg, 0);
                        try c.span(" \n", t.colors.fg_bright, t.colors.user_bg, 0);
                        try c.owners.appendNTimes(c.a, .{ .entry = i }, std.mem.count(u8, body, "\n") + 1);
                    },
                    .assistant => {
                        if (e.private) {
                            try c.lineStyled("┆ private (/btw)", t.colors.purple, t.colors.purple_bg, Attr.BOLD, i);
                            try c.markdown(t, e, i, width, false);
                        } else {
                            if (e.worked_ms >= 1000 or (e.worked_steps > 1 and e.worked_ms > 0)) {
                                const dur = try formatDurationSec(c.a, @intCast(@max(1, @divTrunc(e.worked_ms + 500, 1000))));
                                const summary_line = if (e.worked_steps > 1)
                                    try c.a.print("• Worked for {s} · {d} steps", .{ dur, e.worked_steps })
                                else
                                    try c.a.print("• Worked for {s}", .{dur});
                                try c.line(summary_line, t.colors.dim, false, i);
                            }
                            try c.markdown(t, e, i, width, true);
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
                        const body = try normalized(c.a, e.text);
                        try c.span("• ", tone_color, null, Attr.BOLD);
                        try c.span(body, text_color, null, 0);
                        try c.span("\n", text_color, null, 0);
                        try c.owners.appendNTimes(c.a, .{ .entry = i }, std.mem.count(u8, body, "\n") + 1);
                    },
                    .compact => {
                        const body = try normalized(c.a, e.text);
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
                        const glyph = if (running) spinnerGlyph(frame.spinner_frame) else if (e.ok.?) "•" else "✕";
                        const status_text = if (running) "running" else try c.a.print("{s} · {d}ms", .{ if (e.ok.?) "done" else "failed", e.duration_ms });
                        const hdr_color = if (running) t.colors.cyan else if (e.ok.?) t.colors.green else t.colors.red;
                        try c.span(glyph, hdr_color, null, Attr.BOLD);
                        try c.span(try c.a.print(" mcp.{s}.{s}", .{ e.server, e.tool }), t.colors.fg_bright, null, Attr.BOLD);
                        try c.span(try c.a.print(" [{s}] · {s}\n", .{ if (e.read_only) "ro" else "rw", status_text }), t.colors.dim, null, 0);
                        try c.owners.append(c.a, .{ .entry = i });
                        if (e.args_summary.len > 0) try c.preview(t, try c.a.print("  └ args: {s}", .{e.args_summary}), width, if (frame.toolOpen(i, null)) 0 else 1, false, t.colors.muted, null, i);
                        if (e.error_text.len > 0) try c.lineStyled(e.error_text, t.colors.red, t.colors.red_bg, 0, i);
                    },
                    .ptc => unreachable,
                }
                i += 1;
            }
            if (i < end_idx or emit_trailing_sep) try c.line("", t.colors.fg, false, i - 1);
        }
    }
};

fn settledPrefixLen(frame: view.Frame) usize {
    const entries = frame.state.entries.items;
    var i: usize = 0;
    while (i < entries.len) {
        const e = entries[i];
        const fold = e.kind == .thinking and frame.steps == .summary and !frame.thoughtOpen(i) and i + 1 < entries.len and entries[i + 1].kind == .ptc;
        if (fold or e.kind == .ptc) {
            const start = if (fold) i + 1 else i;
            var end = start;
            while (end < entries.len and entries[end].kind == .ptc) : (end += 1) {
                if (entries[end].ok == null) return i;
            }
            if (end == entries.len) return i;
            i = end;
            continue;
        }
        switch (e.kind) {
            .assistant, .thinking => {
                if (!e.complete or i + 1 == entries.len) return i;
            },
            .shell => if (e.exit_code == null) return i,
            .mcp => if (e.ok == null) return i,
            .user => if (e.pending_echo) return i,
            .compact, .skill, .system => {},
            .ptc => unreachable,
        }
        i += 1;
    }
    return i;
}

pub const Terminal = struct {
    a: Allocator,
    host: Host,
    ctx: *ot.Context,
    canvas: Handle,
    document: Handle,
    viewport: Handle,
    detail_document: Handle,
    detail_view: Handle,
    width: u32,
    height: u32,
    offset: u32 = 0,
    max_scroll: u32 = 0,
    home: []const u8,
    drawer_top: u32 = 0,
    drawer: ?struct { x: u32, y: u32, height: u32 } = null,
    hits: std.ArrayList(?Target) = .empty,
    markdown_scratch: std.heap.ArenaAllocator,
    replies: std.ArrayList(?Reply) = .empty,
    owners: std.ArrayList(view.Hit) = .empty,
    prefix: PrefixCache = .{},
    last_chat: ?ChatKey = null,
    theme: ?Theme = null,
    last_composer_bg: ?ot.RGBA = null,
    colors: *const Appearance.Colors = Theme.dark.colors(),
    const Target = struct { hit: view.Hit, left: u32, right: u32 };
    const PrefixKey = struct { theme: Theme, generation: usize, timeline_gen: usize, width: u32, disclosure_revision: usize, steps: view.Steps, thinking: bool };
    const PrefixCache = struct {
        key: ?PrefixKey = null,
        count: usize = 0,
        has_trailing_sep: bool = false,
        text: std.ArrayList(u8) = .empty,
        chunks: std.ArrayList(ot.context.StyledTextChunk) = .empty,
        owners: std.ArrayList(view.Hit) = .empty,

        fn clear(self: *PrefixCache) void {
            self.key = null;
            self.count = 0;
            self.has_trailing_sep = false;
            self.text.clearRetainingCapacity();
            self.chunks.clearRetainingCapacity();
            self.owners.clearRetainingCapacity();
        }

        fn deinit(self: *PrefixCache, a: Allocator) void {
            self.text.deinit(a);
            self.chunks.deinit(a);
            self.owners.deinit(a);
        }
    };
    const ChatKey = struct { theme: Theme, generation: usize, revision: usize, count: usize, width: u32, disclosure_revision: usize, steps: view.Steps, thinking: bool, spinner: usize };

    fn clearReplies(t: *Terminal) void {
        for (t.replies.items) |*slot| if (slot.*) |*r| r.deinit();
        t.replies.clearRetainingCapacity();
    }

    pub fn init(a: Allocator, io: std.Io, env: *const std.process.Environ.Map) !Terminal {
        var host = try Host.initWithEnv(a, io, env);
        errdefer host.deinit();
        return initSurface(a, host, env.get("HOME") orelse "");
    }
    fn initSurface(a: Allocator, host: Host, home: []const u8) !Terminal {
        const ctx = host.ctx;
        const canvas = try ctx.createBuffer(host.width, host.height, .{});
        errdefer ctx.destroy(canvas) catch {};
        const document = try ctx.createTextBuffer(.unicode);
        errdefer ctx.destroy(document) catch {};
        const vp = try ctx.createTextBufferView(document);
        try ctx.textViewCommand(vp, .{ .wrap_mode = .word });
        const detail_document = try ctx.createTextBuffer(.unicode);
        errdefer ctx.destroy(detail_document) catch {};
        const detail_view = try ctx.createTextBufferView(detail_document);
        try ctx.textViewCommand(detail_view, .{ .wrap_mode = .word });
        return .{ .home = home, .detail_document = detail_document, .detail_view = detail_view, .a = a, .markdown_scratch = .init(a), .host = host, .ctx = ctx, .width = host.width, .height = host.height, .canvas = canvas, .document = document, .viewport = vp };
    }
    fn applyTheme(t: *Terminal, theme: Theme, p: *prompt.Prompt) !void {
        if (t.theme == theme) return;
        const colors = theme.colors();
        const defaults: ot.context.TextDefaults = .{ .fields = .{ .foreground = true }, .foreground = colors.fg };
        try t.ctx.textBufferSetDefaults(t.document, defaults);
        try t.ctx.textBufferSetDefaults(t.detail_document, defaults);
        try t.ctx.editSetDefaults(p.editor.edit, defaults);
        try t.ctx.setSelectionColors(colors.hl_bg, colors.hl_fg);
        t.colors = colors;
        t.theme = theme;
        t.last_composer_bg = null;
    }
    pub fn deinit(t: *Terminal) void {
        t.deinitSurface();
        t.host.deinit();
    }
    fn deinitSurface(t: *Terminal) void {
        t.clearReplies();
        t.replies.deinit(t.a);
        t.markdown_scratch.deinit();
        t.prefix.deinit(t.a);
        t.owners.deinit(t.a);
        t.hits.deinit(t.a);
        t.ctx.destroy(t.detail_document) catch {};
        t.ctx.destroy(t.document) catch {};
        t.ctx.destroy(t.canvas) catch {};
    }
    pub fn nextEvent(t: *Terminal, timeout_ms: i32, wake_fd: ?std.posix.fd_t) !view.Event {
        const ev = try t.host.nextEvent(timeout_ms, wake_fd);
        if (ev == .resize) try t.resizeSurface();
        return ev;
    }
    fn resizeSurface(t: *Terminal) !void {
        if (t.width == t.host.width and t.height == t.host.height) return;
        try t.ctx.resizeBuffer(t.canvas, t.host.width, t.host.height);
        t.width = t.host.width;
        t.height = t.host.height;
    }
    pub fn copy(t: *Terminal, bytes: []const u8) !void {
        try t.host.copy(bytes);
    }
    pub fn setStatus(t: *Terminal, value: state.TerminalStatus) !void {
        try t.host.setStatus(value);
    }
    /// Positive lines move toward older entries. Zero offset follows the latest output.
    pub fn scroll(t: *Terminal, delta: i32) void {
        t.offset = @intCast(std.math.clamp(@as(i64, t.offset) + delta, 0, t.max_scroll));
    }
    pub fn wheel(t: *Terminal, x: u32, y: u32, up: bool) void {
        if (t.drawer) |r| {
            if (x >= r.x and y >= r.y and y < r.y + r.height) {
                t.drawer_top = if (up) t.drawer_top -| 3 else t.drawer_top +| 3;
                return;
            }
        }
        t.scroll(if (up) 3 else -3);
    }
    pub fn click(t: *Terminal, x: u32, y: u32) ?view.Hit {
        if (y >= t.hits.items.len) return null;
        const target = t.hits.items[y] orelse return null;
        if (x < target.left or x >= target.right) return null;
        return switch (target.hit) {
            .prompt => |pt| .{ .prompt = .{ .x = x - target.left, .y = pt.y } },
            else => target.hit,
        };
    }
    fn label(t: *Terminal, x: u32, y: u32, bytes: []const u8, color: ot.RGBA, bold: bool) !void {
        try t.fitted(x, y, t.width -| x, bytes, color, bold);
    }
    fn fitted(t: *Terminal, x: u32, y: u32, width: u32, bytes: []const u8, color: ot.RGBA, bold: bool) !void {
        try t.fittedBg(x, y, width, bytes, color, null, if (bold) Attr.BOLD else 0);
    }
    fn fittedBg(t: *Terminal, x: u32, y: u32, width: u32, bytes: []const u8, color: ot.RGBA, bg_color: ?ot.RGBA, attrs: u32) !void {
        if (width == 0 or x >= t.width or y >= t.height) return;
        // The native single-row draw accepts at most 64 KiB. Long modal rows
        // (for example a file preview) can exceed that before they are fitted.
        var end = @min(bytes.len, ot.abi.OT_BUFFER_TEXT_BYTES_MAX);
        while (end < bytes.len and end > 0 and bytes[end] & 0xc0 == 0x80) end -= 1;
        const line = bytes[0 .. std.mem.indexOfAny(u8, bytes[0..end], "\r\n") orelse end];
        try t.ctx.drawBuffer(t.canvas, null, &.{
            .operation = .text,
            .x = @intCast(x),
            .y = @intCast(y),
            .fit = .{ .max_width = @min(width, t.width - x), .ellipsis = true },
            .foreground = color,
            .background = bg_color,
            .attributes = attrs,
        }, line, "");
    }
    fn displayWorkspace(t: *const Terminal, a: Allocator, workspace: []const u8) ![]const u8 {
        const in_home = t.home.len > 0 and std.mem.startsWith(u8, workspace, t.home) and (workspace.len == t.home.len or workspace[t.home.len] == '/');
        return if (in_home) a.print("~{s}", .{workspace[t.home.len..]}) else workspace;
    }
    fn chat(t: *Terminal, f: view.Frame, a: Allocator, top: u32, rows: u32, width: u32) !void {
        if (rows == 0) return;
        const ctx = t.ctx;
        if (f.state.entries.items.len == 0) {
            t.offset = 0;
            t.max_scroll = 0;
            t.prefix.clear();
            if (t.last_chat != null) {
                t.last_chat = null;
                t.clearReplies();
                try ctx.textBufferClear(t.document, false);
            }
            const s = f.state;
            const header_y = top + (if (rows >= 4) @as(u32, 1) else 0);
            try t.fitted(2, header_y, @min(width, 3), ">_", t.colors.accent, true);
            if (width > 4) try t.fitted(5, header_y, width -| 4, "pylon", t.colors.fg_bright, true);
            if (width > 11) try t.fitted(11, header_y, width -| 10, "(Ready)", t.colors.muted, false);
            if (header_y + 1 < top + rows) {
                const path = try t.displayWorkspace(a, s.workspace);
                try t.fitted(5, header_y + 1, width -| 4, if (path.len > 0) path else ".", t.colors.muted, false);
            }
            return;
        }
        const native = (try ctx.raw().getTextBufferView(t.viewport)).view;
        // A visual row number changes when the terminal rewraps. Retain the
        // logical row and cell at the top while the user is reading history.
        const anchor: ?struct { row: u32, col: u32 } = if (t.offset > 0 and t.last_chat != null and t.last_chat.?.generation == f.state.attachment_generation and t.last_chat.?.width != width) blk: {
            const visible = native.getVirtualLines();
            if (visible.len != 0) break :blk .{ .row = @intCast(visible[0].source_line), .col = visible[0].source_col_start };
            break :blk null;
        } else null;
        const live_spinner = if (hasRunningEntry(f.state)) f.spinner_frame % spinner_frames.len else 0;
        const key: ChatKey = .{ .theme = f.state.theme, .generation = f.state.attachment_generation, .revision = f.state.transcript_revision, .count = f.state.entries.items.len, .width = width, .disclosure_revision = if (f.disclosures) |d| d.revision else 0, .steps = f.steps, .thinking = f.thinking_expanded, .spinner = live_spinner };
        if (t.last_chat == null or !std.meta.eql(t.last_chat.?, key)) {
            if (t.last_chat != null and t.last_chat.?.generation != key.generation) {
                t.clearReplies();
                t.prefix.clear();
                t.offset = 0;
            }
            const entries = f.state.entries.items;
            while (t.replies.items.len > entries.len) {
                var last = t.replies.pop().?;
                if (last) |*r| r.deinit();
            }
            try t.replies.appendNTimes(t.a, null, entries.len - t.replies.items.len);

            const prefix_key: PrefixKey = .{
                .theme = f.state.theme,
                .generation = f.state.attachment_generation,
                .timeline_gen = f.state.timeline_generation,
                .width = width,
                .disclosure_revision = if (f.disclosures) |d| d.revision else 0,
                .steps = f.steps,
                .thinking = f.thinking_expanded,
            };
            const settled = settledPrefixLen(f);
            if (t.prefix.key == null or !std.meta.eql(t.prefix.key.?, prefix_key) or settled < t.prefix.count) {
                t.prefix.clear();
                t.prefix.key = prefix_key;
            }
            if (settled > t.prefix.count) {
                var p_content: Content = .{ .a = a };
                if (t.prefix.count > 0 and !t.prefix.has_trailing_sep) {
                    try p_content.line("", t.colors.fg, false, t.prefix.count - 1);
                }
                try p_content.renderRange(t, f, width, t.prefix.count, settled, settled < entries.len);
                try t.prefix.text.appendSlice(t.a, p_content.text.items);
                try t.prefix.chunks.appendSlice(t.a, p_content.chunks.items);
                try t.prefix.owners.appendSlice(t.a, p_content.owners.items);
                t.prefix.count = settled;
                t.prefix.has_trailing_sep = settled > 0 and settled < entries.len;
            }

            var c: Content = .{ .a = a };
            if (t.prefix.count > 0) {
                try c.text.appendSlice(a, t.prefix.text.items);
                try c.chunks.appendSlice(a, t.prefix.chunks.items);
                try c.owners.appendSlice(a, t.prefix.owners.items);
                if (!t.prefix.has_trailing_sep and t.prefix.count < entries.len) {
                    try c.line("", t.colors.fg, false, t.prefix.count - 1);
                }
            }
            try c.renderRange(t, f, width, t.prefix.count, entries.len, false);
            try ctx.textBufferSetStyledText(t.document, c.text.items, c.chunks.items);
            t.owners.clearRetainingCapacity();
            try t.owners.appendSlice(t.a, c.owners.items);
            t.last_chat = key;
        }
        var vp: ot.text_buffer_view.Viewport = .{ .x = 0, .y = 0, .width = width, .height = rows };
        try ctx.textViewSetViewport(t.viewport, vp, false);
        const previous_top = if (anchor) |line| native.findVisualLineIndex(line.row, line.col) else t.max_scroll -| t.offset;
        const line_count = native.getVirtualLineCount();
        // The native rope includes an empty line after our final newline.
        t.max_scroll = (line_count -| 1) -| rows;
        vp.y = if (t.offset == 0) t.max_scroll else @min(previous_top, t.max_scroll);
        t.offset = t.max_scroll - vp.y;
        try ctx.textViewSetViewport(t.viewport, vp, false);
        try ctx.drawTextBufferView(t.canvas, null, t.viewport, 1, @intCast(top));
        for (native.getVirtualLines(), 0..) |line, y| if (line.source_line < t.owners.items.len and y + top < t.hits.items.len) {
            t.hits.items[y + top] = .{ .left = 1, .right = width + 1, .hit = t.owners.items[line.source_line] };
        };
    }
    fn variables(t: *Terminal, s: *state.State, a: Allocator, x: u32, y: u32, rows: u32, side: bool) !void {
        if (rows == 0) return;
        t.drawer = .{ .x = x, .y = y, .height = rows };
        const entries = s.panels.rows(.vars);
        const get = @import("state_json.zig").text;
        try t.ctx.fillBufferRect(t.canvas, x, y, t.width -| x, rows, t.colors.surface_soft);
        const header_x = if (side) x + 2 else x + 1;
        const header_y = y;
        if (header_y >= t.height) return;
        try t.fittedBg(header_x, header_y, t.width -| header_x, try a.print("Python · {d} 变量", .{entries.len}), t.colors.fg_bright, t.colors.surface_soft, Attr.BOLD);
        if (t.width -| header_x > 24) try t.fittedBg(t.width -| 9, header_y, 8, "Esc 关闭", t.colors.dim, t.colors.surface_soft, 0);
        const body_y = header_y + 1;
        const body_rows = (y + rows) -| body_y;
        if (body_rows == 0) return;
        var text_out: std.ArrayList(u8) = .empty;
        var spans: std.ArrayList(ot.context.StyledTextChunk) = .empty;
        if (entries.len == 0) {
            const msg = "暂无 Python 变量。";
            try text_out.appendSlice(a, msg);
            try spans.append(a, .{ .byte_count = @intCast(msg.len), .foreground = t.colors.dim, .background = t.colors.surface_soft });
        } else {
            for (entries) |v| {
                const name = get(v, "name");
                const meta = try a.print(" · {s} {s}\n", .{ get(v, "type"), get(v, "size") });
                const prev = try a.print("{s}\n", .{get(v, "preview")});
                if (name.len > 0) {
                    try text_out.appendSlice(a, name);
                    try spans.append(a, .{ .byte_count = @intCast(name.len), .foreground = t.colors.accent, .background = t.colors.surface_soft, .attributes = Attr.BOLD });
                }
                try text_out.appendSlice(a, meta);
                try spans.append(a, .{ .byte_count = @intCast(meta.len), .foreground = t.colors.dim, .background = t.colors.surface_soft });
                try text_out.appendSlice(a, prev);
                try spans.append(a, .{ .byte_count = @intCast(prev.len), .foreground = t.colors.muted, .background = t.colors.surface_soft });
            }
        }
        const ctx = t.ctx;
        try ctx.textBufferSetStyledText(t.detail_document, text_out.items, spans.items);
        var vp: ot.text_buffer_view.Viewport = .{ .x = 0, .y = 0, .width = @max(1, t.width -| header_x -| 1), .height = body_rows };
        try ctx.textViewSetViewport(t.detail_view, vp, false);
        const native_view = (try ctx.raw().getTextBufferView(t.detail_view)).view;
        t.drawer_top = @min(t.drawer_top, native_view.getVirtualLineCount() -| vp.height);
        vp.y = t.drawer_top;
        try ctx.textViewSetViewport(t.detail_view, vp, false);
        try ctx.drawTextBufferView(t.canvas, null, t.detail_view, @intCast(header_x), @intCast(body_y));
    }

    const ModalBounds = struct { x: u32, y: u32, w: u32, h: u32 };
    fn modalBounds(t: *const Terminal, m: view.Modal, chat_top: u32) ModalBounds {
        const status_row = if (t.height > 1) t.height - 1 else t.height;
        const usable_h = status_row -| chat_top;
        // Without a row between the chat area and the status line any box would
        // cover the status bar or fall off the canvas, so the modal renders empty.
        if (usable_h == 0 or t.width == 0) return .{ .x = 0, .y = chat_top, .w = 0, .h = 0 };
        const needed_details: u32 = if (m.details.len > 0) @min(16, @as(u32, @intCast(std.mem.count(u8, m.details, "\n") + 1))) else 0;
        const needed_gap: u32 = if (m.rows_first and m.details.len > 0 and m.rows.len > 0) 1 else 0;
        const needed_input: u32 = @intFromBool(m.search != null);
        const needed_rows: u32 = @intCast(@min(m.rows.len, m.max_rows));
        const needed_h = 2 + needed_input + needed_details + needed_gap + needed_rows;
        return switch (m.placement) {
            .docked => blk: {
                const x: u32 = if (t.width > 12) 1 else 0;
                const w: u32 = @max(1, t.width -| 2 * x);
                const max_h = @min(usable_h, @max(6, t.height * 3 / 4));
                const h: u32 = @max(1, @min(max_h, @max(4, needed_h)));
                break :blk .{ .x = x, .y = status_row -| h, .w = w, .h = h };
            },
            .main_pane => blk: {
                const x: u32 = if (t.width > 12) 1 else 0;
                const w: u32 = @max(1, t.width -| 2 * x);
                break :blk .{ .x = x, .y = chat_top, .w = w, .h = @max(1, usable_h) };
            },
            .centered => blk: {
                const w: u32 = @max(1, @min(t.width -| (if (t.width > 20) @as(u32, 6) else 0), 100));
                const x: u32 = (t.width -| w) / 2;
                const avail_h = @max(1, t.height -| chat_top -| (if (t.height > 9) @as(u32, 3) else 1));
                const h: u32 = @max(1, @min(avail_h, @max(8, needed_h)));
                const y: u32 = chat_top + ((usable_h -| h) / 2);
                break :blk .{ .x = x, .y = y, .w = w, .h = h };
            },
        };
    }

    fn appendDetailSpans(t: *Terminal, a: Allocator, spans: *std.ArrayList(ot.context.StyledTextChunk), m: view.Modal) !void {
        var text = std.mem.splitScalar(u8, m.details, '\n');
        while (text.next()) |line| {
            const newline_bytes: usize = @intFromBool(text.index != null);
            if (line.len + newline_bytes == 0) continue;
            if (m.split_diff) {
                if (std.mem.indexOf(u8, line, " │ ")) |sep| {
                    const left = line[0..sep];
                    const mid = line[sep .. sep + " │ ".len];
                    const right_end = line.len + newline_bytes;
                    const right = line[sep + " │ ".len ..];
                    const left_del = std.mem.startsWith(u8, left, "-") and !std.mem.startsWith(u8, left, "--- ");
                    const right_add = std.mem.startsWith(u8, right, "+") and !std.mem.startsWith(u8, right, "+++ ");
                    try spans.append(a, .{ .byte_count = @intCast(left.len), .foreground = if (left_del) t.colors.red else t.colors.muted, .background = if (left_del) t.colors.red_bg else t.colors.modal_bg });
                    try spans.append(a, .{ .byte_count = @intCast(mid.len), .foreground = t.colors.border_dim, .background = t.colors.modal_bg });
                    try spans.append(a, .{ .byte_count = @intCast(right_end - sep - mid.len), .foreground = if (right_add) t.colors.green else t.colors.muted, .background = if (right_add) t.colors.green_bg else t.colors.modal_bg });
                    continue;
                }
            }
            const color: ot.RGBA, const line_bg: ?ot.RGBA = if (m.diff_details or m.split_diff) blk: {
                if (std.mem.startsWith(u8, line, "+") and !std.mem.startsWith(u8, line, "+++ ")) break :blk .{ t.colors.green, t.colors.green_bg };
                if (std.mem.startsWith(u8, line, "-") and !std.mem.startsWith(u8, line, "--- ")) break :blk .{ t.colors.red, t.colors.red_bg };
                if (std.mem.startsWith(u8, line, "@@")) break :blk .{ t.colors.cyan, t.colors.modal_bg };
                break :blk .{ t.colors.muted, t.colors.modal_bg };
            } else blk: {
                if (std.mem.startsWith(u8, line, "error:") or std.mem.startsWith(u8, line, "stderr:") or std.mem.startsWith(u8, line, "OUTSIDE") or std.mem.startsWith(u8, line, "工作区 .mcp.json") or std.mem.startsWith(u8, line, "此命令将在沙箱外") or std.mem.startsWith(u8, line, "目标位于")) break :blk .{ t.colors.red, t.colors.modal_bg };
                if (std.mem.startsWith(u8, line, "⚠")) break :blk .{ t.colors.amber, t.colors.modal_bg };
                if (std.mem.startsWith(u8, line, "Path:") or std.mem.startsWith(u8, line, "Tools on") or std.mem.startsWith(u8, line, "Background tasks")) break :blk .{ t.colors.accent, t.colors.modal_bg };
                break :blk .{ t.colors.fg, t.colors.modal_bg };
            };
            try spans.append(a, .{ .byte_count = @intCast(line.len + newline_bytes), .foreground = color, .background = line_bg });
        }
    }

    fn renderModalDetails(t: *Terminal, m: view.Modal, a: Allocator, ix: u32, iw: u32, row: u32, max_rows: u32) !u32 {
        if (m.details.len == 0 or max_rows == 0) return row;
        var spans: std.ArrayList(ot.context.StyledTextChunk) = .empty;
        try t.appendDetailSpans(a, &spans, m);
        try t.ctx.textBufferSetStyledText(t.detail_document, m.details, spans.items);
        var vp: ot.text_buffer_view.Viewport = .{ .x = 0, .y = 0, .width = @max(1, iw), .height = max_rows };
        try t.ctx.textViewSetViewport(t.detail_view, vp, false);
        const native_view = (try t.ctx.raw().getTextBufferView(t.detail_view)).view;
        const lines = native_view.getVirtualLineCount();
        if (m.scroll) |top| {
            top.* = @min(top.*, lines -| max_rows);
            vp.y = @intCast(top.*);
            try t.ctx.textViewSetViewport(t.detail_view, vp, false);
        }
        try t.ctx.drawTextBufferView(t.canvas, null, t.detail_view, @intCast(ix), @intCast(row));
        const end_row = row + @min(lines, vp.height);
        const visible_end = @min(end_row, t.hits.items.len);
        if (m.toggle_details and visible_end > row) for (t.hits.items[row..visible_end]) |*hit| {
            hit.* = .{ .left = ix, .right = ix + iw, .hit = .modal_details };
        };
        return end_row;
    }

    fn renderModalRows(t: *Terminal, m: view.Modal, hx: u32, hw: u32, ix: u32, iw: u32, start_row: u32, max_rows: u32) !u32 {
        if (m.rows.len == 0 or max_rows == 0) return start_row;
        const count = @min(m.rows.len, m.max_rows, max_rows);
        const start = @min(m.rows.len - count, (m.selected + 1) -| count);
        var row = start_row;
        for (m.rows[start..][0..count], start..) |line, i| {
            const selected = m.selected == i;
            if (selected) {
                try t.ctx.fillBufferRect(t.canvas, hx, row, hw, 1, t.colors.hl_bg);
                try t.fittedBg(ix, row, 1, "›", t.colors.hl_fg, t.colors.hl_bg, Attr.BOLD);
            }
            const text_x = ix + @min(2, iw);
            try t.fittedBg(text_x, row, iw -| 2, line, if (selected) t.colors.hl_fg else t.colors.fg, if (selected) t.colors.hl_bg else t.colors.modal_bg, if (selected) Attr.BOLD else 0);
            if (row < t.hits.items.len) t.hits.items[row] = .{ .left = hx, .right = hx + hw, .hit = .{ .modal = i } };
            row += 1;
        }
        return row;
    }

    fn modal(t: *Terminal, m: view.Modal, a: Allocator, chat_top: u32) !void {
        const ctx = t.ctx;
        @memset(t.hits.items, null);
        const b = t.modalBounds(m, chat_top);
        if (b.h == 0 or b.w == 0) return;
        const has_outside_hint = b.h >= 3 and m.hint.len > 0;
        const card_h = if (has_outside_hint) b.h - 1 else b.h;
        try ctx.fillBufferRect(t.canvas, b.x, b.y, b.w, card_h, t.colors.modal_bg);
        _ = try ctx.bufferStack(t.canvas, null, .{ .operation = .push_scissor, .x = @intCast(b.x), .y = @intCast(b.y), .width = b.w, .height = b.h });
        defer _ = ctx.bufferStack(t.canvas, null, .{ .operation = .pop_scissor }) catch unreachable;

        const tone_title = switch (m.tone) {
            .amber => t.colors.amber,
            .purple => t.colors.purple,
            .accent => t.colors.fg_bright,
        };
        const hx = b.x;
        const hw = b.w;
        const pad: u32 = if (b.w >= 6) 2 else @intFromBool(b.w >= 4);
        const ix = b.x + pad;
        const iw = b.w -| (2 * pad);
        const row_ix = b.x + @intFromBool(b.w >= 4);
        const row_iw = b.w -| (if (b.w >= 4) @as(u32, 2) else 0);
        const title_x = b.x + (if (b.w >= 4) @as(u32, 2) else 1);
        const title_max = b.w -| (if (b.w >= 4) @as(u32, 4) else 2);
        try t.fittedBg(title_x, b.y, title_max, m.title, tone_title, t.colors.modal_bg, Attr.BOLD);
        if (m.right_hint.len > 0 and b.w >= 4) {
            const rh_cells = try countLineCells(m.right_hint);
            const title_cells = try countLineCells(m.title);
            if (b.w > title_cells + rh_cells + 5) {
                const rh_color = if (std.mem.indexOf(u8, m.right_hint, "OUTSIDE") != null or std.mem.indexOf(u8, m.right_hint, "PROTECTED") != null) t.colors.red else t.colors.muted;
                try t.fittedBg(b.x + b.w - 2 - rh_cells, b.y, rh_cells, m.right_hint, rh_color, t.colors.modal_bg, Attr.BOLD);
            }
        }
        if (m.toggle_details and b.y < t.hits.items.len) t.hits.items[b.y] = .{ .left = b.x, .right = b.x + b.w, .hit = .modal_details };

        var row = b.y + 1;
        const content_bottom = b.y + card_h;
        if (m.search) |query| {
            if (row < content_bottom) {
                try ctx.fillBufferRect(t.canvas, hx, row, hw, 1, t.colors.surface_soft);
                const label_text = "Search  ";
                try t.fittedBg(ix, row, iw, label_text, t.colors.accent, t.colors.surface_soft, 0);
                const label_width: u32 = label_text.len;
                const query_width = iw -| label_width;
                if (query_width > 0) {
                    const query_x = ix + label_width;
                    if (query.len == 0) {
                        try t.fittedBg(query_x, row, query_width, "Type a model name or ID", t.colors.muted, t.colors.surface_soft, 0);
                    } else {
                        const input = try a.print("{s}▏", .{query});
                        try ctx.textBufferSetText(t.detail_document, input);
                        const buffer = (try ctx.raw().getTextBuffer(t.detail_document)).buffer;
                        const overflow = buffer.measureText(input) -| query_width;
                        const start = if (overflow == 0) 0 else buffer.byteAtCell(overflow, true);
                        try t.fittedBg(query_x, row, query_width, input[start..], t.colors.fg_bright, t.colors.surface_soft, 0);
                    }
                }
                row += 1;
            }
        }
        const room = content_bottom -| row;
        if (m.rows_first) {
            // Two rows minimum when they fit, but never more than the rows that
            // are actually visible inside this box.
            const rows_budget = if (m.details.len > 0) @min(m.rows.len, @min(room, @max(2, room / 2))) else @min(m.rows.len, room);
            row = try t.renderModalRows(m, hx, hw, row_ix, row_iw, row, @intCast(rows_budget));
            if (m.rows.len > 0 and m.details.len > 0 and row < content_bottom) row += 1;
            _ = try t.renderModalDetails(m, a, ix, iw, row, content_bottom -| row);
        } else {
            const detail_room = if (m.rows.len > 0) room -| @min(room / 2 + 1, m.rows.len) else room;
            row = try t.renderModalDetails(m, a, ix, iw, row, detail_room);
            _ = try t.renderModalRows(m, hx, hw, row_ix, row_iw, row, content_bottom -| row);
        }
        if (has_outside_hint) {
            try t.fittedBg(b.x, b.y + card_h, b.w, m.hint, t.colors.muted, t.colors.bg, 0);
        }
    }

    fn paintSessions(t: *Terminal, page: @import("session_browser.zig").Page, s: *const state.State, a: Allocator) !void {
        const c = t.colors;
        const x: u32 = if (t.width >= 40) 2 else 0;
        const tall = t.height >= 19 and t.width >= 50;
        const name_x = if (tall) x + 16 else x;
        const name_y: u32 = if (tall) 2 else 0;
        if (tall) {
            const tower = [_][]const u8{
                "      ▴",
                " ▛▀▀▀╱ ╲▀▀▀▜",
                "    ╱   ╲",
                "  ▛▀╲   ╱▀▜",
                "     ╲╳╱",
                "    ╱   ╲",
            };
            for (tower, 0..) |line, i| try t.fitted(x, @intCast(i + 1), 14, line, c.fg_bright, true);
        }
        try t.label(name_x, name_y, try a.print("pylon  {s}", .{s.version}), c.fg_bright, true);
        try t.label(name_x, name_y + 1, try a.print("agents  {d} running, {d} idle, {d} inactive", .{ page.counts[0], page.counts[1], page.counts[2] }), c.muted, false);
        try t.label(name_x, name_y + 2, try a.print("cwd  {s}", .{try t.displayWorkspace(a, s.workspace)}), c.muted, false);
        const search_y: u32 = if (tall) 8 else 3;
        const field = if (page.editing) try a.print("Rename  {s}▏", .{page.input}) else if (page.input.len > 0) try a.print("›  {s}▏", .{page.input}) else "›  Search sessions";
        try t.label(x, search_y, field, if (page.editing or page.input.len > 0) c.fg_bright else c.muted, false);
        const head_y = search_y + @as(u32, if (tall) 2 else 1);
        const age_x = t.width -| 8;
        const model_x = if (t.width >= 72) age_x - @min(34, t.width / 3) else age_x;
        try t.fitted(x, head_y, model_x -| x, "Session", c.fg_bright, true);
        if (model_x < age_x) try t.fitted(model_x, head_y, age_x - model_x, "Model", c.fg_bright, true);
        try t.label(age_x, head_y, "Age", c.fg_bright, true);
        const first_y = head_y + 1;
        const footer_y = t.height -| 1;
        const message_rows: u32 = @intFromBool(page.message.len != 0);
        const room = footer_y -| message_rows -| first_y;
        const top = @max(@min(page.top.*, page.selected), (page.selected + 1) -| room);
        page.top.* = @min(top, page.rows.len -| room);
        if (page.rows.len == 0 and room > 0) try t.label(x, first_y, page.empty, c.muted, false);
        const now = std.Io.Clock.real.now(t.host.io).toMilliseconds();
        for (page.rows[page.top.*..][0..@min(room, page.rows.len - page.top.*)], 0..) |row, offset| {
            const y = first_y + @as(u32, @intCast(offset));
            const index = page.top.* + offset;
            const selected = index == page.selected;
            const bg = if (selected) c.surface else c.bg;
            if (selected) try t.ctx.fillBufferRect(t.canvas, x, y, t.width -| x, 1, bg);
            if (row.kind == .heading) {
                try t.label(x, y, row.label, c.muted, false);
                continue;
            }
            t.hits.items[y] = .{ .left = x, .right = t.width, .hit = .{ .modal = index } };
            var label_x = x + @as(u32, @intCast(2 * row.depth));
            if (row.kind != .summary) {
                const color = if (std.mem.eql(u8, row.status, "running")) c.green else if (std.mem.eql(u8, row.status, "idle")) c.amber else if (std.mem.eql(u8, row.status, "failed")) c.red else c.muted;
                try t.fittedBg(label_x, y, 2, "●", color, bg, 0);
                label_x += 2;
            }
            const row_title = if (row.kind == .child) try a.print("{s} · {s}", .{ row.label, row.status }) else row.label;
            try t.fittedBg(label_x, y, model_x -| label_x -| 2, row_title, c.fg_bright, bg, 0);
            if (row.kind == .summary) continue;
            if (model_x < age_x) try t.fittedBg(model_x, y, age_x - model_x - 1, if (row.model.len > 0) row.model else "—", c.muted, bg, 0);
            const seconds = @divTrunc(@max(0, now - row.updated), 1000);
            const age = if (row.updated <= 0) "—" else if (seconds < 60) try a.print("{d}s", .{seconds}) else if (seconds < 3600) try a.print("{d}m", .{@divTrunc(seconds, 60)}) else if (seconds < 86400) try a.print("{d}h", .{@divTrunc(seconds, 3600)}) else try a.print("{d}d", .{@divTrunc(seconds, 86400)});
            try t.fittedBg(age_x, y, t.width - age_x, age, c.muted, bg, 0);
        }
        if (page.message.len > 0) try t.label(x, footer_y -| 1, page.message, c.red, false);
        try t.label(x, footer_y, page.hint, c.fg, false);
        try t.ctx.controlSession(t.host.session, .{ .cursor = .{ .style = .line, .position = .{ .x = 1, .y = 1, .visible = false } } });
    }

    fn paint(t: *Terminal, f: view.Frame) !void {
        try t.resizeSurface();
        try t.applyTheme(f.state.theme, f.prompt);
        var scratch = std.heap.ArenaAllocator.init(t.a);
        defer scratch.deinit();
        const a = scratch.allocator();
        const ctx = t.ctx;
        try t.hits.resize(t.a, t.height);
        @memset(t.hits.items, null);
        try ctx.clearBuffer(t.canvas, t.colors.bg);
        if (f.modal) |m| if (m.browser) |page| return t.paintSessions(page, f.state, a);
        const p = f.prompt;

        const chat_top: u32 = 0;

        const docked_modal = f.modal != null and f.modal.?.placement == .docked;
        const status_row = if (t.height > 1) t.height - 1 else t.height;
        const is_working = f.state.busy or f.state.pending_turn;
        const show_working_row = is_working and !docked_modal and t.height >= 6;
        var cursor_x: u32 = 0;
        var cursor_y: u32 = 0;
        var cursor_visible = false;

        if (docked_modal) {
            const b = t.modalBounds(f.modal.?, chat_top);
            const room = b.y -| chat_top;
            try t.paintTimelineAndVars(f, a, chat_top, room);
        } else {
            const padded = t.height >= 8 and t.width >= 12;
            const box_x: u32 = if (padded) 1 else 0;
            const box_w: u32 = t.width -| 2 * box_x;
            const editor_x: u32 = if (padded) 5 else 2;
            const editor_w: u32 = @max(1, t.width -| (if (padded) @as(u32, 7) else 4));
            const max_rows = @max(1, @min(6, t.height / 3));
            try p.editor.resize(editor_w, max_rows);
            const editor_h = @min(max_rows, @max(1, (try p.editor.layout()).rows));
            try p.editor.resize(editor_w, editor_h);

            const working_h: u32 = if (show_working_row) 1 else 0;
            const has_palette = f.options.len > 0;
            const file_mode = p.palette == .file and has_palette;
            const arg_mode = p.palette == .slash_arg and has_palette;
            const slash_mode = (p.palette == .slash or p.palette == .slash_arg) and has_palette;
            const palette_avail = status_row -| chat_top -| editor_h -| working_h -| (if (padded) @as(u32, 3) else 1);
            const want_hdr: u32 = if (has_palette and (file_mode or arg_mode) and palette_avail > 1) 1 else 0;
            const palette_h: u32 = if (has_palette) @intCast(@min(f.options.len, @min(8, palette_avail -| want_hdr))) else 0;
            const hdr_h: u32 = if (palette_h > 0) want_hdr else 0;
            const slash_foot_h: u32 = if (slash_mode and palette_h > 0 and f.options.len > palette_h and palette_avail > palette_h + hdr_h) 1 else 0;
            const pal_h: u32 = if (palette_h > 0) palette_h + hdr_h + slash_foot_h else 0;
            const chip_avail = status_row -| chat_top -| editor_h -| pal_h -| working_h -| (if (padded) @as(u32, 3) else 1);
            const chip_h: u32 = @intCast(@min(p.chips.items.len, chip_avail));
            const composer_h = chip_h + editor_h + (if (padded) @as(u32, 2) else 0);

            const composer_y = status_row -| composer_h;
            const working_y = composer_y -| working_h;
            const pal_y = working_y -| pal_h;
            const chip_y = composer_y + @intFromBool(padded);
            const editor_y = chip_y + chip_h;
            const room = pal_y -| chat_top;

            try t.paintTimelineAndVars(f, a, chat_top, room);

            if (pal_h > 0) {
                const px = box_x;
                const pw = box_w;
                var row_y = pal_y;
                if (hdr_h > 0) {
                    if (file_mode) {
                        try t.fittedBg(px + 1, row_y, pw -| 2, "@ 文件补全", t.colors.muted, t.colors.bg, 0);
                        if (pw > 38) try t.fittedBg(px + pw - 32, row_y, 31, "↑/↓ select · tab complete · esc", t.colors.dim, t.colors.bg, 0);
                    } else if (arg_mode) {
                        const hdr = try a.print("{s} · 选择选项", .{state.commands.words(p.text()).first});
                        try t.fittedBg(px + 1, row_y, pw -| 2, hdr, t.colors.muted, t.colors.bg, 0);
                        if (pw > 46) try t.fittedBg(px + pw - 33, row_y, 32, "↑/↓ 选择 · Tab 补全 · Enter 执行", t.colors.dim, t.colors.bg, 0);
                    }
                    row_y += 1;
                }
                const start = try t.paintPaletteRows(f.options, p.selectedIndex(f.options), px, row_y, pw, palette_h, file_mode, a);
                if (slash_foot_h > 0) {
                    const remaining = f.options.len - start - palette_h;
                    const foot = if (start > 0 and remaining > 0)
                        try a.print("↑ {d} more  ↓ {d} more", .{ start, remaining })
                    else if (start > 0)
                        try a.print("↑ {d} more", .{start})
                    else
                        try a.print("↓ {d} more", .{remaining});
                    const foot_y = row_y + palette_h;
                    try t.fittedBg(px + 2, foot_y, pw -| 4, foot, t.colors.dim, t.colors.bg, 0);
                    if (pw > 46) try t.fittedBg(px + pw - 33, foot_y, 32, "↑/↓ 选择 · Tab 补全 · Enter 执行", t.colors.dim, t.colors.bg, 0);
                }
            }

            if (show_working_row and box_w > 0) {
                const act = try activeActivity(a, f.state);
                const spin = spinnerGlyph(f.spinner_frame);
                const suffix = if (f.busy_elapsed_s) |sec| blk: {
                    const dur = try formatDurationSec(a, sec);
                    break :blk if (box_w >= 44)
                        try a.print(" ({s} · esc to interrupt)", .{dur})
                    else
                        try a.print(" ({s} · esc)", .{dur});
                } else if (box_w >= 44) " (esc to interrupt)" else " (esc)";

                const wx = box_x + 1;
                const max_w = t.width -| wx -| 1;
                if (max_w > 0) {
                    const spin_cells = try countLineCells(spin);
                    try t.fitted(wx, working_y, max_w, spin, if (act.amber) t.colors.amber else t.colors.cyan, true);
                    const label_x = wx + spin_cells + 1;
                    if (label_x < wx + max_w) {
                        const rem = (wx + max_w) - label_x;
                        const suffix_cells = try countLineCells(suffix);
                        const label_cells = try countLineCells(act.label);
                        if (rem > suffix_cells + 3) {
                            const label_max = rem - suffix_cells;
                            try t.fitted(label_x, working_y, label_max, act.label, t.colors.fg_bright, true);
                            const drawn_label = @min(label_cells, label_max);
                            try t.fitted(label_x + drawn_label, working_y, suffix_cells, suffix, t.colors.dim, false);
                        } else {
                            try t.fitted(label_x, working_y, rem, act.label, t.colors.fg_bright, true);
                        }
                    }
                }
            }

            const composer_bg = if (p.shell) t.colors.shell_bg else t.colors.surface;
            if (composer_h > 0 and box_w > 0) {
                try ctx.fillBufferRect(t.canvas, box_x, composer_y, box_w, composer_h, composer_bg);
            }
            if (p.shell and padded and box_w >= 26) {
                try t.fittedBg(box_x + 2, composer_y, 9, "! shell", t.colors.pink, composer_bg, Attr.BOLD);
                try t.fittedBg(box_x + box_w - 10, composer_y, 8, "esc exit", t.colors.dim, composer_bg, 0);
            }

            for (p.chips.items[p.chips.items.len - chip_h ..], 0..) |chip, i| {
                try t.fittedBg(editor_x, chip_y + @as(u32, @intCast(i)), editor_w, try chip.label(a), t.colors.cyan, composer_bg, 0);
            }
            if (editor_y < status_row) {
                try t.fittedBg(editor_x - 2, editor_y, 1, if (p.shell) "!" else "›", if (p.shell) t.colors.pink else t.colors.muted, composer_bg, Attr.BOLD);
                if (t.last_composer_bg == null or !std.meta.eql(t.last_composer_bg.?, composer_bg)) {
                    try ctx.editSetDefaults(p.editor.edit, .{ .fields = .{ .foreground = true, .background = true }, .foreground = t.colors.fg, .background = composer_bg });
                    t.last_composer_bg = composer_bg;
                }
                try ctx.drawEditorView(t.canvas, null, p.view, @intCast(editor_x), @intCast(editor_y));
                if (p.text().len == 0) try t.fittedBg(editor_x, editor_y, editor_w, if (p.shell) "输入 Shell 命令…" else "Ask Pylon to do anything", t.colors.muted, composer_bg, 0);
                for (0..editor_h) |i| if (editor_y + i < t.hits.items.len) {
                    t.hits.items[editor_y + i] = .{ .left = editor_x, .right = editor_x + editor_w, .hit = .{ .prompt = .{ .x = 0, .y = @intCast(i) } } };
                };
            }

            const cursor = try p.editor.layout();
            cursor_x = @min(t.width, editor_x + 1 + cursor.col);
            cursor_y = @min(t.height, editor_y + cursor.row + 1);
            cursor_visible = f.modal == null and t.width > 2 and editor_y < status_row;
        }

        if (t.height > 1) try t.status(f, a, !show_working_row);
        if (f.modal) |m| try t.modal(m, a, chat_top);
        try ctx.controlSession(t.host.session, .{ .cursor = .{ .style = .line, .color = t.colors.fg_bright, .position = .{
            .x = @intCast(cursor_x),
            .y = @intCast(cursor_y),
            .visible = cursor_visible,
        } } });
    }

    fn paintTimelineAndVars(t: *Terminal, f: view.Frame, a: Allocator, chat_top: u32, room: u32) !void {
        const s = f.state;
        t.drawer = null;
        if (!s.vars_visible) t.drawer_top = 0;
        const drawer_width: u32 = if (s.vars_visible and t.width >= 100) 32 else 0;
        const drawer_rows: u32 = if (s.vars_visible and drawer_width == 0) @intCast(@min(9, room / 2, @max(3, 2 + s.panels.rows(.vars).len * 2))) else 0;
        try t.chat(f, a, chat_top, room -| drawer_rows, @max(1, t.width -| drawer_width -| 2));
        if (s.vars_visible and room != 0) {
            if (drawer_width > 0) {
                try t.variables(s, a, t.width - drawer_width, chat_top, room, true);
            } else if (drawer_rows > 0) {
                try t.variables(s, a, 0, chat_top + (room -| drawer_rows), drawer_rows, false);
            }
        }
    }

    fn paintPaletteRows(t: *Terminal, options: []const prompt.Option, selected_idx: usize, px: u32, py: u32, pw: u32, palette_h: u32, file_mode: bool, a: Allocator) !usize {
        const start = @min(options.len - palette_h, (selected_idx + 1) -| palette_h);
        const col = if (file_mode) std.math.clamp(pw / 3, 12, 32) else std.math.clamp(pw / 5, 10, 22);
        for (options[start..][0..palette_h], 0..) |opt, i| {
            const row = py + @as(u32, @intCast(i));
            const idx = start + i;
            const selected = idx == selected_idx;
            const row_bg = if (selected) t.colors.hl_bg else t.colors.bg;
            if (selected) {
                try t.ctx.fillBufferRect(t.canvas, px, row, pw, 1, t.colors.hl_bg);
                if (pw > 2) try t.fittedBg(px + 1, row, 1, "›", t.colors.hl_fg, t.colors.hl_bg, Attr.BOLD);
            }
            const cmd_x = px + @min(3, pw);
            try t.fittedBg(cmd_x, row, col, opt.cmd, if (selected) t.colors.hl_fg else t.colors.fg_bright, row_bg, if (selected) Attr.BOLD else 0);
            if (!file_mode or pw > col + 12) {
                const desc_x = cmd_x + col + 1;
                const desc = if (opt.active)
                    (if (opt.desc.len > 0) try a.print("● 当前 · {s}", .{opt.desc}) else "● 当前")
                else
                    opt.desc;
                try t.fittedBg(desc_x, row, pw -| (desc_x - px), desc, if (selected) t.colors.hl_muted else t.colors.muted, row_bg, 0);
            }
            t.hits.items[row] = .{ .left = px, .right = px + pw, .hit = .{ .palette = idx } };
        }
        return start;
    }

    fn status(t: *Terminal, f: view.Frame, a: Allocator, show_working: bool) !void {
        const s = f.state;
        const compact = t.width < 90;
        const spin = spinnerGlyph(f.spinner_frame);
        const Token = struct { text: []const u8, color: ot.RGBA, bold: bool = false };
        const Mode = enum { plan, ask, auto_edit, auto, full_access };
        const mode: Token = if (std.meta.stringToEnum(Mode, s.mode)) |known| switch (known) {
            .plan => .{ .text = "Plan", .color = t.colors.purple },
            .ask => .{ .text = "Ask", .color = t.colors.amber },
            .auto_edit => .{ .text = "Auto-Edit", .color = t.colors.accent },
            .auto => .{ .text = "Auto", .color = t.colors.green },
            .full_access => .{ .text = "Full Access", .color = t.colors.red },
        } else .{ .text = s.mode, .color = t.colors.fg };
        const missing = std.mem.eql(u8, s.sandbox, "unavailable") and !std.mem.eql(u8, s.mode, "full_access");
        const row = t.height - 1;

        var running: usize = 0;
        for (s.panels.rows(.tasks)) |v| {
            if (std.mem.eql(u8, @import("state_json.zig").text(v, "status"), "running")) running += 1;
        }
        const right_tokens = [_]Token{
            .{ .text = if (compact) "?" else "? 帮助", .color = t.colors.dim },
            .{ .text = if (running > 0) try a.print("{s} {d} bg", .{ spin, running }) else "", .color = t.colors.cyan },
        };
        var right_edge = t.width -| 1;
        for (right_tokens) |tok| {
            if (tok.text.len == 0) continue;
            const cells = try countLineCells(tok.text);
            if (right_edge < 1 + cells) continue;
            const x = right_edge - cells;
            try t.label(x, row, tok.text, tok.color, tok.bold);
            right_edge = x -| 2;
        }

        const model_name = std.fs.path.basename(s.model);
        const effort_raw = @import("state_json.zig").text(s.panels.config(), "reasoning_effort");
        const effort = if (effort_raw.len > 0 and !std.mem.eql(u8, effort_raw, "default")) try a.print(" {s}", .{effort_raw}) else "";
        const model_str = if (model_name.len > 0) try a.print("{s}{s}", .{ model_name, effort }) else "";
        const display_path = if (s.workspace.len > 0) try t.displayWorkspace(a, s.workspace) else "";
        const base_name = if (display_path.len > 0) std.fs.path.basename(display_path) else "";
        const base_path = if (base_name.len > 0) base_name else display_path;
        const ctx_left: u8 = 100 -| s.ctx_percent;
        const ctx_color = if (ctx_left <= 15) t.colors.red else t.colors.amber;
        const ctx_text = if (t.width < 40)
            try a.print("{d}% left", .{ctx_left})
        else if (compact)
            try a.print("{d}% left", .{ctx_left})
        else
            try a.print("Context {d}% left", .{ctx_left});
        const mode_text = if (compact) mode.text else try a.print("{s} ⇧Tab", .{mode.text});
        const sbx_tok: Token = if (missing)
            .{ .text = if (compact) "!sbx" else "无沙箱", .color = t.colors.red, .bold = true }
        else if (!compact)
            .{ .text = "Standard", .color = t.colors.purple }
        else
            .{ .text = "", .color = t.colors.dim };
        const conn_tok: Token = if (s.busy or s.pending_turn)
            if (show_working)
                .{ .text = try a.print("{s} working", .{spin}), .color = t.colors.cyan }
            else
                .{ .text = "", .color = t.colors.dim }
        else switch (s.connection) {
            .connected => .{ .text = "", .color = t.colors.green },
            .disconnected => .{ .text = "○ 已断开", .color = t.colors.red },
            .selecting => .{ .text = "连接中", .color = t.colors.amber },
        };

        const full_path_w = if (display_path.len > 0) try countLineCells(display_path) else 0;
        const base_path_w = if (base_path.len > 0) try countLineCells(base_path) else 0;
        const model_w = if (model_str.len > 0) try countLineCells(model_str) else 0;
        const mode_w = try countLineCells(mode_text);
        const ctx_w = try countLineCells(ctx_text);
        const sbx_w = if (sbx_tok.text.len > 0) (try countLineCells(sbx_tok.text)) + 3 else 0;
        const conn_w = if (conn_tok.text.len > 0) (try countLineCells(conn_tok.text)) + 3 else 0;
        const essential_w = 1 + mode_w + 3 + ctx_w + sbx_w + conn_w;
        const show_model = model_w > 0 and (conn_tok.text.len == 0 or essential_w + model_w + 3 <= right_edge);
        const used_before_path = essential_w + (if (show_model) model_w + 3 else 0);
        const path_text = if (display_path.len > 0) blk: {
            const avail = right_edge -| used_before_path;
            if (full_path_w <= avail) break :blk display_path;
            if (base_path_w <= avail) break :blk base_path;
            break :blk "";
        } else "";

        const core_tokens = [_]Token{
            .{ .text = if (show_model) model_str else "", .color = t.colors.fg },
            .{ .text = path_text, .color = t.colors.muted },
            .{ .text = mode_text, .color = mode.color },
            .{ .text = ctx_text, .color = ctx_color },
            sbx_tok,
            conn_tok,
        };
        const cache_pct = s.cacheHitPercent();
        const cache_tok: Token = if (cache_pct) |pct| .{
            .text = try a.print("Cache {d}%", .{pct}),
            .color = if (pct >= 70) t.colors.green else if (pct >= 30) t.colors.amber else t.colors.muted,
        } else .{ .text = "", .color = t.colors.muted };
        const sub_name = std.fs.path.basename(s.subagent_model);
        const sub_tok: Token = if (!compact and sub_name.len > 0)
            .{ .text = try a.print("sub:{s}", .{sub_name}), .color = t.colors.purple }
        else
            .{ .text = "", .color = t.colors.muted };

        const opt_tokens = [_]Token{
            cache_tok,
            sub_tok,
            .{ .text = if (s.mcp_enabled > 0 or s.mcp_failed > 0) try a.print("{d}/{d} MCP", .{ s.mcp_ready, s.mcp_enabled }) else "", .color = if (s.mcp_failed > 0) t.colors.red else t.colors.muted },
            .{ .text = if (!compact) try a.print("py {d}v", .{s.panels.rows(.vars).len}) else "", .color = t.colors.muted },
            .{ .text = if (!compact and (s.skills_total > 0 or s.skills_count > 0)) try a.print("{d}/{d} skills", .{ s.skills_count, s.skills_total }) else "", .color = t.colors.muted },
        };

        var left_x: u32 = 1;
        var emitted = false;
        const drawToken = struct {
            fn call(term: *Terminal, r: u32, lx: *u32, re: u32, first_done: *bool, tok: Token) !void {
                if (tok.text.len == 0) return;
                const sep_w: u32 = if (first_done.*) 3 else 0;
                const cells = try countLineCells(tok.text);
                if (lx.* + sep_w + cells > re) return;
                if (first_done.*) {
                    try term.fitted(lx.*, r, 3, " · ", term.colors.dim, false);
                    lx.* += 3;
                }
                try term.fitted(lx.*, r, cells, tok.text, tok.color, tok.bold);
                lx.* += cells;
                first_done.* = true;
            }
        }.call;

        for (core_tokens) |tok| try drawToken(t, row, &left_x, right_edge, &emitted, tok);
        for (opt_tokens) |tok| try drawToken(t, row, &left_x, right_edge, &emitted, tok);
    }
    pub fn draw(t: *Terminal, f: view.Frame) !void {
        try t.paint(f);
        const ctx = t.ctx;
        while (true) {
            try ctx.drawSessionBuffer(t.host.session, t.canvas, 0, 0);
            switch (try ctx.renderSession(t.host.session, false)) {
                .skipped => try t.host.drain(),
                .failed => return error.FrameEncodingFailed,
                .pending, .presented => break,
            }
        }
        try t.host.drain();
    }
};

const prompt = @import("prompt.zig");

test "native transcript previews, mouse targets, cursor and reflow share visual coordinates" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 48, 14, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 48, .height = 14, .original = undefined, .handlers = undefined }, "");
    defer t.deinitSurface();
    var s = state.State.init(a);
    defer s.deinit();
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();
    var f: view.Frame = .{ .state = &s, .prompt = &p };

    // Centered empty state renders Ready.
    try t.paint(f);
    const canvas = try ctx.raw().getBuffer(t.canvas);
    var screen: [4096]u8 = undefined;
    const empty_screen = screen[0..try canvas.writeResolvedChars(&screen, true)];
    try std.testing.expect(std.mem.indexOf(u8, empty_screen, "Ready") != null);

    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    try output.writer.writeAll("START ");
    for (0..85) |_| try output.writer.writeAll("结果 ");
    try output.writer.writeAll("END");
    try s.entries.append(a, .{ .kind = .ptc, .code = "print(42)", .stdout = output.written(), .ok = true });
    const doc = (try ctx.raw().getTextBuffer(t.document)).buffer;
    var buf: [2048]u8 = undefined;
    s.sandbox = "unavailable";
    s.ctx_percent = 97;
    try p.editor.insert("hi");
    try t.paint(f);
    const visible = screen[0..try canvas.writeResolvedChars(&screen, true)];
    try std.testing.expect(std.mem.indexOf(u8, visible, "Ask · 3% left · !sbx") != null);
    try std.testing.expectEqual(t.colors.surface, canvas.get(5, 11).?.bg);
    try p.editor.setText("");
    const head = buf[0..doc.getPlainTextIntoBuffer(&buf)];
    try std.testing.expect(std.mem.indexOf(u8, head, "✓ print(42)") != null);
    try std.testing.expect(std.mem.indexOf(u8, head, "START") == null);
    try std.testing.expect(std.mem.indexOf(u8, head, "END") == null);
    try std.testing.expect(std.mem.indexOf(u8, head, "more rows") == null);
    try std.testing.expectEqual(@as(usize, 0), t.click(1, 0).?.entry);
    try std.testing.expect(t.click(0, 0) == null);
    try std.testing.expect(t.click(47, 0) == null);
    try std.testing.expectEqual(@as(u32, 0), t.click(5, 11).?.prompt.x);
    try std.testing.expect((try ctx.sceneGetCursorState(session)).visible);
    var disclosures: view.Disclosures = .{};
    defer disclosures.deinit(a);
    f.disclosures = &disclosures;
    try disclosures.toggle(a, s.entries.items, .{ .entry = 0 }, .steps, false);
    try t.paint(f);
    const expanded = buf[0..doc.getPlainTextIntoBuffer(&buf)];
    try std.testing.expect(std.mem.indexOf(u8, expanded, "print(42)") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded, output.written()) != null);
    s.entries.items[0].ok = null;
    disclosures.resetTools();
    try t.paint(f);
    const tail = buf[0..doc.getPlainTextIntoBuffer(&buf)];
    try std.testing.expect(std.mem.indexOf(u8, tail, "START") == null);
    try std.testing.expect(std.mem.indexOf(u8, tail, "END") != null);

    // Completed shell entry still shows head-truncated preview by default.
    s.entries.items[0].ok = true;
    try s.entries.append(a, .{
        .kind = .shell,
        .command = "echo hi",
        .stdout = "START\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\nEND",
        .exit_code = 0,
        .ok = true,
    });
    try t.paint(f);
    const sh_head = buf[0..doc.getPlainTextIntoBuffer(&buf)];
    try std.testing.expect(std.mem.indexOf(u8, sh_head, "START") != null);
    try std.testing.expect(std.mem.indexOf(u8, sh_head, "END") == null);
    try std.testing.expect(std.mem.indexOf(u8, sh_head, "more rows") != null);

    f.modal = .{ .title = "Choose", .rows = &.{ "first", "second" }, .selected = 1 };
    try t.paint(f);
    try std.testing.expect(!(try ctx.sceneGetCursorState(session)).visible);
    try std.testing.expect(t.click(2, 3) == null);
    try std.testing.expectEqual(@as(usize, 0), t.click(3, 3).?.modal);
    try std.testing.expectEqual(@as(usize, 1), t.click(44, 4).?.modal);
    try std.testing.expect(t.click(45, 4) == null);

    f.modal = null;
    s.entries.clearRetainingCapacity();
    s.attachment_generation += 1;
    for (0..20) |_| try s.notice(output.written());
    try t.paint(f);
    try std.testing.expectEqual(0, t.offset);
    t.scroll(18);
    try t.paint(f);
    try std.testing.expectEqual(18, t.offset);
    const native = (try ctx.raw().getTextBufferView(t.viewport)).view;
    const row = native.getVirtualLines()[0].source_line;
    const col = native.getVirtualLines()[0].source_col_start;
    try s.notice("new streaming output");
    try t.paint(f);
    try std.testing.expectEqual(row, native.getVirtualLines()[0].source_line);
    try std.testing.expectEqual(col, native.getVirtualLines()[0].source_col_start);
    t.host.width = 33;
    try ctx.resizeSessionRenderer(session, t.host.width, t.host.height);
    try t.paint(f);
    try std.testing.expectEqual(t.host.width, t.width);
    try std.testing.expectEqual(native.findVisualLineIndex(@intCast(row), col), t.max_scroll - t.offset);
    try std.testing.expectEqual(row, native.getVirtualLines()[0].source_line);
    t.scroll(std.math.maxInt(i32));
    try t.paint(f);
    try std.testing.expectEqual(t.max_scroll, t.offset);
    try std.testing.expectEqual(0, native.getVirtualLines()[0].source_line);
    t.scroll(std.math.minInt(i32));
    try t.paint(f);
    try std.testing.expectEqual(0, t.offset);
    t.host.width = 1;
    t.host.height = 1;
    try ctx.resizeSessionRenderer(session, 1, 1);
    try t.paint(f);
    try std.testing.expectEqual(t.host.height, t.height);
    try std.testing.expect(!(try ctx.sceneGetCursorState(session)).visible);
}

test "docked modal preserves conversation above and split diff colors both sides" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 80, 20, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 80, .height = 20, .original = undefined, .handlers = undefined }, "");
    defer t.deinitSurface();
    var s = state.State.init(a);
    defer s.deinit();
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();
    try s.entries.append(a, .{ .kind = .user, .text = "visible-above-dock" });
    const f: view.Frame = .{
        .state = &s,
        .prompt = &p,
        .modal = .{
            .title = "Approval · edit.replace demo.zig [1/1]",
            .placement = .docked,
            .tone = .amber,
            .split_diff = true,
            .details = "-old-line │ +new-line",
            .rows = &.{"1. 允许本次修改"},
        },
    };
    try t.paint(f);
    const canvas = try ctx.raw().getBuffer(t.canvas);
    var screen: [8192]u8 = undefined;
    const visible = screen[0..try canvas.writeResolvedChars(&screen, true)];
    try std.testing.expect(std.mem.indexOf(u8, visible, "visible-above-dock") != null);
    try std.testing.expect(std.mem.indexOf(u8, visible, "Approval") != null);

    // Wide (>= 90) status bar renders the 5-cell progress bar cleanly without overflow.
    t.host.width = 120;
    t.host.height = 36;
    try ctx.resizeSessionRenderer(session, 120, 36);
    s.ctx_percent = 0;
    s.cache_reported = true;
    s.total_input_tokens = 1000;
    s.total_cache_read_tokens = 920;
    s.subagent_model = "claude-haiku-4-5";
    try t.paint(f);
    var wide_screen: [16384]u8 = undefined;
    const wide_visible = wide_screen[0..try canvas.writeResolvedChars(&wide_screen, true)];
    try std.testing.expect(std.mem.indexOf(u8, wide_visible, "Context 100% left") != null);
    try std.testing.expect(std.mem.indexOf(u8, wide_visible, "Cache 92%") != null);
    try std.testing.expect(std.mem.indexOf(u8, wide_visible, "sub:claude-haiku-4-5") != null);

    var spans: std.ArrayList(ot.context.StyledTextChunk) = .empty;
    defer spans.deinit(a);
    try t.appendDetailSpans(a, &spans, f.modal.?);
    try std.testing.expectEqual(@as(usize, 3), spans.items.len);
    try std.testing.expectEqual(t.colors.red, spans.items[0].foreground.?);
    try std.testing.expectEqual(t.colors.border_dim, spans.items[1].foreground.?);
    try std.testing.expectEqual(t.colors.green, spans.items[2].foreground.?);
}

test "modal hit rows stay inside the visible box on small terminals" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 48, 14, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 48, .height = 14, .original = undefined, .handlers = undefined }, "");
    defer t.deinitSurface();
    var s = state.State.init(a);
    defer s.deinit();
    try s.entries.append(a, .{ .kind = .user, .text = "conversation behind the modal" });
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();
    var scroll: usize = 0;
    const base: view.Modal = .{
        .title = "Models",
        .rows = &.{ "alpha", "beta", "gamma" },
        .selected = 1,
        .details = "detail-one\ndetail-two",
        .rows_first = true,
        .toggle_details = true,
        .scroll = &scroll,
    };
    var f: view.Frame = .{ .state = &s, .prompt = &p, .modal = base };

    // A box that only fits title/detail borders must not claim (or crash on)
    // rows that are clipped away, whatever its placement, and the whole box
    // must stay on the canvas.
    var height: u32 = 1;
    while (height <= 8) : (height += 1) {
        t.host.width = 48;
        t.host.height = height;
        try ctx.resizeSessionRenderer(session, 48, height);
        for ([_]view.ModalPlacement{ .centered, .docked, .main_pane }) |placement| {
            const m = base;
            f.modal = m;
            f.modal.?.placement = placement;
            try t.paint(f);
            try std.testing.expectEqual(@as(usize, t.height), t.hits.items.len);
            const b = t.modalBounds(f.modal.?, 0);
            if (b.h == 0) {
                for (t.hits.items) |hit| try std.testing.expect(hit == null);
                continue;
            }
            try std.testing.expect(b.y + b.h <= t.height);
            for (t.hits.items, 0..) |hit, y| {
                const target = hit orelse continue;
                switch (target.hit) {
                    .modal, .modal_details => {
                        try std.testing.expect(y >= b.y and y < b.y + b.h);
                        try std.testing.expect(target.left >= b.x);
                        try std.testing.expect(target.right <= b.x + b.w);
                    },
                    else => {},
                }
            }
        }
    }

    // Room for a full box: the first visible row keeps its clickable coordinates.
    f.modal = base;
    t.host.width = 80;
    t.host.height = 24;
    try ctx.resizeSessionRenderer(session, 80, 24);
    try t.paint(f);
    const b = t.modalBounds(f.modal.?, 0);
    try std.testing.expect(b.h >= 3);
    const first_row = b.y + 1;
    try std.testing.expectEqual(@as(usize, 0), t.click(b.x + 1, first_row).?.modal);
    try std.testing.expect(t.click(b.x + 1, b.y).? == .modal_details);
    try std.testing.expect(t.click(b.x + 1, b.y + b.h) == null);
}

test "busy status appears only once across live status row and footer and becomes idle" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 100, 24, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 100, .height = 24, .original = undefined, .handlers = undefined }, "");
    defer t.deinitSurface();
    var s = state.State.init(a);
    defer s.deinit();
    s.connection = .connected;
    s.model = "bytedance/gpt-6-astra-long-model";
    s.workspace = "/Users/tester/very/long/workspace/path";
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();
    var f: view.Frame = .{ .state = &s, .prompt = &p };
    const canvas = try ctx.raw().getBuffer(t.canvas);
    var screen: [16384]u8 = undefined;
    for ([_][2]u32{ .{ 100, 24 }, .{ 48, 14 }, .{ 48, 5 } }) |size| {
        t.host.width = size[0];
        t.host.height = size[1];
        try ctx.resizeSessionRenderer(session, size[0], size[1]);
        for ([_]?view.Modal{ null, .{ .title = "Approval", .placement = .docked, .rows = &.{"Allow once"} } }) |modal| {
            f.modal = modal;
            for ([_]bool{ true, false }) |busy| {
                s.busy = busy;
                try t.paint(f);
                const visible = screen[0..try canvas.writeResolvedChars(&screen, true)];
                const count = std.mem.count(u8, visible, "Working") + std.mem.count(u8, visible, "working");
                try std.testing.expectEqual(@as(usize, @intFromBool(busy)), count);
                if (busy) {
                    const trimmed = std.mem.trimEnd(u8, visible, " \n");
                    const footer_start = if (std.mem.lastIndexOfScalar(u8, trimmed, '\n')) |i| i + 1 else 0;
                    const expect_footer = modal != null or size[1] < 6;
                    if (expect_footer) {
                        try std.testing.expect(std.mem.indexOf(u8, trimmed[footer_start..], "working") != null);
                    } else {
                        try std.testing.expect(std.mem.indexOf(u8, trimmed[footer_start..], "working") == null);
                        try std.testing.expect(std.mem.indexOf(u8, trimmed[0..footer_start], "Working") != null);
                        try std.testing.expect(std.mem.indexOf(u8, trimmed[0..footer_start], "esc") != null);
                    }
                }
            }
        }
    }
}

test "transcript prefix cache reuses settled entries across spinner ticks and streaming deltas" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 80, 24, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 80, .height = 24, .original = undefined, .handlers = undefined }, "");
    defer t.deinitSurface();
    var s = state.State.init(a);
    defer s.deinit();
    try s.entries.append(a, .{ .kind = .user, .text = "run tools" });
    try s.entries.append(a, .{ .kind = .thinking, .text = "reasoning", .complete = true });
    try s.entries.append(a, .{ .kind = .ptc, .code = "print(1)", .ok = true, .stdout = "1\n" });
    try s.entries.append(a, .{ .kind = .assistant, .text = "first part", .complete = true });
    try s.entries.append(a, .{ .kind = .shell, .command = "sleep 1" });
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();

    // Frame 1 populates settled prefix [user, thinking+ptc, assistant] (4 entries).
    try t.paint(.{ .state = &s, .prompt = &p, .spinner_frame = 0 });
    try std.testing.expectEqual(@as(usize, 4), t.prefix.count);
    const cached_bytes_before = t.prefix.text.items.len;

    // Frame 2: spinner tick only updates the trailing running shell, keeping prefix untouched.
    try t.paint(.{ .state = &s, .prompt = &p, .spinner_frame = 1 });
    try std.testing.expectEqual(@as(usize, 4), t.prefix.count);
    try std.testing.expectEqual(cached_bytes_before, t.prefix.text.items.len);

    // Frame 3: shell finishes and a streaming assistant reply starts.
    s.entries.items[4].exit_code = 0;
    s.entries.items[4].ok = true;
    try s.entries.append(a, .{ .kind = .assistant, .text = "streaming", .complete = false });
    s.transcript_revision += 1;
    try t.paint(.{ .state = &s, .prompt = &p, .spinner_frame = 2 });
    try std.testing.expectEqual(@as(usize, 5), t.prefix.count);

    // Compare rendered document text and hit owners against a fresh full render.
    var fresh = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 80, .height = 24, .original = undefined, .handlers = undefined }, "");
    defer fresh.deinitSurface();
    var fa = std.heap.ArenaAllocator.init(a);
    defer fa.deinit();
    var c_inc: Content = .{ .a = fa.allocator() };
    try c_inc.text.appendSlice(fa.allocator(), t.prefix.text.items);
    try c_inc.owners.appendSlice(fa.allocator(), t.prefix.owners.items);
    try c_inc.renderRange(&t, .{ .state = &s, .prompt = &p, .spinner_frame = 2 }, 78, t.prefix.count, s.entries.items.len, false);
    var c_full: Content = .{ .a = fa.allocator() };
    try fresh.replies.appendNTimes(a, null, s.entries.items.len);
    try c_full.transcript(&fresh, .{ .state = &s, .prompt = &p, .spinner_frame = 2 }, 78);
    try std.testing.expectEqualStrings(c_full.text.items, c_inc.text.items);
    try std.testing.expectEqualSlices(view.Hit, c_full.owners.items, c_inc.owners.items);
}

test "top header is removed and brand, workspace, model move into footer" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 120, 16, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 120, .height = 16, .original = undefined, .handlers = undefined }, "/Users/tester");
    defer t.deinitSurface();
    var s = state.State.init(a);
    defer s.deinit();
    s.workspace = "/Users/tester/codes/zig-agent";
    _ = try s.applyLine("{\"type\":\"config.snapshot\",\"payload\":{\"model\":\"bytedance/gpt-6-astra\",\"reasoning_effort\":\"high\"}}");
    try s.entries.append(a, .{ .kind = .user, .text = "first-row-message" });
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();
    try t.paint(.{ .state = &s, .prompt = &p });
    const canvas = try ctx.raw().getBuffer(t.canvas);
    var screen: [16384]u8 = undefined;
    const visible = std.mem.trimEnd(u8, screen[0..try canvas.writeResolvedChars(&screen, true)], " \n");
    const first_nl = std.mem.indexOfScalar(u8, visible, '\n') orelse visible.len;
    const top_row = visible[0..first_nl];
    const last_nl = std.mem.lastIndexOfScalar(u8, visible, '\n');
    const footer_row = if (last_nl) |i| visible[i + 1 ..] else visible;

    try std.testing.expect(std.mem.indexOf(u8, top_row, "gpt-6-astra") == null);
    try std.testing.expect(std.mem.indexOf(u8, top_row, "first-row-message") != null);

    try std.testing.expect(std.mem.indexOf(u8, footer_row, "gpt-6-astra high") != null);
    try std.testing.expect(std.mem.indexOf(u8, footer_row, "~/codes/zig-agent") != null);
    try std.testing.expect(std.mem.indexOf(u8, footer_row, "Ask ⇧Tab") != null);
    try std.testing.expect(std.mem.indexOf(u8, footer_row, "Context 100% left") != null);
    try std.testing.expect(std.mem.indexOf(u8, footer_row, "? 帮助") != null);
}

test "streaming thinking renders live tail preview and settles into folded thought" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 80, 20, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 80, .height = 20, .original = undefined, .handlers = undefined }, "");
    defer t.deinitSurface();
    var s = state.State.init(a);
    defer s.deinit();
    try s.entries.append(a, .{ .kind = .thinking, .text = "\n\nline 1\nline 2\nline 3\nline 4\nline 5\nline 6", .complete = false });
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();

    try t.paint(.{ .state = &s, .prompt = &p, .spinner_frame = 0 });
    const doc = (try ctx.raw().getTextBuffer(t.document)).buffer;
    var buf: [4096]u8 = undefined;
    const streaming_text = buf[0..doc.getPlainTextIntoBuffer(&buf)];
    try std.testing.expect(std.mem.indexOf(u8, streaming_text, "Thinking (ctrl+t)") != null);
    try std.testing.expect(std.mem.indexOf(u8, streaming_text, "line 6") != null);
    try std.testing.expect(std.mem.indexOf(u8, streaming_text, "line 1") == null);

    s.entries.items[0].complete = true;
    s.transcript_revision += 1;
    try t.paint(.{ .state = &s, .prompt = &p, .spinner_frame = 1 });
    const folded_text = buf[0..doc.getPlainTextIntoBuffer(&buf)];
    try std.testing.expect(std.mem.indexOf(u8, folded_text, "▸ Thought · line 1 (ctrl+t)") != null);

    try t.paint(.{ .state = &s, .prompt = &p, .thinking_expanded = true });
    const expanded_text = buf[0..doc.getPlainTextIntoBuffer(&buf)];
    try std.testing.expect(std.mem.indexOf(u8, expanded_text, "▾ Thought (ctrl+t)") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded_text, "line 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded_text, "line 6") != null);
}

test "live status row reflects active phase and turn.outcome renders worked summary" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 80, 20, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 80, .height = 20, .original = undefined, .handlers = undefined }, "");
    defer t.deinitSurface();
    var s = state.State.init(a);
    defer s.deinit();
    s.connection = .connected;
    s.busy = true;
    try s.entries.append(a, .{ .kind = .user, .text = "inspect repo" });
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();
    const canvas = try ctx.raw().getBuffer(t.canvas);
    var screen: [16384]u8 = undefined;

    try t.paint(.{ .state = &s, .prompt = &p, .busy_elapsed_s = 12 });
    try std.testing.expect(std.mem.indexOf(u8, screen[0..try canvas.writeResolvedChars(&screen, true)], "Working (12s · esc to interrupt)") != null);

    try s.entries.append(a, .{ .kind = .thinking, .text = "checking", .complete = false });
    try t.paint(.{ .state = &s, .prompt = &p, .busy_elapsed_s = 125 });
    try std.testing.expect(std.mem.indexOf(u8, screen[0..try canvas.writeResolvedChars(&screen, true)], "Thinking (2m 5s · esc to interrupt)") != null);

    s.entries.items[1].complete = true;
    try s.entries.append(a, .{ .kind = .ptc, .code = "fs.list('.')" });
    try t.paint(.{ .state = &s, .prompt = &p, .busy_elapsed_s = 3 });
    try std.testing.expect(std.mem.indexOf(u8, screen[0..try canvas.writeResolvedChars(&screen, true)], "Running Python · fs.list('.') (3s · esc to interrupt)") != null);

    s.entries.items[2].ok = true;
    try s.entries.append(a, .{ .kind = .assistant, .text = "Done.", .complete = false });
    try t.paint(.{ .state = &s, .prompt = &p, .busy_elapsed_s = 4 });
    try std.testing.expect(std.mem.indexOf(u8, screen[0..try canvas.writeResolvedChars(&screen, true)], "Responding (4s · esc to interrupt)") != null);

    _ = try s.applyLine("{\"type\":\"approval.request\",\"payload\":{\"call_id\":\"c1\",\"kind\":\"sh.run\",\"command\":\"ls\"}}");
    try t.paint(.{ .state = &s, .prompt = &p, .busy_elapsed_s = 4 });
    const approval_screen = screen[0..try canvas.writeResolvedChars(&screen, true)];
    try std.testing.expect(std.mem.indexOf(u8, approval_screen, "Waiting for approval (4s · esc to interrupt)") != null);
    try t.paint(.{ .state = &s, .prompt = &p, .busy_elapsed_s = 4, .modal = .{ .title = "Approval", .placement = .docked, .rows = &.{"Allow once"} } });
    const docked_approval_screen = screen[0..try canvas.writeResolvedChars(&screen, true)];
    try std.testing.expect(std.mem.indexOf(u8, docked_approval_screen, "working") != null);
    _ = try s.applyLine("{\"type\":\"approval.resolved\",\"payload\":{\"call_id\":\"c1\"}}");

    s.entries.items[3].complete = true;
    s.busy = false;
    _ = try s.applyLine("{\"type\":\"turn.outcome\",\"payload\":{\"duration_ms\":4200,\"model_steps\":2}}");
    try t.paint(.{ .state = &s, .prompt = &p });
    const done_screen = screen[0..try canvas.writeResolvedChars(&screen, true)];
    try std.testing.expect(std.mem.indexOf(u8, done_screen, "• Worked for 4s · 2 steps") != null);
}

test "single-step Python renders one clickable command line and expands on click" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 44, 16, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 44, .height = 16, .original = undefined, .handlers = undefined }, "");
    defer t.deinitSurface();
    var s = state.State.init(a);
    defer s.deinit();
    try s.entries.append(a, .{
        .kind = .ptc,
        .code = "fs.list('.')\nfs.read('README.md', start_line=1, end_line=150)",
        .stdout = "row 1\nrow 2\nrow 3\nrow 4\nrow 5\nrow 6",
        .ok = true,
        .duration_ms = 160,
        .truncated = true,
    });
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();
    var disclosures: view.Disclosures = .{};
    defer disclosures.deinit(a);
    const f: view.Frame = .{ .state = &s, .prompt = &p, .disclosures = &disclosures };

    try t.paint(f);
    const doc = (try ctx.raw().getTextBuffer(t.document)).buffer;
    const native = (try ctx.raw().getTextBufferView(t.viewport)).view;
    var buf: [2048]u8 = undefined;
    const collapsed = buf[0..doc.getPlainTextIntoBuffer(&buf)];
    try std.testing.expectEqual(@as(u32, 2), native.getVirtualLineCount()); // 1 line + trailing newline
    try std.testing.expect(std.mem.indexOf(u8, collapsed, "Python (1 step") == null);
    try std.testing.expect(std.mem.indexOf(u8, collapsed, "✓ fs.list('.')") != null);
    try std.testing.expect(std.mem.indexOf(u8, collapsed, "… · 160ms") != null);
    try std.testing.expect(std.mem.indexOf(u8, collapsed, "row 1") == null);
    try std.testing.expect(std.mem.indexOf(u8, collapsed, "[output truncated]") == null);

    const hit = t.click(2, 0).?;
    try std.testing.expectEqual(@as(usize, 0), hit.entry);
    try disclosures.toggle(a, s.entries.items, hit, f.steps, f.thinking_expanded);
    try t.paint(f);
    const expanded = buf[0..doc.getPlainTextIntoBuffer(&buf)];
    try std.testing.expect(std.mem.indexOf(u8, expanded, "start_line=1, end_line=150") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded, "row 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded, "row 6") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded, "[output truncated]") != null);
}
