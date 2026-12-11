const std = @import("std");
const ot = @import("opentui");
const view = @import("../view.zig");
const Surface = @import("../renderer/surface.zig").Surface;
const Allocator = std.mem.Allocator;
const Attr = ot.TextAttributes;

const palette = @import("palette.zig");
const status = @import("status.zig");

pub const Cursor = struct { x: u32 = 0, y: u32 = 0, visible: bool = false };

pub const Layout = struct {
    padded: bool,
    box_x: u32,
    box_w: u32,
    editor_x: u32,
    editor_y: u32,
    editor_w: u32,
    editor_h: u32,
    chip_y: u32,
    chip_h: u32,
    composer_y: u32,
    composer_h: u32,
    working_y: u32,
    working: bool,
    palette: palette.Layout,
    status_row: u32,

    pub fn measure(t: Surface, f: view.Frame, show_working_row: bool) !Layout {
        const p = f.prompt;
        const status_row = if (t.height > 1) t.height - 1 else t.height;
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
        const palette_avail = status_row -| editor_h -| working_h -| (if (padded) @as(u32, 3) else 1);
        const want_hdr: u32 = if (has_palette and (file_mode or arg_mode) and palette_avail > 1) 1 else 0;
        const palette_h: u32 = if (has_palette) @intCast(@min(f.options.len, @min(8, palette_avail -| want_hdr))) else 0;
        const hdr_h: u32 = if (palette_h > 0) want_hdr else 0;
        const slash_foot_h: u32 = if (slash_mode and palette_h > 0 and f.options.len > palette_h and palette_avail > palette_h + hdr_h) 1 else 0;
        const pal_h: u32 = if (palette_h > 0) palette_h + hdr_h + slash_foot_h else 0;
        const chip_avail = status_row -| editor_h -| pal_h -| working_h -| (if (padded) @as(u32, 3) else 1);
        const chip_h: u32 = @intCast(@min(p.chips.items.len, chip_avail));
        const composer_h = chip_h + editor_h + (if (padded) @as(u32, 2) else 0);

        const composer_y = status_row -| composer_h;
        const working_y = composer_y -| working_h;
        const pal_y = working_y -| pal_h;
        const chip_y = composer_y + @intFromBool(padded);
        const editor_y = chip_y + chip_h;
        return .{
            .padded = padded,
            .box_x = box_x,
            .box_w = box_w,
            .editor_x = editor_x,
            .editor_y = editor_y,
            .editor_w = editor_w,
            .editor_h = editor_h,
            .chip_y = chip_y,
            .chip_h = chip_h,
            .composer_y = composer_y,
            .composer_h = composer_h,
            .working_y = working_y,
            .working = show_working_row,
            .palette = .{ .x = box_x, .y = pal_y, .width = box_w, .rows = palette_h, .header = hdr_h > 0, .footer = slash_foot_h > 0 },
            .status_row = status_row,
        };
    }
};

pub const Composer = struct {
    last_background: ?ot.RGBA = null,

    pub fn draw(self: *Composer, t: Surface, f: view.Frame, a: Allocator, layout: Layout) !Cursor {
        const p = f.prompt;
        const ctx = t.ctx;
        if (layout.palette.rows > 0) try palette.draw(t, f, a, layout.palette);
        if (layout.working and layout.box_w > 0) try status.working(t, f, a, layout.box_x, layout.box_w, layout.working_y);
        const composer_bg = if (p.shell) t.colors.shell_bg else t.colors.surface;
        if (layout.composer_h > 0 and layout.box_w > 0) {
            try ctx.fillBufferRect(t.canvas, layout.box_x, layout.composer_y, layout.box_w, layout.composer_h, composer_bg);
        }
        if (p.shell and layout.padded and layout.box_w >= 26) {
            try t.fittedBg(layout.box_x + 2, layout.composer_y, 9, "! shell", t.colors.pink, composer_bg, Attr.BOLD);
            try t.fittedBg(layout.box_x + layout.box_w - 10, layout.composer_y, 8, "esc exit", t.colors.dim, composer_bg, 0);
        }

        for (p.chips.items[p.chips.items.len - layout.chip_h ..], 0..) |chip, i| {
            try t.fittedBg(layout.editor_x, layout.chip_y + @as(u32, @intCast(i)), layout.editor_w, try chip.label(a), t.colors.cyan, composer_bg, 0);
        }
        if (layout.editor_y < layout.status_row) {
            try t.fittedBg(layout.editor_x - 2, layout.editor_y, 1, if (p.shell) "!" else "›", if (p.shell) t.colors.pink else t.colors.muted, composer_bg, Attr.BOLD);
            if (self.last_background == null or !std.meta.eql(self.last_background.?, composer_bg)) {
                try ctx.editSetDefaults(p.editor.edit, .{ .fields = .{ .foreground = true, .background = true }, .foreground = t.colors.fg, .background = composer_bg });
                self.last_background = composer_bg;
            }
            try ctx.drawEditorView(t.canvas, null, p.view, @intCast(layout.editor_x), @intCast(layout.editor_y));
            if (p.text().len == 0) try t.fittedBg(layout.editor_x, layout.editor_y, layout.editor_w, if (p.shell) "输入 Shell 命令…" else "Ask Pylon to do anything", t.colors.muted, composer_bg, 0);
            for (0..layout.editor_h) |i| if (layout.editor_y + i < t.hits.len) {
                t.hits[layout.editor_y + i] = .{ .left = layout.editor_x, .right = layout.editor_x + layout.editor_w, .hit = .{ .prompt = .{ .x = 0, .y = @intCast(i) } } };
            };
        }
        const cursor = try p.editor.layout();
        return .{
            .x = @min(t.width, layout.editor_x + 1 + cursor.col),
            .y = @min(t.height, layout.editor_y + cursor.row + 1),
            .visible = f.modal == null and t.width > 2 and layout.editor_y < layout.status_row,
        };
    }
};
