//! Credential naming and the standalone MCP authorization helper shared by the CLI and daemon.
const std = @import("std");

pub const script = @embedFile("oauth.py");

pub fn credentialPath(a: std.mem.Allocator, home: []const u8, name: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(name, &digest, .{});
    return a.print("{s}/mcp-oauth/{s}.json", .{ home, std.fmt.bytesToHex(digest, .lower) });
}
