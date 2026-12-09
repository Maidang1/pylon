const std = @import("std");
const frames = @import("../protocol/frames.zig");
const shell = @import("../ptc/shell.zig");
const atomicCreateFile = @import("../session/store.zig").atomicCreateFile;
const atomicWriteFile = @import("../session/store.zig").atomicWriteFile;
const TaskGroup = @import("../util/tasks.zig").TaskGroup;
const client_mod = @import("client.zig");
const http_mod = @import("http.zig");
const stdio_mod = @import("stdio.zig");
const plugins = @import("../plugins/plugins.zig");

const Allocator = std.mem.Allocator;
const McpClient = client_mod.McpClient;
const ToolInfo = client_mod.ToolInfo;

pub const MAX_MCP_INDEX_BYTES = 6 * 1024;
pub const MAX_TOOL_SUMMARY_CHARS = 120;
pub const DEFAULT_TIMEOUT_MS: u64 = 120_000;
const LOG_TAIL_BYTES = 16 * 1024;

pub const ServerSource = enum {
    user,
    project,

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

pub const EnvLookupFn = *const fn (ctx: ?*const anyopaque, name: []const u8) ?[]const u8;

pub const EnvLookup = struct {
    ctx: ?*const anyopaque = null,
    get_fn: EnvLookupFn,

    pub fn get(self: EnvLookup, name: []const u8) ?[]const u8 {
        return self.get_fn(self.ctx, name);
    }
};

const KeyVal = struct {
    key: []u8,
    value: []u8,

    fn deinit(self: *KeyVal, a: Allocator) void {
        a.free(self.key);
        a.free(self.value);
    }
};

const ServerEntry = struct {
    reg: *McpRegistry,
    name: []u8,
    source: ServerSource,
    transport: TransportKind,
    enabled: bool = true,
    timeout_ms: u64 = DEFAULT_TIMEOUT_MS,
    always_allow: std.ArrayList([]u8) = .empty,
    disabled_tools: std.ArrayList([]u8) = .empty,

    // Raw values (for trust fingerprint & display)
    raw_command: ?[]u8 = null,
    raw_args: std.ArrayList([]u8) = .empty,
    raw_url: ?[]u8 = null,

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
    active_calls: usize = 0,
    generation: u64 = 1,

    fn deinit(self: *ServerEntry, a: Allocator) void {
        a.free(self.name);
        for (self.always_allow.items) |s| a.free(s);
        self.always_allow.deinit(a);
        for (self.disabled_tools.items) |s| a.free(s);
        self.disabled_tools.deinit(a);
        if (self.raw_command) |c| a.free(c);
        for (self.raw_args.items) |s| a.free(s);
        self.raw_args.deinit(a);
        if (self.raw_url) |u| a.free(u);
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

    fn isToolDisabled(self: *const ServerEntry, tool_name: []const u8) bool {
        for (self.disabled_tools.items) |d| {
            if (std.mem.eql(u8, d, tool_name)) return true;
        }
        return false;
    }

    fn isAlwaysAllowed(self: *const ServerEntry, tool_name: []const u8) bool {
        for (self.always_allow.items) |al| {
            if (std.mem.eql(u8, al, "*") or std.mem.eql(u8, al, tool_name)) return true;
        }
        return false;
    }

    fn appendLog(self: *ServerEntry, a: Allocator, chunk: []const u8) void {
        self.logs.appendSlice(a, chunk) catch return;
        if (self.logs.items.len > LOG_TAIL_BYTES) {
            const drop = self.logs.items.len - LOG_TAIL_BYTES;
            std.mem.copyForwards(u8, self.logs.items, self.logs.items[drop..]);
            self.logs.shrinkRetainingCapacity(LOG_TAIL_BYTES);
        }
    }
};

pub const Counts = struct {
    ready: usize,
    enabled: usize,
    failed: usize,
};

pub const ToolCallMeta = struct {
    server: []u8,
    tool: []u8,
    description: []u8,
    read_only: bool,
    always_allowed: bool,

    pub fn deinit(self: *ToolCallMeta, a: Allocator) void {
        a.free(self.server);
        a.free(self.tool);
        a.free(self.description);
        self.* = undefined;
    }
};

pub const MappedResult = union(enum) {
    ok: []u8,
    mcp_err: []u8,

    pub fn deinit(self: *MappedResult, a: Allocator) void {
        switch (self.*) {
            .ok, .mcp_err => |s| a.free(s),
        }
        self.* = undefined;
    }
};

pub const TrustDetails = struct {
    source: ServerSource,
    command: ?[]u8,
    args: [][]u8,
    url: ?[]u8,

    pub fn deinit(self: *TrustDetails, a: Allocator) void {
        if (self.command) |c| a.free(c);
        for (self.args) |arg| a.free(arg);
        a.free(self.args);
        if (self.url) |u| a.free(u);
        self.* = undefined;
    }
};

pub const BroadcastFn = *const fn (ctx: ?*const anyopaque, workspace_path: []const u8, msg_type: []const u8, payload_json: []const u8) void;

pub fn isValidServerName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    for (name) |c| {
        if (!((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_' or c == '-')) return false;
    }
    return true;
}

/// Expands `${VAR}` and `${VAR:-default}` using `lookup`.
/// Returns `error.MissingEnvVar` if a variable without a default is undefined.
pub fn expandEnvVars(a: Allocator, input: []const u8, lookup: EnvLookup, missing_out: *?[]u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    var i: usize = 0;
    while (i < input.len) {
        if (i + 1 < input.len and input[i] == '$' and input[i + 1] == '{') {
            if (std.mem.indexOfScalarPos(u8, input, i + 2, '}')) |close| {
                const expr = input[i + 2 .. close];
                if (std.mem.indexOf(u8, expr, ":-")) |sep| {
                    const var_name = expr[0..sep];
                    const default_val = expr[sep + 2 ..];
                    const val = lookup.get(var_name) orelse default_val;
                    try aw.writer.writeAll(val);
                } else {
                    const val = lookup.get(expr) orelse {
                        if (missing_out.* == null) missing_out.* = try a.dupe(u8, expr);
                        return error.MissingEnvVar;
                    };
                    try aw.writer.writeAll(val);
                }
                i = close + 1;
                continue;
            }
        }
        try aw.writer.writeByte(input[i]);
        i += 1;
    }
    return aw.toOwnedSlice();
}

const TrustEntry = struct {
    command: ?[]u8 = null,
    args: std.ArrayList([]u8) = .empty,
    url: ?[]u8 = null,

    fn deinit(self: *TrustEntry, a: Allocator) void {
        if (self.command) |c| a.free(c);
        for (self.args.items) |s| a.free(s);
        self.args.deinit(a);
        if (self.url) |u| a.free(u);
        self.* = undefined;
    }
};

fn freeTrustMap(a: Allocator, map: *std.StringHashMapUnmanaged(TrustEntry)) void {
    var it = map.iterator();
    while (it.next()) |kv| {
        a.free(kv.key_ptr.*);
        kv.value_ptr.deinit(a);
    }
    map.deinit(a);
}

fn loadTrustMap(a: Allocator, io: std.Io, config_path: []const u8) std.StringHashMapUnmanaged(TrustEntry) {
    var map: std.StringHashMapUnmanaged(TrustEntry) = .empty;
    const raw = std.Io.Dir.cwd().readFileAlloc(io, config_path, a, .limited(1024 * 1024)) catch return map;
    defer a.free(raw);
    var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return map;
    defer parsed.deinit();
    if (parsed.value != .object) return map;
    const trust_obj = frames.getObjectField(parsed.value.object, "mcp_trust") orelse return map;

    var it = trust_obj.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.* != .object) continue;
        const obj = kv.value_ptr.object;
        var te: TrustEntry = .{};
        errdefer te.deinit(a);
        if (frames.getStringField(obj, "command")) |cmd| {
            te.command = a.dupe(u8, cmd) catch continue;
        }
        if (obj.get("args")) |av| {
            if (av == .array) {
                for (av.array.items) |item| {
                    if (item == .string) te.args.append(a, a.dupe(u8, item.string) catch continue) catch continue;
                }
            }
        }
        if (frames.getStringField(obj, "url")) |u| {
            te.url = a.dupe(u8, u) catch continue;
        }
        const key = a.dupe(u8, kv.key_ptr.*) catch {
            te.deinit(a);
            continue;
        };
        map.put(a, key, te) catch {
            a.free(key);
            te.deinit(a);
        };
    }
    return map;
}

fn trustMatches(tr: TrustEntry, e: *const ServerEntry) bool {
    if (e.transport == .http) {
        if (tr.command != null) return false;
        const tr_url = tr.url orelse return false;
        const cur_url = e.raw_url orelse return false;
        return std.mem.eql(u8, tr_url, cur_url);
    }
    if (tr.url != null) return false;
    const c1 = tr.command orelse return false;
    const c2 = e.raw_command orelse return false;
    if (!std.mem.eql(u8, c1, c2)) return false;
    if (tr.args.items.len != e.raw_args.items.len) return false;
    for (tr.args.items, e.raw_args.items) |a1, a2| {
        if (!std.mem.eql(u8, a1, a2)) return false;
    }
    return true;
}

pub const McpRegistry = struct {
    allocator: Allocator,
    io: std.Io,
    tasks: *TaskGroup,
    workspace: []u8,
    home_dir: []u8,
    base_env: ?*const std.process.Environ.Map,
    env_lookup: EnvLookup,
    broadcast_ctx: ?*const anyopaque = null,
    broadcast_fn: ?BroadcastFn = null,

    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    servers: std.ArrayList(*ServerEntry) = .empty,
    retired_servers: std.ArrayList(*ServerEntry) = .empty,
    diagnostics: std.ArrayList([]u8) = .empty,
    dead_clients: std.ArrayList(*McpClient) = .empty,
    next_artifact_seq: std.atomic.Value(u64) = .init(1),
    shutting_down: bool = false,

    pub fn init(
        allocator: Allocator,
        io: std.Io,
        tasks: *TaskGroup,
        workspace: []const u8,
        home_dir: []const u8,
        base_env: ?*const std.process.Environ.Map,
        env_lookup: EnvLookup,
        broadcast_ctx: ?*const anyopaque,
        broadcast_fn: ?BroadcastFn,
    ) !*McpRegistry {
        const self = try allocator.create(McpRegistry);
        errdefer allocator.destroy(self);
        const ws = try allocator.dupe(u8, workspace);
        errdefer allocator.free(ws);
        const hm = try allocator.dupe(u8, home_dir);
        errdefer allocator.free(hm);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .tasks = tasks,
            .workspace = ws,
            .home_dir = hm,
            .base_env = base_env,
            .env_lookup = env_lookup,
            .broadcast_ctx = broadcast_ctx,
            .broadcast_fn = broadcast_fn,
        };
        try self.loadConfigs();
        return self;
    }

    pub fn deinit(self: *McpRegistry) void {
        self.shutdown();
        for (self.dead_clients.items) |c| c.closeAndDestroy();
        self.dead_clients.deinit(self.allocator);
        for (self.servers.items) |e| {
            e.deinit(self.allocator);
            self.allocator.destroy(e);
        }
        self.servers.deinit(self.allocator);
        for (self.retired_servers.items) |e| {
            e.deinit(self.allocator);
            self.allocator.destroy(e);
        }
        self.retired_servers.deinit(self.allocator);
        for (self.diagnostics.items) |d| self.allocator.free(d);
        self.diagnostics.deinit(self.allocator);
        self.allocator.free(self.workspace);
        self.allocator.free(self.home_dir);
        self.allocator.destroy(self);
    }

    pub fn shutdown(self: *McpRegistry) void {
        var to_close: std.ArrayList(*McpClient) = .empty;
        defer to_close.deinit(self.allocator);

        self.mutex.lockUncancelable(self.io);
        self.shutting_down = true;
        for (self.servers.items) |e| {
            e.generation += 1;
            if (e.client) |c| {
                c.pending.failAll("daemon shutting down");
                to_close.append(self.allocator, c) catch {};
                e.client = null;
            }
            while (e.active_calls > 0) {
                self.cond.waitUncancelable(self.io, &self.mutex);
            }
        }
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);

        for (to_close.items) |c| {
            c.closeAndDestroy();
        }
    }

    fn loadConfigs(self: *McpRegistry) !void {
        try self.collectConfiguredServers(&self.servers, &self.diagnostics);
    }

    fn collectConfiguredServers(
        self: *McpRegistry,
        servers_out: *std.ArrayList(*ServerEntry),
        diags_out: *std.ArrayList([]u8),
    ) !void {
        const a = self.allocator;
        const user_cfg = try std.fmt.allocPrint(a, "{s}/config.json", .{self.home_dir});
        defer a.free(user_cfg);
        const proj_cfg = try std.fmt.allocPrint(a, "{s}/.mcp.json", .{self.workspace});
        defer a.free(proj_cfg);

        var trust_map = loadTrustMap(a, self.io, user_cfg);
        defer freeTrustMap(a, &trust_map);

        var plug_disc = try plugins.discoverInstalled(a, self.io, self.workspace, self.home_dir);
        defer plug_disc.deinit(a);
        for (plug_disc.diagnostics.items) |d| {
            try diags_out.append(a, try a.dupe(u8, d));
        }

        try self.loadConfigFileInto(user_cfg, .user, null, &trust_map, servers_out, diags_out);
        for (plug_disc.plugins.items) |*p| {
            if (!p.enabled or p.scope != .user) continue;
            const mcp_file = try std.fs.path.join(a, &.{ p.root_dir, p.manifest.mcp_path });
            defer a.free(mcp_file);
            try self.loadConfigFileInto(mcp_file, .user, p.root_dir, &trust_map, servers_out, diags_out);
            if (p.manifest.has_inline_mcp) {
                try self.loadConfigFileInto(p.manifest.manifest_path, .user, p.root_dir, &trust_map, servers_out, diags_out);
            }
        }

        try self.loadConfigFileInto(proj_cfg, .project, null, &trust_map, servers_out, diags_out);
        for (plug_disc.plugins.items) |*p| {
            if (!p.enabled or p.scope != .project) continue;
            const mcp_file = try std.fs.path.join(a, &.{ p.root_dir, p.manifest.mcp_path });
            defer a.free(mcp_file);
            try self.loadConfigFileInto(mcp_file, .project, p.root_dir, &trust_map, servers_out, diags_out);
            if (p.manifest.has_inline_mcp) {
                try self.loadConfigFileInto(p.manifest.manifest_path, .project, p.root_dir, &trust_map, servers_out, diags_out);
            }
        }

        std.mem.sort(*ServerEntry, servers_out.items, {}, struct {
            fn lt(_: void, x: *ServerEntry, y: *ServerEntry) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.lt);
    }

    fn findServerInList(list: []const *ServerEntry, name: []const u8) ?*ServerEntry {
        for (list) |e| {
            if (std.mem.eql(u8, e.name, name)) return e;
        }
        return null;
    }

    fn findServerLocked(self: *McpRegistry, name: []const u8) ?*ServerEntry {
        return findServerInList(self.servers.items, name);
    }

    fn loadConfigFileInto(
        self: *McpRegistry,
        path: []const u8,
        source: ServerSource,
        plugin_root: ?[]const u8,
        trust_map: *const std.StringHashMapUnmanaged(TrustEntry),
        servers_out: *std.ArrayList(*ServerEntry),
        diags_out: *std.ArrayList([]u8),
    ) !void {
        const a = self.allocator;
        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => {
                const msg = try std.fmt.allocPrint(a, "Failed to read {s}: {s}", .{ path, @errorName(err) });
                try diags_out.append(a, msg);
                return;
            },
        };
        defer a.free(raw);

        var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch {
            const msg = try std.fmt.allocPrint(a, "Invalid JSON in {s}; MCP servers from this file were ignored.", .{path});
            try diags_out.append(a, msg);
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            const msg = try std.fmt.allocPrint(a, "Invalid {s} (expected JSON object); MCP servers ignored.", .{path});
            try diags_out.append(a, msg);
            return;
        }
        const servers_val = parsed.value.object.get("mcpServers") orelse return;
        if (servers_val != .object) {
            const msg = try std.fmt.allocPrint(a, "Invalid 'mcpServers' in {s} (expected object); ignored.", .{path});
            try diags_out.append(a, msg);
            return;
        }

        var it = servers_val.object.iterator();
        while (it.next()) |kv| {
            const name = kv.key_ptr.*;
            if (!isValidServerName(name)) {
                const msg = try std.fmt.allocPrint(a, "Invalid MCP server name '{s}' in {s} (must match [a-z0-9_-]{{1,32}}); skipped.", .{ name, path });
                try diags_out.append(a, msg);
                continue;
            }
            if (findServerInList(servers_out.items, name) != null) continue;
            if (kv.value_ptr.* != .object) {
                const msg = try std.fmt.allocPrint(a, "Invalid config for MCP server '{s}' in {s}; skipped.", .{ name, path });
                try diags_out.append(a, msg);
                continue;
            }
            const entry = try self.parseServerEntry(name, source, plugin_root, kv.value_ptr.object, trust_map);
            try servers_out.append(a, entry);
        }
    }

    fn expandWithPluginRoot(
        a: Allocator,
        raw: []const u8,
        plugin_root: ?[]const u8,
        lookup: EnvLookup,
        missing_out: *?[]u8,
    ) !struct { raw_expanded: []u8, env_expanded: ?[]u8 } {
        const base = if (plugin_root) |pr|
            try plugins.expandPluginRoot(a, raw, pr)
        else
            try a.dupe(u8, raw);
        errdefer a.free(base);
        const env_exp: ?[]u8 = expandEnvVars(a, base, lookup, missing_out) catch null;
        return .{ .raw_expanded = base, .env_expanded = env_exp };
    }

    fn parseServerEntry(
        self: *McpRegistry,
        name: []const u8,
        source: ServerSource,
        plugin_root: ?[]const u8,
        obj: std.json.ObjectMap,
        trust_map: *const std.StringHashMapUnmanaged(TrustEntry),
    ) !*ServerEntry {
        const a = self.allocator;
        const e = try a.create(ServerEntry);
        errdefer a.destroy(e);
        e.* = .{
            .reg = self,
            .name = try a.dupe(u8, name),
            .source = source,
            .transport = .stdio,
        };
        errdefer e.deinit(a);

        e.enabled = frames.getBoolField(obj, "enabled") orelse true;
        if (frames.getIntField(obj, "timeout_ms")) |tms| {
            e.timeout_ms = @intCast(std.math.clamp(tms, 1000, 1_800_000));
        }
        if (obj.get("always_allow")) |av| {
            if (av == .array) {
                for (av.array.items) |item| {
                    if (item == .string) try e.always_allow.append(a, try a.dupe(u8, item.string));
                }
            }
        }
        if (obj.get("disabled_tools")) |dv| {
            if (dv == .array) {
                for (dv.array.items) |item| {
                    if (item == .string) try e.disabled_tools.append(a, try a.dupe(u8, item.string));
                }
            }
        }

        const type_str = frames.getStringField(obj, "type") orelse "";
        const url_raw = frames.getStringField(obj, "url");
        const cmd_raw = frames.getStringField(obj, "command");
        const is_http = std.mem.eql(u8, type_str, "http") or std.mem.eql(u8, type_str, "streamable_http") or (url_raw != null and cmd_raw == null);
        e.transport = if (is_http) .http else .stdio;

        var missing_var: ?[]u8 = null;
        defer if (missing_var) |mv| a.free(mv);

        if (e.transport == .http) {
            const u = url_raw orelse {
                e.config_error = try a.dupe(u8, "HTTP server missing 'url'");
                e.status = if (e.enabled) .failed else .disabled;
                e.last_error = try a.dupe(u8, e.config_error.?);
                return e;
            };
            const u_exp = try expandWithPluginRoot(a, u, plugin_root, self.env_lookup, &missing_var);
            e.raw_url = u_exp.raw_expanded;
            e.url = u_exp.env_expanded;
            if (frames.getObjectField(obj, "headers")) |hobj| {
                var hit = hobj.iterator();
                while (hit.next()) |hkv| {
                    if (hkv.value_ptr.* != .string) continue;
                    const hv_exp = try expandWithPluginRoot(a, hkv.value_ptr.string, plugin_root, self.env_lookup, &missing_var);
                    a.free(hv_exp.raw_expanded);
                    if (hv_exp.env_expanded) |hv| {
                        const hk = a.dupe(u8, hkv.key_ptr.*) catch {
                            a.free(hv);
                            return error.OutOfMemory;
                        };
                        try e.headers.append(a, .{ .key = hk, .value = hv });
                    }
                }
            }
        } else {
            const cmd = cmd_raw orelse {
                e.config_error = try a.dupe(u8, "stdio server missing 'command'");
                e.status = if (e.enabled) .failed else .disabled;
                e.last_error = try a.dupe(u8, e.config_error.?);
                return e;
            };
            const c_exp = try expandWithPluginRoot(a, cmd, plugin_root, self.env_lookup, &missing_var);
            e.raw_command = c_exp.raw_expanded;
            e.command = c_exp.env_expanded;
            if (obj.get("args")) |av| {
                if (av == .array) {
                    for (av.array.items) |item| {
                        if (item != .string) continue;
                        const arg_exp = try expandWithPluginRoot(a, item.string, plugin_root, self.env_lookup, &missing_var);
                        try e.raw_args.append(a, arg_exp.raw_expanded);
                        if (arg_exp.env_expanded) |exp| {
                            try e.args.append(a, exp);
                        }
                    }
                }
            }
            if (frames.getObjectField(obj, "env")) |eobj| {
                var eit = eobj.iterator();
                while (eit.next()) |ekv| {
                    if (ekv.value_ptr.* != .string) continue;
                    const ev_exp = try expandWithPluginRoot(a, ekv.value_ptr.string, plugin_root, self.env_lookup, &missing_var);
                    a.free(ev_exp.raw_expanded);
                    if (ev_exp.env_expanded) |ev| {
                        const ek = a.dupe(u8, ekv.key_ptr.*) catch {
                            a.free(ev);
                            return error.OutOfMemory;
                        };
                        try e.env.append(a, .{ .key = ek, .value = ev });
                    }
                }
            }
        }

        if (missing_var) |mv| {
            e.config_error = try std.fmt.allocPrint(a, "missing environment variable: {s}", .{mv});
        }

        if (source == .project) {
            const key = try std.fmt.allocPrint(a, "{s}::{s}", .{ self.workspace, name });
            defer a.free(key);
            if (trust_map.get(key)) |tr| {
                e.trusted = trustMatches(tr, e);
            } else {
                e.trusted = false;
            }
            e.trust_pending = !e.trusted;
        } else {
            e.trusted = true;
            e.trust_pending = false;
        }

        if (!e.enabled) {
            e.status = .disabled;
        } else if (!e.trusted) {
            e.status = .untrusted;
        } else if (e.config_error) |ce| {
            e.status = .failed;
            e.last_error = try a.dupe(u8, ce);
        } else {
            e.status = .connecting;
        }
        return e;
    }

    pub fn copyDiagnostics(self: *McpRegistry, a: Allocator) !std.ArrayList([]u8) {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |d| a.free(d);
            out.deinit(a);
        }
        for (self.diagnostics.items) |d| try out.append(a, try a.dupe(u8, d));
        return out;
    }

    fn optStrEq(x: ?[]const u8, y: ?[]const u8) bool {
        if (x == null and y == null) return true;
        if (x == null or y == null) return false;
        return std.mem.eql(u8, x.?, y.?);
    }

    fn sliceStrEq(xs: []const []const u8, ys: []const []const u8) bool {
        if (xs.len != ys.len) return false;
        for (xs, ys) |x, y| {
            if (!std.mem.eql(u8, x, y)) return false;
        }
        return true;
    }

    fn keyValEq(xs: []const KeyVal, ys: []const KeyVal) bool {
        if (xs.len != ys.len) return false;
        for (xs, ys) |x, y| {
            if (!std.mem.eql(u8, x.key, y.key) or !std.mem.eql(u8, x.value, y.value)) return false;
        }
        return true;
    }

    fn sameServerConfig(x: *const ServerEntry, y: *const ServerEntry) bool {
        return std.mem.eql(u8, x.name, y.name) and
            x.source == y.source and
            x.enabled == y.enabled and
            x.transport == y.transport and
            x.trusted == y.trusted and
            x.timeout_ms == y.timeout_ms and
            optStrEq(x.command, y.command) and
            optStrEq(x.url, y.url) and
            sliceStrEq(x.args.items, y.args.items) and
            keyValEq(x.env.items, y.env.items) and
            keyValEq(x.headers.items, y.headers.items) and
            sliceStrEq(x.always_allow.items, y.always_allow.items) and
            sliceStrEq(x.disabled_tools.items, y.disabled_tools.items) and
            optStrEq(x.config_error, y.config_error);
    }

    pub fn reload(self: *McpRegistry) !void {
        const a = self.allocator;
        var parsed_servers: std.ArrayList(*ServerEntry) = .empty;
        errdefer {
            for (parsed_servers.items) |e| {
                e.deinit(a);
                a.destroy(e);
            }
            parsed_servers.deinit(a);
        }
        var parsed_diags: std.ArrayList([]u8) = .empty;
        errdefer {
            for (parsed_diags.items) |d| a.free(d);
            parsed_diags.deinit(a);
        }
        try self.collectConfiguredServers(&parsed_servers, &parsed_diags);

        var to_close: std.ArrayList(*McpClient) = .empty;
        defer to_close.deinit(a);
        var to_start: std.ArrayList(*ServerEntry) = .empty;
        defer to_start.deinit(a);
        var next_servers: std.ArrayList(*ServerEntry) = .empty;
        errdefer next_servers.deinit(a);

        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.shutting_down) {
                for (parsed_servers.items) |e| {
                    e.deinit(a);
                    a.destroy(e);
                }
                parsed_servers.deinit(a);
                for (parsed_diags.items) |d| a.free(d);
                parsed_diags.deinit(a);
                return;
            }

            for (self.diagnostics.items) |d| a.free(d);
            self.diagnostics.deinit(a);
            self.diagnostics = parsed_diags;
            parsed_diags = .empty;

            for (self.servers.items) |old| {
                var matched_idx: ?usize = null;
                for (parsed_servers.items, 0..) |cand, idx| {
                    if (sameServerConfig(old, cand)) {
                        matched_idx = idx;
                        break;
                    }
                }
                if (matched_idx) |idx| {
                    const dup = parsed_servers.orderedRemove(idx);
                    dup.deinit(a);
                    a.destroy(dup);
                    try next_servers.append(a, old);
                } else {
                    old.generation += 1;
                    old.enabled = false;
                    old.status = .disabled;
                    if (old.client) |c| {
                        c.pending.failAll("reloading");
                        try to_close.append(a, c);
                        old.client = null;
                    }
                    while (old.active_calls > 0) {
                        self.cond.waitUncancelable(self.io, &self.mutex);
                    }
                    try self.retired_servers.append(a, old);
                }
            }

            for (parsed_servers.items) |fresh| {
                try next_servers.append(a, fresh);
                if (fresh.enabled and fresh.trusted and fresh.config_error == null and fresh.status == .connecting) {
                    try to_start.append(a, fresh);
                }
            }
            parsed_servers.deinit(a);

            std.mem.sort(*ServerEntry, next_servers.items, {}, struct {
                fn lt(_: void, x: *ServerEntry, y: *ServerEntry) bool {
                    return std.mem.lessThan(u8, x.name, y.name);
                }
            }.lt);
            self.servers.deinit(a);
            self.servers = next_servers;
            next_servers = .empty;
            self.cond.broadcast(self.io);
        }

        for (to_close.items) |oc| oc.closeAndDestroy();
        self.broadcastState();
        for (to_start.items) |e| {
            self.tasks.spawn(connectEntryTask, .{ self, e }) catch {
                self.markFailed(e, "daemon is shutting down");
            };
        }
    }

    pub fn startAll(self: *McpRegistry) void {
        self.mutex.lockUncancelable(self.io);
        var to_start: std.ArrayList(*ServerEntry) = .empty;
        defer to_start.deinit(self.allocator);
        for (self.servers.items) |e| {
            if (e.enabled and e.trusted and e.config_error == null and e.status == .connecting) {
                to_start.append(self.allocator, e) catch {};
            }
        }
        self.mutex.unlock(self.io);

        for (to_start.items) |e| {
            self.tasks.spawn(connectEntryTask, .{ self, e }) catch {
                self.markFailed(e, "daemon is shutting down");
            };
        }
    }

    fn markFailed(self: *McpRegistry, e: *ServerEntry, msg: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        if (e.enabled) e.status = .failed;
        if (e.last_error) |old| self.allocator.free(old);
        e.last_error = self.allocator.dupe(u8, msg) catch null;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
        self.broadcastState();
    }

    fn connectEntryTask(self: *McpRegistry, e: *ServerEntry) void {
        _ = self.connectEntrySync(e);
    }

    fn connectEntrySync(self: *McpRegistry, e: *ServerEntry) bool {
        const a = self.allocator;
        var arena_impl = std.heap.ArenaAllocator.init(a);
        defer arena_impl.deinit();
        const arena = arena_impl.allocator();

        var gen: u64 = 0;
        var transport_kind: TransportKind = .stdio;
        var argv: []const []const u8 = &.{};
        var env_pairs: []const stdio_mod.EnvPair = &.{};
        var http_url: []const u8 = "";
        var http_headers: []const http_mod.Header = &.{};
        var old_client: ?*McpClient = null;

        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.shutting_down or !e.enabled or !e.trusted or e.config_error != null) return false;
            e.generation += 1;
            gen = e.generation;
            e.status = .connecting;
            if (e.last_error) |le| {
                a.free(le);
                e.last_error = null;
            }
            if (e.client) |c| {
                old_client = c;
                e.client = null;
                c.pending.failAll("reconnecting");
            }
            while (e.active_calls > 0) {
                self.cond.waitUncancelable(self.io, &self.mutex);
            }
            transport_kind = e.transport;
            if (transport_kind == .stdio) {
                const av = arena.alloc([]const u8, 1 + e.args.items.len) catch return false;
                av[0] = arena.dupe(u8, e.command.?) catch return false;
                for (e.args.items, 0..) |arg, idx| av[1 + idx] = arena.dupe(u8, arg) catch return false;
                argv = av;
                const ep = arena.alloc(stdio_mod.EnvPair, e.env.items.len) catch return false;
                for (e.env.items, 0..) |kv, idx| {
                    ep[idx] = .{
                        .key = arena.dupe(u8, kv.key) catch return false,
                        .value = arena.dupe(u8, kv.value) catch return false,
                    };
                }
                env_pairs = ep;
            } else {
                http_url = arena.dupe(u8, e.url.?) catch return false;
                const hh = arena.alloc(http_mod.Header, e.headers.items.len) catch return false;
                for (e.headers.items, 0..) |kv, idx| {
                    hh[idx] = .{
                        .name = arena.dupe(u8, kv.key) catch return false,
                        .value = arena.dupe(u8, kv.value) catch return false,
                    };
                }
                http_headers = hh;
            }
        }

        if (old_client) |oc| oc.closeAndDestroy();
        self.broadcastState();

        const cfg: client_mod.TransportConfig = switch (transport_kind) {
            .stdio => .{ .stdio = .{
                .argv = argv,
                .cwd = self.workspace,
                .base_env = self.base_env,
                .env = env_pairs,
            } },
            .http => .{ .http = .{
                .url = http_url,
                .headers = http_headers,
            } },
        };

        var conn = McpClient.connect(a, self.io, self.tasks, self.workspace, cfg, .{
            .ctx = e,
            .on_tools_changed = onToolsChangedCb,
            .on_log = onLogCb,
            .on_transport_exit = onTransportExitCb,
        }) catch |err| {
            const msg = std.fmt.allocPrint(a, "connect failed: {s}", .{@errorName(err)}) catch "connect failed";
            defer if (msg.ptr != "connect failed".ptr) a.free(msg);
            self.markFailed(e, msg);
            return false;
        };

        switch (conn) {
            .err => |msg| {
                defer conn.deinit(a);
                self.markFailed(e, msg);
                return false;
            },
            .ok => |*ok| {
                self.mutex.lockUncancelable(self.io);
                if (self.shutting_down or e.generation != gen or !e.enabled or !e.trusted) {
                    self.mutex.unlock(self.io);
                    for (ok.tools.items) |*t| t.deinit(a);
                    ok.tools.deinit(a);
                    ok.client.closeAndDestroy();
                    return false;
                }
                for (e.tools.items) |*t| t.deinit(a);
                e.tools.deinit(a);
                e.tools = ok.tools;
                e.client = ok.client;
                e.status = .ready;
                if (e.last_error) |le| {
                    a.free(le);
                    e.last_error = null;
                }
                self.cond.broadcast(self.io);
                self.mutex.unlock(self.io);
                self.broadcastState();
                return true;
            },
        }
    }

    fn onToolsChangedCb(ctx: ?*anyopaque) void {
        const e: *ServerEntry = @ptrCast(@alignCast(ctx.?));
        const reg = e.reg;
        reg.tasks.spawn(refreshToolsTask, .{ reg, e }) catch {};
    }

    fn refreshToolsTask(self: *McpRegistry, e: *ServerEntry) void {
        self.mutex.lockUncancelable(self.io);
        if (self.shutting_down or e.status != .ready or e.client == null) {
            self.mutex.unlock(self.io);
            return;
        }
        const client = e.client.?;
        const gen = e.generation;
        e.active_calls += 1;
        self.mutex.unlock(self.io);
        defer self.releaseCall(e);

        var fresh = client.listTools() catch return;
        self.mutex.lockUncancelable(self.io);
        if (self.shutting_down or e.generation != gen) {
            self.mutex.unlock(self.io);
            for (fresh.items) |*t| t.deinit(self.allocator);
            fresh.deinit(self.allocator);
            return;
        }
        for (e.tools.items) |*t| t.deinit(self.allocator);
        e.tools.deinit(self.allocator);
        e.tools = fresh;
        self.mutex.unlock(self.io);
        self.broadcastState();
    }

    fn onLogCb(ctx: ?*anyopaque, line: []const u8) void {
        const e: *ServerEntry = @ptrCast(@alignCast(ctx.?));
        const reg = e.reg;
        reg.mutex.lockUncancelable(reg.io);
        e.appendLog(reg.allocator, line);
        reg.mutex.unlock(reg.io);
    }

    fn onTransportExitCb(ctx: ?*anyopaque, exit_code: i64, stderr_tail: []const u8) void {
        const e: *ServerEntry = @ptrCast(@alignCast(ctx.?));
        const reg = e.reg;
        const a = reg.allocator;

        reg.mutex.lockUncancelable(reg.io);
        if (reg.shutting_down) {
            reg.mutex.unlock(reg.io);
            return;
        }
        const tr = std.mem.trim(u8, stderr_tail, " \r\n\t");
        if (stderr_tail.len > 0) e.appendLog(a, stderr_tail);
        if (e.client) |c| {
            reg.dead_clients.append(a, c) catch {};
            e.client = null;
        }
        e.status = .failed;
        if (e.last_error) |old| a.free(old);
        e.last_error = if (tr.len > 0)
            std.fmt.allocPrint(a, "exited (code {d}): {s}", .{ exit_code, tr }) catch null
        else
            std.fmt.allocPrint(a, "exited (code {d})", .{exit_code}) catch null;
        reg.cond.broadcast(reg.io);
        reg.mutex.unlock(reg.io);
        reg.broadcastState();
    }

    fn releaseCall(self: *McpRegistry, e: *ServerEntry) void {
        self.mutex.lockUncancelable(self.io);
        e.active_calls -= 1;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
    }

    // -------------------------------------------------------- control ops

    pub fn setEnabled(self: *McpRegistry, server_name: []const u8, enabled: bool) !ServerSource {
        var target: ?*ServerEntry = null;
        var old_client: ?*McpClient = null;
        var source: ServerSource = .user;

        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            target = self.findServerLocked(server_name) orelse return error.UnknownServer;
            const e = target.?;
            source = e.source;
            e.enabled = enabled;
            if (!enabled) {
                e.generation += 1;
                e.status = .disabled;
                if (e.client) |c| {
                    old_client = c;
                    e.client = null;
                    c.pending.failAll("server disabled");
                }
                while (e.active_calls > 0) {
                    self.cond.waitUncancelable(self.io, &self.mutex);
                }
            } else if (!e.trusted) {
                e.status = .untrusted;
            } else if (e.config_error) |ce| {
                e.status = .failed;
                if (e.last_error) |old| self.allocator.free(old);
                e.last_error = try self.allocator.dupe(u8, ce);
            } else {
                e.status = .connecting;
            }
            self.cond.broadcast(self.io);
        }

        if (old_client) |oc| oc.closeAndDestroy();
        self.broadcastState();
        if (enabled and target.?.trusted and target.?.config_error == null) {
            self.tasks.spawn(connectEntryTask, .{ self, target.? }) catch {
                self.markFailed(target.?, "daemon is shutting down");
            };
        }
        return source;
    }

    pub fn reconnect(self: *McpRegistry, server_name: []const u8) !void {
        self.mutex.lockUncancelable(self.io);
        const e = self.findServerLocked(server_name) orelse {
            self.mutex.unlock(self.io);
            return error.UnknownServer;
        };
        if (!e.enabled) {
            self.mutex.unlock(self.io);
            return error.ServerDisabled;
        }
        if (!e.trusted) {
            self.mutex.unlock(self.io);
            return error.ServerUntrusted;
        }
        if (e.config_error != null) {
            self.mutex.unlock(self.io);
            return error.ServerConfigError;
        }
        e.status = .connecting;
        self.mutex.unlock(self.io);
        self.broadcastState();
        self.tasks.spawn(connectEntryTask, .{ self, e }) catch {
            self.markFailed(e, "daemon is shutting down");
        };
    }

    pub fn resolveTrust(self: *McpRegistry, server_name: []const u8, allow: bool) !?TrustDetails {
        const a = self.allocator;
        var entry_ptr: ?*ServerEntry = null;
        var details: ?TrustDetails = null;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const e = self.findServerLocked(server_name) orelse return error.UnknownServer;
            entry_ptr = e;
            e.trust_pending = false;
            if (!allow) {
                e.trusted = false;
                e.status = if (e.enabled) .untrusted else .disabled;
            } else {
                e.trusted = true;
                const args_dup = try a.alloc([]u8, e.raw_args.items.len);
                var copied: usize = 0;
                errdefer {
                    for (args_dup[0..copied]) |s| a.free(s);
                    a.free(args_dup);
                }
                for (e.raw_args.items, 0..) |s, i| {
                    args_dup[i] = try a.dupe(u8, s);
                    copied = i + 1;
                }
                const cmd_dup = if (e.raw_command) |c| try a.dupe(u8, c) else null;
                errdefer if (cmd_dup) |c| a.free(c);
                const url_dup = if (e.raw_url) |u| try a.dupe(u8, u) else null;
                details = .{
                    .source = e.source,
                    .command = cmd_dup,
                    .args = args_dup,
                    .url = url_dup,
                };
                if (!e.enabled) {
                    e.status = .disabled;
                } else if (e.config_error) |ce| {
                    e.status = .failed;
                    if (e.last_error) |old| a.free(old);
                    e.last_error = try a.dupe(u8, ce);
                } else {
                    e.status = .connecting;
                }
            }
            self.cond.broadcast(self.io);
        }
        self.broadcastState();
        return details;
    }

    pub fn connectTrusted(self: *McpRegistry, server_name: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        const e = self.findServerLocked(server_name) orelse {
            self.mutex.unlock(self.io);
            return;
        };
        const should_connect = e.trusted and e.enabled and e.config_error == null;
        self.mutex.unlock(self.io);
        if (should_connect) {
            self.tasks.spawn(connectEntryTask, .{ self, e }) catch {
                self.markFailed(e, "daemon is shutting down");
            };
        }
    }

    // -------------------------------------------------------- tool execution

    /// Waits for `connecting`, reconnects once if `failed`, verifies tool is
    /// enabled & exists, and returns its metadata for the policy gate.
    pub fn prepareCall(
        self: *McpRegistry,
        server_name: []const u8,
        tool_name: []const u8,
        cancel_token: ?*shell.CancelToken,
    ) !ToolCallMeta {
        const a = self.allocator;
        var reconnected = false;
        while (true) {
            var need_reconnect: ?*ServerEntry = null;
            {
                self.mutex.lockUncancelable(self.io);
                const e = self.findServerLocked(server_name) orelse {
                    self.mutex.unlock(self.io);
                    return error.UnknownServer;
                };
                switch (e.status) {
                    .disabled => {
                        self.mutex.unlock(self.io);
                        return error.ServerDisabled;
                    },
                    .untrusted => {
                        self.mutex.unlock(self.io);
                        return error.ServerUntrusted;
                    },
                    .connecting => {
                        self.mutex.unlock(self.io);
                        if (cancel_token) |tok| {
                            if (tok.isCancelled()) return error.Interrupted;
                        }
                        self.io.sleep(.fromMilliseconds(25), .awake) catch {};
                        continue;
                    },
                    .failed => {
                        if (!reconnected and e.config_error == null and e.enabled and e.trusted) {
                            need_reconnect = e;
                        } else {
                            self.mutex.unlock(self.io);
                            return error.ServerFailed;
                        }
                    },
                    .ready => {
                        if (e.isToolDisabled(tool_name)) {
                            self.mutex.unlock(self.io);
                            return error.ToolDisabled;
                        }
                        const t = for (e.tools.items) |*ti| {
                            if (std.mem.eql(u8, ti.name, tool_name)) break ti;
                        } else {
                            self.mutex.unlock(self.io);
                            return error.UnknownTool;
                        };
                        const s_dup = try a.dupe(u8, e.name);
                        errdefer a.free(s_dup);
                        const t_dup = try a.dupe(u8, t.name);
                        errdefer a.free(t_dup);
                        const d_dup = try a.dupe(u8, t.description);
                        const meta: ToolCallMeta = .{
                            .server = s_dup,
                            .tool = t_dup,
                            .description = d_dup,
                            .read_only = t.read_only,
                            .always_allowed = e.isAlwaysAllowed(tool_name),
                        };
                        self.mutex.unlock(self.io);
                        return meta;
                    },
                }
                self.mutex.unlock(self.io);
            }
            if (need_reconnect) |e| {
                reconnected = true;
                if (!self.connectEntrySync(e)) return error.ServerFailed;
            }
        }
    }

    pub fn lastErrorDup(self: *McpRegistry, server_name: []const u8) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const e = self.findServerLocked(server_name) orelse return self.allocator.dupe(u8, "unknown server");
        return self.allocator.dupe(u8, e.last_error orelse "unknown error");
    }

    pub fn callTool(
        self: *McpRegistry,
        server_name: []const u8,
        tool_name: []const u8,
        args_json: []const u8,
        artifact_dir: []const u8,
        cancel_token: ?*shell.CancelToken,
    ) !MappedResult {
        const a = self.allocator;
        var attempt: usize = 0;
        while (attempt < 2) : (attempt += 1) {
            var entry_ptr: *ServerEntry = undefined;
            var client: *McpClient = undefined;
            var timeout_ms: u64 = DEFAULT_TIMEOUT_MS;
            var transport: TransportKind = .stdio;

            {
                self.mutex.lockUncancelable(self.io);
                const e = self.findServerLocked(server_name) orelse {
                    self.mutex.unlock(self.io);
                    return .{ .mcp_err = try std.fmt.allocPrint(a, "Unknown MCP server '{s}'", .{server_name}) };
                };
                if (e.status != .ready or e.client == null) {
                    const err_str = e.last_error orelse e.status.toString();
                    const msg = try std.fmt.allocPrint(a, "MCP server '{s}' is not ready ({s})", .{ server_name, err_str });
                    self.mutex.unlock(self.io);
                    return .{ .mcp_err = msg };
                }
                if (e.isToolDisabled(tool_name)) {
                    self.mutex.unlock(self.io);
                    return .{ .mcp_err = try std.fmt.allocPrint(a, "MCP tool '{s}.{s}' is disabled", .{ server_name, tool_name }) };
                }
                entry_ptr = e;
                client = e.client.?;
                timeout_ms = e.timeout_ms;
                transport = e.transport;
                e.active_calls += 1;
                self.mutex.unlock(self.io);
            }

            var call_res = blk: {
                defer self.releaseCall(entry_ptr);
                break :blk client.callTool(tool_name, args_json, timeout_ms, cancel_token) catch |err| {
                    if (err == error.InvalidSession and transport == .http and attempt == 0) {
                        if (self.connectEntrySync(entry_ptr)) continue;
                        const err_s = try self.lastErrorDup(server_name);
                        defer a.free(err_s);
                        return .{ .mcp_err = try std.fmt.allocPrint(a, "MCP server '{s}' session expired and reconnect failed: {s}", .{ server_name, err_s }) };
                    }
                    return .{ .mcp_err = try std.fmt.allocPrint(a, "MCP server '{s}' call failed: {s}", .{ server_name, @errorName(err) }) };
                };
            };
            defer call_res.deinit(a);

            switch (call_res) {
                .err => |msg| {
                    if (std.mem.startsWith(u8, msg, "server exited")) {
                        return .{ .mcp_err = try std.fmt.allocPrint(a, "MCP server '{s}' {s}", .{ server_name, msg }) };
                    }
                    return .{ .mcp_err = try a.dupe(u8, msg) };
                },
                .ok => |raw_json| {
                    const seq = self.next_artifact_seq.fetchAdd(1, .monotonic);
                    return mapCallResult(a, self.io, artifact_dir, seq, raw_json);
                },
            }
        }
        return .{ .mcp_err = try a.dupe(u8, "MCP call failed after reconnect") };
    }

    // ------------------------------------------------------------ queries / JSON

    pub fn counts(self: *McpRegistry) Counts {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var c: Counts = .{ .ready = 0, .enabled = 0, .failed = 0 };
        for (self.servers.items) |e| {
            if (e.enabled) c.enabled += 1;
            if (e.status == .ready) c.ready += 1;
            if (e.status == .failed) c.failed += 1;
        }
        return c;
    }

    pub fn forEachPendingTrust(self: *McpRegistry, ctx: anytype, comptime cb: fn (@TypeOf(ctx), []const u8) void) void {
        const a = self.allocator;
        var payloads: std.ArrayList([]u8) = .empty;
        defer {
            for (payloads.items) |p| a.free(p);
            payloads.deinit(a);
        }
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            for (self.servers.items) |e| {
                if (!e.enabled or !e.trust_pending) continue;
                if (formatTrustRequestJson(a, e)) |p| {
                    payloads.append(a, p) catch a.free(p);
                } else |_| {}
            }
        }
        for (payloads.items) |p| cb(ctx, p);
    }

    pub fn formatPromptIndex(self: *McpRegistry, a: Allocator) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var shown_any = false;
        for (self.servers.items) |e| {
            if (e.status == .ready or e.status == .connecting or e.status == .failed) {
                shown_any = true;
                break;
            }
        }
        if (!shown_any) return a.dupe(u8, "");

        const header =
            \\## MCP servers
            \\Call MCP tools from Python through `mcp` (async). Note: MCP servers run outside the OS sandbox. `mcp.describe(server, tool)` returns a tool's input schema; read it before the first call.
            \\
        ;

        var full: std.Io.Writer.Allocating = .init(a);
        errdefer full.deinit();
        try full.writer.writeAll(header);
        for (self.servers.items) |e| {
            switch (e.status) {
                .disabled, .untrusted => continue,
                .connecting => try full.writer.print("- {s}: connecting…\n", .{e.name}),
                .failed => try full.writer.print("- {s}: failed — {s}\n", .{ e.name, e.last_error orelse "unknown error" }),
                .ready => {
                    var visible_tools: std.ArrayList(*const ToolInfo) = .empty;
                    defer visible_tools.deinit(a);
                    for (e.tools.items) |*t| {
                        if (!e.isToolDisabled(t.name)) try visible_tools.append(a, t);
                    }
                    try full.writer.print("- {s} ({d} tools)", .{ e.name, visible_tools.items.len });
                    if (visible_tools.items.len > 0) {
                        try full.writer.writeAll(": ");
                        for (visible_tools.items, 0..) |t, idx| {
                            if (idx > 0) try full.writer.writeAll("; ");
                            const summary = try firstSentenceAlloc(a, t.description, MAX_TOOL_SUMMARY_CHARS);
                            defer a.free(summary);
                            if (summary.len > 0) {
                                try full.writer.print("{s}: {s}", .{ t.name, summary });
                            } else {
                                try full.writer.writeAll(t.name);
                            }
                        }
                    }
                    try full.writer.writeByte('\n');
                },
            }
        }
        if (full.written().len <= MAX_MCP_INDEX_BYTES) {
            return full.toOwnedSlice();
        }
        full.deinit();

        // Degrade to tool counts only when over 6KB
        var compact: std.Io.Writer.Allocating = .init(a);
        errdefer compact.deinit();
        try compact.writer.writeAll(header);
        for (self.servers.items) |e| {
            switch (e.status) {
                .disabled, .untrusted => continue,
                .connecting => try compact.writer.print("- {s}: connecting…\n", .{e.name}),
                .failed => try compact.writer.print("- {s}: failed — {s}\n", .{ e.name, e.last_error orelse "unknown error" }),
                .ready => {
                    var count: usize = 0;
                    for (e.tools.items) |t| {
                        if (!e.isToolDisabled(t.name)) count += 1;
                    }
                    try compact.writer.print("- {s} ({d} tools)\n", .{ e.name, count });
                },
            }
        }
        try compact.writer.writeAll("Tool details omitted: call `mcp.search(query)` to find tools\n");
        return compact.toOwnedSlice();
    }

    pub fn serversJson(self: *McpRegistry, a: Allocator) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try aw.writer.writeByte('[');
        var first = true;
        for (self.servers.items) |e| {
            if (e.status == .disabled or e.status == .untrusted) continue;
            if (!first) try aw.writer.writeByte(',');
            first = false;
            var count: usize = 0;
            for (e.tools.items) |t| {
                if (!e.isToolDisabled(t.name)) count += 1;
            }
            var o = try frames.JsonObject.init(a);
            defer o.deinit();
            try o.str("name", e.name);
            try o.str("status", e.status.toString());
            try o.int("tools", @intCast(count));
            try o.optStr("error", e.last_error);
            const obj = try o.finish();
            defer a.free(obj);
            try aw.writer.writeAll(obj);
        }
        try aw.writer.writeByte(']');
        return aw.toOwnedSlice();
    }

    pub fn toolsJson(self: *McpRegistry, a: Allocator, server_name: []const u8) ![]u8 {
        var reconnected = false;
        const e = while (true) {
            var need_reconnect: ?*ServerEntry = null;
            {
                self.mutex.lockUncancelable(self.io);
                const srv = self.findServerLocked(server_name) orelse {
                    self.mutex.unlock(self.io);
                    return error.UnknownServer;
                };
                switch (srv.status) {
                    .ready => break srv,
                    .connecting => {
                        self.mutex.unlock(self.io);
                        self.io.sleep(.fromMilliseconds(25), .awake) catch {};
                        continue;
                    },
                    .failed => {
                        if (!reconnected and srv.tools.items.len > 0 and srv.config_error == null and srv.enabled and srv.trusted) {
                            need_reconnect = srv;
                        } else {
                            self.mutex.unlock(self.io);
                            return error.ServerNotReady;
                        }
                    },
                    else => {
                        self.mutex.unlock(self.io);
                        return error.ServerNotReady;
                    },
                }
                self.mutex.unlock(self.io);
            }
            if (need_reconnect) |srv| {
                reconnected = true;
                if (!self.connectEntrySync(srv)) return error.ServerNotReady;
            }
        };
        defer self.mutex.unlock(self.io);

        // Detect Python attribute name collisions (`-` and `.` mapped to `_`).
        var py_counts = std.StringHashMapUnmanaged(usize).empty;
        defer {
            var it = py_counts.keyIterator();
            while (it.next()) |k| a.free(k.*);
            py_counts.deinit(a);
        }
        for (e.tools.items) |t| {
            if (e.isToolDisabled(t.name)) continue;
            const py = try toPyAttrAlloc(a, t.name);
            const gop = try py_counts.getOrPut(a, py);
            if (gop.found_existing) {
                a.free(py);
                gop.value_ptr.* += 1;
            } else {
                gop.value_ptr.* = 1;
            }
        }

        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try aw.writer.writeByte('[');
        var first = true;
        for (e.tools.items) |t| {
            if (e.isToolDisabled(t.name)) continue;
            if (!first) try aw.writer.writeByte(',');
            first = false;
            const py = try toPyAttrAlloc(a, t.name);
            defer a.free(py);
            const conflict = (py_counts.get(py) orelse 0) > 1;
            var o = try frames.JsonObject.init(a);
            defer o.deinit();
            try o.str("name", t.name);
            try o.str("description", t.description);
            try o.boolean("read_only", t.read_only);
            if (conflict) try o.boolean("attr_conflict", true);
            const obj = try o.finish();
            defer a.free(obj);
            try aw.writer.writeAll(obj);
        }
        try aw.writer.writeByte(']');
        return aw.toOwnedSlice();
    }

    pub fn describeJson(self: *McpRegistry, a: Allocator, server_name: []const u8, tool_name: []const u8) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const e = self.findServerLocked(server_name) orelse return error.UnknownServer;
        if (e.status != .ready) return error.ServerNotReady;
        if (e.isToolDisabled(tool_name)) return error.ToolDisabled;
        const t = for (e.tools.items) |*ti| {
            if (std.mem.eql(u8, ti.name, tool_name)) break ti;
        } else return error.UnknownTool;

        var o = try frames.JsonObject.init(a);
        defer o.deinit();
        try o.str("name", t.name);
        try o.str("description", t.description);
        try o.boolean("read_only", t.read_only);
        try o.raw("input_schema", t.input_schema_json);
        if (t.output_schema_json) |os| try o.raw("output_schema", os);
        return o.finish();
    }

    pub fn searchJson(self: *McpRegistry, a: Allocator, query: []const u8) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try aw.writer.writeByte('[');
        var first = true;
        for (self.servers.items) |e| {
            if (e.status != .ready) continue;
            for (e.tools.items) |t| {
                if (e.isToolDisabled(t.name)) continue;
                if (query.len > 0 and !containsIgnoreCase(t.name, query) and !containsIgnoreCase(t.description, query) and !containsIgnoreCase(e.name, query)) {
                    continue;
                }
                if (!first) try aw.writer.writeByte(',');
                first = false;
                var o = try frames.JsonObject.init(a);
                defer o.deinit();
                try o.str("server", e.name);
                try o.str("name", t.name);
                try o.str("description", t.description);
                try o.boolean("read_only", t.read_only);
                const obj = try o.finish();
                defer a.free(obj);
                try aw.writer.writeAll(obj);
            }
        }
        try aw.writer.writeByte(']');
        return aw.toOwnedSlice();
    }

    pub fn stateJson(self: *McpRegistry, a: Allocator) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var ready_n: usize = 0;
        var enabled_n: usize = 0;
        var failed_n: usize = 0;
        for (self.servers.items) |e| {
            if (e.enabled) enabled_n += 1;
            if (e.status == .ready) ready_n += 1;
            if (e.status == .failed) failed_n += 1;
        }

        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        const w = &aw.writer;
        try w.print("{{\"ready\":{d},\"enabled\":{d},\"failed\":{d},\"diagnostics\":[", .{ ready_n, enabled_n, failed_n });
        for (self.diagnostics.items, 0..) |d, i| {
            if (i > 0) try w.writeByte(',');
            try frames.writeJsonString(w, d);
        }
        try w.writeAll("],\"servers\":[");
        for (self.servers.items, 0..) |e, i| {
            if (i > 0) try w.writeByte(',');
            var o = try frames.JsonObject.init(a);
            defer o.deinit();
            try o.str("name", e.name);
            try o.str("source", e.source.toString());
            try o.str("transport", e.transport.toString());
            try o.str("status", e.status.toString());
            try o.boolean("enabled", e.enabled);
            try o.boolean("trusted", e.trusted);
            try o.boolean("trust_pending", e.trust_pending);
            try o.optStr("error", e.last_error);
            const cmd_disp = if (e.raw_command) |c| try formatCmdLine(a, c, e.raw_args.items) else null;
            defer if (cmd_disp) |cd| a.free(cd);
            try o.optStr("command", cmd_disp);
            try o.optStr("url", e.raw_url);

            const stderr_tail = if (e.client) |c| (c.stderrTailDup() catch try a.dupe(u8, "")) else try a.dupe(u8, "");
            defer a.free(stderr_tail);
            try o.str("stderr", stderr_tail);
            try o.str("logs", e.logs.items);

            var tools_w: std.Io.Writer.Allocating = .init(a);
            defer tools_w.deinit();
            try tools_w.writer.writeByte('[');
            var t_first = true;
            var visible_count: usize = 0;
            for (e.tools.items) |t| {
                const disabled = e.isToolDisabled(t.name);
                if (!disabled) visible_count += 1;
                if (!t_first) try tools_w.writer.writeByte(',');
                t_first = false;
                var to = try frames.JsonObject.init(a);
                defer to.deinit();
                try to.str("name", t.name);
                try to.str("description", t.description);
                try to.boolean("read_only", t.read_only);
                try to.boolean("disabled", disabled);
                const tobj = try to.finish();
                defer a.free(tobj);
                try tools_w.writer.writeAll(tobj);
            }
            try tools_w.writer.writeByte(']');
            try o.int("tools_count", @intCast(visible_count));
            try o.raw("tools", tools_w.written());

            const sobj = try o.finish();
            defer a.free(sobj);
            try w.writeAll(sobj);
        }
        try w.writeAll("]}");
        return aw.toOwnedSlice();
    }

    fn broadcastState(self: *McpRegistry) void {
        const bfn = self.broadcast_fn orelse return;
        const json = self.stateJson(self.allocator) catch return;
        defer self.allocator.free(json);
        bfn(self.broadcast_ctx, self.workspace, "mcp.state", json);
    }
};

fn formatCmdLine(a: Allocator, cmd: []const u8, args: []const []u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    try aw.writer.writeAll(cmd);
    for (args) |arg| {
        try aw.writer.writeByte(' ');
        try aw.writer.writeAll(arg);
    }
    return aw.toOwnedSlice();
}

fn formatTrustRequestJson(a: Allocator, e: *const ServerEntry) ![]u8 {
    var o = try frames.JsonObject.init(a);
    defer o.deinit();
    try o.str("server", e.name);
    try o.str("transport", e.transport.toString());
    if (e.raw_command) |c| {
        const cmd_line = try formatCmdLine(a, c, e.raw_args.items);
        defer a.free(cmd_line);
        try o.str("command", cmd_line);
    }
    if (e.raw_url) |u| try o.str("url", u);
    return o.finish();
}

fn toPyAttrAlloc(a: Allocator, name: []const u8) ![]u8 {
    const out = try a.dupe(u8, name);
    for (out) |*c| {
        if (c.* == '-' or c.* == '.') c.* = '_';
    }
    return out;
}

fn firstSentenceAlloc(a: Allocator, text: []const u8, max_chars: usize) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    var count: usize = 0;
    var i: usize = 0;
    var prev_space = true;
    while (i < text.len) {
        const c = text[i];
        if (c == '\r' or c == '\n' or c == '\t' or c == ' ') {
            if (!prev_space) {
                if (count >= max_chars) {
                    try aw.writer.writeAll("…");
                    break;
                }
                try aw.writer.writeByte(' ');
                count += 1;
                prev_space = true;
            }
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
        const next_i = @min(i + n, text.len);
        if (count >= max_chars) {
            try aw.writer.writeAll("…");
            break;
        }
        try aw.writer.writeAll(text[i..next_i]);
        count += 1;
        prev_space = false;
        if (c == '.' and (next_i == text.len or std.ascii.isWhitespace(text[next_i]))) break;
        i = next_i;
    }
    const s = std.mem.trim(u8, aw.written(), " ");
    return a.dupe(u8, s);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

// ------------------------------------------------------------ result mapping

fn extFromMime(mime: []const u8) []const u8 {
    if (std.mem.eql(u8, mime, "image/png")) return "png";
    if (std.mem.eql(u8, mime, "image/jpeg")) return "jpg";
    if (std.mem.eql(u8, mime, "image/webp")) return "webp";
    if (std.mem.eql(u8, mime, "image/gif")) return "gif";
    if (std.mem.eql(u8, mime, "image/svg+xml")) return "svg";
    if (std.mem.eql(u8, mime, "audio/wav")) return "wav";
    if (std.mem.eql(u8, mime, "audio/mpeg")) return "mp3";
    if (std.mem.eql(u8, mime, "audio/ogg")) return "ogg";
    if (std.mem.eql(u8, mime, "application/pdf")) return "pdf";
    return "bin";
}

fn saveBase64Artifact(
    a: Allocator,
    io: std.Io,
    artifact_dir: []const u8,
    seq: u64,
    mime: []const u8,
    b64: []const u8,
) ![]u8 {
    const decoder = std.base64.standard.Decoder;
    const max_len = decoder.calcSizeForSlice(b64) catch return error.InvalidBase64;
    const raw = try a.alloc(u8, max_len);
    defer a.free(raw);
    try decoder.decode(raw, b64);

    const ext = extFromMime(mime);
    const first_path = try std.fmt.allocPrint(a, "{s}/mcp/{d}.{s}", .{ artifact_dir, seq, ext });
    if (atomicCreateFile(a, io, first_path, raw, .fromMode(0o600))) |_| {
        return first_path;
    } else |err| if (err != error.PathAlreadyExists) {
        a.free(first_path);
        return err;
    }
    a.free(first_path);

    const now_ms = std.Io.Clock.real.now(io).toMilliseconds();
    var attempt: u64 = 0;
    while (attempt < 64) : (attempt += 1) {
        const path = try std.fmt.allocPrint(a, "{s}/mcp/{d}-{d}-{d}.{s}", .{ artifact_dir, seq, now_ms, attempt, ext });
        if (atomicCreateFile(a, io, path, raw, .fromMode(0o600))) |_| {
            return path;
        } else |err| {
            a.free(path);
            if (err != error.PathAlreadyExists) return err;
        }
    }
    return error.PathAlreadyExists;
}

/// Maps an MCP `CallToolResult` JSON string into a Python value JSON string per §4.5.
pub fn mapCallResult(
    a: Allocator,
    io: std.Io,
    artifact_dir: []const u8,
    seq: u64,
    raw_json: []const u8,
) !MappedResult {
    if (raw_json.len > client_mod.MAX_RESULT_BYTES) {
        return .{ .mcp_err = try std.fmt.allocPrint(a, "MCP tool result exceeds 8MB limit ({d} bytes)", .{raw_json.len}) };
    }
    var parsed = std.json.parseFromSlice(std.json.Value, a, raw_json, .{}) catch {
        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try frames.writeJsonString(&aw.writer, raw_json);
        return .{ .ok = try aw.toOwnedSlice() };
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        return .{ .ok = try frames.stringifyValue(a, parsed.value) };
    }
    const obj = parsed.value.object;

    if (frames.getBoolField(obj, "isError") orelse false) {
        var msg_w: std.Io.Writer.Allocating = .init(a);
        defer msg_w.deinit();
        if (obj.get("content")) |cv| {
            if (cv == .array) {
                for (cv.array.items) |item| {
                    if (item != .object) continue;
                    if (frames.getStringField(item.object, "text")) |t| {
                        if (msg_w.written().len > 0) try msg_w.writer.writeByte('\n');
                        try msg_w.writer.writeAll(t);
                    }
                }
            }
        }
        if (msg_w.written().len == 0) try msg_w.writer.writeAll(raw_json);
        return .{ .mcp_err = try a.dupe(u8, msg_w.written()) };
    }

    if (obj.get("structuredContent")) |sc| {
        if (sc != .null) {
            return .{ .ok = try frames.stringifyValue(a, sc) };
        }
    }

    const content_val = obj.get("content") orelse return .{ .ok = try a.dupe(u8, "[]") };
    if (content_val != .array) return .{ .ok = try frames.stringifyValue(a, content_val) };
    const items = content_val.array.items;

    if (items.len == 1 and items[0] == .object) {
        const b = items[0].object;
        if (std.mem.eql(u8, frames.getStringField(b, "type") orelse "", "text")) {
            const text = frames.getStringField(b, "text") orelse "";
            var aw: std.Io.Writer.Allocating = .init(a);
            errdefer aw.deinit();
            try frames.writeJsonString(&aw.writer, text);
            return .{ .ok = try aw.toOwnedSlice() };
        }
    }

    var arr_w: std.Io.Writer.Allocating = .init(a);
    errdefer arr_w.deinit();
    try arr_w.writer.writeByte('[');
    var blob_idx: u64 = 0;
    for (items, 0..) |item, i| {
        if (i > 0) try arr_w.writer.writeByte(',');
        if (item != .object) {
            const s = try frames.stringifyValue(a, item);
            defer a.free(s);
            try arr_w.writer.writeAll(s);
            continue;
        }
        const b = item.object;
        const btype = frames.getStringField(b, "type") orelse "";
        if (std.mem.eql(u8, btype, "image") or std.mem.eql(u8, btype, "audio")) {
            const data = frames.getStringField(b, "data") orelse "";
            const mime = frames.getStringField(b, "mimeType") orelse "application/octet-stream";
            const file_path = try saveBase64Artifact(a, io, artifact_dir, seq * 100 + blob_idx, mime, data);
            defer a.free(file_path);
            blob_idx += 1;
            var o = try frames.JsonObject.init(a);
            defer o.deinit();
            try o.str("type", btype);
            try o.str("path", file_path);
            try o.str("mime_type", mime);
            const obj_s = try o.finish();
            defer a.free(obj_s);
            try arr_w.writer.writeAll(obj_s);
        } else if (std.mem.eql(u8, btype, "resource")) {
            if (frames.getObjectField(b, "resource")) |robj| {
                if (frames.getStringField(robj, "blob")) |blob| {
                    const mime = frames.getStringField(robj, "mimeType") orelse "application/octet-stream";
                    const file_path = try saveBase64Artifact(a, io, artifact_dir, seq * 100 + blob_idx, mime, blob);
                    defer a.free(file_path);
                    blob_idx += 1;
                    var o = try frames.JsonObject.init(a);
                    defer o.deinit();
                    try o.str("type", "resource");
                    try o.str("path", file_path);
                    try o.str("mime_type", mime);
                    if (frames.getStringField(robj, "uri")) |uri| try o.str("uri", uri);
                    const obj_s = try o.finish();
                    defer a.free(obj_s);
                    try arr_w.writer.writeAll(obj_s);
                    continue;
                }
            }
            const s = try frames.stringifyValue(a, item);
            defer a.free(s);
            try arr_w.writer.writeAll(s);
        } else {
            const s = try frames.stringifyValue(a, item);
            defer a.free(s);
            try arr_w.writer.writeAll(s);
        }
    }
    try arr_w.writer.writeByte(']');
    return .{ .ok = try arr_w.toOwnedSlice() };
}

// --------------------------------------------------------------------- tests

test "expandEnvVars expands ${VAR} and ${VAR:-default} and reports missing variables" {
    const a = std.testing.allocator;
    const Mock = struct {
        fn get(_: ?*const anyopaque, name: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, name, "TOKEN")) return "secret-123";
            return null;
        }
    };
    const lookup: EnvLookup = .{ .get_fn = Mock.get };

    var missing: ?[]u8 = null;
    defer if (missing) |m| a.free(m);

    const s1 = try expandEnvVars(a, "Bearer ${TOKEN}", lookup, &missing);
    defer a.free(s1);
    try std.testing.expectEqualStrings("Bearer secret-123", s1);
    try std.testing.expect(missing == null);

    const s2 = try expandEnvVars(a, "${LOG_LEVEL:-warn}", lookup, &missing);
    defer a.free(s2);
    try std.testing.expectEqualStrings("warn", s2);

    try std.testing.expectError(error.MissingEnvVar, expandEnvVars(a, "${MISSING_API_KEY}", lookup, &missing));
    try std.testing.expectEqualStrings("MISSING_API_KEY", missing.?);
}

test "McpRegistry merges user > project config and invalidates trust when command changes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);

    const home = try std.fmt.allocPrint(a, "{s}/home", .{base});
    defer a.free(home);
    const ws = try std.fmt.allocPrint(a, "{s}/ws", .{base});
    defer a.free(ws);
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "ws");

    const user_cfg = try std.fmt.allocPrint(a, "{s}/config.json", .{home});
    defer a.free(user_cfg);
    const proj_cfg = try std.fmt.allocPrint(a, "{s}/.mcp.json", .{ws});
    defer a.free(proj_cfg);

    const trust_json = try std.fmt.allocPrint(a,
        \\{{
        \\  "mcpServers": {{
        \\    "shared": {{ "command": "echo", "args": ["user"] }},
        \\    "missing-env": {{ "command": "node", "env": {{ "KEY": "${{NO_SUCH_VAR}}" }} }}
        \\  }},
        \\  "mcp_trust": {{
        \\    "{s}::proj_changed": {{ "command": "node", "args": ["old.js"] }},
        \\    "{s}::proj_ok": {{ "command": "node", "args": ["ok.js"] }}
        \\  }}
        \\}}
    , .{ ws, ws });
    defer a.free(trust_json);
    try atomicWriteFile(a, io, user_cfg, trust_json, .fromMode(0o600));

    try atomicWriteFile(a, io, proj_cfg,
        \\{
        \\  "mcpServers": {
        \\    "shared": { "command": "echo", "args": ["project"] },
        \\    "proj_changed": { "command": "node", "args": ["new.js"] },
        \\    "proj_ok": { "command": "node", "args": ["ok.js"] }
        \\  }
        \\}
    , .default_file);

    var tg = TaskGroup.init(io);
    const NoEnv = struct {
        fn get(_: ?*const anyopaque, _: []const u8) ?[]const u8 {
            return null;
        }
    };
    const reg = try McpRegistry.init(a, io, &tg, ws, home, null, .{ .get_fn = NoEnv.get }, null, null);
    defer reg.deinit();
    defer {
        tg.close();
        tg.wait();
    }

    const shared = reg.findServerLocked("shared").?;
    try std.testing.expectEqual(ServerSource.user, shared.source);
    try std.testing.expect(shared.trusted);
    try std.testing.expectEqualStrings("user", shared.args.items[0]);

    const miss = reg.findServerLocked("missing-env").?;
    try std.testing.expectEqual(ServerStatus.failed, miss.status);
    try std.testing.expect(std.mem.indexOf(u8, miss.last_error.?, "NO_SUCH_VAR") != null);

    const p_chg = reg.findServerLocked("proj_changed").?;
    try std.testing.expectEqual(ServerStatus.untrusted, p_chg.status);
    try std.testing.expect(p_chg.trust_pending);

    const p_ok = reg.findServerLocked("proj_ok").?;
    try std.testing.expect(p_ok.trusted);
    try std.testing.expectEqual(ServerStatus.connecting, p_ok.status);
}

test "mapCallResult maps text, structuredContent, isError, binary artifacts, and 8MB cap" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const art_dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(art_dir);

    var r1 = try mapCallResult(a, io, art_dir, 1, "{\"content\":[{\"type\":\"text\",\"text\":\"hello\"}]}");
    defer r1.deinit(a);
    try std.testing.expectEqualStrings("\"hello\"", r1.ok);

    var r2 = try mapCallResult(a, io, art_dir, 2, "{\"structuredContent\":{\"rows\":2},\"content\":[{\"type\":\"text\",\"text\":\"ignored\"}]}");
    defer r2.deinit(a);
    try std.testing.expectEqualStrings("{\"rows\":2}", r2.ok);

    var r3 = try mapCallResult(a, io, art_dir, 3, "{\"isError\":true,\"content\":[{\"type\":\"text\",\"text\":\"bad sql\"}]}");
    defer r3.deinit(a);
    try std.testing.expectEqualStrings("bad sql", r3.mcp_err);

    var r4 = try mapCallResult(a, io, art_dir, 4, "{\"content\":[{\"type\":\"text\",\"text\":\"cap\"},{\"type\":\"image\",\"data\":\"aGk=\",\"mimeType\":\"image/png\"}]}");
    defer r4.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, r4.ok, ".png") != null);
    const expected_file = try std.fmt.allocPrint(a, "{s}/mcp/400.png", .{art_dir});
    defer a.free(expected_file);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, expected_file, a, .limited(64));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("hi", bytes);

    // Calling again with the same seq (e.g. after daemon restart) must not overwrite 400.png.
    var r4b = try mapCallResult(a, io, art_dir, 4, "{\"content\":[{\"type\":\"image\",\"data\":\"Ynll\",\"mimeType\":\"image/png\"}]}");
    defer r4b.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, r4b.ok, "400.png") == null);
    try std.testing.expect(std.mem.indexOf(u8, r4b.ok, ".png") != null);
    const orig_bytes = try std.Io.Dir.cwd().readFileAlloc(io, expected_file, a, .limited(64));
    defer a.free(orig_bytes);
    try std.testing.expectEqualStrings("hi", orig_bytes);

    const huge = try a.alloc(u8, client_mod.MAX_RESULT_BYTES + 10);
    defer a.free(huge);
    @memset(huge, 'a');
    var r5 = try mapCallResult(a, io, art_dir, 5, huge);
    defer r5.deinit(a);
    try std.testing.expect(r5 == .mcp_err);
    try std.testing.expect(std.mem.indexOf(u8, r5.mcp_err, "8MB") != null);
}

test "McpRegistry formatPromptIndex degrades to tool counts over 6KB" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);

    var tg = TaskGroup.init(io);
    defer {
        tg.close();
        tg.wait();
    }
    const NoEnv = struct {
        fn get(_: ?*const anyopaque, _: []const u8) ?[]const u8 {
            return null;
        }
    };
    const reg = try McpRegistry.init(a, io, &tg, base, base, null, .{ .get_fn = NoEnv.get }, null, null);
    defer reg.deinit();

    const e = try a.create(ServerEntry);
    e.* = .{
        .reg = reg,
        .name = try a.dupe(u8, "big"),
        .source = .user,
        .transport = .stdio,
        .status = .ready,
    };
    const d120 = &@as([120]u8, @splat('x'));
    for (0..65) |idx| {
        try e.tools.append(a, .{
            .name = try std.fmt.allocPrint(a, "tool_{d:0>2}", .{idx}),
            .description = try a.dupe(u8, d120),
            .input_schema_json = try a.dupe(u8, "{}"),
        });
    }
    try reg.servers.append(a, e);

    const idx_str = try reg.formatPromptIndex(a);
    defer a.free(idx_str);
    try std.testing.expect(std.mem.indexOf(u8, idx_str, "- big (65 tools)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, idx_str, "mcp.search(query)") != null);
}

test "McpRegistry loads plugin .mcp.json with CLAUDE_PLUGIN_ROOT and reload updates enabled plugins" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);

    const home = try std.fmt.allocPrint(a, "{s}/home", .{base});
    defer a.free(home);
    const ws = try std.fmt.allocPrint(a, "{s}/ws", .{base});
    defer a.free(ws);
    try tmp.dir.createDirPath(io, "home/plugins/installed/toolpack/.claude-plugin");
    try tmp.dir.createDirPath(io, "ws");

    const plug_root = try std.fmt.allocPrint(a, "{s}/plugins/installed/toolpack", .{home});
    defer a.free(plug_root);
    const plug_manifest = try std.fmt.allocPrint(a, "{s}/.claude-plugin/plugin.json", .{plug_root});
    defer a.free(plug_manifest);
    try atomicWriteFile(a, io, plug_manifest, "{\"name\":\"toolpack\",\"version\":\"1.0.0\"}", .default_file);

    const plug_mcp = try std.fmt.allocPrint(a, "{s}/.mcp.json", .{plug_root});
    defer a.free(plug_mcp);
    try atomicWriteFile(a, io, plug_mcp, "{\"mcpServers\":{\"plugsrv\":{\"command\":\"echo\",\"args\":[\"${CLAUDE_PLUGIN_ROOT}/srv.js\"]}}}", .default_file);

    const reg_path = try std.fmt.allocPrint(a, "{s}/plugins/registry.json", .{home});
    defer a.free(reg_path);
    try atomicWriteFile(a, io, reg_path, "{\"plugins\":[{\"name\":\"toolpack\",\"version\":\"1.0.0\",\"enabled\":true}]}", .fromMode(0o600));

    var tg = TaskGroup.init(io);
    const NoEnv = struct {
        fn get(_: ?*const anyopaque, _: []const u8) ?[]const u8 {
            return null;
        }
    };
    const reg = try McpRegistry.init(a, io, &tg, ws, home, null, .{ .get_fn = NoEnv.get }, null, null);
    defer reg.deinit();
    defer {
        tg.close();
        tg.wait();
    }

    const srv = reg.findServerLocked("plugsrv").?;
    try std.testing.expectEqual(ServerSource.user, srv.source);
    try std.testing.expect(srv.trusted);
    const expected_arg = try std.fmt.allocPrint(a, "{s}/srv.js", .{plug_root});
    defer a.free(expected_arg);
    try std.testing.expectEqualStrings(expected_arg, srv.args.items[0]);

    _ = try plugins.setEnabled(a, io, ws, home, "toolpack", .user, false);
    try reg.reload();
    try std.testing.expect(reg.findServerLocked("plugsrv") == null);

    _ = try plugins.setEnabled(a, io, ws, home, "toolpack", .user, true);
    try reg.reload();
    try std.testing.expect(reg.findServerLocked("plugsrv") != null);
}
