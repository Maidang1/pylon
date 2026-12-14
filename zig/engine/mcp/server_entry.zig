//! Owned configuration and live transport state for one MCP server.
const std = @import("std");
const Allocator = std.mem.Allocator;
const client_mod = @import("client.zig");
const McpClient = client_mod.McpClient;
const ToolInfo = client_mod.ToolInfo;

pub const DEFAULT_TIMEOUT_MS: u64 = 120_000;
const LOG_TAIL_BYTES = 16 * 1024;

pub const ServerSource = enum {
    user,
    project,
    acp,

    pub fn toString(self: ServerSource) []const u8 {
        return @tagName(self);
    }
};

pub const ServerStatus = enum {
    connecting,
    ready,
    failed,
    untrusted,
    disabled,

    pub fn toString(self: ServerStatus) []const u8 {
        return @tagName(self);
    }
};

pub const TransportKind = enum {
    stdio,
    http,

    pub fn toString(self: TransportKind) []const u8 {
        return @tagName(self);
    }
};

pub const KeyVal = struct {
    key: []u8,
    value: []u8,

    pub fn deinit(self: *KeyVal, a: Allocator) void {
        a.free(self.key);
        a.free(self.value);
    }
};

pub const ServerEntry = struct {
    name: []u8,
    source: ServerSource,
    transport: TransportKind,
    enabled: bool = true,
    timeout_ms: u64 = DEFAULT_TIMEOUT_MS,
    always_allow: std.ArrayList([]u8) = .empty,
    restrict_tools: bool = false,
    enabled_tools: std.ArrayList([]u8) = .empty,
    disabled_tools: std.ArrayList([]u8) = .empty,

    // Raw values (for trust fingerprint & display)
    raw_command: ?[]u8 = null,
    raw_args: std.ArrayList([]u8) = .empty,
    raw_env: std.ArrayList(KeyVal) = .empty,
    cwd: ?[]u8 = null,
    raw_url: ?[]u8 = null,
    raw_headers: std.ArrayList(KeyVal) = .empty,
    oauth_required: bool = false,

    // Expanded values (for spawning / connecting)
    command: ?[]u8 = null,
    args: std.ArrayList([]u8) = .empty,
    env: std.ArrayList(KeyVal) = .empty,
    url: ?[]u8 = null,
    headers: std.ArrayList(KeyVal) = .empty,

    trusted: bool = true,
    trust_pending: bool = false,
    config_error: ?[]u8 = null,

    status: ServerStatus = .disabled,
    last_error: ?[]u8 = null,
    tools: std.ArrayList(ToolInfo) = .empty,
    logs: std.ArrayList(u8) = .empty,

    client: ?*McpClient = null,
    connecting_client: ?*McpClient = null,
    // Every scheduled connection has its own generation, including during handshake.
    generation: u64 = 1,

    pub fn deinit(self: *ServerEntry, a: Allocator) void {
        a.free(self.name);
        for (self.always_allow.items) |s| a.free(s);
        self.always_allow.deinit(a);
        for (self.enabled_tools.items) |s| a.free(s);
        self.enabled_tools.deinit(a);
        for (self.disabled_tools.items) |s| a.free(s);
        self.disabled_tools.deinit(a);
        if (self.raw_command) |c| a.free(c);
        for (self.raw_args.items) |s| a.free(s);
        self.raw_args.deinit(a);
        for (self.raw_env.items) |*kv| kv.deinit(a);
        self.raw_env.deinit(a);
        if (self.cwd) |dir| a.free(dir);
        if (self.raw_url) |u| a.free(u);
        for (self.raw_headers.items) |*kv| kv.deinit(a);
        self.raw_headers.deinit(a);
        if (self.command) |c| a.free(c);
        for (self.args.items) |s| a.free(s);
        self.args.deinit(a);
        for (self.env.items) |*kv| kv.deinit(a);
        self.env.deinit(a);
        if (self.url) |u| a.free(u);
        for (self.headers.items) |*kv| kv.deinit(a);
        self.headers.deinit(a);
        if (self.config_error) |e| a.free(e);
        if (self.last_error) |e| a.free(e);
        for (self.tools.items) |*t| t.deinit(a);
        self.tools.deinit(a);
        self.logs.deinit(a);
        self.* = undefined;
    }

    pub fn isToolDisabled(self: *const ServerEntry, tool_name: []const u8) bool {
        for (self.disabled_tools.items) |d| {
            if (std.mem.eql(u8, d, tool_name)) return true;
        }
        if (!self.restrict_tools) return false;
        for (self.enabled_tools.items) |allowed| if (std.mem.eql(u8, allowed, tool_name)) return false;
        return true;
    }

    pub fn isAlwaysAllowed(self: *const ServerEntry, tool_name: []const u8) bool {
        for (self.always_allow.items) |al| {
            if (std.mem.eql(u8, al, "*") or std.mem.eql(u8, al, tool_name)) return true;
        }
        return false;
    }

    pub fn appendLog(self: *ServerEntry, a: Allocator, chunk: []const u8) void {
        self.logs.appendSlice(a, chunk) catch return;
        if (self.logs.items.len > LOG_TAIL_BYTES) {
            const drop = self.logs.items.len - LOG_TAIL_BYTES;
            std.mem.copyForwards(u8, self.logs.items, self.logs.items[drop..]);
            self.logs.shrinkRetainingCapacity(LOG_TAIL_BYTES);
        }
    }
};
