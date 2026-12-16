//! Shared source parsing and temporary checkouts for packages and plugins.
const std = @import("std");
const core = @import("../../../core/protocol/management.zig");
const shell = @import("../../../core/process.zig");
const store = @import("manage_store.zig");
const Ctx = core.Context;
const cwd = std.Io.Dir.cwd();
const eq = core.eq;

pub const Source = struct {
    kind: enum { git, npm },
    identity: []const u8,
    spec: []const u8,
    ref: ?[]const u8,

    pub fn matches(self: Source, other: Source) bool {
        return self.kind == other.kind and eq(self.identity, other.identity);
    }
};

pub fn remotePath(path: []const u8) bool {
    for ([_][]const u8{ "npm:", "git:", "git@", "github:" }) |prefix|
        if (std.ascii.startsWithIgnoreCase(path, prefix)) return true;
    const colon = std.mem.indexOf(u8, path, "://") orelse return false;
    if (colon == 0) return false;
    for (path[0..colon]) |c| if (!std.ascii.isAlphabetic(c)) return false;
    return true;
}

fn npmPart(part: []const u8) bool {
    if (part.len == 0 or part[0] == '.' or part[0] == '-') return false;
    for (part) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._-~", c) == null) return false;
    return true;
}

fn parseRemote(a: std.mem.Allocator, input: []const u8) !Source {
    if (std.ascii.startsWithIgnoreCase(input, "npm:")) {
        const spec = std.mem.trim(u8, input[4..], " \t");
        if (spec.len == 0) return error.InvalidNpmPackage;
        const end = std.mem.indexOfScalarPos(u8, spec, 1, '@') orelse spec.len;
        const name = spec[0..end];
        if (name[0] == '@') {
            const slash = std.mem.indexOfScalar(u8, name, '/') orelse return error.InvalidNpmPackage;
            if (!npmPart(name[1..slash]) or !npmPart(name[slash + 1 ..])) return error.InvalidNpmPackage;
        } else if (!npmPart(name)) return error.InvalidNpmPackage;
        const version = if (end < spec.len) spec[end + 1 ..] else null;
        if (version) |v| {
            if (v.len == 0 or std.mem.indexOfAny(u8, v, "/:@\\\r\n") != null) return error.InvalidNpmVersion;
        }
        return .{ .kind = .npm, .identity = name, .spec = spec, .ref = version };
    }
    var url = input;
    if (std.ascii.startsWithIgnoreCase(url, "git:") and !std.ascii.startsWithIgnoreCase(url, "git://")) url = url[4..];
    if (std.ascii.startsWithIgnoreCase(url, "github:")) url = try std.fmt.allocPrint(a, "github.com/{s}", .{url[7..]});
    const scp = std.ascii.startsWithIgnoreCase(url, "git@");
    if (!scp and std.mem.indexOf(u8, url, "://") == null) {
        const host = url[0 .. std.mem.indexOfScalar(u8, url, '/') orelse return error.InvalidGitUrl];
        if (!eq(host, "localhost") and std.mem.indexOfScalar(u8, host, '.') == null) return error.InvalidGitUrl;
        url = try std.fmt.allocPrint(a, "https://{s}", .{url});
    }
    var start: usize = 4;
    if (!scp) {
        for ([_][]const u8{ "https://", "http://", "ssh://", "git://", "file://" }) |prefix| {
            if (std.ascii.startsWithIgnoreCase(url, prefix)) {
                start = prefix.len;
                break;
            }
        } else return error.UnsupportedGitProtocol;
    }
    const separator = std.mem.indexOfScalarPos(u8, url, start, if (scp) ':' else '/') orelse return error.InvalidGitUrl;
    const authority = url[start..separator];
    const host = if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| authority[at + 1 ..] else authority;
    if ((host.len == 0 and !std.ascii.startsWithIgnoreCase(url, "file://")) or std.mem.indexOfAny(u8, authority, " \t\r\n") != null) return error.InvalidGitUrl;
    const path = url[separator + 1 ..];
    const end = std.mem.indexOfAny(u8, path, "@#") orelse path.len;
    const ref = if (end < path.len) path[end + 1 ..] else null;
    if (ref) |r| {
        if (r.len == 0 or r[0] == '-' or std.mem.indexOfAny(u8, r, " \t\r\n") != null) return error.InvalidGitRef;
    }
    var repo = std.mem.trimEnd(u8, path[0..end], "/");
    if (std.mem.endsWith(u8, repo, ".git")) repo = repo[0 .. repo.len - 4];
    if (repo.len == 0 or eq(std.fs.path.basename(repo), ".") or eq(std.fs.path.basename(repo), "..")) return error.InvalidGitUrl;
    return .{
        .kind = .git,
        .identity = try std.fmt.allocPrint(a, "{s}/{s}", .{ host, repo }),
        .spec = url[0 .. separator + 1 + end],
        .ref = ref,
    };
}

pub fn parse(ctx: *Ctx, spec: []const u8) !?Source {
    if (!remotePath(spec)) return null;
    return parseRemote(ctx.allocator, spec) catch |err| return store.fail(ctx, "Invalid package source ({s}): {s}", .{ @errorName(err), spec });
}

pub fn run(ctx: *Ctx, argv: []const []const u8, dir: []const u8) !void {
    var env = try ctx.env.clone(ctx.allocator);
    defer env.deinit();
    try env.put("GIT_TERMINAL_PROMPT", "0");
    var r = shell.run(ctx.allocator, ctx.io, .{
        .token = null,
        .argv = argv,
        .cwd = dir,
        .timeout_ms = 120_000,
        .environ_map = &env,
    }) catch |err| return store.fail(ctx, "Failed to invoke {s}: {s}", .{ argv[0], @errorName(err) });
    defer r.deinit(ctx.allocator);
    if (r.timed_out) return store.fail(ctx, "{s} command timed out", .{argv[0]});
    if (r.exit_code != 0) {
        const msg = std.mem.trim(u8, if (r.stderr.len > 0) r.stderr else r.stdout, " \r\n\t");
        return store.fail(ctx, "{s} failed: {s}", .{ argv[0], if (msg.len > 0) msg else "non-zero exit" });
    }
}

pub fn clone(ctx: *Ctx, url: []const u8, ref: ?[]const u8, destination: []const u8) !void {
    if (ref) |revision| {
        if (revision.len == 0 or revision[0] == '-' or std.mem.indexOfAny(u8, revision, " \t\r\n") != null) return ctx.fail("Invalid Git ref.");
        try run(ctx, &.{ "git", "clone", "--no-checkout", "--", url, destination }, ctx.paths.workspace);
        // Unqualified remote branches are not local refs in a fresh clone.
        const branch = try store.join(ctx, &.{ "refs/remotes/origin", revision });
        const target = if (try hasBranch(ctx, destination, branch)) branch else revision;
        try run(ctx, &.{ "git", "checkout", "--detach", target, "--" }, destination);
    } else try run(ctx, &.{ "git", "clone", "--depth", "1", "--", url, destination }, ctx.paths.workspace);
}

fn hasBranch(ctx: *Ctx, dir: []const u8, branch: []const u8) !bool {
    var r = try shell.run(ctx.allocator, ctx.io, .{
        .token = null,
        .argv = &.{ "git", "show-ref", "--verify", "--quiet", branch },
        .cwd = dir,
        .timeout_ms = 10_000,
        .environ_map = ctx.env,
    });
    defer r.deinit(ctx.allocator);
    return r.exit_code == 0;
}

pub const Checkout = struct {
    stage: []const u8,
    dir: []const u8,

    pub fn deinit(self: Checkout, ctx: *Ctx) void {
        cwd.deleteTree(ctx.io, self.stage) catch {};
    }
};

/// npm hoists dependencies to the top-level `node_modules`, but a plugin is
/// installed by copying only its own package directory. Move every sibling
/// package under the plugin so Node's resolution still finds it afterwards.
fn nestHoistedDeps(ctx: *Ctx, node_modules: []const u8, identity: []const u8, pkg_dir: []const u8) !void {
    const a = ctx.allocator;
    const io = ctx.io;
    const dir_handle = std.Io.Dir.cwd();

    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |n| a.free(n);
        names.deinit(a);
    }
    {
        var root = dir_handle.openDir(io, node_modules, .{ .iterate = true }) catch return;
        defer root.close(io);
        var it = root.iterate();
        while (it.next(io) catch return) |entry| {
            if (entry.name.len == 0 or entry.name[0] == '.') continue;
            try names.append(a, try a.dupe(u8, entry.name));
        }
    }

    const slash = std.mem.indexOfScalar(u8, identity, '/');
    for (names.items) |name| {
        if (slash) |si| {
            const scope = identity[0..si];
            if (!std.mem.eql(u8, name, scope)) {
                const dst = try store.join(ctx, &.{ pkg_dir, "node_modules", name });
                try dir_handle.createDirPath(io, std.fs.path.dirname(dst).?);
                try dir_handle.rename(try store.join(ctx, &.{ node_modules, name }), dir_handle, dst, io);
                continue;
            }
            const scope_src = try store.join(ctx, &.{ node_modules, scope });
            const target = identity[si + 1 ..];
            var siblings: std.ArrayList([]const u8) = .empty;
            defer {
                for (siblings.items) |n| a.free(n);
                siblings.deinit(a);
            }
            {
                var sub = try dir_handle.openDir(io, scope_src, .{ .iterate = true });
                defer sub.close(io);
                var sit = sub.iterate();
                while (try sit.next(io)) |e| {
                    if (std.mem.eql(u8, e.name, target) or e.name.len == 0 or e.name[0] == '.') continue;
                    try siblings.append(a, try a.dupe(u8, e.name));
                }
            }
            for (siblings.items) |sib| {
                const dst = try store.join(ctx, &.{ pkg_dir, "node_modules", scope, sib });
                try dir_handle.createDirPath(io, std.fs.path.dirname(dst).?);
                try dir_handle.rename(try store.join(ctx, &.{ scope_src, sib }), dir_handle, dst, io);
            }
        } else {
            if (std.mem.eql(u8, name, identity)) continue;
            const dst = try store.join(ctx, &.{ pkg_dir, "node_modules", name });
            try dir_handle.createDirPath(io, std.fs.path.dirname(dst).?);
            try dir_handle.rename(try store.join(ctx, &.{ node_modules, name }), dir_handle, dst, io);
        }
    }
}

pub fn rejectSymlinks(ctx: *Ctx, dir: []const u8) !void {
    var root = try cwd.openDir(ctx.io, dir, .{ .iterate = true });
    defer root.close(ctx.io);
    var walk = try root.walk(ctx.allocator);
    defer walk.deinit();
    while (try walk.next(ctx.io)) |entry| {
        if (entry.kind == .sym_link) return store.fail(ctx, "Cannot snapshot Git symlink: {s}", .{entry.path});
    }
}

pub fn fetch(ctx: *Ctx, src: Source, parent: []const u8) !Checkout {
    try cwd.createDirPath(ctx.io, parent);
    const stage = try store.join(ctx, &.{ parent, try std.fmt.allocPrint(ctx.allocator, ".fetch-{s}", .{try core.uuid(ctx)}) });
    try cwd.createDir(ctx.io, stage, .fromMode(0o700));
    errdefer cwd.deleteTree(ctx.io, stage) catch {};
    if (src.kind == .npm) {
        try run(ctx, &.{ "npm", "install", "--prefix", stage, "--ignore-scripts", "--no-audit", "--no-fund", "--no-package-lock", "--no-save", "--", src.spec }, stage);
        const node_modules = try store.join(ctx, &.{ stage, "node_modules" });
        const dir = try store.join(ctx, &.{ node_modules, src.identity });
        try nestHoistedDeps(ctx, node_modules, src.identity, dir);
        return .{ .stage = stage, .dir = dir };
    }
    const dir = try store.join(ctx, &.{ stage, std.fs.path.basename(src.identity) });
    try clone(ctx, src.spec, src.ref, dir);
    try cwd.deleteTree(ctx.io, try store.join(ctx, &.{ dir, ".git" }));
    // Snapshot copying dereferences links. Never import external trees from a checkout.
    try rejectSymlinks(ctx, dir);
    return .{ .stage = stage, .dir = dir };
}

test "Git and npm identity ignore versions and Git transport" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const git = try parseRemote(a, "git:github.com/team/repo.git@dev/one");
    try std.testing.expectEqualStrings("dev/one", git.ref.?);
    try std.testing.expectEqualStrings("https://github.com/team/repo.git", git.spec);
    for ([_][]const u8{ "git:git@github.com:team/repo", "ssh://git@github.com/team/repo.git@v2", "github:team/repo" }) |other|
        try std.testing.expect(git.matches(try parseRemote(a, other)));
    const pkg = try parseRemote(a, "npm:@org/kit@^1.0.0");
    try std.testing.expect(pkg.matches(try parseRemote(a, "npm:@org/kit")));
    try std.testing.expectEqualStrings("^1.0.0", pkg.ref.?);
    try std.testing.expectError(error.InvalidNpmPackage, parseRemote(a, "npm:../outside"));
    try std.testing.expectError(error.InvalidGitRef, parseRemote(a, "https://example.org/team/repo@--help"));
}
