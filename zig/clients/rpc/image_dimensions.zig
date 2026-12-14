//! Layout metadata for elided RPC tool images. Only inspect the first
//! base64 groups covering 1 KiB, even when an attachment spans megabytes.
const std = @import("std");
const eql = std.mem.eql;
const int = std.mem.readInt;
const Size = struct { width: u32, height: u32 };

pub fn read(data: []const u8, mime: []const u8) ?Size {
    const decoder = std.base64.standard.Decoder;
    const trimmed = std.mem.trim(u8, data, " \r\n\t");
    const groups = (1024 + 2) / 3;
    const prefix = trimmed[0..@min(trimmed.len, groups * 4)];
    var buf: [groups * 3]u8 = undefined;
    const bytes = buf[0 .. decoder.calcSizeForSlice(prefix) catch return null];
    decoder.decode(bytes, prefix) catch return null;
    return header(bytes, mime);
}

fn header(b: []const u8, mime: []const u8) ?Size {
    if (eql(u8, mime, "image/png")) {
        if (b.len < 24 or !eql(u8, b[12..16], "IHDR")) return null;
        return .{ .width = int(u32, b[16..20], .big), .height = int(u32, b[20..24], .big) };
    }
    if (eql(u8, mime, "image/gif")) {
        if (b.len < 10 or !(eql(u8, b[0..6], "GIF89a") or eql(u8, b[0..6], "GIF87a"))) return null;
        return .{ .width = int(u16, b[6..8], .little), .height = int(u16, b[8..10], .little) };
    }
    if (eql(u8, mime, "image/jpeg")) {
        if (!std.mem.startsWith(u8, b, "\xff\xd8")) return null;
        var i: usize = 2;
        while (i + 4 <= b.len and b[i] == 0xff) {
            const seg = b[i..];
            switch (seg[1]) {
                0xff => i += 1,
                0x01, 0xd0...0xd8 => i += 2,
                0xd9, 0xda => return null,
                0xc0...0xc3, 0xc5...0xc7, 0xc9...0xcb, 0xcd...0xcf => {
                    if (seg.len < 9) return null;
                    return .{ .width = int(u16, seg[7..9], .big), .height = int(u16, seg[5..7], .big) };
                },
                else => i += 2 + @as(usize, int(u16, seg[2..4], .big)),
            }
        }
    }
    if (eql(u8, mime, "image/webp") and b.len >= 30 and eql(u8, b[0..4], "RIFF") and eql(u8, b[8..15], "WEBPVP8")) {
        // Plain VP8 stores the actual size. VP8L and VP8X store size minus one.
        return switch (b[15]) {
            ' ' => .{
                .width = int(u16, b[26..28], .little) & 0x3fff,
                .height = int(u16, b[28..30], .little) & 0x3fff,
            },
            'L' => blk: {
                const packed_size = int(u32, b[21..25], .little);
                break :blk .{ .width = 1 + (packed_size & 0x3fff), .height = 1 + ((packed_size >> 14) & 0x3fff) };
            },
            'X' => .{
                .width = 1 + @as(u32, int(u24, b[24..27], .little)),
                .height = 1 + @as(u32, int(u24, b[27..30], .little)),
            },
            else => null,
        };
    }
    return null;
}

test "elided image headers support PNG, GIF, progressive JPEG and the three WebP layouts" {
    const expected = Size{ .width = 640, .height = 1280 };
    const check = std.testing.expectEqual;
    try check(expected, header("\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x02\x80\x00\x00\x05\x00", "image/png").?);
    try check(expected, header("GIF89a\x80\x02\x00\x05", "image/gif").?);
    try check(expected, header("\xff\xd8\xff\xe0\x00\x04AB\xff\xc2\x00\x11\x08\x05\x00\x02\x80\x03", "image/jpeg").?);
    var webp: [30]u8 = @splat(0);
    @memcpy(webp[0..16], "RIFF....WEBPVP8 ");
    std.mem.writeInt(u16, webp[26..28], 640, .little);
    std.mem.writeInt(u16, webp[28..30], 1280, .little);
    try check(expected, header(&webp, "image/webp").?);
    webp[15] = 'L';
    std.mem.writeInt(u32, webp[21..25], 639 | (1279 << 14), .little);
    try check(expected, header(&webp, "image/webp").?);
    webp[15] = 'X';
    std.mem.writeInt(u24, webp[24..27], 639, .little);
    std.mem.writeInt(u24, webp[27..30], 1279, .little);
    try check(expected, header(&webp, "image/webp").?);
}

test "truncated or invalid headers omit dimensions and no bytes after the prefix are needed" {
    const check = std.testing.expect;
    try check(read("R0lGODlh", "image/gif") == null);
    try check(read("!!!!", "image/png") == null);
    try check(header("\xff\xd8\xff\xe1\xff\xff", "image/jpeg") == null);
    var big: [1372]u8 = @splat('A');
    @memcpy(big[0..16], "R0lGODlhAQABAIAA");
    @memcpy(big[1368..], "!!!!");
    try check(read(&big, "image/gif").?.width == 1);
}
