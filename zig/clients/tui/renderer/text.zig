const std = @import("std");
const ot = @import("opentui");
const Allocator = std.mem.Allocator;

pub const spinner_frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

pub fn spinnerGlyph(frame: usize) []const u8 {
    return spinner_frames[frame % spinner_frames.len];
}

pub fn firstNonEmptyLine(bytes: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (trimmed.len > 0) return trimmed;
    }
    return "";
}

pub fn formatDurationSec(a: Allocator, total_s: u64) ![]const u8 {
    if (total_s < 60) return a.print("{d}s", .{total_s});
    if (total_s < 3600) return a.print("{d}m {d}s", .{ total_s / 60, total_s % 60 });
    return a.print("{d}h {d}m", .{ total_s / 3600, (total_s % 3600) / 60 });
}

/// Compact elapsed labels used by transcript steps: 160ms, 0.8s, 18.4s.
pub fn formatElapsed(a: Allocator, ms: i64) ![]const u8 {
    const clamped: i64 = @max(0, ms);
    if (clamped < 1000) return a.print("{d}ms", .{clamped});
    const tenths = @divTrunc(clamped + 50, 100);
    if (tenths < 600) return a.print("{d}.{d}s", .{ @divTrunc(tenths, 10), @rem(tenths, 10) });
    return formatDurationSec(a, @intCast(@divTrunc(clamped, 1000)));
}

// OpenTUI's rope treats CR, CRLF and LF as one logical line break. Use the
// same representation for text ranges, visual previews and mouse hit mapping.
pub fn normalized(a: Allocator, bytes: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, bytes, '\r') == null) return bytes;
    const copy = try std.mem.replaceOwned(u8, a, bytes, "\r\n", "\n");
    std.mem.replaceScalar(u8, copy, '\r', '\n');
    return copy;
}

pub fn countLineCells(line: []const u8) !u32 {
    return ot.Context.measureEditText(line, 4, .hidden, .unicode);
}
