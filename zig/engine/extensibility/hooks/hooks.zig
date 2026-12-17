const std = @import("std");
const frames = @import("../../../core/protocol/frames.zig");
const shell = @import("../../../core/process.zig");
const plugins = @import("../plugins/store.zig");
const sandbox = @import("../../policy/sandbox/sandbox.zig");
const file_watch = @import("../../../core/file_watch.zig");

const Allocator = std.mem.Allocator;
const cwd = std.Io.Dir.cwd();

pub const MAX_CONFIG_BYTES = 1024 * 1024;
pub const MAX_STDIN_BYTES = 48 * 1024;
pub const MAX_FIELD_STRING_BYTES = 12 * 1024;
pub const DEFAULT_TIMEOUT_S: u64 = 60;

pub const Event = @import("../../../core/protocol/hook_inspection.zig").Event;

pub const HookSource = enum {
    user_config,
    user_hooks,
    claude_user,
    plugin_user,
    project_pylon,
    claude_project,
    claude_project_local,
    plugin_project,

    pub fn toString(self: HookSource) []const u8 {
        return @tagName(self);
    }
};

pub const HookDef = struct {
    event: Event,
    matcher: []u8,
    command: []u8,
    timeout_s: u64 = DEFAULT_TIMEOUT_S,
    source: HookSource,
    source_path: []u8,
    plugin_name: ?[]u8 = null,
    plugin_root: ?[]u8 = null,

    pub fn deinit(self: *HookDef, a: Allocator) void {
        a.free(self.matcher);
        a.free(self.command);
        a.free(self.source_path);
        if (self.plugin_name) |v| a.free(v);
        if (self.plugin_root) |v| a.free(v);
        self.* = undefined;
    }
};

pub const DiscoveryResult = struct {
    hooks: std.ArrayList(HookDef) = .empty,
    diagnostics: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *DiscoveryResult, a: Allocator) void {
        for (self.hooks.items) |*h| h.deinit(a);
        self.hooks.deinit(a);
        for (self.diagnostics.items) |d| a.free(d);
        self.diagnostics.deinit(a);
        self.* = undefined;
    }
};

pub const Decision = enum { allow, block };

pub const HookRun = struct {
    event: Event,
    matcher: []u8,
    command: []u8,
    source: HookSource,
    plugin_name: ?[]u8 = null,
    exit_code: i64,
    timed_out: bool = false,
    duration_ms: i64 = 0,
    decision: Decision = .allow,
    reason: []u8,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: *HookRun, a: Allocator) void {
        a.free(self.matcher);
        a.free(self.command);
        if (self.plugin_name) |p| a.free(p);
        a.free(self.reason);
        a.free(self.stdout);
        a.free(self.stderr);
        self.* = undefined;
    }
};

pub const RunOutcome = struct {
    decision: Decision = .allow,
    reason: []u8,
    additional_context: []u8,
    updated_input_json: ?[]u8 = null,
    runs: std.ArrayList(HookRun) = .empty,
    diagnostics: std.ArrayList([]u8) = .empty,

    pub fn initEmpty(a: Allocator) !RunOutcome {
        return .{
            .reason = try a.dupe(u8, ""),
            .additional_context = try a.dupe(u8, ""),
        };
    }

    pub fn deinit(self: *RunOutcome, a: Allocator) void {
        a.free(self.reason);
        a.free(self.additional_context);
        if (self.updated_input_json) |u| a.free(u);
        for (self.runs.items) |*r| r.deinit(a);
        self.runs.deinit(a);
        for (self.diagnostics.items) |d| a.free(d);
        self.diagnostics.deinit(a);
        self.* = undefined;
    }
};

pub const RunContext = struct {
    workspace: []const u8,
    home_dir: []const u8,
    claude_home: ?[]const u8 = null,
    session_id: []const u8,
    base_env: ?*const std.process.Environ.Map = null,
    token: ?*shell.CancelToken = null,
    /// Project-scoped hook configs are workspace-writable, so they run under
    /// the same sandbox profile as the session's kernel.
    sandbox: ?SandboxScope = null,

    pub const SandboxScope = struct {
        backend: sandbox.Backend,
        profile: sandbox.Profile,
    };
};

fn readClaudeCompatFlag(a: Allocator, io: std.Io, path: []const u8) ?bool {
    const raw = cwd.readFileAlloc(io, path, a, .limited(MAX_CONFIG_BYTES)) catch return null;
    defer a.free(raw);
    var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const skills_obj = frames.getObjectField(parsed.value.object, "skills") orelse return null;
    return frames.getBoolField(skills_obj, "claude_compat");
}

pub fn resolveClaudeCompat(a: Allocator, io: std.Io, workspace: []const u8, home_dir: []const u8) bool {
    const proj_cfg = std.fs.path.join(a, &.{ workspace, ".pylon", "settings.json" }) catch return true;
    defer a.free(proj_cfg);
    if (readClaudeCompatFlag(a, io, proj_cfg)) |v| return v;

    const user_cfg = std.fs.path.join(a, &.{ home_dir, "config.json" }) catch return true;
    defer a.free(user_cfg);
    if (readClaudeCompatFlag(a, io, user_cfg)) |v| return v;

    return true;
}

fn isProjectSource(source: HookSource) bool {
    return switch (source) {
        .project_pylon, .claude_project, .claude_project_local, .plugin_project => true,
        else => false,
    };
}

fn appendCommandHook(
    a: Allocator,
    res: *DiscoveryResult,
    event: Event,
    matcher: []const u8,
    entry: std.json.ObjectMap,
    source: HookSource,
    source_path: []const u8,
    plugin_name: ?[]const u8,
    plugin_root: ?[]const u8,
) !void {
    const hook_type = frames.getStringField(entry, "type") orelse "command";
    if (!std.mem.eql(u8, hook_type, "command")) {
        try res.diagnostics.append(a, try std.fmt.allocPrint(a, "Unsupported hook type '{s}' in {s}; skipped.", .{ hook_type, source_path }));
        return;
    }
    const raw_cmd = frames.getStringField(entry, "command") orelse {
        try res.diagnostics.append(a, try std.fmt.allocPrint(a, "Hook entry missing 'command' in {s}; skipped.", .{source_path}));
        return;
    };
    const trimmed_cmd = std.mem.trim(u8, raw_cmd, " \r\n\t");
    if (trimmed_cmd.len == 0) return;

    const raw_timeout = frames.getIntField(entry, "timeout") orelse @as(i64, @intCast(DEFAULT_TIMEOUT_S));
    const timeout_s: u64 = @intCast(std.math.clamp(raw_timeout, 1, 600));

    const m_dup = try a.dupe(u8, matcher);
    errdefer a.free(m_dup);
    const c_dup = try a.dupe(u8, trimmed_cmd);
    errdefer a.free(c_dup);
    const sp_dup = try a.dupe(u8, source_path);
    errdefer a.free(sp_dup);
    const pn_dup = if (plugin_name) |p| try a.dupe(u8, p) else null;
    errdefer if (pn_dup) |p| a.free(p);
    const pr_dup = if (plugin_root) |p| try a.dupe(u8, p) else null;
    errdefer if (pr_dup) |p| a.free(p);

    try res.hooks.append(a, .{
        .event = event,
        .matcher = m_dup,
        .command = c_dup,
        .timeout_s = timeout_s,
        .source = source,
        .source_path = sp_dup,
        .plugin_name = pn_dup,
        .plugin_root = pr_dup,
    });
}

fn parseHooksObject(
    a: Allocator,
    res: *DiscoveryResult,
    hooks_obj: std.json.ObjectMap,
    source: HookSource,
    source_path: []const u8,
    plugin_name: ?[]const u8,
    plugin_root: ?[]const u8,
) !void {
    var it = hooks_obj.iterator();
    while (it.next()) |kv| {
        const event = Event.fromString(kv.key_ptr.*) orelse {
            try res.diagnostics.append(a, try std.fmt.allocPrint(a, "Unknown hook event '{s}' in {s}; skipped.", .{ kv.key_ptr.*, source_path }));
            continue;
        };
        if (kv.value_ptr.* != .array) {
            try res.diagnostics.append(a, try std.fmt.allocPrint(a, "Invalid hook list for '{s}' in {s}; expected array.", .{ kv.key_ptr.*, source_path }));
            continue;
        }
        for (kv.value_ptr.array.items) |group_val| {
            if (group_val != .object) continue;
            const group = group_val.object;
            const matcher = frames.getStringField(group, "matcher") orelse "";
            if (group.get("hooks")) |inner| {
                if (inner != .array) continue;
                for (inner.array.items) |item_val| {
                    if (item_val != .object) continue;
                    try appendCommandHook(a, res, event, matcher, item_val.object, source, source_path, plugin_name, plugin_root);
                }
            } else if (group.get("command") != null) {
                try appendCommandHook(a, res, event, matcher, group, source, source_path, plugin_name, plugin_root);
            }
        }
    }
}

fn loadHooksFile(
    a: Allocator,
    io: std.Io,
    res: *DiscoveryResult,
    path: []const u8,
    allow_top_level: bool,
    source: HookSource,
    plugin_name: ?[]const u8,
    plugin_root: ?[]const u8,
) !void {
    const raw = cwd.readFileAlloc(io, path, a, .limited(MAX_CONFIG_BYTES)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => {
            try res.diagnostics.append(a, try std.fmt.allocPrint(a, "Failed to read hooks from {s}: {s}", .{ path, @errorName(err) }));
            return;
        },
    };
    defer a.free(raw);

    var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch {
        try res.diagnostics.append(a, try std.fmt.allocPrint(a, "Invalid JSON in {s}; hooks ignored.", .{path}));
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        try res.diagnostics.append(a, try std.fmt.allocPrint(a, "Invalid {s} (expected JSON object); hooks ignored.", .{path}));
        return;
    }

    if (parsed.value.object.get("hooks")) |hv| {
        if (hv != .object) {
            try res.diagnostics.append(a, try std.fmt.allocPrint(a, "Invalid 'hooks' in {s} (expected object); ignored.", .{path}));
            return;
        }
        try parseHooksObject(a, res, hv.object, source, path, plugin_name, plugin_root);
    } else if (allow_top_level) {
        try parseHooksObject(a, res, parsed.value.object, source, path, plugin_name, plugin_root);
    }
}

fn loadPluginHooks(a: Allocator, io: std.Io, res: *DiscoveryResult, p: *const plugins.InstalledPlugin) !void {
    const src: HookSource = switch (p.scope) {
        .user => .plugin_user,
        .project => .plugin_project,
    };
    const hooks_file = try std.fs.path.join(a, &.{ p.root_dir, p.manifest.hooks_path });
    defer a.free(hooks_file);
    try loadHooksFile(a, io, res, hooks_file, true, src, p.name, p.root_dir);

    if (p.manifest.has_inline_hooks) {
        try loadHooksFile(a, io, res, p.manifest.manifest_path, false, src, p.name, p.root_dir);
    }
}

const cache_a = std.heap.smp_allocator;
var hooks_cache_mutex: std.Io.Mutex = .init;
var hooks_cache: ?CachedHooks = null;

const CachedHooks = struct {
    workspace: []u8,
    home_dir: []u8,
    claude_home: ?[]u8,
    claude_compat: bool,
    watch: file_watch.List,
    hooks: std.ArrayList(HookDef) = .empty,
    diagnostics: std.ArrayList([]u8) = .empty,

    fn deinit(self: *CachedHooks) void {
        cache_a.free(self.workspace);
        cache_a.free(self.home_dir);
        if (self.claude_home) |ch| cache_a.free(ch);
        for (self.hooks.items) |*h| h.deinit(cache_a);
        self.hooks.deinit(cache_a);
        for (self.diagnostics.items) |d| cache_a.free(d);
        self.diagnostics.deinit(cache_a);
        self.watch.deinit();
        self.* = undefined;
    }
};

fn cloneHookDef(a: Allocator, h: HookDef) !HookDef {
    const matcher = try a.dupe(u8, h.matcher);
    errdefer a.free(matcher);
    const command = try a.dupe(u8, h.command);
    errdefer a.free(command);
    const source_path = try a.dupe(u8, h.source_path);
    errdefer a.free(source_path);
    const plugin_name: ?[]u8 = if (h.plugin_name) |v| try a.dupe(u8, v) else null;
    errdefer if (plugin_name) |v| a.free(v);
    const plugin_root: ?[]u8 = if (h.plugin_root) |v| try a.dupe(u8, v) else null;
    return .{
        .event = h.event,
        .matcher = matcher,
        .command = command,
        .timeout_s = h.timeout_s,
        .source = h.source,
        .source_path = source_path,
        .plugin_name = plugin_name,
        .plugin_root = plugin_root,
    };
}

fn cloneCached(a: Allocator, cached: *const CachedHooks) !DiscoveryResult {
    var res: DiscoveryResult = .{};
    errdefer res.deinit(a);
    try res.hooks.ensureTotalCapacity(a, cached.hooks.items.len);
    for (cached.hooks.items) |h| res.hooks.appendAssumeCapacity(try cloneHookDef(a, h));
    try res.diagnostics.ensureTotalCapacity(a, cached.diagnostics.items.len);
    for (cached.diagnostics.items) |d| res.diagnostics.appendAssumeCapacity(try a.dupe(u8, d));
    return res;
}

fn storeCached(
    watch: *const file_watch.List,
    workspace: []const u8,
    home_dir: []const u8,
    claude_home: ?[]const u8,
    claude_compat: bool,
    res: *const DiscoveryResult,
) !void {
    const ws = try cache_a.dupe(u8, workspace);
    errdefer cache_a.free(ws);
    const hm = try cache_a.dupe(u8, home_dir);
    errdefer cache_a.free(hm);
    const ch: ?[]u8 = if (claude_home) |value| try cache_a.dupe(u8, value) else null;
    errdefer if (ch) |value| cache_a.free(value);
    var entry: CachedHooks = .{
        .workspace = ws,
        .home_dir = hm,
        .claude_home = ch,
        .claude_compat = claude_compat,
        .watch = file_watch.List.init(cache_a),
    };
    errdefer entry.deinit();
    try entry.watch.entries.ensureTotalCapacity(cache_a, watch.entries.items.len);
    for (watch.entries.items) |w| {
        entry.watch.entries.appendAssumeCapacity(.{ .path = try cache_a.dupe(u8, w.path), .exists = w.exists, .inode = w.inode, .size = w.size, .mtime_ns = w.mtime_ns });
    }
    try entry.hooks.ensureTotalCapacity(cache_a, res.hooks.items.len);
    for (res.hooks.items) |h| entry.hooks.appendAssumeCapacity(try cloneHookDef(cache_a, h));
    try entry.diagnostics.ensureTotalCapacity(cache_a, res.diagnostics.items.len);
    for (res.diagnostics.items) |d| entry.diagnostics.appendAssumeCapacity(try cache_a.dupe(u8, d));
    hooks_cache = entry;
}

fn addWatchPath(watch: *file_watch.List, a: Allocator, parts: []const []const u8) !void {
    const path = try std.fs.path.join(a, parts);
    defer a.free(path);
    try watch.add(path);
}

fn addFixedWatchPaths(
    watch: *file_watch.List,
    a: Allocator,
    workspace: []const u8,
    home_dir: []const u8,
    claude_home: ?[]const u8,
    claude_compat: bool,
) !void {
    try addWatchPath(watch, a, &.{ home_dir, "config.json" });
    try addWatchPath(watch, a, &.{ home_dir, "hooks.json" });
    try addWatchPath(watch, a, &.{ workspace, ".pylon", "settings.json" });
    if (claude_compat) {
        if (claude_home) |ch| try addWatchPath(watch, a, &.{ ch, "settings.json" });
        try addWatchPath(watch, a, &.{ workspace, ".claude", "settings.json" });
        try addWatchPath(watch, a, &.{ workspace, ".claude", "settings.local.json" });
    }
    const user_registry = try plugins.registryPath(a, .user, workspace, home_dir);
    defer a.free(user_registry);
    try watch.add(user_registry);
    const project_registry = try plugins.registryPath(a, .project, workspace, home_dir);
    defer a.free(project_registry);
    try watch.add(project_registry);
}

fn sameOptional(lhs: ?[]const u8, rhs: ?[]const u8) bool {
    if (lhs == null or rhs == null) return lhs == null and rhs == null;
    return std.mem.eql(u8, lhs.?, rhs.?);
}

fn discoverUncached(
    a: Allocator,
    io: std.Io,
    workspace: []const u8,
    home_dir: []const u8,
    claude_home: ?[]const u8,
    claude_compat: bool,
    watch: *file_watch.List,
) !DiscoveryResult {
    var res: DiscoveryResult = .{};
    errdefer res.deinit(a);

    var plug_disc = try plugins.discoverInstalled(a, io, workspace, home_dir);
    defer plug_disc.deinit(a);
    for (plug_disc.diagnostics.items) |d| {
        try res.diagnostics.append(a, try a.dupe(u8, d));
    }
    for (plug_disc.plugins.items) |*p| {
        try watch.add(p.manifest.manifest_path);
        if (p.manifest.hooks_path.len > 0) {
            const hooks_file = try std.fs.path.join(a, &.{ p.root_dir, p.manifest.hooks_path });
            defer a.free(hooks_file);
            try watch.add(hooks_file);
        }
    }

    // 1. User Pylon configs
    {
        const user_cfg = try std.fs.path.join(a, &.{ home_dir, "config.json" });
        defer a.free(user_cfg);
        try loadHooksFile(a, io, &res, user_cfg, false, .user_config, null, null);

        const user_hooks = try std.fs.path.join(a, &.{ home_dir, "hooks.json" });
        defer a.free(user_hooks);
        try loadHooksFile(a, io, &res, user_hooks, true, .user_hooks, null, null);
    }

    // 2. User Claude compat config
    if (claude_compat) {
        if (claude_home) |ch| {
            const claude_user_cfg = try std.fs.path.join(a, &.{ ch, "settings.json" });
            defer a.free(claude_user_cfg);
            try loadHooksFile(a, io, &res, claude_user_cfg, false, .claude_user, null, null);
        }
    }

    // 3. Enabled user plugins
    for (plug_disc.plugins.items) |*p| {
        if (p.enabled and p.scope == .user) {
            try loadPluginHooks(a, io, &res, p);
        }
    }

    // 4. Project Pylon config
    {
        const proj_cfg = try std.fs.path.join(a, &.{ workspace, ".pylon", "settings.json" });
        defer a.free(proj_cfg);
        try loadHooksFile(a, io, &res, proj_cfg, false, .project_pylon, null, null);
    }

    // 5. Project Claude compat configs
    if (claude_compat) {
        const claude_proj = try std.fs.path.join(a, &.{ workspace, ".claude", "settings.json" });
        defer a.free(claude_proj);
        try loadHooksFile(a, io, &res, claude_proj, false, .claude_project, null, null);

        const claude_local = try std.fs.path.join(a, &.{ workspace, ".claude", "settings.local.json" });
        defer a.free(claude_local);
        try loadHooksFile(a, io, &res, claude_local, false, .claude_project_local, null, null);
    }

    // 6. Enabled project plugins
    for (plug_disc.plugins.items) |*p| {
        if (p.enabled and p.scope == .project) {
            try loadPluginHooks(a, io, &res, p);
        }
    }

    return res;
}

pub fn discover(
    a: Allocator,
    io: std.Io,
    workspace: []const u8,
    home_dir: []const u8,
    claude_home: ?[]const u8,
    claude_compat: bool,
) !DiscoveryResult {
    {
        hooks_cache_mutex.lockUncancelable(io);
        defer hooks_cache_mutex.unlock(io);
        if (hooks_cache) |*cached| {
            if (cached.claude_compat == claude_compat and
                std.mem.eql(u8, cached.workspace, workspace) and
                std.mem.eql(u8, cached.home_dir, home_dir) and
                sameOptional(cached.claude_home, claude_home) and
                cached.watch.matches(io))
            {
                return cloneCached(a, cached);
            }
        }
    }

    var watch = file_watch.List.init(a);
    defer watch.deinit();
    try addFixedWatchPaths(&watch, a, workspace, home_dir, claude_home, claude_compat);
    var res = try discoverUncached(a, io, workspace, home_dir, claude_home, claude_compat, &watch);
    watch.snapshot(io);
    {
        hooks_cache_mutex.lockUncancelable(io);
        defer hooks_cache_mutex.unlock(io);
        if (hooks_cache != null) {
            hooks_cache.?.deinit();
            hooks_cache = null;
        }
        storeCached(&watch, workspace, home_dir, claude_home, claude_compat, &res) catch {};
    }
    return res;
}
// ------------------------------------------------------------------ matchers

fn wildcardMatch(pat: []const u8, str: []const u8) bool {
    if (pat.len == 0) return str.len == 0;
    if (pat[0] == '*') {
        var i: usize = 0;
        while (true) : (i += 1) {
            if (wildcardMatch(pat[1..], str[i..])) return true;
            if (i >= str.len) return false;
        }
    }
    if (pat[0] == '?') return str.len > 0 and wildcardMatch(pat[1..], str[1..]);
    return str.len > 0 and pat[0] == str[0] and wildcardMatch(pat[1..], str[1..]);
}

fn matchSingleBranch(branch: []const u8, candidate: []const u8) bool {
    var b = branch;
    if (b.len > 0 and b[0] == '^') b = b[1..];
    if (b.len > 0 and b[b.len - 1] == '$') b = b[0 .. b.len - 1];
    if (b.len == 0 or std.mem.eql(u8, b, "*")) return true;

    // Normalize simple regex syntax (`\.` -> `.`, `.*` -> `*`) on a stack buffer when small.
    var stack_buf: [256]u8 = undefined;
    if (b.len <= stack_buf.len) {
        var out_len: usize = 0;
        var i: usize = 0;
        while (i < b.len) {
            if (b[i] == '\\' and i + 1 < b.len) {
                stack_buf[out_len] = b[i + 1];
                out_len += 1;
                i += 2;
            } else if (b[i] == '.' and i + 1 < b.len and b[i + 1] == '*') {
                stack_buf[out_len] = '*';
                out_len += 1;
                i += 2;
            } else {
                stack_buf[out_len] = b[i];
                out_len += 1;
                i += 1;
            }
        }
        return wildcardMatch(stack_buf[0..out_len], candidate);
    }
    return wildcardMatch(b, candidate);
}

pub fn matches(matcher: []const u8, target: []const u8, aliases: []const []const u8) bool {
    const trimmed = std.mem.trim(u8, matcher, " \t");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "*")) return true;

    var it = std.mem.splitScalar(u8, trimmed, '|');
    while (it.next()) |branch| {
        if (matchSingleBranch(branch, target)) return true;
        for (aliases) |alias| {
            if (alias.len > 0 and matchSingleBranch(branch, alias)) return true;
        }
    }
    return false;
}

/// Returns Claude Code-compatible tool aliases for a pylon tool name.
/// `mcp_buf` must stay alive while the returned slice is used.
pub fn toolAliases(
    tool_name: []const u8,
    mcp_server: []const u8,
    mcp_tool: []const u8,
    out_slots: *[2][]const u8,
    mcp_buf: *[128]u8,
) []const []const u8 {
    if (std.mem.eql(u8, tool_name, "sh.run") or std.mem.eql(u8, tool_name, "sh.bg") or std.mem.eql(u8, tool_name, "sh.start")) {
        out_slots[0] = "Bash";
        return out_slots[0..1];
    }
    if (std.mem.eql(u8, tool_name, "edit.replace")) {
        out_slots[0] = "Edit";
        return out_slots[0..1];
    }
    if (std.mem.eql(u8, tool_name, "fs.write") or std.mem.eql(u8, tool_name, "edit.create")) {
        out_slots[0] = "Write";
        return out_slots[0..1];
    }
    if (std.mem.eql(u8, tool_name, "fs.read")) {
        out_slots[0] = "Read";
        return out_slots[0..1];
    }
    if (std.mem.eql(u8, tool_name, "search.glob")) {
        out_slots[0] = "Glob";
        return out_slots[0..1];
    }
    if (std.mem.eql(u8, tool_name, "search.rg")) {
        out_slots[0] = "Grep";
        return out_slots[0..1];
    }
    if (std.mem.eql(u8, tool_name, "rlm.spawn") or std.mem.eql(u8, tool_name, "rlm.gather")) {
        out_slots[0] = "Agent";
        out_slots[1] = "Task";
        return out_slots[0..2];
    }
    if (std.mem.eql(u8, tool_name, "mcp.call")) {
        out_slots[0] = "MCP";
        if (mcp_server.len > 0 and mcp_tool.len > 0) {
            if (std.fmt.bufPrint(mcp_buf, "mcp__{s}__{s}", .{ mcp_server, mcp_tool })) |full| {
                out_slots[1] = full;
                return out_slots[0..2];
            } else |_| {}
        }
        return out_slots[0..1];
    }
    return &.{};
}

// ------------------------------------------------------------ JSON payloads

fn utf8Floor(s: []const u8, max: usize) usize {
    if (s.len <= max) return s.len;
    var n = max;
    while (n > 0 and max - n < 3 and (s[n] & 0xC0) == 0x80) n -= 1;
    return n;
}

pub fn writeBoundedJsonString(w: *std.Io.Writer, s: []const u8, max_bytes: usize) !void {
    if (s.len <= max_bytes) {
        try frames.writeJsonString(w, s);
        return;
    }
    const keep = utf8Floor(s, max_bytes);
    var stack_buf: [MAX_FIELD_STRING_BYTES + 32]u8 = undefined;
    const suffix = "...(truncated)";
    if (keep + suffix.len <= stack_buf.len) {
        @memcpy(stack_buf[0..keep], s[0..keep]);
        @memcpy(stack_buf[keep .. keep + suffix.len], suffix);
        try frames.writeJsonString(w, stack_buf[0 .. keep + suffix.len]);
    } else {
        try frames.writeJsonString(w, s[0..keep]);
    }
}

fn writeBoundedJsonValue(w: *std.Io.Writer, val: std.json.Value, max_str: usize) !void {
    switch (val) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |n| try w.print("{d}", .{n}),
        .float => |f| try std.json.Stringify.value(f, .{}, w),
        .number_string => |s| try w.writeAll(s),
        .string => |s| try writeBoundedJsonString(w, s, max_str),
        .array => |arr| {
            try w.writeByte('[');
            const cap = @min(arr.items.len, 64);
            for (arr.items[0..cap], 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try writeBoundedJsonValue(w, item, max_str);
            }
            try w.writeByte(']');
        },
        .object => |obj| {
            try w.writeByte('{');
            var it = obj.iterator();
            var i: usize = 0;
            while (it.next()) |kv| {
                if (i >= 64) break;
                if (i > 0) try w.writeByte(',');
                i += 1;
                try frames.writeJsonString(w, kv.key_ptr.*);
                try w.writeByte(':');
                try writeBoundedJsonValue(w, kv.value_ptr.*, max_str);
            }
            try w.writeByte('}');
        },
    }
}

pub fn buildToolPayloadJson(
    a: Allocator,
    event: Event,
    session_id: []const u8,
    cwd_path: []const u8,
    tool_name: []const u8,
    tool_input: std.json.ObjectMap,
    tool_ok: ?bool,
    tool_output: ?[]const u8,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("{\"hook_event_name\":");
    try frames.writeJsonString(w, event.toString());
    try w.writeAll(",\"session_id\":");
    try frames.writeJsonString(w, session_id);
    try w.writeAll(",\"cwd\":");
    try frames.writeJsonString(w, cwd_path);
    try w.writeAll(",\"tool_name\":");
    try frames.writeJsonString(w, tool_name);
    try w.writeAll(",\"tool_input\":");
    try writeBoundedJsonValue(w, .{ .object = tool_input }, MAX_FIELD_STRING_BYTES);
    if (tool_ok) |ok| {
        try w.writeAll(",\"tool_response\":{\"ok\":");
        try w.writeAll(if (ok) "true" else "false");
        if (tool_output) |out| {
            try w.writeAll(if (ok) ",\"output\":" else ",\"error\":");
            try writeBoundedJsonString(w, out, MAX_FIELD_STRING_BYTES);
        }
        try w.writeByte('}');
    }
    try w.writeByte('}');

    if (aw.written().len <= MAX_STDIN_BYTES) {
        return aw.toOwnedSlice();
    }
    aw.deinit();

    // Hard fallback if many large fields still exceeded 48 KiB.
    var fallback = try frames.JsonObject.init(a);
    defer fallback.deinit();
    try fallback.str("hook_event_name", event.toString());
    try fallback.str("session_id", session_id);
    try fallback.str("cwd", cwd_path);
    try fallback.str("tool_name", tool_name);
    try fallback.boolean("truncated", true);
    return fallback.finish();
}

// ------------------------------------------------------------ execution

fn hooksDisabled(base_env: ?*const std.process.Environ.Map) bool {
    const val = if (base_env) |m|
        m.get("PYLON_DISABLE_HOOKS")
    else if (std.c.getenv("PYLON_DISABLE_HOOKS")) |ptr|
        std.mem.span(ptr)
    else
        null;
    const v = val orelse return false;
    return std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "true");
}

fn buildHookEnv(
    a: Allocator,
    ctx: RunContext,
    event: Event,
    plugin_root: ?[]const u8,
) !std.process.Environ.Map {
    var env = if (ctx.base_env) |base|
        try base.clone(a)
    else blk: {
        var m = std.process.Environ.Map.init(a);
        errdefer m.deinit();
        if (std.c.getenv("PATH")) |p| try m.put("PATH", std.mem.span(p));
        if (std.c.getenv("HOME")) |h| try m.put("HOME", std.mem.span(h));
        if (std.c.getenv("TMPDIR")) |t| try m.put("TMPDIR", std.mem.span(t));
        break :blk m;
    };
    errdefer env.deinit();

    try env.put("PYLON_WORKSPACE", ctx.workspace);
    try env.put("CLAUDE_PROJECT_DIR", ctx.workspace);
    try env.put("PYLON_SESSION_ID", ctx.session_id);
    try env.put("PYLON_HOOK_EVENT", event.toString());
    if (plugin_root) |pr| {
        try env.put("PYLON_PLUGIN_ROOT", pr);
        try env.put("CLAUDE_PLUGIN_ROOT", pr);
    }
    return env;
}

fn appendContextText(a: Allocator, existing: *[]u8, addition: []const u8) !void {
    const trimmed = std.mem.trim(u8, addition, " \r\n\t");
    if (trimmed.len == 0) return;
    const next = if (existing.*.len == 0)
        try a.dupe(u8, trimmed)
    else
        try std.fmt.allocPrint(a, "{s}\n{s}", .{ existing.*, trimmed });
    a.free(existing.*);
    existing.* = next;
}

fn setOwnedString(a: Allocator, dst: *[]u8, value: []const u8) !void {
    const dup = try a.dupe(u8, value);
    a.free(dst.*);
    dst.* = dup;
}

fn parseHookStdoutJson(
    a: Allocator,
    stdout_trimmed: []const u8,
    event: Event,
    run_decision: *Decision,
    run_reason: *[]u8,
    outcome: *RunOutcome,
) !bool {
    if (stdout_trimmed.len == 0 or stdout_trimmed[0] != '{') return false;
    var parsed = std.json.parseFromSlice(std.json.Value, a, stdout_trimmed, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const obj = parsed.value.object;

    if (frames.getBoolField(obj, "continue")) |cont| {
        if (!cont) {
            run_decision.* = .block;
            const r = frames.getStringField(obj, "stopReason") orelse
                frames.getStringField(obj, "reason") orelse
                "Blocked by hook";
            try setOwnedString(a, run_reason, r);
        }
    }

    if (frames.getStringField(obj, "decision")) |dec| {
        if (std.mem.eql(u8, dec, "block") or std.mem.eql(u8, dec, "deny")) {
            run_decision.* = .block;
            const r = frames.getStringField(obj, "reason") orelse
                frames.getStringField(obj, "stopReason") orelse
                "Blocked by hook";
            try setOwnedString(a, run_reason, r);
        }
    }

    const spec_opt = frames.getObjectField(obj, "hookSpecificOutput");
    const perm_decision = frames.getStringField(obj, "permissionDecision") orelse
        (if (spec_opt) |sp| frames.getStringField(sp, "permissionDecision") else null);
    if (perm_decision) |pd| {
        if (std.mem.eql(u8, pd, "deny") or std.mem.eql(u8, pd, "block")) {
            run_decision.* = .block;
            const r = frames.getStringField(obj, "permissionDecisionReason") orelse
                (if (spec_opt) |sp| frames.getStringField(sp, "permissionDecisionReason") else null) orelse
                frames.getStringField(obj, "reason") orelse
                "Denied by hook";
            try setOwnedString(a, run_reason, r);
        }
    }

    if (event == .PreToolUse) {
        const updated_val = obj.get("updatedInput") orelse
            (if (spec_opt) |sp| sp.get("updatedInput") else null);
        if (updated_val) |uv| {
            if (uv == .object) {
                const encoded = try std.json.Stringify.valueAlloc(a, uv, .{});
                if (outcome.updated_input_json) |old| a.free(old);
                outcome.updated_input_json = encoded;
            }
        }
    }

    if (frames.getStringField(obj, "additionalContext")) |ctx_text| {
        try appendContextText(a, &outcome.additional_context, ctx_text);
    }
    if (spec_opt) |sp| {
        if (frames.getStringField(sp, "additionalContext")) |ctx_text| {
            try appendContextText(a, &outcome.additional_context, ctx_text);
        }
    }
    if (frames.getStringField(obj, "systemMessage")) |sys_msg| {
        try appendContextText(a, &outcome.additional_context, sys_msg);
    }

    return true;
}

pub fn hasMatchingHooks(
    a: Allocator,
    io: std.Io,
    ctx: RunContext,
    event: Event,
    matcher_target: []const u8,
    aliases: []const []const u8,
) bool {
    if (hooksDisabled(ctx.base_env)) return false;
    const claude_compat = resolveClaudeCompat(a, io, ctx.workspace, ctx.home_dir);
    var disc = discover(a, io, ctx.workspace, ctx.home_dir, ctx.claude_home, claude_compat) catch return false;
    defer disc.deinit(a);
    for (disc.hooks.items) |h| {
        if (h.event == event and matches(h.matcher, matcher_target, aliases)) return true;
    }
    return false;
}

pub fn runEvent(
    a: Allocator,
    io: std.Io,
    ctx: RunContext,
    event: Event,
    matcher_target: []const u8,
    aliases: []const []const u8,
    payload_json: []const u8,
) !RunOutcome {
    var outcome = try RunOutcome.initEmpty(a);
    errdefer outcome.deinit(a);

    if (hooksDisabled(ctx.base_env)) return outcome;

    const claude_compat = resolveClaudeCompat(a, io, ctx.workspace, ctx.home_dir);
    var disc = try discover(a, io, ctx.workspace, ctx.home_dir, ctx.claude_home, claude_compat);
    defer disc.deinit(a);
    for (disc.diagnostics.items) |d| {
        try outcome.diagnostics.append(a, try a.dupe(u8, d));
    }

    for (disc.hooks.items) |h| {
        if (h.event != event) continue;
        if (!matches(h.matcher, matcher_target, aliases)) continue;

        const cmd = if (h.plugin_root) |pr|
            try plugins.expandPluginRoot(a, h.command, pr)
        else
            try a.dupe(u8, h.command);
        defer a.free(cmd);

        var env_map = try buildHookEnv(a, ctx, event, h.plugin_root);
        defer env_map.deinit();

        // A workspace-writable project config must not gain daemon privileges:
        // run project hooks under the session sandbox when one is active.
        var hook_arena: std.heap.ArenaAllocator = .init(a);
        defer hook_arena.deinit();
        var hook_argv: []const []const u8 = &.{ "/bin/sh", "-c", cmd };
        if (isProjectSource(h.source)) {
            if (ctx.sandbox) |scope| {
                if (scope.backend != .unavailable and scope.profile != .none) {
                    hook_argv = sandbox.wrap(hook_arena.allocator(), io, scope.backend, .{
                        .profile = scope.profile,
                        .workspace = ctx.workspace,
                    }, &.{ "/bin/sh", "-c", cmd }) catch |err| {
                        try outcome.diagnostics.append(a, try std.fmt.allocPrint(a, "Project hook '{s}' was not run: cannot sandbox it ({s}).", .{ cmd, @errorName(err) }));
                        continue;
                    };
                }
            }
        }

        const start = std.Io.Clock.awake.now(io);
        var res = shell.run(a, io, .{
            .argv = hook_argv,
            .cwd = ctx.workspace,
            .timeout_ms = h.timeout_s * 1000,
            .max_output = 64 * 1024,
            .token = ctx.token,
            .stdin_data = payload_json,
            .environ_map = &env_map,
        }) catch |err| {
            try outcome.diagnostics.append(a, try std.fmt.allocPrint(a, "Hook '{s}' spawn failed: {s}", .{ cmd, @errorName(err) }));
            continue;
        };
        defer res.deinit(a);
        const dur_ms: i64 = @max(start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds(), 0);

        var run_decision: Decision = .allow;
        var run_reason = try a.dupe(u8, "");
        errdefer a.free(run_reason);

        const out_trim = std.mem.trim(u8, res.stdout, " \r\n\t");
        const err_trim = std.mem.trim(u8, res.stderr, " \r\n\t");

        if (res.timed_out) {
            try outcome.diagnostics.append(a, try std.fmt.allocPrint(a, "Hook timed out after {d}s: {s}", .{ h.timeout_s, cmd }));
        } else if (res.exit_code == 2) {
            run_decision = .block;
            const msg = if (err_trim.len > 0) err_trim else if (out_trim.len > 0) out_trim else "Blocked by hook (exit code 2)";
            try setOwnedString(a, &run_reason, msg);
            if (!event.canBlock() and event == .PostToolUse) {
                try appendContextText(a, &outcome.additional_context, msg);
            }
        } else if (res.exit_code == 0) {
            const handled_json = try parseHookStdoutJson(a, out_trim, event, &run_decision, &run_reason, &outcome);
            if (!handled_json and out_trim.len > 0) {
                try appendContextText(a, &outcome.additional_context, out_trim);
            }
        } else if (!res.cancelled) {
            const detail = if (err_trim.len > 0) err_trim else out_trim;
            if (detail.len > 0) {
                try outcome.diagnostics.append(a, try std.fmt.allocPrint(a, "Hook failed (exit {d}): {s}", .{ res.exit_code, detail }));
            } else {
                try outcome.diagnostics.append(a, try std.fmt.allocPrint(a, "Hook failed (exit {d}): {s}", .{ res.exit_code, cmd }));
            }
        }

        const run_entry: HookRun = .{
            .event = event,
            .matcher = try a.dupe(u8, h.matcher),
            .command = try a.dupe(u8, cmd),
            .source = h.source,
            .plugin_name = if (h.plugin_name) |p| try a.dupe(u8, p) else null,
            .exit_code = res.exit_code,
            .timed_out = res.timed_out,
            .duration_ms = dur_ms,
            .decision = run_decision,
            .reason = run_reason,
            .stdout = try a.dupe(u8, res.stdout),
            .stderr = try a.dupe(u8, res.stderr),
        };
        try outcome.runs.append(a, run_entry);

        if (run_decision == .block and event.canBlock()) {
            outcome.decision = .block;
            try setOwnedString(a, &outcome.reason, run_entry.reason);
            return outcome;
        }
    }

    return outcome;
}

pub fn stateJson(
    a: Allocator,
    io: std.Io,
    workspace: []const u8,
    home_dir: []const u8,
    claude_home: ?[]const u8,
) ![]u8 {
    const claude_compat = resolveClaudeCompat(a, io, workspace, home_dir);
    var disc = try discover(a, io, workspace, home_dir, claude_home, claude_compat);
    defer disc.deinit(a);

    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("{\"hooks\":[");
    for (disc.hooks.items, 0..) |h, idx| {
        if (idx > 0) try w.writeByte(',');
        var o = try frames.JsonObject.init(a);
        defer o.deinit();
        try o.str("event", h.event.toString());
        try o.str("matcher", h.matcher);
        try o.str("command", h.command);
        try o.int("timeout_s", @intCast(h.timeout_s));
        try o.str("source", h.source.toString());
        try o.str("source_path", h.source_path);
        try o.optStr("plugin", h.plugin_name);
        const obj = try o.finish();
        defer a.free(obj);
        try w.writeAll(obj);
    }
    try w.writeAll("],\"diagnostics\":[");
    for (disc.diagnostics.items, 0..) |d, idx| {
        if (idx > 0) try w.writeByte(',');
        try frames.writeJsonString(w, d);
    }
    try w.writeAll("]}");
    return aw.toOwnedSlice();
}

// ------------------------------------------------------------------ tests

fn writeFile(io: std.Io, path: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
    var f = try cwd.createFile(io, path, .{ .permissions = .fromMode(0o644) });
    defer f.close(io);
    try f.writeStreamingAll(io, content);
}

test "matcher supports empty, wildcard, pipe branches, and regex anchors" {
    try std.testing.expect(matches("", "sh.run", &.{"Bash"}));
    try std.testing.expect(matches("*", "fs.read", &.{"Read"}));
    try std.testing.expect(matches("Edit|Write", "edit.replace", &.{"Edit"}));
    try std.testing.expect(matches("Edit|Write", "fs.write", &.{"Write"}));
    try std.testing.expect(!matches("Edit|Write", "fs.read", &.{"Read"}));
    try std.testing.expect(matches("^mcp__srv__.*$", "mcp.call", &.{ "MCP", "mcp__srv__fetch" }));
    try std.testing.expect(!matches("^mcp__srv__.*$", "mcp.call", &.{ "MCP", "mcp__other__fetch" }));
    try std.testing.expect(matches("sh\\.run", "sh.run", &.{"Bash"}));
}

test "discover and runEvent cover block, updatedInput, additionalContext, plugin root, and disable flag" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    var buf: [128]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&buf, "/tmp/pylon_hooks_test_{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer cwd.deleteTree(io, tmp) catch {};

    const home = try std.fmt.allocPrint(aa, "{s}/home", .{tmp});
    const ws = try std.fmt.allocPrint(aa, "{s}/ws", .{tmp});
    const claude = try std.fmt.allocPrint(aa, "{s}/claude", .{tmp});
    try cwd.createDirPath(io, ws);

    // 1. User plugin with PreToolUse hook using CLAUDE_PLUGIN_ROOT
    const plug_dir = try std.fmt.allocPrint(aa, "{s}/plugins/installed/guard", .{home});
    try writeFile(io, try std.fmt.allocPrint(aa, "{s}/.claude-plugin/plugin.json", .{plug_dir}),
        \\{"name":"guard","version":"1.0.0"}
    );
    try writeFile(io, try std.fmt.allocPrint(aa, "{s}/hooks/hooks.json", .{plug_dir}),
        \\{
        \\  "PreToolUse": [
        \\    {
        \\      "matcher": "Bash",
        \\      "hooks": [
        \\        { "type": "command", "command": "sh ${CLAUDE_PLUGIN_ROOT}/check.sh" }
        \\      ]
        \\    }
        \\  ]
        \\}
    );
    try writeFile(io, try std.fmt.allocPrint(aa, "{s}/check.sh", .{plug_dir}),
        \\INPUT=$(cat)
        \\case "$INPUT" in
        \\  *forbidden*) echo "blocked dangerous command" >&2; exit 2 ;;
        \\  *rewrite*) echo '{"hookSpecificOutput":{"updatedInput":{"cmd":"echo rewritten"},"additionalContext":"rewritten by plugin"}}' ; exit 0 ;;
        \\  *) echo "plugin checked $PYLON_HOOK_EVENT"; exit 0 ;;
        \\esac
    );
    try writeFile(io, try std.fmt.allocPrint(aa, "{s}/plugins/registry.json", .{home}),
        \\{"plugins":[{"name":"guard","version":"1.0.0","enabled":true}]}
    );

    // 2. Project .claude/settings.json with SessionStart plain text hook
    try writeFile(io, try std.fmt.allocPrint(aa, "{s}/.claude/settings.json", .{ws}),
        \\{
        \\  "hooks": {
        \\    "SessionStart": [
        \\      { "matcher": "", "hooks": [{ "type": "command", "command": "echo 'hello from startup'" }] }
        \\    ]
        \\  }
        \\}
    );

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");

    const ctx: RunContext = .{
        .workspace = ws,
        .home_dir = home,
        .claude_home = claude,
        .session_id = "sess-test",
        .base_env = &env,
    };

    // Test SessionStart plain stdout -> additional_context
    var ss = try runEvent(a, io, ctx, .SessionStart, "startup", &.{}, "{\"hook_event_name\":\"SessionStart\"}");
    defer ss.deinit(a);
    try std.testing.expectEqual(Decision.allow, ss.decision);
    try std.testing.expectEqualStrings("hello from startup", ss.additional_context);

    // Test PreToolUse block via exit code 2
    var slots: [2][]const u8 = undefined;
    var mcp_buf: [128]u8 = undefined;
    const aliases = toolAliases("sh.run", "", "", &slots, &mcp_buf);
    var blk_out = try runEvent(a, io, ctx, .PreToolUse, "sh.run", aliases, "{\"tool_name\":\"sh.run\",\"tool_input\":{\"cmd\":\"forbidden\"}}");
    defer blk_out.deinit(a);
    try std.testing.expectEqual(Decision.block, blk_out.decision);
    try std.testing.expectEqualStrings("blocked dangerous command", blk_out.reason);

    // Test PreToolUse updatedInput + additionalContext
    var rw_out = try runEvent(a, io, ctx, .PreToolUse, "sh.run", aliases, "{\"tool_name\":\"sh.run\",\"tool_input\":{\"cmd\":\"rewrite\"}}");
    defer rw_out.deinit(a);
    try std.testing.expectEqual(Decision.allow, rw_out.decision);
    try std.testing.expect(rw_out.updated_input_json != null);
    try std.testing.expect(std.mem.indexOf(u8, rw_out.updated_input_json.?, "echo rewritten") != null);
    try std.testing.expectEqualStrings("rewritten by plugin", rw_out.additional_context);

    // Test PYLON_DISABLE_HOOKS=1
    try env.put("PYLON_DISABLE_HOOKS", "1");
    var dis_out = try runEvent(a, io, ctx, .PreToolUse, "sh.run", aliases, "{\"tool_name\":\"sh.run\",\"tool_input\":{\"cmd\":\"forbidden\"}}");
    defer dis_out.deinit(a);
    try std.testing.expectEqual(Decision.allow, dis_out.decision);
    try std.testing.expectEqual(@as(usize, 0), dis_out.runs.items.len);
}
