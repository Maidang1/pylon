const std = @import("std");
const ot = @import("opentui");
const state = @import("../state/state.zig");
const Surface = @import("../renderer/surface.zig").Surface;
const Allocator = std.mem.Allocator;
const Attr = ot.TextAttributes;

pub fn draw(t: Surface, page: @import("../session_browser.zig").Page, s: *const state.State, a: Allocator, now: i64) !void {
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
        t.hits[y] = .{ .left = x, .right = t.width, .hit = .{ .modal = index } };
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
}
