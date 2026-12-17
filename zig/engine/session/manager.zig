const std = @import("std");
const frames = @import("../../core/protocol/frames.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Session = @import("session.zig").Session;
const store_mod = @import("store.zig");
const journal_mod = @import("journal.zig");
const ownership = @import("ownership.zig");

const Workspace = @import("../runtime.zig").Workspace;
const Allocator = std.mem.Allocator;

/// Owns every loaded Session. Sessions stay loaded until shutdown, except a
/// new idle root that `evict` hands to another worker.
pub const SessionManager = struct {
    rt: *Runtime,
    mutex: std.Io.Mutex = .init,
    sessions: std.ArrayList(*Session) = .empty,
    next_child: u64 = 1,

    pub const Snapshot = struct {
        items: []*Session,

        pub fn deinit(self: *Snapshot, a: Allocator) void {
            for (self.items) |s| s.release();
            a.free(self.items);
            self.* = undefined;
        }
    };

    pub const LoadedRef = struct {
        session: *Session,

        pub fn deinit(self: *LoadedRef) void {
            self.session.release();
            self.* = undefined;
        }
    };

    pub fn init(rt: *Runtime) SessionManager {
        return .{ .rt = rt };
    }

    /// Snapshots and findLoadedRef hold references, so evicted sessions stay
    /// valid until their last holder releases them. Release the manager lock
    /// before reading session state or taking an individual task lock.
    pub fn loadedSnapshot(self: *SessionManager, a: Allocator) !Snapshot {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        const items = try a.dupe(*Session, self.sessions.items);
        for (items) |s| s.retain();
        return .{ .items = items };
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
            self.sessions.items[i].release();
        }
        self.sessions.deinit(self.rt.allocator);
    }

    fn findLocked(self: *SessionManager, id: []const u8) ?*Session {
        for (self.sessions.items) |s| {
            if (std.mem.eql(u8, s.id, id)) return s;
        }
        return null;
    }

    /// Session pointers are borrowed until daemon shutdown. Keep get/create
    /// excluded from preflight through unlink, and never hydrate the target.
    pub fn deleteSaved(self: *SessionManager, workspace: *Workspace, path: []const u8) !void {
        const deletion = @import("deletion.zig");
        const store = &self.rt.store;
        if (self.rt.paths.temporary_state != null) return error.InvalidSessionPath;
        const id = try deletion.rootId(store, path);
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        if (self.findLocked(id)) |loaded| {
            if (loaded.workspace != workspace) return error.InvalidSessionJournal;
            return error.ActiveSession;
        }
        // Another worker process may serve it.
        if (self.rt.owner_link) |link| if (link.elsewhereFn(link.ctx, id)) return error.ActiveSession;

        var arena = std.heap.ArenaAllocator.init(self.rt.allocator);
        defer arena.deinit();
        const tree = try deletion.inspect(arena.allocator(), store, workspace.path, id, path);
        for (tree) |node| {
            if (self.findLocked(node.id) != null) return error.ActiveSession;
        }
        try store.deleteRoot(id, path, tree);
    }

    /// A session already loaded here; never reads the disk. The reference
    /// keeps the pointer alive even if another thread evicts it.
    pub fn findLoadedRef(self: *SessionManager, id: []const u8) ?LoadedRef {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        const s = self.findLocked(id) orelse return null;
        s.retain();
        return .{ .session = s };
    }

    /// Returns a loaded session or loads it from disk (null if unknown).
    pub fn get(self: *SessionManager, id: []const u8) ?*Session {
        if (!frames.isValidSessionId(id)) return null;
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        if (self.findLocked(id)) |s| return s;
        // Reopen ancestors first. A later, lower spawn limit must not hide
        // existing descendants, and a cyclic journal must still terminate.
        const a = self.rt.allocator;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const scratch = arena.allocator();
        var paths: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
        var next = id;
        var parent = while (true) {
            if (paths.contains(next)) return null;
            const path = (self.rt.store.findSessionFile(next) catch return null) orelse {
                // A new chat stays in memory until its first entry.
                if (paths.count() == 0 and ownership.client_command) self.rt.noteOwnedElsewhere(next);
                return null;
            };
            defer a.free(path);
            const header = journal_mod.readHeader(scratch, self.rt.io, path) catch return null;
            paths.put(scratch, next, scratch.dupe(u8, path) catch return null) catch return null;
            next = header.parent_id orelse break @as(?*Session, null);
            if (self.findLocked(next)) |s| break s;
        };
        // A tree that is not loaded here may belong to another worker.
        if (parent == null and !self.rt.mayOwn(paths.keys()[paths.count() - 1], ownership.client_command)) return null;
        while (paths.pop()) |entry| {
            parent = self.openLocked(entry.key, entry.value, parent) orelse return null;
        }
        return parent;
    }

    fn openLocked(self: *SessionManager, id: []const u8, path: []const u8, parent: ?*Session) ?*Session {
        const a = self.rt.allocator;
        const s = Session.open(self.rt, path, parent) catch |err| {
            std.log.warn("cannot open session {s}: {s}", .{ id, @errorName(err) });
            return null;
        };
        if (parent == null) {
            s.turn.steering.restore(a, self.rt.io, s.artifact_dir) catch |err| {
                std.log.warn("Could not restore pending messages for {s}: {s}", .{ id, @errorName(err) });
                if (s.recovery_notice == null) s.recovery_notice = "Could not recover pending messages. Inspect queued-prompts.json.";
            };
        }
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
        return self.createRootWithOptions(workspace, id_opt, title, mode, .{ .factory_cli = factory_cli });
    }

    pub fn createRootWithOptions(self: *SessionManager, workspace: *Workspace, id_opt: ?[]const u8, title: []const u8, mode: frames.PermissionMode, options: struct {
        factory_cli: bool = false,
        subagent_effort: ?frames.SubagentEffort = null,
    }) !*Session {
        const now = self.rt.nowMs();
        var id_buf: [64]u8 = undefined;
        const id = id_opt orelse try std.fmt.bufPrint(&id_buf, "sess-{x}", .{@as(u64, @intCast(@max(now, 1)))});
        if (!frames.isValidSessionId(id)) return error.InvalidSessionId;

        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        if (self.findLocked(id) != null or self.rt.store.exists(id)) return error.SessionExists;
        // Registers the new journal's writer. Attaching a client decides later
        // whether this worker keeps it.
        if (!self.rt.mayOwn(id, false)) {
            ownership.noteFresh();
            return error.SessionOwnedElsewhere;
        }
        const s = try Session.create(self.rt, .{
            .workspace = workspace,
            .id = id,
            .title = title,
            .mode = mode,
            .created_at_ms = now,
            .factory_cli = options.factory_cli,
            .subagent_effort = options.subagent_effort,
        });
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

    /// Catalog queries cannot create a default conversation as a side effect.
    pub fn latestExisting(self: *SessionManager, workspace: *Workspace) !?*Session {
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
        const id = best_id orelse return null;
        if (self.get(id)) |s| return s;
        // Never replace the latest chat with a new one because another worker has it.
        return if (ownership.redirect != .none) error.SessionOwnedElsewhere else null;
    }

    pub fn latest(self: *SessionManager, workspace: *Workspace) !*Session {
        if (try self.latestExisting(workspace)) |s| return s;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(workspace.path, &digest, .{});
        const id = "sess-" ++ std.fmt.bytesToHex(digest[0..12].*, .lower);
        if (self.get(id)) |existing| if (existing.archived.load(.acquire)) return self.create(workspace, null, "Default PTC Session", .ask);
        return self.get(id) orelse self.create(workspace, id, "Default PTC Session", .ask) catch |err| switch (err) {
            error.SessionExists => self.get(id) orelse return err,
            else => return err,
        };
    }

    /// Root of a saved session, read from journal headers without loading it.
    pub fn rootOf(self: *SessionManager, a: Allocator, id: []const u8) !?[]u8 {
        var arena = std.heap.ArenaAllocator.init(self.rt.allocator);
        defer arena.deinit();
        var next: []const u8 = id;
        // Journals form a tree; the bound only stops a corrupt cycle.
        for (0..256) |_| {
            if (!frames.isValidSessionId(next)) return null;
            const path = (try self.rt.store.findSessionFile(next)) orelse return null;
            defer self.rt.allocator.free(path);
            const header = try journal_mod.readHeader(arena.allocator(), self.rt.io, path);
            next = header.parent_id orelse return try a.dupe(u8, next);
        }
        return null;
    }

    /// Unloads a durable root that nothing here uses yet, so the worker that
    /// serves it can open it from disk. False when it has started work or
    /// has loaded descendants; the caller then keeps it.
    pub fn evict(self: *SessionManager, s: *Session) bool {
        self.mutex.lockUncancelable(self.rt.io);
        var index: ?usize = null;
        for (self.sessions.items, 0..) |item, i| {
            if (item == s) index = i else if (item.root() == s) {
                self.mutex.unlock(self.rt.io);
                return false;
            }
        }
        const i = index orelse {
            self.mutex.unlock(self.rt.io);
            return false;
        };
        if (s.parent != null or s.isBusy() or s.kernel.isAlive() or !s.event_log.journal.exists) {
            self.mutex.unlock(self.rt.io);
            return false;
        }
        _ = self.sessions.orderedRemove(i);
        self.mutex.unlock(self.rt.io);
        // Drop the manager's reference; active snapshots keep it alive and
        // the last release destroys it.
        s.release();
        return true;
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
            s.turn.interrupt();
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

    /// Resolve a human selector without creating a session. Keep direct
    /// session IDs (including child journals) valid for existing clients.
    pub fn bySelector(self: *SessionManager, workspace: *Workspace, selector: []const u8) !*Session {
        if (self.get(selector)) |s| return s;
        var arena = std.heap.ArenaAllocator.init(self.rt.allocator);
        defer arena.deinit();
        return @import("selectors.zig").resolve(arena.allocator(), self.rt, workspace, selector, false);
    }

    /// Live roots may not have a journal yet. Listing a saved row must not
    /// load its conversation or turn it into an active entry on the next list.
    pub fn agentListJson(self: *SessionManager, workspace: *Workspace, scope: ListScope, archived: bool, active_only: bool) ![]u8 {
        const Row = @import("../../core/protocol/events.zig").SessionRow;
        const a = self.rt.allocator;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const arena = scratch.allocator();
        var rows: std.ArrayList(Row) = .empty;
        var loaded: std.StringHashMapUnmanaged(void) = .empty;
        var snapshot = try self.loadedSnapshot(arena);
        defer snapshot.deinit(arena);
        for (snapshot.items) |s| {
            if (s.parent != null or (scope == .workspace and s.workspace != workspace)) continue;
            try loaded.put(arena, s.id, {});
            if (s.archived.load(.acquire) != archived) continue;
            const title = try s.titleDup();
            defer a.free(title);
            const first = try s.firstPromptDup();
            defer a.free(first);
            try rows.append(arena, .{
                .id = s.id,
                .title = try arena.dupe(u8, title),
                .first_prompt = try arena.dupe(u8, first),
                .workspace = s.workspace.path,
                .mode = s.policy().getMode().toString(),
                .turn_count = @intCast(s.turnCount()),
                .created_at_ms = s.created_at_ms,
                .updated_at_ms = @max(s.created_at_ms, s.updatedAtMs()),
                .archived = archived,
                .loaded = true,
                .source = "active",
                .status = if (s.isBusy()) "running" else "idle",
            });
        }
        if (self.rt.owner_link) |link| for (try link.liveFn(link.ctx, arena)) |row| {
            if (loaded.contains(row.id)) continue;
            if (scope == .workspace and !journal_mod.sameWorkspace(a, self.rt.io, workspace.path, row.workspace)) continue;
            try loaded.put(arena, row.id, {});
            if (row.archived != archived) continue;
            try rows.append(arena, .{
                .id = row.id,
                .title = row.title,
                .first_prompt = row.first_prompt,
                .workspace = row.workspace,
                .mode = row.mode,
                .turn_count = row.turn_count,
                .created_at_ms = row.created_at_ms,
                .updated_at_ms = row.updated_at_ms,
                .archived = archived,
                .loaded = true,
                .source = "active",
                .status = if (row.busy) "running" else "idle",
            });
        };
        if (!active_only) {
            var index = try self.rt.store.indexSnapshot();
            defer store_mod.freeIndexList(a, &index);
            for (index.items) |entry| {
                if (entry.archived != archived or loaded.contains(entry.id)) continue;
                if (scope == .workspace and !journal_mod.sameWorkspace(a, self.rt.io, workspace.path, entry.workspace)) continue;
                try rows.append(arena, .{
                    .id = try arena.dupe(u8, entry.id),
                    .title = try arena.dupe(u8, entry.title),
                    .workspace = try arena.dupe(u8, entry.workspace),
                    .first_prompt = try arena.dupe(u8, entry.first_prompt),
                    .mode = entry.mode.toString(),
                    .turn_count = @intCast(entry.turn_count),
                    .created_at_ms = entry.created_at_ms,
                    .updated_at_ms = entry.updated_at_ms,
                    .archived = archived,
                    .loaded = false,
                    .source = "saved",
                    .status = "inactive",
                });
            }
        }
        std.mem.sort(Row, rows.items, {}, struct {
            fn newer(_: void, left: Row, right: Row) bool {
                if (left.updated_at_ms == right.updated_at_ms) return std.mem.lessThan(u8, left.id, right.id);
                return left.updated_at_ms.? > right.updated_at_ms.?;
            }
        }.newer);
        return std.json.Stringify.valueAlloc(a, .{ .sessions = rows.items }, .{ .emit_null_optional_fields = false });
    }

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
        var loaded = try self.loadedSnapshot(arena);
        defer loaded.deinit(arena);
        var config = try self.rt.llmSnapshot();
        defer config.deinit(a);
        for (loaded.items) |root| {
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
        if (self.rt.owner_link) |link| for (try link.liveFn(link.ctx, arena)) |row| {
            if (loaded_ids.contains(row.id) or !journal_mod.sameWorkspace(a, self.rt.io, row.workspace, workspace.path)) continue;
            try loaded_ids.put(arena, row.id, {});
            if (row.archived != archived) continue;
            try rows.append(arena, .{
                .id = row.id,
                .title = row.title,
                .first_prompt = row.first_prompt,
                .updated_at_ms = row.updated_at_ms,
                .status = if (row.busy) "running" else "idle",
                .children = try self.rt.scheduler.sessionRows(arena, row.id, null),
            });
        };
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
