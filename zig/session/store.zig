const std = @import("std");
const frames = @import("../protocol/frames.zig");

const Allocator = std.mem.Allocator;

pub const SessionMeta = struct {
    id: []u8,
    title: []u8,
    workspace: []u8,
    parent_id: ?[]u8 = null,
    mode: frames.PermissionMode,
    event_count: u64,
    created_at_ms: i64,
    updated_at_ms: i64,

    pub fn deinit(self: *SessionMeta, allocator: Allocator) void {
        allocator.free(self.id);
        allocator.free(self.title);
        allocator.free(self.workspace);
        if (self.parent_id) |p| allocator.free(p);
        self.* = undefined;
    }
};

/// Which append-only log of a session a line belongs to.
pub const Log = enum {
    /// UI event frames, replayed to clients on attach.
    events,
    /// Responses API input items: the model-visible conversation.
    history,

    fn fileName(self: Log) []const u8 {
        return switch (self) {
            .events => "events.jsonl",
            .history => "history.jsonl",
        };
    }
};

/// Stateless filesystem layout under `<home>/sessions/<id>/`. Callers
/// serialize writes per session (see Session.file_mutex).
pub const SessionStore = struct {
    allocator: Allocator,
    io: std.Io,
    home_dir: []u8,

    pub fn init(allocator: Allocator, io: std.Io, home_dir: []const u8) !SessionStore {
        const dup_home = try allocator.dupe(u8, home_dir);
        errdefer allocator.free(dup_home);
        var store = SessionStore{ .allocator = allocator, .io = io, .home_dir = dup_home };
        try store.ensureBaseDirs();
        return store;
    }

    pub fn deinit(self: *SessionStore) void {
        self.allocator.free(self.home_dir);
        self.* = undefined;
    }

    fn ensureBaseDirs(self: *SessionStore) !void {
        const sessions_path = try std.fmt.allocPrint(self.allocator, "{s}/sessions", .{self.home_dir});
        defer self.allocator.free(sessions_path);
        try std.Io.Dir.cwd().createDirPath(self.io, sessions_path);
    }

    fn sessionPath(self: *SessionStore, session_id: []const u8, file: ?[]const u8) ![]u8 {
        if (!frames.isValidSessionId(session_id)) return error.InvalidSessionId;
        if (file) |f| return std.fmt.allocPrint(self.allocator, "{s}/sessions/{s}/{s}", .{ self.home_dir, session_id, f });
        return std.fmt.allocPrint(self.allocator, "{s}/sessions/{s}", .{ self.home_dir, session_id });
    }

    pub fn exists(self: *SessionStore, session_id: []const u8) bool {
        const path = self.sessionPath(session_id, "meta.json") catch return false;
        defer self.allocator.free(path);
        var f = std.Io.Dir.cwd().openFile(self.io, path, .{}) catch return false;
        f.close(self.io);
        return true;
    }

    pub fn createSession(self: *SessionStore, meta: *const SessionMeta) !void {
        const dir_path = try self.sessionPath(meta.id, null);
        defer self.allocator.free(dir_path);
        try std.Io.Dir.cwd().createDirPath(self.io, dir_path);
        inline for (.{ Log.events, Log.history }) |log| {
            const p = try self.sessionPath(meta.id, log.fileName());
            defer self.allocator.free(p);
            var f = try std.Io.Dir.cwd().createFile(self.io, p, .{ .truncate = false });
            f.close(self.io);
        }
        try self.writeMeta(meta);
    }

    pub fn writeMeta(self: *SessionStore, meta: *const SessionMeta) !void {
        var o = try frames.JsonObject.init(self.allocator);
        defer o.deinit();
        try o.str("id", meta.id);
        try o.str("title", meta.title);
        try o.str("workspace", meta.workspace);
        try o.optStr("parent_id", meta.parent_id);
        try o.str("mode", meta.mode.toString());
        try o.int("event_count", @intCast(meta.event_count));
        try o.int("created_at_ms", meta.created_at_ms);
        try o.int("updated_at_ms", meta.updated_at_ms);
        const json = try o.finish();
        defer self.allocator.free(json);
        const path = try self.sessionPath(meta.id, "meta.json");
        defer self.allocator.free(path);
        try self.atomicWrite(path, json);
    }

    pub fn readMeta(self: *SessionStore, session_id: []const u8) !SessionMeta {
        const path = try self.sessionPath(session_id, "meta.json");
        defer self.allocator.free(path);
        const raw = try std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(256 * 1024));
        defer self.allocator.free(raw);
        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, raw, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidMeta;
        const obj = parsed.value.object;

        const id = try self.allocator.dupe(u8, session_id);
        errdefer self.allocator.free(id);
        const title = try self.allocator.dupe(u8, frames.getStringField(obj, "title") orelse "Untitled");
        errdefer self.allocator.free(title);
        const ws = try self.allocator.dupe(u8, frames.getStringField(obj, "workspace") orelse ".");
        errdefer self.allocator.free(ws);
        const parent: ?[]u8 = if (frames.getStringField(obj, "parent_id")) |p| try self.allocator.dupe(u8, p) else null;
        const created = frames.getIntField(obj, "created_at_ms") orelse 0;
        return .{
            .id = id,
            .title = title,
            .workspace = ws,
            .parent_id = parent,
            .mode = frames.PermissionMode.fromString(frames.getStringField(obj, "mode") orelse "ask") orelse .ask,
            .event_count = @intCast(@max(frames.getIntField(obj, "event_count") orelse 0, 0)),
            .created_at_ms = created,
            .updated_at_ms = frames.getIntField(obj, "updated_at_ms") orelse created,
        };
    }

    pub fn append(self: *SessionStore, session_id: []const u8, log: Log, line: []const u8) !void {
        const path = try self.sessionPath(session_id, log.fileName());
        defer self.allocator.free(path);
        var file = try std.Io.Dir.cwd().createFile(self.io, path, .{ .truncate = false });
        defer file.close(self.io);
        const end_pos = try file.length(self.io);
        var write_buf: [4096]u8 = undefined;
        var fw = file.writer(self.io, &write_buf);
        try fw.seekTo(end_pos);
        try fw.interface.writeAll(line);
        if (line.len == 0 or line[line.len - 1] != '\n') try fw.interface.writeByte('\n');
        try fw.interface.flush();
    }

    /// Streams every non-empty line of a log to `cb` without loading the whole
    /// file into memory. The slice passed to `cb` is only valid for that call.
    pub fn forEachLine(
        self: *SessionStore,
        session_id: []const u8,
        log: Log,
        ctx: anytype,
        comptime cb: fn (@TypeOf(ctx), []const u8) void,
    ) !void {
        const path = try self.sessionPath(session_id, log.fileName());
        defer self.allocator.free(path);
        var file = std.Io.Dir.cwd().openFile(self.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer file.close(self.io);
        var read_buf: [16 * 1024]u8 = undefined;
        var fr = file.reader(self.io, &read_buf);
        var line_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer line_buf.deinit();
        while (true) {
            line_buf.clearRetainingCapacity();
            const eof = blk: {
                _ = fr.interface.streamDelimiter(&line_buf.writer, '\n') catch |err| switch (err) {
                    error.EndOfStream => break :blk true,
                    else => return err,
                };
                fr.interface.toss(1);
                break :blk false;
            };
            const trimmed = std.mem.trim(u8, line_buf.written(), " \r\t");
            if (trimmed.len > 0) cb(ctx, trimmed);
            if (eof) break;
        }
    }

    /// Loads all lines of a log. Caller owns the slices and the list.
    pub fn loadLines(self: *SessionStore, session_id: []const u8, log: Log) !std.ArrayList([]u8) {
        const Ctx = struct {
            alloc: Allocator,
            list: std.ArrayList([]u8) = .empty,
            failed: bool = false,
            fn add(c: *@This(), line: []const u8) void {
                const dup = c.alloc.dupe(u8, line) catch {
                    c.failed = true;
                    return;
                };
                c.list.append(c.alloc, dup) catch {
                    c.alloc.free(dup);
                    c.failed = true;
                };
            }
        };
        var ctx = Ctx{ .alloc = self.allocator };
        errdefer {
            for (ctx.list.items) |l| self.allocator.free(l);
            ctx.list.deinit(self.allocator);
        }
        try self.forEachLine(session_id, log, &ctx, Ctx.add);
        if (ctx.failed) return error.OutOfMemory;
        return ctx.list;
    }

    /// Highest `seq` recorded in events.jsonl (0 when empty).
    pub fn lastSeq(self: *SessionStore, session_id: []const u8) u64 {
        const Ctx = struct {
            alloc: Allocator,
            max: u64 = 0,
            fn scan(c: *@This(), line: []const u8) void {
                const key = "\"seq\":";
                const idx = std.mem.indexOf(u8, line, key) orelse return;
                var end = idx + key.len;
                while (end < line.len and std.ascii.isDigit(line[end])) end += 1;
                const n = std.fmt.parseInt(u64, line[idx + key.len .. end], 10) catch return;
                c.max = @max(c.max, n);
            }
        };
        var ctx = Ctx{ .alloc = self.allocator };
        self.forEachLine(session_id, .events, &ctx, Ctx.scan) catch {};
        return ctx.max;
    }

    /// Replaces a log's contents atomically (tmp file + rename).
    pub fn rewrite(self: *SessionStore, session_id: []const u8, log: Log, lines: []const []const u8) !void {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        for (lines) |l| {
            try aw.writer.writeAll(l);
            try aw.writer.writeByte('\n');
        }
        const path = try self.sessionPath(session_id, log.fileName());
        defer self.allocator.free(path);
        try self.atomicWrite(path, aw.written());
    }

    pub fn atomicWrite(self: *SessionStore, path: []const u8, content: []const u8) !void {
        return atomicWriteFile(self.allocator, self.io, path, content, .default_file);
    }

    pub fn listSessions(self: *SessionStore) !std.ArrayList(SessionMeta) {
        const sessions_path = try std.fmt.allocPrint(self.allocator, "{s}/sessions", .{self.home_dir});
        defer self.allocator.free(sessions_path);

        var list: std.ArrayList(SessionMeta) = .empty;
        errdefer {
            for (list.items) |*m| m.deinit(self.allocator);
            list.deinit(self.allocator);
        }
        var dir = try std.Io.Dir.cwd().openDir(self.io, sessions_path, .{ .iterate = true });
        defer dir.close(self.io);
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .directory) continue;
            if (!frames.isValidSessionId(entry.name)) continue;
            const meta = self.readMeta(entry.name) catch continue;
            try list.append(self.allocator, meta);
        }
        return list;
    }
};

/// Writes `content` to a sibling temp file and renames it over `path`, so a
/// crash never leaves a half-written file behind.
pub fn atomicWriteFile(
    allocator: Allocator,
    io: std.Io,
    path: []const u8,
    content: []const u8,
    permissions: std.Io.File.Permissions,
) !void {
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    const tmp = try std.fmt.allocPrint(allocator, "{s}.tmp-{d}", .{ path, std.Io.Clock.real.now(io).toNanoseconds() });
    defer allocator.free(tmp);
    {
        var file = try std.Io.Dir.cwd().createFile(io, tmp, .{ .truncate = true, .permissions = permissions });
        defer file.close(io);
        var buf: [8192]u8 = undefined;
        var fw = file.writer(io, &buf);
        fw.interface.writeAll(content) catch |err| {
            std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
            return err;
        };
        try fw.interface.flush();
    }
    std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), path, io) catch |err| {
        std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
        return err;
    };
}

fn testMeta(alloc: Allocator, id: []const u8) !SessionMeta {
    return .{
        .id = try alloc.dupe(u8, id),
        .title = try alloc.dupe(u8, "Test Session"),
        .workspace = try alloc.dupe(u8, "/tmp/ws"),
        .mode = .ask,
        .event_count = 0,
        .created_at_ms = 1,
        .updated_at_ms = 1,
    };
}

test "SessionStore create append reload list and lastSeq" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp_buf: [128]u8 = undefined;
    const tmp_home = try std.fmt.bufPrint(&tmp_buf, "/tmp/pylon_store_test_{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer std.Io.Dir.cwd().deleteTree(io, tmp_home) catch {};

    var store = try SessionStore.init(alloc, io, tmp_home);
    defer store.deinit();
    var meta = try testMeta(alloc, "sess-test-1");
    defer meta.deinit(alloc);
    try store.createSession(&meta);

    try store.append("sess-test-1", .events, "{\"type\":\"prompt\",\"seq\":1}");
    try store.append("sess-test-1", .events, "{\"type\":\"ptc.exec_end\",\"seq\":12}");
    try store.append("sess-test-1", .history, "{\"role\":\"user\",\"content\":\"hi\"}");

    var events = try store.loadLines("sess-test-1", .events);
    defer {
        for (events.items) |l| alloc.free(l);
        events.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 2), events.items.len);
    try std.testing.expectEqual(@as(u64, 12), store.lastSeq("sess-test-1"));

    try store.rewrite("sess-test-1", .history, &.{"{\"role\":\"user\",\"content\":\"summary\"}"});
    var hist = try store.loadLines("sess-test-1", .history);
    defer {
        for (hist.items) |l| alloc.free(l);
        hist.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 1), hist.items.len);

    var sessions = try store.listSessions();
    defer {
        for (sessions.items) |*m| m.deinit(alloc);
        sessions.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 1), sessions.items.len);
    try std.testing.expectEqualStrings("sess-test-1", sessions.items[0].id);
}

test "SessionStore rejects traversal ids" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp_buf: [128]u8 = undefined;
    const tmp_home = try std.fmt.bufPrint(&tmp_buf, "/tmp/pylon_store_trav_{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer std.Io.Dir.cwd().deleteTree(io, tmp_home) catch {};
    var store = try SessionStore.init(alloc, io, tmp_home);
    defer store.deinit();
    try std.testing.expectError(error.InvalidSessionId, store.append("../x", .events, "{}"));
    try std.testing.expectError(error.InvalidSessionId, store.readMeta("a/b"));
}
