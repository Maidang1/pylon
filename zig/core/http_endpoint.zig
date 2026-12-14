//! Trust only explicitly configured HTTPS endpoints or loopback test services.
//! Never place credentials in a URL or allow a second header in a token.
const std = @import("std");
const S = []const u8;
const eq = std.mem.eql;

pub fn validate(url: S) !void {
    for (url) |ch| if (ch <= 0x20 or ch >= 0x7f or ch == '"' or ch == '\\') return error.InvalidEndpoint;
    const uri = std.Uri.parse(url) catch return error.InvalidEndpoint;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return error.InvalidEndpoint;
    const host = (uri.host orelse return error.InvalidEndpoint).percent_encoded;
    if (host.len == 0 or std.mem.indexOfScalar(u8, host, '%') != null) return error.InvalidEndpoint;
    if (eq(u8, uri.scheme, "https")) return;
    if (eq(u8, uri.scheme, "http") and (eq(u8, host, "127.0.0.1") or eq(u8, host, "localhost") or eq(u8, host, "[::1]"))) return;
    return error.InvalidEndpoint;
}

pub fn validateToken(token: S) !void {
    if (token.len == 0 or token.len > 4096) return error.InvalidToken;
    for (token) |ch| if (ch <= 0x20 or ch >= 0x7f or ch == '"' or ch == '\\') return error.InvalidToken;
}
