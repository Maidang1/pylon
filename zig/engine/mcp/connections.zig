//! Static grants share the MCP credential file, endpoint check and directory
//! lock with login/logout. The verification record is part of the same file.
const std = @import("std");
const helper = @import("../../core/oauth_helper.zig");
const atomicWriteFile = @import("../../core/fs.zig").atomicWriteFile;
const Registry = @import("registry.zig").McpRegistry;
const Result = @FieldType(@import("../../core/protocol/wire.zig").EventPayload, "mcp.token_result");
const A = std.mem.Allocator;
const S = []const u8;
const eq = std.mem.eql;

pub fn category(msg: S) S {
    if (std.mem.indexOf(u8, msg, "OAuth login required") != null) return "OAuth login required. Run 'pylon-agent mcp login <name>' and reconnect.";
    if (std.mem.indexOf(u8, msg, "OAuth credentials need attention") != null) return "MCP OAuth credentials need attention. Run pylon-agent mcp login again.";
    if (std.mem.indexOf(u8, msg, "HTTP 401") != null or std.mem.indexOf(u8, msg, "HTTP 403") != null) return "http-unauthorized";
    if (std.mem.indexOf(u8, msg, "HTTP ") != null) return "http-error";
    if (std.mem.indexOf(u8, msg, "TimedOut") != null) return "verification-timeout";
    if (std.mem.indexOf(u8, msg, "Connection") != null or std.mem.indexOf(u8, msg, "Host") != null) return "network-unreachable";
    return "server-rejected-handshake";
}

pub fn validateUrl(url: S) !void {
    const uri = std.Uri.parse(url) catch return error.InvalidMcpEndpoint;
    if ((!eq(u8, uri.scheme, "http") and !eq(u8, uri.scheme, "https")) or uri.host == null or uri.user != null or
        std.mem.indexOfAny(u8, url, "\r\n\x00\\") != null) return error.InvalidMcpEndpoint;
}

const Grant = struct {
    url: S,
    access: S,
    expires: ?f64 = null,
    is_static: bool = false,
    verified: bool = false,
    toolCount: ?u64 = null,
    @"error": ?S = null,
};

fn write(a: A, io: std.Io, path: S, grant: Grant) !void {
    const bytes = try std.json.Stringify.valueAlloc(a, grant, .{});
    try atomicWriteFile(a, io, path, bytes, .fromMode(0o600));
}

pub fn install(reg: *Registry, a: A, name: S, raw: S) !Result {
    const token = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (token.len == 0) return error.EmptyToken;
    for (token) |c| if (c < 33 or c >= 127) return error.InvalidBearerToken;
    const io = reg.io;
    const url = try reg.staticEndpoint(a, name);
    try validateUrl(url);
    const path = try helper.credentialPath(a, reg.home_dir, name);
    const cwd = std.Io.Dir.cwd();
    _ = try cwd.createDirPathStatus(io, std.fs.path.dirname(path).?, .fromMode(0o700));
    var grant = Grant{ .url = url, .access = token, .is_static = true };
    {
        var dir = try helper.lockedDirectory(io, path);
        defer dir.close(io);
        try write(a, io, path, grant);
    }
    // Reconnect the actual transport. Neither the filesystem lock nor the
    // registry lock is held across network operations.
    const outcome = try reg.verifyGrant(name, url);
    var result: Result = .{
        .server = name,
        .endpoint = url[0 .. std.mem.indexOfAny(u8, url, "?#") orelse url.len],
        .verified = false,
        .toolCount = null,
        .@"error" = "credential-changed",
    };
    var dir = try helper.lockedDirectory(io, path);
    defer dir.close(io);
    const bytes = cwd.readFileAlloc(io, path, a, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return result,
        else => return err,
    };
    const current = try std.json.parseFromSliceLeaky(Grant, a, bytes, .{ .ignore_unknown_fields = true });
    if (!current.is_static or !eq(u8, current.access, token) or !eq(u8, current.url, url)) return result;
    grant.verified = outcome.count != null;
    grant.toolCount = outcome.count;
    grant.@"error" = outcome.failure;
    try write(a, io, path, grant);
    result.verified = grant.verified;
    result.toolCount = grant.toolCount;
    result.@"error" = grant.@"error";
    return result;
}

pub fn remove(reg: *Registry, name: S) !bool {
    if (!@import("config.zig").isValidServerName(name)) return error.InvalidServerName;
    const removed = try helper.removeGrant(reg.allocator, reg.io, reg.home_dir, name);
    if (removed) reg.invalidateGrant(name);
    return removed;
}
