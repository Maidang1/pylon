const std = @import("std");
const frames = @import("protocol/frames.zig");
const llm = @import("llm/responses.zig");
const TaskGroup = @import("util/tasks.zig").TaskGroup;
const SessionStore = @import("session/store.zig").SessionStore;
const atomicWriteFile = @import("session/store.zig").atomicWriteFile;
const SessionManager = @import("session/manager.zig").SessionManager;
const ShadowGit = @import("session/shadow_git.zig").ShadowGit;
const HarnessManager = @import("harness/harness.zig").HarnessManager;
const McpRegistry = @import("mcp/registry.zig").McpRegistry;
const RlmScheduler = @import("rlm/scheduler.zig").RlmScheduler;
const sandbox = @import("sandbox/sandbox.zig");

const Allocator = std.mem.Allocator;

pub const Paths = struct {
    home_dir: []const u8,
    workspace: []const u8,
    python_script: []const u8,
    claude_home: ?[]const u8 = null,
    environ_map: ?*const std.process.Environ.Map = null,
};

/// Delivers a frame to clients subscribed to `session_id` (the daemon hub).
/// Must not block on network I/O.
pub const PublishFn = *const fn (ctx: ?*anyopaque, session_id: []const u8, frame: []const u8) void;

/// Delivers a frame to every client currently attached to `workspace_path`.
pub const PublishWorkspaceFn = *const fn (ctx: ?*anyopaque, workspace_path: []const u8, frame: []const u8) void;

/// Owned snapshot of the LLM settings, safe to use outside the config lock.
pub const LlmSettings = struct {
    provider: llm.Provider,
    tier: llm.ServiceTier,
    base_url: []u8,
    api_key: []u8,
    model: []u8,
    subagent_model: []u8,
    reasoning_effort: []u8,

    fn init(allocator: Allocator, cfg: llm.Config, subagent_model: []const u8) !LlmSettings {
        const base_url = try allocator.dupe(u8, cfg.base_url);
        errdefer allocator.free(base_url);
        const api_key = try allocator.dupe(u8, cfg.api_key);
        errdefer allocator.free(api_key);
        const model = try allocator.dupe(u8, cfg.model);
        errdefer allocator.free(model);
        const sub = try allocator.dupe(u8, subagent_model);
        errdefer allocator.free(sub);
        return .{ .provider = cfg.provider, .tier = cfg.tier, .base_url = base_url, .api_key = api_key, .model = model, .subagent_model = sub, .reasoning_effort = try allocator.dupe(u8, cfg.reasoning_effort) };
    }

    pub fn config(self: *const LlmSettings) llm.Config {
        return .{ .provider = self.provider, .tier = self.tier, .base_url = self.base_url, .api_key = self.api_key, .model = self.model, .reasoning_effort = self.reasoning_effort };
    }

    pub fn forProvider(self: *const LlmSettings, provider: llm.Provider, env: ?*const std.process.Environ.Map) llm.Config {
        return if (provider == self.provider) self.config() else llm.providerDefaults(provider, env);
    }

    pub fn deinit(self: *LlmSettings, allocator: Allocator) void {
        allocator.free(self.base_url);
        allocator.free(self.api_key);
        allocator.free(self.model);
        allocator.free(self.subagent_model);
        allocator.free(self.reasoning_effort);
        self.* = undefined;
    }
};

/// Project resources shared by sessions in the same workspace.
pub const Workspace = struct {
    path: []u8,
    canonical_path: []u8,
    harness: HarnessManager,
    shadow: ShadowGit,
    mcp: *McpRegistry,
};

/// Process-wide shared state. Every subsystem holds a `*Runtime`.
pub const Runtime = struct {
    allocator: Allocator,
    io: std.Io,
    paths: Paths,

    tasks: TaskGroup,
    store: SessionStore,
    workspaces: std.ArrayList(*Workspace) = .empty,
    workspace_mutex: std.Io.Mutex = .init,
    sessions: SessionManager,
    scheduler: RlmScheduler,
    /// Detected once at startup (see `main`).
    sandbox: sandbox.Backend = .unavailable,

    stopping: std.atomic.Value(bool) = .init(false),

    publish_ctx: ?*anyopaque = null,
    publish_fn: ?PublishFn = null,
    publish_ws_fn: ?PublishWorkspaceFn = null,

    environ_map: ?*const std.process.Environ.Map = null,
    claude_home: ?[]u8 = null,

    config_mutex: std.Io.Mutex = .init,
    llm_settings: LlmSettings,

    /// Initializes in place (subsystems keep pointers back to the runtime).
    pub fn init(self: *Runtime, allocator: Allocator, io: std.Io, paths: Paths, defaults: llm.Config) !void {
        const claude_home = if (paths.claude_home) |ch| try allocator.dupe(u8, ch) else null;
        errdefer if (claude_home) |ch| allocator.free(ch);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .paths = paths,
            .tasks = TaskGroup.init(io),
            .store = try SessionStore.init(allocator, io, paths.home_dir),
            .sessions = undefined,
            .scheduler = undefined,
            .environ_map = paths.environ_map,
            .claude_home = claude_home,
            .llm_settings = undefined,
        };
        errdefer self.store.deinit();
        self.llm_settings = try LlmSettings.init(allocator, defaults, "");
        errdefer self.llm_settings.deinit(allocator);
        self.scheduler = RlmScheduler.init(self);
        self.sessions = SessionManager.init(self);
        try self.loadPersistedConfig();
    }

    /// Stops all work, waits for every tracked thread, then frees state.
    pub fn deinit(self: *Runtime) void {
        self.stopping.store(true, .release);
        self.tasks.close();
        self.sessions.interruptAll();
        self.scheduler.killAll();
        for (self.workspaces.items) |ws| ws.mcp.shutdown();
        // Kernel reader threads only exit once their processes are gone.
        self.sessions.stopKernels();
        self.tasks.wait();
        self.sessions.deinit();
        self.scheduler.deinit();
        for (self.workspaces.items) |ws| {
            ws.mcp.deinit();
            ws.harness.deinit();
            ws.shadow.deinit();
            self.allocator.free(ws.canonical_path);
            self.allocator.free(ws.path);
            self.allocator.destroy(ws);
        }
        self.workspaces.deinit(self.allocator);
        self.store.deinit();
        if (self.claude_home) |ch| self.allocator.free(ch);
        self.llm_settings.deinit(self.allocator);
    }

    pub fn getEnv(self: *const Runtime, name: []const u8) ?[]const u8 {
        if (self.environ_map) |m| return m.get(name);
        if (name.len >= 256) return null;
        var buf: [256]u8 = undefined;
        @memcpy(buf[0..name.len], name);
        buf[name.len] = 0;
        const ptr = std.c.getenv(@ptrCast(buf[0..name.len :0])) orelse return null;
        return std.mem.span(ptr);
    }

    pub fn workspace(self: *Runtime, path: []const u8) !*Workspace {
        const canonical = try @import("session/journal.zig").canonicalWorkspace(self.allocator, self.io, path);
        errdefer self.allocator.free(canonical);
        self.workspace_mutex.lockUncancelable(self.io);
        defer self.workspace_mutex.unlock(self.io);
        for (self.workspaces.items) |ws| {
            if (std.mem.eql(u8, canonical, ws.canonical_path)) {
                self.allocator.free(canonical);
                return ws;
            }
        }
        const a = self.allocator;
        const ws = try a.create(Workspace);
        errdefer a.destroy(ws);
        ws.canonical_path = canonical;
        ws.path = try a.dupe(u8, path);
        errdefer a.free(ws.path);
        ws.harness = try HarnessManager.init(a, self.io, ws.path, self.paths.home_dir, self.claude_home);
        errdefer ws.harness.deinit();
        ws.shadow = try ShadowGit.init(a, self.io, self.paths.home_dir, ws.path);
        errdefer ws.shadow.deinit();
        ws.mcp = try McpRegistry.init(
            a,
            self.io,
            &self.tasks,
            ws.path,
            self.paths.home_dir,
            self.environ_map,
            .{ .ctx = self, .get_fn = lookupEnvFn },
            self,
            broadcastMcpFn,
        );
        errdefer ws.mcp.deinit();
        try self.workspaces.append(a, ws);
        ws.mcp.startAll();
        return ws;
    }

    fn lookupEnvFn(ctx: ?*const anyopaque, name: []const u8) ?[]const u8 {
        const self: *const Runtime = @ptrCast(@alignCast(ctx.?));
        return self.getEnv(name);
    }

    fn broadcastMcpFn(ctx: ?*const anyopaque, workspace_path: []const u8, msg_type: []const u8, payload_json: []const u8) void {
        const self: *Runtime = @ptrCast(@alignCast(@constCast(ctx.?)));
        self.publishWorkspace(workspace_path, msg_type, payload_json);
    }

    /// The sandbox `mode` actually gets: `.none` when no backend is available.
    pub fn sandboxProfile(self: *Runtime, mode: frames.PermissionMode) sandbox.Profile {
        if (self.sandbox == .unavailable) return .none;
        return sandbox.Profile.forMode(mode);
    }

    pub fn isStopping(self: *Runtime) bool {
        return self.stopping.load(.acquire);
    }

    pub fn publish(self: *Runtime, session_id: []const u8, frame: []const u8) void {
        if (self.publish_fn) |f| f(self.publish_ctx, session_id, frame);
    }

    pub fn publishWorkspace(self: *Runtime, workspace_path: []const u8, msg_type: []const u8, payload_json: []const u8) void {
        const f = self.publish_ws_fn orelse return;
        const frame = frames.formatEnvelope(self.allocator, msg_type, null, 0, payload_json) catch return;
        defer self.allocator.free(frame);
        f(self.publish_ctx, workspace_path, frame);
    }

    pub fn nowMs(self: *Runtime) i64 {
        return std.Io.Clock.real.now(self.io).toMilliseconds();
    }

    pub fn llmSnapshot(self: *Runtime) !LlmSettings {
        self.config_mutex.lockUncancelable(self.io);
        defer self.config_mutex.unlock(self.io);
        return LlmSettings.init(self.allocator, self.llm_settings.config(), self.llm_settings.subagent_model);
    }

    fn configFilePath(self: *Runtime) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}/config.json", .{self.paths.home_dir});
    }

    fn loadPersistedConfig(self: *Runtime) !void {
        const path = self.configFilePath() catch return;
        defer self.allocator.free(path);
        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(64 * 1024)) catch return;
        defer self.allocator.free(raw);
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        const effort = parseReasoningEffort(obj) catch |err| blk: {
            std.log.warn("ignoring invalid reasoning_effort in {s}: {s}", .{ path, @errorName(err) });
            break :blk null;
        };
        const tier = parseTier(obj) catch |err| blk: {
            std.log.warn("ignoring invalid service_tier in {s}: {s}", .{ path, @errorName(err) });
            break :blk null;
        };
        const parsed_provider = parseProvider(obj) catch |err| blk: {
            std.log.warn("ignoring invalid provider in {s}: {s}", .{ path, @errorName(err) });
            break :blk null;
        };
        // Settings saved before the provider field existed belong to Responses.
        const provider = parsed_provider orelse if (obj.contains("base_url") or obj.contains("api_key") or obj.contains("model")) llm.Provider.responses else self.llm_settings.provider;
        const restored = try self.updatedSettings(
            frames.getStringField(obj, "base_url"),
            frames.getStringField(obj, "api_key"),
            frames.getStringField(obj, "model"),
            frames.getStringField(obj, "subagent_model"),
            effort,
            tier,
            provider,
        );
        self.llm_settings.deinit(self.allocator);
        self.llm_settings = restored;
    }

    pub fn parseReasoningEffort(obj: std.json.ObjectMap) !?[]const u8 {
        const value = obj.get("reasoning_effort") orelse return null;
        if (value != .string or trimmedSetting(value.string) == null) return error.InvalidReasoningEffort;
        return value.string;
    }

    pub fn parseTier(obj: std.json.ObjectMap) !?llm.ServiceTier {
        const v = obj.get("service_tier") orelse return null;
        if (v != .string) return error.InvalidServiceTier;
        return std.meta.stringToEnum(llm.ServiceTier, v.string) orelse error.InvalidServiceTier;
    }

    pub fn parseProvider(obj: std.json.ObjectMap) !?llm.Provider {
        const value = obj.get("provider") orelse return null;
        if (value != .string) return error.InvalidProvider;
        return std.meta.stringToEnum(llm.Provider, value.string) orelse error.InvalidProvider;
    }

    fn updatedSettings(self: *Runtime, base_url: ?[]const u8, api_key: ?[]const u8, model: ?[]const u8, subagent_model: ?[]const u8, effort: ?[]const u8, tier: ?llm.ServiceTier, provider: llm.Provider) !LlmSettings {
        const current = self.llm_settings.forProvider(provider, self.environ_map);
        const endpoint = @import("llm/models.zig").Endpoint.select(current, trimmedSetting(base_url), api_key);
        const resolved_sub = if (subagent_model) |s| std.mem.trim(u8, s, " \r\n\t") else self.llm_settings.subagent_model;
        return LlmSettings.init(self.allocator, .{
            .provider = provider,
            .base_url = endpoint.base_url,
            .api_key = api_key orelse endpoint.api_key,
            .model = trimmedSetting(model) orelse current.model,
            .reasoning_effort = effort orelse current.reasoning_effort,
            .tier = tier orelse current.tier,
        }, resolved_sub);
    }

    /// Updates the LLM settings and persists them to `<home>/config.json`
    /// with owner-only permissions (preserving unrelated keys like skills/mcpServers/mcp_trust).
    pub fn updateLlmConfig(self: *Runtime, base_url: ?[]const u8, api_key: ?[]const u8, model: ?[]const u8, effort: ?[]const u8, tier: ?llm.ServiceTier) !void {
        return self.updateProviderConfig(base_url, api_key, model, null, effort, tier, null);
    }

    pub fn updateProviderConfig(self: *Runtime, base_url: ?[]const u8, api_key: ?[]const u8, model: ?[]const u8, subagent_model: ?[]const u8, effort: ?[]const u8, tier: ?llm.ServiceTier, provider: ?llm.Provider) !void {
        const path = try self.configFilePath();
        defer self.allocator.free(path);
        self.config_mutex.lockUncancelable(self.io);
        defer self.config_mutex.unlock(self.io);
        var next = try self.updatedSettings(base_url, if (api_key) |key| std.mem.trim(u8, key, " \r\n\t") else null, model, subagent_model, effort, tier, provider orelse self.llm_settings.provider);
        errdefer next.deinit(self.allocator);
        try patchConfigJson(self.allocator, self.io, path, .fromMode(0o600), next, struct {
            fn mutate(arena: Allocator, root: *std.json.ObjectMap, c: LlmSettings) !void {
                try root.put(arena, "provider", .{ .string = @tagName(c.provider) });
                try root.put(arena, "base_url", .{ .string = try arena.dupe(u8, c.base_url) });
                try root.put(arena, "api_key", .{ .string = try arena.dupe(u8, c.api_key) });
                try root.put(arena, "service_tier", .{ .string = @tagName(c.tier) });
                try root.put(arena, "reasoning_effort", .{ .string = c.reasoning_effort });
                try root.put(arena, "model", .{ .string = try arena.dupe(u8, c.model) });
                try root.put(arena, "subagent_model", .{ .string = try arena.dupe(u8, c.subagent_model) });
            }
        }.mutate);
        self.llm_settings.deinit(self.allocator);
        self.llm_settings = next;
    }

    fn trimmedSetting(value: ?[]const u8) ?[]const u8 {
        const trimmed = std.mem.trim(u8, value orelse return null, " \r\n\t");
        return if (trimmed.len == 0) null else trimmed;
    }

    pub const SkillConfigScope = enum { user, project };
    pub const McpConfigSource = enum { user, project };

    pub fn setSkillVisibilityConfig(
        self: *Runtime,
        scope: SkillConfigScope,
        workspace_path: []const u8,
        pattern: []const u8,
        visibility: []const u8,
    ) !void {
        const path = switch (scope) {
            .user => try self.configFilePath(),
            .project => try std.fmt.allocPrint(self.allocator, "{s}/.pylon/settings.json", .{workspace_path}),
        };
        defer self.allocator.free(path);
        const perms: std.Io.File.Permissions = if (scope == .user) .fromMode(0o600) else .default_file;
        const Ctx = struct { pattern: []const u8, visibility: []const u8 };
        self.config_mutex.lockUncancelable(self.io);
        defer self.config_mutex.unlock(self.io);
        try patchConfigJson(self.allocator, self.io, path, perms, Ctx{
            .pattern = pattern,
            .visibility = visibility,
        }, struct {
            fn mutate(arena: Allocator, root: *std.json.ObjectMap, c: Ctx) !void {
                const skills_obj = try ensureObjectField(arena, root, "skills");
                const vis_obj = try ensureObjectField(arena, skills_obj, "visibility");
                try vis_obj.put(arena, try arena.dupe(u8, c.pattern), .{ .string = try arena.dupe(u8, c.visibility) });
            }
        }.mutate);
    }

    pub fn saveMcpTrust(
        self: *Runtime,
        workspace_path: []const u8,
        server_name: []const u8,
        command: ?[]const u8,
        args: []const []const u8,
        url: ?[]const u8,
    ) !void {
        const path = try self.configFilePath();
        defer self.allocator.free(path);
        const key = try std.fmt.allocPrint(self.allocator, "{s}::{s}", .{ workspace_path, server_name });
        defer self.allocator.free(key);
        const Ctx = struct {
            key: []const u8,
            command: ?[]const u8,
            args: []const []const u8,
            url: ?[]const u8,
            approved_at_ms: i64,
        };
        self.config_mutex.lockUncancelable(self.io);
        defer self.config_mutex.unlock(self.io);
        try patchConfigJson(self.allocator, self.io, path, .fromMode(0o600), Ctx{
            .key = key,
            .command = command,
            .args = args,
            .url = url,
            .approved_at_ms = self.nowMs(),
        }, struct {
            fn mutate(arena: Allocator, root: *std.json.ObjectMap, c: Ctx) !void {
                const trust_obj = try ensureObjectField(arena, root, "mcp_trust");
                var entry: std.json.ObjectMap = .empty;
                if (c.command) |cmd| {
                    try entry.put(arena, "command", .{ .string = try arena.dupe(u8, cmd) });
                    var arr = std.json.Array.init(arena);
                    for (c.args) |a| try arr.append(.{ .string = try arena.dupe(u8, a) });
                    try entry.put(arena, "args", .{ .array = arr });
                }
                if (c.url) |u| {
                    try entry.put(arena, "url", .{ .string = try arena.dupe(u8, u) });
                }
                try entry.put(arena, "approved_at_ms", .{ .integer = c.approved_at_ms });
                try trust_obj.put(arena, try arena.dupe(u8, c.key), .{ .object = entry });
            }
        }.mutate);
    }

    pub fn setMcpServerEnabledConfig(
        self: *Runtime,
        source: McpConfigSource,
        workspace_path: []const u8,
        server_name: []const u8,
        enabled: bool,
    ) !void {
        const path = switch (source) {
            .user => try self.configFilePath(),
            .project => try std.fmt.allocPrint(self.allocator, "{s}/.mcp.json", .{workspace_path}),
        };
        defer self.allocator.free(path);
        const perms: std.Io.File.Permissions = if (source == .user) .fromMode(0o600) else .default_file;
        const Ctx = struct { server_name: []const u8, enabled: bool };
        self.config_mutex.lockUncancelable(self.io);
        defer self.config_mutex.unlock(self.io);
        try patchConfigJson(self.allocator, self.io, path, perms, Ctx{
            .server_name = server_name,
            .enabled = enabled,
        }, struct {
            fn mutate(arena: Allocator, root: *std.json.ObjectMap, c: Ctx) !void {
                const servers_v = root.getPtr("mcpServers") orelse return error.ServerNotFound;
                if (servers_v.* != .object) return error.InvalidConfigJson;
                const srv_v = servers_v.object.getPtr(c.server_name) orelse return error.ServerNotFound;
                if (srv_v.* != .object) return error.InvalidConfigJson;
                try srv_v.object.put(arena, "enabled", .{ .bool = c.enabled });
            }
        }.mutate);
    }

    /// Public view of the config (API key masked).
    pub fn configSnapshotJson(self: *Runtime) ![]u8 {
        var snap = try self.llmSnapshot();
        defer snap.deinit(self.allocator);
        var masked_buf: [32]u8 = undefined;
        const key = snap.api_key;
        const masked: []const u8 = if (key.len == 0)
            ""
        else if (key.len <= 8)
            "****"
        else
            std.fmt.bufPrint(&masked_buf, "{s}...{s}", .{ key[0..3], key[key.len - 4 ..] }) catch "****";
        var o = try frames.JsonObject.init(self.allocator);
        defer o.deinit();
        try o.str("provider", @tagName(snap.provider));
        try o.str("base_url", snap.base_url);
        try o.str("model", snap.model);
        try o.str("subagent_model", snap.subagent_model);
        try o.str("reasoning_effort", snap.reasoning_effort);
        try o.str("service_tier", @tagName(snap.tier));
        try o.boolean("has_api_key", key.len > 0);
        try o.str("api_key_masked", masked);
        return o.finish();
    }
};

fn ensureObjectField(arena: Allocator, parent: *std.json.ObjectMap, key: []const u8) !*std.json.ObjectMap {
    if (parent.getPtr(key)) |ptr| {
        if (ptr.* != .object) return error.InvalidConfigJson;
        return &ptr.object;
    }
    try parent.put(arena, try arena.dupe(u8, key), .{ .object = .empty });
    return &parent.getPtr(key).?.object;
}

/// Atomically reads, mutates, and writes a JSON config file, preserving unrelated keys.
pub fn patchConfigJson(
    allocator: Allocator,
    io: std.Io,
    path: []const u8,
    permissions: std.Io.File.Permissions,
    ctx: anytype,
    comptime mutateFn: fn (arena: Allocator, root: *std.json.ObjectMap, ctx: @TypeOf(ctx)) anyerror!void,
) !void {
    var arena_impl = std.heap.ArenaAllocator.init(allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    var root_obj = blk: {
        const raw = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => break :blk std.json.ObjectMap.empty,
            else => return err,
        };
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch return error.InvalidConfigJson;
        if (parsed != .object) return error.InvalidConfigJson;
        break :blk parsed.object;
    };

    try mutateFn(arena, &root_obj, ctx);

    const out = try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = root_obj }, .{ .whitespace = .indent_2 });
    defer allocator.free(out);
    try atomicWriteFile(allocator, io, path, out, permissions);
}

test "config rejects invalid reasoning effort strings and types" {
    for ([_][]const u8{ "\"\"", "null", "false", "42" }) |value| {
        const a = std.testing.allocator;
        const json = try std.fmt.allocPrint(a, "{{\"reasoning_effort\":{s}}}", .{value});
        defer a.free(json);
        var parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidReasoningEffort, Runtime.parseReasoningEffort(parsed.value.object));
    }
}

test "updateLlmConfig and config mutators preserve unrelated keys in config.json" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp_buf: [128]u8 = undefined;
    const home = try std.fmt.bufPrint(&tmp_buf, "/tmp/pylon_rt_cfg_{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer std.Io.Dir.cwd().deleteTree(io, home) catch {};
    const ws = try std.fmt.allocPrint(a, "{s}/ws", .{home});
    defer a.free(ws);
    try std.Io.Dir.cwd().createDirPath(io, ws);

    const cfg_path = try std.fmt.allocPrint(a, "{s}/config.json", .{home});
    defer a.free(cfg_path);
    try atomicWriteFile(a, io, cfg_path,
        \\{"skills":{"claude_compat":false},"mcpServers":{"sqlite":{"command":"uvx"}}}
    , .fromMode(0o600));

    var rt: Runtime = undefined;
    try rt.init(a, io, .{ .home_dir = home, .workspace = ws, .python_script = "runtime.py" }, .{
        .base_url = "https://api.openai.com/v1",
        .api_key = "sk-old",
        .model = "gpt-5.2-codex",
    });
    defer rt.deinit();

    try std.testing.expectEqualStrings("default", rt.llm_settings.reasoning_effort);
    try rt.updateLlmConfig(null, null, null, "xhigh", .flex);
    try rt.updateLlmConfig(null, "sk-new", "claude-sonnet-4", null, null);
    try rt.updateProviderConfig(null, null, null, "claude-haiku-4-5", null, null, null);
    try rt.setSkillVisibilityConfig(.user, ws, "deploy", "manual");
    try rt.saveMcpTrust(ws, "proj", "node", &.{"srv.js"}, null);
    try rt.setMcpServerEnabledConfig(.user, ws, "sqlite", false);

    const raw = try std.Io.Dir.cwd().readFileAlloc(io, cfg_path, a, .limited(64 * 1024));
    defer a.free(raw);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("sk-new", frames.getStringField(obj, "api_key").?);
    try std.testing.expectEqualStrings("claude-sonnet-4", frames.getStringField(obj, "model").?);
    try std.testing.expectEqualStrings("xhigh", frames.getStringField(obj, "reasoning_effort").?);

    var restored: Runtime = undefined;
    try restored.init(a, io, rt.paths, .{ .base_url = "", .model = "", .api_key = "" });
    defer restored.deinit();
    var snap = try restored.llmSnapshot();
    defer snap.deinit(a);
    try std.testing.expectEqualStrings("xhigh", snap.config().reasoning_effort);
    try std.testing.expectEqualStrings("claude-haiku-4-5", snap.subagent_model);
    const public_json = try restored.configSnapshotJson();
    defer a.free(public_json);
    var public = try std.json.parseFromSlice(std.json.Value, a, public_json, .{});
    defer public.deinit();
    try std.testing.expectEqualStrings("xhigh", frames.getStringField(public.value.object, "reasoning_effort").?);
    try std.testing.expectEqualStrings("claude-haiku-4-5", frames.getStringField(public.value.object, "subagent_model").?);

    try restored.updateProviderConfig(null, null, null, "", null, null, null);
    var cleared = try restored.llmSnapshot();
    defer cleared.deinit(a);
    try std.testing.expectEqualStrings("", cleared.subagent_model);

    const skills = frames.getObjectField(obj, "skills").?;
    try std.testing.expectEqual(false, frames.getBoolField(skills, "claude_compat").?);
    const vis = frames.getObjectField(skills, "visibility").?;
    try std.testing.expectEqualStrings("manual", frames.getStringField(vis, "deploy").?);
    const servers = frames.getObjectField(obj, "mcpServers").?;
    const sqlite = frames.getObjectField(servers, "sqlite").?;
    try std.testing.expectEqual(false, frames.getBoolField(sqlite, "enabled").?);
    const trust = frames.getObjectField(obj, "mcp_trust").?;
    const trust_key = try std.fmt.allocPrint(a, "{s}::proj", .{ws});
    defer a.free(trust_key);
    try std.testing.expect(frames.getObjectField(trust, trust_key) != null);
}

test "Runtime.workspace canonicalizes equivalent workspace paths" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp_buf: [128]u8 = undefined;
    const home = try std.fmt.bufPrint(&tmp_buf, "/tmp/pylon_rt_ws_{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer std.Io.Dir.cwd().deleteTree(io, home) catch {};
    const ws_dir = try std.fmt.allocPrint(a, "{s}/ws", .{home});
    defer a.free(ws_dir);
    try std.Io.Dir.cwd().createDirPath(io, ws_dir);

    var rt: Runtime = undefined;
    try rt.init(a, io, .{ .home_dir = home, .workspace = ws_dir, .python_script = "runtime.py" }, .{ .base_url = "", .api_key = "", .model = "" });
    defer rt.deinit();

    const ws_dot = try std.fmt.allocPrint(a, "{s}/.", .{ws_dir});
    defer a.free(ws_dot);
    const w1 = try rt.workspace(ws_dir);
    const w2 = try rt.workspace(ws_dot);
    try std.testing.expectEqual(w1, w2);
}

test "loadPersistedConfig warns and falls back on invalid provider in config.json" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp_buf: [128]u8 = undefined;
    const home = try std.fmt.bufPrint(&tmp_buf, "/tmp/pylon_rt_badprov_{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer std.Io.Dir.cwd().deleteTree(io, home) catch {};
    const ws = try std.fmt.allocPrint(a, "{s}/ws", .{home});
    defer a.free(ws);
    try std.Io.Dir.cwd().createDirPath(io, ws);

    const cfg_path = try std.fmt.allocPrint(a, "{s}/config.json", .{home});
    defer a.free(cfg_path);
    try atomicWriteFile(a, io, cfg_path, "{\"provider\":\"bogus\",\"model\":\"gpt-5\"}", .fromMode(0o600));

    var rt: Runtime = undefined;
    try rt.init(a, io, .{ .home_dir = home, .workspace = ws, .python_script = "runtime.py" }, .{ .base_url = "", .api_key = "", .model = "" });
    defer rt.deinit();
    var snap = try rt.llmSnapshot();
    defer snap.deinit(a);
    try std.testing.expectEqual(llm.Provider.responses, snap.provider);
    try std.testing.expectEqualStrings("gpt-5", snap.model);
}
