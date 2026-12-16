//! Native plugin and marketplace management CLI.
const std = @import("std");
const core = @import("../../../core/protocol/management.zig");
const store = @import("manage_store.zig");
const snap = @import("manage_snapshot.zig");
const plugins = @import("../plugins/store.zig");
const review = @import("../plugins/review.zig");
const sources = @import("package_source.zig");

const Value = std.json.Value;
const cwd = std.Io.Dir.cwd();
const eq = core.eq;

pub const help =
    \\Usage:
    \\  pylon-agent plugin validate <path>
    \\  pylon-agent plugin install <path|git-url|npm:spec|name[@marketplace]> [--local] [--force]
    \\  pylon-agent plugin list [--local] [--json]
    \\  pylon-agent plugin enable <name> [--local]
    \\  pylon-agent plugin disable <name> [--local]
    \\  pylon-agent plugin update [name] [--local]
    \\  pylon-agent plugin remove <name> [--local]
    \\  pylon-agent plugin search [query] [--json]
    \\  pylon-agent plugin marketplace add <path-or-git-url> [--force]
    \\  pylon-agent plugin marketplace list [--json]
    \\  pylon-agent plugin marketplace update [name]
    \\  pylon-agent plugin marketplace remove <name>
    \\
    \\Use --local to install or manage plugins in the current workspace's .pylon/plugins directory.
    \\Without --local, plugins are installed under PYLON_HOME/plugins.
    \\For install, named update or marketplace add, --expect-local=<absolute-path> forbids fetching.
    \\The picker supplies --expect-source=<digest> to verify a remote plugin or a registered marketplace.
;

const expect_local_flag = "--expect-local=";
const expect_source_flag = "--expect-source=";
const Expected = struct {
    dir: ?[]const u8 = null,
    digest: ?[]const u8 = null,

    fn checkDirect(self: Expected, ctx: *core.Context, spec: []const u8) !void {
        if (sources.remotePath(spec)) {
            if (self.dir != null) return ctx.fail(changed_source);
            if (self.digest) |d| if (!eq(d, (try review.direct(ctx.allocator, spec)).digest)) return ctx.fail(changed_source);
        } else if (self.digest != null) return ctx.fail(changed_source);
    }
};
const changed_source = "Plugin source changed. Refresh /plugins and review the source again.";

const RegistryEntry = struct {
    name: []const u8,
    version: []const u8,
    description: []const u8,
    source: []const u8,
    marketplace: ?[]const u8 = null,
    enabled: bool = true,
    installed_at_ms: i64 = 0,
};

const RegistryFile = struct {
    plugins: []RegistryEntry = &.{},
};

const MarketplaceRecord = struct {
    name: []const u8,
    source: []const u8,
    kind: []const u8,
    local_dir: []const u8,
    added_at_ms: i64 = 0,
};

const MarketplacesFile = struct {
    marketplaces: []MarketplaceRecord = &.{},
};

pub fn run(ctx: *core.Context, argv: []const []const u8) ![]const u8 {
    if (argv.len == 0) return ctx.fail(help);
    const sub = argv[0];
    const rest = argv[1..];
    if (eq(sub, "validate")) return cmdValidate(ctx, rest);
    if (eq(sub, "install") or eq(sub, "add")) return cmdInstall(ctx, rest);
    if (eq(sub, "list") or eq(sub, "ls")) return cmdList(ctx, rest);
    if (eq(sub, "enable")) return cmdSetEnabled(ctx, rest, true);
    if (eq(sub, "disable")) return cmdSetEnabled(ctx, rest, false);
    if (eq(sub, "update")) return cmdUpdate(ctx, rest);
    if (eq(sub, "remove") or eq(sub, "uninstall") or eq(sub, "rm")) return cmdRemove(ctx, rest);
    if (eq(sub, "search")) return cmdSearch(ctx, rest);
    if (eq(sub, "marketplace") or eq(sub, "mkt")) return cmdMarketplace(ctx, rest);
    return ctx.fail(help);
}

fn userHome(ctx: *core.Context) ![]const u8 {
    return store.canonical(ctx, try std.fs.path.resolve(ctx.allocator, &.{ ctx.paths.workspace, ctx.paths.home }));
}

fn projectRoot(ctx: *core.Context) ![]const u8 {
    return store.canonical(ctx, ctx.paths.workspace);
}

fn lockHome(ctx: *core.Context, local: bool) ![]const u8 {
    if (!local) return userHome(ctx);
    const proj = try projectRoot(ctx);
    const home = try store.join(ctx, &.{ proj, ".pylon" });
    const uh = try userHome(ctx);
    if (eq(home, uh)) return ctx.fail("The project .pylon directory is also PYLON_HOME. Use a separate workspace.");
    // The workspace is agent-writable: a symlink here would redirect project
    // plugin operations (including remove/delete) into the user's install.
    const plugins_dir = try store.join(ctx, &.{ home, "plugins" });
    const registry_path = try store.join(ctx, &.{ plugins_dir, "registry.json" });
    const installed_dir = try store.join(ctx, &.{ plugins_dir, "installed" });
    for ([_][]const u8{ home, plugins_dir, registry_path, installed_dir }) |path| {
        if (try store.stat(ctx, path, false)) |info| {
            if (info.kind == .sym_link) return store.fail(ctx, "Project plugin path must not be a symlink: {s}", .{path});
        }
    }
    return home;
}

fn isGitUrl(s: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(s, "https://")) return true;
    if (std.ascii.startsWithIgnoreCase(s, "http://")) return true;
    if (std.ascii.startsWithIgnoreCase(s, "file://")) return true;
    if (std.ascii.startsWithIgnoreCase(s, "git:") or std.ascii.startsWithIgnoreCase(s, "github:")) return true;
    if (std.ascii.startsWithIgnoreCase(s, "ssh://")) return true;
    if (std.ascii.startsWithIgnoreCase(s, "git@")) return true;
    return false;
}

fn isGithubShorthand(s: []const u8) bool {
    if (s.len == 0 or s[0] == '.' or s[0] == '/' or std.mem.indexOf(u8, s, "://") != null or std.mem.indexOf(u8, s, ":") != null) return false;
    var parts = std.mem.splitScalar(u8, s, '/');
    const owner = parts.next() orelse return false;
    const repo = parts.next() orelse return false;
    if (parts.next() != null) return false;
    if (owner.len == 0 or repo.len == 0) return false;
    for (owner) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) return false;
    for (repo) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) return false;
    return true;
}

const runGit = sources.run;
const cloneGit = sources.clone;

fn readRegistry(ctx: *core.Context, reg_path: []const u8) !std.ArrayList(RegistryEntry) {
    var out: std.ArrayList(RegistryEntry) = .empty;
    const raw = cwd.readFileAlloc(ctx.io, reg_path, ctx.allocator, .limited(plugins.MAX_MANIFEST_BYTES)) catch |err| switch (err) {
        error.FileNotFound => return out,
        else => return err,
    };
    const parsed = std.json.parseFromSlice(RegistryFile, ctx.allocator, raw, .{ .ignore_unknown_fields = true }) catch
        return store.fail(ctx, "Invalid JSON in {s}", .{reg_path});
    try out.appendSlice(ctx.allocator, parsed.value.plugins);
    return out;
}

fn writeRegistry(ctx: *core.Context, reg_path: []const u8, entries: []const RegistryEntry) !void {
    try store.writeObject(ctx, reg_path, .{ .plugins = entries });
}

fn readMarketplaces(ctx: *core.Context, mkt_path: []const u8) !std.ArrayList(MarketplaceRecord) {
    var out: std.ArrayList(MarketplaceRecord) = .empty;
    const raw = cwd.readFileAlloc(ctx.io, mkt_path, ctx.allocator, .limited(plugins.MAX_MANIFEST_BYTES)) catch |err| switch (err) {
        error.FileNotFound => return out,
        else => return err,
    };
    const parsed = std.json.parseFromSlice(MarketplacesFile, ctx.allocator, raw, .{ .ignore_unknown_fields = true }) catch
        return store.fail(ctx, "Invalid JSON in {s}", .{mkt_path});
    try out.appendSlice(ctx.allocator, parsed.value.marketplaces);
    return out;
}

fn writeMarketplaces(ctx: *core.Context, mkt_path: []const u8, records: []const MarketplaceRecord) !void {
    try store.writeObject(ctx, mkt_path, .{ .marketplaces = records });
}

fn cmdValidate(ctx: *core.Context, argv: []const []const u8) ![]const u8 {
    if (argv.len != 1 or argv[0].len == 0 or argv[0][0] == '-') return ctx.fail("Usage: pylon-agent plugin validate <path>");
    const target = try core.path(ctx, argv[0]);
    var res = try plugins.validateDir(ctx.allocator, ctx.io, target);
    defer res.deinit(ctx.allocator);
    if (!res.valid) {
        const joined = try std.mem.join(ctx.allocator, "; ", res.errors.items);
        return store.fail(ctx, "Validation failed: {s}", .{joined});
    }
    return switch (res.kind) {
        .plugin => std.fmt.allocPrint(
            ctx.allocator,
            "Valid plugin: {s} ({s}) [skills={d}, commands={d}, prompts={d}, agents={d}, hooks={d}, mcp={d}, lsp={d}]",
            .{
                res.name,
                res.version,
                res.components.skills,
                res.components.commands,
                res.components.prompts,
                res.components.agents,
                res.components.hooks,
                res.components.mcp_servers,
                res.components.lsp_servers,
            },
        ),
        .marketplace => std.fmt.allocPrint(
            ctx.allocator,
            "Valid marketplace: {s} ({s}) [{d} plugin(s)]",
            .{ res.name, res.version, res.plugin_count },
        ),
        .unknown => ctx.fail("No plugin or marketplace manifest found"),
    };
}

const ResolvedSource = struct {
    dir: []const u8,
    canonical_source: []const u8,
    marketplace: ?[]const u8 = null,
    stage_dir: ?[]const u8 = null,
};

fn resolvePluginSource(
    ctx: *core.Context,
    spec: []const u8,
    user_home: []const u8,
    stage_parent: []const u8,
    expected: Expected,
) !ResolvedSource {
    // An explicit name@marketplace must resolve to the selected registry.
    // Use ./name@marketplace for a local directory with the same spelling.
    const qualified = if (std.mem.indexOfScalar(u8, spec, '@')) |at|
        plugins.isValidPluginName(spec[0..at]) and plugins.isValidPluginName(spec[at + 1 ..])
    else
        false;
    if (!qualified) {
        if (expected.dir != null and !std.fs.path.isAbsolute(spec)) return ctx.fail(changed_source);
        try expected.checkDirect(ctx, spec);
        if (try sources.parse(ctx, spec)) |origin| {
            const checkout = try sources.fetch(ctx, origin, stage_parent);
            return .{ .dir = checkout.dir, .canonical_source = spec, .stage_dir = checkout.stage };
        }
        const local_path = try core.path(ctx, spec);
        if (try store.stat(ctx, local_path, true)) |st| {
            if (st.kind == .directory) {
                const canon = try store.canonical(ctx, local_path);
                return .{ .dir = canon, .canonical_source = canon };
            }
        }
    }

    // Registered marketplace lookup: <name> or <name>@<marketplace>
    var plugin_name = spec;
    var mkt_filter: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, spec, '@')) |at| {
        plugin_name = spec[0..at];
        mkt_filter = spec[at + 1 ..];
        if (plugin_name.len == 0 or mkt_filter.?.len == 0) {
            return ctx.fail("Invalid plugin spec. Expected <name> or <name>@<marketplace>.");
        }
    }

    const mkt_reg_path = try plugins.marketplacesRegistryPath(ctx.allocator, user_home);
    const markets = try readMarketplaces(ctx, mkt_reg_path);
    if (markets.items.len == 0) {
        return store.fail(ctx, "Plugin source '{s}' was not found locally and no marketplaces are registered.", .{spec});
    }

    const Match = struct { mkt_name: []const u8, mkt_kind: []const u8, mkt_dir: []const u8, entry: plugins.MarketplaceEntry };
    var matches: std.ArrayList(Match) = .empty;
    for (markets.items) |mkt| {
        if (mkt_filter) |mf| {
            if (!eq(mkt.name, mf)) continue;
        }
        var manifest = plugins.parseMarketplaceManifest(ctx.allocator, ctx.io, mkt.local_dir) catch continue;
        if (manifest.findPlugin(plugin_name)) |entry| {
            // Clone fields needed before manifest deinit or keep manifest alive in arena (CLI uses arena!).
            try matches.append(ctx.allocator, .{ .mkt_name = mkt.name, .mkt_kind = mkt.kind, .mkt_dir = mkt.local_dir, .entry = entry.* });
        }
    }

    if (matches.items.len == 0) {
        if (mkt_filter) |mf| return store.fail(ctx, "Plugin '{s}' was not found in marketplace '{s}'.", .{ plugin_name, mf });
        return store.fail(ctx, "Plugin '{s}' was not found in any registered marketplace.", .{plugin_name});
    }
    if (matches.items.len > 1) {
        return store.fail(ctx, "Multiple marketplaces provide '{s}'; specify {s}@<marketplace>.", .{ plugin_name, plugin_name });
    }

    const m = matches.items[0];
    if (expected.dir != null and m.entry.source.kind != .local) return ctx.fail(changed_source);
    if (expected.digest) |d| {
        if (m.entry.source.kind == .local or !eq(d, (try review.entry(ctx.allocator, m.mkt_name, m.entry.source)).digest))
            return ctx.fail(changed_source);
    }
    switch (m.entry.source.kind) {
        .local => {
            const mkt_root = try store.canonical(ctx, m.mkt_dir);
            const pdir = try store.canonical(ctx, try store.join(ctx, &.{ mkt_root, m.entry.source.path.? }));
            if (!isWithinDir(mkt_root, pdir)) return ctx.fail("Marketplace plugin path escapes marketplace directory.");
            if (eq(m.mkt_kind, "git")) try sources.rejectSymlinks(ctx, pdir);
            return .{ .dir = pdir, .canonical_source = plugin_name, .marketplace = m.mkt_name };
        },
        .git => {
            var origin = (try sources.parse(ctx, m.entry.source.url.?)) orelse return ctx.fail("Expected Git source.");
            if (origin.kind != .git) return ctx.fail("Expected Git source.");
            if (m.entry.source.ref) |r| origin.ref = r;
            const checkout = try sources.fetch(ctx, origin, stage_parent);
            return .{ .dir = checkout.dir, .canonical_source = plugin_name, .marketplace = m.mkt_name, .stage_dir = checkout.stage };
        },
        .git_subdir => {
            var origin = (try sources.parse(ctx, m.entry.source.url.?)) orelse return ctx.fail("Expected Git source.");
            if (origin.kind != .git) return ctx.fail("Expected Git source.");
            if (m.entry.source.ref) |r| origin.ref = r;
            const checkout = try sources.fetch(ctx, origin, stage_parent);
            errdefer checkout.deinit(ctx);
            const repo_root = try store.canonical(ctx, checkout.dir);
            const sub_dir = try store.canonical(ctx, try store.join(ctx, &.{ repo_root, m.entry.source.path.? }));
            if (!isWithinDir(repo_root, sub_dir)) return ctx.fail("Marketplace git-subdir escapes repository.");
            return .{ .dir = sub_dir, .canonical_source = plugin_name, .marketplace = m.mkt_name, .stage_dir = checkout.stage };
        },
    }
}

fn isWithinDir(root: []const u8, path: []const u8) bool {
    const r = std.mem.trimEnd(u8, root, "/");
    if (r.len == 0) return path.len > 0 and path[0] == '/';
    if (!std.mem.startsWith(u8, path, r)) return false;
    return path.len == r.len or path[r.len] == '/';
}

fn restoreBackup(ctx: *core.Context, backup: []const u8, dest: []const u8) !void {
    cwd.rename(backup, cwd, dest, ctx.io) catch |err|
        return store.fail(ctx, "Plugin rollback failed ({s}). Previous plugin retained at {s}.", .{ @errorName(err), backup });
}

fn installOne(
    ctx: *core.Context,
    base: []const u8,
    scope: plugins.Scope,
    project_ws: ?[]const u8,
    spec: []const u8,
    explicit_mkt: ?[]const u8,
    force: bool,
    update_name: ?[]const u8,
    expected: Expected,
) ![]const u8 {
    const a = ctx.allocator;
    const uh = try userHome(ctx);
    const resolved = try resolvePluginSource(ctx, spec, uh, base, expected);
    defer if (resolved.stage_dir) |sd| cwd.deleteTree(ctx.io, sd) catch {};
    if (expected.dir) |dir| if (!eq(dir, resolved.dir)) return ctx.fail(changed_source);

    var val = try plugins.validatePluginDir(a, ctx.io, resolved.dir);
    defer val.deinit(a);
    if (!val.valid) {
        const joined = try std.mem.join(a, "; ", val.errors.items);
        return store.fail(ctx, "Invalid plugin at {s}: {s}", .{ resolved.dir, joined });
    }

    if (update_name) |original| {
        if (!eq(val.name, original)) return store.fail(ctx, "Cannot update plugin '{s}': source manifest names plugin '{s}'.", .{ original, val.name });
    }
    if (resolved.marketplace != null and !eq(val.name, resolved.canonical_source))
        return store.fail(ctx, "Marketplace plugin '{s}' has a different manifest name '{s}'.", .{ resolved.canonical_source, val.name });

    const installed_root = try store.join(ctx, &.{ base, "installed" });
    try cwd.createDirPath(ctx.io, installed_root);
    const dest = try store.join(ctx, &.{ installed_root, val.name });
    const reg_path = try store.join(ctx, &.{ base, "registry.json" });

    var entries = try readRegistry(ctx, reg_path);
    var existing_idx: ?usize = null;
    var enabled_state = true;
    for (entries.items, 0..) |entry, idx| {
        if (eq(entry.name, val.name)) {
            existing_idx = idx;
            if (update_name != null) enabled_state = entry.enabled;
            break;
        }
    }
    if (existing_idx != null and !force and update_name == null) {
        return store.fail(ctx, "Plugin '{s}' is already installed ({s}). Use --force or 'pylon-agent plugin update {s}'.", .{ val.name, scope.toString(), val.name });
    }

    const tmp_new = try store.join(ctx, &.{ installed_root, try std.fmt.allocPrint(a, ".new-{s}-{s}", .{ val.name, try core.uuid(ctx) }) });
    defer cwd.deleteTree(ctx.io, tmp_new) catch {};
    const tmp_old = try store.join(ctx, &.{ installed_root, try std.fmt.allocPrint(a, ".old-{s}-{s}", .{ val.name, try core.uuid(ctx) }) });
    try snap.copy(ctx, resolved.dir, tmp_new, project_ws);
    var manifest = try plugins.parsePluginManifest(a, ctx.io, tmp_new);
    defer manifest.deinit(a);
    const now_ms = std.Io.Clock.real.now(ctx.io).toMilliseconds();
    const mkt_val = explicit_mkt orelse resolved.marketplace;
    const rec: RegistryEntry = .{
        .name = val.name,
        .version = manifest.version,
        .description = manifest.description,
        .source = resolved.canonical_source,
        .marketplace = mkt_val,
        .enabled = enabled_state,
        .installed_at_ms = now_ms,
    };

    if (existing_idx) |idx| {
        entries.items[idx] = rec;
    } else {
        try entries.append(a, rec);
    }
    const had_dest = try store.stat(ctx, dest, false) != null;
    if (had_dest) try cwd.rename(dest, cwd, tmp_old, ctx.io);
    cwd.rename(tmp_new, cwd, dest, ctx.io) catch |err| {
        if (had_dest) try restoreBackup(ctx, tmp_old, dest);
        return err;
    };
    writeRegistry(ctx, reg_path, entries.items) catch |err| {
        cwd.rename(dest, cwd, tmp_new, ctx.io) catch |rollback| {
            if (had_dest) return store.fail(ctx, "Registry update failed ({s}). Cannot remove replacement ({s}). Previous plugin retained at {s}.", .{ @errorName(err), @errorName(rollback), tmp_old });
            return store.fail(ctx, "Registry update failed ({s}). Cannot remove unregistered plugin at {s} ({s}).", .{ @errorName(err), dest, @errorName(rollback) });
        };
        if (had_dest) try restoreBackup(ctx, tmp_old, dest);
        return err;
    };
    if (had_dest) cwd.deleteTree(ctx.io, tmp_old) catch |err|
        std.log.warn("Cannot remove old plugin at {s}: {s}", .{ tmp_old, @errorName(err) });

    const verb = if (update_name != null) "Updated" else "Installed";
    return std.fmt.allocPrint(
        ctx.allocator,
        "{s} plugin {s} ({s}) [{s}] (skills={d}, commands={d}, prompts={d}, agents={d}, hooks={d}, mcp={d}, lsp={d})",
        .{
            verb,
            val.name,
            manifest.version,
            scope.toString(),
            val.components.skills,
            val.components.commands,
            val.components.prompts,
            val.components.agents,
            val.components.hooks,
            val.components.mcp_servers,
            val.components.lsp_servers,
        },
    );
}

fn cmdInstall(ctx: *core.Context, argv: []const []const u8) ![]const u8 {
    var local = false;
    var force = false;
    var expected: Expected = .{};
    var target: ?[]const u8 = null;
    for (argv) |arg| {
        if (eq(arg, "--local")) {
            local = true;
        } else if (eq(arg, "--force")) {
            force = true;
        } else if (std.mem.startsWith(u8, arg, expect_local_flag)) {
            expected.dir = arg[expect_local_flag.len..];
        } else if (std.mem.startsWith(u8, arg, expect_source_flag)) {
            expected.digest = arg[expect_source_flag.len..];
        } else if (arg.len > 0 and arg[0] == '-') {
            return ctx.fail(help);
        } else if (target == null) {
            target = arg;
        } else {
            return ctx.fail(help);
        }
    }
    const spec = target orelse return ctx.fail("Usage: pylon-agent plugin install <path|git-url|npm:spec|name[@marketplace]> [--local] [--force]");
    const lhome = try lockHome(ctx, local);
    const lock = try store.lock(ctx, lhome);
    defer lock.deinit();

    const base = try store.join(ctx, &.{ lhome, "plugins" });
    const proj: ?[]const u8 = if (local) try projectRoot(ctx) else null;
    return installOne(ctx, base, if (local) .project else .user, proj, spec, null, force, null, expected);
}

fn cmdList(ctx: *core.Context, argv: []const []const u8) ![]const u8 {
    var local = false;
    var json_out = false;
    for (argv) |arg| {
        if (eq(arg, "--local")) {
            local = true;
        } else if (eq(arg, "--json")) {
            json_out = true;
        } else {
            return ctx.fail(help);
        }
    }
    const uh = try userHome(ctx);
    if (json_out and !local) {
        return plugins.stateJson(ctx.allocator, ctx.io, ctx.paths.workspace, uh);
    }
    var disc = try plugins.discoverInstalled(ctx.allocator, ctx.io, ctx.paths.workspace, uh);
    defer disc.deinit(ctx.allocator);

    if (json_out) {
        var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
        errdefer aw.deinit();
        try aw.writer.writeAll("{\"plugins\":[");
        var first = true;
        for (disc.plugins.items) |p| {
            if (local and p.scope != .project) continue;
            if (!first) try aw.writer.writeByte(',');
            first = false;
            try aw.writer.print("{{\"name\":{s},\"version\":{s},\"scope\":\"{s}\",\"enabled\":{s}}}", .{
                try core.stringify(ctx.allocator, p.name),
                try core.stringify(ctx.allocator, p.version),
                p.scope.toString(),
                if (p.enabled) "true" else "false",
            });
        }
        try aw.writer.writeAll("],\"diagnostics\":[");
        for (disc.diagnostics.items, 0..) |d, i| {
            if (i > 0) try aw.writer.writeByte(',');
            try aw.writer.writeAll(try core.stringify(ctx.allocator, d));
        }
        try aw.writer.writeAll("]}");
        return aw.toOwnedSlice();
    }

    var lines: std.ArrayList([]const u8) = .empty;
    for (disc.plugins.items) |p| {
        if (local and p.scope != .project) continue;
        try lines.append(ctx.allocator, try std.fmt.allocPrint(
            ctx.allocator,
            "{s} ({s}) [{s}] {s} · skills:{d} cmds:{d} prompts:{d} agents:{d} hooks:{d} mcp:{d}",
            .{
                p.name,
                p.version,
                p.scope.toString(),
                if (p.enabled) "enabled" else "disabled",
                p.components.skills,
                p.components.commands,
                p.components.prompts,
                p.components.agents,
                p.components.hooks,
                p.components.mcp_servers,
            },
        ));
    }
    if (lines.items.len == 0 and disc.diagnostics.items.len == 0) return "No installed plugins.";
    for (disc.diagnostics.items) |d| {
        try lines.append(ctx.allocator, try std.fmt.allocPrint(ctx.allocator, "warning: {s}", .{d}));
    }
    return std.mem.join(ctx.allocator, "\n", lines.items);
}

fn cmdSetEnabled(ctx: *core.Context, argv: []const []const u8, enabled: bool) ![]const u8 {
    var local = false;
    var name: ?[]const u8 = null;
    for (argv) |arg| {
        if (eq(arg, "--local")) {
            local = true;
        } else if (arg.len > 0 and arg[0] == '-') {
            return ctx.fail(help);
        } else if (name == null) {
            name = arg;
        } else {
            return ctx.fail(help);
        }
    }
    const target_name = name orelse return ctx.fail(if (enabled) "Usage: pylon-agent plugin enable <name> [--local]" else "Usage: pylon-agent plugin disable <name> [--local]");
    const uh = try userHome(ctx);
    // Resolve the scope before locking so the lock and the modified registry match.
    const scope: plugins.Scope = if (local) .project else (try plugins.locateScope(ctx.allocator, ctx.io, ctx.paths.workspace, uh, target_name) orelse return store.fail(ctx, "Plugin '{s}' is not installed.", .{target_name}));
    const lhome = if (scope == .project) try lockHome(ctx, true) else uh;
    const lock = try store.lock(ctx, lhome);
    defer lock.deinit();

    _ = plugins.setEnabled(ctx.allocator, ctx.io, ctx.paths.workspace, uh, target_name, scope, enabled) catch |err| switch (err) {
        error.PluginNotFound => return store.fail(ctx, "Plugin '{s}' is not installed.", .{target_name}),
        else => return err,
    };
    return std.fmt.allocPrint(ctx.allocator, "{s} plugin {s} [{s}]", .{
        if (enabled) "Enabled" else "Disabled",
        target_name,
        scope.toString(),
    });
}

fn cmdUpdate(ctx: *core.Context, argv: []const []const u8) ![]const u8 {
    var local = false;
    var expected: Expected = .{};
    var name: ?[]const u8 = null;
    for (argv) |arg| {
        if (eq(arg, "--local")) {
            local = true;
        } else if (std.mem.startsWith(u8, arg, expect_local_flag)) {
            expected.dir = arg[expect_local_flag.len..];
        } else if (std.mem.startsWith(u8, arg, expect_source_flag)) {
            expected.digest = arg[expect_source_flag.len..];
        } else if (arg.len > 0 and arg[0] == '-') {
            return ctx.fail(help);
        } else if (name == null) {
            name = arg;
        } else {
            return ctx.fail(help);
        }
    }
    if ((expected.dir != null or expected.digest != null) and name == null) return ctx.fail(help);
    const lhome = try lockHome(ctx, local);
    const lock = try store.lock(ctx, lhome);
    defer lock.deinit();

    const base = try store.join(ctx, &.{ lhome, "plugins" });
    const reg_path = try store.join(ctx, &.{ base, "registry.json" });
    const entries = try readRegistry(ctx, reg_path);
    if (entries.items.len == 0 and name == null) return "No installed plugins.";

    const proj: ?[]const u8 = if (local) try projectRoot(ctx) else null;
    const scope: plugins.Scope = if (local) .project else .user;

    var msgs: std.ArrayList([]const u8) = .empty;
    var found = false;
    for (entries.items) |entry| {
        if (name) |target_name| {
            if (!eq(entry.name, target_name)) continue;
        }
        found = true;
        const spec = if (entry.marketplace) |m|
            try std.fmt.allocPrint(ctx.allocator, "{s}@{s}", .{ entry.name, m })
        else
            entry.source;
        if (spec.len == 0) return store.fail(ctx, "Plugin '{s}' has no recorded source to update from.", .{entry.name});
        if (entry.marketplace == null) {
            try expected.checkDirect(ctx, spec);
            if (try sources.parse(ctx, spec)) |origin| {
                if (origin.ref != null) {
                    try msgs.append(ctx.allocator, try std.fmt.allocPrint(ctx.allocator, "Skipped pinned plugin {s}", .{entry.name}));
                    continue;
                }
            }
        }
        try msgs.append(ctx.allocator, try installOne(ctx, base, scope, proj, spec, entry.marketplace, false, entry.name, expected));
    }
    if (name != null and !found) return store.fail(ctx, "Plugin '{s}' is not installed.", .{name.?});
    return std.mem.join(ctx.allocator, "\n", msgs.items);
}

fn cmdRemove(ctx: *core.Context, argv: []const []const u8) ![]const u8 {
    var local = false;
    var name: ?[]const u8 = null;
    for (argv) |arg| {
        if (eq(arg, "--local")) {
            local = true;
        } else if (arg.len > 0 and arg[0] == '-') {
            return ctx.fail(help);
        } else if (name == null) {
            name = arg;
        } else {
            return ctx.fail(help);
        }
    }
    const target_name = name orelse return ctx.fail("Usage: pylon-agent plugin remove <name> [--local]");
    const lhome = try lockHome(ctx, local);
    const lock = try store.lock(ctx, lhome);
    defer lock.deinit();

    const base = try store.join(ctx, &.{ lhome, "plugins" });
    const reg_path = try store.join(ctx, &.{ base, "registry.json" });
    var entries = try readRegistry(ctx, reg_path);
    var removed_idx: ?usize = null;
    for (entries.items, 0..) |entry, idx| {
        if (eq(entry.name, target_name)) {
            removed_idx = idx;
            break;
        }
    }
    const idx = removed_idx orelse return store.fail(ctx, "Plugin '{s}' is not installed.", .{target_name});
    _ = entries.orderedRemove(idx);
    try writeRegistry(ctx, reg_path, entries.items);

    const dest = try store.join(ctx, &.{ base, "installed", target_name });
    cwd.deleteTree(ctx.io, dest) catch |err| return store.fail(ctx, "Removed registry entry but failed to delete {s}: {s}", .{ dest, @errorName(err) });
    return std.fmt.allocPrint(ctx.allocator, "Removed plugin {s} [{s}]", .{ target_name, if (local) "project" else "user" });
}

fn cmdMarketplace(ctx: *core.Context, argv: []const []const u8) ![]const u8 {
    if (argv.len == 0) return ctx.fail(help);
    const sub = argv[0];
    const rest = argv[1..];
    const uh = try userHome(ctx);
    const mkt_reg_path = try plugins.marketplacesRegistryPath(ctx.allocator, uh);

    if (eq(sub, "list") or eq(sub, "ls")) {
        var json_out = false;
        for (rest) |arg| {
            if (eq(arg, "--json")) json_out = true else return ctx.fail(help);
        }
        const markets = try readMarketplaces(ctx, mkt_reg_path);
        if (json_out) return store.json(ctx, .{ .marketplaces = markets.items }, false);
        if (markets.items.len == 0) return "No marketplaces registered.";
        var lines: std.ArrayList([]const u8) = .empty;
        for (markets.items) |m| {
            var count: usize = 0;
            if (plugins.parseMarketplaceManifest(ctx.allocator, ctx.io, m.local_dir)) |*man_const| {
                var man = man_const.*;
                count = man.plugins.items.len;
                man.deinit(ctx.allocator);
            } else |_| {}
            try lines.append(ctx.allocator, try std.fmt.allocPrint(ctx.allocator, "{s} [{s}] ({d} plugins) · {s}", .{ m.name, m.kind, count, m.source }));
        }
        return std.mem.join(ctx.allocator, "\n", lines.items);
    }

    if (eq(sub, "add")) {
        var force = false;
        var src_arg: ?[]const u8 = null;
        var expected_dir: ?[]const u8 = null;
        for (rest) |arg| {
            if (eq(arg, "--force")) {
                force = true;
            } else if (std.mem.startsWith(u8, arg, expect_local_flag)) {
                expected_dir = arg[expect_local_flag.len..];
            } else if (arg.len > 0 and arg[0] == '-') return ctx.fail(help) else if (src_arg == null) src_arg = arg else return ctx.fail(help);
        }
        const spec = src_arg orelse return ctx.fail("Usage: pylon-agent plugin marketplace add <path-or-git-url> [--force]");
        const lock = try store.lock(ctx, uh);
        defer lock.deinit();

        const markets_dir = try store.join(ctx, &.{ uh, "plugins", "marketplaces" });
        try cwd.createDirPath(ctx.io, markets_dir);

        var is_git = false;
        var source_str = spec;
        var dir_to_validate: []const u8 = undefined;
        var stage_dir: ?[]const u8 = null;
        defer if (stage_dir) |sd| cwd.deleteTree(ctx.io, sd) catch {};

        if (!isGitUrl(spec)) {
            const local_candidate = try core.path(ctx, spec);
            if (try store.stat(ctx, local_candidate, true)) |st| {
                if (st.kind == .directory) {
                    dir_to_validate = try store.canonical(ctx, local_candidate);
                    source_str = dir_to_validate;
                } else return store.fail(ctx, "Marketplace path is not a directory: {s}", .{local_candidate});
            } else if (isGithubShorthand(spec)) {
                is_git = true;
                source_str = try std.fmt.allocPrint(ctx.allocator, "https://github.com/{s}.git", .{spec});
            } else {
                return store.fail(ctx, "Marketplace path not found: {s}", .{local_candidate});
            }
        } else {
            is_git = true;
        }

        if (expected_dir) |dir| if (is_git or !eq(dir, dir_to_validate)) return ctx.fail(changed_source);
        if (is_git) {
            const stg = try store.join(ctx, &.{ markets_dir, try std.fmt.allocPrint(ctx.allocator, ".stage-{s}", .{try core.uuid(ctx)}) });
            const origin = (try sources.parse(ctx, source_str)) orelse return ctx.fail("Expected Git source.");
            stage_dir = stg;
            try cloneGit(ctx, origin.spec, origin.ref, stg);
            dir_to_validate = stg;
        }

        var val = try plugins.validateMarketplaceDir(ctx.allocator, ctx.io, dir_to_validate);
        defer val.deinit(ctx.allocator);
        if (!val.valid) {
            const joined = try std.mem.join(ctx.allocator, "; ", val.errors.items);
            return store.fail(ctx, "Invalid marketplace: {s}", .{joined});
        }

        var markets = try readMarketplaces(ctx, mkt_reg_path);
        var existing_idx: ?usize = null;
        for (markets.items, 0..) |m, idx| {
            if (eq(m.name, val.name)) {
                existing_idx = idx;
                break;
            }
        }
        if (existing_idx != null and !force) {
            return store.fail(ctx, "Marketplace '{s}' is already registered. Use --force to replace.", .{val.name});
        }

        var final_local_dir = dir_to_validate;
        if (is_git) {
            final_local_dir = try store.join(ctx, &.{ markets_dir, val.name });
            cwd.deleteTree(ctx.io, final_local_dir) catch {};
            try cwd.rename(stage_dir.?, cwd, final_local_dir, ctx.io);
            stage_dir = null;
        }

        const rec: MarketplaceRecord = .{
            .name = try ctx.allocator.dupe(u8, val.name),
            .source = source_str,
            .kind = if (is_git) "git" else "local",
            .local_dir = final_local_dir,
            .added_at_ms = std.Io.Clock.real.now(ctx.io).toMilliseconds(),
        };
        if (existing_idx) |idx| markets.items[idx] = rec else try markets.append(ctx.allocator, rec);
        try writeMarketplaces(ctx, mkt_reg_path, markets.items);
        return std.fmt.allocPrint(ctx.allocator, "Added marketplace {s} ({d} plugin(s))", .{ val.name, val.plugin_count });
    }

    const guarded = rest.len == 2 and std.mem.startsWith(u8, rest[1], expect_source_flag);
    const expected = if (guarded) rest[1][expect_source_flag.len..] else null;
    if (eq(sub, "update")) {
        if (!guarded and rest.len > 1) return ctx.fail("Usage: pylon-agent plugin marketplace update [name]");
        const target_name: ?[]const u8 = if (rest.len > 0) rest[0] else null;
        const markets = try readMarketplaces(ctx, mkt_reg_path);
        if (markets.items.len == 0 and target_name == null) return "No marketplaces registered.";
        var lines: std.ArrayList([]const u8) = .empty;
        var found = false;
        for (markets.items) |m| {
            if (target_name) |tn| if (!eq(m.name, tn)) continue;
            found = true;
            if (expected) |d| if (!eq(d, (try review.marketReview(ctx.allocator, m)).digest)) return ctx.fail(changed_source);
            if (eq(m.kind, "git")) {
                if (try sources.parse(ctx, m.source)) |origin| {
                    if (origin.ref != null) {
                        try lines.append(ctx.allocator, try std.fmt.allocPrint(ctx.allocator, "Skipped pinned marketplace {s}", .{m.name}));
                        continue;
                    }
                    // A reviewed pull targets the registered URL even if the checkout's origin changed.
                    if (guarded) try runGit(ctx, &.{ "git", "-C", m.local_dir, "pull", "--ff-only", "--", origin.spec, "HEAD" }, m.local_dir);
                } else if (guarded) return ctx.fail(changed_source);
                if (!guarded) try runGit(ctx, &.{ "git", "-C", m.local_dir, "pull", "--ff-only" }, m.local_dir);
            }
            var val = try plugins.validateMarketplaceDir(ctx.allocator, ctx.io, m.local_dir);
            defer val.deinit(ctx.allocator);
            if (!val.valid) {
                const joined = try std.mem.join(ctx.allocator, "; ", val.errors.items);
                return store.fail(ctx, "Marketplace '{s}' invalid after update: {s}", .{ m.name, joined });
            }
            try lines.append(ctx.allocator, try std.fmt.allocPrint(ctx.allocator, "Updated marketplace {s} ({d} plugin(s))", .{ m.name, val.plugin_count }));
        }
        if (target_name != null and !found) return store.fail(ctx, "Marketplace '{s}' is not registered.", .{target_name.?});
        return std.mem.join(ctx.allocator, "\n", lines.items);
    }

    if (eq(sub, "remove") or eq(sub, "rm")) {
        if (!guarded and rest.len != 1) return ctx.fail("Usage: pylon-agent plugin marketplace remove <name>");
        const lock = try store.lock(ctx, uh);
        defer lock.deinit();
        var markets = try readMarketplaces(ctx, mkt_reg_path);
        var idx_opt: ?usize = null;
        for (markets.items, 0..) |m, idx| {
            if (eq(m.name, rest[0])) {
                idx_opt = idx;
                break;
            }
        }
        const idx = idx_opt orelse return store.fail(ctx, "Marketplace '{s}' is not registered.", .{rest[0]});
        if (expected) |d| if (!eq(d, (try review.marketReview(ctx.allocator, markets.items[idx])).digest)) return ctx.fail(changed_source);
        const removed = markets.orderedRemove(idx);
        try writeMarketplaces(ctx, mkt_reg_path, markets.items);
        if (eq(removed.kind, "git")) cwd.deleteTree(ctx.io, removed.local_dir) catch |err|
            return store.fail(ctx, "Unregistered marketplace {s} but could not delete its checkout ({s}).", .{ removed.name, @errorName(err) });
        return std.fmt.allocPrint(ctx.allocator, "Removed marketplace {s}", .{removed.name});
    }

    return ctx.fail(help);
}

fn cmdSearch(ctx: *core.Context, argv: []const []const u8) ![]const u8 {
    var json_out = false;
    var query: []const u8 = "";
    for (argv) |arg| {
        if (eq(arg, "--json")) {
            json_out = true;
        } else if (arg.len > 0 and arg[0] == '-') {
            return ctx.fail(help);
        } else if (query.len == 0) {
            query = arg;
        } else {
            return ctx.fail(help);
        }
    }

    const hits = try @import("../plugins/catalog.zig").search(ctx.allocator, ctx.io, try userHome(ctx), query);
    if (json_out) return store.json(ctx, .{ .plugins = hits }, false);
    if (hits.len == 0) return "No matching plugins found.";
    var lines: std.ArrayList([]const u8) = .empty;
    for (hits) |h| {
        try lines.append(ctx.allocator, try std.fmt.allocPrint(ctx.allocator, "{s}@{s} ({s}) - {s}", .{ h.name, h.marketplace, h.version, h.description }));
    }
    return std.mem.join(ctx.allocator, "\n", lines.items);
}

test "plugin name and git shorthand checks" {
    try std.testing.expect(isGithubShorthand("owner/repo"));
    try std.testing.expect(!isGithubShorthand("./local/dir"));
    try std.testing.expect(!isGithubShorthand("https://github.com/a/b.git"));
    try std.testing.expect(isGitUrl("https://github.com/a/b.git"));
    try std.testing.expect(isGitUrl("git@github.com:a/b.git"));
}

test "failed plugin rollback retains the previous installation and reports its location" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var ctx: core.Context = .{ .allocator = a, .io = io, .env = &env, .paths = .{ .home = root, .workspace = root }, .mute_errors = true };
    const backup = try store.join(&ctx, &.{ root, ".old-example" });
    const dest = try store.join(&ctx, &.{ root, "example" });
    try cwd.createDirPath(io, backup);
    try cwd.createDirPath(io, dest);
    try tmp.dir.writeFile(io, .{ .sub_path = ".old-example/previous", .data = "previous" });
    try tmp.dir.writeFile(io, .{ .sub_path = "example/occupied", .data = "occupied" });
    try std.testing.expectError(error.CommandFailed, restoreBackup(&ctx, backup, dest));
    try std.testing.expect(std.mem.indexOf(u8, ctx.last_error.?, backup) != null);
    try tmp.dir.access(io, ".old-example/previous", .{});
    try tmp.dir.deleteTree(io, "example");
    try restoreBackup(&ctx, backup, dest);
    try tmp.dir.access(io, "example/previous", .{});
}
