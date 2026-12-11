const std = @import("std");
const ot = @import("opentui");
const state = @import("../state/state.zig");
const Surface = @import("../renderer/surface.zig").Surface;
const Allocator = std.mem.Allocator;
const Attr = ot.TextAttributes;

pub const Drawer = struct {
    top: u32 = 0,
    bounds: ?struct { x: u32, y: u32, height: u32 } = null,

    pub fn wheel(self: *Drawer, x: u32, y: u32, up: bool) bool {
        const r = self.bounds orelse return false;
        if (x < r.x or y < r.y or y >= r.y + r.height) return false;
        self.top = if (up) self.top -| 3 else self.top +| 3;
        return true;
    }

    pub fn draw(self: *Drawer, t: Surface, s: *state.State, a: Allocator, x: u32, y: u32, rows: u32, side: bool) !void {
        if (rows == 0) return;
        self.bounds = .{ .x = x, .y = y, .height = rows };
        const entries = s.panels.rows(.vars);
        const get = @import("../state/state_json.zig").text;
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
        self.top = @min(self.top, native_view.getVirtualLineCount() -| vp.height);
        vp.y = self.top;
        try ctx.textViewSetViewport(t.detail_view, vp, false);
        try ctx.drawTextBufferView(t.canvas, null, t.detail_view, @intCast(header_x), @intCast(body_y));
    }
};
