const std = @import("std");
const frames = @import("../protocol/frames.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Session = @import("session.zig").Session;
const SessionMeta = @import("store.zig").SessionMeta;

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
        var meta = self.rt.store.readMeta(id) catch return null;
        defer meta.deinit(self.rt.allocator);
        const parent: ?*Session = if (meta.parent_id) |pid| self.getLocked(pid, depth + 1) else null;
        const s = Session.load(self.rt, &meta, parent) catch return null;
        self.sessions.append(self.rt.allocator, s) catch {
            s.destroy();
            return null;
        };
        return s;
    }

    /// Creates a root session. `id` defaults to a timestamp-based id.
    pub fn create(self: *SessionManager, id_opt: ?[]const u8, title: []const u8, mode: frames.PermissionMode) !*Session {
        const now = self.rt.nowMs();
        var id_buf: [64]u8 = undefined;
        const id = id_opt orelse try std.fmt.bufPrint(&id_buf, "sess-{x}", .{@as(u64, @intCast(@max(now, 1)))});
        if (!frames.isValidSessionId(id)) return error.InvalidSessionId;

        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        if (self.findLocked(id) != null or self.rt.store.exists(id)) return error.SessionExists;
        const s = try Session.create(self.rt, .{ .id = id, .title = title, .mode = mode, .created_at_ms = now });
        errdefer s.destroy();
        try self.sessions.append(self.rt.allocator, s);
        return s;
    }

    /// Creates a subagent session under `parent`.
    pub fn createChild(self: *SessionManager, parent: *Session, title: []const u8) !*Session {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        const n = self.next_child;
        self.next_child += 1;
        var id_buf: [64]u8 = undefined;
        const base = parent.root().id;
        const id = try std.fmt.bufPrint(&id_buf, "{s}-sub{x}{d}", .{ base[0..@min(base.len, 40)], @as(u64, @intCast(@max(self.rt.nowMs(), 1))) & 0xffff, n });
        const s = try Session.create(self.rt, .{
            .id = id,
            .title = title,
            .parent = parent,
            .mode = parent.policy().getMode(),
            .created_at_ms = self.rt.nowMs(),
        });
        errdefer s.destroy();
        try self.sessions.append(self.rt.allocator, s);
        return s;
    }

    /// Resolves "latest": the most recently updated root session, creating a
    /// default one when none exists.
    pub fn latest(self: *SessionManager) !*Session {
        var best_id: ?[]u8 = null;
        defer if (best_id) |b| self.rt.allocator.free(b);
        {
            var list = try self.rt.store.listSessions();
            defer {
                for (list.items) |*m| m.deinit(self.rt.allocator);
                list.deinit(self.rt.allocator);
            }
            var best_ts: i64 = std.math.minInt(i64);
            for (list.items) |m| {
                if (m.parent_id != null) continue;
                if (m.updated_at_ms > best_ts) {
                    best_ts = m.updated_at_ms;
                    if (best_id) |b| self.rt.allocator.free(b);
                    best_id = try self.rt.allocator.dupe(u8, m.id);
                }
            }
        }
        if (best_id) |id| {
            if (self.get(id)) |s| return s;
        }
        return self.get("sess-default") orelse self.create("sess-default", "Default PTC Session", .ask);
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
            s.cancel.trigger();
            s.shell_cancel.cancel();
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

    pub fn listJson(self: *SessionManager, attached: ?*Session) ![]u8 {
        const a = self.rt.allocator;
        var list = try self.rt.store.listSessions();
        defer {
            for (list.items) |*m| m.deinit(a);
            list.deinit(a);
        }
        std.mem.sort(SessionMeta, list.items, {}, struct {
            fn lt(_: void, x: SessionMeta, y: SessionMeta) bool {
                return x.updated_at_ms > y.updated_at_ms;
            }
        }.lt);
        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try aw.writer.writeAll("{\"sessions\":[");
        var first = true;
        for (list.items) |m| {
            if (m.parent_id != null) continue;
            if (!first) try aw.writer.writeByte(',');
            first = false;
            var o = try frames.JsonObject.init(a);
            defer o.deinit();
            try o.str("id", m.id);
            try o.str("title", m.title);
            try o.str("mode", m.mode.toString());
            try o.int("event_count", @intCast(m.event_count));
            try o.int("updated_at_ms", m.updated_at_ms);
            try o.boolean("attached", if (attached) |s| std.mem.eql(u8, s.id, m.id) else false);
            const obj = try o.finish();
            defer a.free(obj);
            try aw.writer.writeAll(obj);
        }
        try aw.writer.writeAll("]}");
        return aw.toOwnedSlice();
    }
};
