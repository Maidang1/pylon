//! Lightweight file metadata snapshots used by short-lived discovery caches.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Entry = struct {
    path: []u8,
    exists: bool = false,
    inode: std.Io.File.INode = 0,
    size: u64 = 0,
    mtime_ns: i96 = 0,
};

pub const List = struct {
    allocator: Allocator,
    entries: std.ArrayList(Entry) = .empty,

    pub fn init(allocator: Allocator) List {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *List) void {
        for (self.entries.items) |entry| self.allocator.free(entry.path);
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn add(self: *List, path: []const u8) !void {
        if (path.len == 0) return;
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.path, path)) return;
        }
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        try self.entries.append(self.allocator, .{ .path = owned });
    }

    pub fn addJoin(self: *List, a: Allocator, parts: []const []const u8) !void {
        const path = try std.fs.path.join(a, parts);
        defer a.free(path);
        try self.add(path);
    }

    /// Records the current metadata of every watched path. Missing paths are
    /// recorded too, so creating one later invalidates the cache.
    pub fn snapshot(self: *List, io: std.Io) void {
        for (self.entries.items) |*entry| {
            const st = std.Io.Dir.cwd().statFile(io, entry.path, .{}) catch {
                entry.exists = false;
                entry.inode = 0;
                entry.size = 0;
                entry.mtime_ns = 0;
                continue;
            };
            entry.exists = true;
            entry.inode = st.inode;
            entry.size = st.size;
            entry.mtime_ns = st.mtime.nanoseconds;
        }
    }

    pub fn matches(self: *const List, io: std.Io) bool {
        for (self.entries.items) |*entry| {
            const st = std.Io.Dir.cwd().statFile(io, entry.path, .{}) catch |err| {
                if (err == error.FileNotFound) {
                    if (entry.exists) return false;
                    continue;
                }
                return false;
            };
            if (!entry.exists or st.inode != entry.inode or st.size != entry.size or st.mtime.nanoseconds != entry.mtime_ns) return false;
        }
        return true;
    }
};

test "watch list detects content, replacement, and creation changes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const file = try std.fs.path.join(a, &.{ dir, "f" });
    defer a.free(file);
    const created = try std.fs.path.join(a, &.{ dir, "later" });
    defer a.free(created);

    var list = List.init(a);
    defer list.deinit();
    try list.add(file);
    try list.add(file);
    try list.add(created);
    try std.testing.expectEqual(@as(usize, 2), list.entries.items.len);
    list.snapshot(io);
    try std.testing.expect(list.matches(io));

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = "a" });
    try std.testing.expect(!list.matches(io));
    list.snapshot(io);
    try std.testing.expect(list.matches(io));

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = created, .data = "" });
    try std.testing.expect(!list.matches(io));
    list.snapshot(io);
    try std.testing.expect(list.matches(io));

    try tmp.dir.deleteFile(io, "f");
    try std.testing.expect(!list.matches(io));
}
