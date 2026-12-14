//! Confirmation and native CLI execution for /plugins. The command target
//! comes from the selected row or a dedicated source prompt, never from search.
const std = @import("std");
const j = @import("state_json.zig");
const resources = @import("resources.zig");
const validName = @import("../../../core/protocol/management.zig").isValidPluginName;
const eq = @import("../../../core/values.zig").eq;
const S = []const u8;
const Allocator = std.mem.Allocator;
const text = j.text;
const Action = enum { add, install, update, remove, enable, disable };

const Selection = struct {
    action: Action,
    name: S,
    scope: S,
    marketplace: S = "",
    managing_market: bool = false,
    connection: bool = false,
    source_kind: S = "",
    source_path: S = "",
    digest: S = "",
    version: S = "",
    catalog_version: S = "",

    fn verb(self: Selection) S {
        return switch (self.action) {
            .add => "Register",
            .install => "Install and enable",
            .update => "Update",
            .remove => "Remove",
            .enable => "Enable",
            .disable => "Disable",
        };
    }

    pub fn modal(self: Selection, a: Allocator) !@import("../view.zig").Modal {
        const target = if (self.marketplace.len > 0) try a.print("{s}@{s}", .{ self.name, self.marketplace }) else self.name;
        const effect: S = if (self.connection and self.action == .enable)
            "May start a process outside the sandbox or contact an MCP server. Project trust and login are separate."
        else if (self.connection)
            "Disables the MCP connection and keeps its configuration."
        else if (self.managing_market) switch (self.action) {
            .add => "Registers this catalog for your user account. No plugins will be installed.",
            .update => "Refreshes this catalog. Installed plugins are unchanged. Pinned Git sources are skipped.",
            .remove => "Unregisters this catalog and deletes its managed Git checkout. Installed copies and local source directories remain.",
            else => unreachable,
        } else switch (self.action) {
            .add => unreachable,
            .install, .enable => "Plugins can supply hooks, commands and MCP servers. Only enable a source you trust.",
            .update => "Keeps the enabled state. Pinned direct sources are skipped. Review hooks and commands before confirming.",
            .remove => "Deletes the installed copy and its registry entry in this scope.",
            .disable => "Keeps the installed copy and stops loading its resources.",
        };
        const origin: S = if (self.action == .remove or self.source_kind.len == 0) "" else if (self.marketplace.len > 0)
            resources.origin(self.source_kind)
        else if (eq(self.source_kind, "local"))
            "Source · local directory\n"
        else if (eq(self.source_kind, "npm"))
            "Source · npm (may use the network)\n"
        else
            "Source · Git checkout (may use the network)\n";
        const source = if (self.source_path.len > 0) try a.print("{s}\n", .{self.source_path}) else "";
        const catalog = if (self.action == .update and self.catalog_version.len > 0) try a.print(" · catalog v{s}", .{self.catalog_version}) else "";
        const versions = if (self.version.len > 0) try a.print(" · v{s}{s}", .{ self.version, catalog }) else "";
        return .{
            .tone = .amber,
            .title = try a.print("{s} {s}?", .{ self.verb(), if (self.connection) "MCP connection" else if (self.managing_market) "marketplace" else "plugin" }),
            .details = try a.print("{s}  [{s}]{s}\n{s}{s}{s}", .{ target, self.scope, versions, origin, source, effect }),
            .hint = if (self.action == .install) "y confirm · Tab user/project · n or Esc cancel" else "y confirm · n or Esc cancel",
        };
    }
};

const Job = struct {
    child: std.process.Child,
    output: std.Io.File,
    generation: usize,
    managing_market: bool,
    remote: bool,
};

pub const Control = struct {
    filter: @import("plugin_search.zig").Filter = .all,
    selection: ?Selection = null,
    markets: bool = false,
    entering: bool = false,
    job: ?Job = null,
    message: S = "",

    pub fn reset(self: *Control) void {
        self.selection = null;
        self.entering = false;
        self.message = "";
    }

    pub fn reviewInput(self: *Control, s: anytype, input: S) !void {
        if (self.job != null or s.connection != .connected) return;
        const spec = std.mem.trim(u8, input, " \t");
        if (spec.len == 0 or spec[0] == '-') {
            self.message = "Enter a directory or a source, without CLI flags.";
            return;
        }
        const npm = std.ascii.startsWithIgnoreCase(spec, "npm:");
        const git = std.ascii.startsWithIgnoreCase(spec, "git:") or std.ascii.startsWithIgnoreCase(spec, "github:") or
            std.ascii.startsWithIgnoreCase(spec, "git@") or std.mem.indexOf(u8, spec, "://") != null;
        if (npm and self.markets) {
            self.message = "Marketplaces require a directory or Git source.";
            return;
        }
        if (git and (std.mem.indexOfAny(u8, spec, "?\r\n") != null or hasCredentials(spec))) {
            self.message = "Use a URL without credentials or query parameters.";
            return;
        }
        // Resolve a local path now, so a missing path can never fall through
        // to a marketplace lookup or an implicit GitHub clone in the CLI.
        var target = try s.str(spec);
        var kind: S = if (npm) "npm" else if (git) "git" else "local";
        if (!git and !npm) {
            const path = try std.fs.path.resolve(s.a(), &.{ s.workspace, spec });
            target = std.Io.Dir.cwd().realPathFileAlloc(s.io.?, path, s.a()) catch |err| blk: {
                if (err == error.FileNotFound and self.markets and githubPair(spec)) {
                    kind = "git";
                    break :blk try s.a().print("https://github.com/{s}.git", .{spec});
                }
                self.message = try s.a().print("Cannot resolve directory ({s}).", .{@errorName(err)});
                return;
            };
        }
        self.entering = false;
        self.message = "";
        self.selection = .{
            .action = if (self.markets) .add else .install,
            .managing_market = self.markets,
            .name = target,
            .scope = "user",
            .source_kind = kind,
        };
    }

    pub fn selectMarket(self: *Control, s: anytype, row: j.Value, remove: bool) !void {
        if (self.job != null or s.connection != .connected) return;
        const review = j.get(row, "market_review");
        const name = text(row, "name");
        if (!validName(name) or text(review, "digest").len == 0) {
            self.message = "Invalid marketplace target. Refresh with Ctrl+R.";
            return;
        }
        self.selection = .{
            .action = if (remove) .remove else .update,
            .managing_market = true,
            .name = try s.str(name),
            .scope = "user",
            .source_path = try s.str(text(review, "label")),
            .source_kind = try s.str(text(review, "kind")),
            .digest = try s.str(text(review, "digest")),
        };
        self.message = "";
    }

    pub fn choose(self: *Control, s: anytype, row: j.Value, remove: bool) !void {
        return self.select(s, row, if (remove) .remove else null);
    }

    pub fn update(self: *Control, s: anytype, row: j.Value) !void {
        return self.select(s, row, .update);
    }

    fn select(self: *Control, s: anytype, row: j.Value, requested: ?Action) !void {
        if (self.job != null or s.connection != .connected) return;
        const connection = resources.server(row);
        const catalog = !connection and j.get(row, "scope") == .null;
        if (requested != null and (connection or catalog)) {
            self.message = if (requested == .remove) "Only an installed plugin can be removed here." else "Only an installed plugin can be updated here.";
            return;
        }
        if (resources.suggestion(row)) {
            self.message = try s.a().print("Register a trusted endpoint, then /reload.\npylon-agent mcp add {s} --url <URL>", .{text(row, "serviceId")});
            return;
        }
        const name = text(row, "name");
        const market = text(row, "marketplace");
        const scope = if (catalog) "user" else if (connection) text(row, "source") else text(row, "scope");
        if (name.len == 0 or (!connection and !validName(name)) or (catalog and !validName(market)) or
            (!eq(scope, "user") and !eq(scope, "project")))
        {
            self.message = "Invalid plugin target. Refresh the list before continuing.";
            return;
        }
        const hit = resources.catalogEntry(s.panels.get(.plugins), row);
        const path = resources.localSource(row, hit);
        const fetching = requested == .update or catalog;
        const remote = if (fetching) resources.remoteSource(row, hit) else j.Value.null;
        if (fetching and path.len == 0 and (text(remote, "digest").len == 0 or text(remote, "label").len == 0)) {
            self.message = "No verified source. Refresh with Ctrl+R or review the source in the plugin CLI.";
            return;
        }
        // The list can be replaced by an MCP update while this prompt is visible.
        self.selection = .{
            .action = requested orelse if (catalog) .install else if (j.flag(row, "enabled")) .disable else .enable,
            .name = try s.str(name),
            .marketplace = try s.str(market),
            .scope = try s.str(scope),
            .connection = connection,
            .source_kind = if (!fetching) "" else if (path.len > 0) "local" else try s.str(text(remote, "kind")),
            .source_path = if (!fetching) "" else try s.str(if (path.len > 0) path else text(remote, "label")),
            .digest = try s.str(text(remote, "digest")),
            .version = try s.str(text(row, "version")),
            .catalog_version = try s.str(text(hit, "version")),
        };
        self.message = "";
    }

    pub fn confirmKey(self: *Control, s: anytype, k: @import("../prompt.zig").Key) !void {
        if (k.ctrl and k.is("c")) {
            self.selection = null;
            return;
        }
        if (!k.plain()) return;
        const choice = self.selection orelse return;
        if (k.is("escape") or k.is("n")) {
            self.selection = null;
        } else if (k.is("tab") and choice.action == .install) {
            self.selection.?.scope = if (eq(choice.scope, "user")) "project" else "user";
        } else if (k.is("y")) {
            self.selection = null;
            if (s.connection != .connected) {
                self.message = "Daemon disconnected. Reopen /plugins to retry.";
                return;
            }
            switch (choice.action) {
                .add, .install, .update, .remove => {
                    self.job = launch(s, choice) catch |err| {
                        self.message = try s.a().print("Plugin command failed to start ({s}).", .{@errorName(err)});
                        return;
                    };
                    self.message = try s.a().print("Running plugin {s} for {s}…", .{ @tagName(choice.action), choice.name });
                },
                .enable, .disable => {
                    const enabled = choice.action == .enable;
                    if (choice.connection) {
                        try s.request("mcp.set_enabled", .{ .server = choice.name, .enabled = enabled });
                    } else {
                        try s.request("plugins.set_enabled", .{ .name = choice.name, .scope = choice.scope, .enabled = enabled });
                    }
                    try resources.refresh(s);
                },
            }
        }
    }

    pub fn poll(self: *Control, s: anytype) !bool {
        const job = self.job orelse return false;
        var child = job.child;
        const term = @import("../../../core/process.zig").tryReapExited(&child) orelse return false;
        self.job = null;
        const io = s.io.?;
        defer job.output.close(io);
        var buf: [8192]u8 = undefined;
        const n = job.output.readPositionalAll(io, &buf, 0) catch 0;
        const raw = std.mem.trim(u8, buf[0..n], " \t\r\n");
        // Git/npm diagnostics can include credentials from a recorded URL.
        const result = if (job.remote and !term.success() and (std.mem.indexOf(u8, raw, "://") != null or std.mem.startsWith(u8, raw, "git failed:") or std.mem.startsWith(u8, raw, "npm failed:")))
            "Fetch failed. Check the source and credentials with the plugin CLI."
        else if (raw.len > 0) try @import("../prompt_paste.zig").clean(s.a(), raw) else try s.a().print("CLI exited with {any}", .{term});
        const same = job.generation == s.attachment_generation and s.connection == .connected;
        const note = try s.a().print("{s}{s}{s}", .{
            if (term.success()) "" else "Plugin command failed · ",
            result,
            if (same) "" else "\nSession changed. Run /reload in the original workspace.",
        });
        if (same and s.panel == .plugins) self.message = note else try s.notice(note);
        if (same) {
            // A failed removal can still have changed the registry.
            if (!job.managing_market) try s.request("workspace.reload", .{});
            if (s.panel == .plugins) try resources.refresh(s);
        }
        return true;
    }
};

fn hasCredentials(spec: S) bool {
    const start: usize = if (std.mem.indexOf(u8, spec, "://")) |sep| sep + 3 else if (std.ascii.startsWithIgnoreCase(spec, "git:")) 4 else return false;
    const end = std.mem.indexOfScalarPos(u8, spec, start, '/') orelse spec.len;
    const authority = spec[start..end];
    return std.mem.indexOfScalarPos(u8, authority, if (std.mem.startsWith(u8, authority, "git@")) 4 else 0, '@') != null;
}

fn githubPair(spec: S) bool {
    if (spec[0] == '.' or spec[0] == '/' or spec[spec.len - 1] == '/' or std.mem.count(u8, spec, "/") != 1) return false;
    for (spec) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._-/", c) == null) return false;
    return true;
}

fn launch(s: anytype, choice: Selection) !Job {
    const paths = s.paths orelse return error.MissingRuntimePaths;
    const io = s.io orelse return error.NoTerminal;
    const env = paths.environ_map orelse return error.MissingEnvironment;
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const binary = env.get("PYLON_CLI_PATH") orelse try std.fs.path.join(a, &.{ try std.process.executableDirPathAlloc(io, a), "pylon-agent" });
    const target = if (choice.action == .install and choice.marketplace.len > 0)
        try a.print("{s}@{s}", .{ choice.name, choice.marketplace })
    else
        choice.name;
    var argv: std.ArrayList(S) = .empty;
    try argv.appendSlice(a, &.{ binary, "plugin" });
    if (choice.managing_market) try argv.append(a, "marketplace");
    try argv.appendSlice(a, &.{ @tagName(choice.action), target });
    if (eq(choice.scope, "project")) try argv.append(a, "--local");
    if (choice.digest.len > 0) {
        try argv.append(a, try a.print("--expect-source={s}", .{choice.digest}));
    } else if (eq(choice.source_kind, "local")) {
        try argv.append(a, try a.print("--expect-local={s}", .{if (choice.source_path.len > 0) choice.source_path else target}));
    }
    const dir = std.Io.Dir.cwd();
    const path = try a.print("{s}/plugin-cli-{d}.log", .{ paths.home, std.Io.Clock.real.now(io).toNanoseconds() });
    const output = try dir.createFile(io, path, .{ .read = true, .exclusive = true, .permissions = .fromMode(0o600) });
    errdefer output.close(io);
    try dir.deleteFile(io, path);
    var child_env = try env.clone(a);
    try child_env.put("PYLON_HOME", paths.home);
    const child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = .{ .path = s.workspace },
        .environ_map = &child_env,
        .stdin = .ignore,
        .stdout = .{ .file = output },
        .stderr = .{ .file = output },
    });
    return .{ .child = child, .output = output, .generation = s.attachment_generation, .managing_market = choice.managing_market, .remote = choice.source_kind.len > 0 and !eq(choice.source_kind, "local") };
}

test "plugin confirmation binds to a scoped row and never uses typed search as a source" {
    const State = @import("state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    try s.submit("/plugins formatter");
    _ = try s.applyLine(
        \\{"type":"plugins.state","payload":{"search":"formatter","plugins":[{"name":"formatter","enabled":false,"scope":"user"},{"name":"formatter","enabled":true,"scope":"project"}],"catalog":[]}}
    );
    s.outbound.clearRetainingCapacity();
    try s.plugin_ui.choose(&s, s.panels.rows(.plugins)[0], false);
    try s.plugin_ui.confirmKey(&s, .{ .name = "enter" });
    try std.testing.expectEqual(0, s.outbound.items.len);
    // Other clients may change the list while this confirmation is open.
    _ = try s.applyLine(
        \\{"type":"plugins.state","payload":{"search":"formatter","plugins":[{"name":"formatter","enabled":true,"scope":"project"}],"catalog":[]}}
    );
    try s.plugin_ui.confirmKey(&s, .{ .name = "y" });
    try std.testing.expect(std.mem.find(u8, s.outbound.items, "\"scope\":\"user\"") != null);
    try std.testing.expect(std.mem.find(u8, s.outbound.items, "\"enabled\":true") != null);
    try std.testing.expect(std.mem.find(u8, s.outbound.items, "\"search\":\"formatter\"") != null);
    _ = try s.applyLine(
        \\{"type":"plugins.state","payload":{"search":"formatter","plugins":[],"catalog":[{"name":"../local","marketplace":"market"}]}}
    );
    try s.plugin_ui.choose(&s, s.panels.rows(.plugins)[0], false);
    try std.testing.expect(s.plugin_ui.selection == null);
    try std.testing.expect(std.mem.find(u8, s.plugin_ui.message, "Invalid plugin target") != null);
}

test "plugin picker refreshes asynchronous MCP errors and surfaces failed searches locally" {
    const State = @import("state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    try s.submit("/plugins peer");
    _ = try s.applyLine(
        \\{"type":"plugins.state","payload":{"search":"old","plugins":[{"name":"ignored"}]}}
    );
    try std.testing.expectEqual(0, s.panels.rows(.plugins).len);
    _ = try s.applyLine(
        \\{"type":"plugins.state","payload":{"search":"peer","plugins":[],"catalog":[]}}
    );
    _ = try s.applyLine(
        \\{"type":"mcp.state","payload":{"servers":[{"name":"peer","source":"project","transport":"stdio","enabled":true,"status":"failed","error":"fixture unavailable"}]}}
    );
    const row = s.panels.rows(.plugins)[0];
    try std.testing.expect(std.mem.find(u8, try resources.details(s.a(), &s, row), "fixture unavailable") != null);
    try s.plugin_ui.choose(&s, row, true);
    try std.testing.expect(s.plugin_ui.selection == null);
    s.pending_turn = true;
    _ = try s.applyLine(
        \\{"type":"error","payload":{"message":"plugins.list failed: InvalidManifestJson"}}
    );
    try std.testing.expect(s.pending_turn);
    try std.testing.expect(std.mem.find(u8, s.plugin_ui.message, "InvalidManifestJson") != null);
}
