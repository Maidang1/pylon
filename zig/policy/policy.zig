const std = @import("std");
const frames = @import("../protocol/frames.zig");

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
};

/// `review`: ask the auto-mode reviewer model instead of the user.
pub const Verdict = enum { allow, ask, deny, review };

/// After this many reviewer blocks in a row, cells go back to the user.
pub const MAX_REVIEW_BLOCKS = 3;

pub const Query = struct {
    effect: Effect,
    /// The target path (read/write) stays inside the workspace.
    inside: bool = true,
    /// Shell command for `.exec`.
    command: []const u8 = "",
    /// `.exec` / `.cell` runs inside the OS sandbox, which is the boundary
    /// that makes it safe to run without asking.
    sandboxed: bool = false,
};

/// Single permission gate shared by every side-effecting host tool of a
/// session tree (subagents share their root's policy).
pub const Policy = struct {
    allocator: Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    mode: frames.PermissionMode,
    /// Set by an "always" answer to an edit approval (workspace files only).
    always_edit: bool = false,
    /// Set by an "always" answer to an unsandboxed-cell approval.
    always_cell: bool = false,
    /// Consecutive cells blocked by the auto-mode reviewer.
    review_blocks: u8 = 0,
    /// Exact shell commands approved with "always".
    allowed_commands: std.ArrayList([]u8) = .empty,

    pub fn init(allocator: Allocator, io: std.Io, mode: frames.PermissionMode) Policy {
        return .{ .allocator = allocator, .io = io, .mode = mode };
    }

    pub fn deinit(self: *Policy) void {
        for (self.allowed_commands.items) |c| self.allocator.free(c);
        self.allowed_commands.deinit(self.allocator);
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
            // In auto mode the reviewed cell could do the same natively.
            .read => return if (q.inside or mode == .auto) .allow else .ask,
            .write => {
                if (mode == .plan) return .deny;
                if (mode == .auto) return .allow;
                // Writes outside the workspace always need an explicit answer.
                if (!q.inside) return .ask;
                if (mode == .auto_edit or self.always_edit) return .allow;
                return .ask;
            },
            .exec => {
                if (q.sandboxed or mode == .auto) return .allow;
                // Escaping the read-only sandbox would defeat plan mode.
                if (mode == .plan) return .deny;
                for (self.allowed_commands.items) |c| {
                    if (std.mem.eql(u8, c, q.command)) return .allow;
                }
                return .ask;
            },
            .cell => {
                if (q.sandboxed) return .allow;
                if (mode == .auto) return if (self.review_blocks < MAX_REVIEW_BLOCKS) .review else .ask;
                if (self.always_cell) return .allow;
                return .ask;
            },
        }
    }

    /// Records an "always" answer. Only widens the effect that was asked about:
    /// edits → workspace edits; exec → this exact command; cell → unsandboxed cells.
    pub fn remember(self: *Policy, effect: Effect, inside: bool, command: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        switch (effect) {
            .read => {},
            .write => if (inside) {
                self.always_edit = true;
            },
            .exec => {
                for (self.allowed_commands.items) |c| {
                    if (std.mem.eql(u8, c, command)) return;
                }
                const dup = self.allocator.dupe(u8, command) catch return;
                self.allowed_commands.append(self.allocator, dup) catch self.allocator.free(dup);
            },
            .cell => if (self.mode != .auto) {
                self.always_cell = true;
            },
        }
    }

    /// Counts consecutive reviewer blocks; an allow (by the reviewer or the
    /// user) resets the streak.
    pub fn recordCellDecision(self: *Policy, allowed: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.review_blocks = if (allowed) 0 else self.review_blocks +| 1;
    }
};

pub const ResolvedPath = struct {
    full: []u8,
    inside: bool,

    pub fn deinit(self: *ResolvedPath, allocator: Allocator) void {
        allocator.free(self.full);
        self.* = undefined;
    }
};

/// Resolves `rel` against `workspace` (lexically, then through symlinks of the
/// longest existing prefix) and reports whether it stays inside the workspace.
pub fn resolvePath(allocator: Allocator, io: std.Io, workspace: []const u8, rel: []const u8) !ResolvedPath {
    const lexical = try std.fs.path.resolve(allocator, &.{ workspace, rel });
    errdefer allocator.free(lexical);

    const real_ws_opt: ?[:0]u8 = std.Io.Dir.realPathFileAbsoluteAlloc(io, workspace, allocator) catch null;
    defer if (real_ws_opt) |rw| allocator.free(rw);
    // A workspace that does not exist (yet) can only be checked lexically.
    const real_ws = real_ws_opt orelse return .{ .full = lexical, .inside = isWithin(workspace, lexical) };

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

    const checked: []const u8 = if (real_prefix) |rp| blk: {
        const rest = lexical[probe.len..];
        break :blk try std.fmt.allocPrint(allocator, "{s}{s}", .{ rp, rest });
    } else try allocator.dupe(u8, lexical);
    defer allocator.free(checked);

    return .{ .full = lexical, .inside = isWithin(real_ws, checked) };
}

fn isWithin(root: []const u8, path: []const u8) bool {
    const r = std.mem.trimEnd(u8, root, "/");
    if (!std.mem.startsWith(u8, path, r)) return false;
    return path.len == r.len or path[r.len] == '/';
}

test "Policy gates writes and exec by mode and remembered answers" {
    var p = Policy.init(std.testing.allocator, std.testing.io, .ask);
    defer p.deinit();
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .read }));
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .read, .inside = false }));
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .write }));
    p.remember(.exec, true, "ls");
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .exec, .command = "ls" }));
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .exec, .command = "rm -rf /" }));
    // "always" on a command never widens edit permission.
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .write }));
    p.setMode(.auto_edit);
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .write }));
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .write, .inside = false }));
    p.setMode(.plan);
    try std.testing.expectEqual(Verdict.deny, p.check(.{ .effect = .write }));
    try std.testing.expectEqual(Verdict.deny, p.check(.{ .effect = .exec, .command = "ls" }));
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
    p.remember(.cell, true, "");
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .cell }));
}

test "Policy auto mode reviews cells and falls back to the user after repeated blocks" {
    var p = Policy.init(std.testing.allocator, std.testing.io, .auto);
    defer p.deinit();
    try std.testing.expectEqual(Verdict.review, p.check(.{ .effect = .cell }));
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .exec, .command = "rm x" }));
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .write, .inside = false }));
    for (0..MAX_REVIEW_BLOCKS) |_| p.recordCellDecision(false);
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .cell }));
    p.recordCellDecision(true);
    try std.testing.expectEqual(Verdict.review, p.check(.{ .effect = .cell }));

    // Remembering "always" in auto mode never disables the reviewer.
    p.remember(.cell, true, "");
    try std.testing.expectEqual(Verdict.review, p.check(.{ .effect = .cell }));
    for (0..MAX_REVIEW_BLOCKS) |_| p.recordCellDecision(false);
    try std.testing.expectEqual(Verdict.ask, p.check(.{ .effect = .cell }));

    // Remembering "always" in unsandboxed ask mode does not bypass auto review either.
    p.setMode(.ask);
    p.remember(.cell, true, "");
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .cell }));
    p.setMode(.auto);
    try std.testing.expectEqual(Verdict.review, p.check(.{ .effect = .cell }));
    p.setMode(.ask);
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .cell }));

    p.setMode(.full_access);
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .cell }));
    try std.testing.expectEqual(Verdict.allow, p.check(.{ .effect = .read, .inside = false }));
}

test "resolvePath detects escapes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var a = try resolvePath(alloc, io, "/tmp/pylon-ws-none", "src/x.zig");
    defer a.deinit(alloc);
    try std.testing.expect(a.inside);
    var b = try resolvePath(alloc, io, "/tmp/pylon-ws-none", "../etc/passwd");
    defer b.deinit(alloc);
    try std.testing.expect(!b.inside);
    var c = try resolvePath(alloc, io, "/tmp/pylon-ws-none", "/etc/passwd");
    defer c.deinit(alloc);
    try std.testing.expect(!c.inside);
}
