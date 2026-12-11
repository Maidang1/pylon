const std = @import("std");
const ot = @import("opentui");
const state = @import("../state/state.zig");
const view = @import("../view.zig");
const prompt = @import("../prompt.zig");
const Surface = @import("../renderer/surface.zig").Surface;
const Allocator = std.mem.Allocator;
const Attr = ot.TextAttributes;

fn rows(t: Surface, options: []const prompt.Option, selected_idx: usize, px: u32, py: u32, pw: u32, palette_h: u32, file_mode: bool, a: Allocator) !usize {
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
        t.hits[row] = .{ .left = px, .right = px + pw, .hit = .{ .palette = idx } };
    }
    return start;
}

pub const Layout = struct {
    x: u32,
    y: u32,
    width: u32,
    rows: u32,
    header: bool,
    footer: bool,
};

pub fn draw(t: Surface, f: view.Frame, a: Allocator, layout: Layout) !void {
    const p = f.prompt;
    const px = layout.x;
    const pw = layout.width;
    const palette_h = layout.rows;
    const file_mode = p.palette == .file;
    const arg_mode = p.palette == .slash_arg;
    var row_y = layout.y;
    if (layout.header) {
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
    const start = try rows(t, f.options, p.selectedIndex(f.options), px, row_y, pw, palette_h, file_mode, a);
    if (layout.footer) {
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
