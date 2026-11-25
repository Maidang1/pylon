const std = @import("std");
const frames = @import("../protocol/frames.zig");

const Allocator = std.mem.Allocator;

pub const SessionMeta = struct {
    id: []u8,
    title: []u8,
    workspace: []u8,
    mode: frames.PermissionMode,
    event_count: u64,
    created_at_ms: i64,

    pub fn deinit(self: *SessionMeta, allocator: Allocator) void {
        allocator.free(self.id);
        allocator.free(self.title);
        allocator.free(self.workspace);
        self.* = undefined;
    }
};

pub const SessionStore = struct {
    allocator: Allocator,
    io: std.Io,
    home_dir: []u8,

    pub fn init(allocator: Allocator, io: std.Io, home_dir: []const u8) !SessionStore {
        const dup_home = try allocator.dupe(u8, home_dir);
        errdefer allocator.free(dup_home);

        var store = SessionStore{
            .allocator = allocator,
            .io = io,
            .home_dir = dup_home,
        };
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
        std.Io.Dir.cwd().createDirPath(self.io, sessions_path) catch {};
    }

    fn sessionDirPath(self: *SessionStore, session_id: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}/sessions/{s}", .{ self.home_dir, session_id });
    }

    fn metaPath(self: *SessionStore, session_id: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}/sessions/{s}/meta.json", .{ self.home_dir, session_id });
    }

    fn eventsPath(self: *SessionStore, session_id: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}/sessions/{s}/events.jsonl", .{ self.home_dir, session_id });
    }

    pub fn createSession(
        self: *SessionStore,
        session_id: []const u8,
        title: []const u8,
        workspace: []const u8,
        mode: frames.PermissionMode,
    ) !SessionMeta {
        const dir_path = try self.sessionDirPath(session_id);
        defer self.allocator.free(dir_path);
        try std.Io.Dir.cwd().createDirPath(self.io, dir_path);

        const ev_path = try self.eventsPath(session_id);
        defer self.allocator.free(ev_path);
        var ev_file = try std.Io.Dir.cwd().createFile(self.io, ev_path, .{ .truncate = false });
        ev_file.close(self.io);

        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
        var meta = SessionMeta{
            .id = try self.allocator.dupe(u8, session_id),
            .title = try self.allocator.dupe(u8, title),
            .workspace = try self.allocator.dupe(u8, workspace),
            .mode = mode,
            .event_count = 0,
            .created_at_ms = now_ms,
        };
        errdefer meta.deinit(self.allocator);

        try self.writeMeta(&meta);
        return meta;
    }

    pub fn writeMeta(self: *SessionStore, meta: *const SessionMeta) !void {
        const path = try self.metaPath(meta.id);
        defer self.allocator.free(path);

        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        const w = &aw.writer;

        try w.writeAll("{\"id\":");
        try frames.writeJsonString(w, meta.id);
        try w.writeAll(",\"title\":");
        try frames.writeJsonString(w, meta.title);
        try w.writeAll(",\"workspace\":");
        try frames.writeJsonString(w, meta.workspace);
        try w.writeAll(",\"mode\":");
        try frames.writeJsonString(w, meta.mode.toString());
        try w.print(",\"event_count\":{d},\"created_at_ms\":{d}}}\n", .{ meta.event_count, meta.created_at_ms });

        var file = try std.Io.Dir.cwd().createFile(self.io, path, .{ .truncate = true });
        defer file.close(self.io);
        var write_buf: [4096]u8 = undefined;
        var fw = file.writer(self.io, &write_buf);
        try fw.interface.writeAll(aw.written());
        try fw.interface.flush();
    }

    pub fn readMeta(self: *SessionStore, session_id: []const u8) !SessionMeta {
        const path = try self.metaPath(session_id);
        defer self.allocator.free(path);
        const raw = try std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(256 * 1024));
        defer self.allocator.free(raw);

        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, raw, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidMeta;
        const obj = parsed.value.object;

        const id = frames.getStringField(obj, "id") orelse session_id;
        const title = frames.getStringField(obj, "title") orelse "Untitled";
        const ws = frames.getStringField(obj, "workspace") orelse ".";
        const mode_s = frames.getStringField(obj, "mode") orelse "ask";
        const mode = frames.PermissionMode.fromString(mode_s) orelse .ask;
        const ev_cnt: u64 = if (frames.getIntField(obj, "event_count")) |n| @intCast(@max(n, 0)) else 0;
        const created = frames.getIntField(obj, "created_at_ms") orelse 0;

        return .{
            .id = try self.allocator.dupe(u8, id),
            .title = try self.allocator.dupe(u8, title),
            .workspace = try self.allocator.dupe(u8, ws),
            .mode = mode,
            .event_count = ev_cnt,
            .created_at_ms = created,
        };
    }

    pub fn appendEventLine(self: *SessionStore, session_id: []const u8, line_json: []const u8) !void {
        const path = try self.eventsPath(session_id);
        defer self.allocator.free(path);

        var file = try std.Io.Dir.cwd().openFile(self.io, path, .{ .mode = .read_write });
        defer file.close(self.io);
        const end_pos = try file.length(self.io);
        var write_buf: [4096]u8 = undefined;
        var fw = file.writer(self.io, &write_buf);
        try fw.seekTo(end_pos);
        try fw.interface.writeAll(line_json);
        if (line_json.len == 0 or line_json[line_json.len - 1] != '\n') {
            try fw.interface.writeByte('\n');
        }
        try fw.interface.flush();
    }

    /// Reads all persisted NDJSON lines from `events.jsonl`. Caller owns returned slices & outer list.
    pub fn loadEventLines(self: *SessionStore, session_id: []const u8) !std.ArrayList([]u8) {
        const path = try self.eventsPath(session_id);
        defer self.allocator.free(path);

        var lines: std.ArrayList([]u8) = .empty;
        errdefer {
            for (lines.items) |l| self.allocator.free(l);
            lines.deinit(self.allocator);
        }

        const content = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(8 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return lines,
            else => return err,
        };
        defer self.allocator.free(content);

        var it = std.mem.splitScalar(u8, content, '\n');
        while (it.next()) |raw_line| {
            const trimmed = std.mem.trim(u8, raw_line, " \r\t");
            if (trimmed.len == 0) continue;
            try lines.append(self.allocator, try self.allocator.dupe(u8, trimmed));
        }
        return lines;
    }

    /// Truncates `events.jsonl` for `session_id` and resets `meta.event_count` to 0.
    pub fn clearEvents(self: *SessionStore, session_id: []const u8) !void {
        const dir_path = try self.sessionDirPath(session_id);
        defer self.allocator.free(dir_path);
        try std.Io.Dir.cwd().createDirPath(self.io, dir_path);

        const ev_path = try self.eventsPath(session_id);
        defer self.allocator.free(ev_path);
        var ev_file = try std.Io.Dir.cwd().createFile(self.io, ev_path, .{ .truncate = true });
        ev_file.close(self.io);

        if (self.readMeta(session_id)) |m| {
            var meta = m;
            defer meta.deinit(self.allocator);
            meta.event_count = 0;
            self.writeMeta(&meta) catch {};
        } else |_| {}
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
            const meta = self.readMeta(entry.name) catch continue;
            try list.append(self.allocator, meta);
        }
        return list;
    }
};

test "SessionStore create append reload and list" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp_buf: [128]u8 = undefined;
    const tmp_home = try std.fmt.bufPrint(&tmp_buf, "/tmp/zig_agent_store_test_{d}", .{std.Io.Clock.real.now(io).toMilliseconds()});
    defer std.Io.Dir.cwd().deleteTree(io, tmp_home) catch {};

    var store = try SessionStore.init(alloc, io, tmp_home);
    defer store.deinit();

    var meta = try store.createSession("sess-test-1", "Test Session", "/tmp/ws", .ask);
    defer meta.deinit(alloc);

    try store.appendEventLine("sess-test-1", "{\"type\":\"prompt\",\"seq\":1}");
    try store.appendEventLine("sess-test-1", "{\"type\":\"ptc.exec_end\",\"seq\":2}");

    var events = try store.loadEventLines("sess-test-1");
    defer {
        for (events.items) |l| alloc.free(l);
        events.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 2), events.items.len);

    var sessions = try store.listSessions();
    defer {
        for (sessions.items) |*m| m.deinit(alloc);
        sessions.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 1), sessions.items.len);
    try std.testing.expectEqualStrings("sess-test-1", sessions.items[0].id);
}

test "SessionStore clearEvents truncates events and resets event_count" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp_buf: [128]u8 = undefined;
    const tmp_home = try std.fmt.bufPrint(&tmp_buf, "/tmp/zig_agent_clear_test_{d}", .{std.Io.Clock.real.now(io).toMilliseconds()});
    defer std.Io.Dir.cwd().deleteTree(io, tmp_home) catch {};

    var store = try SessionStore.init(alloc, io, tmp_home);
    defer store.deinit();

    var meta = try store.createSession("sess-clear-1", "Clear Test", "/tmp/ws", .ask);
    meta.event_count = 2;
    try store.writeMeta(&meta);
    meta.deinit(alloc);

    try store.appendEventLine("sess-clear-1", "{\"type\":\"user.message\",\"seq\":1}");
    try store.appendEventLine("sess-clear-1", "{\"type\":\"ptc.exec_end\",\"seq\":2}");

    var before = try store.loadEventLines("sess-clear-1");
    defer {
        for (before.items) |l| alloc.free(l);
        before.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 2), before.items.len);

    try store.clearEvents("sess-clear-1");

    var after = try store.loadEventLines("sess-clear-1");
    defer {
        for (after.items) |l| alloc.free(l);
        after.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 0), after.items.len);

    var reloaded_meta = try store.readMeta("sess-clear-1");
    defer reloaded_meta.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 0), reloaded_meta.event_count);

    var sessions = try store.listSessions();
    defer {
        for (sessions.items) |*m| m.deinit(alloc);
        sessions.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 1), sessions.items.len);
    try std.testing.expectEqualStrings("sess-clear-1", sessions.items[0].id);
}
