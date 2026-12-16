//! One stdio worker controls one Pylon root. Closing the worker must never
//! shut down the shared daemon or another project's kernel.
const std = @import("std");
const core = @import("../shared/client.zig");
const daemon = @import("daemon.zig");
const messages = @import("messages.zig");
const transcript = @import("transcript.zig");
const queue = @import("queue.zig");
const launch = @import("../../core/protocol/launch.zig");
const fs = @import("../../core/fs.zig");
const S = []const u8;
const V = core.Value;
const A = std.mem.Allocator;
const text = core.text;
const field = core.field;
const eq = core.eq;

pub const Method = enum {
    create,
    attach,
    detach,
    update_snapshot,
    kill,
    shutdown,
};

pub const Worker = struct {
    artifacts: S = "",
    generation: S = "",
    clients: std.ArrayList(struct { id: S, token: S }) = .empty,
    saved: bool = false,
    lock: ?std.Io.File = null,
    io: ?std.Io = null,

    fn retain(self: *Worker, a: A, id: S, token: S) !void {
        for (self.clients.items) |client| {
            if (eq(client.id, id) and eq(client.token, token)) return;
        }
        try self.clients.append(a, .{ .id = try a.dupe(u8, id), .token = try a.dupe(u8, token) });
    }

    fn release(self: *Worker, id: S, token: S) void {
        for (self.clients.items, 0..) |client, i| {
            if (eq(client.id, id) and eq(client.token, token)) {
                _ = self.clients.swapRemove(i);
                return;
            }
        }
    }

    fn clientCount(self: *const Worker) usize {
        var count: usize = 0;
        for (self.clients.items, 0..) |client, i| {
            for (self.clients.items[0..i]) |previous| {
                if (eq(client.id, previous.id)) break;
            } else count += 1;
        }
        return count;
    }

    pub fn takeLease(self: *Worker, prior: *Worker) void {
        self.lock = prior.lock;
        self.io = prior.io;
        prior.lock = null;
    }
    pub fn deinit(self: *Worker) void {
        if (self.lock) |file| file.close(self.io.?);
        self.lock = null;
    }
};

pub fn owner(p: V) S {
    return if (field(p, "clientId") == .string) text(p, "clientId") else "anonymous";
}

pub fn handle(b: anytype, p: V, method: Method) !void {
    if (method == .create) return create(b, p);
    if (b.session == null and b.initial == null and field(p, "activeSessionId") == .null) {
        if (method == .shutdown) {
            b.closed = true;
            return b.ok();
        }
        if (method == .kill or method == .detach) return b.fail("No attached worker session");
    }
    try daemon.select(b, p);
    switch (method) {
        .create => unreachable,
        .attach => try attach(b, p),
        .detach => try detach(b, p),
        .update_snapshot => try snapshot(b),
        .kill, .shutdown => try close(b, p, method),
    }
}

fn durable(b: anytype) !void {
    try b.conn.sendCommand(.{ .@"session.paths" = .{ .durable = true } });
    _ = try b.wait("session.paths_result");
}

// Bind only this controller to the chosen store. The already-open
// connection remains valid until replace() has hydrated the new root.
fn initializeStore(b: anytype, temporary: bool, directory: S) !void {
    if (!temporary and directory.len == 0) return b.initialize();
    const ctx = b.ctx;
    const original = ctx.*;
    const socket_ctx = b.conn.ctx;
    const old_socket = socket_ctx.*;
    const env = try b.persistent.create(std.process.Environ.Map);
    env.* = try ctx.env.clone(b.persistent);
    ctx.env = env;
    ctx.paths.environ_map = env;
    errdefer {
        if (b.private) |*instance| instance.stop(ctx.io);
        b.private = null;
        const detail = ctx.last_error;
        ctx.* = original;
        ctx.last_error = detail;
        socket_ctx.* = old_socket;
    }
    if (temporary) {
        var local = ctx.*;
        local.allocator = b.persistent;
        b.private = try @import("../shared/private_daemon.zig").Instance.start(&local);
        ctx.paths.socket = local.paths.socket;
        ctx.private_daemon = true;
        ctx.no_session = true;
    } else {
        const dir = try std.fs.path.resolve(b.persistent, &.{ ctx.paths.workspace, directory });
        try std.Io.Dir.cwd().createDirPath(ctx.io, dir);
        ctx.session_dir = dir;
        ctx.paths.socket = try std.fs.path.join(b.persistent, &.{ dir, "pylond.sock" });
        try env.put("PYLON_SESSION_DIR", dir);
        try env.put("PYLON_SOCK", ctx.paths.socket);
    }
    var ready = try ctx.connectOptions(.{ .restart_stale = false });
    // A private daemon exits on its last disconnect. Keep the startup
    // connection until the worker's session socket has taken over.
    defer ready.deinit();
    socket_ctx.paths = ctx.paths;
    socket_ctx.env = env;
    socket_ctx.private_daemon = temporary;
    socket_ctx.no_session = temporary;
    try b.initialize();
}

fn create(b: anytype, p: V) !void {
    if (b.session == null) {
        const temporary = core.boolean(p, "noSession");
        const directory = text(p, "sessionDir");
        if (field(p, "sessionDir") != .null and directory.len == 0) return b.fail("Expected a nonempty sessionDir");
        if (temporary and (b.initial != null or text(p, "sessionPath").len > 0 or directory.len > 0))
            return b.fail("noSession conflicts with a session path or directory");
        const ctx = b.ctx;
        const old = b.launch;
        const workspace = ctx.paths.workspace;
        const override = ctx.workspace_override;
        const effort = ctx.subagent_effort;
        const autonomous = ctx.autonomous;
        errdefer {
            b.launch = old;
            ctx.paths.workspace = workspace;
            ctx.workspace_override = override;
            ctx.subagent_effort = effort;
            ctx.autonomous = autonomous;
        }
        const runtime = field(p, "runtimeMetadata");
        const kind = text(runtime, "kind");
        if ((kind.len > 0 and !eq(kind, "top-level")) or core.integer(runtime, "rlmDepth") != 0 or
            field(runtime, "factory") != .null or text(p, "boardPath").len > 0 or text(p, "parentSessionPath").len > 0)
            return b.fail("This worker creates root sessions. Spawn related sessions with the owning session's rlm API.");
        if (field(p, "thinking") != .null) {
            const level = text(p, "thinking");
            for ([_]S{ "off", "minimal", "low", "medium", "high", "xhigh", "max" }) |allowed| {
                if (!eq(level, allowed)) continue;
                b.launch.thinking = launch.thinkingLevel(allowed);
                break;
            } else return b.fail("Invalid thinking level. Use off, minimal, low, medium, high, xhigh or max");
        }
        inline for (.{ "provider", "model", "apiKey" }, .{ "provider", "model", "api_key" }) |input, dest| {
            if (field(p, input) == .string) @field(b.launch, dest) = try b.persistent.dupe(u8, text(p, input));
        }
        if (text(p, "cwd").len != 0) {
            const path = try core.path(ctx, text(p, "cwd"));
            var dir = try std.Io.Dir.cwd().openDir(ctx.io, path, .{});
            dir.close(ctx.io);
            ctx.paths.workspace = try b.persistent.dupe(u8, path);
            ctx.workspace_override = true;
        }
        try @import("create_config.zig").apply(b, p);
        const prior = b.initial;
        defer b.initial = prior;
        defer b.initial_title = null;
        if (text(p, "sessionPath").len > 0) b.initial = text(p, "sessionPath");
        if (text(p, "name").len > 0) b.initial_title = text(p, "name");
        try initializeStore(b, temporary, directory);
    }
    try durable(b);
    try b.send(try summary(b));
}

fn summary(b: anytype) !V {
    const s = b.session.?;
    const a = b.ctx.allocator;
    const row = daemon.lookup(try daemon.catalog(b, true), s.id);
    const children = @import("completion.zig").liveChildren(s);
    const busy = s.active or s.maintenance.compacting();
    const actions = try s.queue.actions(a, s.active, s.parked);
    const iso = @import("../acp/acp_protocol.zig").isoDate;
    return messages.value(a, .{
        .id = s.id,
        .lifecycle = if (s.active or s.history.displayCount() > 0) @as(S, "live") else "draft",
        .activity = if (busy or children) @as(S, "working") else "idle",
        .isSessionActive = busy or actions.queuedCount != 0,
        .hasRunningSubagents = children,
        .isRunningTools = s.active and s.history.active_tool,
        .queuedInputSuspended = actions.queuedInputSuspended,
        .created = if (row) |r| @as(?S, try iso(a, core.integer(r, "created_at_ms"))) else null,
        .modified = if (row) |r| @as(?S, try iso(a, core.integer(r, "updated_at_ms"))) else null,
        .activeSessionId = s.id,
        .sessionId = s.id,
        .sessionFile = s.path,
        .cwd = b.ctx.paths.workspace,
        .sessionName = s.name,
        .name = s.name,
        .model = s.model,
        .thinkingLevel = s.thinking,
        .firstMessage = if (row) |r| text(r, "first_prompt") else "",
        .isStreaming = s.active,
        .busy = s.active,
        .compacting = s.maintenance.compacting(),
        .status = if (s.active) @as(S, "running") else "idle",
        .attachedClients = s.worker.clientCount(),
        .messageCount = s.history.displayCount(),
        .sessionActions = actions,
        .runtimeKind = "top-level",
        .rlmDepth = 0,
        .workerState = "ready",
        .subagentEffort = s.effort,
        .isCompacting = s.maintenance.compacting(),
        .isBashRunning = s.bash.busy(),
        .lastEventSequence = s.event_sequence,
        .anthropicWarningShown = s.anthropic_warning_shown,
    });
}

const Cursor = struct { generation: S, sequence: i64 };
fn replay(a: A, resume_cursor: V, cursor: Cursor) !V {
    const from = if (field(resume_cursor, "sequence") == .integer) core.integer(resume_cursor, "sequence") else core.integer(resume_cursor, "eventSequence");
    const generation = text(resume_cursor, "generation");
    const has_from = resume_cursor == .object;
    const reason: ?S = if (!has_from) null else if (field(resume_cursor, "generation") == .string and !eq(generation, cursor.generation))
        "event_generation_changed"
    else if (from > cursor.sequence) "resume_cursor_ahead_of_session" else if (from < cursor.sequence) "event_replay_not_available" else null;
    return messages.value(a, .{
        .status = if (reason == null) @as(S, "complete") else "unavailable",
        .reason = reason,
        .fromSequence = if (has_from) @as(?i64, from) else null,
        .fromCursor = if (field(resume_cursor, "generation") == .string) @as(?Cursor, .{ .generation = generation, .sequence = from }) else null,
        .toSequence = cursor.sequence,
        .toCursor = cursor,
    });
}

fn capabilities(a: A, caps: V, echo: bool) ![]const S {
    if (caps != .array) return &.{ "attach_snapshot", "event_sequence" };
    var result: std.ArrayList(S) = .empty;
    for (caps.array.items) |cap| {
        if (cap != .string) continue;
        if (echo or includes(&.{ "attach_snapshot", "event_sequence", "slim_attach", "chunked_snapshot", "elide_snapshot_images", "windowed_snapshot" }, cap.string))
            try result.append(a, cap.string);
    }
    return result.items;
}

fn includes(items: []const S, key: S) bool {
    for (items) |item| if (eq(item, key)) return true;
    return false;
}

fn attach(b: anytype, p: V) !void {
    const s = b.session.?;
    const a = b.ctx.allocator;
    const id = owner(p);
    const caps = try capabilities(a, field(p, "capabilities"), false);
    const routed = field(p, "clientCapabilities");
    const client_caps = if (routed == .array) try capabilities(a, routed, true) else caps;
    const slim = includes(caps, "slim_attach");
    const state = try @import("stats_rpc.zig").connectionState(b);
    try s.worker.retain(s.a(), id, text(p, "connectionToken"));
    const info = try summary(b);
    const cursor: Cursor = .{ .generation = s.worker.generation, .sequence = s.event_sequence };
    const full = try s.history.transcript(a);
    const start = if (includes(client_caps, "windowed_snapshot")) try transcript.tailStart(a, full, 512) else 0;
    const rows = try transcript.display(a, full[start..], includes(client_caps, "elide_snapshot_images"));
    const stream: ?transcript.Stream = if (includes(caps, "chunked_snapshot")) .{
        .id = try a.print("{s}-{s}-{d}", .{ s.id, cursor.generation, cursor.sequence }),
        .messageCount = rows.len,
    } else null;
    const exposed: []const V = if (stream == null) rows else &.{};
    var last_prompt: ?i64 = null;
    if (start > 0) {
        var it = std.mem.reverseIterator(full);
        while (it.next()) |row| {
            if (!eq(text(row, "role"), "user")) continue;
            last_prompt = core.integer(row, "timestamp");
            break;
        }
    }
    const header = .{
        .activeSessionId = s.id,
        .summary = info,
        .state = state,
        .messages = exposed,
        .lastEventSequence = cursor.sequence,
        .lastEventCursor = cursor,
        .children = &[_]V{},
        .historyBeforeEntryId = if (start == 0) null else @as(?S, try transcript.rowId(a, s.id, start)),
        .lastUserPromptMs = last_prompt,
    };
    try b.send(.{
        .protocol = .{ .name = "prime-agent.daemon", .version = 7 },
        .activeSessionId = s.id,
        .client = .{ .id = id, .capabilities = client_caps },
        .state = if (slim) null else @as(?V, info),
        .messages = if (slim) null else @as(?[]const V, exposed),
        .snapshot = header,
        .snapshotStream = stream,
        .lastEventSequence = cursor.sequence,
        .lastEventCursor = cursor,
        .replay = try replay(a, field(p, "resumeCursor"), cursor),
    });
    if (stream) |transfer| try transcript.stream(b, header, transfer, rows);
}

fn stopSide(b: anytype) !void {
    const side = &b.session.?.side;
    if (side.busy() and !side.stopping) {
        try b.conn.sendCommand(.{ .@"consult.cancel" = .{} });
        side.stopping = true;
    }
}

fn detach(b: anytype, p: V) !void {
    const s = b.session.?;
    const id = owner(p);
    if (eq(s.side.client, id)) try stopSide(b);
    s.worker.release(id, text(p, "connectionToken"));
    try b.releaseInput(s.queue.pauses.detach(id));
    try b.ok();
}

// The native queue is already journalled by pylond. Save only the suffix
// still owned by this controller, with attachments and admission IDs.
const Saved = struct {
    steering: []const queue.Item,
    followUps: []const queue.Item,
    suspended: bool,
};

fn checkpointPath(a: A, s: anytype) !S {
    if (s.worker.artifacts.len == 0) return error.MissingSessionArtifacts;
    return a.print("{s}/rpc-queue.json", .{s.worker.artifacts});
}

fn lockQueue(b: anytype, s: anytype) !void {
    if (s.worker.lock != null) return;
    const io = b.ctx.io;
    const dir = std.Io.Dir.cwd();
    try dir.createDirPath(io, s.worker.artifacts);
    const path = try b.ctx.allocator.print("{s}/rpc-queue.lock", .{s.worker.artifacts});
    const file = try dir.createFile(io, path, .{ .truncate = false, .permissions = .fromMode(0o600) });
    errdefer file.close(io);
    if (!try file.tryLock(io, .exclusive)) return b.fail("Another worker owns this session's pending queue");
    s.worker.lock = file;
    s.worker.io = io;
}

// Take ownership before accepting work. A second controller may have
// left a checkpoint after this controller attached with an empty queue.
pub fn reserve(b: anytype) !void {
    if (b.daemon == null or b.ctx.no_session) return;
    const s = b.session.?;
    if (s.worker.lock != null) return;
    const path = try checkpointPath(b.ctx.allocator, s);
    try lockQueue(b, s);
    errdefer s.worker.deinit();
    std.Io.Dir.cwd().access(b.ctx.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    return b.fail("Reattach to recover this session's pending queue");
}

pub fn hydrate(b: anytype, s: anytype) !void {
    if (b.session) |old| {
        if (eq(old.id, s.id)) {
            s.worker.generation = try s.copy(old.worker.generation);
            s.worker.saved = old.worker.saved;
            for (old.worker.clients.items) |client| try s.worker.retain(s.a(), client.id, client.token);
            return;
        }
    }
    s.worker.generation = try s.copy(try core.uuid(b.ctx));
    if (b.ctx.no_session) return;
    const path = try checkpointPath(b.ctx.allocator, s);
    const dir = std.Io.Dir.cwd();
    dir.access(b.ctx.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    try lockQueue(b, s);
    const raw = try dir.readFileAlloc(b.ctx.io, path, b.ctx.allocator, .unlimited);
    const rows = try std.json.parseFromSliceLeaky(Saved, b.ctx.allocator, raw, .{});
    {
        const la = s.queue.localAlloc();
        for (rows.steering) |item| try s.queue.local.steering.append(la, try item.dupe(la));
        for (rows.followUps) |item| try s.queue.local.followUp.append(la, try item.dupe(la));
    }
    // Resume is explicit. Reconnecting for inspection never initiates a
    // paid model turn or resurrects a previous client's input leases.
    s.parked = rows.suspended or s.queue.local.count() != 0;
    s.worker.saved = true;
}

pub fn persist(b: anytype) !void {
    if (b.ctx.no_session) return;
    const s = b.session.?;
    const a = b.ctx.allocator;
    const lanes = s.queue.local;
    if (lanes.count() == 0) {
        if (s.worker.saved) {
            try std.Io.Dir.cwd().deleteFile(b.ctx.io, try checkpointPath(a, s));
            s.worker.saved = false;
        }
        s.worker.deinit();
        return;
    }
    try reserve(b);
    const path = try checkpointPath(a, s);
    const data = try core.stringify(a, Saved{
        .steering = lanes.steering.items,
        .followUps = lanes.followUp.items,
        .suspended = s.parked or s.queue.pauses.held(),
    });
    try fs.atomicWriteFile(a, b.ctx.io, path, data, .fromMode(0o600));
    s.worker.saved = true;
}

fn snapshot(b: anytype) !void {
    const s = b.session.?;
    try durable(b);
    try b.conn.sendCommand(.{ .@"prompt.queue_list" = .{} });
    try s.queue.update(try b.wait("prompt.queue_state"));
    try persist(b);
    const actions = try s.queue.actions(b.ctx.allocator, s.active, s.parked);
    try b.send(.{
        .activeSessionId = s.id,
        .sessionId = s.id,
        .sessionFile = s.path,
        .cwd = b.ctx.paths.workspace,
        .generation = s.worker.generation,
        .runtimeMetadata = .{ .kind = "top-level", .rlmChildId = V.null, .parentSessionId = V.null, .rlmDepth = 0 },
        .queue = .{ .actions = actions, .steering = actions.steering, .followUps = actions.followUps },
        .busy = s.active,
        .compacting = s.maintenance.compacting(),
    });
}

fn close(b: anytype, p: V, method: Method) !void {
    const s = b.session.?;
    const Request = @FieldType(@import("../../core/protocol/commands.zig").Command, "session.close");
    const marker = text(p, "rlmCloseReason");
    const request: Request = .{ .reason = if (method == .shutdown or eq(marker, "shutdown")) .shutdown else if (eq(marker, "replaced")) .replaced else .killed };
    const keep = request.reason == .shutdown;
    if (b.daemon.?.navigation.busy()) return b.fail("Abort branch navigation before closing the worker");
    const interrupted = s.active and !s.finished and !s.parked;
    try stopSide(b);
    try s.bash.cancel(b);
    try s.maintenance.cancel(b);
    s.resume_pending = false;
    s.parked = true;
    if (s.active or s.queue.remote.count() != 0 or s.queue.internal != 0) try b.parkWorker(request.reason != .killed);
    while (s.active or s.side.busy() or s.bash.busy() or s.maintenance.busy()) {
        try b.event(try b.read(b.conn, 15_000));
    }
    try s.completion.poll(b);
    if (keep) {
        if (interrupted and s.aborted and core.boolean(p, "daemonShutdown")) {
            try s.queue.local.steering.insert(s.queue.localAlloc(), 0, .{ .body = "The agent restarted after an update. Continue the interrupted task from the saved transcript and current workspace." });
        }
        if (s.queue.local.count() != 0 or s.worker.saved) {
            try durable(b);
            try persist(b);
        }
    } else {
        s.queue.clearLocal();
        if (s.worker.saved) try persist(b);
    }
    try b.conn.sendCommand(.{ .@"session.close" = request });
    _ = try b.wait("session.closed");
    try messages.write(b.ctx, .{ .type = "session_closed", .activeSessionId = s.id, .reason = @tagName(request.reason) });
    b.closed = true;
    try b.ok();
}
