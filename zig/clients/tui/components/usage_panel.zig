//! Right-side "Usage" workbench panel: context window, prompt composition,
//! session totals and a recent-turn sparkline, drawn on the flat cell grid.
const std = @import("std");
const ot = @import("opentui");
const state = @import("../state/state.zig");
const usage_view = @import("../state/usage_view.zig");
const Surface = @import("../renderer/surface.zig").Surface;
const text_utils = @import("../renderer/text.zig");
const Allocator = std.mem.Allocator;
const Attr = ot.TextAttributes;

pub const Data = usage_view.Data;

const content_lines: u32 = 13;
const block_on = "█";
const block_off = "░";
const spark_blocks = [_][]const u8{ "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" };

pub fn formatTokens(a: Allocator, n: u64) ![]const u8 {
    if (n < 1000) return a.print("{d}", .{n});
    if (n < 1_000_000) {
        const tenths = (n + 50) / 100;
        const whole = tenths / 10;
        if (whole < 1000) {
            const frac = tenths % 10;
            if (frac == 0) return a.print("{d}k", .{whole});
            return a.print("{d}.{d}k", .{ whole, frac });
        }
    }
    const tenths = (n + 50_000) / 100_000;
    const whole = tenths / 10;
    const frac = tenths % 10;
    if (frac == 0) return a.print("{d}m", .{whole});
    return a.print("{d}.{d}m", .{ whole, frac });
}

pub fn formatCost(a: Allocator, usd: f64) ![]const u8 {
    if (usd != usd or usd < 0 or usd > 1e12) return "—";
    if (usd == 0) return "$0.00";
    if (usd < 0.000001) return "<$0.000001";
    if (usd < 0.01) return a.print("${d:.4}", .{usd});
    return a.print("${d:.2}", .{usd});
}

/// Number of filled cells in a percentage bar of `cells` width.
pub fn filledCells(percent: f64, cells: u32) u32 {
    const ratio = std.math.clamp(percent / 100.0, 0.0, 1.0);
    const raw: f64 = @round(ratio * @as(f64, @floatFromInt(cells)));
    return @min(cells, @as(u32, @intFromFloat(raw)));
}

fn repeatGlyph(buf: []u8, glyph: []const u8, count: u32) []const u8 {
    var len: usize = 0;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        @memcpy(buf[len .. len + glyph.len], glyph);
        len += glyph.len;
    }
    return buf[0..len];
}

const Painter = struct {
    t: Surface,
    ix: u32,
    iw: u32,
    bg: ot.RGBA,
    top: u32,
    visible: u32,
    base_y: u32,

    fn row(p: Painter, index: u32) ?u32 {
        if (index < p.top) return null;
        const offset = index - p.top;
        if (offset >= p.visible) return null;
        return p.base_y + offset;
    }

    fn put(p: Painter, row_y: u32, col: u32, width: u32, bytes: []const u8, color: ot.RGBA, attrs: u32) !void {
        if (width == 0 or bytes.len == 0 or col >= p.t.width) return;
        try p.t.fittedBg(col, row_y, @min(width, p.t.width - col), bytes, color, p.bg, attrs);
    }

    fn putRight(p: Painter, row_y: u32, bytes: []const u8, color: ot.RGBA, attrs: u32) !void {
        if (bytes.len == 0 or p.iw == 0) return;
        const cells = try text_utils.countLineCells(bytes);
        if (cells >= p.iw) return p.put(row_y, p.ix, p.iw, bytes, color, attrs);
        try p.put(row_y, p.ix + p.iw - cells, cells, bytes, color, attrs);
    }
};

fn drawSection(p: Painter, row_y: u32, left: []const u8, right: []const u8) !void {
    const right_cells = try text_utils.countLineCells(right);
    const has_right = right.len > 0 and right_cells + 2 <= p.iw;
    const left_w = if (has_right) p.iw - right_cells - 1 else p.iw;
    try p.put(row_y, p.ix, left_w, left, p.t.colors.dim, Attr.BOLD);
    if (has_right) try p.putRight(row_y, right, p.t.colors.muted, 0);
}

fn drawLegend(p: Painter, row_y: u32, swatch: []const u8, swatch_color: ot.RGBA, label: []const u8, value: []const u8) !void {
    try p.put(row_y, p.ix, 1, swatch, swatch_color, 0);
    const label_x = p.ix + 1 + 1;
    const avail = p.iw -| 2;
    const value_cells = try text_utils.countLineCells(value);
    if (value_cells > 0 and value_cells + 2 < avail) {
        try p.put(row_y, label_x, avail - value_cells - 1, label, p.t.colors.fg, 0);
        try p.put(row_y, p.ix + p.iw - value_cells, value_cells, value, p.t.colors.muted, 0);
    } else {
        try p.put(row_y, label_x, avail, label, p.t.colors.fg, 0);
    }
}

fn drawKv(p: Painter, row_y: u32, label: []const u8, value: []const u8) !void {
    const value_cells = try text_utils.countLineCells(value);
    if (value_cells >= p.iw) return p.put(row_y, p.ix, p.iw, value, p.t.colors.fg, 0);
    const label_w = p.iw - value_cells -| 1;
    try p.put(row_y, p.ix, label_w, label, p.t.colors.muted, 0);
    try p.put(row_y, p.ix + p.iw - value_cells, value_cells, value, p.t.colors.fg, 0);
}

fn tokenValue(a: Allocator, v: ?u64) ![]const u8 {
    return if (v) |n| formatTokens(a, n) else "—";
}

pub const Panel = struct {
    top: u32 = 0,
    bounds: ?struct { x: u32, y: u32, height: u32 } = null,

    pub fn wheel(self: *Panel, x: u32, y: u32, up: bool) bool {
        const r = self.bounds orelse return false;
        if (x < r.x or y < r.y or y >= r.y + r.height) return false;
        self.top = if (up) self.top -| 1 else self.top +| 1;
        return true;
    }

    /// Draws from State. Unknown data is rendered as an em dash, never guessed.
    pub fn draw(self: *Panel, t: Surface, s: *state.State, a: Allocator, x: u32, y: u32, rows: u32, side: bool) !void {
        try self.drawData(t, usage_view.fromState(s), a, x, y, rows, side);
    }

    pub fn drawData(self: *Panel, t: Surface, d: Data, a: Allocator, x: u32, y: u32, rows: u32, side: bool) !void {
        if (rows == 0 or t.width == 0 or t.height == 0) return;
        self.bounds = .{ .x = x, .y = y, .height = rows };
        const width = t.width -| x;
        const pad: u32 = if (side) 2 else 1;
        const bg = t.colors.surface_soft;
        try t.ctx.fillBufferRect(t.canvas, x, y, width, rows, bg);
        if (width <= pad or y >= t.height) return;
        const ix = x + pad;
        const iw = width -| pad -| 1;
        if (iw == 0) return;
        const has_footer = rows >= 2;
        const visible = if (has_footer) rows - 1 else rows;
        self.top = @min(self.top, content_lines -| visible);
        const p: Painter = .{ .t = t, .ix = ix, .iw = iw, .bg = bg, .top = self.top, .visible = visible, .base_y = y };

        // Title: "Usage · <model basename>".
        if (p.row(0)) |row_y| {
            try p.put(row_y, ix, 5, "Usage", t.colors.fg_bright, Attr.BOLD);
            const model = std.fs.path.basename(d.model);
            if (model.len > 0 and iw > 8) {
                const suffix = try a.print(" · {s}", .{model});
                try p.put(row_y, ix + 5, iw - 5, suffix, t.colors.muted, 0);
            }
        }

        // CONTEXT section header with used / limit.
        const used_limit = if (d.context_used != null and d.context_limit != null)
            try a.print("{s} / {s}", .{ try formatTokens(a, d.context_used.?), try formatTokens(a, d.context_limit.?) })
        else
            "—";
        if (p.row(1)) |row_y| try drawSection(p, row_y, "CONTEXT", used_limit);

        // Big percentage plus "used" label.
        if (p.row(2)) |row_y| {
            if (d.context_percent) |raw| {
                const pct = std.math.clamp(raw, 0.0, 100.0);
                const pct_color = if (pct >= 85) t.colors.red else if (pct >= 70) t.colors.amber else t.colors.fg_bright;
                const pct_text = try a.print("{d}%", .{@as(u32, @intFromFloat(@round(pct)))});
                try p.put(row_y, ix, iw, pct_text, pct_color, Attr.BOLD);
                const cells = try text_utils.countLineCells(pct_text);
                if (cells + 6 <= iw) try p.put(row_y, ix + cells + 1, iw - cells - 1, "used", t.colors.muted, 0);
            } else {
                try p.put(row_y, ix, 1, "—", t.colors.muted, 0);
            }
        }

        // Block-cell usage bar.
        if (p.row(3)) |row_y| {
            if (d.context_percent) |pct| {
                const cells: u32 = @min(iw, 20);
                const filled = filledCells(pct, cells);
                const bar_color = if (pct >= 85) t.colors.red else if (pct >= 70) t.colors.amber else t.colors.accent;
                var on_buf: [64]u8 = undefined;
                var off_buf: [64]u8 = undefined;
                const on_text = repeatGlyph(&on_buf, block_on, filled);
                const off_text = repeatGlyph(&off_buf, block_off, cells - filled);
                if (on_text.len > 0) try p.put(row_y, ix, filled, on_text, bar_color, 0);
                if (off_text.len > 0) try p.put(row_y, ix + filled, cells - filled, off_text, t.colors.border_dim, 0);
            } else {
                try p.put(row_y, ix, 1, "—", t.colors.dim, 0);
            }
        }

        // Prompt composition.
        if (p.row(4)) |row_y| try drawLegend(p, row_y, "●", t.colors.purple, "system + instructions", try tokenValue(a, d.system_tokens));
        if (p.row(5)) |row_y| try drawLegend(p, row_y, "●", t.colors.cyan, "tools / skills / mcp", try tokenValue(a, d.tools_tokens));
        if (p.row(6)) |row_y| try drawLegend(p, row_y, "●", t.colors.accent, "messages", try tokenValue(a, d.messages_tokens));

        // SESSION section.
        if (p.row(8)) |row_y| try drawSection(p, row_y, "SESSION", "");
        const cost_text = if (d.cost_usd) |usd| try formatCost(a, usd) else "—";
        if (p.row(9)) |row_y| try drawKv(p, row_y, "cost", cost_text);
        const io_text = if (d.input_tokens != null or d.output_tokens != null)
            try a.print("{s} / {s}", .{ try tokenValue(a, d.input_tokens), try tokenValue(a, d.output_tokens) })
        else
            "—";
        if (p.row(10)) |row_y| try drawKv(p, row_y, "tokens in / out", io_text);
        if (p.row(11)) |row_y| try drawKv(p, row_y, "cached", try tokenValue(a, d.cached_tokens));

        // Seven-bar turn sparkline.
        if (p.row(12)) |row_y| {
            if (d.history) |history| {
                for (history, 0..) |value, i| {
                    const clamped = std.math.clamp(value, 0.0, 1.0);
                    const idx: usize = @min(spark_blocks.len - 1, @as(usize, @intFromFloat(@round(clamped * 7.0))));
                    const color = if (clamped >= 0.75) t.colors.accent else t.colors.muted;
                    try p.put(row_y, ix + @as(u32, @intCast(i)), 1, spark_blocks[idx], color, 0);
                }
            } else {
                try p.put(row_y, ix, 1, "—", t.colors.dim, 0);
            }
        }

        // Footer hints.
        if (has_footer) {
            const fy = y + rows - 1;
            const left = "src: llm.usage";
            const right = "/usage 全页";
            const left_cells = try text_utils.countLineCells(left);
            const right_cells = try text_utils.countLineCells(right);
            try p.put(fy, ix, iw, left, t.colors.dim, 0);
            if (left_cells + right_cells + 2 <= iw) try p.putRight(fy, right, t.colors.dim, 0);
        }
    }
};

test "usage panel token and cost formatting stays compact and honest" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const sa = arena.allocator();
    try std.testing.expectEqualStrings("512", try formatTokens(sa, 512));
    try std.testing.expectEqualStrings("8.2k", try formatTokens(sa, 8_200));
    try std.testing.expectEqualStrings("45k", try formatTokens(sa, 45_000));
    try std.testing.expectEqualStrings("48.3k", try formatTokens(sa, 48_300));
    try std.testing.expectEqualStrings("1.2m", try formatTokens(sa, 1_200_000));
    try std.testing.expectEqualStrings("$0.00", try formatCost(sa, 0));
    try std.testing.expectEqualStrings("$0.34", try formatCost(sa, 0.34));
    try std.testing.expectEqualStrings("$0.0034", try formatCost(sa, 0.0034));
    try std.testing.expectEqualStrings("—", try formatCost(sa, -1));
    try std.testing.expectEqual(@as(u32, 7), filledCells(35, 20));
    try std.testing.expectEqual(@as(u32, 20), filledCells(150, 20));
    try std.testing.expectEqual(@as(u32, 0), filledCells(0, 20));
}

test "usage panel renders known session values on the cell grid" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const canvas = try ctx.createBuffer(36, 16, .{});
    defer ctx.destroy(canvas) catch {};
    const doc = try ctx.createTextBuffer(.unicode);
    defer ctx.destroy(doc) catch {};
    const vp = try ctx.createTextBufferView(doc);
    defer ctx.destroy(vp) catch {};
    var no_hits: [0]?@import("../renderer/surface.zig").Target = .{};
    const theme = @import("../theme.zig");
    const surf: Surface = .{
        .ctx = ctx,
        .canvas = canvas,
        .detail_document = doc,
        .detail_view = vp,
        .width = 36,
        .height = 16,
        .home = "",
        .colors = theme.Theme.dark.colors(),
        .hits = no_hits[0..],
    };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var panel: Panel = .{};
    const data: Data = .{
        .context_used = 45_200,
        .context_limit = 128_000,
        .context_percent = 35,
        .system_tokens = 8_200,
        .tools_tokens = 3_100,
        .messages_tokens = 33_900,
        .cost_usd = 0.34,
        .input_tokens = 48_300,
        .output_tokens = 1_800,
        .cached_tokens = 31_400,
        .history = .{ 0.2, 0.4, 0.2, 0.5, 0.9, 0.4, 0.6 },
        .model = "claude-opus-4-5",
    };
    try panel.drawData(surf, data, arena.allocator(), 0, 0, 16, true);
    const canvas_data = try ctx.raw().getBuffer(canvas);
    var screen: [8192]u8 = undefined;
    const text = screen[0..try canvas_data.writeResolvedChars(&screen, true)];
    try std.testing.expect(std.mem.indexOf(u8, text, "Usage · claude-opus-4-5") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "CONTEXT") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "45.2k / 128k") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "35%") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "system + instructions") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "8.2k") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "tools / skills / mcp") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "3.1k") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "messages") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "33.9k") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "SESSION") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "$0.34") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "48.3k / 1.8k") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "31.4k") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "▇") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "src: llm.usage") != null);
    var filled: usize = 0;
    var idx: usize = 0;
    while (std.mem.indexOfPos(u8, text, idx, "█")) |pos| {
        filled += 1;
        idx = pos + 1;
    }
    try std.testing.expectEqual(@as(usize, 7), filled);
}

test "usage panel shows em dashes when values are unknown" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const canvas = try ctx.createBuffer(32, 15, .{});
    defer ctx.destroy(canvas) catch {};
    const doc = try ctx.createTextBuffer(.unicode);
    defer ctx.destroy(doc) catch {};
    const vp = try ctx.createTextBufferView(doc);
    defer ctx.destroy(vp) catch {};
    var no_hits: [0]?@import("../renderer/surface.zig").Target = .{};
    const theme = @import("../theme.zig");
    const surf: Surface = .{
        .ctx = ctx,
        .canvas = canvas,
        .detail_document = doc,
        .detail_view = vp,
        .width = 32,
        .height = 15,
        .home = "",
        .colors = theme.Theme.dark.colors(),
        .hits = no_hits[0..],
    };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var panel: Panel = .{};
    try panel.drawData(surf, .{}, arena.allocator(), 0, 0, 15, true);
    const canvas_data = try ctx.raw().getBuffer(canvas);
    var screen: [8192]u8 = undefined;
    const text = screen[0..try canvas_data.writeResolvedChars(&screen, true)];
    try std.testing.expect(std.mem.indexOf(u8, text, "CONTEXT") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "—") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "0%") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "$") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "█") == null);
}
