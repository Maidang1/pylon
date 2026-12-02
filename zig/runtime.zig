const std = @import("std");
const frames = @import("protocol/frames.zig");
const llm = @import("llm/responses.zig");
const TaskGroup = @import("util/tasks.zig").TaskGroup;
const SessionStore = @import("session/store.zig").SessionStore;
const atomicWriteFile = @import("session/store.zig").atomicWriteFile;
const SessionManager = @import("session/manager.zig").SessionManager;
const ShadowGit = @import("session/shadow_git.zig").ShadowGit;
const HarnessManager = @import("harness/harness.zig").HarnessManager;
const RlmScheduler = @import("rlm/scheduler.zig").RlmScheduler;
const sandbox = @import("sandbox/sandbox.zig");

const Allocator = std.mem.Allocator;

pub const Paths = struct {
    home_dir: []const u8,
    workspace: []const u8,
    python_script: []const u8,
};

/// Delivers a frame to clients subscribed to `session_id` (the daemon hub).
/// Must not block on network I/O.
pub const PublishFn = *const fn (ctx: ?*anyopaque, session_id: []const u8, frame: []const u8) void;

/// Owned snapshot of the LLM settings, safe to use outside the config lock.
pub const LlmSettings = struct {
    base_url: []u8,
    api_key: []u8,
    model: []u8,

    pub fn config(self: *const LlmSettings) llm.Config {
        return .{ .base_url = self.base_url, .api_key = self.api_key, .model = self.model };
    }

    pub fn deinit(self: *LlmSettings, allocator: Allocator) void {
        allocator.free(self.base_url);
        allocator.free(self.api_key);
        allocator.free(self.model);
        self.* = undefined;
    }
};

/// Project resources shared by sessions in the same workspace.
pub const Workspace = struct {
    path: []u8,
    harness: HarnessManager,
    shadow: ShadowGit,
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

    config_mutex: std.Io.Mutex = .init,
    llm_settings: LlmSettings,

    /// Initializes in place (subsystems keep pointers back to the runtime).
    pub fn init(self: *Runtime, allocator: Allocator, io: std.Io, paths: Paths, defaults: llm.Config) !void {
        self.* = .{
            .allocator = allocator,
            .io = io,
            .paths = paths,
            .tasks = TaskGroup.init(io),
            .store = try SessionStore.init(allocator, io, paths.home_dir),
            .sessions = undefined,
            .scheduler = undefined,
            .llm_settings = undefined,
        };
        errdefer self.store.deinit();
        self.llm_settings = .{
            .base_url = try allocator.dupe(u8, defaults.base_url),
            .api_key = try allocator.dupe(u8, defaults.api_key),
            .model = try allocator.dupe(u8, defaults.model),
        };
        errdefer self.llm_settings.deinit(allocator);
        self.scheduler = RlmScheduler.init(self);
        self.sessions = SessionManager.init(self);
        self.loadPersistedConfig();
    }

    /// Stops all work, waits for every tracked thread, then frees state.
    pub fn deinit(self: *Runtime) void {
        self.stopping.store(true, .release);
        self.tasks.close();
        self.sessions.interruptAll();
        self.scheduler.killAll();
        // Kernel reader threads only exit once their processes are gone.
        self.sessions.stopKernels();
        self.tasks.wait();
        self.sessions.deinit();
        self.scheduler.deinit();
        for (self.workspaces.items) |ws| {
            ws.harness.deinit();
            ws.shadow.deinit();
            self.allocator.free(ws.path);
            self.allocator.destroy(ws);
        }
        self.workspaces.deinit(self.allocator);
        self.store.deinit();
        self.llm_settings.deinit(self.allocator);
    }

    pub fn workspace(self: *Runtime, path: []const u8) !*Workspace {
        self.workspace_mutex.lockUncancelable(self.io);
        defer self.workspace_mutex.unlock(self.io);
        for (self.workspaces.items) |ws| {
            if (std.mem.eql(u8, path, ws.path)) return ws;
        }
        const a = self.allocator;
        const ws = try a.create(Workspace);
        errdefer a.destroy(ws);
        ws.path = try a.dupe(u8, path);
        errdefer a.free(ws.path);
        ws.harness = try HarnessManager.init(a, self.io, path, self.paths.home_dir);
        errdefer ws.harness.deinit();
        ws.shadow = try ShadowGit.init(a, self.io, self.paths.home_dir, ws.path);
        errdefer ws.shadow.deinit();
        try self.workspaces.append(a, ws);
        return ws;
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

    pub fn nowMs(self: *Runtime) i64 {
        return std.Io.Clock.real.now(self.io).toMilliseconds();
    }

    pub fn llmSnapshot(self: *Runtime) !LlmSettings {
        self.config_mutex.lockUncancelable(self.io);
        defer self.config_mutex.unlock(self.io);
        const s = &self.llm_settings;
        const base_url = try self.allocator.dupe(u8, s.base_url);
        errdefer self.allocator.free(base_url);
        const api_key = try self.allocator.dupe(u8, s.api_key);
        errdefer self.allocator.free(api_key);
        return .{ .base_url = base_url, .api_key = api_key, .model = try self.allocator.dupe(u8, s.model) };
    }

    fn configFilePath(self: *Runtime) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}/config.json", .{self.paths.home_dir});
    }

    fn loadPersistedConfig(self: *Runtime) void {
        const path = self.configFilePath() catch return;
        defer self.allocator.free(path);
        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(64 * 1024)) catch return;
        defer self.allocator.free(raw);
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        self.setLlmMemory(
            frames.getStringField(obj, "base_url"),
            frames.getStringField(obj, "api_key"),
            frames.getStringField(obj, "model"),
        );
    }

    fn replaceField(self: *Runtime, slot: *[]u8, value: ?[]const u8) void {
        const v = std.mem.trim(u8, value orelse return, " \r\n\t");
        if (v.len == 0) return;
        const dup = self.allocator.dupe(u8, v) catch return;
        self.allocator.free(slot.*);
        slot.* = dup;
    }

    fn setLlmMemory(self: *Runtime, base_url: ?[]const u8, api_key: ?[]const u8, model: ?[]const u8) void {
        self.config_mutex.lockUncancelable(self.io);
        defer self.config_mutex.unlock(self.io);
        self.replaceField(&self.llm_settings.base_url, base_url);
        self.replaceField(&self.llm_settings.api_key, api_key);
        self.replaceField(&self.llm_settings.model, model);
    }

    /// Updates the LLM settings and persists them to `<home>/config.json`
    /// with owner-only permissions (it holds the API key).
    pub fn updateLlmConfig(self: *Runtime, base_url: ?[]const u8, api_key: ?[]const u8, model: ?[]const u8) !void {
        self.setLlmMemory(base_url, api_key, model);
        var snap = try self.llmSnapshot();
        defer snap.deinit(self.allocator);
        var o = try frames.JsonObject.init(self.allocator);
        defer o.deinit();
        try o.str("base_url", snap.base_url);
        try o.str("api_key", snap.api_key);
        try o.str("model", snap.model);
        const json = try o.finish();
        defer self.allocator.free(json);
        const path = try self.configFilePath();
        defer self.allocator.free(path);
        try atomicWriteFile(self.allocator, self.io, path, json, .fromMode(0o600));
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
        try o.str("base_url", snap.base_url);
        try o.str("model", snap.model);
        try o.boolean("has_api_key", key.len > 0);
        try o.str("api_key_masked", masked);
        return o.finish();
    }
};
