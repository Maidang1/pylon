//! Local capability package installation, with reversible snapshot/link reconciliation.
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
    \\  pylon-agent package install <local-path> [--local]
    \\  pylon-agent package list [--local]
    \\  pylon-agent package update [local-path] [--local]
    \\  pylon-agent package remove <local-path> [--local]
    \\
    \\Use --local to manage packages in the current workspace's .pylon directory.
    \\Without --local these commands manage user packages under PYLON_HOME.
    \\Install a directory containing skills/<name>/SKILL.md or prompts/<name>.md.
    \\A single skill directory or Markdown prompt file also works. Update copies fresh content
    \\from the original local path. List shows the paths to use for update and remove.
;
const Resource = struct { path: []const u8, source: []const u8 };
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
        for (argv) |arg| {
            if (core.eq(arg, "--local")) {
                if (local) return self.fail("{s}", .{help});
                local = true;
            } else try args.append(a, arg);
        }
        if (args.items.len == 0) return self.fail("{s}", .{help});
        const action = args.items[0];
        const project: ?[]const u8 = if (local) try store.canonical(ctx, ctx.paths.workspace) else null;
        const user_home = try store.canonical(ctx, try std.fs.path.resolve(a, &.{ ctx.paths.workspace, ctx.paths.home }));
        const home = if (project) |p| try store.join(ctx, &.{ p, ".pylon" }) else user_home;
        if (project != null) {
            if (core.eq(home, user_home)) return self.fail("The project .pylon directory is also PYLON_HOME. Use a separate workspace.", .{});
            for ([_][]const u8{ "", "packages", "skills", "prompts" }) |part| {
                const dir = if (part.len == 0) home else try store.join(ctx, &.{ home, part });
                // realpath cannot distinguish a missing directory from a dangling link.
                // Inspect the entry itself before any lock or package mutation.
                if (try store.stat(ctx, dir, false)) |info| {
                    if (info.kind == .sym_link) return self.fail("Project package directory must not be a symlink: {s}", .{dir});
                }
            }
        }
        if (core.eq(action, "list") and args.items.len == 1) {
            var lines: Strings = .empty;
            for (try self.list(home)) |item| {
                try lines.append(a, item.source);
                for (item.resources) |path| try lines.append(a, try std.fmt.allocPrint(a, "  {s}", .{path}));
            }
            return if (lines.items.len == 0) "No installed capability packages." else try std.mem.join(a, "\n", lines.items);
        }
        if (core.eq(action, "update") and args.items.len == 1) {
            const lock = try store.lock(ctx, home);
            defer lock.deinit();
            var messages: Strings = .empty;
            var errors: Strings = .empty;
            for (try self.list(home)) |item| {
                ctx.last_error = null;
                const outcome = blk: {
                    const was_muted = ctx.mute_errors;
                    ctx.mute_errors = true;
                    defer ctx.mute_errors = was_muted;
                    break :blk self.change(home, item.source, .update, project);
                };
                const result = outcome catch |err| {
                    const store_message = if (err == error.CommandFailed) ctx.last_error else null;
                    const message = self.message orelse store_message orelse @errorName(err);
                    try errors.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ item.source, message }));
                    self.message = null;
                    continue;
                };
                try messages.append(a, result);
            }
            if (errors.items.len > 0) {
                try messages.appendSlice(a, errors.items);
                return self.fail("{s}", .{try std.mem.join(a, "\n", messages.items)});
            }
            return if (messages.items.len == 0) "No installed capability packages." else try std.mem.join(a, "\n", messages.items);
        }
        if (args.items.len != 2 or args.items[1].len == 0 or args.items[1][0] == '-') return self.fail("{s}", .{help});
        const operation = std.meta.stringToEnum(Action, action) orelse return self.fail("{s}", .{help});
        const input = args.items[1];
        if (remotePath(input)) return self.fail("Provide a local filesystem path for this package.", .{});
        const absolute = try store.canonical(ctx, try std.fs.path.resolve(a, &.{ ctx.paths.workspace, input }));
        var source = absolute;
        if (project) |p| {
            const rel = try std.fs.path.relativeAlloc(a, ctx.paths.workspace, ctx.env, p, absolute);
            if (!core.eq(rel, "..") and !std.mem.startsWith(u8, rel, "../") and !std.fs.path.isAbsolute(rel)) {
                source = if (rel.len == 0) "." else try std.fmt.allocPrint(a, "./{s}", .{rel});
            }
        }
        const lock = try store.lock(ctx, home);
        defer lock.deinit();
        return self.change(home, source, operation, project);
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
    fn add(self: *Manager, resources: *std.ArrayList(Resource), kind: []const u8, source: []const u8) !void {
        const path = try store.join(self.ctx, &.{ kind, std.fs.path.basename(source) });
        if (!validResource(path)) return self.fail("Unsupported capability filename: {s}", .{source});
        try resources.append(self.ctx.allocator, .{ .path = path, .source = source });
    }
    fn isFile(self: *Manager, path: []const u8) !bool {
        const info = (try store.stat(self.ctx, path, true)) orelse return false;
        return info.kind == .file;
    }
    fn collect(self: *Manager, source: []const u8) ![]Resource {
        const ctx = self.ctx;
        const info = (try store.stat(ctx, source, true)) orelse return self.fail("Local package source was not found: {s}", .{source});
        var resources: std.ArrayList(Resource) = .empty;
        if (info.kind == .file and std.mem.endsWith(u8, source, ".md")) {
            if (core.eq(std.fs.path.basename(source), "SKILL.md")) try self.add(&resources, "skills", std.fs.path.dirname(source).?) else try self.add(&resources, "prompts", source);
        } else if (info.kind == .directory) {
            if (try self.isFile(try store.join(ctx, &.{ source, "SKILL.md" }))) {
                try self.add(&resources, "skills", source);
            } else {
                for ([_][]const u8{ "skills", "prompts" }) |kind| {
                    const root = try store.join(ctx, &.{ source, kind });
                    if (try store.stat(ctx, root, true) == null) continue;
                    for (try store.names(ctx, root)) |name| {
                        const path = try store.join(ctx, &.{ root, name });
                        const file = cwd.statFile(ctx.io, path, .{}) catch |err|
                            return store.fail(ctx, "Could not inspect package entry {s}: {s}", .{ path, @errorName(err) });
                        if (core.eq(kind, "prompts") and file.kind == .file and std.mem.endsWith(u8, name, ".md")) try self.add(&resources, kind, path);
                        if (core.eq(kind, "skills") and file.kind == .directory and try self.isFile(try store.join(ctx, &.{ path, "SKILL.md" }))) try self.add(&resources, kind, path);
                    }
                }
            }
        }
        if (resources.items.len == 0) return self.fail("No supported skills or Markdown prompts in {s}", .{source});
        return resources.items;
    }

    fn change(self: *Manager, home: []const u8, source: []const u8, action: Action, project: ?[]const u8) anyerror![]const u8 {
        const ctx = self.ctx;
        const a = ctx.allocator;
        const installed = try snap.packageDir(ctx, home, source);
        const previous: ?Receipt = if (try store.stat(ctx, installed, true) != null) try self.receipt(installed) else null;
        if (previous != null and action == .install) return self.fail("Already installed: {s}. Use 'pylon-agent package update{s}'.", .{ source, if (project != null) " --local" else "" });
        if (previous == null and action != .install) return self.fail("Package is not installed: {s}", .{source});
        const resources: []const Resource = if (action == .remove) &.{} else try self.collect(if (project) |p| try std.fs.path.resolve(a, &.{ p, source }) else source);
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
                try snap.copy(ctx, resource.source, destination, project);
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
fn validResource(path: []const u8) bool {
    var iter = std.mem.splitScalar(u8, path, '/');
    const kind = iter.next() orelse return false;
    const name = iter.next() orelse return false;
    if (name.len == 0 or core.eq(name, ".") or core.eq(name, "..") or iter.next() != null) return false;
    return core.eq(kind, "skills") or (core.eq(kind, "prompts") and std.mem.endsWith(u8, name, ".md"));
}
fn packageId(name: []const u8) bool {
    if (name.len != 64) return false;
    for (name) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}
fn remotePath(path: []const u8) bool {
    for ([_][]const u8{ "npm:", "git:", "git@" }) |prefix| if (std.ascii.startsWithIgnoreCase(path, prefix)) return true;
    const colon = std.mem.indexOf(u8, path, "://") orelse return false;
    if (colon == 0) return false;
    for (path[0..colon]) |c| if (!std.ascii.isAlphabetic(c)) return false;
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
