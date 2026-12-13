const std = @import("std");
const builtin = @import("builtin");
const frames = @import("../../../core/protocol/frames.zig");
const shell = @import("../../../core/process.zig");

const Allocator = std.mem.Allocator;

/// What a sandboxed process may write. Reads are not restricted; the network
/// is always cut off.
pub const Profile = enum {
    /// No sandbox.
    none,
    /// Only temp dirs are writable.
    read_only,
    /// The workspace (minus `.git`) and temp dirs are writable.
    workspace_write,

    /// The profile a permission mode asks for (before checking availability).
    pub fn forMode(mode: frames.PermissionMode) Profile {
        return switch (mode) {
            .plan => .read_only,
            .ask, .auto_edit, .auto => .workspace_write,
            .full_access => .none,
        };
    }

    pub fn toString(self: Profile) []const u8 {
        return @tagName(self);
    }
};

pub const Backend = enum {
    /// Linux bubblewrap.
    bwrap,
    /// macOS sandbox-exec (Seatbelt).
    seatbelt,
    unavailable,

    pub fn toString(self: Backend) []const u8 {
        return @tagName(self);
    }
};

/// Probes the platform sandbox once by running `true` under the same
/// profile the kernel gets. A missing binary, a kernel that forbids user
/// namespaces or a profile the platform rejects all end up `.unavailable`.
pub fn detect(allocator: Allocator, io: std.Io) Backend {
    const backend: Backend, const true_bin: []const u8 = switch (builtin.os.tag) {
        .linux => .{ .bwrap, "true" },
        .macos => .{ .seatbelt, "/usr/bin/true" },
        else => return .unavailable,
    };
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const argv = wrap(arena.allocator(), io, backend, .{ .profile = .workspace_write, .workspace = "/tmp" }, &.{true_bin}) catch return .unavailable;
    var res = shell.run(allocator, io, .{ .token = null, .argv = argv, .cwd = "/", .timeout_ms = 10_000 }) catch |err| {
        std.log.warn("sandbox: {s} unavailable ({s}); Python runs unsandboxed and each cell needs approval", .{ argv[0], @errorName(err) });
        return .unavailable;
    };
    defer res.deinit(allocator);
    if (res.exit_code != 0) {
        std.log.warn("sandbox: {s} probe failed (exit {d}): {s}", .{ argv[0], res.exit_code, std.mem.trim(u8, res.stderr, " \r\n") });
        return .unavailable;
    }
    return backend;
}

pub const Spec = struct {
    profile: Profile,
    workspace: []const u8,
    /// Extra writable directory (the kernel's snapshot dir); must exist.
    extra_writable: ?[]const u8 = null,
};

/// Prefixes `inner` so it runs under `backend` with `spec`. Requires an
/// active backend and a profile other than `.none`. Allocates in `arena`.
pub fn wrap(arena: Allocator, io: std.Io, backend: Backend, spec: Spec, inner: []const []const u8) ![]const []const u8 {
    std.debug.assert(spec.profile != .none);
    // Bind targets and Seatbelt subpaths must be canonical (/tmp → /private/tmp on macOS).
    const ws = try realOrSelf(arena, io, spec.workspace);
    const extra = if (spec.extra_writable) |e| try realOrSelf(arena, io, e) else null;
    const git_dir = try std.fmt.allocPrint(arena, "{s}/.git", .{ws});
    const has_git = if (std.Io.Dir.cwd().statFile(io, git_dir, .{})) |_| true else |_| false;

    var argv: std.ArrayList([]const u8) = .empty;
    switch (backend) {
        .bwrap => {
            try argv.appendSlice(arena, &.{ "bwrap", "--unshare-net", "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc" });
            // Later mounts win: temp dirs first, then the workspace (which may
            // live under /tmp), then the read-only `.git` inside it.
            try argv.appendSlice(arena, &.{ "--bind", "/tmp", "/tmp" });
            if (extra) |e| try argv.appendSlice(arena, &.{ "--bind", e, e });
            switch (spec.profile) {
                .workspace_write => {
                    try argv.appendSlice(arena, &.{ "--bind", ws, ws });
                    if (has_git) try argv.appendSlice(arena, &.{ "--ro-bind", git_dir, git_dir });
                },
                .read_only => try argv.appendSlice(arena, &.{ "--ro-bind", ws, ws }),
                .none => unreachable,
            }
            try argv.append(arena, "--");
        },
        .seatbelt => {
            var aw: std.Io.Writer.Allocating = .init(arena);
            const w = &aw.writer;
            // The last matching rule wins.
            try w.writeAll(
                \\(version 1)
                \\(allow default)
                \\(deny network*)
                \\(deny file-write*)
                \\(allow file-write* (literal "/dev/null") (literal "/dev/zero") (literal "/dev/tty") (literal "/dev/ptmx") (regex #"^/dev/fd/") (regex #"^/dev/ttys")
                \\  (subpath "/private/tmp") (subpath "/private/var/folders"))
                \\
            );
            switch (spec.profile) {
                .workspace_write => {
                    try sbplRule(w, "allow", ws);
                    try sbplRule(w, "deny", git_dir);
                },
                .read_only => try sbplRule(w, "deny", ws),
                .none => unreachable,
            }
            if (extra) |e| try sbplRule(w, "allow", e);
            try argv.appendSlice(arena, &.{ "/usr/bin/sandbox-exec", "-p", aw.written() });
        },
        .unavailable => unreachable,
    }
    try argv.appendSlice(arena, inner);
    return argv.items;
}

fn realOrSelf(arena: Allocator, io: std.Io, path: []const u8) ![]const u8 {
    return std.Io.Dir.realPathFileAbsoluteAlloc(io, path, arena) catch arena.dupe(u8, path);
}

fn sbplRule(w: *std.Io.Writer, verdict: []const u8, path: []const u8) !void {
    try w.print("({s} file-write* (subpath \"", .{verdict});
    for (path) |c| {
        if (c == '"' or c == '\\') try w.writeByte('\\');
        try w.writeByte(c);
    }
    try w.writeAll("\"))\n");
}

test "Profile follows the permission mode" {
    try std.testing.expectEqual(Profile.read_only, Profile.forMode(.plan));
    try std.testing.expectEqual(Profile.workspace_write, Profile.forMode(.ask));
    try std.testing.expectEqual(Profile.workspace_write, Profile.forMode(.auto_edit));
    try std.testing.expectEqual(Profile.workspace_write, Profile.forMode(.auto));
    try std.testing.expectEqual(Profile.none, Profile.forMode(.full_access));
}

test "wrap orders bwrap mounts so .git stays read-only inside a writable workspace" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git");
    const ws = try tmp.dir.realPathFileAlloc(io, ".", arena);

    const argv = try wrap(arena, io, .bwrap, .{ .profile = .workspace_write, .workspace = ws }, &.{ "python3", "-u" });
    const joined = try std.mem.join(arena, " ", argv);
    const git = try std.fmt.allocPrint(arena, "--bind {s} {s} --ro-bind {s}/.git {s}/.git -- python3 -u", .{ ws, ws, ws, ws });
    try std.testing.expect(std.mem.endsWith(u8, joined, git));
    try std.testing.expect(std.mem.indexOf(u8, joined, "--unshare-net") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "--bind /tmp /tmp").? < std.mem.indexOf(u8, joined, git).?);

    const ro = try std.mem.join(arena, " ", try wrap(arena, io, .bwrap, .{ .profile = .read_only, .workspace = ws }, &.{"true"}));
    try std.testing.expect(std.mem.indexOf(u8, ro, try std.fmt.allocPrint(arena, "--ro-bind {s} {s} -- true", .{ ws, ws })) != null);
    try std.testing.expect(std.mem.indexOf(u8, ro, try std.fmt.allocPrint(arena, "--bind {s}", .{ws})) == null);

    const sb = try wrap(arena, io, .seatbelt, .{ .profile = .workspace_write, .workspace = ws }, &.{"true"});
    try std.testing.expect(std.mem.indexOf(u8, sb[2], try std.fmt.allocPrint(arena, "(deny file-write* (subpath \"{s}/.git\"))", .{ws})) != null);

    try tmp.dir.createDirPath(io, "snap");
    const extra = try tmp.dir.realPathFileAlloc(io, "snap", arena);
    const sb_ro = try wrap(arena, io, .seatbelt, .{ .profile = .read_only, .workspace = ws, .extra_writable = extra }, &.{"true"});
    const deny_ws = try std.fmt.allocPrint(arena, "(deny file-write* (subpath \"{s}\"))", .{ws});
    const allow_ws = try std.fmt.allocPrint(arena, "(allow file-write* (subpath \"{s}\"))", .{ws});
    const allow_extra = try std.fmt.allocPrint(arena, "(allow file-write* (subpath \"{s}\"))", .{extra});
    const tmp_rule_idx = std.mem.indexOf(u8, sb_ro[2], "(subpath \"/private/var/folders\")").?;
    const deny_ws_idx = std.mem.indexOf(u8, sb_ro[2], deny_ws).?;
    const allow_extra_idx = std.mem.indexOf(u8, sb_ro[2], allow_extra).?;
    try std.testing.expect(tmp_rule_idx < deny_ws_idx);
    try std.testing.expect(deny_ws_idx < allow_extra_idx);
    try std.testing.expect(std.mem.indexOf(u8, sb_ro[2], allow_ws) == null);
}
