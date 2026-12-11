const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn decode(a: Allocator, bytes: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return a.dupe(u8, bytes);
    return a.print("{f}", .{std.unicode.fmtUtf8(bytes)});
}

// Bracketed text paste consumes the same ECMA-48 sequences as OpenTUI's textarea.
fn skipEscape(text: []const u8, start: usize, c1: bool) usize {
    var i = start;
    const opcode: u8 = if (c1) text[i - 1] - 0x40 else if (i < text.len) text[i] else return i;
    if (!c1 and (opcode == '[' or std.mem.findScalar(u8, "P]X^_", opcode) != null)) i += 1;
    if (opcode == '[') {
        while (i < text.len and text[i] >= 0x30 and text[i] <= 0x3f) i += 1;
        while (i < text.len and text[i] >= 0x20 and text[i] <= 0x2f) i += 1;
        if (i < text.len and text[i] >= 0x40 and text[i] <= 0x7e) i += 1;
    } else if (std.mem.findScalar(u8, "P]X^_", opcode) != null) {
        while (i < text.len) : (i += 1) {
            if (text[i] == 7) return i + 1;
            if (text[i] == 0x1b) return if (i + 1 < text.len and text[i + 1] == '\\') i + 2 else i;
            if (std.mem.startsWith(u8, text[i..], "\xc2\x9c")) return i + 2;
        }
    } else if (!c1) {
        while (i < text.len and text[i] >= 0x20 and text[i] <= 0x2f) i += 1;
        if (i < text.len and text[i] >= 0x30 and text[i] <= 0x7e) i += 1;
    }
    return i;
}

pub fn clean(arena: Allocator, bytes: []const u8) ![]const u8 {
    const text = if (std.unicode.utf8ValidateSlice(bytes)) bytes else try decode(arena, bytes);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = if (std.mem.startsWith(u8, text, "\xef\xbb\xbf")) 3 else 0;
    while (i < text.len) {
        const b = text[i];
        if (b == 0x1b) {
            i = skipEscape(text, i + 1, false);
            continue;
        }
        if (b == 0xc2 and i + 1 < text.len and text[i + 1] <= 0x9f) {
            i = skipEscape(text, i + 2, true);
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(b) catch unreachable;
        if ((b >= ' ' and b != 127) or b == '\t' or b == '\r' or b == '\n') try out.appendSlice(arena, text[i..][0..n]);
        i += n;
    }
    return out.items;
}

test "short paste keeps Unicode and line breaks and strips terminal controls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("猫\ntext�", try clean(arena.allocator(), "\x1b[2J猫\n\x1b]52;clipboard-data\x07\xc2\x9b31mtext\x00\xff"));
}
