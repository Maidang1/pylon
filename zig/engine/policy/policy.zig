const std = @import("std");
const frames = @import("../../core/protocol/frames.zig");

const Allocator = std.mem.Allocator;

/// What a host tool does, independent of which SDK function triggered it.
pub const Effect = enum {
    /// Reads files / directory listings / search.
    read,
    /// Creates or modifies files.
    write,
    /// Runs a shell command (foreground or background).
    exec,
    /// Runs a model-written Python cell.
    cell,
    /// Calls an MCP server tool (outside the OS sandbox).
    mcp,
};

/// `review`: ask the auto-mode reviewer model instead of the user.
pub const Verdict = enum { allow, ask, deny, review };

/// After this many reviewer blocks in a row, reviewed actions go back to the user.
pub const MAX_REVIEW_BLOCKS = 3;

pub const AllowedCommand = struct {
    cwd: []u8,
    command: []u8,
};

pub const AllowedMcpTool = struct {
    server: []u8,
    tool: []u8,
};

pub const Query = struct {
    effect: Effect,
    /// The target path (read/write) stays inside the workspace.
    inside: bool = true,
    /// Target stays inside a discovered valid skill directory (readable by `.read`).
    skill_root: bool = false,
    /// Target stays inside a read-only protected area of the workspace (`.git`).
    protected: bool = false,
    /// Canonical cwd for `.exec` `allowed_commands` matching.
    cwd: []const u8 = "",
    /// Shell command for `.exec`.
    command: []const u8 = "",
    /// `.exec` / `.cell` runs inside the OS sandbox, or `.read` runs with an active sandbox.
    sandboxed: bool = false,
    /// The action reaches past the OS sandbox the session's Python runs in
    /// (an escalated command, a host write outside the workspace or to `.git`).
    escalate: bool = false,
    /// MCP tool self-declared `annotations.readOnlyHint`.
    read_only: bool = false,
    /// MCP tool listed in server's `always_allow`.
    always_allowed: bool = false,
    /// MCP server & tool name for `.mcp` session "always" matching.
    mcp_server: []const u8 = "",
    mcp_tool: []const u8 = "",
};

/// Single permission gate shared by every side-effecting host tool of a
/// session tree (subagents share their root's policy).
pub const Policy = struct {
    allocator: Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    mode: frames.PermissionMode,
    /// Set by an "always" answer to an unsandboxed-cell approval.
    always_cell: bool = false,
    /// Consecutive actions blocked by the auto-mode reviewer.
    review_blocks: u8 = 0,
    /// Exact `(cwd, command)` pairs approved with "always".
    allowed_commands: std.ArrayList(AllowedCommand) = .empty,
    /// `(server, tool)` pairs approved with "always" in this session.
    allowed_mcp_tools: std.ArrayList(AllowedMcpTool) = .empty,

    pub fn init(allocator: Allocator, io: std.Io, mode: frames.PermissionMode) Policy {
        return .{ .allocator = allocator, .io = io, .mode = mode };
    }

    pub fn deinit(self: *Policy) void {
        for (self.allowed_commands.items) |c| {
            self.allocator.free(c.cwd);
            self.allocator.free(c.command);
        }
        self.allowed_commands.deinit(self.allocator);
        for (self.allowed_mcp_tools.items) |m| {
            self.allocator.free(m.server);
            self.allocator.free(m.tool);
        }
        self.allowed_mcp_tools.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn getMode(self: *Policy) frames.PermissionMode {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.mode;
    }

    pub fn setMode(self: *Policy, mode: frames.PermissionMode) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.mode = mode;
        self.review_blocks = 0;
    }

    pub fn check(self: *Policy, q: Query) Verdict {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const mode = self.mode;
        if (mode == .full_access) return .allow;
        switch (q.effect) {
            // Sandboxed Python can read anything too; without a sandbox the
            // auto-reviewed cell could read it natively.
            .read => return if (q.inside or q.skill_root or q.sandboxed or mode == .auto) .allow else .ask,
            .write => {
                if (mode == .plan) return .deny;
                // Auto: the reviewer stands in for the user wherever the
                // sandbox stops; without a sandbox it already reviewed the cell.
                if (mode == .auto) return if (q.escalate) self.reviewOrAsk() else .allow;
                // Writes outside the workspace or into protected `.git` always ask.
                if (!q.inside or q.protected) return .ask;
                if (mode == .auto_edit) return .allow;
                return .ask;
            },
            .exec => {
                if (q.sandboxed) return .allow;
                if (mode == .auto) return if (q.escalate) self.reviewOrAsk() else .allow;
                // Escaping the read-only sandbox would defeat plan mode.
                if (mode == .plan) return .deny;
                for (self.allowed_commands.items) |c| {
                    if (std.mem.eql(u8, c.cwd, q.cwd) and std.mem.eql(u8, c.command, q.command)) return .allow;
                }
                return .ask;
            },
            .cell => {
                if (q.sandboxed) return .allow;
                if (mode == .auto) return self.reviewOrAsk();
                if (self.always_cell) return .allow;
                return .ask;
            },
            .mcp => {
                if (q.read_only) return .allow;
                if (mode == .plan) return .deny;
                if (q.always_allowed) return .allow;
                if (mode == .auto) return self.reviewOrAsk();
                for (self.allowed_mcp_tools.items) |m| {
                    if (std.mem.eql(u8, m.server, q.mcp_server) and std.mem.eql(u8, m.tool, q.mcp_tool)) return .allow;
                }
                return .ask;
            },
        }
    }

    fn reviewOrAsk(self: *Policy) Verdict {
        return if (self.review_blocks < MAX_REVIEW_BLOCKS) .review else .ask;
    }

    /// Records an "always" answer. Only widens the effect that was asked about:
    /// exec → this exact `(cwd, command)`; cell → unsandboxed cells.
    /// Workspace edits upgrade `ask` → `auto_edit` in `Session.resolveApproval`.
    /// Auto mode remembers nothing, so an answer there never skips the reviewer.
    pub fn remember(self: *Policy, effect: Effect, inside: bool, cwd: []const u8, command: []const u8) void {
        _ = inside;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.mode == .auto) return;
        switch (effect) {
            .read, .write, .mcp => {},
            .exec => {
                for (self.allowed_commands.items) |c| {
                    if (std.mem.eql(u8, c.cwd, cwd) and std.mem.eql(u8, c.command, command)) return;
                }
                const dup_cwd = self.allocator.dupe(u8, cwd) catch return;
                const dup_cmd = self.allocator.dupe(u8, command) catch {
                    self.allocator.free(dup_cwd);
                    return;
                };
                self.allowed_commands.append(self.allocator, .{ .cwd = dup_cwd, .command = dup_cmd }) catch {
                    self.allocator.free(dup_cwd);
                    self.allocator.free(dup_cmd);
                };
            },
            .cell => self.always_cell = true,
        }
    }

    pub fn rememberMcp(self: *Policy, server: []const u8, tool: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.mode == .auto) return;
        for (self.allowed_mcp_tools.items) |m| {
            if (std.mem.eql(u8, m.server, server) and std.mem.eql(u8, m.tool, tool)) return;
        }
        const dup_s = self.allocator.dupe(u8, server) catch return;
        const dup_t = self.allocator.dupe(u8, tool) catch {
            self.allocator.free(dup_s);
            return;
        };
        self.allowed_mcp_tools.append(self.allocator, .{ .server = dup_s, .tool = dup_t }) catch {
            self.allocator.free(dup_s);
            self.allocator.free(dup_t);
        };
    }

    /// Counts consecutive reviewer blocks; an allow (by the reviewer or the
    /// user) resets the streak.
    pub fn recordReview(self: *Policy, allowed: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.review_blocks = if (allowed) 0 else self.review_blocks +| 1;
    }
};

pub const ResolvedPath = struct {
    full: []u8,
    real: []u8,
    inside: bool,
    protected_git: bool = false,

    pub fn deinit(self: *ResolvedPath, allocator: Allocator) void {
        allocator.free(self.full);
        allocator.free(self.real);
        self.* = undefined;
    }
};

/// Resolves `rel` against `workspace` (lexically, then through symlinks of the
/// longest existing prefix) and reports whether it stays inside the workspace
/// and whether it enters `.git`.
pub fn resolvePath(allocator: Allocator, io: std.Io, workspace: []const u8, rel: []const u8) !ResolvedPath {
    const lexical = try std.fs.path.resolveAlloc(allocator, &.{ workspace, rel });
    errdefer allocator.free(lexical);

    const real_ws_opt: ?[:0]u8 = std.Io.Dir.realPathFileAbsoluteAlloc(io, workspace, allocator) catch null;
    defer if (real_ws_opt) |rw| allocator.free(rw);
    // A workspace that does not exist (yet) can only be checked lexically.
    const real_ws = real_ws_opt orelse {
        const real = try allocator.dupe(u8, lexical);
        return .{
            .full = lexical,
            .real = real,
            .inside = isWithin(workspace, lexical),
            .protected_git = isWithinGit(workspace, lexical),
        };
    };

    // Walk up to the deepest existing ancestor and canonicalize it so a
    // symlink inside the workspace cannot point the write elsewhere.
    var probe: []const u8 = lexical;
    var real_prefix: ?[:0]u8 = null;
    while (true) {
        real_prefix = std.Io.Dir.realPathFileAbsoluteAlloc(io, probe, allocator) catch null;
        if (real_prefix != null) break;
        probe = std.fs.path.dirname(probe) orelse break;
    }
    defer if (real_prefix) |rp| allocator.free(rp);

    const checked: []u8 = if (real_prefix) |rp| blk: {
        const rest = lexical[probe.len..];
        break :blk try std.fmt.allocPrint(allocator, "{s}{s}", .{ rp, rest });
    } else try allocator.dupe(u8, lexical);
    errdefer allocator.free(checked);

    return .{
        .full = lexical,
        .real = checked,
        .inside = isWithin(real_ws, checked),
        .protected_git = isWithinGit(real_ws, checked),
    };
}

fn isWithin(root: []const u8, path: []const u8) bool {
    const r = std.mem.trimEnd(u8, root, "/");
    if (!std.mem.startsWith(u8, path, r)) return false;
    return path.len == r.len or path[r.len] == '/';
}

fn isWithinGit(root: []const u8, path: []const u8) bool {
    const r = std.mem.trimEnd(u8, root, "/");
    if (!std.mem.startsWith(u8, path, r)) return false;
    const rest = path[r.len..];
    if (!std.mem.startsWith(u8, rest, "/.git")) return false;
    return rest.len == "/.git".len or rest["/.git".len] == '/';
}

test "Policy gates writes and exec by mode and remembered answers" {
    var p = Policy.init(std.testing.allocator, std.testing.io, .ask);
    defer p.deinit();
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .read }));
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .read, .inside = false }));
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .read, .inside = false, .sandboxed = true }));
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .write }));
    p.remember(.exec, true, "/ws", "ls");
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .exec, .cwd = "/ws", .command = "ls" }));
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .exec, .cwd = "/other", .command = "ls" }));
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .exec, .cwd = "/ws", .command = "rm -rf /" }));
    // "always" on a command never widens edit permission.
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .write }));
    p.setMode(.auto_edit);
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .write }));
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .write, .inside = false }));
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .write, .protected = true }));
    p.setMode(.plan);
    try std.testing.expectEqual(Verdict.deny, p.check(.{ .effect = .write }));
    try std.testing.expectEqual(Verdict.deny, p.check(.{ .effect = .write, .protected = true }));
    try std.testing.expectEqual(Verdict.deny, p.check(.{ .effect = .exec, .cwd = "/ws", .command = "ls" }));
}

test "Policy lets sandboxed commands and cells run, and escalations ask" {
    var p = Policy.init(std.testing.allocator, std.testing.io, .ask);
    defer p.deinit();
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .exec, .command = "make", .sandboxed = true }));
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .exec, .command = "make" }));
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .cell, .sandboxed = true }));
    // No sandbox available: every cell asks until the user says "always".
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .cell }));
    p.setMode(.plan);
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .exec, .command = "git log", .sandboxed = true }));
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .cell }));
    p.remember(.cell, true, "", "");
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .cell }));
}

test "Policy auto mode with a sandbox reviews only what leaves it" {
    var p = Policy.init(std.testing.allocator, std.testing.io, .auto);
    defer p.deinit();
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .cell, .sandboxed = true }));
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .exec, .command = "make test", .sandboxed = true }));
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .write }));
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .read, .inside = false }));
    try std.testing.expectEqual(Verdict.review, p.check(.{ .effect = .exec, .command = "pip install x", .escalate = true }));
    try std.testing.expectEqual(Verdict.review, p.check(.{ .effect = .write, .inside = false, .escalate = true }));
    try std.testing.expectEqual(Verdict.review, p.check(.{ .effect = .write, .protected = true, .escalate = true }));

    // Repeated blocks hand escalations back to the user; an allow resumes review.
    for (0..MAX_REVIEW_BLOCKS) |_| p.recordReview(false);
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .exec, .command = "pip install x", .escalate = true }));
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .cell, .sandboxed = true }));
    p.recordReview(true);
    try std.testing.expectEqual(Verdict.review, p.check(.{ .effect = .exec, .command = "pip install x", .escalate = true }));

    // An "always" given in auto mode is not remembered, here or after a switch.
    p.remember(.exec, false, "/ws", "pip install x");
    try std.testing.expectEqual(Verdict.review, p.check(.{ .effect = .exec, .cwd = "/ws", .command = "pip install x", .escalate = true }));
    p.setMode(.ask);
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .exec, .cwd = "/ws", .command = "pip install x", .escalate = true }));
}

test "Policy auto mode without a sandbox reviews cells and falls back to the user after repeated blocks" {
    var p = Policy.init(std.testing.allocator, std.testing.io, .auto);
    defer p.deinit();
    try std.testing.expectEqual(Verdict.review, p.check(.{ .effect = .cell }));
    // The reviewed cell could do these natively.
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .exec, .command = "rm x" }));
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .write, .inside = false }));
    for (0..MAX_REVIEW_BLOCKS) |_| p.recordReview(false);
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .cell }));
    p.recordReview(true);
    try std.testing.expectEqual(Verdict.review, p.check(.{ .effect = .cell }));

    // Remembering "always" in auto mode never disables the reviewer.
    p.remember(.cell, true, "", "");
    try std.testing.expectEqual(Verdict.review, p.check(.{ .effect = .cell }));
    for (0..MAX_REVIEW_BLOCKS) |_| p.recordReview(false);
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .cell }));

    // Remembering "always" in unsandboxed ask mode does not bypass auto review either.
    p.setMode(.ask);
    p.remember(.cell, true, "", "");
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .cell }));
    p.setMode(.auto);
    try std.testing.expectEqual(Verdict.review, p.check(.{ .effect = .cell }));
    p.setMode(.ask);
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .cell }));

    p.setMode(.full_access);
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .cell }));
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .read, .inside = false }));
}

test "resolvePath detects escapes, real symlink targets, and protected .git" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var a = try resolvePath(alloc, io, "/tmp/pylon-ws-none", "src/x.zig");
    defer a.deinit(alloc);
    try std.testing.expect(a.inside);
    try std.testing.expect(!a.protected_git);
    var b = try resolvePath(alloc, io, "/tmp/pylon-ws-none", "../etc/passwd");
    defer b.deinit(alloc);
    try std.testing.expect(!b.inside);
    var c = try resolvePath(alloc, io, "/tmp/pylon-ws-none", "/etc/passwd");
    defer c.deinit(alloc);
    try std.testing.expect(!c.inside);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ws/.git/hooks");
    try tmp.dir.createDirPath(io, "outside");
    const base = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(base);
    const ws = try std.fmt.allocPrint(alloc, "{s}/ws", .{base});
    defer alloc.free(ws);
    const out = try std.fmt.allocPrint(alloc, "{s}/outside", .{base});
    defer alloc.free(out);
    const link_path = try std.fmt.allocPrint(alloc, "{s}/escape", .{ws});
    defer alloc.free(link_path);
    try std.Io.Dir.symLinkAbsolute(io, out, link_path, .{ .is_directory = true });
    const git_link = try std.fmt.allocPrint(alloc, "{s}/githook", .{ws});
    defer alloc.free(git_link);
    const git_hooks = try std.fmt.allocPrint(alloc, "{s}/.git/hooks", .{ws});
    defer alloc.free(git_hooks);
    try std.Io.Dir.symLinkAbsolute(io, git_hooks, git_link, .{ .is_directory = true });

    var esc = try resolvePath(alloc, io, ws, "escape/secret.txt");
    defer esc.deinit(alloc);
    try std.testing.expect(!esc.inside);
    try std.testing.expect(std.mem.startsWith(u8, esc.real, out));

    var g1 = try resolvePath(alloc, io, ws, ".git/config");
    defer g1.deinit(alloc);
    try std.testing.expect(g1.inside);
    try std.testing.expect(g1.protected_git);

    var g2 = try resolvePath(alloc, io, ws, "githook/pre-commit");
    defer g2.deinit(alloc);
    try std.testing.expect(g2.inside);
    try std.testing.expect(g2.protected_git);

    var gi = try resolvePath(alloc, io, ws, ".gitignore");
    defer gi.deinit(alloc);
    try std.testing.expect(gi.inside);
    try std.testing.expect(!gi.protected_git);

    var gh = try resolvePath(alloc, io, ws, ".github/ci.yml");
    defer gh.deinit(alloc);
    try std.testing.expect(gh.inside);
    try std.testing.expect(!gh.protected_git);
}

test "Policy gates .mcp across all five modes and respects read_only, always_allowed, and rememberMcp" {
    var p = Policy.init(std.testing.allocator, std.testing.io, .plan);
    defer p.deinit();

    // plan: read_only allowed; side-effecting denied even if always_allowed
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .mcp, .read_only = true, .mcp_server = "s", .mcp_tool = "r" }));
    try std.testing.expectEqual(Verdict.deny, p.check(.{ .effect = .mcp, .read_only = false, .always_allowed = true, .mcp_server = "s", .mcp_tool = "w" }));

    // ask & auto_edit: read_only allow, always_allowed allow, others ask until rememberMcp
    inline for (.{ frames.PermissionMode.ask, frames.PermissionMode.auto_edit }) |m| {
        p.setMode(m);
        try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .mcp, .read_only = true, .mcp_server = "s", .mcp_tool = "r" }));
        try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .mcp, .always_allowed = true, .mcp_server = "s", .mcp_tool = "w" }));
        try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .mcp, .mcp_server = "s", .mcp_tool = "w" }));
    }
    p.setMode(.ask);
    p.rememberMcp("s", "w");
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .mcp, .mcp_server = "s", .mcp_tool = "w" }));
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .mcp, .mcp_server = "s", .mcp_tool = "other" }));

    // auto: read_only allow, always_allowed allow, others review (even if remembered earlier? Wait: rememberMcp is checked after auto)
    p.setMode(.auto);
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .mcp, .read_only = true, .mcp_server = "s", .mcp_tool = "r" }));
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .mcp, .always_allowed = true, .mcp_server = "s", .mcp_tool = "w" }));
    try std.testing.expectEqual(Verdict.review, p.check(.{ .effect = .mcp, .mcp_server = "s", .mcp_tool = "w" }));

    // full_access: allow everything
    p.setMode(.full_access);
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .mcp, .mcp_server = "s", .mcp_tool = "w" }));

    // skill_root lets .read outside workspace pass without asking
    p.setMode(.ask);
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .read, .inside = false }));
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .read, .inside = false, .skill_root = true }));
}
