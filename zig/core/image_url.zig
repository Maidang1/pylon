//! Portable image references used by the prompt, kernel results and ACP.
const std = @import("std");
const S = []const u8;

pub fn validBase64(data: S) bool {
    const body = std.mem.trimEnd(u8, data, "=");
    if (body.len == 0 or data.len % 4 != 0 or data.len - body.len > 2) return false;
    for (body) |c| if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '/') return false;
    return true;
}

/// The ACP image path must continue rejecting video. Only video-capable callers
/// opt into parsing these local data URLs.
pub fn parseVideo(url: S) !Image {
    if (!std.mem.startsWith(u8, url, "data:video/")) return error.InvalidVideo;
    const sep = std.mem.find(u8, url, ";base64,") orelse return error.InvalidVideo;
    const mime = url[5..sep];
    if (!std.mem.eql(u8, mime, "video/mp4") and !std.mem.eql(u8, mime, "video/webm")) return error.UnsupportedVideo;
    const data = url[sep + 8 ..];
    if (!validBase64(data)) return error.InvalidVideo;
    return .{ .mime = mime, .data = data };
}

pub const Image = struct {
    mime: S,
    data: S,

    pub fn fromParts(mime: S, data: S) !Image {
        if (std.ascii.startsWithIgnoreCase(mime, "video/")) return error.UnsupportedVideo;
        const canonical: S = for ([_]S{ "image/png", "image/jpeg", "image/gif", "image/webp" }) |known| {
            if (std.ascii.eqlIgnoreCase(known, mime)) break known;
        } else return error.InvalidImage;
        if (!validBase64(data)) return error.InvalidImage;
        return .{ .mime = canonical, .data = data };
    }

    pub fn parse(url: S) !Image {
        if (!std.mem.startsWith(u8, url, "data:")) return error.InvalidImage;
        const sep = std.mem.find(u8, url, ";base64,") orelse return error.InvalidImage;
        return fromParts(url[5..sep], url[sep + 8 ..]);
    }

    pub fn urlAlloc(self: Image, a: std.mem.Allocator) !S {
        return a.print("data:{s};base64,{s}", .{ self.mime, self.data });
    }
};

test "image URLs reject unsupported video, malformed base64 and non-image media" {
    try std.testing.expectError(error.UnsupportedVideo, Image.parse("data:video/mp4;base64,AAAA"));
    try std.testing.expectError(error.InvalidImage, Image.parse("data:image/jpeg;base64,aa=a"));
    try std.testing.expectError(error.InvalidImage, Image.parse("data:text/html;base64,AAAA"));
    try std.testing.expectEqualStrings("image/png", (try Image.parse("data:image/png;base64,AA==")).mime);
}
