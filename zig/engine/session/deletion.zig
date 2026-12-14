//! Read-only preflight for an unloaded root. Every child has its own
//! artifact partition, alongside its parent's rather than inside it.
const std = @import("std");
const frames = @import("../../core/protocol/frames.zig");
const journal = @import("journal.zig");
const Store = @import("store.zig").SessionStore;
const S = []const u8;
const eq = std.mem.eql;
const cwd = std.Io.Dir.cwd;

pub const Node = struct { id: S, artifacts: S, depth: i64 };

pub fn rootId(store: *Store, path: S) !S {
    if (!std.fs.path.isAbsolute(path) or !std.mem.endsWith(u8, path, ".jsonl")) return error.InvalidSessionPath;
    const id = std.fs.path.stem(path);
    if (!frames.isValidSessionId(id)) return error.InvalidSessionPath;
    const expected = try store.rootFile(id);
    defer store.allocator.free(expected);
    if (!eq(u8, path, expected)) return error.InvalidSessionPath;
    return id;
}

fn directory(io: std.Io, path: S) !bool {
    const stat = cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    if (stat.kind != .directory) return error.UnsafeSessionTree;
    return true;
}

fn checkJournal(a: std.mem.Allocator, io: std.Io, path: S, workspace: S, id: S, parent: ?Node) !void {
    const stat = try cwd().statFile(io, path, .{ .follow_symlinks = false });
    if (stat.kind != .file) return error.InvalidSessionJournal;
    const header = journal.readHeader(a, io, path) catch return error.InvalidSessionJournal;
    if (!eq(u8, header.id, id) or header.created_at_ms <= 0 or !std.fs.path.isAbsolute(header.workspace) or
        !journal.sameWorkspace(a, io, header.workspace, workspace)) return error.InvalidSessionJournal;
    if (parent) |owner| {
        if (!eq(u8, header.parent_id orelse "", owner.id) or header.rlm_depth != owner.depth + 1)
            return error.UnsafeSessionTree;
    } else if (header.parent_id != null or header.rlm_depth != 0) return error.InvalidSessionJournal;
}

/// All returned memory belongs to the manager's operation arena.
pub fn inspect(a: std.mem.Allocator, store: *Store, workspace: S, id: S, path: S) ![]const Node {
    const io = store.io;
    if (!try directory(io, store.sessions_path)) return error.InvalidSessionPath;
    try checkJournal(a, io, path, workspace, id, null);
    const base = try a.print("{s}/session-artifacts", .{store.home_dir});
    if (!try directory(io, base)) return &.{};
    var nodes: std.ArrayList(Node) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    try seen.put(a, id, {});
    try nodes.append(a, .{ .id = id, .artifacts = try a.print("{s}/{s}", .{ base, id }), .depth = 0 });
    var i: usize = 0;
    while (i < nodes.items.len) : (i += 1) {
        const owner = nodes.items[i];
        if (!try directory(io, owner.artifacts)) continue;
        const rlm = try a.print("{s}/rlm", .{owner.artifacts});
        if (!try directory(io, rlm)) continue;
        var dir = try cwd().openDir(io, rlm, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
            const child = try a.dupe(u8, std.fs.path.stem(entry.name));
            if (!frames.isValidSessionId(child) or (try seen.getOrPut(a, child)).found_existing)
                return error.UnsafeSessionTree;
            // The child must not claim another root's partition.
            const root = try store.rootFile(child);
            defer store.allocator.free(root);
            if (cwd().statFile(io, root, .{ .follow_symlinks = false })) |_| {
                return error.UnsafeSessionTree;
            } else |err| if (err != error.FileNotFound) return err;
            const file = try a.print("{s}/{s}", .{ rlm, entry.name });
            try checkJournal(a, io, file, workspace, child, owner);
            try nodes.append(a, .{ .id = child, .artifacts = try a.print("{s}/{s}", .{ base, child }), .depth = owner.depth + 1 });
        }
    }
    return nodes.items;
}
