//! The root journal orders child notices against parent requests, including
//! concurrent background work. Parent pointers, not timestamps, define branches.
const std = @import("std");
const Session = @import("../session/session.zig").Session;
const Request = @import("../llm/semantic_request.zig").Request;
const wire = @import("../../core/protocol/semantic.zig");
const Edge = wire.Edge;
const A = std.mem.Allocator;
const S = []const u8;
const Action = enum { start, summary, finish, spawn, returned, cancelled, gap };
const Record = struct {
    action: Action,
    agent: S,
    request_id: ?S = null,
    child: ?S = null,
};

fn write(s: *Session, action: Action, id: ?S, child: ?S) !void {
    const root = s.root();
    const a = root.allocator;
    const record = Record{ .action = action, .agent = if (s == root) "root" else s.id, .request_id = id, .child = child };
    const opts: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    const extra = try std.json.Stringify.valueAlloc(a, .{ .record = record }, opts);
    defer a.free(extra);
    const data = try std.json.Stringify.valueAlloc(a, record, opts);
    _ = try root.event_log.appendEntry(root, .{ .kind = .semantic, .semantic = data }, extra, .leaf);
}

fn recordEvent(s: *Session, action: Action, id: ?S, child: ?S) bool {
    const log = &s.root().event_log;
    if (log.semantic_disabled.load(.acquire)) return false;
    write(s, action, id, child) catch |err| {
        if (!log.semantic_disabled.swap(true, .acq_rel))
            std.log.warn("Semantic request recording disabled: {s}", .{@errorName(err)});
        return false;
    };
    return true;
}

pub fn request(s: *Session, summary: bool) Request {
    return .{ .ctx = s, .session_id = s.id, .begin = begin, .summary = summary };
}

fn begin(ctx: *anyopaque, id: S, summary: bool) bool {
    return recordEvent(@ptrCast(@alignCast(ctx)), if (summary) .summary else .start, id, null);
}

pub fn finish(s: *Session, identity: *const Request) void {
    // A successful call with no per-request identity breaks the chain.
    if (identity.id) |*id| {
        _ = recordEvent(s, .finish, id, null);
    } else {
        _ = recordEvent(s, .gap, null, null);
    }
}

pub fn childEvent(owner: *Session, child: *Session, action: Action) void {
    _ = recordEvent(owner, action, null, child.id);
}

fn eq(x: S, y: S) bool {
    return std.mem.eql(u8, x, y);
}

const Entry = struct {
    row: Record,
    prev: ?*Entry,
    // Set only if a finish has a matching start in its own ancestry.
    started: ?*Entry = null,

    fn previous(self: *Entry, agent: S, turns_only: bool) ?*Entry {
        var cursor = self.prev;
        while (cursor) |e| : (cursor = e.prev) {
            if (!eq(e.row.agent, agent)) continue;
            if (e.row.action == .gap) return null;
            if (e.started) |start| {
                if (!turns_only or start.row.action == .start) return e;
            }
        }
        return null;
    }

    fn latestStart(self: *Entry) ?S {
        var cursor = self.prev;
        while (cursor) |e| : (cursor = e.prev) {
            if (!eq(e.row.agent, self.row.agent)) continue;
            if (e.row.action == .gap) return null;
            if (e.row.action == .start) return e.row.request_id;
        }
        return null;
    }

    fn match(self: *Entry) ?*Entry {
        const id = self.row.request_id orelse return null;
        if (!wire.valid(id)) return null;
        var cursor = self.prev;
        while (cursor) |e| : (cursor = e.prev) {
            if (!eq(e.row.agent, self.row.agent)) continue;
            switch (e.row.action) {
                .gap => return null,
                .start, .summary => {
                    if (eq(e.row.request_id orelse "", id)) return e;
                    if (e.row.action == .start) return null;
                },
                else => {},
            }
        }
        return null;
    }
};

const Fold = struct {
    a: A,
    edges: std.ArrayList(Edge) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    committed: std.StringHashMapUnmanaged(void) = .empty,
    first: std.StringHashMapUnmanaged(S) = .empty,
    last: std.StringHashMapUnmanaged(S) = .empty,

    fn add(f: *Fold, source: ?S, target: ?S, kind: @FieldType(Edge, "type")) !void {
        const src = source orelse return;
        const dst = target orelse return;
        if (eq(src, dst) or !f.committed.contains(src) or !f.committed.contains(dst)) return;
        const key = try f.a.print("{s} {s} {s}", .{ src, dst, @tagName(kind) });
        if ((try f.seen.getOrPut(f.a, key)).found_existing) return;
        try f.edges.append(f.a, .{ .source_request_id = src, .target_request_id = dst, .type = kind });
    }

    fn commit(f: *Fold, entry: *Entry) !void {
        const start = entry.match() orelse return;
        const id = entry.row.request_id.?;
        if ((try f.committed.getOrPut(f.a, id)).found_existing) return;
        entry.started = start;
        const agent = entry.row.agent;
        const prior = start.previous(agent, true);
        if (start.row.action == .summary) {
            if (prior) |turn| try f.add(turn.row.request_id, id, .compaction_attempt);
            return;
        }
        if (!f.first.contains(agent)) try f.first.put(f.a, agent, id);
        try f.last.put(f.a, agent, id);
        if (start.previous(agent, false)) |prev| {
            try f.add(prev.row.request_id, id, if (prev.started.?.row.action == .summary) .compaction else .continuation);
        }

        // A return is claimed at START, never at finish. Failed or abandoned
        // attempts have no commit, so the next success naturally reclaims it.
        const stop = if (prior) |turn| turn.started else null;
        var returns: std.ArrayList(S) = .empty;
        var cursor = start.prev;
        while (cursor) |e| : (cursor = e.prev) {
            if (e == stop) break;
            if (!eq(e.row.agent, agent)) continue;
            if (e.row.action == .gap) break;
            if (e.row.action != .returned) continue;
            const child = e.row.child orelse continue;
            if (e.previous(child, false)) |result| try returns.append(f.a, result.row.request_id.?);
        }
        var it = std.mem.reverseIterator(returns.items);
        while (it.next()) |source| try f.add(source, id, .subagent_return);
    }
};

pub fn exportEdges(a: A, root: *Session) ![]const Edge {
    var entries: std.ArrayList(*Entry) = .empty;
    {
        root.event_log.mutex.lockUncancelable(root.rt.io);
        defer root.event_log.mutex.unlock(root.rt.io);
        var by_id: std.AutoHashMapUnmanaged(u64, ?*Entry) = .empty;
        for (root.event_log.journal.nodes.items) |node| {
            var tip: ?*Entry = if (node.parent) |id| by_id.get(id) orelse null else null;
            if (node.semantic) |raw| {
                const row = std.json.parseFromSliceLeaky(Record, a, raw, .{ .allocate = .alloc_always, .ignore_unknown_fields = true }) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => {
                        try by_id.put(a, node.id, null);
                        continue;
                    },
                };
                const entry = try a.create(Entry);
                entry.* = .{ .row = row, .prev = tip };
                try entries.append(a, entry);
                tip = entry;
            } else if (node.kind == .semantic) tip = null;
            try by_id.put(a, node.id, tip);
        }
    }
    var f = Fold{ .a = a };
    for (entries.items) |e| if (e.row.action == .finish) try f.commit(e);
    for (entries.items) |e| {
        if (e.row.action == .spawn) try f.add(e.latestStart(), f.first.get(e.row.child orelse continue), .subagent_call);
    }
    for (entries.items) |e| {
        if (e.row.action == .cancelled) try f.add(e.latestStart(), f.last.get(e.row.child orelse continue), .subagent_cancel);
    }
    return f.edges.items;
}
