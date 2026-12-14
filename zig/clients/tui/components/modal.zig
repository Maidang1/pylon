const std = @import("std");
const ot = @import("opentui");
const view = @import("../view.zig");
const Surface = @import("../renderer/surface.zig").Surface;
const Allocator = std.mem.Allocator;
const Attr = ot.TextAttributes;

const text_utils = @import("../renderer/text.zig");

pub const Bounds = struct { x: u32, y: u32, w: u32, h: u32 };
pub fn bounds(t: Surface, m: view.Modal, chat_top: u32) Bounds {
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

pub fn appendDetailSpans(t: Surface, a: Allocator, spans: *std.ArrayList(ot.context.StyledTextChunk), m: view.Modal) !void {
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

fn renderModalDetails(t: Surface, m: view.Modal, a: Allocator, ix: u32, iw: u32, row: u32, max_rows: u32) !u32 {
    if (m.details.len == 0 or max_rows == 0) return row;
    var spans: std.ArrayList(ot.context.StyledTextChunk) = .empty;
    if (m.detail_spans.len == 0) try appendDetailSpans(t, a, &spans, m);
    try t.ctx.textBufferSetStyledText(t.detail_document, m.details, if (m.detail_spans.len > 0) m.detail_spans else spans.items);
    var vp: ot.text_buffer_view.Viewport = .{ .x = 0, .y = 0, .width = @max(1, iw), .height = max_rows };
    try t.ctx.textViewSetViewport(t.detail_view, vp, false);
    const native_view = (try t.ctx.raw().getTextBufferView(t.detail_view)).view;
    const lines = native_view.getVirtualLineCount();
    if (m.scroll_end) |end| end.* = lines -| max_rows;
    if (m.scroll) |top| {
        top.* = @min(top.*, lines -| max_rows);
        vp.y = @intCast(top.*);
        try t.ctx.textViewSetViewport(t.detail_view, vp, false);
    }
    try t.ctx.drawTextBufferView(t.canvas, null, t.detail_view, @intCast(ix), @intCast(row));
    const end_row = row + @min(lines, vp.height);
    const visible_end = @min(end_row, t.hits.len);
    if (m.toggle_details and visible_end > row) for (t.hits[row..visible_end]) |*hit| {
        hit.* = .{ .left = ix, .right = ix + iw, .hit = .modal_details };
    };
    return end_row;
}

fn renderModalRows(t: Surface, m: view.Modal, hx: u32, hw: u32, ix: u32, iw: u32, start_row: u32, max_rows: u32) !u32 {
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
        if (row < t.hits.len) t.hits[row] = .{ .left = hx, .right = hx + hw, .hit = .{ .modal = i } };
        row += 1;
    }
    return row;
}

pub fn draw(t: Surface, m: view.Modal, a: Allocator, chat_top: u32) !void {
    const ctx = t.ctx;
    @memset(t.hits, null);
    const b = bounds(t, m, chat_top);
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
        const rh_cells = try text_utils.countLineCells(m.right_hint);
        const title_cells = try text_utils.countLineCells(m.title);
        if (b.w > title_cells + rh_cells + 5) {
            const rh_color = if (std.mem.indexOf(u8, m.right_hint, "OUTSIDE") != null or std.mem.indexOf(u8, m.right_hint, "PROTECTED") != null) t.colors.red else t.colors.muted;
            try t.fittedBg(b.x + b.w - 2 - rh_cells, b.y, rh_cells, m.right_hint, rh_color, t.colors.modal_bg, Attr.BOLD);
        }
    }
    if (m.toggle_details and b.y < t.hits.len) t.hits[b.y] = .{ .left = b.x, .right = b.x + b.w, .hit = .modal_details };

    var row = b.y + 1;
    const content_bottom = b.y + card_h;
    if (m.search) |query| {
        if (row < content_bottom) {
            try ctx.fillBufferRect(t.canvas, hx, row, hw, 1, t.colors.surface_soft);
            const label_text = m.search_label;
            try t.fittedBg(ix, row, iw, label_text, t.colors.accent, t.colors.surface_soft, 0);
            const label_width = try text_utils.countLineCells(label_text);
            const query_width = iw -| label_width;
            if (query_width > 0) {
                const query_x = ix + label_width;
                if (query.len == 0) {
                    try t.fittedBg(query_x, row, query_width, m.search_placeholder, t.colors.muted, t.colors.surface_soft, 0);
                } else {
                    const at = m.search_cursor orelse query.len;
                    const input = try a.print("{s}▏{s}", .{ query[0..at], query[at..] });
                    try ctx.textBufferSetText(t.detail_document, input);
                    const buffer = (try ctx.raw().getTextBuffer(t.detail_document)).buffer;
                    const overflow = buffer.measureText(input[0 .. at + "▏".len]) -| query_width;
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
        row = try renderModalRows(t, m, hx, hw, row_ix, row_iw, row, @intCast(rows_budget));
        if (m.rows.len > 0 and m.details.len > 0 and row < content_bottom) row += 1;
        _ = try renderModalDetails(t, m, a, ix, iw, row, content_bottom -| row);
    } else {
        const detail_room = if (m.rows.len > 0) room -| @min(room / 2 + 1, m.rows.len) else room;
        row = try renderModalDetails(t, m, a, ix, iw, row, detail_room);
        _ = try renderModalRows(t, m, hx, hw, row_ix, row_iw, row, content_bottom -| row);
    }
    if (has_outside_hint) {
        try t.fittedBg(b.x, b.y + card_h, b.w, m.hint, t.colors.muted, t.colors.bg, 0);
    }
}
