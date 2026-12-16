//! Explicit session addressing is separate from tree-local task handles.
//! Resolving a sender never creates a session or switches a client's attachment.
const std = @import("std");
const rt_mod = @import("../../runtime.zig");
const Session = @import("../../session/session.zig").Session;
const journal = @import("../../session/journal.zig");
const store = @import("../../session/store.zig");
const inbox = @import("inbox.zig");
const steering = @import("../steering.zig");
pub const Receipt = @FieldType(@import("../../../core/protocol/events.zig").Event, "rlm.sent");
const Allocator = std.mem.Allocator;
const S = []const u8;
const eq = std.mem.eql;

pub const Agent = struct {
    id: S,
    session_id: S,
    relationship: S,
    name: ?S = null,
    loaded: ?bool = null,
    status: ?S = null,
    activity: ?S = null,
    queued_count: ?usize = null,
    progress_note: ?S = null,
    progress_note_at_ms: ?i64 = null,
};

const selectors = @import("../../session/selectors.zig");

pub fn listExternal(a: Allocator, caller: *Session, out: *std.ArrayList(Agent), include_status: bool) !void {
    if (caller.parent != null) return error.RootSessionRequired;
    const roots = try selectors.catalog(a, caller.rt, caller.workspace, false);
    for (roots.keys(), roots.values()) |id, row| {
        if (row.archived or eq(u8, id, caller.id)) continue;
        const state = if (include_status and row.loaded != null) @import("family.zig").liveState(row.loaded.?) else null;
        const remote = if (include_status and row.remote) remoteState(a, caller.rt, id) else null;
        try out.append(a, .{
            .id = try std.fmt.allocPrint(a, "session:{s}", .{id}),
            .session_id = id,
            .name = row.title,
            .relationship = "external",
            .loaded = row.loaded != null or row.remote,
            .status = if (state) |s| (if (s.busy) "running" else "idle") else if (remote) |r| (if (r.busy) "running" else "idle") else if (include_status) "inactive" else null,
            .activity = if (state) |s| s.activity else if (remote) |r| r.activity else null,
            .queued_count = if (state) |s| s.queued else if (remote) |r| r.queued else null,
        });
    }
}

fn remoteState(a: Allocator, rt: *rt_mod.Runtime, id: S) ?@import("../../session/ownership.zig").LiveRoot {
    const link = rt.owner_link orelse return null;
    for (link.liveFn(link.ctx, a) catch return null) |row| {
        if (eq(u8, row.id, id)) return row;
    }
    return null;
}

pub fn validateTarget(raw: S) !S {
    const target = std.mem.trim(u8, raw, " \r\n\t");
    if (target.len == 0) return error.EmptyTarget;
    if (eq(u8, target, "*") or std.ascii.eqlIgnoreCase(target, "all") or std.ascii.eqlIgnoreCase(target, "broadcast")) return error.BroadcastNotSupported;
    return target;
}

pub fn isFamilySelector(id: S) bool {
    if (eq(u8, id, "parent") or std.mem.startsWith(u8, id, "child:")) return true;
    if (!std.mem.startsWith(u8, id, "rlm-") or id.len == 4) return false;
    for (id[4..]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

pub fn normalize(raw: S) !S {
    const text = std.mem.trim(u8, raw, " \r\n\t");
    if (text.len == 0) return error.EmptyMessage;
    if (try std.unicode.utf8CountCodepoints(text) > 16_384) return error.MessageTooLong;
    return text;
}

const resolve = selectors.resolve;

/// A CLI --from must resolve to a live identity. The kernel always supplies
/// its own Session pointer, never a sender supplied by the model.
pub fn fromClient(a: Allocator, rt: *rt_mod.Runtime, ws: *rt_mod.Workspace, client_id: u64, from: ?S, parent_session_id: ?S, target: S, body: S, lane: inbox.Lane) !Receipt {
    const source = if (from) |selector| try resolve(a, rt, ws, selector, true) else null;
    const selector = try validateTarget(target);
    if (parent_session_id != null and !std.mem.startsWith(u8, selector, "child:")) return error.InvalidChildTarget;
    if (isFamilySelector(selector)) {
        const root = source orelse return error.MissingSender;
        const scheduler = @import("runtime_scheduler.zig").forRuntime(rt);
        const owner = if (parent_session_id) |id| try scheduler.clientReplyOwner(root, id) else root;
        var bytes: [16]u8 = undefined;
        rt.io.random(&bytes);
        const id = try a.dupe(u8, &std.fmt.bytesToHex(bytes, .lower));
        const child = try scheduler.sendFromOwner(owner, selector, try normalize(body));
        return .{
            .id = id,
            .session_id = child,
            .sender_session_id = owner.id,
            .delivery = "queued",
            .delivery_status = "queued",
            .delivery_mode = "follow_up",
            .arrived_at_ms = rt.nowMs(),
        };
    }
    const client = try std.fmt.allocPrint(a, "client:{d}", .{client_id});
    return send(a, rt, ws, source, client, target, body, lane);
}

pub fn send(a: Allocator, rt: *rt_mod.Runtime, ws: *rt_mod.Workspace, source: ?*Session, client: ?S, target: S, body: S, lane: inbox.Lane) !Receipt {
    if (source) |s| {
        if (s.parent != null or s.workspace != ws) return error.RootSessionRequired;
        if (s.archived.load(.acquire)) return error.SessionArchived;
    }
    const message = try normalize(body);
    const selector = try validateTarget(target);
    // A root this worker does not serve gets the mail through its own worker.
    const remote: ?S = if (rt.owner_link != null) blk: {
        const match = try selectors.resolveRow(a, rt, ws, selector, false);
        break :blk if (match.loaded == null) match.id else null;
    } else null;
    const recipient = if (remote == null) try resolve(a, rt, ws, selector, false) else null;
    if (source) |s| if (recipient == s or (remote != null and eq(u8, remote.?, s.id))) return error.CannotMessageSelf;
    const sender_id = if (source) |s| s.id else client.?;
    const title = if (source) |s| try s.titleDup() else null;
    defer if (title) |name| rt.allocator.free(name);
    const name = if (title) |t| if (t.len > 0) t else sender_id else sender_id;
    var bytes: [16]u8 = undefined;
    rt.io.random(&bytes);
    const hex = std.fmt.bytesToHex(bytes, .lower);
    const id = try a.dupe(u8, &hex);
    const now = rt.nowMs();
    const row: inbox.Message = .{
        .id = id,
        .sender = name,
        .sender_session_id = sender_id,
        .sender_kind = if (source == null) "client" else "external",
        .arrived_at_ms = @intCast(now),
        .message = message,
    };
    if (remote) |root| {
        if (source) |s| if (s.isCancelled()) return error.Interrupted;
        return deliverRemote(rt, a, root, row, lane);
    }
    return deliver(recipient.?, if (client == null) source else null, row, lane);
}

/// Hands mail to the worker process serving `root`, which commits it and
/// wakes the root like `deliver` (see `DaemonServer.deliverFromWorker`).
pub fn deliverRemote(rt: *rt_mod.Runtime, a: Allocator, root: S, row: inbox.Message, lane: inbox.Lane) !Receipt {
    const link = rt.owner_link orelse return error.SessionUnavailable;
    const line = try std.json.Stringify.valueAlloc(a, .{ .type = "_sv.deliver", .session_id = root, .row = row, .lane = @tagName(lane) }, .{});
    const payload = link.commandFn(link.ctx, a, line, "rlm.sent") catch |err| {
        if (err == error.CommandFailed) return error.SessionUnavailable;
        return err;
    };
    return std.json.parseFromValueLeaky(Receipt, a, payload, .{ .ignore_unknown_fields = true });
}

/// Both outbound sends and inbound worker deliveries commit the unread
/// row and its wake together before reporting a receipt.
pub fn deliver(recipient: *Session, caller: ?*Session, row: inbox.Message, lane: inbox.Lane) !Receipt {
    try recipient.ensureDurable();
    recipient.updateIndex();
    var mail = row;
    mail.wake = lane;
    try inbox.append(recipient, caller, mail);
    var receipt: Receipt = .{
        .id = row.id,
        .session_id = recipient.id,
        .sender_session_id = row.sender_session_id,
        .delivery = "inbox",
        .delivery_mode = @tagName(lane),
        .delivery_status = "queued",
        .arrived_at_ms = @intCast(row.arrived_at_ms),
    };
    const delivery = steering.wakeInbox(recipient, lane) catch |err| {
        receipt.wake_error = @errorName(err);
        return receipt;
    };
    if (delivery == .started) receipt.delivery_status = "delivered";
    return receipt;
}

pub fn restore(rt: *rt_mod.Runtime, ws: *rt_mod.Workspace) !void {
    if (rt.paths.temporary_state != null or ws.inbox_restored.swap(true, .acq_rel)) return;
    errdefer ws.inbox_restored.store(false, .release);
    var index = try rt.store.indexSnapshot();
    defer store.freeIndexList(rt.allocator, &index);
    for (index.items) |row| {
        if (row.archived or !journal.sameWorkspace(rt.allocator, rt.io, ws.path, row.workspace)) continue;
        if (rt.owner_link) |link| {
            // The worker that owns the root wakes it (see restoreRoot).
            if (hasPending(rt, row.id)) link.ensureFn(link.ctx, row.id);
            continue;
        }
        restoreOne(rt, ws, row.id) catch |err|
            std.log.warn("Could not restore agent messages for {s}: {s}", .{ row.id, @errorName(err) });
    }
}

fn hasPending(rt: *rt_mod.Runtime, id: S) bool {
    var arena = std.heap.ArenaAllocator.init(rt.allocator);
    defer arena.deinit();
    const path = std.fs.path.join(arena.allocator(), &.{ rt.store.home_dir, "session-artifacts", id, "inbox.json" }) catch return false;
    const lanes = inbox.pending(arena.allocator(), rt.io, path) catch return false;
    return lanes.count() != 0;
}

/// Wakes unread inbox lanes of a root this worker just became the writer of.
pub fn restoreRoot(rt: *rt_mod.Runtime, id: S) void {
    if (rt.paths.temporary_state != null or !hasPending(rt, id)) return;
    const s = rt.sessions.get(id) orelse return;
    restoreOne(rt, s.workspace, id) catch |err|
        std.log.warn("Could not restore agent messages for {s}: {s}", .{ id, @errorName(err) });
}

fn restoreOne(rt: *rt_mod.Runtime, ws: *rt_mod.Workspace, id: S) !void {
    var arena = std.heap.ArenaAllocator.init(rt.allocator);
    defer arena.deinit();
    const path = try std.fs.path.join(arena.allocator(), &.{ rt.store.home_dir, "session-artifacts", id, "inbox.json" });
    const lanes = try inbox.pending(arena.allocator(), rt.io, path);
    if (lanes.count() == 0) return;
    const s = rt.sessions.get(id) orelse return error.SessionUnavailable;
    if (s.workspace != ws or s.parent != null or s.archived.load(.acquire)) return error.SessionUnavailable;
    inline for (.{ inbox.Lane.steer, inbox.Lane.follow_up }) |lane| {
        if (lanes.contains(lane)) _ = try steering.wakeInbox(s, lane);
    }
}
