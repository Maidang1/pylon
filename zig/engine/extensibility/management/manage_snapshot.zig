//! Snapshot identity and copy operations shared by package transactions.
const std = @import("std");
const core = @import("../../../core/protocol/management.zig");
const store = @import("manage_store.zig");
const Ctx = core.Context;
const cwd = std.Io.Dir.cwd();
const Sha256 = std.crypto.hash.sha2.Sha256;

pub fn digest(ctx: *Ctx, bytes: []const u8) ![]const u8 {
    var hash: [32]u8 = undefined;
    Sha256.hash(bytes, &hash, .{});
    return ctx.allocator.dupe(u8, &std.fmt.bytesToHex(hash, .lower));
}
pub fn packageDir(ctx: *Ctx, home: []const u8, source: []const u8) ![]const u8 {
    return store.join(ctx, &.{ home, "packages", try digest(ctx, source) });
}
pub const LinkState = enum { owned, absent, other };
pub fn linkState(ctx: *Ctx, link: []const u8, target: []const u8) !LinkState {
    const info = (try store.stat(ctx, link, false)) orelse return .absent;
    if (info.kind != .sym_link) return .other;
    const resolved = try std.fs.path.resolve(ctx.allocator, &.{ std.fs.path.dirname(link).?, try store.readLink(ctx, link) });
    return if (core.eq(resolved, target)) .owned else .other;
}

/// Matches the previous runtime's hash exactly, so installed local receipts survive migration.
pub fn contentHash(ctx: *Ctx, path: []const u8) ![]const u8 {
    var hash = Sha256.init(.{});
    try visit(ctx, &hash, path, path);
    var result: [32]u8 = undefined;
    hash.final(&result);
    return ctx.allocator.dupe(u8, &std.fmt.bytesToHex(result, .lower));
}
fn visit(ctx: *Ctx, hash: *Sha256, root: []const u8, file: []const u8) anyerror!void {
    const info = try cwd.statFile(ctx.io, file, .{ .follow_symlinks = false });
    const name = try std.fs.path.relativeAlloc(ctx.allocator, ctx.paths.workspace, ctx.env, root, file);
    switch (info.kind) {
        .directory => {
            hash.update(try store.json(ctx, .{ "directory", name }, false));
            for (try store.names(ctx, file)) |child| try visit(ctx, hash, root, try store.join(ctx, &.{ file, child }));
        },
        .sym_link => hash.update(try store.json(ctx, .{ "link", name, try store.readLink(ctx, file) }, false)),
        .file => {
            hash.update(try store.json(ctx, .{ "file", name, (info.permissions.toMode() & 0o111) != 0, info.size }, false));
            const bytes = try cwd.readFileAlloc(ctx.io, file, ctx.allocator, .unlimited);
            defer ctx.allocator.free(bytes);
            hash.update(bytes);
        },
        else => return store.fail(ctx, "Unsupported file in package: {s}", .{file}),
    }
}
/// Dereference source links just as cpSync(..., {recursive:true,dereference:true}) did.
/// The self-install exclusion is applied only at the workspace root.
pub fn copy(ctx: *Ctx, source: []const u8, destination: []const u8, project: ?[]const u8) anyerror!void {
    const info = cwd.statFile(ctx.io, source, .{}) catch |err|
        return store.fail(ctx, "Could not inspect package source {s}: {s}", .{ source, @errorName(err) });
    if (info.kind == .directory) {
        cwd.createDirPath(ctx.io, destination) catch |err|
            return store.fail(ctx, "Could not create package snapshot directory {s}: {s}", .{ destination, @errorName(err) });
        const names = store.names(ctx, source) catch |err|
            return store.fail(ctx, "Could not list package source {s}: {s}", .{ source, @errorName(err) });
        for (names) |name| {
            if (project) |root| {
                if (core.eq(root, source) and (core.eq(name, ".pylon") or core.eq(name, ".git"))) continue;
            }
            try copy(ctx, try store.join(ctx, &.{ source, name }), try store.join(ctx, &.{ destination, name }), project);
        }
    } else if (info.kind == .file) {
        cwd.copyFile(source, cwd, destination, ctx.io, .{}) catch |err|
            return store.fail(ctx, "Could not copy package source {s} to {s}: {s}", .{ source, destination, @errorName(err) });
    } else return store.fail(ctx, "Unsupported file in package: {s}", .{source});
}

/// Each mutation records its inverse immediately. Keep snapshots on rollback failure.
pub const Undo = union(enum) {
    rename: struct { from: []const u8, to: []const u8 },
    unlink: []const u8,
    symlink: struct { target: []const u8, link: []const u8 },
    pub fn apply(self: Undo, ctx: *Ctx) !void {
        switch (self) {
            .rename => |r| try cwd.rename(r.from, cwd, r.to, ctx.io),
            .unlink => |path| try cwd.deleteFile(ctx.io, path),
            .symlink => |s| try cwd.symLink(ctx.io, s.target, s.link, .{}),
        }
    }
};
pub fn rollback(ctx: *Ctx, undo: []const Undo) !void {
    var i = undo.len;
    while (i > 0) {
        i -= 1;
        try undo[i].apply(ctx);
    }
}

test "receipt hash encoding matches Node JSON.stringify" {
    const a = std.testing.allocator;
    const bytes = try std.json.Stringify.valueAlloc(a, .{ "file", "checklist.txt", false, @as(u64, 13) }, .{});
    defer a.free(bytes);
    try std.testing.expectEqualStrings("[\"file\",\"checklist.txt\",false,13]", bytes);
}
