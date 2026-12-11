const std = @import("std");
const policy = @import("../../policy/policy.zig");
const plugins = @import("../plugins/store.zig");
const hooks = @import("../hooks/hooks.zig");

const Allocator = std.mem.Allocator;
const cwd = std.Io.Dir.cwd();

pub const MAX_AGENT_BYTES = 256 * 1024;
pub const MAX_DESC_CHARS = 250;

pub const Source = enum {
    user,
    claude_user,
    plugin_user,
    project,
    claude_project,
    plugin_project,

    pub fn toString(self: Source) []const u8 {
        return @tagName(self);
    }
};

pub const AgentDef = struct {
    name: []u8,
    description: []u8,
    body: []u8,
    tools: ?[]u8 = null,
    model: ?[]u8 = null,
    source: Source,
    path: []u8,
    plugin_name: ?[]u8 = null,
    plugin_root: ?[]u8 = null,
    shadowed_by: ?Source = null,

    pub fn deinit(self: *AgentDef, a: Allocator) void {
        a.free(self.name);
        a.free(self.description);
        a.free(self.body);
        if (self.tools) |v| a.free(v);
        if (self.model) |v| a.free(v);
        a.free(self.path);
        if (self.plugin_name) |v| a.free(v);
        if (self.plugin_root) |v| a.free(v);
        self.* = undefined;
    }

    pub fn formatChildNote(self: *const AgentDef, a: Allocator) ![]u8 {
        const expanded = if (self.plugin_root) |pr|
            try plugins.expandPluginRoot(a, self.body, pr)
        else
            try a.dupe(u8, self.body);
        defer a.free(expanded);
        return std.fmt.allocPrint(a, "## Subagent Role: {s}\n{s}", .{ self.name, expanded });
    }
};

pub const DiscoveryResult = struct {
    agents: std.ArrayList(AgentDef) = .empty,
    diagnostics: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *DiscoveryResult, a: Allocator) void {
        for (self.agents.items) |*ag| ag.deinit(a);
        self.agents.deinit(a);
        for (self.diagnostics.items) |d| a.free(d);
        self.diagnostics.deinit(a);
        self.* = undefined;
    }

    pub fn findActive(self: *const DiscoveryResult, name: []const u8) ?*const AgentDef {
        if (std.mem.indexOfScalar(u8, name, ':')) |colon| {
            const plug = name[0..colon];
            const ag_name = name[colon + 1 ..];
            for (self.agents.items) |*ag| {
                if (ag.shadowed_by == null and ag.plugin_name != null and std.mem.eql(u8, ag.plugin_name.?, plug) and std.mem.eql(u8, ag.name, ag_name)) {
                    return ag;
                }
            }
            for (self.agents.items) |*ag| {
                if (ag.plugin_name != null and std.mem.eql(u8, ag.plugin_name.?, plug) and std.mem.eql(u8, ag.name, ag_name)) {
                    return ag;
                }
            }
            return null;
        }
        for (self.agents.items) |*ag| {
            if (ag.shadowed_by == null and std.mem.eql(u8, ag.name, name)) return ag;
        }
        return null;
    }
};

fn unquoteScalar(s: []const u8) []const u8 {
    const tr = std.mem.trim(u8, s, " \r\n\t");
    if (tr.len >= 2 and ((tr[0] == '"' and tr[tr.len - 1] == '"') or (tr[0] == '\'' and tr[tr.len - 1] == '\''))) {
        return tr[1 .. tr.len - 1];
    }
    return tr;
}

const ParsedDoc = struct {
    name: []const u8,
    description: []const u8,
    tools: ?[]const u8,
    model: ?[]const u8,
    body: []const u8,
};

fn parseAgentMarkdown(default_name: []const u8, content: []const u8) ParsedDoc {
    var s = content;
    if (std.mem.startsWith(u8, s, "\xef\xbb\xbf")) s = s[3..];
    const has_fm = std.mem.startsWith(u8, s, "---\n") or std.mem.startsWith(u8, s, "---\r\n");
    if (!has_fm) {
        return .{ .name = default_name, .description = "", .tools = null, .model = null, .body = std.mem.trim(u8, s, " \r\n\t") };
    }

    const first_nl = std.mem.indexOfScalar(u8, s, '\n').?;
    const pos: usize = first_nl + 1;
    var fm_end: ?usize = null;
    var body_start: usize = pos;
    var scan: usize = pos;
    while (scan <= s.len) {
        const nl = std.mem.indexOfScalarPos(u8, s, scan, '\n') orelse s.len;
        const line = std.mem.trimEnd(u8, s[scan..nl], "\r");
        if (std.mem.eql(u8, line, "---")) {
            fm_end = scan;
            body_start = if (nl < s.len) nl + 1 else s.len;
            break;
        }
        if (nl == s.len) break;
        scan = nl + 1;
    }
    if (fm_end == null) {
        return .{ .name = default_name, .description = "", .tools = null, .model = null, .body = std.mem.trim(u8, s, " \r\n\t") };
    }

    var name: []const u8 = default_name;
    var desc: []const u8 = "";
    var tools: ?[]const u8 = null;
    var model: ?[]const u8 = null;

    var fm = s[pos..fm_end.?];
    while (fm.len > 0) {
        const nl = std.mem.indexOfScalar(u8, fm, '\n') orelse fm.len;
        const line = std.mem.trim(u8, fm[0..nl], " \r\t");
        fm = if (nl < fm.len) fm[nl + 1 ..] else fm[fm.len..];
        if (line.len == 0 or line[0] == '#') continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " \t");
        const val = unquoteScalar(line[colon + 1 ..]);
        if (std.mem.eql(u8, key, "name") and val.len > 0) {
            name = val;
        } else if (std.mem.eql(u8, key, "description")) {
            desc = val;
        } else if (std.mem.eql(u8, key, "tools") and val.len > 0) {
            tools = val;
        } else if (std.mem.eql(u8, key, "model") and val.len > 0) {
            model = val;
        }
    }

    return .{
        .name = name,
        .description = desc,
        .tools = tools,
        .model = model,
        .body = std.mem.trim(u8, s[body_start..], " \r\n\t"),
    };
}

fn scanAgentDir(
    a: Allocator,
    io: std.Io,
    res: *DiscoveryResult,
    winners: *std.StringHashMapUnmanaged(Source),
    dir_path: []const u8,
    source: Source,
    project_ws: ?[]const u8,
    plugin_name: ?[]const u8,
    plugin_root: ?[]const u8,
) !void {
    if (project_ws) |ws| {
        var rp = try policy.resolvePath(a, io, ws, dir_path);
        defer rp.deinit(a);
        if (!rp.inside) return;
    }

    var dir = cwd.openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => {
            try res.diagnostics.append(a, try std.fmt.allocPrint(a, "Cannot open agents dir {s}: {s}", .{ dir_path, @errorName(err) }));
            return;
        },
    };
    defer dir.close(io);

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| a.free(n);
        names.deinit(a);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
        try names.append(a, try a.dupe(u8, entry.name));
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lt(_: void, x: []u8, y: []u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);

    for (names.items) |entry_name| {
        const full = try std.fs.path.join(a, &.{ dir_path, entry_name });
        errdefer a.free(full);

        if (project_ws) |ws| {
            var rp = try policy.resolvePath(a, io, ws, full);
            defer rp.deinit(a);
            if (!rp.inside) {
                a.free(full);
                continue;
            }
        }

        const content = cwd.readFileAlloc(io, full, a, .limited(MAX_AGENT_BYTES)) catch |err| {
            if (err == error.FileNotFound or err == error.IsDir) {
                a.free(full);
                continue;
            }
            try res.diagnostics.append(a, try std.fmt.allocPrint(a, "Failed to read agent {s}: {s}", .{ full, @errorName(err) }));
            a.free(full);
            continue;
        };
        defer a.free(content);

        const parsed = parseAgentMarkdown(std.fs.path.stem(entry_name), content);
        if (parsed.body.len == 0) {
            a.free(full);
            continue;
        }

        const winner = winners.get(parsed.name);
        if (winner == null) {
            try winners.put(a, try a.dupe(u8, parsed.name), source);
        }

        const name_dup = try a.dupe(u8, parsed.name);
        errdefer a.free(name_dup);
        const desc_dup = try a.dupe(u8, parsed.description);
        errdefer a.free(desc_dup);
        const body_dup = try a.dupe(u8, parsed.body);
        errdefer a.free(body_dup);
        const tools_dup = if (parsed.tools) |t| try a.dupe(u8, t) else null;
        errdefer if (tools_dup) |t| a.free(t);
        const model_dup = if (parsed.model) |m| try a.dupe(u8, m) else null;
        errdefer if (model_dup) |m| a.free(m);
        const pn_dup = if (plugin_name) |p| try a.dupe(u8, p) else null;
        errdefer if (pn_dup) |p| a.free(p);
        const pr_dup = if (plugin_root) |p| try a.dupe(u8, p) else null;
        errdefer if (pr_dup) |p| a.free(p);

        try res.agents.append(a, .{
            .name = name_dup,
            .description = desc_dup,
            .body = body_dup,
            .tools = tools_dup,
            .model = model_dup,
            .source = source,
            .path = full,
            .plugin_name = pn_dup,
            .plugin_root = pr_dup,
            .shadowed_by = winner,
        });
    }
}

pub fn discover(
    a: Allocator,
    io: std.Io,
    workspace: []const u8,
    home_dir: []const u8,
    claude_home: ?[]const u8,
) !DiscoveryResult {
    var res: DiscoveryResult = .{};
    errdefer res.deinit(a);

    var winners: std.StringHashMapUnmanaged(Source) = .empty;
    defer {
        var it = winners.keyIterator();
        while (it.next()) |k| a.free(k.*);
        winners.deinit(a);
    }

    const claude_compat = hooks.resolveClaudeCompat(a, io, workspace, home_dir);

    var plug_disc = try plugins.discoverInstalled(a, io, workspace, home_dir);
    defer plug_disc.deinit(a);
    for (plug_disc.diagnostics.items) |d| {
        try res.diagnostics.append(a, try a.dupe(u8, d));
    }

    // 1. User Pylon agents
    {
        const dir = try std.fs.path.join(a, &.{ home_dir, "agents" });
        defer a.free(dir);
        try scanAgentDir(a, io, &res, &winners, dir, .user, null, null, null);
    }

    // 2. User Claude compat agents
    if (claude_compat) {
        if (claude_home) |ch| {
            const dir = try std.fs.path.join(a, &.{ ch, "agents" });
            defer a.free(dir);
            try scanAgentDir(a, io, &res, &winners, dir, .claude_user, null, null, null);
        }
    }

    // 3. Enabled user plugins
    for (plug_disc.plugins.items) |*p| {
        if (!p.enabled or p.scope != .user) continue;
        const dir = try std.fs.path.join(a, &.{ p.root_dir, p.manifest.agents_dir });
        defer a.free(dir);
        try scanAgentDir(a, io, &res, &winners, dir, .plugin_user, null, p.name, p.root_dir);
    }

    // 4. Project Pylon agents
    {
        const dir = try std.fs.path.join(a, &.{ workspace, ".pylon", "agents" });
        defer a.free(dir);
        try scanAgentDir(a, io, &res, &winners, dir, .project, workspace, null, null);
    }

    // 5. Project Claude compat agents
    if (claude_compat) {
        const dir = try std.fs.path.join(a, &.{ workspace, ".claude", "agents" });
        defer a.free(dir);
        try scanAgentDir(a, io, &res, &winners, dir, .claude_project, workspace, null, null);
    }

    // 6. Enabled project plugins
    for (plug_disc.plugins.items) |*p| {
        if (!p.enabled or p.scope != .project) continue;
        const dir = try std.fs.path.join(a, &.{ p.root_dir, p.manifest.agents_dir });
        defer a.free(dir);
        try scanAgentDir(a, io, &res, &winners, dir, .plugin_project, null, p.name, p.root_dir);
    }

    return res;
}

pub fn formatPromptIndex(a: Allocator, disc: *const DiscoveryResult) ![]u8 {
    var active_count: usize = 0;
    for (disc.agents.items) |ag| {
        if (ag.shadowed_by == null) active_count += 1;
    }
    if (active_count == 0) return a.dupe(u8, "");

    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("## Subagents\nSpecialized subagent definitions available via `await rlm.spawn(task, agent=\"<name>\")` (or `agent` in `rlm.gather`):\n");
    for (disc.agents.items) |ag| {
        if (ag.shadowed_by != null) continue;
        const desc = if (ag.description.len > MAX_DESC_CHARS) ag.description[0..MAX_DESC_CHARS] else ag.description;
        if (desc.len > 0) {
            try w.print("- {s}: {s}\n", .{ ag.name, desc });
        } else {
            try w.print("- {s}\n", .{ag.name});
        }
    }
    return aw.toOwnedSlice();
}

// ------------------------------------------------------------------ tests

fn writeFile(io: std.Io, path: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
    var f = try cwd.createFile(io, path, .{ .permissions = .fromMode(0o644) });
    defer f.close(io);
    try f.writeStreamingAll(io, content);
}

test "agents discover scans user, project, and plugin agents with precedence and plugin root expansion" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    var buf: [128]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&buf, "/tmp/pylon_agents_test_{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer cwd.deleteTree(io, tmp) catch {};

    const home = try std.fmt.allocPrint(aa, "{s}/home", .{tmp});
    const ws = try std.fmt.allocPrint(aa, "{s}/ws", .{tmp});
    try cwd.createDirPath(io, ws);

    // Plugin agent
    const plug_dir = try std.fmt.allocPrint(aa, "{s}/plugins/installed/sec", .{home});
    try writeFile(io, try std.fmt.allocPrint(aa, "{s}/.claude-plugin/plugin.json", .{plug_dir}), "{\"name\":\"sec\",\"version\":\"1.0.0\"}");
    try writeFile(io, try std.fmt.allocPrint(aa, "{s}/agents/auditor.md", .{plug_dir}),
        \\---
        \\name: auditor
        \\description: Audits code for vulnerabilities
        \\---
        \\Use rules from ${CLAUDE_PLUGIN_ROOT}/rules.md
    );
    try writeFile(io, try std.fmt.allocPrint(aa, "{s}/plugins/registry.json", .{home}), "{\"plugins\":[{\"name\":\"sec\",\"version\":\"1.0.0\",\"enabled\":true}]}");

    // Project agent shadowed by user agent of same name
    try writeFile(io, try std.fmt.allocPrint(aa, "{s}/agents/reviewer.md", .{home}), "---\ndescription: User reviewer\n---\nUser body");
    try writeFile(io, try std.fmt.allocPrint(aa, "{s}/.claude/agents/reviewer.md", .{ws}), "---\ndescription: Project reviewer\n---\nProject body");

    var disc = try discover(a, io, ws, home, null);
    defer disc.deinit(a);

    try std.testing.expectEqual(@as(usize, 3), disc.agents.items.len);
    const rev = disc.findActive("reviewer").?;
    try std.testing.expectEqualStrings("User reviewer", rev.description);

    const aud = disc.findActive("sec:auditor").?;
    const note = try aud.formatChildNote(a);
    defer a.free(note);
    try std.testing.expect(std.mem.indexOf(u8, note, "## Subagent Role: auditor") != null);
    try std.testing.expect(std.mem.indexOf(u8, note, plug_dir) != null);

    const idx = try formatPromptIndex(a, &disc);
    defer a.free(idx);
    try std.testing.expect(std.mem.indexOf(u8, idx, "- auditor: Audits code for vulnerabilities") != null);
}
