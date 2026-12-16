const std = @import("std");
const frames = @import("../../../core/protocol/frames.zig");
const atomicWriteFile = @import("../../../core/fs.zig").atomicWriteFile;

const Allocator = std.mem.Allocator;
const cwd = std.Io.Dir.cwd();

pub const MAX_MANIFEST_BYTES = 512 * 1024;

pub const Scope = enum {
    user,
    project,

    pub fn toString(self: Scope) []const u8 {
        return @tagName(self);
    }

    pub fn fromString(s: []const u8) ?Scope {
        return std.meta.stringToEnum(Scope, s);
    }
};

pub const ComponentSummary = struct {
    skills: usize = 0,
    commands: usize = 0,
    prompts: usize = 0,
    agents: usize = 0,
    hooks: usize = 0,
    mcp_servers: usize = 0,
    lsp_servers: usize = 0,

    pub fn total(self: ComponentSummary) usize {
        return self.skills + self.commands + self.prompts + self.agents + self.hooks + self.mcp_servers + self.lsp_servers;
    }
};

pub const PluginManifest = struct {
    name: []u8,
    version: []u8,
    description: []u8,
    author: ?[]u8 = null,
    skills_dir: []u8,
    commands_dir: []u8,
    prompts_dir: []u8,
    agents_dir: []u8,
    hooks_path: []u8,
    mcp_path: []u8,
    lsp_path: []u8,
    has_inline_hooks: bool = false,
    has_inline_mcp: bool = false,
    has_inline_lsp: bool = false,
    manifest_path: []u8,

    pub fn deinit(self: *PluginManifest, a: Allocator) void {
        a.free(self.name);
        a.free(self.version);
        a.free(self.description);
        if (self.author) |v| a.free(v);
        a.free(self.skills_dir);
        a.free(self.commands_dir);
        a.free(self.prompts_dir);
        a.free(self.agents_dir);
        a.free(self.hooks_path);
        a.free(self.mcp_path);
        a.free(self.lsp_path);
        a.free(self.manifest_path);
        self.* = undefined;
    }
};

pub const InstalledPlugin = struct {
    name: []u8,
    scope: Scope,
    root_dir: []u8,
    version: []u8,
    description: []u8,
    source: []u8,
    marketplace: ?[]u8 = null,
    enabled: bool = true,
    manifest: PluginManifest,
    components: ComponentSummary = .{},

    pub fn deinit(self: *InstalledPlugin, a: Allocator) void {
        a.free(self.name);
        a.free(self.root_dir);
        a.free(self.version);
        a.free(self.description);
        a.free(self.source);
        if (self.marketplace) |m| a.free(m);
        self.manifest.deinit(a);
        self.* = undefined;
    }
};

pub const DiscoveryResult = struct {
    plugins: std.ArrayList(InstalledPlugin) = .empty,
    diagnostics: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *DiscoveryResult, a: Allocator) void {
        for (self.plugins.items) |*p| p.deinit(a);
        self.plugins.deinit(a);
        for (self.diagnostics.items) |d| a.free(d);
        self.diagnostics.deinit(a);
        self.* = undefined;
    }
};

pub const MarketplaceSourceKind = enum {
    local,
    git,
    git_subdir,
};

pub const MarketplacePluginSource = struct {
    kind: MarketplaceSourceKind,
    path: ?[]u8 = null,
    url: ?[]u8 = null,
    ref: ?[]u8 = null,

    pub fn deinit(self: *MarketplacePluginSource, a: Allocator) void {
        if (self.path) |p| a.free(p);
        if (self.url) |u| a.free(u);
        if (self.ref) |r| a.free(r);
        self.* = undefined;
    }
};

pub const MarketplaceEntry = struct {
    name: []u8,
    description: []u8,
    version: ?[]u8 = null,
    category: ?[]u8 = null,
    keywords: std.ArrayList([]u8) = .empty,
    source: MarketplacePluginSource,

    pub fn deinit(self: *MarketplaceEntry, a: Allocator) void {
        a.free(self.name);
        a.free(self.description);
        if (self.version) |v| a.free(v);
        if (self.category) |c| a.free(c);
        for (self.keywords.items) |k| a.free(k);
        self.keywords.deinit(a);
        self.source.deinit(a);
        self.* = undefined;
    }
};

pub const MarketplaceManifest = struct {
    name: []u8,
    description: []u8,
    version: ?[]u8 = null,
    owner_name: []u8,
    owner_email: ?[]u8 = null,
    plugins: std.ArrayList(MarketplaceEntry) = .empty,
    manifest_path: []u8,

    pub fn deinit(self: *MarketplaceManifest, a: Allocator) void {
        a.free(self.name);
        a.free(self.description);
        if (self.version) |v| a.free(v);
        a.free(self.owner_name);
        if (self.owner_email) |e| a.free(e);
        for (self.plugins.items) |*p| p.deinit(a);
        self.plugins.deinit(a);
        a.free(self.manifest_path);
        self.* = undefined;
    }

    pub fn findPlugin(self: *const MarketplaceManifest, name: []const u8) ?*const MarketplaceEntry {
        for (self.plugins.items) |*entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
        return null;
    }
};

pub const RegisteredMarketplace = struct {
    name: []u8,
    source: []u8,
    kind: enum { local, git },
    local_dir: []u8,
    added_at_ms: i64 = 0,

    pub fn deinit(self: *RegisteredMarketplace, a: Allocator) void {
        a.free(self.name);
        a.free(self.source);
        a.free(self.local_dir);
        self.* = undefined;
    }
};

pub const ValidationOutcome = struct {
    valid: bool,
    kind: enum { plugin, marketplace, unknown },
    name: []u8,
    version: []u8,
    components: ComponentSummary = .{},
    plugin_count: usize = 0,
    errors: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *ValidationOutcome, a: Allocator) void {
        a.free(self.name);
        a.free(self.version);
        for (self.errors.items) |e| a.free(e);
        self.errors.deinit(a);
        self.* = undefined;
    }
};

pub const isValidPluginName = @import("../../../core/protocol/management.zig").isValidPluginName;

pub fn isSafeRelativePath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

fn cleanRelPath(p: []const u8) []const u8 {
    var s = p;
    while (std.mem.startsWith(u8, s, "./")) s = s[2..];
    return if (s.len == 0) "." else s;
}

pub fn pluginsBaseDir(a: Allocator, scope: Scope, workspace: []const u8, home_dir: []const u8) ![]u8 {
    return switch (scope) {
        .user => std.fs.path.join(a, &.{ home_dir, "plugins" }),
        .project => std.fs.path.join(a, &.{ workspace, ".pylon", "plugins" }),
    };
}

pub fn registryPath(a: Allocator, scope: Scope, workspace: []const u8, home_dir: []const u8) ![]u8 {
    const base = try pluginsBaseDir(a, scope, workspace, home_dir);
    defer a.free(base);
    return std.fs.path.join(a, &.{ base, "registry.json" });
}

pub fn marketplacesRegistryPath(a: Allocator, home_dir: []const u8) ![]u8 {
    return std.fs.path.join(a, &.{ home_dir, "plugins", "marketplaces.json" });
}

/// Expands `${CLAUDE_PLUGIN_ROOT}` and `${PYLON_PLUGIN_ROOT}` to `plugin_root`.
pub fn expandPluginRoot(a: Allocator, input: []const u8, plugin_root: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    var i: usize = 0;
    const claude_tok = "${CLAUDE_PLUGIN_ROOT}";
    const pylon_tok = "${PYLON_PLUGIN_ROOT}";
    while (i < input.len) {
        if (std.mem.startsWith(u8, input[i..], claude_tok)) {
            try aw.writer.writeAll(plugin_root);
            i += claude_tok.len;
        } else if (std.mem.startsWith(u8, input[i..], pylon_tok)) {
            try aw.writer.writeAll(plugin_root);
            i += pylon_tok.len;
        } else {
            try aw.writer.writeByte(input[i]);
            i += 1;
        }
    }
    return aw.toOwnedSlice();
}

fn findManifestFile(a: Allocator, io: std.Io, dir: []const u8, comptime filename: []const u8) !?[]u8 {
    for ([_][]const u8{ ".claude-plugin/" ++ filename, ".pylon-plugin/" ++ filename }) |rel| {
        const candidate = try std.fs.path.join(a, &.{ dir, rel });
        if (cwd.statFile(io, candidate, .{})) |st| {
            if (st.kind == .file) return candidate;
        } else |_| {}
        a.free(candidate);
    }
    return null;
}

fn parseAuthorField(a: Allocator, obj: std.json.ObjectMap) !?[]u8 {
    const val = obj.get("author") orelse return null;
    switch (val) {
        .string => |s| {
            const tr = std.mem.trim(u8, s, " \r\n\t");
            if (tr.len == 0) return null;
            return try a.dupe(u8, tr);
        },
        .object => |author_obj| {
            if (frames.getStringField(author_obj, "name")) |n| {
                const tr = std.mem.trim(u8, n, " \r\n\t");
                if (tr.len > 0) return try a.dupe(u8, tr);
            }
            return null;
        },
        else => return null,
    }
}

fn dupRelPathField(a: Allocator, obj: std.json.ObjectMap, key: []const u8, default_val: []const u8) ![]u8 {
    if (obj.get(key)) |v| {
        if (v == .string) {
            const cleaned = cleanRelPath(std.mem.trim(u8, v.string, " \r\n\t"));
            if (!isSafeRelativePath(cleaned)) return error.InvalidComponentPath;
            return a.dupe(u8, cleaned);
        }
    }
    return a.dupe(u8, default_val);
}

pub fn parsePluginManifest(a: Allocator, io: std.Io, plugin_dir: []const u8) !PluginManifest {
    const manifest_path = (try findManifestFile(a, io, plugin_dir, "plugin.json")) orelse return error.ManifestNotFound;
    errdefer a.free(manifest_path);

    const raw = cwd.readFileAlloc(io, manifest_path, a, .limited(MAX_MANIFEST_BYTES)) catch return error.ManifestUnreadable;
    defer a.free(raw);

    var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return error.InvalidManifestJson;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidManifestJson;
    const obj = parsed.value.object;

    const raw_name = frames.getStringField(obj, "name") orelse return error.MissingPluginName;
    if (!isValidPluginName(raw_name)) return error.InvalidPluginName;

    const raw_version = frames.getStringField(obj, "version") orelse "0.0.0";
    const raw_desc = frames.getStringField(obj, "description") orelse "";

    const name = try a.dupe(u8, raw_name);
    errdefer a.free(name);
    const version = try a.dupe(u8, raw_version);
    errdefer a.free(version);
    const description = try a.dupe(u8, raw_desc);
    errdefer a.free(description);
    const author = try parseAuthorField(a, obj);
    errdefer if (author) |v| a.free(v);

    const skills_dir = try dupRelPathField(a, obj, "skills", "skills");
    errdefer a.free(skills_dir);
    const commands_dir = try dupRelPathField(a, obj, "commands", "commands");
    errdefer a.free(commands_dir);
    const prompts_dir = try dupRelPathField(a, obj, "prompts", "prompts");
    errdefer a.free(prompts_dir);
    const agents_dir = try dupRelPathField(a, obj, "agents", "agents");
    errdefer a.free(agents_dir);
    const hooks_path = try dupRelPathField(a, obj, "hooks", "hooks/hooks.json");
    errdefer a.free(hooks_path);
    const mcp_path = try dupRelPathField(a, obj, "mcpServers", ".mcp.json");
    errdefer a.free(mcp_path);
    const lsp_path = try dupRelPathField(a, obj, "lspServers", ".lsp.json");
    errdefer a.free(lsp_path);

    const has_inline_hooks = if (obj.get("hooks")) |hv| hv == .object else false;
    const has_inline_mcp = if (obj.get("mcpServers")) |mv| mv == .object else false;
    const has_inline_lsp = if (obj.get("lspServers")) |lv| lv == .object else false;

    return .{
        .name = name,
        .version = version,
        .description = description,
        .author = author,
        .skills_dir = skills_dir,
        .commands_dir = commands_dir,
        .prompts_dir = prompts_dir,
        .agents_dir = agents_dir,
        .hooks_path = hooks_path,
        .mcp_path = mcp_path,
        .lsp_path = lsp_path,
        .has_inline_hooks = has_inline_hooks,
        .has_inline_mcp = has_inline_mcp,
        .has_inline_lsp = has_inline_lsp,
        .manifest_path = manifest_path,
    };
}

fn countSubdirsWithFile(a: Allocator, io: std.Io, dir_path: []const u8, target_file: []const u8) usize {
    var dir = cwd.openDir(io, dir_path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var count: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory and entry.kind != .sym_link) continue;
        const p = std.fs.path.join(a, &.{ dir_path, entry.name, target_file }) catch continue;
        defer a.free(p);
        if (cwd.statFile(io, p, .{})) |st| {
            if (st.kind == .file) count += 1;
        } else |_| {}
    }
    return count;
}

fn countMarkdownFiles(io: std.Io, dir_path: []const u8) usize {
    var dir = cwd.openDir(io, dir_path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var count: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (std.mem.endsWith(u8, entry.name, ".md")) count += 1;
    }
    return count;
}

fn countHookEntries(val: std.json.Value) usize {
    if (val != .object) return 0;
    const hooks_obj = if (val.object.get("hooks")) |inner| (if (inner == .object) inner.object else val.object) else val.object;
    var total: usize = 0;
    var it = hooks_obj.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.* != .array) continue;
        for (kv.value_ptr.array.items) |group| {
            if (group != .object) continue;
            if (group.object.get("hooks")) |inner_arr| {
                if (inner_arr == .array) total += inner_arr.array.items.len;
            } else if (group.object.get("command") != null) {
                total += 1;
            }
        }
    }
    return total;
}

fn countServerEntries(val: std.json.Value, wrapper_key: []const u8) usize {
    if (val != .object) return 0;
    if (val.object.get(wrapper_key)) |inner| {
        if (inner == .object) return inner.object.count();
    }
    return 0;
}

pub fn summarizeComponents(a: Allocator, io: std.Io, plugin_dir: []const u8, m: *const PluginManifest) !ComponentSummary {
    var summary: ComponentSummary = .{};

    const skills_path = try std.fs.path.join(a, &.{ plugin_dir, m.skills_dir });
    defer a.free(skills_path);
    summary.skills = countSubdirsWithFile(a, io, skills_path, "SKILL.md");

    const cmds_path = try std.fs.path.join(a, &.{ plugin_dir, m.commands_dir });
    defer a.free(cmds_path);
    summary.commands = countMarkdownFiles(io, cmds_path);

    const prompts_path = try std.fs.path.join(a, &.{ plugin_dir, m.prompts_dir });
    defer a.free(prompts_path);
    summary.prompts = countMarkdownFiles(io, prompts_path);

    const agents_path = try std.fs.path.join(a, &.{ plugin_dir, m.agents_dir });
    defer a.free(agents_path);
    summary.agents = countMarkdownFiles(io, agents_path);

    const hooks_file = try std.fs.path.join(a, &.{ plugin_dir, m.hooks_path });
    defer a.free(hooks_file);
    if (cwd.readFileAlloc(io, hooks_file, a, .limited(MAX_MANIFEST_BYTES))) |raw| {
        defer a.free(raw);
        if (std.json.parseFromSlice(std.json.Value, a, raw, .{})) |parsed| {
            defer parsed.deinit();
            summary.hooks += countHookEntries(parsed.value);
        } else |_| {}
    } else |_| {}

    const mcp_file = try std.fs.path.join(a, &.{ plugin_dir, m.mcp_path });
    defer a.free(mcp_file);
    if (cwd.readFileAlloc(io, mcp_file, a, .limited(MAX_MANIFEST_BYTES))) |raw| {
        defer a.free(raw);
        if (std.json.parseFromSlice(std.json.Value, a, raw, .{})) |parsed| {
            defer parsed.deinit();
            summary.mcp_servers += countServerEntries(parsed.value, "mcpServers");
        } else |_| {}
    } else |_| {}

    const lsp_file = try std.fs.path.join(a, &.{ plugin_dir, m.lsp_path });
    defer a.free(lsp_file);
    if (cwd.readFileAlloc(io, lsp_file, a, .limited(MAX_MANIFEST_BYTES))) |raw| {
        defer a.free(raw);
        if (std.json.parseFromSlice(std.json.Value, a, raw, .{})) |parsed| {
            defer parsed.deinit();
            summary.lsp_servers += if (parsed.value == .object) blk: {
                if (parsed.value.object.get("lspServers")) |inner| {
                    if (inner == .object) break :blk inner.object.count();
                }
                break :blk parsed.value.object.count();
            } else 0;
        } else |_| {}
    } else |_| {}

    if (m.has_inline_hooks or m.has_inline_mcp or m.has_inline_lsp) {
        if (cwd.readFileAlloc(io, m.manifest_path, a, .limited(MAX_MANIFEST_BYTES))) |raw| {
            defer a.free(raw);
            if (std.json.parseFromSlice(std.json.Value, a, raw, .{})) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    if (parsed.value.object.get("hooks")) |hv| {
                        if (hv == .object) summary.hooks += countHookEntries(hv);
                    }
                    if (parsed.value.object.get("mcpServers")) |mv| {
                        if (mv == .object) summary.mcp_servers += mv.object.count();
                    }
                    if (parsed.value.object.get("lspServers")) |lv| {
                        if (lv == .object) summary.lsp_servers += lv.object.count();
                    }
                }
            } else |_| {}
        } else |_| {}
    }

    return summary;
}

pub fn parseMarketplaceManifest(a: Allocator, io: std.Io, dir: []const u8) !MarketplaceManifest {
    const manifest_path = (try findManifestFile(a, io, dir, "marketplace.json")) orelse return error.ManifestNotFound;
    var manifest_owned = true;
    errdefer if (manifest_owned) a.free(manifest_path);

    const raw = cwd.readFileAlloc(io, manifest_path, a, .limited(MAX_MANIFEST_BYTES)) catch return error.ManifestUnreadable;
    defer a.free(raw);

    var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return error.InvalidManifestJson;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidManifestJson;
    const obj = parsed.value.object;

    const raw_name = frames.getStringField(obj, "name") orelse return error.MissingMarketplaceName;
    if (!isValidPluginName(raw_name)) return error.InvalidMarketplaceName;

    const owner_obj = frames.getObjectField(obj, "owner") orelse return error.MissingMarketplaceOwner;
    const raw_owner = frames.getStringField(owner_obj, "name") orelse return error.MissingMarketplaceOwner;
    if (std.mem.trim(u8, raw_owner, " \r\n\t").len == 0) return error.MissingMarketplaceOwner;

    const plugins_val = obj.get("plugins") orelse return error.MissingMarketplacePlugins;
    if (plugins_val != .array) return error.InvalidMarketplacePlugins;

    var out: MarketplaceManifest = .{
        .name = try a.dupe(u8, raw_name),
        .description = try a.dupe(u8, frames.getStringField(obj, "description") orelse ""),
        .version = if (frames.getStringField(obj, "version")) |v| try a.dupe(u8, v) else null,
        .owner_name = try a.dupe(u8, raw_owner),
        .owner_email = if (frames.getStringField(owner_obj, "email")) |e| try a.dupe(u8, e) else null,
        .manifest_path = manifest_path,
    };
    manifest_owned = false;
    errdefer out.deinit(a);

    for (plugins_val.array.items) |item| {
        if (item != .object) return error.InvalidMarketplacePlugins;
        const p = item.object;
        const pname = frames.getStringField(p, "name") orelse return error.MissingPluginName;
        if (!isValidPluginName(pname)) return error.InvalidPluginName;

        const src_val = p.get("source") orelse return error.MissingPluginSource;
        var src: MarketplacePluginSource = switch (src_val) {
            .string => |s| blk: {
                const cleaned = cleanRelPath(std.mem.trim(u8, s, " \r\n\t"));
                if (!isSafeRelativePath(cleaned)) return error.InvalidPluginSource;
                break :blk .{ .kind = .local, .path = try a.dupe(u8, cleaned) };
            },
            .object => |sobj| blk: {
                const kind_str = frames.getStringField(sobj, "source") orelse return error.InvalidPluginSource;
                if (std.mem.eql(u8, kind_str, "git-subdir")) {
                    const url = frames.getStringField(sobj, "url") orelse return error.InvalidPluginSource;
                    const sub = frames.getStringField(sobj, "path") orelse return error.InvalidPluginSource;
                    const cleaned = cleanRelPath(std.mem.trim(u8, sub, " \r\n\t"));
                    if (!isSafeRelativePath(cleaned)) return error.InvalidPluginSource;
                    const url_dup = try a.dupe(u8, url);
                    errdefer a.free(url_dup);
                    const path_dup = try a.dupe(u8, cleaned);
                    errdefer a.free(path_dup);
                    const ref_dup = if (frames.getStringField(sobj, "ref")) |r| try a.dupe(u8, r) else null;
                    break :blk .{ .kind = .git_subdir, .url = url_dup, .path = path_dup, .ref = ref_dup };
                } else if (std.mem.eql(u8, kind_str, "url") or std.mem.eql(u8, kind_str, "git")) {
                    const url = frames.getStringField(sobj, "url") orelse return error.InvalidPluginSource;
                    const url_dup = try a.dupe(u8, url);
                    errdefer a.free(url_dup);
                    const ref_dup = if (frames.getStringField(sobj, "ref")) |r| try a.dupe(u8, r) else null;
                    break :blk .{ .kind = .git, .url = url_dup, .ref = ref_dup };
                } else if (std.mem.eql(u8, kind_str, "github")) {
                    const repo = frames.getStringField(sobj, "repo") orelse return error.InvalidPluginSource;
                    const url_dup = try std.fmt.allocPrint(a, "https://github.com/{s}.git", .{repo});
                    errdefer a.free(url_dup);
                    const ref_dup = if (frames.getStringField(sobj, "ref")) |r| try a.dupe(u8, r) else null;
                    break :blk .{ .kind = .git, .url = url_dup, .ref = ref_dup };
                } else return error.InvalidPluginSource;
            },
            else => return error.InvalidPluginSource,
        };
        var src_owned = true;
        errdefer if (src_owned) src.deinit(a);

        var entry: MarketplaceEntry = .{
            .name = try a.dupe(u8, pname),
            .description = try a.dupe(u8, frames.getStringField(p, "description") orelse ""),
            .version = if (frames.getStringField(p, "version")) |v| try a.dupe(u8, v) else null,
            .category = if (frames.getStringField(p, "category")) |c| try a.dupe(u8, c) else null,
            .source = src,
        };
        src_owned = false;
        errdefer entry.deinit(a);

        if (p.get("keywords")) |kw_val| {
            if (kw_val == .array) {
                for (kw_val.array.items) |k| {
                    if (k == .string) try entry.keywords.append(a, try a.dupe(u8, k.string));
                }
            }
        }
        try out.plugins.append(a, entry);
    }

    return out;
}

fn validateJsonFileIfExists(a: Allocator, io: std.Io, path: []const u8, errors: *std.ArrayList([]u8), label: []const u8) !void {
    const raw = cwd.readFileAlloc(io, path, a, .limited(MAX_MANIFEST_BYTES)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => {
            try errors.append(a, try std.fmt.allocPrint(a, "Cannot read {s} ({s}): {s}", .{ label, path, @errorName(err) }));
            return;
        },
    };
    defer a.free(raw);
    var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch {
        try errors.append(a, try std.fmt.allocPrint(a, "Invalid JSON in {s} ({s})", .{ label, path }));
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        try errors.append(a, try std.fmt.allocPrint(a, "Expected JSON object in {s} ({s})", .{ label, path }));
    }
}

pub fn validatePluginDir(a: Allocator, io: std.Io, dir: []const u8) !ValidationOutcome {
    var m = parsePluginManifest(a, io, dir) catch |err| {
        var out: ValidationOutcome = .{
            .valid = false,
            .kind = .plugin,
            .name = try a.dupe(u8, ""),
            .version = try a.dupe(u8, ""),
        };
        try out.errors.append(a, try std.fmt.allocPrint(a, "Plugin manifest error: {s}", .{@errorName(err)}));
        return out;
    };
    defer m.deinit(a);

    var errors: std.ArrayList([]u8) = .empty;
    errdefer {
        for (errors.items) |e| a.free(e);
        errors.deinit(a);
    }

    for ([_]struct { rel: []const u8, label: []const u8 }{
        .{ .rel = m.hooks_path, .label = "hooks config" },
        .{ .rel = m.mcp_path, .label = "MCP config" },
        .{ .rel = m.lsp_path, .label = "LSP config" },
    }) |item| {
        const p = try std.fs.path.join(a, &.{ dir, item.rel });
        defer a.free(p);
        try validateJsonFileIfExists(a, io, p, &errors, item.label);
    }

    const components = try summarizeComponents(a, io, dir, &m);
    return .{
        .valid = errors.items.len == 0,
        .kind = .plugin,
        .name = try a.dupe(u8, m.name),
        .version = try a.dupe(u8, m.version),
        .components = components,
        .errors = errors,
    };
}

pub fn validateMarketplaceDir(a: Allocator, io: std.Io, dir: []const u8) !ValidationOutcome {
    var m = parseMarketplaceManifest(a, io, dir) catch |err| {
        var out: ValidationOutcome = .{
            .valid = false,
            .kind = .marketplace,
            .name = try a.dupe(u8, ""),
            .version = try a.dupe(u8, ""),
        };
        try out.errors.append(a, try std.fmt.allocPrint(a, "Marketplace manifest error: {s}", .{@errorName(err)}));
        return out;
    };
    defer m.deinit(a);

    var errors: std.ArrayList([]u8) = .empty;
    errdefer {
        for (errors.items) |e| a.free(e);
        errors.deinit(a);
    }

    for (m.plugins.items) |entry| {
        if (entry.source.kind == .local) {
            const pdir = try std.fs.path.join(a, &.{ dir, entry.source.path.? });
            defer a.free(pdir);
            var pv = try validatePluginDir(a, io, pdir);
            defer pv.deinit(a);
            if (!pv.valid) {
                for (pv.errors.items) |e| {
                    try errors.append(a, try std.fmt.allocPrint(a, "Plugin '{s}': {s}", .{ entry.name, e }));
                }
            }
        }
    }

    return .{
        .valid = errors.items.len == 0,
        .kind = .marketplace,
        .name = try a.dupe(u8, m.name),
        .version = try a.dupe(u8, m.version orelse "0.0.0"),
        .plugin_count = m.plugins.items.len,
        .errors = errors,
    };
}

pub fn validateDir(a: Allocator, io: std.Io, dir: []const u8) !ValidationOutcome {
    if (try findManifestFile(a, io, dir, "marketplace.json")) |mp| {
        a.free(mp);
        return validateMarketplaceDir(a, io, dir);
    }
    if (try findManifestFile(a, io, dir, "plugin.json")) |pp| {
        a.free(pp);
        return validatePluginDir(a, io, dir);
    }
    var out: ValidationOutcome = .{
        .valid = false,
        .kind = .unknown,
        .name = try a.dupe(u8, ""),
        .version = try a.dupe(u8, ""),
    };
    try out.errors.append(a, try a.dupe(u8, "No .claude-plugin/plugin.json or .claude-plugin/marketplace.json found"));
    return out;
}

fn loadRegistryScope(
    a: Allocator,
    io: std.Io,
    scope: Scope,
    base_dir: []const u8,
    res: *DiscoveryResult,
) !void {
    const reg_path = try std.fs.path.join(a, &.{ base_dir, "registry.json" });
    defer a.free(reg_path);

    const raw = cwd.readFileAlloc(io, reg_path, a, .limited(MAX_MANIFEST_BYTES)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => {
            try res.diagnostics.append(a, try std.fmt.allocPrint(a, "Failed to read {s}: {s}", .{ reg_path, @errorName(err) }));
            return;
        },
    };
    defer a.free(raw);

    var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch {
        try res.diagnostics.append(a, try std.fmt.allocPrint(a, "Invalid JSON in {s}; plugins ignored.", .{reg_path}));
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        try res.diagnostics.append(a, try std.fmt.allocPrint(a, "Invalid {s} (expected JSON object).", .{reg_path}));
        return;
    }

    const arr = parsed.value.object.get("plugins") orelse return;
    if (arr != .array) {
        try res.diagnostics.append(a, try std.fmt.allocPrint(a, "Invalid 'plugins' array in {s}.", .{reg_path}));
        return;
    }

    for (arr.array.items) |item| {
        if (item != .object) continue;
        const obj = item.object;
        const name = frames.getStringField(obj, "name") orelse continue;
        if (!isValidPluginName(name)) {
            try res.diagnostics.append(a, try std.fmt.allocPrint(a, "Invalid plugin name '{s}' in {s}; skipped.", .{ name, reg_path }));
            continue;
        }
        const root_dir = if (frames.getStringField(obj, "root")) |r|
            try a.dupe(u8, r)
        else
            try std.fs.path.join(a, &.{ base_dir, "installed", name });
        errdefer a.free(root_dir);

        var manifest = parsePluginManifest(a, io, root_dir) catch |err| {
            try res.diagnostics.append(a, try std.fmt.allocPrint(a, "Plugin '{s}' at {s} failed to load ({s}); skipped.", .{ name, root_dir, @errorName(err) }));
            a.free(root_dir);
            continue;
        };
        errdefer manifest.deinit(a);

        const components = summarizeComponents(a, io, root_dir, &manifest) catch ComponentSummary{};
        const enabled = frames.getBoolField(obj, "enabled") orelse true;
        const source = frames.getStringField(obj, "source") orelse "";
        const mkt = frames.getStringField(obj, "marketplace");

        const p: InstalledPlugin = .{
            .name = try a.dupe(u8, manifest.name),
            .scope = scope,
            .root_dir = root_dir,
            .version = try a.dupe(u8, frames.getStringField(obj, "version") orelse manifest.version),
            .description = try a.dupe(u8, frames.getStringField(obj, "description") orelse manifest.description),
            .source = try a.dupe(u8, source),
            .marketplace = if (mkt) |mv| try a.dupe(u8, mv) else null,
            .enabled = enabled,
            .manifest = manifest,
            .components = components,
        };
        try res.plugins.append(a, p);
    }
}

pub fn discoverInstalled(a: Allocator, io: std.Io, workspace: []const u8, home_dir: []const u8) !DiscoveryResult {
    var res: DiscoveryResult = .{};
    errdefer res.deinit(a);

    const user_base = try pluginsBaseDir(a, .user, workspace, home_dir);
    defer a.free(user_base);
    const proj_base = try pluginsBaseDir(a, .project, workspace, home_dir);
    defer a.free(proj_base);

    try loadRegistryScope(a, io, .user, user_base, &res);
    if (!std.mem.eql(u8, user_base, proj_base)) {
        try loadRegistryScope(a, io, .project, proj_base, &res);
    }

    return res;
}

fn updateRegistryEnabled(a: Allocator, io: std.Io, reg_path: []const u8, name: []const u8, enabled: bool) !bool {
    const raw = cwd.readFileAlloc(io, reg_path, a, .limited(MAX_MANIFEST_BYTES)) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer a.free(raw);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, aa, raw, .{});
    if (parsed.value != .object) return error.InvalidPluginRegistry;
    const arr = parsed.value.object.get("plugins") orelse return false;
    if (arr != .array) return error.InvalidPluginRegistry;

    var found = false;
    for (arr.array.items) |*item| {
        if (item.* != .object) continue;
        const pname = frames.getStringField(item.object, "name") orelse continue;
        if (std.mem.eql(u8, pname, name)) {
            try item.object.put(aa, "enabled", .{ .bool = enabled });
            found = true;
            break;
        }
    }
    if (!found) return false;

    const encoded = try std.json.Stringify.valueAlloc(aa, parsed.value, .{ .whitespace = .indent_2 });
    const with_nl = try std.fmt.allocPrint(aa, "{s}\n", .{encoded});
    try atomicWriteFile(a, io, reg_path, with_nl, .fromMode(0o600));
    return true;
}

fn registryContains(a: Allocator, io: std.Io, reg_path: []const u8, name: []const u8) bool {
    const raw = cwd.readFileAlloc(io, reg_path, a, .limited(MAX_MANIFEST_BYTES)) catch return false;
    defer a.free(raw);
    var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const arr = parsed.value.object.get("plugins") orelse return false;
    if (arr != .array) return false;
    for (arr.array.items) |item| {
        if (item != .object) continue;
        if (frames.getStringField(item.object, "name")) |pname| {
            if (std.mem.eql(u8, pname, name)) return true;
        }
    }
    return false;
}

/// The scope `setEnabled(null)` would update, resolved before taking a lock.
pub fn locateScope(
    a: Allocator,
    io: std.Io,
    workspace: []const u8,
    home_dir: []const u8,
    name: []const u8,
) !?Scope {
    const proj_path = try registryPath(a, .project, workspace, home_dir);
    defer a.free(proj_path);
    if (registryContains(a, io, proj_path, name)) return .project;
    const user_path = try registryPath(a, .user, workspace, home_dir);
    defer a.free(user_path);
    if (!std.mem.eql(u8, user_path, proj_path) and registryContains(a, io, user_path, name)) return .user;
    return null;
}

pub fn setEnabled(
    a: Allocator,
    io: std.Io,
    workspace: []const u8,
    home_dir: []const u8,
    name: []const u8,
    scope_opt: ?Scope,
    enabled: bool,
) !Scope {
    const sc = scope_opt orelse try locateScope(a, io, workspace, home_dir, name) orelse return error.PluginNotFound;
    const reg_path = try registryPath(a, sc, workspace, home_dir);
    defer a.free(reg_path);
    if (try updateRegistryEnabled(a, io, reg_path, name, enabled)) return sc;
    return error.PluginNotFound;
}

pub fn stateJson(a: Allocator, io: std.Io, workspace: []const u8, home_dir: []const u8) ![]u8 {
    var disc = try discoverInstalled(a, io, workspace, home_dir);
    defer disc.deinit(a);

    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("{\"plugins\":[");
    for (disc.plugins.items, 0..) |p, idx| {
        if (idx > 0) try w.writeByte(',');
        var o = try frames.JsonObject.init(a);
        defer o.deinit();
        try o.str("name", p.name);
        try o.str("version", p.version);
        try o.str("description", p.description);
        try o.str("scope", p.scope.toString());
        try o.boolean("enabled", p.enabled);
        try o.str("source", p.source);
        try o.optStr("marketplace", p.marketplace);
        try o.str("root_dir", p.root_dir);
        const obj = try o.finish();
        defer a.free(obj);
        // Splice nested components object before closing brace.
        try w.writeAll(obj[0 .. obj.len - 1]);
        try w.print(
            ",\"components\":{{\"skills\":{d},\"commands\":{d},\"prompts\":{d},\"agents\":{d},\"hooks\":{d},\"mcp_servers\":{d},\"lsp_servers\":{d}}}}}",
            .{
                p.components.skills,
                p.components.commands,
                p.components.prompts,
                p.components.agents,
                p.components.hooks,
                p.components.mcp_servers,
                p.components.lsp_servers,
            },
        );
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

fn writeTmpFile(io: std.Io, path: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
    var f = try cwd.createFile(io, path, .{ .permissions = .fromMode(0o644) });
    defer f.close(io);
    try f.writeStreamingAll(io, content);
}

test "expandPluginRoot replaces CLAUDE_PLUGIN_ROOT and PYLON_PLUGIN_ROOT" {
    const a = std.testing.allocator;
    const out = try expandPluginRoot(a, "${CLAUDE_PLUGIN_ROOT}/bin/run --dir ${PYLON_PLUGIN_ROOT}/data", "/tmp/plug");
    defer a.free(out);
    try std.testing.expectEqualStrings("/tmp/plug/bin/run --dir /tmp/plug/data", out);
}

test "parsePluginManifest and validatePluginDir handle valid and invalid plugins" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var buf: [128]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&buf, "/tmp/pylon_plug_test_{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer cwd.deleteTree(io, tmp) catch {};

    const plug_dir = try std.fmt.allocPrint(a, "{s}/my-plugin", .{tmp});
    defer a.free(plug_dir);
    // Clean up helper strings in arena for test simplicity
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    try writeTmpFile(io, try std.fmt.allocPrint(aa, "{s}/.claude-plugin/plugin.json", .{plug_dir}),
        \\{"name":"my-plugin","version":"1.2.3","description":"Test kit","author":{"name":"Alice"}}
    );
    try writeTmpFile(io, try std.fmt.allocPrint(aa, "{s}/skills/rev/SKILL.md", .{plug_dir}), "---\nname: rev\ndescription: Review\n---\nBody\n");
    try writeTmpFile(io, try std.fmt.allocPrint(aa, "{s}/commands/ping.md", .{plug_dir}), "Ping!");
    try writeTmpFile(io, try std.fmt.allocPrint(aa, "{s}/agents/sec.md", .{plug_dir}), "---\ndescription: Security\n---\nAudit\n");
    try writeTmpFile(io, try std.fmt.allocPrint(aa, "{s}/hooks/hooks.json", .{plug_dir}), "{\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"true\"}]}]}");
    try writeTmpFile(io, try std.fmt.allocPrint(aa, "{s}/.mcp.json", .{plug_dir}), "{\"mcpServers\":{\"srv\":{\"command\":\"echo\"}}}");

    var val = try validatePluginDir(a, io, plug_dir);
    defer val.deinit(a);
    try std.testing.expect(val.valid);
    try std.testing.expectEqualStrings("my-plugin", val.name);
    try std.testing.expectEqualStrings("1.2.3", val.version);
    try std.testing.expectEqual(@as(usize, 1), val.components.skills);
    try std.testing.expectEqual(@as(usize, 1), val.components.commands);
    try std.testing.expectEqual(@as(usize, 1), val.components.agents);
    try std.testing.expectEqual(@as(usize, 1), val.components.hooks);
    try std.testing.expectEqual(@as(usize, 1), val.components.mcp_servers);

    // Invalid hooks.json should fail validation
    try writeTmpFile(io, try std.fmt.allocPrint(aa, "{s}/hooks/hooks.json", .{plug_dir}), "{bad json");
    var bad = try validatePluginDir(a, io, plug_dir);
    defer bad.deinit(a);
    try std.testing.expect(!bad.valid);
    try std.testing.expect(bad.errors.items.len > 0);
}

test "parseMarketplaceManifest parses local and git-subdir entries" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    var buf: [128]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&buf, "/tmp/pylon_mkt_test_{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer cwd.deleteTree(io, tmp) catch {};

    try writeTmpFile(io, try std.fmt.allocPrint(aa, "{s}/.claude-plugin/marketplace.json", .{tmp}),
        \\{
        \\  "name": "team-mkt",
        \\  "owner": { "name": "Tools", "email": "tools@example.com" },
        \\  "plugins": [
        \\    { "name": "local-kit", "description": "Local", "source": "./plugins/local-kit", "keywords": ["lint"] },
        \\    { "name": "remote-kit", "description": "Remote", "source": { "source": "git-subdir", "url": "https://example.com/r.git", "path": "p/remote", "ref": "main" } }
        \\  ]
        \\}
    );
    var m = try parseMarketplaceManifest(a, io, tmp);
    defer m.deinit(a);
    try std.testing.expectEqualStrings("team-mkt", m.name);
    try std.testing.expectEqual(@as(usize, 2), m.plugins.items.len);
    const loc = m.findPlugin("local-kit").?;
    try std.testing.expectEqual(MarketplaceSourceKind.local, loc.source.kind);
    try std.testing.expectEqualStrings("plugins/local-kit", loc.source.path.?);
    const rem = m.findPlugin("remote-kit").?;
    try std.testing.expectEqual(MarketplaceSourceKind.git_subdir, rem.source.kind);
    try std.testing.expectEqualStrings("main", rem.source.ref.?);
}

test "discoverInstalled and setEnabled manage user and project plugin registries" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    var buf: [128]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&buf, "/tmp/pylon_reg_test_{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer cwd.deleteTree(io, tmp) catch {};

    const home = try std.fmt.allocPrint(aa, "{s}/home", .{tmp});
    const ws = try std.fmt.allocPrint(aa, "{s}/ws", .{tmp});
    const plug_dir = try std.fmt.allocPrint(aa, "{s}/plugins/installed/alpha", .{home});
    try writeTmpFile(io, try std.fmt.allocPrint(aa, "{s}/.claude-plugin/plugin.json", .{plug_dir}),
        \\{"name":"alpha","version":"1.0.0","description":"Alpha plugin"}
    );
    const reg_json = try std.fmt.allocPrint(aa, "{{\"plugins\":[{{\"name\":\"alpha\",\"version\":\"1.0.0\",\"source\":\"/src\",\"enabled\":true}}]}}\n", .{});
    try writeTmpFile(io, try std.fmt.allocPrint(aa, "{s}/plugins/registry.json", .{home}), reg_json);

    var disc = try discoverInstalled(a, io, ws, home);
    defer disc.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), disc.plugins.items.len);
    try std.testing.expect(disc.plugins.items[0].enabled);

    const sc = try setEnabled(a, io, ws, home, "alpha", null, false);
    try std.testing.expectEqual(Scope.user, sc);

    var disc2 = try discoverInstalled(a, io, ws, home);
    defer disc2.deinit(a);
    try std.testing.expect(!disc2.plugins.items[0].enabled);

    const json = try stateJson(a, io, ws, home);
    defer a.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"name\":\"alpha\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"enabled\":false") != null);
}
