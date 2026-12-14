//! Prime daemon mutations for the selected native session.
const core = @import("../shared/client.zig");
const std = @import("std");

pub const Method = enum { set_mcp_static_token, remove_mcp_connection, replace_acp_mcp_servers };

pub fn handle(b: anytype, p: core.Value, method: Method) !void {
    const server = core.text(p, "server");
    switch (method) {
        .set_mcp_static_token => {
            if (server.len == 0) return b.fail("set_mcp_static_token requires a server");
            if (core.field(p, "token") != .string) return b.fail("set_mcp_static_token requires a token");
            const token = std.mem.trim(u8, core.text(p, "token"), &std.ascii.whitespace);
            if (token.len == 0) return b.fail("The pasted token is empty.");
            try b.conn.sendCommand(.{ .@"mcp.set_static_token" = .{ .server = server, .token = token } });
            const result = try b.wait("mcp.token_result");
            // Native envelopes omit absent optionals. Prime keeps both keys.
            try b.send(.{
                .server = server,
                .endpoint = core.text(result, "endpoint"),
                .verified = core.boolean(result, "verified"),
                .toolCount = core.field(result, "toolCount"),
                .@"error" = core.field(result, "error"),
            });
        },
        .remove_mcp_connection => {
            if (server.len == 0) return b.fail("remove_mcp_connection requires a server");
            try b.conn.sendCommand(.{ .@"mcp.remove_connection" = .{ .server = server } });
            try b.send(try b.wait("mcp.removed"));
        },
        .replace_acp_mcp_servers => {
            const owner = core.text(p, "ownerId");
            if (owner.len == 0) return b.fail("ACP MCP owner id is required");
            const servers = core.field(p, "servers");
            if (servers != .array) return b.fail("Expected an array of ACP MCP servers");
            try b.conn.sendCommand(.{ .@"mcp.replace_acp_servers" = .{ .owner_id = owner, .servers = servers.array.items } });
            _ = try b.wait("mcp.acp_replaced");
            try b.ok();
        },
    }
}
