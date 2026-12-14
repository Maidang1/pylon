const std = @import("std");
const frames = @import("../../core/protocol/frames.zig");
const shell = @import("../../core/process.zig");
const atomicWriteFile = @import("../../core/fs.zig").atomicWriteFile;
const TaskGroup = @import("../../core/tasks.zig").TaskGroup;
const client_mod = @import("client.zig");
const http_mod = @import("http.zig");
const stdio_mod = @import("stdio.zig");
const plugins = @import("../extensibility/plugins/store.zig");

const Allocator = std.mem.Allocator;
const McpClient = client_mod.McpClient;
const server = @import("server_entry.zig");
const config = @import("config.zig");
const catalog = @import("catalog.zig");
const result = @import("result.zig");

const ServerEntry = server.ServerEntry;
const KeyVal = server.KeyVal;
const RegisteredServer = struct {
    registry: *McpRegistry,
    entry: ServerEntry,

    fn owner(entry: *ServerEntry) *RegisteredServer {
        return @fieldParentPtr("entry", entry);
    }

    fn destroy(entry: *ServerEntry, a: Allocator) void {
        entry.deinit(a);
        a.destroy(owner(entry));
    }
};

pub const ServerSource = server.ServerSource;
pub const ServerStatus = server.ServerStatus;
pub const TransportKind = server.TransportKind;
pub const DEFAULT_TIMEOUT_MS = server.DEFAULT_TIMEOUT_MS;
pub const EnvLookupFn = config.EnvLookupFn;
pub const EnvLookup = config.EnvLookup;
pub const isValidServerName = config.isValidServerName;
pub const expandEnvVars = config.expandEnvVars;
pub const MAX_MCP_INDEX_BYTES = catalog.MAX_MCP_INDEX_BYTES;
pub const MAX_TOOL_SUMMARY_CHARS = catalog.MAX_TOOL_SUMMARY_CHARS;
pub const mapCallResult = result.mapCallResult;
pub const MappedResult = result.MappedResult;

pub const Counts = struct {
    ready: usize,
    enabled: usize,
    failed: usize,
};

pub const ToolCallMeta = struct {
    // Retired entries stay alive until registry shutdown. A name alone can
    // point to a different endpoint after a reload during user approval.
    entry: *const ServerEntry,
    generation: u64,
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

pub const TrustDetails = struct {
    source: ServerSource,
    command: ?[]u8,
    args: [][]u8,
    env: []KeyVal = &.{},
    cwd: ?[]u8,
    url: ?[]u8,
    headers: []KeyVal = &.{},

    pub fn deinit(self: *TrustDetails, a: Allocator) void {
        if (self.command) |c| a.free(c);
        for (self.args) |arg| a.free(arg);
        a.free(self.args);
        for (self.env) |*kv| kv.deinit(a);
        a.free(self.env);
        if (self.cwd) |dir| a.free(dir);
        if (self.url) |u| a.free(u);
        for (self.headers) |*kv| kv.deinit(a);
        a.free(self.headers);
        self.* = undefined;
    }
};

fn dupeKeyVals(a: Allocator, src: []const KeyVal) ![]KeyVal {
    const out = try a.alloc(KeyVal, src.len);
    var copied: usize = 0;
    errdefer {
        for (out[0..copied]) |*kv| kv.deinit(a);
        a.free(out);
    }
    for (src, 0..) |kv, i| {
        const k = try a.dupe(u8, kv.key);
        errdefer a.free(k);
        const v = try a.dupe(u8, kv.value);
        out[i] = .{ .key = k, .value = v };
        copied = i + 1;
    }
    return out;
}

pub const BroadcastFn = *const fn (ctx: ?*const anyopaque, workspace_path: []const u8, msg_type: []const u8, payload_json: []const u8) void;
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
    reload_mutex: std.Io.Mutex = .init,
    servers: std.ArrayList(*ServerEntry) = .empty,
    retired_servers: std.ArrayList(*ServerEntry) = .empty,
    diagnostics: std.ArrayList([]u8) = .empty,
    next_artifact_seq: std.atomic.Value(u64) = .init(1),
    shutting_down: bool = false,
    // A session registry owns only its ACP entries. Workspace transports stay
    // shared, and are never started a second time for the session.
    base: ?*McpRegistry = null,
    owner: ?[]u8 = null,

    pub fn session(base: *McpRegistry, tasks: *TaskGroup) McpRegistry {
        return .{
            .base = base,
            .allocator = base.allocator,
            .io = base.io,
            .workspace = base.workspace,
            .home_dir = base.home_dir,
            .base_env = base.base_env,
            .env_lookup = base.env_lookup,
            .tasks = tasks,
        };
    }

    pub fn forServer(self: *McpRegistry, name: []const u8) *McpRegistry {
        const base = self.base orelse return self;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return if (self.findServerLocked(name) != null) self else base;
    }

    pub fn lockCatalog(self: *McpRegistry, a: Allocator) ![]const *ServerEntry {
        self.mutex.lockUncancelable(self.io);
        const base = self.base orelse return self.servers.items;
        base.mutex.lockUncancelable(self.io);
        errdefer self.unlockCatalog();
        if (self.servers.items.len == 0) return base.servers.items;
        var entries: std.ArrayList(*ServerEntry) = .empty;
        try entries.appendSlice(a, self.servers.items);
        for (base.servers.items) |e| {
            if (self.findServerLocked(e.name) == null) try entries.append(a, e);
        }
        return entries.items;
    }

    pub fn unlockCatalog(self: *McpRegistry) void {
        if (self.base) |base| base.mutex.unlock(self.io);
        self.mutex.unlock(self.io);
    }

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
        errdefer {
            for (self.servers.items) |entry| RegisteredServer.destroy(entry, allocator);
            self.servers.deinit(allocator);
            for (self.diagnostics.items) |diagnostic| allocator.free(diagnostic);
            self.diagnostics.deinit(allocator);
        }
        try self.loadConfigs();
        return self;
    }

    pub fn deinit(self: *McpRegistry) void {
        self.shutdown();
        if (self.base != null) {
            self.tasks.close();
            self.tasks.wait();
        }
        for (self.servers.items) |e| {
            RegisteredServer.destroy(e, self.allocator);
        }
        self.servers.deinit(self.allocator);
        for (self.retired_servers.items) |e| {
            RegisteredServer.destroy(e, self.allocator);
        }
        self.retired_servers.deinit(self.allocator);
        for (self.diagnostics.items) |d| self.allocator.free(d);
        self.diagnostics.deinit(self.allocator);
        if (self.owner) |owner| self.allocator.free(owner);
        if (self.base != null) return;
        self.allocator.free(self.workspace);
        self.allocator.free(self.home_dir);
        self.allocator.destroy(self);
    }

    pub fn shutdown(self: *McpRegistry) void {
        self.reload_mutex.lockUncancelable(self.io);
        defer self.reload_mutex.unlock(self.io);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.shutting_down) return;
        self.shutting_down = true;
        for (self.servers.items) |e| {
            e.generation += 1;
            e.status = .disabled;
            if (detachClientLocked(e, "daemon shutting down")) |client| {
                self.mutex.unlock(self.io);
                self.drainAndDestroy(client);
                self.mutex.lockUncancelable(self.io);
            }
        }
        self.cond.broadcast(self.io);
    }

    fn detachClientLocked(e: *ServerEntry, reason: []const u8) ?*McpClient {
        const client = e.client orelse e.connecting_client orelse return null;
        e.client = null;
        e.connecting_client = null;
        client.interrupt(reason);
        return client;
    }

    fn drainAndDestroy(self: *McpRegistry, client: *McpClient) void {
        self.mutex.lockUncancelable(self.io);
        while (client.active_calls > 0) self.cond.waitUncancelable(self.io, &self.mutex);
        self.mutex.unlock(self.io);
        client.closeAndDestroy();
    }

    fn loadConfigs(self: *McpRegistry) !void {
        try self.collectConfiguredServers(&self.servers, &self.diagnostics);
    }

    fn collectConfiguredServers(
        self: *McpRegistry,
        servers_out: *std.ArrayList(*ServerEntry),
        diags_out: *std.ArrayList([]u8),
    ) !void {
        const loader: config.Loader = .{
            .allocator = self.allocator,
            .io = self.io,
            .workspace = self.workspace,
            .home_dir = self.home_dir,
            .env_lookup = self.env_lookup,
        };
        var entries: std.ArrayList(ServerEntry) = .empty;
        var moved: usize = 0;
        defer {
            for (entries.items[moved..]) |*entry| entry.deinit(self.allocator);
            entries.deinit(self.allocator);
        }
        try loader.collect(&entries, diags_out);
        try servers_out.ensureUnusedCapacity(self.allocator, entries.items.len);
        for (entries.items) |entry| {
            const registered = try self.allocator.create(RegisteredServer);
            registered.* = .{ .registry = self, .entry = entry };
            servers_out.appendAssumeCapacity(&registered.entry);
            moved += 1;
        }
    }

    fn findServerInList(list: []const *ServerEntry, name: []const u8) ?*ServerEntry {
        for (list) |e| {
            if (std.mem.eql(u8, e.name, name)) return e;
        }
        return null;
    }

    fn findServerLocked(self: *McpRegistry, name: []const u8) ?*ServerEntry {
        if (self.shutting_down) return null;
        return findServerInList(self.servers.items, name);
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

    pub fn reload(self: *McpRegistry) !void {
        self.reload_mutex.lockUncancelable(self.io);
        defer self.reload_mutex.unlock(self.io);
        const a = self.allocator;
        var parsed_servers: std.ArrayList(*ServerEntry) = .empty;
        errdefer {
            for (parsed_servers.items) |e| {
                RegisteredServer.destroy(e, a);
            }
            parsed_servers.deinit(a);
        }
        var parsed_diags: std.ArrayList([]u8) = .empty;
        errdefer {
            for (parsed_diags.items) |d| a.free(d);
            parsed_diags.deinit(a);
        }
        try self.collectConfiguredServers(&parsed_servers, &parsed_diags);
        try self.swapServers(parsed_servers, parsed_diags);
    }

    /// Called under the session's turn-admission lock. Validate an entire
    /// candidate before swapping, so a bad entry cannot launch a partial set.
    pub fn replaceAcp(self: *McpRegistry, owner: []const u8, servers: []const std.json.Value) !void {
        const a = self.allocator;
        if (owner.len == 0) return error.MissingAcpOwner;
        if (self.owner == null or !std.mem.eql(u8, self.owner.?, owner)) {
            if (servers.len == 0) return;
            if (self.owner != null) return error.OtherAcpOwner;
        }
        var next: std.ArrayList(*ServerEntry) = .empty;
        errdefer {
            for (next.items) |e| RegisteredServer.destroy(e, a);
            next.deinit(a);
        }
        try next.ensureTotalCapacity(a, servers.len);
        for (servers) |spec| {
            const item = try a.create(RegisteredServer);
            item.registry = self;
            item.entry = @import("acp.zig").parse(a, self.io, self.workspace, self.home_dir, spec) catch |err| {
                a.destroy(item);
                return err;
            };
            const duplicate = findServerInList(next.items, item.entry.name) != null;
            next.appendAssumeCapacity(&item.entry);
            if (duplicate) return error.DuplicateAcpServer;
            const base = self.base.?;
            base.mutex.lockUncancelable(self.io);
            defer base.mutex.unlock(self.io);
            if (base.findServerLocked(item.entry.name) != null) return error.ConfiguredServerConflict;
        }
        const next_owner = if (servers.len != 0) try a.dupe(u8, owner) else null;
        errdefer if (next_owner) |v| a.free(v);
        try self.swapServers(next, .empty);
        if (self.owner) |v| a.free(v);
        self.owner = next_owner;
    }

    fn swapServers(self: *McpRegistry, servers: std.ArrayList(*ServerEntry), diagnostics: std.ArrayList([]u8)) !void {
        const a = self.allocator;
        var parsed_servers = servers;
        var parsed_diags = diagnostics;

        var to_close: std.ArrayList(*McpClient) = .empty;
        defer to_close.deinit(a);
        var next_servers: std.ArrayList(*ServerEntry) = .empty;
        errdefer next_servers.deinit(a);

        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.shutting_down) {
                for (parsed_servers.items) |e| {
                    RegisteredServer.destroy(e, a);
                }
                parsed_servers.deinit(a);
                for (parsed_diags.items) |d| a.free(d);
                parsed_diags.deinit(a);
                return;
            }

            try next_servers.ensureTotalCapacity(a, parsed_servers.items.len);
            try self.retired_servers.ensureUnusedCapacity(a, self.servers.items.len);
            try to_close.ensureTotalCapacity(a, self.servers.items.len);

            for (self.diagnostics.items) |d| a.free(d);
            self.diagnostics.deinit(a);
            self.diagnostics = parsed_diags;
            parsed_diags = .empty;

            for (self.servers.items) |old| {
                var matched_idx: ?usize = null;
                for (parsed_servers.items, 0..) |cand, idx| {
                    if (config.sameServerConfig(old, cand)) {
                        matched_idx = idx;
                        break;
                    }
                }
                if (matched_idx) |idx| {
                    const dup = parsed_servers.orderedRemove(idx);
                    RegisteredServer.destroy(dup, a);
                    next_servers.appendAssumeCapacity(old);
                } else {
                    old.generation += 1;
                    old.enabled = false;
                    old.status = .disabled;
                    if (detachClientLocked(old, "reloading")) |client| to_close.appendAssumeCapacity(client);
                    self.retired_servers.appendAssumeCapacity(old);
                }
            }

            for (parsed_servers.items) |fresh| {
                next_servers.appendAssumeCapacity(fresh);
                if (fresh.enabled and fresh.trusted and fresh.config_error == null and fresh.status == .connecting) {
                    self.scheduleConnectLocked(fresh);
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

        for (to_close.items) |client| self.drainAndDestroy(client);
        self.broadcastState();
    }

    pub fn startAll(self: *McpRegistry) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.shutting_down) return;
        for (self.servers.items) |e| {
            if (e.enabled and e.trusted and e.config_error == null and e.status == .connecting) {
                self.scheduleConnectLocked(e);
            }
        }
    }

    fn scheduleConnectLocked(self: *McpRegistry, e: *ServerEntry) void {
        e.generation += 1;
        e.status = .connecting;
        if (e.last_error) |msg| self.allocator.free(msg);
        e.last_error = null;
        if (e.client orelse e.connecting_client) |client| client.interrupt("reconnecting");
        self.tasks.spawn(connectEntryTask, .{ self, e, e.generation }) catch |err| {
            e.status = .failed;
            e.last_error = self.allocator.dupe(u8, @errorName(err)) catch null;
        };
    }

    fn connectEntryTask(self: *McpRegistry, e: *ServerEntry, gen: u64) void {
        const failure = self.connectEntry(e, gen) catch |err| {
            self.connectFailed(e, gen, @errorName(err));
            return;
        };
        if (failure) |msg| {
            defer self.allocator.free(msg);
            self.connectFailed(e, gen, msg);
        }
    }

    fn connectFailed(self: *McpRegistry, e: *ServerEntry, gen: u64, msg: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        if (self.shutting_down or e.generation != gen) {
            self.mutex.unlock(self.io);
            return;
        }
        e.status = .failed;
        if (e.last_error) |old| self.allocator.free(old);
        const safe = if (self.base != null) "ACP MCP handshake failed" else if (e.transport == .http) @import("connections.zig").category(msg) else msg;
        e.last_error = self.allocator.dupe(u8, safe) catch null;
        const client = detachClientLocked(e, "connect failed");
        self.mutex.unlock(self.io);
        if (client) |c| self.drainAndDestroy(c);
        self.broadcastState();
    }

    // Configuration strings belong to the entry and stay alive for all tracked tasks.
    fn transportConfig(self: *McpRegistry, e: *ServerEntry, arena: Allocator) !client_mod.TransportConfig {
        switch (e.transport) {
            .stdio => {
                const argv = try arena.alloc([]const u8, 1 + e.args.items.len);
                argv[0] = e.command.?;
                for (e.args.items, argv[1..]) |arg, *slot| slot.* = arg;
                const env = try arena.alloc(stdio_mod.EnvPair, e.env.items.len);
                for (e.env.items, env) |kv, *pair| pair.* = .{ .key = kv.key, .value = kv.value };
                const cwd = if (e.cwd) |dir|
                    (if (std.fs.path.isAbsolute(dir)) dir else try std.fs.path.join(arena, &.{ self.workspace, dir }))
                else
                    self.workspace;
                return .{ .stdio = .{ .argv = argv, .env = env, .cwd = cwd, .base_env = self.base_env } };
            },
            .http => {
                const headers = try arena.alloc(http_mod.Header, e.headers.items.len);
                for (e.headers.items, headers) |kv, *h| h.* = .{ .name = kv.key, .value = kv.value };
                return .{ .http = .{
                    .url = e.url.?,
                    .headers = headers,
                    .oauth_required = e.oauth_required,
                    .oauth_path = if (self.base == null and e.source == .user) try @import("oauth.zig").credentialPath(arena, self.home_dir, e.name) else null,
                } };
            },
        }
    }

    fn connectEntry(self: *McpRegistry, e: *ServerEntry, gen: u64) !?[]u8 {
        const a = self.allocator;
        self.mutex.lockUncancelable(self.io);
        if (self.shutting_down or e.generation != gen) {
            self.mutex.unlock(self.io);
            return null;
        }
        const previous = detachClientLocked(e, "reconnecting");
        self.mutex.unlock(self.io);
        if (previous) |c| self.drainAndDestroy(c);

        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const cfg = try self.transportConfig(e, arena.allocator());
        const client = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.shutting_down or e.generation != gen) return null;
            const c = try McpClient.create(a, self.io, self.tasks, self.workspace, .{
                .ctx = .{ .entry = e, .generation = gen },
                .on_tools_changed = onToolsChangedCb,
                .on_log = onLogCb,
                .on_transport_exit = onTransportExitCb,
            });
            e.connecting_client = c;
            c.active_calls += 1;
            break :blk c;
        };
        defer self.releaseCall(client);
        self.broadcastState();

        var tools = switch (try client.connect(cfg)) {
            .ok => |list| list,
            .err => |msg| return msg,
        };
        self.mutex.lockUncancelable(self.io);
        if (self.shutting_down or e.generation != gen or e.status != .connecting or client.closed.load(.acquire)) {
            self.mutex.unlock(self.io);
            for (tools.items) |*t| t.deinit(a);
            tools.deinit(a);
            return null;
        }
        for (e.tools.items) |*t| t.deinit(a);
        e.tools.deinit(a);
        e.tools = tools;
        e.connecting_client = null;
        e.client = client;
        e.status = .ready;
        self.mutex.unlock(self.io);
        self.broadcastState();
        return null;
    }

    const CallbackContext = client_mod.Callbacks.Context;

    fn onToolsChangedCb(ctx: CallbackContext) void {
        const e: *ServerEntry = @ptrCast(@alignCast(ctx.entry));
        const reg = RegisteredServer.owner(e).registry;
        reg.tasks.spawn(refreshToolsTask, .{ reg, e, ctx.generation }) catch {};
    }

    fn refreshToolsTask(self: *McpRegistry, e: *ServerEntry, gen: u64) void {
        self.mutex.lockUncancelable(self.io);
        if (self.shutting_down or e.generation != gen or e.status != .ready) {
            self.mutex.unlock(self.io);
            return;
        }
        const client = e.client.?;
        client.active_calls += 1;
        self.mutex.unlock(self.io);
        defer self.releaseCall(client);

        var fresh = client.listTools(null) catch return;
        self.mutex.lockUncancelable(self.io);
        if (self.shutting_down or e.generation != gen or e.status != .ready) {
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

    fn onLogCb(ctx: CallbackContext, line: []const u8) void {
        const e: *ServerEntry = @ptrCast(@alignCast(ctx.entry));
        const reg = RegisteredServer.owner(e).registry;
        reg.mutex.lockUncancelable(reg.io);
        if (reg.base == null and e.transport == .stdio and !reg.shutting_down and e.generation == ctx.generation) e.appendLog(reg.allocator, line);
        reg.mutex.unlock(reg.io);
    }

    fn onTransportExitCb(ctx: CallbackContext, exit_code: i64, stderr_tail: []const u8) void {
        const e: *ServerEntry = @ptrCast(@alignCast(ctx.entry));
        const reg = RegisteredServer.owner(e).registry;
        const a = reg.allocator;

        reg.mutex.lockUncancelable(reg.io);
        if (reg.shutting_down or e.generation != ctx.generation) {
            reg.mutex.unlock(reg.io);
            return;
        }
        const tr = if (reg.base == null) std.mem.trim(u8, stderr_tail, " \r\n\t") else "";
        if (reg.base == null and stderr_tail.len > 0) e.appendLog(a, stderr_tail);
        // Leave ownership on the entry. Reconnect, disable, reload or shutdown
        // detaches and joins this client outside its own reader thread.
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

    fn releaseCall(self: *McpRegistry, client: *McpClient) void {
        self.mutex.lockUncancelable(self.io);
        client.active_calls -= 1;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
    }

    // -------------------------------------------------------- control ops

    pub fn staticEndpoint(self: *McpRegistry, a: Allocator, name: []const u8) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const e = self.findServerLocked(name) orelse return error.UnknownServer;
        if (e.source != .user or !e.trusted) return error.ServerUntrusted;
        if (!e.enabled) return error.ServerDisabled;
        if (e.transport != .http or e.config_error != null or e.url == null) return error.InvalidMcpEndpoint;
        for (e.headers.items) |h| if (std.ascii.eqlIgnoreCase(h.key, "Authorization")) return error.ConfiguredAuthorization;
        // The RPC response must not disclose a URL resolved from environment secrets.
        if (!std.mem.eql(u8, e.raw_url orelse "", e.url.?)) return error.DynamicMcpEndpoint;
        return a.dupe(u8, e.url.?);
    }

    const Verification = struct { count: ?u64 = null, failure: ?[]const u8 = null };

    pub fn verifyGrant(self: *McpRegistry, name: []const u8, url: []const u8) !Verification {
        const changed = Verification{ .failure = "credential-changed" };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const e = self.findServerLocked(name) orelse return changed;
        if (!e.enabled or !e.trusted or e.source != .user or e.config_error != null or !std.mem.eql(u8, url, e.url orelse "")) return changed;
        self.scheduleConnectLocked(e);
        const generation = e.generation;
        const deadline = std.Io.Clock.awake.now(self.io).toMilliseconds() + 10000;
        while (e.generation == generation and e.status == .connecting) {
            if (std.Io.Clock.awake.now(self.io).toMilliseconds() >= deadline) return .{ .failure = "verification-timeout" };
            self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch {};
        }
        if (e.generation != generation) return changed;
        if (e.status == .ready) return .{ .count = e.tools.items.len };
        const why = e.last_error orelse "";
        inline for (.{ "http-unauthorized", "http-error", "verification-timeout", "network-unreachable" }) |key| {
            if (std.mem.eql(u8, why, key)) return .{ .failure = key };
        }
        return .{ .failure = "server-rejected-handshake" };
    }

    pub fn invalidateGrant(self: *McpRegistry, name: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const e = self.findServerLocked(name) orelse return;
        if (e.enabled and e.trusted and e.source == .user and e.transport == .http and e.config_error == null)
            self.scheduleConnectLocked(e);
    }

    pub fn setEnabled(self: *McpRegistry, server_name: []const u8, enabled: bool) !ServerSource {
        var old_client: ?*McpClient = null;
        var source: ServerSource = .user;

        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const e = self.findServerLocked(server_name) orelse return error.UnknownServer;
            source = e.source;
            e.enabled = enabled;
            if (!enabled) {
                e.generation += 1;
                e.status = .disabled;
                old_client = detachClientLocked(e, "server disabled");
            } else if (!e.trusted) {
                e.status = .untrusted;
            } else if (e.config_error) |ce| {
                e.status = .failed;
                if (e.last_error) |old| self.allocator.free(old);
                e.last_error = try self.allocator.dupe(u8, ce);
            } else {
                self.scheduleConnectLocked(e);
            }
        }

        if (old_client) |c| self.drainAndDestroy(c);
        self.broadcastState();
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
        // A refresh token can be single-use. Let the connecting client save
        // its replacement before retiring it. A stuck HTTP handshake can
        // still be superseded, as can an explicit credential replacement.
        const refreshing = if (e.connecting_client) |c| c.refreshing_grant.load(.acquire) else false;
        if (!refreshing) self.scheduleConnectLocked(e);
        self.mutex.unlock(self.io);
        self.broadcastState();
    }

    pub fn resolveTrust(self: *McpRegistry, server_name: []const u8, allow: bool) !?TrustDetails {
        const a = self.allocator;
        var revoked: ?*McpClient = null;
        var details: ?TrustDetails = null;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const e = self.findServerLocked(server_name) orelse return error.UnknownServer;
            e.trust_pending = false;
            if (!allow) {
                e.generation += 1;
                revoked = detachClientLocked(e, "trust revoked");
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
                const env_dup = try dupeKeyVals(a, e.raw_env.items);
                errdefer {
                    for (env_dup) |*kv| kv.deinit(a);
                    a.free(env_dup);
                }
                const cmd_dup = if (e.raw_command) |c| try a.dupe(u8, c) else null;
                errdefer if (cmd_dup) |c| a.free(c);
                const cwd_dup = if (e.cwd) |dir| try a.dupe(u8, dir) else null;
                errdefer if (cwd_dup) |dir| a.free(dir);
                const url_dup = if (e.raw_url) |u| try a.dupe(u8, u) else null;
                errdefer if (url_dup) |u| a.free(u);
                const headers_dup = try dupeKeyVals(a, e.raw_headers.items);
                errdefer {
                    for (headers_dup) |*kv| kv.deinit(a);
                    a.free(headers_dup);
                }
                details = .{
                    .source = e.source,
                    .command = cmd_dup,
                    .args = args_dup,
                    .env = env_dup,
                    .cwd = cwd_dup,
                    .url = url_dup,
                    .headers = headers_dup,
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
        if (revoked) |client| self.drainAndDestroy(client);
        self.broadcastState();
        return details;
    }

    pub fn connectTrusted(self: *McpRegistry, server_name: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        const e = self.findServerLocked(server_name) orelse {
            self.mutex.unlock(self.io);
            return;
        };
        if (e.trusted and e.enabled and e.config_error == null) self.scheduleConnectLocked(e);
        self.mutex.unlock(self.io);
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
            self.mutex.lockUncancelable(self.io);
            const e = self.findServerLocked(server_name) orelse {
                self.mutex.unlock(self.io);
                return error.UnknownServer;
            };
            if (e.status == .connecting) {
                self.mutex.unlock(self.io);
                if (cancel_token) |tok| if (tok.isCancelled()) return error.Interrupted;
                self.io.sleep(.fromMilliseconds(25), .awake) catch {};
                continue;
            }
            defer self.mutex.unlock(self.io);
            switch (e.status) {
                .disabled => return error.ServerDisabled,
                .untrusted => return error.ServerUntrusted,
                .failed => {
                    if (reconnected or e.config_error != null or !e.enabled or !e.trusted) return error.ServerFailed;
                    self.scheduleConnectLocked(e);
                    reconnected = true;
                },
                .ready => {
                    if (e.isToolDisabled(tool_name)) return error.ToolDisabled;
                    const tool = for (e.tools.items) |*t| {
                        if (std.mem.eql(u8, t.name, tool_name)) break t;
                    } else return error.UnknownTool;
                    const name = try a.dupe(u8, e.name);
                    errdefer a.free(name);
                    const tool_dup = try a.dupe(u8, tool.name);
                    errdefer a.free(tool_dup);
                    return .{
                        .entry = e,
                        .generation = e.generation,
                        .server = name,
                        .tool = tool_dup,
                        .description = try a.dupe(u8, tool.description),
                        .read_only = tool.read_only,
                        .always_allowed = e.isAlwaysAllowed(tool_name),
                    };
                },
                .connecting => unreachable,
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
        prepared: *const ToolCallMeta,
        args_json: []const u8,
        artifact_dir: []const u8,
        cancel_token: ?*shell.CancelToken,
    ) !MappedResult {
        const a = self.allocator;
        const server_name = prepared.server;
        const tool_name = prepared.tool;
        var retry_entry: ?*ServerEntry = null;
        var retry_generation: u64 = 0;
        while (true) {
            const call = blk: {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                const e = self.findServerLocked(server_name) orelse
                    return .{ .mcp_err = try std.fmt.allocPrint(a, "Unknown MCP server '{s}'", .{server_name}) };
                if (retry_entry) |original| {
                    if (original != e or e.generation != retry_generation)
                        return .{ .mcp_err = try a.dupe(u8, "MCP connection changed during session recovery") };
                } else if (prepared.entry != e or prepared.generation != e.generation)
                    return .{ .mcp_err = try a.dupe(u8, "MCP connection changed during approval. Discover the tool again.") };
                if (e.status != .ready or e.client == null) {
                    const reason = e.last_error orelse e.status.toString();
                    return .{ .mcp_err = try std.fmt.allocPrint(a, "MCP server '{s}' is not ready ({s})", .{ server_name, reason }) };
                }
                if (e.isToolDisabled(tool_name))
                    return .{ .mcp_err = try std.fmt.allocPrint(a, "MCP tool '{s}.{s}' is disabled", .{ server_name, tool_name }) };
                const current = for (e.tools.items) |*t| {
                    if (std.mem.eql(u8, t.name, tool_name)) break t;
                } else return .{ .mcp_err = try a.dupe(u8, "MCP tool is no longer available") };
                if (prepared.read_only != current.read_only or !std.mem.eql(u8, prepared.description, current.description))
                    return .{ .mcp_err = try a.dupe(u8, "MCP tool changed during approval. Discover the tool again.") };
                const client = e.client.?;
                client.active_calls += 1;
                break :blk .{ .entry = e, .generation = e.generation, .client = client, .timeout_ms = e.timeout_ms };
            };

            const outcome = call.client.callTool(tool_name, args_json, call.timeout_ms, cancel_token);
            self.releaseCall(call.client);
            var call_res = outcome catch |err| {
                if (err != error.InvalidSession or retry_entry != null)
                    return .{ .mcp_err = try std.fmt.allocPrint(a, "MCP server '{s}' call failed: {s}", .{ server_name, @errorName(err) }) };
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                const e = call.entry;
                if (self.shutting_down or e.generation != call.generation or e.status != .ready)
                    return .{ .mcp_err = try a.dupe(u8, "MCP connection changed during call") };
                self.scheduleConnectLocked(e);
                retry_entry = e;
                retry_generation = e.generation;
                while (!self.shutting_down and e.generation == retry_generation and e.status == .connecting) {
                    if (cancel_token) |tok| if (tok.isCancelled())
                        return .{ .mcp_err = try a.dupe(u8, "Interrupted by user") };
                    self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(25), .clock = .awake } }) catch {};
                }
                continue;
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
    }

    // ------------------------------------------------------------ queries / JSON

    pub fn counts(self: *McpRegistry) Counts {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var c: Counts = if (self.base) |base| base.counts() else .{ .ready = 0, .enabled = 0, .failed = 0 };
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
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const entries = try self.lockCatalog(arena.allocator());
        defer self.unlockCatalog();
        return catalog.formatPromptIndex(a, entries);
    }

    pub fn serversJson(self: *McpRegistry, a: Allocator) ![]u8 {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const entries = try self.lockCatalog(arena.allocator());
        defer self.unlockCatalog();
        return catalog.serversJson(a, entries);
    }

    pub fn toolsJson(self: *McpRegistry, a: Allocator, server_name: []const u8) ![]u8 {
        var reconnected = false;
        while (true) {
            self.mutex.lockUncancelable(self.io);
            const e = self.findServerLocked(server_name) orelse {
                self.mutex.unlock(self.io);
                return error.UnknownServer;
            };
            if (e.status == .connecting) {
                self.mutex.unlock(self.io);
                self.io.sleep(.fromMilliseconds(25), .awake) catch {};
                continue;
            }
            defer self.mutex.unlock(self.io);
            if (e.status == .ready) return catalog.toolsJson(a, e);
            if (e.status != .failed or reconnected or e.tools.items.len == 0 or e.config_error != null or !e.enabled or !e.trusted)
                return error.ServerNotReady;
            self.scheduleConnectLocked(e);
            reconnected = true;
        }
    }

    pub fn describeJson(self: *McpRegistry, a: Allocator, server_name: []const u8, tool_name: []const u8) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const e = self.findServerLocked(server_name) orelse return error.UnknownServer;
        return catalog.describeJson(a, e, tool_name);
    }

    pub fn searchJson(self: *McpRegistry, a: Allocator, query: []const u8) ![]u8 {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const entries = try self.lockCatalog(arena.allocator());
        defer self.unlockCatalog();
        return catalog.searchJson(a, entries, query);
    }

    pub fn stateJson(self: *McpRegistry, a: Allocator) ![]u8 {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const entries = try self.lockCatalog(arena.allocator());
        defer self.unlockCatalog();
        return catalog.stateJson(a, entries, (self.base orelse self).diagnostics.items);
    }

    fn broadcastState(self: *McpRegistry) void {
        const bfn = self.broadcast_fn orelse return;
        const json = self.stateJson(self.allocator) catch return;
        defer self.allocator.free(json);
        bfn(self.broadcast_ctx, self.workspace, "mcp.state", json);
    }
};

fn formatTrustRequestJson(a: Allocator, e: *const ServerEntry) ![]u8 {
    var o = try frames.JsonObject.init(a);
    defer o.deinit();
    try o.str("server", e.name);
    try o.str("transport", e.transport.toString());
    if (e.raw_command) |c| {
        const cmd_line = try catalog.formatCmdLine(a, c, e.raw_args.items);
        defer a.free(cmd_line);
        try o.str("command", cmd_line);
    }
    if (e.raw_url) |u| try o.str("url", u);
    if (e.cwd) |dir| try o.str("cwd", dir);
    if (e.raw_env.items.len > 0) {
        var env_obj = try frames.JsonObject.init(a);
        defer env_obj.deinit();
        for (e.raw_env.items) |kv| try env_obj.str(kv.key, kv.value);
        const raw = try env_obj.finish();
        defer a.free(raw);
        try o.raw("env", raw);
    }
    if (e.raw_headers.items.len > 0) {
        var hdr_obj = try frames.JsonObject.init(a);
        defer hdr_obj.deinit();
        for (e.raw_headers.items) |kv| try hdr_obj.str(kv.key, kv.value);
        const raw = try hdr_obj.finish();
        defer a.free(raw);
        try o.raw("headers", raw);
    }
    return o.finish();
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

    const registered = try a.create(RegisteredServer);
    registered.registry = reg;
    const e = &registered.entry;
    e.* = .{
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

test "MCP discovery honors empty allowlists, disabled precedence and catalog paging on the host" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data =
        \\{"mcpServers":{
        \\  "none":{"command":"never-start","enabledTools":[]},
        \\  "some":{"command":"never-start","enabled_tools":["read","write"],"disabledTools":["write"]},
        \\  "off":{"command":"never-start","enabled":false,"args":["secret"]}
        \\}}
    });
    var group = TaskGroup.init(io);
    const no_env = struct {
        fn get(_: ?*const anyopaque, _: []const u8) ?[]const u8 {
            return null;
        }
    };
    const reg = try McpRegistry.init(a, io, &group, base, base, null, .{ .get_fn = no_env.get }, null, null);
    defer reg.deinit();
    defer {
        group.close();
        group.wait();
    }
    try std.testing.expect(reg.findServerLocked("none").?.isToolDisabled("read"));
    const some = reg.findServerLocked("some").?;
    try std.testing.expect(!some.isToolDisabled("read"));
    try std.testing.expect(some.isToolDisabled("write"));
    try std.testing.expect(some.isToolDisabled("other"));

    var args: std.json.ObjectMap = .empty;
    defer args.deinit(a);
    var token: shell.CancelToken = .{};
    const discovery = @import("discovery.zig");
    try args.put(a, "cursor", .{ .string = "1" });
    try args.put(a, "limit", .{ .integer = 1 });
    const body = try discovery.run(reg, a, &token, "mcp.list_plugins", args);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"nextCursor\":\"2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "never-start") == null);
    try args.put(a, "cursor", .{ .string = "-1" });
    try std.testing.expectError(error.InvalidCursor, discovery.run(reg, a, &token, "mcp.list_plugins", args));
    try args.put(a, "limit", .{ .bool = true });
    try std.testing.expectError(error.InvalidLimit, discovery.run(reg, a, &token, "mcp.list_plugins", args));
    try args.put(a, "connectionId", .{ .string = "off" });
    try std.testing.expectError(error.ServerDisabled, discovery.run(reg, a, &token, "mcp.list_tools", args));
}
