//! Shared workspace-local selector rules for session management, scheduling
//! and direct messages. The caller supplies a scratch arena.
const std = @import("std");
const rt_mod = @import("../runtime.zig");
const Session = @import("session.zig").Session;
const journal = @import("journal.zig");
const store = @import("store.zig");
const Allocator = std.mem.Allocator;
const S = []const u8;
const eq = std.mem.eql;

const Entry = struct { title: S, loaded: ?*Session, archived: bool };
const Catalog = std.StringArrayHashMapUnmanaged(Entry);

/// Include in-memory roots without a journal. Prefer their current title and
/// archive flag over the on-disk index. Never load a foreign workspace here.
pub fn catalog(a: Allocator, rt: *rt_mod.Runtime, ws: *rt_mod.Workspace, live_only: bool) !Catalog {
    var roots: Catalog = .empty;
    if (!live_only) {
        var index = try rt.store.indexSnapshot();
        defer store.freeIndexList(rt.allocator, &index);
        for (index.items) |row| {
            if (!journal.sameWorkspace(a, rt.io, ws.path, row.workspace)) continue;
            try roots.put(a, try a.dupe(u8, row.id), .{ .title = try a.dupe(u8, row.title), .loaded = null, .archived = row.archived });
        }
    }
    for (try rt.sessions.loadedSnapshot(a)) |s| {
        if (s.parent != null or s.workspace != ws) continue;
        const title = try s.titleDup();
        defer s.allocator.free(title);
        try roots.put(a, s.id, .{ .title = try a.dupe(u8, title), .loaded = s, .archived = s.archived.load(.acquire) });
    }
    return roots;
}

fn liveSelector(a: Allocator, id: S) !S {
    const buf = try a.alloc(u8, id.len);
    var n: usize = 0;
    for (id) |c| {
        if (c == '-') continue;
        buf[n] = std.ascii.toLower(c);
        n += 1;
    }
    return buf[0..n];
}

pub fn resolve(a: Allocator, rt: *rt_mod.Runtime, ws: *rt_mod.Workspace, raw: S, live_only: bool) !*Session {
    const exact = std.mem.startsWith(u8, raw, "session:");
    const selector = std.mem.trim(u8, if (exact) raw["session:".len..] else raw, " \t\r\n");
    if (selector.len == 0) return error.UnknownSession;
    const roots = try catalog(a, rt, ws, live_only);
    const unknown = if (live_only) error.UnknownActiveSession else error.UnknownSession;
    const index = roots.getIndex(selector) orelse blk: {
        if (exact) return unknown;
        var found: ?usize = null;
        var named: ?usize = null;
        var multiple = false;
        const suffix = try liveSelector(a, selector);
        for (roots.keys(), roots.values(), 0..) |id, row, i| {
            if (row.archived) continue;
            if (eq(u8, row.title, selector)) {
                if (named != null) return error.AmbiguousSession;
                named = i;
                continue;
            }
            const matches_id = if (row.loaded != null)
                suffix.len > 0 and std.mem.endsWith(u8, try liveSelector(a, id), suffix)
            else
                std.mem.startsWith(u8, id, selector);
            if (matches_id) {
                multiple = found != null;
                found = i;
            }
        }
        if (named) |index| break :blk index;
        if (multiple) return error.AmbiguousSession;
        break :blk found orelse return unknown;
    };
    const row = roots.values()[index];
    if (row.archived) return error.SessionArchived;
    const id = roots.keys()[index];
    const s = row.loaded orelse rt.sessions.get(id) orelse return error.SessionUnavailable;
    if (s.workspace != ws or s.parent != null or !eq(u8, s.id, id)) return error.UnknownSession;
    if (s.archived.load(.acquire)) return error.SessionArchived;
    return s;
}
