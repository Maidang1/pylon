const std = @import("std");

fn space(cp: u21) bool {
    return switch (cp) {
        '\t'...'\r', ' ', 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
        else => false,
    };
}

pub fn lastToken(text: []const u8) []const u8 {
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    var start: usize = 0;
    while (it.nextCodepoint()) |cp| if (space(cp)) {
        start = it.i;
    };
    return text[start..];
}

pub fn trim(text: []const u8) []const u8 {
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    var start = text.len;
    var end: usize = 0;
    while (it.nextCodepointSlice()) |bytes| {
        if (!space(std.unicode.utf8Decode(bytes) catch unreachable)) {
            start = @min(start, it.i - bytes.len);
            end = it.i;
        }
    }
    return text[@min(start, end)..end];
}

pub fn prefix(text: []const u8, width: usize) []const u8 {
    var i: usize = 0;
    for (0..width) |_| {
        if (i >= text.len) return text;
        i += std.unicode.utf8ByteSequenceLength(text[i]) catch return text[0..i];
    }
    return text[0..@min(i, text.len)];
}
