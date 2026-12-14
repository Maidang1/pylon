//! Family membership comes from the scheduler, never a global name search.
//! Snapshots own their strings. Transcript I/O happens after releasing the scheduler.
const std = @import("std");
const history = @import("history.zig");
const messaging = @import("messaging.zig");
const messages = @import("../../session/messages.zig");
const journal = @import("../../session/journal.zig");
const Session = @import("../../session/session.zig").Session;
const schedulerFor = @import("runtime_scheduler.zig").forRuntime;
const frames = @import("../../../core/protocol/frames.zig");
const Allocator = std.mem.Allocator;
const S = []const u8;
const eq = std.mem.eql;

pub const Role = enum { parent, sibling, child };
pub const Member = struct {
    session_id: S,
    name: S,
    role: ?Role,
    session: ?*Session = null,
    parent_id: ?S = null,
    task_id: ?S = null,
    task: S = "",
    status: S = "",
    answer: S = "",
    duration_ms: ?i64 = null,
    updated_at: ?i64 = null,
    queued: usize = 0,
    delegated: bool = false,
    replied_since_task: ?bool = null,
    progress_note: ?S = null,
    progress_note_at_ms: ?i64 = null,
    saved: ?history.TreeNode = null,

    pub fn matches(m: Member, selector: S) bool {
        return eq(u8, m.name, selector) or eq(u8, m.session_id, selector) or eq(u8, m.task_id orelse "", selector);
    }

    fn transcript(m: Member, a: Allocator, caller: *Session, window: messages.Window) !messages.Observation {
        if (m.session) |s| {
            s.event_log.mutex.lockUncancelable(s.rt.io);
            defer s.event_log.mutex.unlock(s.rt.io);
            return messages.observe(a, &s.event_log.journal, window);
        }
        // A read must neither claim a task nor open/repair a passive session.
        const parent = m.parent_id orelse return error.UnknownTask;
        const path = try caller.rt.store.childFile(parent, m.session_id);
        defer caller.allocator.free(path);
        var j = try journal.Journal.init(caller.allocator, caller.rt.io, path);
        defer j.deinit();
        var loaded = try history.readIndex(&j);
        defer loaded.header.deinit(caller.allocator);
        defer loaded.meta.deinit(caller.allocator);
        if (!eq(u8, loaded.header.id, m.session_id) or !eq(u8, loaded.header.parent_id orelse "", parent)) return error.InvalidChildJournal;
        return messages.observe(a, &j, window);
    }

    pub fn summary(m: Member, caller: *Session, count: usize) Summary {
        var row: Summary = .{
            .sessionId = m.session_id,
            .sessionName = m.name,
            .runtimeKind = if (m.parent_id != null) "subagent" else "top-level",
            .relationship = m.role,
            .isCurrent = m.role == null,
            .cwd = caller.workspace.path,
            .parentSessionId = m.parent_id,
            .rlmChildId = m.task_id,
            .messageCount = count,
            .queuedCount = m.queued,
            .progressNote = m.progress_note,
            .progressNoteAtMs = m.progress_note_at_ms,
        };
        if (eq(u8, m.status, "failed")) {
            row.lastError = messages.prefix(m.answer, 800);
            row.lastErrorAt = m.updated_at;
        }
        const s = m.session orelse {
            row.firstMessage = messages.prefix(m.task, 240);
            return row;
        };
        const state = liveState(s);
        row.activeSessionId = s.id;
        row.parentActiveSessionId = m.parent_id;
        row.attachedClients = state.clients;
        row.queuedCount += state.queued;
        row.isSessionActive = state.busy or eq(u8, m.status, "queued");
        row.status = if (row.isSessionActive or m.delegated) "running" else "idle";
        row.isStreaming = eq(u8, state.activity, "model") or eq(u8, state.activity, "tool");
        row.isCompacting = eq(u8, state.activity, "compacting");
        row.activity = if (eq(u8, m.status, "queued")) "busy" else state.activity;
        row.contextTokens = s.usageSnapshot().last_input;
        row.contextWindow = state.window;
        return row;
    }

    pub fn subagent(m: Member, a: Allocator, caller: *Session) !Subagent {
        const task_id = m.task_id orelse return error.UnknownTask;
        const state = if (m.session) |s| liveState(s) else null;
        return .{
            .id = task_id,
            .rlm_child_id = task_id,
            .session_id = m.session_id,
            .active_session_id = if (m.session != null) m.session_id else null,
            .session_name = m.name,
            .session_dir = if (m.session) |s| s.artifact_dir else try std.fs.path.join(a, &.{ caller.rt.store.home_dir, "session-artifacts", m.session_id }),
            .status = if (eq(u8, m.status, "done")) "completed" else if (eq(u8, m.status, "killed")) "cancelled" else if (eq(u8, m.status, "running") or eq(u8, m.status, "queued")) "running" else "error",
            .activity = if (state) |live| if (eq(u8, m.status, "queued")) "busy" else live.activity else null,
            .duration_ms = m.duration_ms,
            .tool_use_count = if (m.session) |s| s.child_tool_uses.load(.monotonic) else m.saved.?.tool_uses,
            .replied_since_task = m.replied_since_task,
            .answer_preview = if (m.answer.len != 0) messages.prefix(m.answer, 240) else null,
            .last_activity_at = m.updated_at,
            .progress_note = m.progress_note,
            .progress_note_at_ms = m.progress_note_at_ms,
        };
    }
};

pub const Subagent = struct {
    id: S,
    rlm_child_id: S,
    session_id: S,
    session_name: S,
    session_dir: S,
    active_session_id: ?S,
    status: S,
    activity: ?S = null,
    tool_use_count: ?u64 = null,
    duration_ms: ?i64 = null,
    answer_preview: ?S = null,
    last_activity_at: ?i64 = null,
    progress_note: ?S = null,
    progress_note_at_ms: ?i64 = null,
    label: ?S = null,
    replied_since_task: ?bool = null,
    activity_stale_ms: ?i64 = null,
};

const Summary = struct {
    activeSessionId: ?S = null,
    sessionId: S,
    sessionName: S,
    runtimeKind: S,
    relationship: ?Role,
    status: S = "inactive",
    activity: ?S = null,
    isCurrent: bool,
    isSessionActive: bool = false,
    isStreaming: bool = false,
    isCompacting: bool = false,
    attachedClients: usize = 0,
    messageCount: usize,
    queuedCount: usize,
    cwd: S,
    parentActiveSessionId: ?S = null,
    parentSessionId: ?S = null,
    rlmChildId: ?S = null,
    firstMessage: ?S = null,
    progressNote: ?S = null,
    progressNoteAtMs: ?i64 = null,
    lastError: ?S = null,
    lastErrorAt: ?i64 = null,
    contextTokens: ?u64 = null,
    contextWindow: ?u64 = null,
};

pub fn liveState(s: *Session) struct { activity: S, busy: bool, queued: usize, clients: usize, window: ?u64 } {
    s.mutex.lockUncancelable(s.rt.io);
    defer s.mutex.unlock(s.rt.io);
    // Use the same budget as the model loop. Observing a session must not
    // refresh OAuth credentials or send a model discovery request.
    const window = if (s.child_provider != null and s.context.model_override != null)
        @import("../../llm/context_limits.zig").limits(.{
            .provider = s.child_provider.?,
            .model = s.context.model_override.?,
            .api_key = "",
            .base_url = "",
        }, s.rt.paths.environ_map).window
    else
        null;
    return .{
        .activity = if (s.turn.busy) @tagName(s.turn.phase.load(.acquire)) else if (s.questions.clients > 0) "user" else "idle",
        .busy = s.turn.busy,
        .queued = s.turn.steering.items.items.len,
        .clients = s.questions.clients,
        .window = window,
    };
}

fn suffixMatches(id: S, target: S) bool {
    var i = id.len;
    var n = target.len;
    var matched = false;
    while (n != 0) {
        n -= 1;
        if (target[n] == '-') continue;
        while (i > 0 and id[i - 1] == '-') i -= 1;
        if (i == 0 or std.ascii.toLower(id[i - 1]) != std.ascii.toLower(target[n])) return false;
        i -= 1;
        matched = true;
    }
    return matched;
}

pub fn select(rows: []const Member, role: ?Role, target: S, suffix: bool) !Member {
    var match: ?Member = null;
    for (rows) |m| {
        if (role != null and role != m.role) continue;
        if (eq(u8, target, m.session_id) or (m.task_id != null and eq(u8, target, m.task_id.?))) return m;
    }
    for (rows) |m| {
        if (role != null and role != m.role) continue;
        if (role != .parent and !(eq(u8, m.name, target) or (suffix and suffixMatches(m.session_id, target)))) continue;
        if (match != null) return error.AmbiguousSession;
        match = m;
    }
    return match orelse error.UnknownFamilyMember;
}

pub fn observe(caller: *Session, target: ?S, limit: i64, width: i64) ![]u8 {
    if (limit < 0 or limit > 50 or width < 80 or width > 2000) return error.InvalidPreviewBounds;
    var arena = std.heap.ArenaAllocator.init(caller.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try schedulerFor(caller.rt).familySnapshot(a, caller);
    if (target) |id| {
        const m = try select(rows, null, id, true);
        const log = try m.transcript(a, caller, .{ .limit = @intCast(limit), .width = @intCast(width) });
        const agent = m.summary(caller, log.total);
        if (limit == 0) return std.json.Stringify.valueAlloc(caller.allocator, .{ .agent = agent }, .{});
        return std.json.Stringify.valueAlloc(caller.allocator, .{
            .agent = agent,
            .messages = log.messages,
            .limit = limit,
            .maxChars = width,
            .truncated = log.total > log.messages.len,
        }, .{});
    }
    var agents: std.ArrayList(Summary) = .empty;
    var current: ?Summary = null;
    for (rows) |m| {
        const log = try m.transcript(a, caller, .{});
        const row = m.summary(caller, log.total);
        if (m.role == null) current = row else try agents.append(a, row);
    }
    return std.json.Stringify.valueAlloc(caller.allocator, .{ .current = current orelse return error.UnknownSession, .agents = agents.items }, .{});
}

pub fn list(caller: *Session) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(caller.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var entries: std.ArrayList(Subagent) = .empty;
    for (try schedulerFor(caller.rt).familySnapshot(a, caller)) |m| {
        if (m.role != .child) continue;
        try entries.append(a, try m.subagent(a, caller));
    }
    return std.json.Stringify.valueAlloc(caller.allocator, .{ .subagents = entries.items }, .{});
}

pub fn sessionMessages(caller: *Session, target: ?S, args: std.json.ObjectMap) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(caller.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try schedulerFor(caller.rt).familySnapshot(a, caller);
    const member = if (target) |id| try select(rows, null, id, true) else rows[0];
    const roles = try std.json.parseFromValueLeaky([]const S, a, args.get("roles") orelse return error.MissingArgument, .{});
    const limit = frames.getIntField(args, "limit") orelse 10;
    if (limit < 0) return error.InvalidLimit;
    const result = try member.transcript(a, caller, .{
        .roles = roles,
        .start = frames.getIntField(args, "start") orelse -10,
        .limit = @intCast(limit),
    });
    return std.json.Stringify.valueAlloc(caller.allocator, .{ .messages = result.messages, .total = result.total }, .{});
}

const Receipt = struct {
    id: S,
    source: S = "agent_message",
    target: struct { sessionId: S, sessionName: S, activeSessionId: S },
    message: S,
    deliveryStatus: S,
    deliveredAt: ?i64,
    queuedAt: ?i64,
    deliveryMode: S = "steer",
    receiverRole: Role,
};

fn deliver(a: Allocator, caller: *Session, m: Member, message: S) !Receipt {
    const role = m.role orelse return error.CannotMessageSelf;
    const scheduler = schedulerFor(caller.rt);
    const now = caller.rt.nowMs();
    var bytes: [16]u8 = undefined;
    caller.rt.io.random(&bytes);
    const id = try a.dupe(u8, &std.fmt.bytesToHex(bytes, .lower));
    const delivered = try scheduler.deliverFamily(caller, m, id, message);
    return .{
        .id = id,
        .message = message,
        .receiverRole = role,
        .target = .{ .sessionId = m.session_id, .sessionName = m.name, .activeSessionId = m.session_id },
        .deliveryStatus = if (delivered) "delivered" else "queued",
        .deliveredAt = if (delivered) now else null,
        .queuedAt = if (delivered) null else now,
    };
}

pub fn send(caller: *Session, args: std.json.ObjectMap) ![]u8 {
    if (args.contains("from") or args.contains("sender")) return error.InvalidSender;
    const message = try messaging.normalize(frames.getStringField(args, "message") orelse return error.MissingMessage);
    var arena = std.heap.ArenaAllocator.init(caller.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try schedulerFor(caller.rt).familySnapshot(a, caller);
    if (frames.getStringField(args, "target")) |target| {
        if (!eq(u8, target, "all") or args.contains("receiver_role") or args.contains("receiver_name")) return error.InvalidTarget;
        var out: std.Io.Writer.Allocating = .init(caller.allocator);
        errdefer out.deinit();
        try out.writer.writeAll("{\"receipts\":[");
        var first = true;
        for (rows) |m| {
            if (m.role == null) continue;
            if (!first) try out.writer.writeByte(',');
            first = false;
            if (deliver(a, caller, m, message)) |receipt| {
                try std.json.Stringify.value(receipt, .{}, &out.writer);
            } else |err| {
                try std.json.Stringify.value(.{ .target = m.session_id, .@"error" = @errorName(err) }, .{}, &out.writer);
            }
        }
        try out.writer.writeAll("]}");
        return out.toOwnedSlice();
    }
    const name = frames.getStringField(args, "receiver_name");
    const role = std.meta.stringToEnum(Role, frames.getStringField(args, "receiver_role") orelse return error.InvalidRole) orelse return error.InvalidRole;
    const selector = std.mem.trim(u8, name orelse "", " \r\n\t");
    if (role == .parent and name != null) return error.InvalidReceiverName;
    if (role != .parent and selector.len == 0) return error.InvalidReceiverName;
    const receipt = try deliver(a, caller, try select(rows, role, selector, false), message);
    return std.json.Stringify.valueAlloc(caller.allocator, receipt, .{});
}
