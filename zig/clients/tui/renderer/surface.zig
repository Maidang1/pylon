const std = @import("std");
const ot = @import("opentui");
const view = @import("../view.zig");
const Allocator = std.mem.Allocator;
const Attr = ot.TextAttributes;

pub const Target = struct { hit: view.Hit, left: u32, right: u32 };

pub const Surface = struct {
    ctx: *ot.Context,
    canvas: ot.context.Handle,
    detail_document: ot.context.Handle,
    detail_view: ot.context.Handle,
    width: u32,
    height: u32,
    home: []const u8,
    colors: *const @import("../theme.zig").Colors,
    hits: []?Target,

    pub fn label(t: Surface, x: u32, y: u32, bytes: []const u8, color: ot.RGBA, bold: bool) !void {
        try t.fitted(x, y, t.width -| x, bytes, color, bold);
    }
    pub fn fitted(t: Surface, x: u32, y: u32, width: u32, bytes: []const u8, color: ot.RGBA, bold: bool) !void {
        try t.fittedBg(x, y, width, bytes, color, null, if (bold) Attr.BOLD else 0);
    }
    pub fn fittedBg(t: Surface, x: u32, y: u32, width: u32, bytes: []const u8, color: ot.RGBA, bg_color: ?ot.RGBA, attrs: u32) !void {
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
    pub fn displayWorkspace(t: Surface, a: Allocator, workspace: []const u8) ![]const u8 {
        const in_home = t.home.len > 0 and std.mem.startsWith(u8, workspace, t.home) and (workspace.len == t.home.len or workspace[t.home.len] == '/');
        return if (in_home) a.print("~{s}", .{workspace[t.home.len..]}) else workspace;
    }
};
