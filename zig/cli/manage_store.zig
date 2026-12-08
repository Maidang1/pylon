//! Shared on-disk management primitives. All paths are explicit (never chdir).
const std = @import("std");
const core = @import("../client.zig");
const Ctx = core.Context;
const cwd = std.Io.Dir.cwd();
pub const Value = std.json.Value;

pub fn join(ctx: *Ctx, parts: []const []const u8) ![]const u8 {
    return std.fs.path.join(ctx.allocator, parts);
}
pub fn fail(ctx: *Ctx, comptime fmt: []const u8, args: anytype) anyerror {
    return ctx.fail(std.fmt.allocPrint(ctx.allocator, fmt, args) catch return error.OutOfMemory);
}
pub fn object() Value {
    return .{ .object = .empty };
}
pub fn string(s: []const u8) Value {
    return .{ .string = s };
}
pub fn put(ctx: *Ctx, value: *Value, key: []const u8, v: Value) !void {
    try value.object.put(ctx.allocator, key, v);
}
pub fn json(ctx: *Ctx, value: anytype, pretty: bool) ![]const u8 {
    return std.json.Stringify.valueAlloc(ctx.allocator, value, .{ .whitespace = if (pretty) .indent_2 else .minified });
}
pub fn readObject(ctx: *Ctx, path: []const u8) !Value {
    const raw = cwd.readFileAlloc(ctx.io, path, ctx.allocator, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return object(),
        else => return err,
    };
    const parsed = std.json.parseFromSlice(Value, ctx.allocator, raw, .{ .allocate = .alloc_always }) catch
        return fail(ctx, "Invalid JSON in {s}", .{path});
    if (parsed.value != .object) return fail(ctx, "Expected a JSON object in {s}", .{path});
    return parsed.value;
}
pub fn writeObject(ctx: *Ctx, path: []const u8, value: anytype) !void {
    const temp = try std.fmt.allocPrint(ctx.allocator, "{s}.{s}.tmp", .{ path, try core.uuid(ctx) });
    defer cwd.deleteFile(ctx.io, temp) catch {};
    const data = try std.fmt.allocPrint(ctx.allocator, "{s}\n", .{try json(ctx, value, true)});
    const file = try cwd.createFile(ctx.io, temp, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    {
        defer file.close(ctx.io);
        try file.writeStreamingAll(ctx.io, data);
    }
    try cwd.rename(temp, cwd, path, ctx.io);
}
pub const Lock = struct {
    ctx: *Ctx,
    path: []const u8,
    pub fn deinit(self: Lock) void {
        cwd.deleteTree(self.ctx.io, self.path) catch |err| {
            self.ctx.err(std.fmt.allocPrint(self.ctx.allocator, "Could not remove management lock {s}: {s}\n", .{ self.path, @errorName(err) }) catch return) catch {};
        };
    }
};
pub fn lock(ctx: *Ctx, home: []const u8) !Lock {
    _ = try cwd.createDirPathStatus(ctx.io, home, .fromMode(0o700));
    const path = try join(ctx, &.{ home, ".manage-lock" });
    cwd.createDir(ctx.io, path, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => return fail(ctx, "Management lock exists at {s}. Retry after the other command finishes, or remove the empty lock directory if it was interrupted.", .{path}),
        else => return err,
    };
    return .{ .ctx = ctx, .path = path };
}

pub fn stat(ctx: *Ctx, path: []const u8, follow: bool) !?std.Io.File.Stat {
    return cwd.statFile(ctx.io, path, .{ .follow_symlinks = follow }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}
/// Missing sources retain their canonical identity for offline uninstall.
pub fn canonical(ctx: *Ctx, path: []const u8) anyerror![]const u8 {
    return cwd.realPathFileAlloc(ctx.io, path, ctx.allocator) catch |err| switch (err) {
        error.FileNotFound => try join(ctx, &.{ try canonical(ctx, std.fs.path.dirname(path) orelse "/"), std.fs.path.basename(path) }),
        else => return err,
    };
}
pub fn names(ctx: *Ctx, path: []const u8) ![]const []const u8 {
    var dir = try cwd.openDir(ctx.io, path, .{ .iterate = true });
    defer dir.close(ctx.io);
    var iter = dir.iterate();
    var result: std.ArrayList([]const u8) = .empty;
    while (try iter.next(ctx.io)) |entry| try result.append(ctx.allocator, try ctx.allocator.dupe(u8, entry.name));
    std.mem.sort([]const u8, result.items, {}, utf16Less);
    return result.items;
}
/// JavaScript Array.sort() orders UTF-16 code units, not UTF-8 bytes. In
/// particular, supplementary characters sort before BMP U+E000..U+FFFF.
/// Receipt hashes must keep this ordering across the native migration.
pub fn utf16Less(_: void, a: []const u8, b: []const u8) bool {
    const av = std.unicode.Utf8View.init(a) catch return std.mem.lessThan(u8, a, b);
    const bv = std.unicode.Utf8View.init(b) catch return std.mem.lessThan(u8, a, b);
    var ai = av.iterator();
    var bi = bv.iterator();
    while (ai.nextCodepoint()) |ac| {
        const bc = bi.nextCodepoint() orelse return false;
        const ak: u32 = if (ac >= 0xe000 and ac <= 0xffff) @as(u32, ac) + 0x100000 else ac;
        const bk: u32 = if (bc >= 0xe000 and bc <= 0xffff) @as(u32, bc) + 0x100000 else bc;
        if (ak != bk) return ak < bk;
    }
    return bi.nextCodepoint() != null;
}
pub fn readLink(ctx: *Ctx, path: []const u8) ![]const u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const n = try cwd.readLink(ctx.io, path, &buffer);
    return ctx.allocator.dupe(u8, buffer[0..n]);
}
