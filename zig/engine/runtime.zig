const std = @import("std");
const frames = @import("../core/protocol/frames.zig");
const llm = @import("llm/responses.zig");
const Transport = @import("../core/protocol/transport.zig").Transport;
const TaskGroup = @import("../core/tasks.zig").TaskGroup;
const SessionStore = @import("session/store.zig").SessionStore;
const atomicWriteFile = @import("../core/fs.zig").atomicWriteFile;
const FileLock = @import("../core/fs.zig").FileLock;
const ownership = @import("session/ownership.zig");
const Session = @import("session/session.zig").Session;
const review = @import("policy/review.zig");
const SessionManager = @import("session/manager.zig").SessionManager;
const ShadowGit = @import("session/shadow_git.zig").ShadowGit;
const HarnessManager = @import("extensibility/harness/harness.zig").HarnessManager;
const McpRegistry = @import("mcp/registry.zig").McpRegistry;
const McpKeyVal = @import("mcp/server_entry.zig").KeyVal;
const Scheduler = @import("session/scheduler.zig").Scheduler;
const Kernel = @import("session/kernel.zig").Kernel;
const sandbox = @import("policy/sandbox/sandbox.zig");

const Allocator = std.mem.Allocator;

pub const Paths = struct {
    home_dir: []const u8,
    temporary_state: ?[]const u8 = null,
    session_dir: ?[]const u8 = null,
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
    bedrock_env: ?*const std.process.Environ.Map = null,
    profile: ?[]u8 = null,
    oauth: bool = false,
    codex: bool = false,
    transport: ?*const std.atomic.Value(Transport) = null,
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
        const profile = if (cfg.profile) |id| try allocator.dupe(u8, id) else null;
        errdefer if (profile) |id| allocator.free(id);
        return .{ .provider = cfg.provider, .bedrock_env = cfg.bedrock_env, .profile = profile, .oauth = cfg.oauth, .codex = cfg.codex, .transport = cfg.transport, .tier = cfg.tier, .base_url = base_url, .api_key = api_key, .model = model, .subagent_model = sub, .reasoning_effort = try allocator.dupe(u8, cfg.reasoning_effort) };
    }

    pub fn providerId(self: *const LlmSettings) []const u8 {
        return self.profile orelse @tagName(self.provider);
    }

    pub fn config(self: *const LlmSettings) llm.Config {
        return .{ .provider = self.provider, .bedrock_env = self.bedrock_env, .profile = self.profile, .oauth = self.oauth, .codex = self.codex, .transport = self.transport, .tier = self.tier, .base_url = self.base_url, .api_key = self.api_key, .model = self.model, .reasoning_effort = self.reasoning_effort };
    }

    pub fn forProvider(self: *const LlmSettings, provider: llm.Provider, env: ?*const std.process.Environ.Map) llm.Config {
        return if (provider == self.provider) self.config() else llm.providerDefaults(provider, env);
    }

    pub fn deinit(self: *LlmSettings, allocator: Allocator) void {
        if (self.profile) |id| allocator.free(id);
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
    inbox_restored: std.atomic.Value(bool),
    path: []u8,
    canonical_path: []u8,
    harness: HarnessManager,
    shadow: ShadowGit,
    mcp: *McpRegistry,
};

pub const Services = struct {
    createKernel: *const fn (*Session) anyerror!Kernel,
    reviewAction: *const fn (*Session, review.Action) anyerror!review.Review,
    finishTurn: *const fn (*Session) void,
};

/// Process-wide shared state. Every subsystem holds a `*Runtime`.
pub const Runtime = struct {
    allocator: Allocator,
    io: std.Io,
    paths: Paths,

    tasks: TaskGroup,
    /// One optional model call per daemon. Any foreground turn preempts it.
    auto_refine_slot: std.atomic.Value(?*llm.Cancel) = .init(null),
    store: SessionStore,
    workspaces: std.ArrayList(*Workspace) = .empty,
    workspace_mutex: std.Io.Mutex = .init,
    factory_mutex: std.Io.Mutex = .init,
    sessions: SessionManager,
    scheduler: Scheduler,
    services: Services,
    /// Detected once at startup (see `main`).
    sandbox: sandbox.Backend = .unavailable,

    stopping: std.atomic.Value(bool) = .init(false),

    publish_ctx: ?*anyopaque = null,
    publish_fn: ?PublishFn = null,
    publish_images_fn: ?*const fn (?*anyopaque, []const u8, []const u8, []const std.json.Value) void = null,
    publish_ws_fn: ?PublishWorkspaceFn = null,

    environ_map: ?*const std.process.Environ.Map = null,
    claude_home: ?[]u8 = null,

    /// Set in a supervised worker. Null means this process owns every root.
    owner_link: ?ownership.Link = null,

    config_mutex: std.Io.Mutex = .init,
    global_rlm_max_depth: ?u32 = null,
    transport: std.atomic.Value(Transport) = .init(.auto),
    llm_settings: LlmSettings,

    /// Initializes in place and takes ownership of the scheduler on success.
    pub fn init(self: *Runtime, allocator: Allocator, io: std.Io, paths: Paths, defaults: llm.Config, services: Services, scheduler: Scheduler) !void {
        const claude_home = if (paths.claude_home) |ch| try allocator.dupe(u8, ch) else null;
        errdefer if (claude_home) |ch| allocator.free(ch);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .paths = paths,
            .tasks = TaskGroup.init(io),
            .store = try SessionStore.initAt(allocator, io, paths.temporary_state orelse paths.home_dir, paths.session_dir),
            .sessions = undefined,
            .scheduler = scheduler,
            .services = services,
            .environ_map = paths.environ_map,
            .claude_home = claude_home,
            .llm_settings = undefined,
        };
        errdefer self.store.deinit();
        var initial = defaults;
        const regional = if (defaults.bedrock_env) |env| try bedrockBase(allocator, env) else null;
        defer if (regional) |url| allocator.free(url);
        if (regional) |url| initial.base_url = url;
        self.llm_settings = try LlmSettings.init(allocator, initial, "");
        errdefer self.llm_settings.deinit(allocator);
        self.sessions = SessionManager.init(self);
        try self.loadPersistedConfig();
        self.loadTransport();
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
        ws.inbox_restored = .init(false);
        ws.path = try a.dupe(u8, path);
        errdefer a.free(ws.path);
        ws.harness = try HarnessManager.init(a, self.io, ws.path, self.paths.home_dir, self.claude_home);
        errdefer ws.harness.deinit();
        ws.shadow = try ShadowGit.init(a, self.io, self.store.home_dir, ws.path);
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

    /// Whether this process may write the journal tree of `root`. A refusal
    /// records the root, so a client command can move to its owner.
    pub fn mayOwn(self: *Runtime, root: []const u8, exclusive: bool) bool {
        const link = self.owner_link orelse return true;
        if (link.claimFn(link.ctx, root, exclusive)) return true;
        ownership.noteRoot(root);
        return false;
    }

    /// Notes a redirect when another worker writes `root` before its
    /// journal exists on disk.
    pub fn noteOwnedElsewhere(self: *Runtime, root: []const u8) void {
        const link = self.owner_link orelse return;
        if (link.elsewhereFn(link.ctx, root)) ownership.noteRoot(root);
    }

    /// Re-reads settings another worker saved.
    pub fn reloadConfig(self: *Runtime) void {
        self.config_mutex.lockUncancelable(self.io);
        self.loadPersistedConfig() catch |err| std.log.warn("cannot reload config.json: {s}", .{@errorName(err)});
        self.config_mutex.unlock(self.io);
        self.loadTransport();
    }

    /// Lets other workers pick up a settings file this one rewrote.
    fn configChanged(self: *Runtime) void {
        if (self.owner_link) |link| link.configChangedFn(link.ctx);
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

    pub fn launchSettings(self: *Runtime, opts: @import("../core/protocol/launch.zig").Options) !LlmSettings {
        return self.providerSettings(opts, true);
    }

    /// Resolve outside the config lock. OAuth may refresh a rotating token.
    /// The API Config editor keeps its separate, non-OAuth backing settings.
    pub fn providerSettings(self: *Runtime, opts: @import("../core/protocol/launch.zig").Options, for_request: bool) !LlmSettings {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const store = @import("../core/provider_auth.zig").Store{ .a = arena.allocator(), .io = self.io, .home = self.paths.home_dir };
        const credential = try store.resolve(opts.provider, for_request and opts.api_key == null and !opts.offline);
        const tier = if (opts.service_tier) |t| std.meta.stringToEnum(llm.ServiceTier, t) orelse return error.InvalidServiceTier else null;
        self.config_mutex.lockUncancelable(self.io);
        defer self.config_mutex.unlock(self.io);
        if (credential) |selected| {
            const c = selected.credential;
            var config = self.llm_settings.forProvider(c.provider, self.environ_map);
            config.profile = selected.id;
            config.tier = tier orelse config.tier;
            config.base_url = c.base_url;
            config.bedrock_env = null;
            config.api_key = opts.api_key orelse c.grant.access;
            if (for_request and config.api_key.len == 0 and opts.api_key == null) return error.OAuthExpired;
            config.oauth = c.type == .oauth and opts.api_key == null;
            config.codex = c.transport == .codex;
            config.transport = &self.transport;
            config.model = opts.model orelse c.model orelse config.model;
            config.reasoning_effort = opts.thinking orelse config.reasoning_effort;
            return LlmSettings.init(self.allocator, config, self.llm_settings.subagent_model);
        }
        const provider = if (opts.provider) |name| std.meta.stringToEnum(llm.Provider, name) orelse return error.InvalidProvider else self.llm_settings.provider;
        return self.updatedSettings(null, opts.api_key, opts.model, null, opts.thinking, tier, provider);
    }

    pub fn llmSnapshot(self: *Runtime) !LlmSettings {
        self.config_mutex.lockUncancelable(self.io);
        defer self.config_mutex.unlock(self.io);
        return LlmSettings.init(self.allocator, self.llm_settings.config(), self.llm_settings.subagent_model);
    }

    fn loadTransport(self: *Runtime) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const path = std.fs.path.join(a, &.{ self.paths.home_dir, "settings.json" }) catch return;
        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(1024 * 1024)) catch return;
        const root = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch return;
        if (root != .object) return;
        const name = frames.getStringField(root.object, "transport") orelse return;
        self.transport.store(std.meta.stringToEnum(Transport, name) orelse return, .release);
    }

    pub fn saveTransport(self: *Runtime, mode: Transport) !void {
        const path = try std.fs.path.join(self.allocator, &.{ self.paths.home_dir, "settings.json" });
        defer self.allocator.free(path);
        self.config_mutex.lockUncancelable(self.io);
        defer self.config_mutex.unlock(self.io);
        try patchConfigJson(self.allocator, self.io, path, .fromMode(0o600), mode, struct {
            fn mutate(a: Allocator, root: *std.json.ObjectMap, value: Transport) !void {
                try root.put(a, "transport", .{ .string = @tagName(value) });
            }
        }.mutate);
        self.configChanged();
        self.transport.store(mode, .release);
    }

    fn configFilePath(self: *Runtime) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}/config.json", .{self.paths.home_dir});
    }

    pub fn globalRlmMaxDepth(self: *Runtime) ?u32 {
        self.config_mutex.lockUncancelable(self.io);
        defer self.config_mutex.unlock(self.io);
        return self.global_rlm_max_depth;
    }

    pub fn saveRlmMaxDepth(self: *Runtime, depth: u32) !void {
        const path = try self.configFilePath();
        defer self.allocator.free(path);
        self.config_mutex.lockUncancelable(self.io);
        defer self.config_mutex.unlock(self.io);
        try patchConfigJson(self.allocator, self.io, path, .fromMode(0o600), depth, struct {
            fn mutate(arena: Allocator, root: *std.json.ObjectMap, value: u32) !void {
                try root.put(arena, "rlm_max_depth", .{ .integer = value });
            }
        }.mutate);
        self.configChanged();
        self.global_rlm_max_depth = depth;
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
        if (frames.getIntField(obj, "rlm_max_depth")) |depth| {
            self.global_rlm_max_depth = std.math.cast(u32, depth);
        }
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

    fn bedrockBase(a: Allocator, env: ?*const std.process.Environ.Map) ![]const u8 {
        if (env) |map| if (map.get("AWS_ENDPOINT_URL_BEDROCK_RUNTIME")) |base| {
            if (base.len != 0) return a.dupe(u8, std.mem.trimEnd(u8, base, "/"));
        };
        return @import("llm/bedrock_auth.zig").endpoint(a, env);
    }

    fn updatedSettings(self: *Runtime, base_url: ?[]const u8, api_key: ?[]const u8, model: ?[]const u8, subagent_model: ?[]const u8, effort: ?[]const u8, tier: ?llm.ServiceTier, provider: llm.Provider) !LlmSettings {
        var current = self.llm_settings.forProvider(provider, self.environ_map);
        const regional = if (provider == .bedrock) try bedrockBase(self.allocator, self.environ_map) else null;
        defer if (regional) |url| self.allocator.free(url);
        if (regional) |url| {
            if (self.llm_settings.provider != provider) current.base_url = url;
        }
        const endpoint = @import("llm/models.zig").Endpoint.select(current, trimmedSetting(base_url), api_key);
        const resolved_sub = if (subagent_model) |s| std.mem.trim(u8, s, " \r\n\t") else self.llm_settings.subagent_model;
        return LlmSettings.init(self.allocator, .{
            .transport = &self.transport,
            .provider = provider,
            .base_url = endpoint.base_url,
            .bedrock_env = if (regional != null and std.mem.eql(u8, regional.?, endpoint.base_url)) self.environ_map else null,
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
        self.configChanged();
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
        self.configChanged();
    }

    pub fn saveMcpTrust(
        self: *Runtime,
        workspace_path: []const u8,
        server_name: []const u8,
        command: ?[]const u8,
        args: []const []const u8,
        env: []const McpKeyVal,
        cwd: ?[]const u8,
        url: ?[]const u8,
        headers: []const McpKeyVal,
    ) !void {
        const path = try self.configFilePath();
        defer self.allocator.free(path);
        const key = try std.fmt.allocPrint(self.allocator, "{s}::{s}", .{ workspace_path, server_name });
        defer self.allocator.free(key);
        const Ctx = struct {
            key: []const u8,
            command: ?[]const u8,
            args: []const []const u8,
            env: []const McpKeyVal,
            cwd: ?[]const u8,
            url: ?[]const u8,
            headers: []const McpKeyVal,
            approved_at_ms: i64,
        };
        self.config_mutex.lockUncancelable(self.io);
        defer self.config_mutex.unlock(self.io);
        try patchConfigJson(self.allocator, self.io, path, .fromMode(0o600), Ctx{
            .key = key,
            .command = command,
            .args = args,
            .env = env,
            .cwd = cwd,
            .url = url,
            .headers = headers,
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
                    if (c.cwd) |dir| try entry.put(arena, "cwd", .{ .string = try arena.dupe(u8, dir) });
                    if (c.env.len > 0) {
                        var env_obj: std.json.ObjectMap = .empty;
                        for (c.env) |kv| try env_obj.put(arena, try arena.dupe(u8, kv.key), .{ .string = try arena.dupe(u8, kv.value) });
                        try entry.put(arena, "env", .{ .object = env_obj });
                    }
                }
                if (c.url) |u| {
                    try entry.put(arena, "url", .{ .string = try arena.dupe(u8, u) });
                    if (c.headers.len > 0) {
                        var hdr_obj: std.json.ObjectMap = .empty;
                        for (c.headers) |kv| try hdr_obj.put(arena, try arena.dupe(u8, kv.key), .{ .string = try arena.dupe(u8, kv.value) });
                        try entry.put(arena, "headers", .{ .object = hdr_obj });
                    }
                }
                try entry.put(arena, "approved_at_ms", .{ .integer = c.approved_at_ms });
                try trust_obj.put(arena, try arena.dupe(u8, c.key), .{ .object = entry });
            }
        }.mutate);
        self.configChanged();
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
        self.configChanged();
    }

    /// Public view of the config (API key masked).
    pub fn configSnapshotJson(self: *Runtime) ![]u8 {
        return self.providerSnapshotJson(null);
    }

    pub fn providerSnapshotJson(self: *Runtime, options: ?@import("../core/protocol/launch.zig").Options) ![]u8 {
        var snap = if (options) |opts| try self.providerSettings(opts, false) else try self.llmSnapshot();
        defer snap.deinit(self.allocator);
        var masked_buf: [32]u8 = undefined;
        const key = snap.api_key;
        const scoped = if (options) |opts| snap.profile != null or opts.provider != null or opts.model != null or opts.thinking != null or opts.api_key != null or opts.service_tier != null else false;
        const masked: []const u8 = if (key.len == 0)
            ""
        else if (key.len <= 8 or scoped)
            "****"
        else
            std.fmt.bufPrint(&masked_buf, "{s}...{s}", .{ key[0..3], key[key.len - 4 ..] }) catch "****";
        var o = try frames.JsonObject.init(self.allocator);
        defer o.deinit();
        if (scoped) {
            try o.boolean("session_only", true);
            try o.str("provider_id", snap.providerId());
            if (options.?.api_key != null) try o.boolean("launch_key", true);
        }
        try o.str("provider", @tagName(snap.provider));
        try o.str("base_url", snap.base_url);
        try o.str("model", snap.model);
        try o.str("subagent_model", snap.subagent_model);
        try o.str("reasoning_effort", snap.reasoning_effort);
        try o.str("service_tier", @tagName(snap.tier));
        try o.boolean("has_api_key", snap.config().hasCredential());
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
    const lock = try FileLock.acquire(allocator, io, path);
    defer lock.unlock(io);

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
