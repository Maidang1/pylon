//! Bind a picker confirmation to the source the CLI will actually use.
//! Keep credentials out of labels and out of the child command line.
const std = @import("std");
const S = []const u8;

pub const Review = struct {
    kind: S,
    label: S,
    digest: S,
};

fn digest(a: std.mem.Allocator, fields: []const S) !S {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (fields) |field| {
        hash.update(std.mem.asBytes(&field.len));
        hash.update(field);
    }
    return a.dupe(u8, &std.fmt.bytesToHex(hash.finalResult(), .lower));
}

fn label(a: std.mem.Allocator, source: S) !S {
    // Never forward URL userinfo or the query string to the panel.
    const end = std.mem.indexOfAny(u8, source, "?\r\n") orelse source.len;
    const value = source[0..end];
    const start: usize = if (std.mem.indexOf(u8, value, "://")) |sep| sep + 3 else if (std.ascii.startsWithIgnoreCase(value, "git:")) 4 else return value;
    const slash = std.mem.indexOfScalarPos(u8, value, start, '/') orelse value.len;
    const at = std.mem.lastIndexOfScalar(u8, value[start..slash], '@') orelse return value;
    return a.print("{s}{s}", .{ value[0..start], value[start + at + 1 ..] });
}

pub fn direct(a: std.mem.Allocator, source: S) !Review {
    return .{
        .kind = if (std.ascii.startsWithIgnoreCase(source, "npm:")) "npm" else "git",
        .label = try label(a, source),
        .digest = try digest(a, &.{ "direct", source }),
    };
}

pub fn entry(a: std.mem.Allocator, market: S, source: @import("store.zig").MarketplacePluginSource) !Review {
    const kind = @tagName(source.kind);
    const url = source.url.?;
    return .{
        .kind = kind,
        .label = try a.print("{s}{s}{s}{s}{s}", .{ try label(a, url), if (source.ref != null) " ref " else "", source.ref orelse "", if (source.path != null) " / " else "", source.path orelse "" }),
        .digest = try digest(a, &.{ market, kind, url, source.ref orelse "", source.path orelse "" }),
    };
}

pub fn marketReview(a: std.mem.Allocator, m: anytype) !Review {
    return .{
        .kind = m.kind,
        .label = if (std.mem.eql(u8, m.kind, "local")) m.local_dir else try label(a, m.source),
        .digest = try digest(a, &.{ "marketplace", m.name, m.kind, m.source, m.local_dir }),
    };
}
