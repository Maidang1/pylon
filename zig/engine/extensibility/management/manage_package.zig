//! Capability package installation, with reversible snapshot/link reconciliation.
const std = @import("std");
const core = @import("../../../core/protocol/management.zig");
const store = @import("manage_store.zig");
const snap = @import("manage_snapshot.zig");
const Ctx = core.Context;
const Value = std.json.Value;
const cwd = std.Io.Dir.cwd();
const Strings = std.ArrayList([]const u8);
pub const help =
    \\Usage:
    \\  pylon-agent package install <source> [--local]
    \\  pylon-agent package list [--local] [--json]
    \\  pylon-agent package update [source] [--local]
    \\  pylon-agent package remove|uninstall <source> [--local]
    \\
    \\Use --local to manage packages in the current workspace's .pylon directory.
    \\Sources: local path, npm:[@scope/]name[@version], git:host/org/repo[@ref] or Git URL.
    \\List and update include both scopes unless --local is used. Install and remove
    \\default to PYLON_HOME. Pinned sources are skipped during updates.
    \\Supports skills, prompts and themes, including package.json pi entries.
;
const sources = @import("package_source.zig");
const remotePath = sources.remotePath;
const discovery = @import("package_resources.zig");
const Resource = discovery.Resource;
const validResource = discovery.validResource;
const Listing = struct {
    source: []const u8,
    scope: []const u8,
    kind: []const u8,
    pinned: bool,
    path: []const u8,
    resources: []const []const u8,
};
const Receipt = struct { source: []const u8, resources: []const []const u8, hashes: Value };
const Action = enum { install, update, remove };

pub fn run(ctx: *Ctx, argv: []const []const u8) ![]const u8 {
    var manager: Manager = .{ .ctx = ctx };
    return manager.run(argv) catch |err| {
        if (manager.message) |message| return ctx.fail(message);
        return err;
    };
}
const Manager = struct {
    ctx: *Ctx,
    message: ?[]const u8 = null,
    fn fail(self: *Manager, comptime fmt: []const u8, args: anytype) anyerror {
        self.message = std.fmt.allocPrint(self.ctx.allocator, fmt, args) catch return error.OutOfMemory;
        return error.ManagementFailed;
    }
    fn run(self: *Manager, argv: []const []const u8) ![]const u8 {
        const ctx = self.ctx;
        const a = ctx.allocator;
        var args: Strings = .empty;
        var local = false;
        var json_out = false;
        for (argv) |arg| {
            if (core.eq(arg, "--local")) {
                if (local) return self.fail("{s}", .{help});
                local = true;
            } else if (core.eq(arg, "--json")) {
                json_out = true;
            } else try args.append(a, arg);
        }
        if (args.items.len == 0) return self.fail("{s}", .{help});
        const action = args.items[0];
        const listing = core.eq(action, "list");
        const updating = core.eq(action, "update");
        if ((json_out and !listing) or args.items.len > 2 or
            (listing and args.items.len != 1) or (!listing and !updating and args.items.len != 2))
            return self.fail("{s}", .{help});
        const input = if (args.items.len == 2) args.items[1] else null;
        if (input) |arg| if (arg.len == 0 or arg[0] == '-') return self.fail("{s}", .{help});
        const operation = if (listing) null else if (core.eq(action, "uninstall")) Action.remove else std.meta.stringToEnum(Action, action) orelse return self.fail("{s}", .{help});
        const workspace = try store.canonical(ctx, ctx.paths.workspace);
        const user_home = try store.canonical(ctx, try std.fs.path.resolve(a, &.{ ctx.paths.workspace, ctx.paths.home }));
        const project_home = try store.join(ctx, &.{ workspace, ".pylon" });
        const remote = if (input) |arg| try sources.parse(ctx, arg) else null;
        var messages: Strings = .empty;
        var errors: Strings = .empty;
        var records: std.ArrayList(Listing) = .empty;
        for ([_]bool{ false, true }) |is_project| {
            if (!is_project and local) continue;
            const project: ?[]const u8 = if (is_project) workspace else null;
            const home = if (is_project) project_home else user_home;
            if (is_project) {
                if (!local and (!(listing or updating) or core.eq(home, user_home) or
                    try store.stat(ctx, try store.join(ctx, &.{ home, "packages" }), false) == null)) continue;
                if (core.eq(home, user_home)) return self.fail("The project .pylon directory is also PYLON_HOME. Use a separate workspace.", .{});
                for ([_][]const u8{ "", "packages", "skills", "prompts", "themes" }) |part| {
                    const dir = if (part.len == 0) home else try store.join(ctx, &.{ home, part });
                    if (try store.stat(ctx, dir, false)) |info| {
                        if (info.kind == .sym_link) return self.fail("Project package directory must not be a symlink: {s}", .{dir});
                    }
                }
            }
            const lock = if (listing) null else try store.lock(ctx, home);
            defer if (lock) |l| l.deinit();
            const requested = if (input) |arg| (if (remote != null) arg else try self.localSource(arg, project)) else null;
            if (!listing and !updating and remote == null) return self.change(home, requested.?, operation.?, project);
            for (try self.list(home)) |item| {
                const origin = try sources.parse(ctx, item.source);
                if (listing) {
                    const pinned = origin != null and origin.?.ref != null;
                    const scope = if (is_project) @as([]const u8, "project") else "user";
                    if (json_out) {
                        try records.append(a, .{
                            .source = item.source,
                            .scope = scope,
                            .kind = if (origin) |r| @tagName(r.kind) else "local",
                            .pinned = pinned,
                            .resources = item.resources,
                            .path = try snap.packageDir(ctx, home, item.source),
                        });
                    } else {
                        try messages.append(a, try std.fmt.allocPrint(a, "{s}{s}{s}", .{ item.source, if (is_project and !local) " [project]" else "", if (pinned) " (pinned)" else "" }));
                        for (item.resources) |path| try messages.append(a, try std.fmt.allocPrint(a, "  {s}", .{path}));
                    }
                    continue;
                }
                if (remote) |r| {
                    if (origin == null or !r.matches(origin.?)) continue;
                } else if (requested) |path| {
                    if (!core.eq(path, item.source)) continue;
                }
                if (!updating) return self.change(home, item.source, operation.?, project);
                ctx.last_error = null;
                const was_muted = ctx.mute_errors;
                ctx.mute_errors = true;
                defer ctx.mute_errors = was_muted;
                const result = self.change(home, item.source, .update, project) catch |err| {
                    const message = self.message orelse ctx.last_error orelse @errorName(err);
                    try errors.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ item.source, message }));
                    self.message = null;
                    continue;
                };
                try messages.append(a, result);
            }
            if (!listing and !updating) return self.change(home, requested.?, operation.?, project);
        }
        if (json_out) return store.json(ctx, .{ .packages = records.items }, false);
        if (errors.items.len > 0) {
            try messages.appendSlice(a, errors.items);
            return self.fail("{s}", .{try std.mem.join(a, "\n", messages.items)});
        }
        if (messages.items.len == 0 and input != null) return self.fail("Package is not installed: {s}", .{input.?});
        return if (messages.items.len == 0) "No installed capability packages." else try std.mem.join(a, "\n", messages.items);
    }
    fn localSource(self: *Manager, input: []const u8, project: ?[]const u8) ![]const u8 {
        const ctx = self.ctx;
        const a = ctx.allocator;
        const absolute = try store.canonical(ctx, try std.fs.path.resolve(a, &.{ ctx.paths.workspace, input }));
        if (project) |p| {
            const rel = try std.fs.path.relativeAlloc(a, ctx.paths.workspace, ctx.env, p, absolute);
            if (!core.eq(rel, "..") and !std.mem.startsWith(u8, rel, "../") and !std.fs.path.isAbsolute(rel))
                return if (rel.len == 0) "." else try std.fmt.allocPrint(a, "./{s}", .{rel});
        }
        return absolute;
    }
    fn receipt(self: *Manager, directory: []const u8) !Receipt {
        const ctx = self.ctx;
        const value = try store.readObject(ctx, try store.join(ctx, &.{ directory, "receipt.json" }));
        const source = core.field(value, "source");
        const resources = core.field(value, "resources");
        if (source != .string or resources != .array) return self.fail("Invalid package receipt in {s}", .{directory});
        var paths: Strings = .empty;
        for (resources.array.items) |path| {
            if (path != .string or !validResource(path.string)) return self.fail("Invalid package receipt in {s}", .{directory});
            try paths.append(ctx.allocator, path.string);
        }
        return .{ .source = source.string, .resources = paths.items, .hashes = core.field(value, "hashes") };
    }
    fn list(self: *Manager, home: []const u8) ![]Receipt {
        const ctx = self.ctx;
        const root = try store.join(ctx, &.{ home, "packages" });
        if (try store.stat(ctx, root, true) == null) return &.{};
        var result: std.ArrayList(Receipt) = .empty;
        for (try store.names(ctx, root)) |name| {
            if (!packageId(name)) continue;
            const path = try store.join(ctx, &.{ root, name });
            const info = (try store.stat(ctx, path, false)) orelse continue;
            if (info.kind == .directory) try result.append(ctx.allocator, try self.receipt(path));
        }
        std.mem.sort(Receipt, result.items, {}, struct {
            fn less(_: void, left: Receipt, right: Receipt) bool {
                return std.mem.lessThan(u8, left.source, right.source);
            }
        }.less);
        return result.items;
    }
    fn change(self: *Manager, home: []const u8, source: []const u8, action: Action, project: ?[]const u8) anyerror![]const u8 {
        const ctx = self.ctx;
        const a = ctx.allocator;
        const installed = try snap.packageDir(ctx, home, source);
        const previous: ?Receipt = if (try store.stat(ctx, installed, true) != null) try self.receipt(installed) else null;
        if (previous != null and action == .install) return self.fail("Already installed: {s}. Use 'pylon-agent package update{s}'.", .{ source, if (project != null) " --local" else "" });
        if (previous == null and action != .install) return self.fail("Package is not installed: {s}", .{source});
        const remote = try sources.parse(ctx, source);
        if (action == .update and remote != null and remote.?.ref != null)
            return std.fmt.allocPrint(a, "Skipped pinned package {s}", .{source});
        const checkout = if (action != .remove and remote != null) try sources.fetch(ctx, remote.?, std.fs.path.dirname(installed).?) else null;
        defer if (checkout) |c| c.deinit(ctx);
        const root = if (checkout) |c| c.dir else if (project) |p| try std.fs.path.resolve(a, &.{ p, source }) else source;
        const resources: []const Resource = if (action == .remove) &.{} else try discovery.collect(ctx, root);
        var next: Strings = .empty;
        for (resources) |resource| try next.append(a, resource.path);
        const old: []const []const u8 = if (previous) |p| p.resources else &.{};
        var paths: Strings = .empty;
        try paths.appendSlice(a, next.items);
        for (old) |path| if (!contains(paths.items, path)) {
            try paths.append(a, path);
        };
        var added: Strings = .empty;
        var removed: Strings = .empty;
        var kept: Strings = .empty;
        var detached: Strings = .empty;
        for (paths.items) |path| {
            const link = try store.join(ctx, &.{ home, path });
            const target = try store.join(ctx, &.{ installed, path });
            const state = try snap.linkState(ctx, link, target);
            const expected = if (previous) |p| core.field(p.hashes, path) else .null;
            if (project != null and state == .owned and truthy(expected) and try store.stat(ctx, target, false) != null) {
                if (expected != .string or !core.eq(try snap.contentHash(ctx, target), expected.string)) {
                    if (contains(next.items, path)) return self.fail("Locally edited capability at {s}. Uninstall this package with --local to retain the edited copy as a project file.", .{link});
                    try detached.append(a, path);
                    continue;
                }
            }
            if (contains(next.items, path)) {
                if (state == .other or (state == .owned and !contains(old, path))) return self.fail("Capability already exists: {s}", .{link});
                if (state == .absent) try added.append(a, path);
            } else if (state == .owned) {
                try removed.append(a, path);
            } else if (state == .other) try kept.append(a, link);
        }
        const parent = std.fs.path.dirname(installed).?;
        try cwd.createDirPath(ctx.io, parent);
        const temp = try store.join(ctx, &.{ parent, try std.fmt.allocPrint(a, ".change-{s}", .{try core.uuid(ctx)}) });
        try cwd.createDir(ctx.io, temp, .fromMode(0o700));
        var cleanup = true;
        defer if (cleanup) {
            cwd.deleteTree(ctx.io, temp) catch |err| {
                ctx.err(std.fmt.allocPrint(a, "Could not clean package transaction {s}: {s}\n", .{ temp, @errorName(err) }) catch "Could not clean package transaction\n") catch {};
            };
        };
        const stage = try store.join(ctx, &.{ temp, "new" });
        const backup = try store.join(ctx, &.{ temp, "old" });
        var undo: std.ArrayList(snap.Undo) = .empty;
        // Allocate before mutations: recording an inverse must not fail midway through a change.
        try undo.ensureTotalCapacity(a, 2 + added.items.len + removed.items.len + 2 * detached.items.len);
        self.reconcile(source, action, project, installed, previous != null, resources, next.items, stage, backup, home, added.items, removed.items, detached.items, &kept, &undo) catch |err| {
            const message = self.message orelse @errorName(err);
            snap.rollback(ctx, undo.items) catch |rollback_error| {
                cleanup = false;
                return self.fail("Package change failed ({s}); could not restore previous state ({s}). Files retained at {s}.", .{ message, @errorName(rollback_error), temp });
            };
            return err;
        };
        const verb = switch (action) {
            .install => "Installed",
            .update => "Updated",
            .remove => "Removed",
        };
        var lines: Strings = .empty;
        try lines.append(a, try std.fmt.allocPrint(a, "{s} {s}", .{ verb, source }));
        for (kept.items) |link| try lines.append(a, try std.fmt.allocPrint(a, "Kept locally replaced entry {s}", .{link}));
        return std.mem.join(a, "\n", lines.items);
    }
    fn reconcile(self: *Manager, source: []const u8, action: Action, project: ?[]const u8, installed: []const u8, previous: bool, resources: []const Resource, next: []const []const u8, stage: []const u8, backup: []const u8, home: []const u8, added: []const []const u8, removed: []const []const u8, detached: []const []const u8, kept: *Strings, undo: *std.ArrayList(snap.Undo)) !void {
        const ctx = self.ctx;
        const a = ctx.allocator;
        if (action != .remove) {
            var hashes = store.object();
            for (resources) |resource| {
                const destination = try store.join(ctx, &.{ stage, resource.path });
                try cwd.createDirPath(ctx.io, std.fs.path.dirname(destination).?);
                if (std.mem.startsWith(u8, resource.path, "skills/") and (try store.stat(ctx, resource.source, true)).?.kind == .file) {
                    try cwd.createDirPath(ctx.io, destination);
                    try snap.copy(ctx, resource.source, try store.join(ctx, &.{ destination, "SKILL.md" }), project);
                } else try snap.copy(ctx, resource.source, destination, project);
                if (project != null) try store.put(ctx, &hashes, resource.path, store.string(try snap.contentHash(ctx, destination)));
            }
            const receipt_path = try store.join(ctx, &.{ stage, "receipt.json" });
            if (project != null) try store.writeObject(ctx, receipt_path, .{ .source = source, .resources = next, .hashes = hashes }) else try store.writeObject(ctx, receipt_path, .{ .source = source, .resources = next });
        }
        if (previous) {
            try cwd.rename(installed, cwd, backup, ctx.io);
            undo.appendAssumeCapacity(.{ .rename = .{ .from = backup, .to = installed } });
        }
        if (action != .remove) {
            try cwd.rename(stage, cwd, installed, ctx.io);
            undo.appendAssumeCapacity(.{ .rename = .{ .from = installed, .to = stage } });
        }
        for (added) |path| {
            const link = try store.join(ctx, &.{ home, path });
            try cwd.createDirPath(ctx.io, std.fs.path.dirname(link).?);
            const target = try store.join(ctx, &.{ installed, path });
            const link_target = if (project != null) try std.fs.path.relativeAlloc(a, ctx.paths.workspace, ctx.env, std.fs.path.dirname(link).?, target) else target;
            try cwd.symLink(ctx.io, link_target, link, .{});
            undo.appendAssumeCapacity(.{ .unlink = link });
        }
        for ([_][]const []const u8{ removed, detached }, 0..) |group, i| {
            for (group) |path| {
                const link = try store.join(ctx, &.{ home, path });
                const original = try store.readLink(ctx, link);
                try cwd.deleteFile(ctx.io, link);
                undo.appendAssumeCapacity(.{ .symlink = .{ .target = original, .link = link } });
                if (i == 1) {
                    const saved = try store.join(ctx, &.{ backup, path });
                    try cwd.rename(saved, cwd, link, ctx.io);
                    undo.appendAssumeCapacity(.{ .rename = .{ .from = link, .to = saved } });
                    try kept.append(a, link);
                }
            }
        }
    }
};
fn contains(paths: []const []const u8, target: []const u8) bool {
    for (paths) |path| if (core.eq(path, target)) return true;
    return false;
}
fn truthy(value: Value) bool {
    return switch (value) {
        .null => false,
        .bool => value.bool,
        .string => value.string.len > 0,
        .integer => value.integer != 0,
        .float => value.float != 0,
        else => true,
    };
}
fn packageId(name: []const u8) bool {
    if (name.len != 64) return false;
    for (name) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}
test "package resource and source validation" {
    for ([_][]const u8{ "skills/review", "prompts/next.md", "skills/__proto__" }) |path| try std.testing.expect(validResource(path));
    for ([_][]const u8{ "skills/..", "skills/.", "skills/a/b", "prompts/a.txt", "skills/", "../a", "prompts" }) |path| try std.testing.expect(!validResource(path));
    for ([_][]const u8{ "npm:test", "GIT@github.com:a/b", "https://test", "Git:thing" }) |path| try std.testing.expect(remotePath(path));
    for ([_][]const u8{ "./kit", "/tmp/a", "kit:thing", "./git:thing" }) |path| try std.testing.expect(!remotePath(path));
}
test {
    std.testing.refAllDecls(snap);
}
