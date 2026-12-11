const std = @import("std");
const frames = @import("../../core/protocol/frames.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Session = @import("session.zig").Session;
const store_mod = @import("store.zig");
const journal_mod = @import("journal.zig");

const Workspace = @import("../runtime.zig").Workspace;
const Allocator = std.mem.Allocator;

/// Owns every loaded Session. Sessions stay loaded until shutdown.
pub const SessionManager = struct {
    rt: *Runtime,
    mutex: std.Io.Mutex = .init,
    sessions: std.ArrayList(*Session) = .empty,
    next_child: u64 = 1,

    pub fn init(rt: *Runtime) SessionManager {
        return .{ .rt = rt };
    }

    pub fn stopKernels(self: *SessionManager) void {
        self.mutex.lockUncancelable(self.rt.io);
        const snapshot = self.rt.allocator.dupe(*Session, self.sessions.items) catch {
            self.mutex.unlock(self.rt.io);
            return;
        };
        self.mutex.unlock(self.rt.io);
        defer self.rt.allocator.free(snapshot);
        for (snapshot) |s| s.kernel.stop();
    }

    /// Frees all sessions; kernels must already be stopped.
    pub fn deinit(self: *SessionManager) void {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        var i = self.sessions.items.len;
        while (i > 0) {
            i -= 1;
            self.sessions.items[i].destroy();
        }
        self.sessions.deinit(self.rt.allocator);
    }

    fn findLocked(self: *SessionManager, id: []const u8) ?*Session {
        for (self.sessions.items) |s| {
            if (std.mem.eql(u8, s.id, id)) return s;
        }
        return null;
    }

    /// Returns a loaded session or loads it from disk (null if unknown).
    pub fn get(self: *SessionManager, id: []const u8) ?*Session {
        if (!frames.isValidSessionId(id)) return null;
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        return self.getLocked(id, 0);
    }

    fn getLocked(self: *SessionManager, id: []const u8, depth: u8) ?*Session {
        if (self.findLocked(id)) |s| return s;
        if (depth > 8) return null;
        const a = self.rt.allocator;
        const path = (self.rt.store.findSessionFile(id) catch return null) orelse return null;
        defer a.free(path);
        var header = journal_mod.readHeader(a, self.rt.io, path) catch return null;
        defer header.deinit(a);
        var parent: ?*Session = null;
        if (header.parent_id) |pid| parent = self.getLocked(pid, depth + 1) orelse return null;
        const s = Session.open(self.rt, path, parent) catch |err| {
            std.log.warn("cannot open session {s}: {s}", .{ id, @errorName(err) });
            return null;
        };
        self.sessions.append(self.rt.allocator, s) catch {
            s.destroy();
            return null;
        };
        return s;
    }

    /// Creates a root session (in memory until its first entry is written).
    /// `id` defaults to a timestamp-based id.
    pub fn create(self: *SessionManager, workspace: *Workspace, id_opt: ?[]const u8, title: []const u8, mode: frames.PermissionMode) !*Session {
        return self.createRoot(workspace, id_opt, title, mode, false);
    }

    pub fn createRoot(self: *SessionManager, workspace: *Workspace, id_opt: ?[]const u8, title: []const u8, mode: frames.PermissionMode, factory_cli: bool) !*Session {
        const now = self.rt.nowMs();
        var id_buf: [64]u8 = undefined;
        const id = id_opt orelse try std.fmt.bufPrint(&id_buf, "sess-{x}", .{@as(u64, @intCast(@max(now, 1)))});
        if (!frames.isValidSessionId(id)) return error.InvalidSessionId;

        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        if (self.findLocked(id) != null or self.rt.store.exists(id)) return error.SessionExists;
        const s = try Session.create(self.rt, .{ .workspace = workspace, .id = id, .title = title, .mode = mode, .created_at_ms = now, .factory_cli = factory_cli });
        errdefer s.destroy();
        try self.sessions.append(self.rt.allocator, s);
        return s;
    }

    /// Creates a subagent session under `parent`.
    pub fn createChild(self: *SessionManager, parent: *Session, title: []const u8) !*Session {
        if (parent.depth >= parent.maxDepth()) return error.MaxSubagentDepth;
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        var id_buf: [64]u8 = undefined;
        const base = parent.root().id;
        const id = while (true) {
            const n = self.next_child;
            self.next_child += 1;
            const candidate = try std.fmt.bufPrint(&id_buf, "{s}-sub{x}{d}", .{ base[0..@min(base.len, 40)], @as(u64, @intCast(@max(self.rt.nowMs(), 1))) & 0xffff, n });
            if (self.findLocked(candidate) == null and !self.rt.store.exists(candidate)) break candidate;
        };
        const s = try Session.create(self.rt, .{
            .id = id,
            .title = title,
            .workspace = parent.workspace,
            .parent = parent,
            .mode = parent.policy().getMode(),
            .created_at_ms = self.rt.nowMs(),
            .title_auto = false,
        });
        errdefer s.destroy();
        try self.sessions.append(self.rt.allocator, s);
        return s;
    }

    /// Resolves "latest": the most recently updated root session of this
    /// workspace, creating a default one when none exists.
    pub fn latest(self: *SessionManager, workspace: *Workspace) !*Session {
        const a = self.rt.allocator;
        var best_id: ?[]u8 = null;
        defer if (best_id) |b| a.free(b);
        {
            var list = try self.rt.store.indexSnapshot();
            defer store_mod.freeIndexList(a, &list);
            var best_ts: i64 = std.math.minInt(i64);
            for (list.items) |e| {
                if (e.archived) continue;
                if (!journal_mod.sameWorkspace(a, self.rt.io, e.workspace, workspace.path)) continue;
                if (e.updated_at_ms > best_ts) {
                    best_ts = e.updated_at_ms;
                    if (best_id) |b| a.free(b);
                    best_id = try a.dupe(u8, e.id);
                }
            }
        }
        if (best_id) |id| {
            if (self.get(id)) |s| return s;
        }
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(workspace.path, &digest, .{});
        const id = "sess-" ++ std.fmt.bytesToHex(digest[0..12].*, .lower);
        if (self.get(id)) |existing| if (existing.archived.load(.acquire)) return self.create(workspace, null, "Default PTC Session", .ask);
        return self.get(id) orelse self.create(workspace, id, "Default PTC Session", .ask) catch |err| switch (err) {
            error.SessionExists => self.get(id) orelse return err,
            else => return err,
        };
    }

    pub fn interruptAll(self: *SessionManager) void {
        self.mutex.lockUncancelable(self.rt.io);
        const snapshot = self.rt.allocator.dupe(*Session, self.sessions.items) catch {
            self.mutex.unlock(self.rt.io);
            return;
        };
        self.mutex.unlock(self.rt.io);
        defer self.rt.allocator.free(snapshot);
        for (snapshot) |s| {
            s.turn.cancel.trigger();
            s.turn.shell_cancel.cancel();
            s.kernel.interrupt();
            const r = s.root();
            r.mutex.lockUncancelable(self.rt.io);
            r.cond.broadcast(self.rt.io);
            r.mutex.unlock(self.rt.io);
        }
    }

    /// Interrupts every direct child of `parent` (which cascades further).
    pub fn interruptChildren(self: *SessionManager, parent: *Session) void {
        self.mutex.lockUncancelable(self.rt.io);
        var children: std.ArrayList(*Session) = .empty;
        defer children.deinit(self.rt.allocator);
        for (self.sessions.items) |s| {
            if (s.parent == parent) children.append(self.rt.allocator, s) catch {};
        }
        self.mutex.unlock(self.rt.io);
        for (children.items) |c| {
            if (c.isBusy()) c.interrupt();
        }
    }

    /// Whether `s` is `ancestor` or one of its descendants.
    pub fn isInTree(s: *Session, ancestor: *Session) bool {
        var cur: ?*Session = s;
        while (cur) |c| : (cur = c.parent) {
            if (c == ancestor) return true;
        }
        return false;
    }

    pub fn traceJson(self: *SessionManager, workspace: *Workspace, id: []const u8, max_bytes: usize) ![]u8 {
        const a = self.rt.allocator;
        const io = self.rt.io;
        const path = try self.rt.store.rootFile(id);
        defer a.free(path);

        // Capture a complete prefix. The manager lock covers a concurrent first open
        // (which may repair a torn tail), and the file lock covers live appends.
        const snapshot = blk: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const loaded = self.findLocked(id);
            if (loaded) |s| s.event_log.mutex.lockUncancelable(io);
            defer if (loaded) |s| s.event_log.mutex.unlock(io);
            if (loaded) |s| {
                if (s.parent != null or s.workspace != workspace) return error.UnknownSession;
                if (!s.event_log.journal.exists) return a.dupe(u8, "{\"entries\":[]}");
            }
            const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
                error.FileNotFound => return error.UnknownSession,
                else => return err,
            };
            errdefer file.close(io);
            break :blk .{ .file = file, .length = try file.length(io) };
        };
        defer snapshot.file.close(io);
        var fr = snapshot.file.reader(io, &.{});
        var buf: [16 * 1024]u8 = undefined;
        var prefix = fr.interface.limited(.limited64(snapshot.length), &buf);
        return journal_mod.traceJson(a, io, &prefix.interface, id, workspace.path, max_bytes);
    }

    pub const ListScope = enum { workspace, all };

    pub fn managementJson(self: *SessionManager, workspace: *Workspace, archived: bool) ![]u8 {
        const a = self.rt.allocator;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const Row = struct {
            id: []const u8,
            title: []const u8,
            first_prompt: []const u8,
            status: []const u8,
            updated_at_ms: i64,
            model: ?[]const u8 = null,
            children: []const @import("../../core/protocol/events.zig").SessionChild,
            fn newer(_: void, x: @This(), y: @This()) bool {
                if (x.updated_at_ms == y.updated_at_ms) return std.mem.lessThan(u8, x.id, y.id);
                return x.updated_at_ms > y.updated_at_ms;
            }
        };
        var rows: std.ArrayList(Row) = .empty;
        var loaded_ids: std.StringHashMapUnmanaged(void) = .empty;
        const loaded = blk: {
            self.mutex.lockUncancelable(self.rt.io);
            defer self.mutex.unlock(self.rt.io);
            break :blk try arena.dupe(*Session, self.sessions.items);
        };
        var config = try self.rt.llmSnapshot();
        defer config.deinit(a);
        for (loaded) |root| {
            if (root.parent != null or root.workspace != workspace) continue;
            try loaded_ids.put(arena, root.id, {});
            if (root.archived.load(.acquire) != archived) continue;
            const title = try root.titleDup();
            defer a.free(title);
            const first_prompt = try root.firstPromptDup();
            defer a.free(first_prompt);
            try rows.append(arena, .{
                .id = root.id,
                .title = try arena.dupe(u8, title),
                .first_prompt = try arena.dupe(u8, first_prompt),
                .updated_at_ms = @max(root.created_at_ms, root.updatedAtMs()),
                .status = if (root.isBusy()) "running" else "idle",
                .model = try root.effectiveModelDup(arena, config.model),
                .children = try self.rt.scheduler.sessionRows(arena, root.id, root),
            });
        }
        var saved = try self.rt.store.indexSnapshot();
        defer store_mod.freeIndexList(a, &saved);
        for (saved.items) |entry| {
            if (entry.archived != archived or loaded_ids.contains(entry.id) or !journal_mod.sameWorkspace(a, self.rt.io, entry.workspace, workspace.path)) continue;
            try rows.append(arena, .{
                .id = entry.id,
                .title = entry.title,
                .first_prompt = entry.first_prompt,
                .status = "inactive",
                .updated_at_ms = entry.updated_at_ms,
                .children = try self.rt.scheduler.sessionRows(arena, entry.id, null),
            });
        }
        std.mem.sort(Row, rows.items, {}, Row.newer);
        return std.json.Stringify.valueAlloc(a, .{ .sessions = rows.items }, .{});
    }

    /// `{"sessions":[…]}` from the index, newest first. `query` matches title,
    /// first prompt and workspace (case-insensitive; every word must match).
    /// The attached session is listed even before its file exists.
    pub fn listJson(self: *SessionManager, workspace: *Workspace, attached: ?*Session, query: []const u8, scope: ListScope, archived: bool) ![]u8 {
        const a = self.rt.allocator;
        var list = try self.rt.store.indexSnapshot();
        defer store_mod.freeIndexList(a, &list);
        std.mem.sort(store_mod.IndexEntry, list.items, {}, struct {
            fn lt(_: void, x: store_mod.IndexEntry, y: store_mod.IndexEntry) bool {
                return x.updated_at_ms > y.updated_at_ms;
            }
        }.lt);
        const attached_root: ?*Session = if (attached) |s| s.root() else null;

        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try aw.writer.writeAll("{\"sessions\":[");
        var first = true;
        if (attached_root) |s| {
            const listed = for (list.items) |e| {
                if (std.mem.eql(u8, e.id, s.id)) break true;
            } else false;
            if (!listed and s.archived.load(.acquire) == archived) {
                const title = try s.titleDup();
                defer a.free(title);
                const first_prompt = try s.firstPromptDup();
                defer a.free(first_prompt);
                const e: store_mod.IndexEntry = .{
                    .id = s.id,
                    .title = title,
                    .workspace = @constCast(s.workspace.path),
                    .first_prompt = first_prompt,
                    .mode = s.policy().getMode(),
                    .turn_count = s.turnCount(),
                    .created_at_ms = s.created_at_ms,
                    .updated_at_ms = s.updatedAtMs(),
                };
                const obj = try store_mod.indexEntryJson(a, &e, true);
                defer a.free(obj);
                try aw.writer.writeAll(obj);
                first = false;
            }
        }
        for (list.items) |*e| {
            if (e.archived != archived) continue;
            if (scope == .workspace and !journal_mod.sameWorkspace(a, self.rt.io, e.workspace, workspace.path)) continue;
            if (!matchesQuery(e, query)) continue;
            if (!first) try aw.writer.writeByte(',');
            first = false;
            const is_attached = if (attached_root) |s| std.mem.eql(u8, s.id, e.id) else false;
            const obj = try store_mod.indexEntryJson(a, e, is_attached);
            defer a.free(obj);
            try aw.writer.writeAll(obj);
        }
        try aw.writer.writeAll("]}");
        return aw.toOwnedSlice();
    }
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn matchesQuery(e: *const store_mod.IndexEntry, query: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, query, " \t");
    while (words.next()) |w| {
        if (!containsIgnoreCase(e.title, w) and !containsIgnoreCase(e.first_prompt, w) and !containsIgnoreCase(e.workspace, w)) return false;
    }
    return true;
}
