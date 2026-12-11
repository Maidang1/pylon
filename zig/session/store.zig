const std = @import("std");
const frames = @import("../protocol/frames.zig");
const journal = @import("journal.zig");

const Allocator = std.mem.Allocator;

/// One root session in `sessions/index.json`.
pub const IndexEntry = struct {
    id: []u8,
    title: []u8,
    workspace: []u8,
    first_prompt: []u8,
    mode: frames.PermissionMode,
    turn_count: u64,
    created_at_ms: i64,
    updated_at_ms: i64,
    /// Byte length of the append-only journal when this row was captured.
    journal_size: ?u64 = null,

    pub fn deinit(self: *IndexEntry, a: Allocator) void {
        a.free(self.id);
        a.free(self.title);
        a.free(self.workspace);
        a.free(self.first_prompt);
        self.* = undefined;
    }

    pub fn dupe(self: *const IndexEntry, a: Allocator) !IndexEntry {
        const id = try a.dupe(u8, self.id);
        errdefer a.free(id);
        const title = try a.dupe(u8, self.title);
        errdefer a.free(title);
        const ws = try a.dupe(u8, self.workspace);
        errdefer a.free(ws);
        return .{
            .id = id,
            .title = title,
            .workspace = ws,
            .first_prompt = try a.dupe(u8, self.first_prompt),
            .mode = self.mode,
            .turn_count = self.turn_count,
            .created_at_ms = self.created_at_ms,
            .updated_at_ms = self.updated_at_ms,
            .journal_size = self.journal_size,
        };
    }
};

/// Filesystem layout under `<home>` (docs/persistence-design.md §11) and the
/// root-session index. Session files themselves are written by `Journal`.
pub const SessionStore = struct {
    allocator: Allocator,
    io: std.Io,
    home_dir: []u8,

    index_mutex: std.Io.Mutex = .init,
    index: std.ArrayList(IndexEntry) = .empty,

    pub fn init(allocator: Allocator, io: std.Io, home_dir: []const u8) !SessionStore {
        const dup_home = try allocator.dupe(u8, home_dir);
        errdefer allocator.free(dup_home);
        var store = SessionStore{ .allocator = allocator, .io = io, .home_dir = dup_home };
        try store.ensureBaseDirs();
        if (store.loadIndex()) |_| {
            store.reconcileIndex() catch |e| std.log.warn("index reconcile failed: {s}", .{@errorName(e)});
        } else |err| {
            std.log.info("rebuilding sessions/index.json ({s})", .{@errorName(err)});
            store.rebuildIndex() catch |e| std.log.warn("index rebuild failed: {s}", .{@errorName(e)});
        }
        return store;
    }

    pub fn deinit(self: *SessionStore) void {
        for (self.index.items) |*e| e.deinit(self.allocator);
        self.index.deinit(self.allocator);
        self.allocator.free(self.home_dir);
        self.* = undefined;
    }

    fn ensureBaseDirs(self: *SessionStore) !void {
        inline for (.{ "sessions", "session-artifacts" }) |sub| {
            const p = try std.fmt.allocPrint(self.allocator, "{s}/" ++ sub, .{self.home_dir});
            defer self.allocator.free(p);
            try std.Io.Dir.cwd().createDirPath(self.io, p);
            chmodPath(self.allocator, p, 0o700);
        }
    }

    // ---------------------------------------------------------------- paths

    /// `sessions/<id>.jsonl`.
    pub fn rootFile(self: *SessionStore, id: []const u8) ![]u8 {
        if (!frames.isValidSessionId(id)) return error.InvalidSessionId;
        return std.fmt.allocPrint(self.allocator, "{s}/sessions/{s}.jsonl", .{ self.home_dir, id });
    }

    /// `session-artifacts/<parent_id>/rlm/<id>.jsonl`.
    pub fn childFile(self: *SessionStore, parent_id: []const u8, id: []const u8) ![]u8 {
        if (!frames.isValidSessionId(parent_id) or !frames.isValidSessionId(id)) return error.InvalidSessionId;
        return std.fmt.allocPrint(self.allocator, "{s}/session-artifacts/{s}/rlm/{s}.jsonl", .{ self.home_dir, parent_id, id });
    }

    /// `session-artifacts/<id>`.
    pub fn artifactDir(self: *SessionStore, id: []const u8) ![]u8 {
        if (!frames.isValidSessionId(id)) return error.InvalidSessionId;
        return std.fmt.allocPrint(self.allocator, "{s}/session-artifacts/{s}", .{ self.home_dir, id });
    }

    pub fn exists(self: *SessionStore, id: []const u8) bool {
        const path = self.findSessionFile(id) catch return false;
        if (path) |p| self.allocator.free(p);
        return path != null;
    }

    /// Path of the session file for `id`: a root file, or a subagent file
    /// under some session's artifacts. Null when unknown.
    pub fn findSessionFile(self: *SessionStore, id: []const u8) !?[]u8 {
        const root = try self.rootFile(id);
        if (fileExists(self.io, root)) return root;
        self.allocator.free(root);

        const arts = try std.fmt.allocPrint(self.allocator, "{s}/session-artifacts", .{self.home_dir});
        defer self.allocator.free(arts);
        var dir = std.Io.Dir.cwd().openDir(self.io, arts, .{ .iterate = true }) catch return null;
        defer dir.close(self.io);
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .directory or !frames.isValidSessionId(entry.name)) continue;
            const candidate = try self.childFile(entry.name, id);
            if (fileExists(self.io, candidate)) return candidate;
            self.allocator.free(candidate);
        }
        return null;
    }

    pub fn atomicWrite(self: *SessionStore, path: []const u8, content: []const u8) !void {
        return atomicWriteFile(self.allocator, self.io, path, content, .fromMode(0o600));
    }

    // ---------------------------------------------------------------- index

    fn indexPath(self: *SessionStore) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}/sessions/index.json", .{self.home_dir});
    }

    fn loadIndex(self: *SessionStore) !void {
        const a = self.allocator;
        const path = try self.indexPath();
        defer a.free(path);
        const raw = try std.Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(64 * 1024 * 1024));
        defer a.free(raw);
        var parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidIndex;
        const list = parsed.value.object.get("sessions") orelse return error.InvalidIndex;
        if (list != .array) return error.InvalidIndex;
        for (list.array.items) |v| {
            if (v != .object) continue;
            const o = v.object;
            const id = frames.getStringField(o, "id") orelse continue;
            if (!frames.isValidSessionId(id)) continue;
            var e: IndexEntry = .{
                .id = try a.dupe(u8, id),
                .title = try a.dupe(u8, frames.getStringField(o, "title") orelse ""),
                .workspace = try a.dupe(u8, frames.getStringField(o, "workspace") orelse ""),
                .first_prompt = try a.dupe(u8, frames.getStringField(o, "first_prompt") orelse ""),
                .mode = frames.PermissionMode.fromString(frames.getStringField(o, "mode") orelse "") orelse .ask,
                .turn_count = @intCast(@max(frames.getIntField(o, "turn_count") orelse 0, 0)),
                .created_at_ms = frames.getIntField(o, "created_at_ms") orelse 0,
                .updated_at_ms = frames.getIntField(o, "updated_at_ms") orelse 0,
                .journal_size = if (frames.getIntField(o, "journal_size")) |size| std.math.cast(u64, size) else null,
            };
            self.index.append(a, e) catch |err| {
                e.deinit(a);
                return err;
            };
        }
    }

    /// Scans `sessions/*.jsonl` (the index is a derived view).
    fn rebuildIndex(self: *SessionStore) !void {
        const a = self.allocator;
        for (self.index.items) |*e| e.deinit(a);
        self.index.clearRetainingCapacity();
        const dir_path = try std.fmt.allocPrint(a, "{s}/sessions", .{self.home_dir});
        defer a.free(dir_path);
        var dir = try std.Io.Dir.cwd().openDir(self.io, dir_path, .{ .iterate = true });
        defer dir.close(self.io);
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
            const id = entry.name[0 .. entry.name.len - ".jsonl".len];
            if (!frames.isValidSessionId(id)) continue;
            const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir_path, entry.name });
            defer a.free(path);
            var e = scanEntry(a, self.io, path) catch |err| {
                std.log.warn("skipping {s}: {s}", .{ path, @errorName(err) });
                continue;
            };
            self.index.append(a, e) catch |err| {
                e.deinit(a);
                return err;
            };
        }
        try self.writeIndexLocked();
    }

    /// Reconciles `index.json` against `sessions/*.jsonl`: drops missing files
    /// and rescans new or advanced journals, including legacy rows without sizes.
    fn reconcileIndex(self: *SessionStore) !void {
        const a = self.allocator;
        var changed = false;

        var i: usize = 0;
        while (i < self.index.items.len) {
            const path = try self.rootFile(self.index.items[i].id);
            defer a.free(path);
            const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch |err| switch (err) {
                error.FileNotFound => {
                    var removed = self.index.swapRemove(i);
                    removed.deinit(a);
                    changed = true;
                    continue;
                },
                else => return err,
            };
            const old = &self.index.items[i];
            if (old.journal_size != stat.size) {
                const fresh = scanEntry(a, self.io, path) catch |err| {
                    std.log.warn("cannot refresh {s}: {s}", .{ path, @errorName(err) });
                    i += 1;
                    continue;
                };
                old.deinit(a);
                old.* = fresh;
                changed = true;
            }
            i += 1;
        }

        const dir_path = try std.fmt.allocPrint(a, "{s}/sessions", .{self.home_dir});
        defer a.free(dir_path);
        var dir = try std.Io.Dir.cwd().openDir(self.io, dir_path, .{ .iterate = true });
        defer dir.close(self.io);
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
            const id = entry.name[0 .. entry.name.len - ".jsonl".len];
            if (!frames.isValidSessionId(id)) continue;
            const present = for (self.index.items) |e| {
                if (std.mem.eql(u8, e.id, id)) break true;
            } else false;
            if (present) continue;
            const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir_path, entry.name });
            defer a.free(path);
            var e = scanEntry(a, self.io, path) catch |err| {
                std.log.warn("skipping {s}: {s}", .{ path, @errorName(err) });
                continue;
            };
            self.index.append(a, e) catch |err| {
                e.deinit(a);
                return err;
            };
            changed = true;
        }

        if (changed) try self.writeIndexLocked();
    }

    /// Replaces (or adds) one entry and writes the index file.
    pub fn upsertIndex(self: *SessionStore, entry: IndexEntry) void {
        self.index_mutex.lockUncancelable(self.io);
        defer self.index_mutex.unlock(self.io);
        var e = entry.dupe(self.allocator) catch return;
        var replaced = false;
        for (self.index.items) |*old| {
            if (!std.mem.eql(u8, old.id, e.id)) continue;
            old.deinit(self.allocator);
            old.* = e;
            replaced = true;
            break;
        }
        if (!replaced) self.index.append(self.allocator, e) catch {
            e.deinit(self.allocator);
            return;
        };
        self.writeIndexLocked() catch |err| std.log.warn("index write failed: {s}", .{@errorName(err)});
    }

    /// Owned copy of the index; free with `freeIndexList`.
    pub fn indexSnapshot(self: *SessionStore) !std.ArrayList(IndexEntry) {
        self.index_mutex.lockUncancelable(self.io);
        defer self.index_mutex.unlock(self.io);
        var out: std.ArrayList(IndexEntry) = .empty;
        errdefer freeIndexList(self.allocator, &out);
        for (self.index.items) |*e| {
            var d = try e.dupe(self.allocator);
            out.append(self.allocator, d) catch |err| {
                d.deinit(self.allocator);
                return err;
            };
        }
        return out;
    }

    fn writeIndexLocked(self: *SessionStore) !void {
        const a = self.allocator;
        var aw: std.Io.Writer.Allocating = .init(a);
        defer aw.deinit();
        try aw.writer.writeAll("{\"sessions\":[");
        for (self.index.items, 0..) |e, i| {
            if (i > 0) try aw.writer.writeByte(',');
            const obj = try indexEntryJson(a, &e, null);
            defer a.free(obj);
            try aw.writer.writeAll(obj);
        }
        try aw.writer.writeAll("]}");
        const path = try self.indexPath();
        defer a.free(path);
        try self.atomicWrite(path, aw.written());
    }
};

pub fn freeIndexList(a: Allocator, list: *std.ArrayList(IndexEntry)) void {
    for (list.items) |*e| e.deinit(a);
    list.deinit(a);
}

/// `{"id":…,"title":…,…}`; `attached` is added for `session.list` replies.
pub fn indexEntryJson(a: Allocator, e: *const IndexEntry, attached: ?bool) ![]u8 {
    var o = try frames.JsonObject.init(a);
    defer o.deinit();
    try o.str("id", e.id);
    try o.str("title", e.title);
    try o.str("workspace", e.workspace);
    try o.str("first_prompt", e.first_prompt);
    try o.str("mode", e.mode.toString());
    try o.int("turn_count", @intCast(e.turn_count));
    try o.int("created_at_ms", e.created_at_ms);
    try o.int("updated_at_ms", e.updated_at_ms);
    if (attached) |b| {
        try o.boolean("attached", b);
    } else if (e.journal_size) |size| {
        try o.int("journal_size", @intCast(size));
    }
    return o.finish();
}

/// Builds an index entry by reading a whole session file.
fn scanEntry(a: Allocator, io: std.Io, path: []const u8) !IndexEntry {
    var j = try journal.Journal.init(a, io, path);
    defer j.deinit();
    var loaded = try j.load();
    defer loaded.header.deinit(a);
    defer loaded.meta.deinit(a);
    const m = &loaded.meta;
    const size = (try std.Io.Dir.cwd().statFile(io, path, .{})).size;
    const id = try a.dupe(u8, loaded.header.id);
    errdefer a.free(id);
    const title = try a.dupe(u8, m.title orelse "");
    errdefer a.free(title);
    const ws = try a.dupe(u8, loaded.header.workspace);
    errdefer a.free(ws);
    return .{
        .id = id,
        .title = title,
        .workspace = ws,
        .first_prompt = try a.dupe(u8, m.first_prompt orelse ""),
        .mode = m.mode orelse .ask,
        .journal_size = size,
        .turn_count = j.turnCount(),
        .created_at_ms = loaded.header.created_at_ms,
        .updated_at_ms = @max(m.updated_at_ms, loaded.header.created_at_ms),
    };
}

pub fn fileExists(io: std.Io, path: []const u8) bool {
    var f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    f.close(io);
    return true;
}

pub fn chmodPath(allocator: Allocator, path: []const u8, mode: std.posix.mode_t) void {
    const z = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(z);
    _ = std.c.chmod(z, mode);
}

/// Writes `content` to a sibling temp file and renames it over `path`, so a
/// crash never leaves a half-written file behind.
pub fn atomicWriteFile(
    allocator: Allocator,
    io: std.Io,
    path: []const u8,
    content: []const u8,
    permissions: std.Io.File.Permissions,
) !void {
    return publishFile(allocator, io, path, content, permissions, true);
}

pub fn atomicCreateFile(allocator: Allocator, io: std.Io, path: []const u8, content: []const u8, permissions: std.Io.File.Permissions) !void {
    return publishFile(allocator, io, path, content, permissions, false);
}

fn publishFile(allocator: Allocator, io: std.Io, path: []const u8, content: []const u8, permissions: std.Io.File.Permissions, replace: bool) !void {
    const dir = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
    const tmp = try std.fmt.allocPrint(allocator, "{s}.tmp-{d}", .{ path, std.Io.Clock.real.now(io).toNanoseconds() });
    defer allocator.free(tmp);
    var file = try dir.createFile(io, tmp, .{ .exclusive = true, .permissions = permissions });
    errdefer dir.deleteFile(io, tmp) catch {};
    {
        defer file.close(io);
        try file.writeStreamingAll(io, content);
    }
    if (replace) {
        try dir.rename(tmp, dir, path, io);
    } else {
        try dir.renamePreserve(tmp, dir, path, io);
    }
}

test "SessionStore reconciles missing and unindexed session files on init" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp_buf: [128]u8 = undefined;
    const home = try std.fmt.bufPrint(&tmp_buf, "/tmp/pylon_store_{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer std.Io.Dir.cwd().deleteTree(io, home) catch {};

    const sess_dir = try std.fmt.allocPrint(a, "{s}/sessions", .{home});
    defer a.free(sess_dir);
    try std.Io.Dir.cwd().createDirPath(io, sess_dir);

    const orphan_path = try std.fmt.allocPrint(a, "{s}/sess-orphan.jsonl", .{sess_dir});
    defer a.free(orphan_path);
    try atomicWriteFile(a, io, orphan_path,
        \\{"type":"session","id":"sess-orphan","created_at_ms":1000,"workspace":"/ws","parent_id":null,"rlm_depth":0}
        \\{"type":"turn","id":1,"parent_id":null,"ts_ms":1005,"op":"prompt","label":"hi","files":null,"kernel":false}
        \\{"type":"session_info","id":2,"parent_id":1,"ts_ms":1006,"title":"Recovered Title","title_auto":true,"first_prompt":"hi"}
        \\
    , .fromMode(0o600));

    // Pre-populate index.json with a stale entry whose file was deleted, omitting sess-orphan.
    const idx_path = try std.fmt.allocPrint(a, "{s}/index.json", .{sess_dir});
    defer a.free(idx_path);
    try atomicWriteFile(a, io, idx_path,
        \\{"sessions":[{"id":"sess-ghost","title":"Gone","workspace":"/ws","first_prompt":"","mode":"ask","turn_count":0,"created_at_ms":1,"updated_at_ms":1}]}
    , .fromMode(0o600));

    var store = try SessionStore.init(a, io, home);
    defer store.deinit();

    var snap = try store.indexSnapshot();
    defer freeIndexList(a, &snap);
    try std.testing.expectEqual(@as(usize, 1), snap.items.len);
    try std.testing.expectEqualStrings("sess-orphan", snap.items[0].id);
    try std.testing.expectEqualStrings("Recovered Title", snap.items[0].title);
    try std.testing.expectEqual(@as(u64, 1), snap.items[0].turn_count);
}
