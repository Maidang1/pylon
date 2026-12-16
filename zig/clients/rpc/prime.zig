//! Prime's flat JSONL commands over one attached native daemon connection.
//! Only complete messages and selected session metadata survive a frame.
const std = @import("std");
const core = @import("../shared/client.zig");
const files = @import("../cli/session_files.zig");
const messages = @import("messages.zig");
const operations = @import("operations.zig");
const Store = @import("../../core/provider_auth.zig").Store;
const Protocol = @import("../../core/provider_auth.zig").Protocol;
const daemon_rpc = @import("daemon.zig");
const lifecycle = @import("lifecycle.zig");
const custom = @import("custom.zig");
const Queue = @import("queue.zig").Queue;
const Queued = @import("queue.zig").Item;
const Launch = @import("../../core/protocol/launch.zig").Options;
const S = []const u8;
const A = std.mem.Allocator;
const V = core.Value;
const eq = core.eq;
const text = core.text;
const field = core.field;
const num = core.integer;
const write = messages.write;
const Model = messages.Model;
const heap = std.heap.smp_allocator;
pub const Output = enum { rpc, json, text };
const levels = [_]S{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };
const Preferences = struct {
    auto_compaction: bool = true,
    auto_retry: bool = true,
};

fn modelApi(protocol: Protocol) S {
    return switch (protocol) {
        .responses => "openai-responses",
        .anthropic => "anthropic-messages",
        .google => "google-generative-ai",
        .bedrock => "bedrock-converse-stream",
        .chat_completions => "openai-completions",
    };
}

const visible = messages.userVisible;

fn commandName(a: A, row: V) !S {
    const name = text(row, "name");
    return if (eq(text(row, "kind"), "skill")) try a.print("skill:{s}", .{name}) else name;
}

pub fn native(a: A, line: S) bool {
    const frame = std.json.parseFromSliceLeaky(V, a, line, .{}) catch return false;
    return std.mem.indexOfScalar(u8, text(frame, "type"), '.') != null;
}

const Session = struct {
    arena: std.heap.ArenaAllocator = .init(heap),
    id: S = "",
    path: ?S = null,
    name: ?S = null,
    model: Model = .{ .id = "", .name = "", .provider = "", .api = "", .baseUrl = "" },
    protocol: Protocol = .responses,
    thinking: S = "off",
    tier: S = "auto",
    history: messages.History = .{},
    skills: V = .null,
    event_sequence: i64 = 0,
    anthropic_warning_shown: bool = false,
    retry_attempt: i64 = 0,
    effort: ?core.SubagentEffort = null,
    worker: lifecycle.Worker = .{},
    tree: std.heap.ArenaAllocator = .init(heap),
    children: V = .null,
    goal: V = .null,
    bash: operations.Bash = .{},
    maintenance: operations.Maintenance = .{},
    bash_context: std.ArrayList(V) = .empty,
    queue: Queue = .{},
    side: @import("side_question.zig").SideQuestion = .{},
    completion: @import("completion.zig").Completion = .{},
    resume_pending: bool = false,
    active: bool = false,
    observing: bool = false,
    /// Another client triggered a re-attach/branch switch: the daemon replays
    /// the full path before session.snapshot, so history is rebuilt from it.
    rebuilding: bool = false,
    finished: bool = false,
    aborted: bool = false,
    failed: bool = false,
    parked: bool = false,
    prompt: ?S = null,
    images: []const V = &.{},

    pub fn a(s: *Session) A {
        return s.arena.allocator();
    }
    pub fn copy(s: *Session, data: S) !S {
        return s.a().dupe(u8, data);
    }
    fn updateTree(s: *Session, p: V) !void {
        // Each native snapshot replaces the entire tree, including activity logs.
        _ = s.tree.reset(.free_all);
        s.children = .null;
        s.children = try messages.value(s.tree.allocator(), field(p, "nodes"));
    }
    fn deinit(s: *Session) void {
        s.worker.deinit();
        s.bash.reset();
        s.completion.deinit();
        s.side.reset();
        s.maintenance.reset();
        s.queue.deinit();
        s.tree.deinit();
        s.arena.deinit();
        heap.destroy(s);
    }
};

const Replacement = union(enum) {
    fresh,
    attach: S,
    file: struct { path: S, branch_id: ?S = null, all_branches: bool = false },
    branch: ?i64,
};

pub const Bridge = struct {
    // ctx owns one input or event frame. The socket's context owns its buffer.
    ctx: *core.Context,
    persistent: A,
    conn: *core.Connection,
    session: ?*Session = null,
    initial: ?S = null,
    initial_title: ?S = null,
    private: ?@import("../shared/private_daemon.zig").Instance = null,
    closed: bool = false,
    launch: Launch,
    daemon: ?daemon_rpc.Transport = null,
    output: Output = .rpc,
    steering_mode: S = "one-at-a-time",
    follow_mode: S = "one-at-a-time",
    command: S = "",
    id: ?V = null,

    pub fn waitingForReply(b: *const Bridge) bool {
        const s = b.session orelse return false;
        return s.completion.prompt != null or s.completion.waits.items.len != 0 or (b.daemon != null and b.daemon.?.factory.busy());
    }

    pub fn deinit(b: *Bridge) void {
        if (b.daemon) |*d| {
            d.navigation.abort(b) catch {};
            d.deinit();
        }
        if (b.session) |s| {
            s.bash.cancel(b) catch {};
            s.maintenance.cancel(b) catch {};
            if (s.active and !s.observing) b.conn.sendCommand(.{ .@"prompt.stop" = .{} }) catch {};
            s.deinit();
        }
        if (b.private) |*instance| instance.stop(b.ctx.io);
    }

    pub fn fail(b: *Bridge, detail: S) error{CommandFailed} {
        b.ctx.last_error = detail;
        return error.CommandFailed;
    }

    pub fn send(b: *Bridge, data: anytype) !void {
        try write(b.ctx, .{ .id = b.id, .type = "response", .command = b.command, .success = true, .data = data });
    }
    pub fn ok(b: *Bridge) !void {
        try write(b.ctx, .{ .id = b.id, .type = "response", .command = b.command, .success = true });
    }
    fn reject(b: *Bridge, detail: S) !void {
        try write(b.ctx, .{ .id = b.id, .type = "response", .command = b.command, .success = false, .@"error" = detail });
    }

    pub fn line(b: *Bridge, raw: S) !void {
        const a = b.ctx.allocator;
        b.ctx.last_error = null;
        b.id = null;
        b.command = "parse";
        const frame = std.json.parseFromSliceLeaky(V, a, raw, .{ .duplicate_field_behavior = .use_last }) catch |err|
            return b.reject(try a.print("Failed to parse command: {s}", .{@errorName(err)}));
        if (field(frame, "type") != .string) return b.reject("Invalid command: expected an object with a string type");
        b.command = text(frame, "type");
        if (field(frame, "id") != .null) b.id = field(frame, "id");
        b.dispatch(frame) catch |err| switch (err) {
            error.Disconnected, error.WriteFailed, error.Canceled, error.OutOfMemory => return err,
            else => try b.reject(b.ctx.last_error orelse @errorName(err)),
        };
    }

    pub fn read(b: *Bridge, conn: *core.Connection, timeout: i32) !V {
        const frame = try conn.nextAlloc(b.ctx.allocator, timeout) orelse return b.fail("Timed out waiting for pylond");
        if (num(frame, "seq") == 0 and eq(text(frame, "type"), "error")) return b.fail(text(field(frame, "payload"), "message"));
        return frame;
    }

    pub fn wait(b: *Bridge, kind: S) !V {
        while (true) {
            const frame = try b.read(b.conn, 15_000);
            if (eq(text(frame, "type"), kind) and num(frame, "seq") == 0 and !isCatalogRefresh(frame)) return field(frame, "payload");
            try b.event(frame);
        }
    }

    pub fn open(b: *Bridge, selector: S) !void {
        if (files.isPath(selector)) {
            const prior = b.ctx.paths.workspace;
            errdefer b.ctx.paths.workspace = prior;
            const path = try files.sourcePath(b.ctx, selector, true);
            b.ctx.paths.workspace = try b.persistent.dupe(u8, b.ctx.paths.workspace);
            return b.replace(.{ .file = .{ .path = path } });
        }
        return b.replace(.{ .attach = selector });
    }

    pub fn replace(b: *Bridge, how: Replacement) !void {
        if (b.session) |old| if (old.maintenance.busy()) return b.fail("Wait for compaction or refinement before changing sessions.");
        if (b.session) |old| if (old.side.busy()) return b.fail("Abort the side question before changing sessions.");
        if (b.session) |old| if (old.bash.busy()) return b.fail("Abort Bash before changing sessions.");
        if (b.session) |old| if (old.active) return b.fail("A turn is running. Abort it before changing sessions.");
        if (b.session) |old| if (old.completion.waits.items.len != 0 or old.resume_pending) return b.fail("Wait for the pending session operation before switching");
        // Build and hydrate the candidate first. A failed switch keeps the
        // previous attachment and its queue intact.
        var conn = try core.Connection.open(b.conn.ctx);
        errdefer conn.deinit();
        const s = try heap.create(Session);
        s.* = .{};
        errdefer s.deinit();
        const ctx = b.ctx;
        // A recovered inbox wake may already be streaming. A default attach
        // observes that turn without replacing its in-flight launch profile.
        const observe = b.daemon != null and how == .attach and std.meta.eql(b.launch, Launch{ .auto_compaction = true, .auto_retry = true });
        try conn.sendCommand(.{ .@"workspace.select" = .{ .path = ctx.paths.workspace, .launch = if (observe) null else b.launch, .tool_images = b.output == .rpc } });
        _ = try b.read(&conn, 5000);
        try conn.sendCommand(.{ .@"config.get" = .{} });
        const config = field(try b.read(&conn, 5000), "payload");
        const store = Store{ .a = ctx.allocator, .io = ctx.io, .home = ctx.paths.home, .env = ctx.env };
        const auth = try store.state();
        const provider = b.launch.provider orelse auth.selected orelse text(config, "provider");
        const saved = auth.credentials.map.get(provider);
        const protocol = if (saved) |c| c.provider else Protocol.alias(provider) orelse return b.fail("Unknown model provider");
        s.protocol = protocol;
        s.model.provider = try s.copy(provider);
        const metadata = protocol.defaults(ctx.env);
        s.model.api = modelApi(protocol);
        s.model.baseUrl = try s.copy(if (saved) |c| c.base_url else if (eq(provider, text(config, "provider"))) text(config, "base_url") else metadata.base_url);
        s.tier = try s.copy(text(config, "service_tier"));
        const level = b.launch.thinking orelse text(config, "reasoning_effort");
        if (!eq(level, "none") and !eq(level, "default") and level.len != 0) s.thinking = try s.copy(level);
        switch (how) {
            .fresh => try conn.sendCommand(.{ .@"session.create" = .{ .session_id = try core.uuid(ctx), .title = b.initial_title orelse "New PTC Session", .subagent_effort = ctx.subagent_effort } }),
            .attach => |selector| try conn.sendCommand(.{ .@"session.attach" = .{ .session_id = selector } }),
            .file => |file| try conn.sendCommand(.{ .@"session.import" = .{ .path = file.path, .branch_id = file.branch_id, .all_branches = file.all_branches, .@"resume" = file.branch_id == null and !file.all_branches } }),
            .branch => |turn| try conn.sendCommand(.{ .@"session.fork" = .{ .source_session_id = b.session.?.id, .turn_id = turn } }),
        }
        try conn.sendCommand(.{ .@"session.paths" = .{} });
        try conn.sendCommand(.{ .@"rpc.flush" = .{ .request_id = "hydrate" } });
        // The daemon enqueues replay before the snapshot. Delay conversion
        // until the snapshot supplies the actual model and session ID.
        var replay: std.ArrayList(V) = .empty;
        var snapshot: V = .null;
        while (true) {
            const ev = try b.read(&conn, 10_000);
            const kind = text(ev, "type");
            const p = field(ev, "payload");
            const direct = num(ev, "seq") == 0;
            s.event_sequence = @max(s.event_sequence, num(ev, "seq"));
            if (direct and eq(kind, "rpc.flushed")) break;
            if (direct and eq(kind, "session.snapshot")) {
                if (core.boolean(p, "busy")) {
                    if (!observe) return b.fail("The selected session is busy");
                    s.observing = true;
                    s.active = true;
                }
                s.id = try s.copy(text(p, "session_id"));
                s.effort = std.meta.stringToEnum(core.SubagentEffort, text(p, "subagent_effort"));
                const title = text(p, "title");
                if (title.len != 0 and !eq(title, "New PTC Session")) s.name = try s.copy(title);
                const resolved = text(p, "model");
                s.model.id = try s.copy(if (resolved.len > 0) resolved else b.launch.model orelse (if (saved) |c| c.model else null) orelse metadata.model);
                s.model.name = s.model.id;
                snapshot = p;
                if (text(p, "workspace").len > 0 and !eq(text(p, "workspace"), ctx.paths.workspace))
                    ctx.paths.workspace = try b.persistent.dupe(u8, text(p, "workspace"));
            } else if (eq(kind, "bg.task_update")) {
                s.completion.updateJobs(p);
            } else if (eq(kind, "session.paths_result")) {
                if (b.daemon != null) s.worker.artifacts = try s.copy(text(p, "artifacts"));
                if (!ctx.no_session) s.path = try s.copy(text(p, "journal"));
            } else if (eq(kind, "prompt.queue_state")) {
                try s.queue.update(p);
            } else if (eq(kind, "long_tasks.state")) {
                s.goal = try messages.value(s.a(), field(p, "goal"));
            } else if (eq(kind, "skills.state")) {
                s.skills = try messages.value(s.a(), field(p, "skills"));
            } else if (eq(kind, "rlm.tree_update") and b.daemon != null) {
                try s.updateTree(p);
            } else if (!direct) try replay.append(ctx.allocator, ev);
        }
        if (s.id.len == 0) return b.fail("No session snapshot from pylond");
        for (replay.items) |ev| {
            const p = field(ev, "payload");
            const kind = text(ev, "type");
            if (try custom.event(s, ctx, ev, false)) continue;
            // Imported transcripts contain completed text without native
            // turn.outcome records. Close it at the next message boundary.
            if (eq(kind, "user.message") or eq(kind, "llm.text_done")) try s.history.flushTranscript(s.a(), ctx, s.model);
            if (eq(kind, "user.message")) {
                try s.history.userEvent(s.a(), ctx, p, false);
            } else if (eq(kind, "compact.summary")) {
                try s.history.compact(s.a(), ctx, text(p, "summary"), null);
            } else if (eq(kind, "turn.outcome")) {
                try s.completion.updateStatus(s.a(), p);
                const outcome = text(p, "outcome");
                s.completion.last_error = if (eq(outcome, "completed")) null else s.history.failure orelse try s.copy(outcome);
                try s.history.finish(s.a(), ctx, s.model, reason(outcome), false);
            } else try s.history.event(s.a(), ctx, s.model, kind, p, false);
        }
        try s.history.flushTranscript(s.a(), ctx, s.model);
        s.history.tokens = messages.Tokens.from(snapshot, false);
        if (field(snapshot, "context_input_tokens") == .integer) s.history.context_tokens = num(snapshot, "context_input_tokens");
        if (b.daemon != null) try lifecycle.hydrate(b, s);
        if (b.session) |old| {
            if (eq(s.id, old.id)) {
                try s.queue.copyLocal(s.a(), &old.queue);
                s.queue.last_event = old.queue.last_event;
                old.queue.last_event = null;
                s.parked = old.parked;
                s.worker.takeLease(&old.worker);
            } else if (b.daemon) |*d| {
                try d.detachChildren(ctx);
            }
        }
        if (b.session) |old| {
            // Changing the model reconnects to the same session. Side
            // results waiting for a prompt have not reached its journal.
            if (eq(s.id, old.id)) for (old.bash_context.items) |row| {
                const copy = try messages.value(s.a(), row);
                try s.bash_context.append(s.a(), copy);
                try s.history.rows.append(s.a(), copy);
            };
            old.deinit();
        }
        b.conn.deinit();
        b.conn.* = conn;
        if (b.daemon) |*d| d.models.reset();
        b.session = s;
    }

    fn reason(outcome: S) S {
        return if (eq(outcome, "completed")) "stop" else if (eq(outcome, "interrupted")) "aborted" else "error";
    }

    fn preferencesPath(b: *Bridge) !S {
        return b.ctx.allocator.print("{s}/rpc-settings.json", .{b.ctx.paths.home});
    }

    fn preferences(b: *Bridge) !Preferences {
        const a = b.ctx.allocator;
        const raw = std.Io.Dir.cwd().readFileAlloc(b.ctx.io, try b.preferencesPath(), a, .limited(65536)) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        return std.json.parseFromSliceLeaky(Preferences, a, raw, .{});
    }

    fn setPreference(b: *Bridge, p: V) !void {
        const a = b.ctx.allocator;
        const flag = field(p, "enabled");
        if (flag != .bool) return b.fail(try a.print("{s} requires enabled", .{b.command}));
        var defaults = try b.preferences();
        var launch = b.launch;
        if (eq(b.command, "set_auto_compaction")) {
            launch.auto_compaction = flag.bool;
            defaults.auto_compaction = flag.bool;
        } else {
            launch.auto_retry = flag.bool;
            defaults.auto_retry = flag.bool;
        }
        const old = b.launch;
        try b.change(launch);
        errdefer b.change(old) catch {};
        try @import("../../core/fs.zig").atomicWriteFile(a, b.ctx.io, try b.preferencesPath(), try core.stringify(a, defaults), .fromMode(0o600));
        return b.ok();
    }

    pub fn initialize(b: *Bridge) !void {
        const defaults = try b.preferences();
        b.launch.auto_compaction = defaults.auto_compaction;
        b.launch.auto_retry = defaults.auto_retry;
        if (b.initial) |selector| try b.open(selector) else try b.replace(.fresh);
    }

    pub fn print(b: *Bridge, output: Output, prompts: []const S, scratch: *std.heap.ArenaAllocator, stopping: *std.atomic.Value(bool)) !u8 {
        b.output = output;
        try b.initialize();
        const s = b.session.?;
        if (output == .json) {
            const timestamp = try @import("../acp/acp_protocol.zig").isoDate(b.ctx.allocator, std.Io.Clock.real.now(b.ctx.io).toMilliseconds());
            try write(b.ctx, .{ .type = "session", .version = 3, .id = s.id, .timestamp = timestamp, .cwd = b.ctx.paths.workspace, .rlmDepth = 0 });
        }
        for (prompts) |msg| {
            if (stopping.load(.acquire)) return 130;
            try b.submit(msg, &.{}, true, &.{.{ .body = msg }});
            while (s.active) {
                if (stopping.load(.acquire)) return 130;
                _ = scratch.reset(.free_all);
                const frame = try b.conn.nextAlloc(b.ctx.allocator, 100) orelse continue;
                try b.event(frame);
            }
            if (s.aborted) return 130;
            if (s.failed) {
                const detail = text(s.history.rows.getLast(), "errorMessage");
                if (output == .text) return b.fail(if (detail.len == 0) "Turn failed" else detail);
                return 1;
            }
        }
        if (output == .text) {
            const answer = s.history.last orelse return b.fail("No final assistant text");
            try b.ctx.out(answer);
            if (!std.mem.endsWith(u8, answer, "\n")) try b.ctx.out("\n");
        }
        return 0;
    }

    fn dispatch(b: *Bridge, frame: V) !void {
        var p = frame;
        if (b.daemon) |*d| {
            if (eq(b.command, "command")) {
                p = try daemon_rpc.unwrap(b, frame);
                b.command = text(p, "type");
            }
            if (field(frame, "clientId") == .string and p == .object) try p.object.put(b.ctx.allocator, "clientId", field(frame, "clientId"));
            if (std.meta.stringToEnum(lifecycle.Method, b.command)) |method| return lifecycle.handle(b, p, method);
            if (try d.handle(b, p)) return;
            try daemon_rpc.select(b, p);
            inline for (.{ @import("kernel_bash.zig"), @import("factory_activity.zig"), @import("restore_actions.zig") }) |module| {
                if (try module.handle(b, p)) return;
            }
        } else if (b.session == null) try b.initialize();
        const s = b.session.?;
        const cmd = b.command;
        const a = b.ctx.allocator;
        if (s.maintenance.busy() and (eq(cmd, "prompt") or eq(cmd, "steer") or eq(cmd, "follow_up") or eq(cmd, "resume_queue")))
            return b.fail("Wait for the current compaction or refinement to finish.");
        if (eq(cmd, "abort_compaction")) {
            if (s.maintenance.compacting()) try s.maintenance.cancel(b);
            return b.ok();
        }
        if (b.daemon != null) {
            if (eq(cmd, "acquire_session_input_pause") or eq(cmd, "release_session_input_pause")) {
                const owner = lifecycle.owner(p);
                if (eq(cmd, "acquire_session_input_pause")) {
                    if (field(p, "leaseKey") != .string) return b.fail("acquire_session_input_pause requires a leaseKey");
                    const id = try s.queue.pauses.acquire(s.a(), b.ctx, owner, text(p, "leaseKey"));
                    try b.actionsChanged();
                    return b.send(.{ .pauseId = id });
                }
                const id = text(p, "pauseId");
                const released = s.queue.pauses.release(id, owner) catch
                    return b.fail(try a.print("Session input pause is owned by another client: {s}", .{id}));
                try b.releaseInput(released);
                return b.ok();
            }
            if (eq(cmd, "cancel_prompt_admission")) {
                const cancel = core.boolean(p, "cancelOwned");
                const status = s.queue.admission(text(p, "admissionId"), cancel);
                if (cancel and status == .running) {
                    s.parked = true;
                    try b.stopAndPark();
                }
                if (cancel and status != .unknown) try b.actionsChanged();
                return b.send(.{ .status = if (status == .unknown) "unknown" else "owned" });
            }
            if (eq(cmd, "retire_continuations")) return @import("schedules.zig").retire(b);
            if (eq(cmd, "wait_for_idle") or eq(cmd, "wait_for_headless_completion")) return s.completion.start(b, p);
            if (eq(cmd, "prompt_and_wait")) {
                if (s.queue.pauses.held()) return b.fail("Release the input pause before waiting for a new turn.");
                if (s.active or s.maintenance.busy() or s.resume_pending)
                    return b.fail("A turn is running. Use steer or follow_up to queue another message.");
                const msg = text(p, "message");
                if (eq(msg, "/compact") or std.mem.startsWith(u8, msg, "/compact ")) return b.fail("Use the compact command to await a summary.");
                s.completion.prompt = .{};
                errdefer s.completion.clearPrompt();
                try s.completion.prompt.?.capture(b);
                return b.prompt(p);
            }
            if (eq(cmd, "abort_and_send_queued")) {
                if (s.active) {
                    s.parked = true;
                    try b.stopAndPark();
                }
                _ = s.queue.local.withdraw(null);
                s.queue.releaseLocalIfEmpty();
                for (s.queue.local.steering.items) |*item| item.forced_batch = item.custom_json.len == 0;
                s.resume_pending = s.queue.count() != 0;
                try b.actionsChanged();
                return b.ok();
            }
        }
        if (eq(cmd, "prompt") or eq(cmd, "steer") or eq(cmd, "follow_up")) return b.prompt(p);
        if (eq(cmd, "get_queue")) {
            try b.conn.sendCommand(.{ .@"prompt.queue_list" = .{} });
            try s.queue.update(try b.wait("prompt.queue_state"));
            try b.actionsChanged();
            const actions = try s.queue.actions(a, s.active, s.parked);
            return b.send(.{ .steering = actions.steering, .followUp = actions.followUps });
        }
        if (eq(cmd, "clear_queue") or eq(cmd, "abort_and_clear_queue")) {
            const interrupt = eq(cmd, "abort_and_clear_queue");
            try b.conn.sendCommand(.{ .@"prompt.queue_clear" = .{ .interrupt = interrupt } });
            const result = try b.queueAdmission("prompt.queue_cleared");
            const removed = try s.queue.cleared(a, result.reply);
            s.resume_pending = false;
            if (interrupt) s.parked = true;
            for (result.early) |ev| try b.event(ev);
            try b.actionsChanged();
            return b.send(removed);
        }
        if (eq(cmd, "mutate_queued_message")) return b.mutateQueue(p);
        if (eq(cmd, "resume_queue")) {
            if (s.queue.pauses.held()) return b.fail("Release the input pause before resuming the queue.");
            if (s.queue.count() == 0) return b.fail("No queued work to resume");
            try b.resumeWork();
            return b.ok();
        }
        if (eq(cmd, "abort")) {
            s.resume_pending = false;
            s.parked = true;
            if (s.active) try b.stopAndPark();
            _ = s.queue.local.withdraw(null);
            s.queue.releaseLocalIfEmpty();
            try b.actionsChanged();
            return b.ok();
        }
        if (eq(cmd, "get_state")) {
            const actions = try s.queue.actions(a, s.active, s.parked);
            const goal = if (s.goal == .object) try messages.value(a, .{ .active = eq(text(s.goal, "status"), "active"), .objective = text(s.goal, "objective"), .status = text(s.goal, "status") }) else try messages.value(a, .{ .active = false });
            return b.send(.{ .model = s.model, .thinkingLevel = s.thinking, .serviceTier = s.tier, .isStreaming = s.active, .isCompacting = s.maintenance.compacting(), .isBashRunning = s.bash.busy(), .steeringMode = b.steering_mode, .followUpMode = b.follow_mode, .sessionId = s.id, .activeSessionId = if (b.daemon != null) @as(?S, s.id) else null, .sessionName = s.name, .sessionFile = s.path, .anthropicWarningShown = if (b.daemon != null) @as(?bool, s.anthropic_warning_shown) else null, .autoCompactionEnabled = b.launch.auto_compaction, .messageCount = s.history.rows.items.len, .sessionActions = actions, .goal = goal });
        }
        if (eq(cmd, "get_messages")) return @import("transcript.zig").get(b, p);
        if (eq(cmd, "get_last_assistant_text")) return b.send(.{ .text = if (s.history.last) |last| V{ .string = last } else V.null });
        if (eq(cmd, "get_session_stats")) {
            const h = s.history;
            return b.send(.{ .sessionFile = if (s.path) |path| V{ .string = path } else V.null, .sessionId = s.id, .userMessages = h.users, .assistantMessages = h.assistants, .toolCalls = h.tools, .toolResults = h.tool_results, .totalMessages = h.rows.items.len, .tokens = h.tokens, .cost = h.cost });
        }
        const rename = b.daemon != null and eq(cmd, "rename");
        const saved_rename = b.daemon != null and eq(cmd, "rename_saved_session");
        if (eq(cmd, "set_session_name") or rename or saved_rename) {
            const name = std.mem.trim(u8, text(p, "name"), " \t\r\n");
            if (name.len == 0) return b.fail("Session name cannot be empty");
            const target = if (saved_rename) try daemon_rpc.savedId(b, text(p, "sessionPath")) else s.id;
            try b.conn.sendCommand(.{ .@"session.rename" = .{ .title = name, .session_id = target } });
            const reply = try b.wait("session.renamed");
            if (eq(text(reply, "session_id"), s.id)) {
                s.name = try s.copy(text(reply, "title"));
                try write(b.ctx, .{ .type = "session_info_changed", .name = s.name });
            }
            if (rename) return daemon_rpc.renamed(b);
            return b.ok();
        }
        if (eq(cmd, "new_session")) {
            if (field(p, "parentSession") == .string) return b.fail("Pylon cannot assign an arbitrary parent. Use clone or fork.");
            try b.replace(.fresh);
            return b.send(.{ .cancelled = false });
        }
        if (eq(cmd, "switch_session")) {
            if (field(p, "sessionPath") != .string) return b.fail("switch_session requires a sessionPath");
            if (b.ctx.no_session) return b.fail("Cannot open a saved session with --no-session");
            try b.open(text(p, "sessionPath"));
            return b.send(.{ .cancelled = false });
        }
        if (eq(cmd, "clone")) {
            try b.replace(.{ .branch = null });
            return b.send(.{ .cancelled = false });
        }
        if (eq(cmd, "get_fork_messages") or eq(cmd, "fork")) return b.fork(p);
        if (eq(cmd, "get_commands")) {
            var list: std.ArrayList(V) = .empty;
            if (s.skills == .array) for (s.skills.array.items) |row| {
                if (!visible(row)) continue;
                const hint = text(row, "argument_hint");
                const source: S = if (eq(text(row, "kind"), "skill")) "skill" else "prompt";
                try list.append(a, try messages.value(a, .{ .name = try commandName(a, row), .source = source, .description = text(row, "description"), .argumentHint = if (hint.len == 0) null else @as(?S, hint) }));
            };
            return b.send(.{ .commands = list.items });
        }
        if (eq(cmd, "set_steering_mode") or eq(cmd, "set_follow_up_mode")) {
            if (field(p, "mode") != .string) return b.fail(try a.print("{s} requires a mode", .{cmd}));
            const mode = text(p, "mode");
            const selected: S = if (eq(mode, "all")) "all" else if (eq(mode, "one-at-a-time")) "one-at-a-time" else return b.fail(try a.print("Invalid queue mode \"{s}\". Valid values: all, one-at-a-time", .{mode}));
            if (eq(cmd, "set_steering_mode")) b.steering_mode = selected else b.follow_mode = selected;
            return b.ok();
        }
        if (eq(cmd, "set_model") or eq(cmd, "cycle_model") or eq(cmd, "get_available_models") or eq(cmd, "set_thinking_level") or eq(cmd, "cycle_thinking_level")) return b.model(p);
        if (eq(cmd, "set_service_tier")) {
            const name = text(p, "serviceTier");
            const tier = std.meta.stringToEnum(enum { auto, default, flex, priority, scale }, name) orelse return b.fail("Invalid serviceTier");
            const standard = eq(s.model.api, "openai-responses") or eq(s.model.api, "openai-completions");
            if (!standard and tier != .auto and tier != .default) return b.fail("Provider supports only auto and default service tiers");
            try b.conn.sendCommand(.{ .@"config.set" = .{ .session_only = true, .service_tier = @tagName(tier) } });
            const config = try b.wait("config.snapshot");
            b.launch.service_tier = @tagName(tier);
            const effective = text(config, "service_tier");
            if (!eq(s.tier, effective)) {
                s.tier = try s.copy(effective);
                try write(b.ctx, .{ .type = "service_tier_changed", .serviceTier = s.tier });
            }
            return b.ok();
        }
        if (eq(cmd, "compact")) return b.compact(text(p, "customInstructions"));
        if (eq(cmd, "export_html")) return b.exportHtml(p);
        if (eq(cmd, "export_jsonl")) return b.exportJsonl(p);
        if (eq(cmd, "import_jsonl")) return b.importJsonl(p);
        // These commands are scoped to Prime's in-process RPC connection.
        // Exposing unrelated daemon jobs would change that contract.
        if (eq(cmd, "list_schedules")) return b.send(.{ .jobs = &[_]V{} });
        if (eq(cmd, "list_heartbeats")) return b.send(.{ .heartbeats = &[_]V{} });
        if (eq(cmd, "get_heartbeat")) return b.send(.{ .heartbeat = @as(V, .null) });
        if (eq(cmd, "add_schedule") or eq(cmd, "cancel_schedule")) return b.fail("Cron jobs require daemon mode");
        if (eq(cmd, "set_heartbeat") or eq(cmd, "update_heartbeat") or eq(cmd, "manage_heartbeat")) return b.fail("Heartbeats require daemon mode");
        if (eq(cmd, "send_message") or eq(cmd, "agent_messages_status") or eq(cmd, "agent_messages_pause") or eq(cmd, "agent_messages_resume") or eq(cmd, "agent_messages_clear")) return b.fail("Agent messaging requires daemon mode");
        if (eq(cmd, "observe")) return b.fail(try a.print("Unknown active session: {s}", .{text(p, "activeSessionId")}));
        if (eq(cmd, "start_side_question") or eq(cmd, "abort_side_question")) {
            if (b.daemon == null) return b.fail("Side questions require rpc --prime --daemon.");
            if (eq(cmd, "abort_side_question")) return s.side.abort(b, p);
            if (s.bash.busy()) return b.fail("Wait for Bash to finish before asking a side question.");
            return s.side.start(b, p);
        }
        if (eq(cmd, "bash") or eq(cmd, "execute_bash") or eq(cmd, "execute_bash_and_wait")) {
            if (s.side.busy()) return b.fail("Wait for the side question to finish before starting Bash.");
            if (b.daemon == null and !eq(cmd, "bash")) return b.fail("Use rpc --prime --daemon for execute_bash commands.");
            return s.bash.start(b, p);
        }
        if (eq(cmd, "abort_bash")) {
            try s.bash.cancel(b);
            return b.ok();
        }
        if (eq(cmd, "unobserve")) return b.ok();
        if (eq(cmd, "abort_retry")) {
            try b.conn.sendCommand(.{ .@"prompt.abort_retry" = .{} });
            _ = try b.wait("prompt.retry_aborted");
            return b.ok();
        }
        if (eq(cmd, "set_auto_compaction") or eq(cmd, "set_auto_retry")) return b.setPreference(p);
        if (eq(cmd, "refine")) {
            if (s.active or s.maintenance.busy()) return b.fail("Wait for the current operation before refinement.");
            if (field(p, "global") != .null and field(p, "global") != .bool) return b.fail("refine requires a boolean global option");
            if (field(p, "instructions") != .null and field(p, "instructions") != .string) return b.fail("refine instructions must be a string");
            const focus = std.mem.trim(u8, text(p, "instructions"), " \t\r\n");
            const global = core.boolean(p, "global");
            if (field(p, "rollbackId") != .null) {
                if (focus.len != 0) return b.fail("A rollback preview cannot take refinement instructions.");
                const id = text(p, "rollbackId");
                if (id.len == 0) return b.fail("refine requires a nonempty rollbackId");
                try b.conn.sendCommand(.{ .@"refine.rollback" = .{ .id = id, .preview = true } });
                return b.send(try operations.proposals(a, try b.wait("harness.refine_proposal"), global, id, null));
            }
            return s.maintenance.start(b, focus, global);
        }
        return b.fail(try a.print("Unknown command: {s}", .{cmd}));
    }

    fn fork(b: *Bridge, p: V) !void {
        const a = b.ctx.allocator;
        const copy = eq(b.command, "fork");
        if (copy and field(p, "entryId") != .string) return b.fail("fork requires an entryId");
        try b.conn.sendCommand(.{ .@"session.tree" = .{} });
        const rows = field(try b.wait("session.tree_result"), "turns");
        const Entry = struct { entryId: S, text: S };
        var entries: std.ArrayList(Entry) = .empty;
        if (rows == .array) for (rows.array.items) |row| {
            const turn = num(row, "id");
            const id = try a.print("{d}", .{turn});
            const msg = text(row, "label");
            if (copy and eq(id, text(p, "entryId"))) {
                try b.replace(.{ .branch = turn });
                return b.send(.{ .cancelled = false, .text = msg });
            }
            if (msg.len > 0) try entries.append(a, .{ .entryId = id, .text = msg });
        };
        if (copy) return b.fail("Invalid entry ID for forking");
        return b.send(.{ .messages = entries.items });
    }

    fn prompt(b: *Bridge, p: V) !void {
        const s = b.session.?;
        const a = b.ctx.allocator;
        if (field(p, "message") != .string) return b.fail(try a.print("{s} requires a message", .{b.command}));
        const msg = text(p, "message");
        const admission_id = if (b.daemon != null) text(p, "admissionId") else "";
        if (s.queue.admission(admission_id, false) != .unknown) return b.fail("Duplicate live admissionId");
        const behavior = text(p, "streamingBehavior");
        const steer = eq(b.command, "steer") or eq(behavior, "steer");
        const follow = eq(b.command, "follow_up") or eq(behavior, "followUp");
        var images: std.ArrayList(V) = .empty;
        const attached = field(p, "images");
        if (attached == .array) for (attached.array.items) |image| {
            if (eq(text(image, "type"), "image") and field(image, "mimeType") == .string and field(image, "data") == .string)
                try images.append(a, image);
        };
        if (s.queue.pauses.held() or s.active or ((s.parked or s.queue.suspended) and !eq(b.command, "prompt") and !eq(b.command, "prompt_and_wait"))) {
            if (!steer and !follow and !s.queue.pauses.held()) return b.fail("Agent is already processing. Specify streamingBehavior (steer or followUp) to queue a message.");
            if (std.mem.trim(u8, msg, " \r\n\t").len == 0 and images.items.len == 0) return b.fail("Cannot queue an empty message");
            if (attached != .null and (attached != .array or attached.array.items.len != images.items.len)) return b.fail("Invalid queued images");
            const la = s.queue.localAlloc();
            const urls = Queued.encodeImages(la, images.items) catch return b.fail("Invalid queued image");
            const lane = s.queue.local.lane(if (steer or !follow) .steering else .followUp);
            const owned = try la.dupe(u8, msg);
            try lifecycle.reserve(b);
            errdefer if (s.queue.local.count() == 0) s.worker.deinit();
            try (Queued{ .body = owned, .images = urls, .admission = try la.dupe(u8, admission_id) }).enqueue(la, lane);
            if (steer) b.sendSteering() catch |err| {
                for (lane.items, 0..) |item, i| {
                    if (item.body.ptr == owned.ptr) {
                        _ = lane.orderedRemove(i);
                        break;
                    }
                }
                s.queue.releaseLocalIfEmpty();
                return err;
            };
            try b.actionsChanged();
            return b.ok();
        }
        if (eq(msg, "/compact") or std.mem.startsWith(u8, msg, "/compact ")) {
            try b.ok();
            b.compact(std.mem.trim(u8, msg[8..], " ")) catch |err| {
                try write(b.ctx, .{ .type = "error", .message = b.ctx.last_error orelse @errorName(err) });
            };
            return;
        }
        try b.submit(msg, images.items, true, &.{.{ .body = msg, .admission = admission_id }});
    }

    pub fn releaseInput(b: *Bridge, released: bool) !void {
        const s = b.session.?;
        if (released and !s.parked and !s.queue.suspended and s.queue.local.count() != 0) {
            if (s.active) try b.sendSteering() else s.resume_pending = true;
        }
        try b.actionsChanged();
    }

    pub fn actionsChanged(b: *Bridge) !void {
        if (b.output != .rpc) return;
        const s = b.session.?;
        if (b.daemon != null) try lifecycle.persist(b);
        try s.queue.emit(b.ctx, s.active, s.parked);
    }

    // Queue broadcasts precede the direct admission reply. Delay them until
    // we can commit the local half as well, including any cross-boundary swap.
    const Admission = struct { reply: V, early: []const V };
    fn queueAdmission(b: *Bridge, kind: S) !Admission {
        var early: std.ArrayList(V) = .empty;
        while (true) {
            const ev = b.read(b.conn, 5000) catch |err| {
                for (early.items) |frame| try b.event(frame);
                return err;
            };
            if (num(ev, "seq") == 0 and eq(text(ev, "type"), kind))
                return .{ .reply = field(ev, "payload"), .early = early.items };
            try early.append(b.ctx.allocator, ev);
        }
    }

    fn stopAndPark(b: *Bridge) !void {
        try b.parkWorker(false);
    }

    pub fn parkWorker(b: *Bridge, preserve_schedules: bool) !void {
        const s = b.session.?;
        try b.conn.sendCommand(.{ .@"prompt.stop" = .{ .preserve_schedules = preserve_schedules } });
        const result = try b.queueAdmission("prompt.stopped");
        // stop clears the queue under the same lock as takeSteer. The last
        // broadcast is that clear. Earlier ones may already have consumed
        // or withdrawn rows, even if two rows had identical text.
        var cleared: ?usize = null;
        if (num(result.reply, "discarded") > 0) {
            for (result.early, 0..) |ev, i| {
                if (eq(text(ev, "type"), "prompt.queue_state") and eq(text(ev, "session_id"), s.id)) cleared = i;
            }
        }
        for (result.early, 0..) |ev, i| {
            if (cleared == i) try s.queue.park(s.a());
            try b.event(ev);
        }
        if (cleared == null and num(result.reply, "discarded") > 0) try s.queue.park(s.a());
    }

    fn mutateQueue(b: *Bridge, p: V) !void {
        const s = b.session.?;
        const edit = try s.queue.plan(b, p) orelse return b.send(.{ .status = "rejected" });
        if (edit.native) |request| {
            try b.conn.sendCommand(.{ .@"prompt.queue_mutate" = request });
            const result = try b.queueAdmission("prompt.queue_result");
            const status = text(result.reply, "status");
            if (eq(status, "applied")) try edit.commit(&s.queue, s.a());
            for (result.early) |ev| try b.event(ev);
            if (eq(status, "rejected")) return b.send(.{ .status = "rejected" });
            if (!eq(status, "applied")) return b.fail("Invalid prompt.queue_result from pylond");
        } else try edit.commit(&s.queue, s.a());
        s.parked = false;
        try b.actionsChanged();
        try b.send(.{ .status = "applied" });
        // Prime resumes work after a committed edit. An admission failure
        // is a separate event, never a second response for the edit.
        b.resumeWork() catch |err| switch (err) {
            error.CommandFailed => {
                try write(b.ctx, .{ .type = "error", .message = b.ctx.last_error orelse "Could not resume queued work" });
            },
            else => return err,
        };
    }

    fn resumeWork(b: *Bridge) !void {
        const s = b.session.?;
        s.parked = false;
        if (s.queue.pauses.held()) return;
        errdefer {
            s.parked = true;
            b.actionsChanged() catch {};
        }
        if (s.queue.suspended) {
            try b.conn.sendCommand(.{ .@"prompt.queue_resume" = .{} });
            const result = try b.queueAdmission("prompt.queue_state");
            if (!s.active) {
                s.active = true;
                s.finished = true;
                s.aborted = false;
                s.failed = false;
                s.prompt = null;
                s.history.run_start = s.history.rows.items.len;
                try write(b.ctx, .{ .type = "agent_start" });
            }
            for (result.early) |ev| try b.event(ev);
            try s.queue.update(result.reply);
        }
        if (s.active) {
            try b.sendSteering();
        } else if (s.queue.local.count() > 0) {
            try b.submitNext(true);
        }
        try b.actionsChanged();
    }

    fn sendSteering(b: *Bridge) !void {
        const s = b.session.?;
        if (s.queue.pauses.held()) return;
        const local = &s.queue.local.steering;
        const all = eq(b.steering_mode, "all");
        while (s.active and !s.finished and !s.parked and !s.queue.suspended and local.items.len != 0) {
            if (!all and s.queue.remote.steering.items.len != 0) return;
            const msg = local.items[0];
            // Native steering carries only user text and image URLs.
            if (msg.standalone() or !msg.visible or msg.key.len != 0) return;
            try b.conn.sendCommand(.{ .@"prompt.steer" = .{ .text = msg.body, .images = if (msg.images.len > 0) msg.images else null } });
            const result = try b.queueAdmission("prompt.received");
            if (msg.admission.len != 0) try s.queue.running_ids.append(s.a(), try s.copy(msg.admission));
            _ = local.orderedRemove(0);
            // A race with the last boundary can admit this text as a
            // new turn. Its running event follows the preceding idle.
            // Keep the run open until that turn has actually settled.
            var started = eq(text(result.reply, "delivery"), "started");
            for (result.early) |ev| {
                if (started and eq(text(ev, "type"), "daemon.status") and eq(text(ev, "session_id"), s.id)) {
                    const state = text(field(ev, "payload"), "state");
                    if (eq(state, "idle")) continue;
                    if (eq(state, "running")) started = false;
                }
                try b.event(ev);
            }
            s.queue.releaseLocalIfEmpty();
            if (!all) return;
        }
    }

    fn submitNext(b: *Bridge, new_run: bool) !void {
        const s = b.session.?;
        const steering = s.queue.local.steering.items.len != 0;
        const lane = s.queue.local.lane(if (steering) .steering else .followUp);
        const all = eq(if (steering) b.steering_mode else b.follow_mode, "all");
        var take: usize = 1;
        const front = lane.items[0];
        const forced = steering and front.forced_batch;
        if (!front.standalone() and (all or forced)) {
            for (lane.items[1..]) |next| {
                if (next.standalone() or (forced and !next.forced_batch)) break;
                take += 1;
            }
        }
        const a = b.ctx.allocator;
        const batch = try a.dupe(Queued, lane.items[0..take]);
        const parts = try a.alloc(S, take);
        var images: std.ArrayList(V) = .empty;
        for (batch, parts) |item, *part| {
            part.* = item.body;
            for (item.images) |url| {
                const image = try @import("../../core/image_url.zig").Image.parse(url);
                try images.append(a, try messages.value(a, .{ .type = "image", .mimeType = image.mime, .data = image.data }));
            }
        }
        const msg = if (take > 1) try std.mem.join(a, "\n", parts) else parts[0];
        if (new_run) {
            s.history.run_start = s.history.rows.items.len;
            try write(b.ctx, .{ .type = "agent_start" });
        }
        lane.replaceRangeAssumeCapacity(0, take, &.{});
        b.submit(msg, images.items, false, batch) catch |err| {
            if (!s.active) try lane.insertSlice(s.queue.localAlloc(), 0, batch);
            if (new_run) try b.end();
            return err;
        };
        s.queue.releaseLocalIfEmpty();
    }

    fn submit(b: *Bridge, msg: S, images: []const V, first: bool, batch: []const Queued) !void {
        const s = b.session.?;
        const ctx = b.ctx;
        var skill: ?S = null;
        var args: S = "";
        if (first and std.mem.startsWith(u8, msg, "/")) {
            const command = @import("../cli/tasks_parser.zig").words(msg[1..]);
            if (s.skills == .array) for (s.skills.array.items) |row| {
                if (visible(row) and eq(command.first, try commandName(ctx.allocator, row))) {
                    skill = text(row, "name");
                    args = command.rest;
                    break;
                }
            };
            if (skill == null and std.mem.startsWith(u8, command.first, "skill:")) return b.fail("Unknown or disabled skill");
            if (skill != null and (images.len > 0 or ctx.autonomous != null or eq(ctx.env.get("PYLON_WEB_SEARCH") orelse "", "1")))
                return b.fail("Skill invocation does not accept images, --autonomous or --search");
        }
        var urls: std.ArrayList(S) = .empty;
        for (images) |image| try urls.append(ctx.allocator, try ctx.allocator.print("data:{s};base64,{s}", .{ text(image, "mimeType"), text(image, "data") }));
        // An empty batch carries no queued item, so it has no custom message.
        const custom_row = if (batch.len == 0 or batch[0].custom_json.len == 0) null else try std.json.parseFromSliceLeaky(V, ctx.allocator, batch[0].custom_json, .{});
        if (skill) |name| {
            try b.conn.sendCommand(.{ .@"skill.invoke" = .{ .name = name, .args = args } });
        } else try b.conn.sendCommand(.{ .@"prompt.submit" = .{
            .text = if (s.bash_context.items.len == 0) msg else try ctx.allocator.print("[Prior user Bash results (JSON)]\n{s}\n\n{s}", .{ try core.stringify(ctx.allocator, s.bash_context.items), msg }),
            .literal = true,
            .custom_message = custom_row,
            .images = if (urls.items.len == 0) null else urls.items,
            .web_search = eq(ctx.env.get("PYLON_WEB_SEARCH") orelse "", "1"),
            .autonomous = ctx.autonomous,
        } });
        // The native worker can publish user.message before the direct ack.
        var early: std.ArrayList(V) = .empty;
        while (true) {
            const ev = try b.read(b.conn, 5000);
            if (eq(text(ev, "type"), "turn.accepted") and num(ev, "seq") == 0) break;
            try early.append(ctx.allocator, ev);
        }
        s.active = true;
        s.observing = false;
        s.finished = false;
        s.parked = false;
        s.aborted = false;
        s.failed = false;
        s.queue.running_ids.clearRetainingCapacity();
        for (batch) |item| {
            if (item.admission.len != 0) try s.queue.running_ids.append(s.a(), try s.copy(item.admission));
        }
        if (skill == null and custom_row == null) s.bash_context.clearRetainingCapacity();
        s.prompt = if (custom_row == null) try s.copy(msg) else null;
        const parts = try s.a().alloc(V, images.len);
        for (images, parts) |image, *part| part.* = try messages.value(s.a(), image);
        s.images = parts;
        if (first) {
            s.history.run_start = s.history.rows.items.len;
            if (b.output == .rpc and s.completion.prompt == null) try b.ok();
            if (b.output != .text) try write(ctx, .{ .type = "agent_start" });
        }
        if (b.output != .text) try write(ctx, .{ .type = "turn_start" });
        try b.actionsChanged();
        for (early.items) |ev| try b.event(ev);
        if (s.active and !s.finished and !s.parked) try b.sendSteering();
    }

    fn isCatalogRefresh(ev: V) bool {
        return eq(text(ev, "type"), "config.models.result") and
            std.mem.startsWith(u8, text(field(ev, "payload"), "request_id"), "catalog-refresh-");
    }

    pub fn event(b: *Bridge, ev: V) anyerror!void {
        if (b.daemon) |*d| {
            if (isCatalogRefresh(ev)) return d.models.receive(b, field(ev, "payload"));
            if (d.navigation.busy() and num(ev, "seq") == 0 and (eq(text(ev, "type"), "session.tree_switched") or eq(text(ev, "type"), "error")))
                return d.navigation.finish(b, ev);
        }
        const s = b.session orelse return;
        const ctx = b.ctx;
        const kind = text(ev, "type");
        const p = field(ev, "payload");
        if (!eq(text(ev, "session_id"), s.id)) return;
        if (num(ev, "seq") == 0 and eq(kind, "session.attached")) {
            // Another connection attached or switched branches. Start from a
            // clean transcript and rebuild from the replay that follows.
            s.rebuilding = true;
            s.active = false;
            s.observing = false;
            s.finished = false;
            s.parked = false;
            s.prompt = null;
            s.images = &.{};
            s.history.rows.clearRetainingCapacity();
            s.history.earlier.clearRetainingCapacity();
            s.history.run_start = 0;
            s.history.users = 0;
            s.history.assistants = 0;
            s.history.tools = 0;
            s.history.active_tool = false;
            s.history.tool_images = null;
            s.history.tool_results = 0;
            s.history.last = null;
            s.history.tool_call = null;
            s.history.answer.clearRetainingCapacity();
            s.history.reasoning.clearRetainingCapacity();
            s.history.started = false;
            s.history.text_started = false;
            s.history.thinking_started = false;
            s.history.failure = null;
            s.history.context_tokens = null;
            s.history.usage = .{};
            s.history.charge = .{};
            s.history.cost = 0;
            return;
        }
        if (s.rebuilding) {
            if (num(ev, "seq") == 0 and eq(kind, "session.snapshot")) {
                s.rebuilding = false;
                s.history.tokens = messages.Tokens.from(p, false);
                if (field(p, "context_input_tokens") == .integer) s.history.context_tokens = num(p, "context_input_tokens");
                return;
            }
            if (num(ev, "seq") != 0) {
                if (try custom.event(s, ctx, ev, false)) return;
                if (eq(kind, "user.message") or eq(kind, "llm.text_done")) try s.history.flushTranscript(s.a(), ctx, s.model);
                if (eq(kind, "user.message")) {
                    try s.history.userEvent(s.a(), ctx, p, false);
                } else if (eq(kind, "compact.summary")) {
                    try s.history.compact(s.a(), ctx, text(p, "summary"), null);
                } else if (eq(kind, "turn.outcome")) {
                    try s.completion.updateStatus(s.a(), p);
                    const outcome = text(p, "outcome");
                    s.completion.last_error = if (eq(outcome, "completed")) null else s.history.failure orelse try s.copy(outcome);
                    try s.history.finish(s.a(), ctx, s.model, reason(outcome), false);
                } else try s.history.event(s.a(), ctx, s.model, kind, p, false);
                return;
            }
        }
        if (std.mem.startsWith(u8, kind, "consult.")) {
            if (s.side.busy()) return s.side.event(b, kind, p);
            return s.bash.event(b, kind, p);
        }
        if (b.daemon) |*d| {
            s.event_sequence = @max(s.event_sequence, num(ev, "seq"));
            if (eq(kind, "rlm.tree_update")) try s.updateTree(p);
            try d.childEvent(b, kind, p);
        }
        if (eq(kind, "llm.retry")) {
            const phase = text(p, "phase");
            const attempt = num(p, "attempt");
            const backup = text(p, "backup_model");
            const restored = text(p, "restored_model");
            const detail = text(p, "error_message");
            const start = eq(phase, "waiting");
            s.retry_attempt = if (start) attempt else 0;
            if (b.output == .text) return;
            if (start) return write(ctx, .{
                .type = "auto_retry_start",
                .attempt = attempt,
                .maxAttempts = num(p, "max_attempts"),
                .delayMs = num(p, "delay_ms"),
                .errorMessage = detail,
                .reason = if (backup.len != 0) @as(?S, "backup") else null,
                .backupModel = if (backup.len != 0) @as(?S, backup) else null,
            });
            return write(ctx, .{
                .type = "auto_retry_end",
                .attempt = attempt,
                .success = eq(phase, "succeeded"),
                .aborted = if (eq(phase, "cancelled")) @as(?bool, true) else null,
                .finalError = if (detail.len != 0) @as(?S, detail) else null,
                .restoredModel = if (restored.len != 0) @as(?S, restored) else null,
            });
        }
        // A scheduled wake, a worker inbox notice or another local client can
        // start a turn after this bridge attached. Observe its transcript but
        // leave cancellation on disconnect and approval handling to its owner.
        const starts_turn = eq(kind, "user.message") or (eq(kind, "session.custom_message") and core.boolean(p, "primary"));
        if (!s.active and b.daemon != null and starts_turn) {
            s.active = true;
            s.observing = true;
            s.finished = false;
            s.failed = false;
            s.aborted = false;
            s.history.run_start = s.history.rows.items.len;
            try write(ctx, .{ .type = "agent_start" });
            try write(ctx, .{ .type = "turn_start" });
        }
        if (try custom.event(s, ctx, ev, b.output == .rpc)) return;
        if (eq(kind, "bg.task_update")) s.completion.updateJobs(p);
        if (eq(kind, "turn.outcome")) try s.completion.updateStatus(s.a(), p);
        if (eq(kind, "long_tasks.state")) {
            try @import("schedules.zig").observe(b, p);
            s.goal = try messages.value(s.a(), field(p, "goal"));
            return;
        }
        if (s.maintenance.busy()) try s.maintenance.event(b, kind, p, num(ev, "seq"));
        if (eq(kind, "compact.summary")) {
            // Every committed compaction (automatic, manual, or another
            // client) replaces the live transcript, not only a request we
            // started ourselves.
            try s.history.compact(s.a(), ctx, text(p, "summary"), if (s.maintenance.compacting()) s.maintenance.instructions else null);
            if (!s.active) return;
        }
        if (eq(kind, "prompt.queue_state")) {
            try s.queue.update(p);
            return b.actionsChanged();
        }
        if (!s.active) return;
        const live = b.output != .text;
        if (eq(kind, "user.message")) {
            if (s.prompt) |submitted| {
                try s.history.user(s.a(), ctx, submitted, s.images, live);
                s.prompt = null;
                s.images = &.{};
            } else {
                try s.history.userEvent(s.a(), ctx, p, live);
            }
        } else if (eq(kind, "turn.finished")) {
            const outcome = text(p, "outcome");
            s.finished = true;
            s.history.active_tool = false;
            s.queue.running_ids.clearRetainingCapacity();
            s.aborted = eq(outcome, "interrupted");
            s.failed = !s.aborted and !eq(outcome, "completed");
            if (s.aborted or s.failed) s.parked = true;
            s.completion.last_error = if (s.failed or s.aborted) s.history.failure orelse try s.copy(outcome) else null;
            try s.history.finish(s.a(), ctx, s.model, reason(outcome), live);
        } else if (eq(kind, "daemon.status") and s.finished and eq(text(p, "state"), "running")) {
            // Native steering that arrived after the final model boundary
            // transfers the busy slot directly to a new turn.
            s.finished = false;
            if (live) try write(ctx, .{ .type = "turn_start" });
        } else if (eq(kind, "daemon.status") and (s.finished or s.observing) and eq(text(p, "state"), "idle")) {
            s.active = false;
            s.observing = false;
            if (!s.queue.pauses.held() and !s.parked and !s.queue.suspended and s.queue.local.count() != 0) {
                b.submitNext(false) catch |err| {
                    s.parked = true;
                    try write(ctx, .{ .type = "error", .message = ctx.last_error orelse @errorName(err) });
                    return b.end();
                };
                return;
            }
            try b.end();
        } else if (s.observing and (eq(kind, "approval.request") or eq(kind, "question.request"))) {
            return;
        } else if (eq(kind, "approval.request")) {
            try b.conn.sendCommand(.{ .@"approval.resolve" = .{ .call_id = text(p, "call_id"), .decision = .reject } });
        } else if (eq(kind, "question.request")) {
            try b.conn.sendCommand(.{ .@"question.resolve" = .{ .call_id = text(p, "call_id"), .answer = null } });
        } else try s.history.event(s.a(), ctx, s.model, kind, p, live);
    }

    fn end(b: *Bridge) !void {
        if (b.output == .text) return;
        const s = b.session.?;
        try b.actionsChanged();
        try write(b.ctx, .{ .type = "agent_end", .messages = s.history.rows.items[s.history.run_start..], .aborted = if (s.aborted) @as(?bool, true) else null });
        try s.completion.finishPrompt(b.ctx);
    }

    pub fn pollCompletion(b: *Bridge) !void {
        const s = b.session orelse return;
        if (s.resume_pending and !s.active and !s.maintenance.busy()) {
            s.resume_pending = false;
            if (s.queue.count() != 0) b.resumeWork() catch |err| switch (err) {
                error.CommandFailed => try write(b.ctx, .{ .type = "error", .message = b.ctx.last_error orelse "Could not resume queued input" }),
                else => return err,
            };
        }
        try s.completion.poll(b);
    }

    fn change(b: *Bridge, launch: Launch) !void {
        const prior = b.launch;
        b.launch = launch;
        errdefer b.launch = prior;
        // An offline catalog entry can borrow the session we're replacing.
        if (launch.provider) |provider| b.launch.provider = try b.persistent.dupe(u8, provider);
        if (launch.model) |id| b.launch.model = try b.persistent.dupe(u8, id);
        if (launch.thinking) |level| b.launch.thinking = try b.persistent.dupe(u8, level);
        try b.replace(.{ .attach = b.session.?.id });
    }

    fn model(b: *Bridge, p: V) !void {
        const s = b.session.?;
        const cmd = b.command;
        const a = b.ctx.allocator;
        if (eq(cmd, "set_thinking_level") or eq(cmd, "cycle_thinking_level")) {
            const cycle = eq(cmd, "cycle_thinking_level");
            var level = text(p, "level");
            if (cycle) {
                const target = @import("../shared/model_capabilities.zig").Target{
                    .model = s.model.id,
                    .protocol = s.protocol,
                    .provider = s.model.provider,
                    .base = s.model.baseUrl,
                };
                // Unknown compatible providers still accept the launch vocabulary.
                // An explicitly empty capability means no reasoning control.
                const choices = target.known() orelse &levels;
                if (choices.len == 0) return b.send(@as(V, .null));
                level = choices[0];
                for (choices, 0..) |candidate, i| {
                    if (eq(candidate, s.thinking) or (eq(candidate, "none") and eq(s.thinking, "off"))) {
                        level = choices[(i + 1) % choices.len];
                        break;
                    }
                }
                if (eq(level, "none")) level = "off";
            } else if (field(p, "level") != .string) return b.fail("Invalid thinking level: expected a string");
            var valid = false;
            for (levels) |candidate| {
                if (eq(level, candidate)) valid = true;
            }
            if (!valid) return b.fail(try a.print("Invalid thinking level \"{s}\". Valid values: off, minimal, low, medium, high, xhigh, max", .{level}));
            if (!eq(level, s.thinking)) {
                var opts = b.launch;
                opts.thinking = if (eq(level, "off")) "none" else level;
                try b.change(opts);
                try write(b.ctx, .{ .type = "thinking_level_changed", .level = level });
            }
            if (cycle) return b.send(.{ .level = level });
            return b.ok();
        }
        const set = eq(cmd, "set_model");
        if (set and field(p, "provider") != .string) return b.fail("set_model requires a provider");
        if (set and field(p, "modelId") != .string) return b.fail("set_model requires a modelId");
        const requested = if (set) text(p, "provider") else s.model.provider;
        const provider = if (Protocol.alias(requested)) |protocol| @tagName(protocol) else requested;
        const id = text(p, "modelId");
        var launch = b.launch;
        if (!eq(provider, s.model.provider)) {
            const store = Store{ .a = a, .io = b.ctx.io, .home = b.ctx.paths.home, .env = b.ctx.env };
            const configured = for (try store.rows()) |row| {
                if (eq(row.id, provider)) break row.source != .none;
            } else false;
            if (launch.offline or !configured)
                return b.fail(try a.print("Model not found: {s}/{s}", .{ provider, id }));
            // Only explicitly configured providers may be selected by name.
            // Never forward a previous provider's --api-key to another URL.
            launch.provider = provider;
            launch.api_key = null;
            launch.service_tier = null;
        }
        var available: std.ArrayList(Model) = .empty;
        if (!b.launch.offline) {
            try b.conn.sendCommand(.{ .@"config.models.list" = .{ .request_id = "models", .provider = launch.provider, .api_key = launch.api_key } });
            const result = try b.wait("config.models.result");
            if (text(result, "error").len != 0) return b.fail(text(result, "error"));
            const rows = field(result, "models");
            if (rows == .array) for (rows.array.items) |row| {
                if (row != .string) continue;
                var m = s.model;
                m.id = row.string;
                m.name = row.string;
                try available.append(a, m);
            };
        } else try available.append(a, s.model);
        if (eq(cmd, "get_available_models")) return b.send(.{ .models = available.items });
        if (!set and available.items.len < 2) return b.send(@as(V, .null));
        const index: usize = for (available.items, 0..) |m, i| {
            if (eq(m.id, if (set) id else s.model.id)) break i;
        } else if (set) return b.fail(try a.print("Model not found: {s}/{s}", .{ provider, id })) else 0;
        const count = available.items.len;
        const selected = if (set) index else if (eq(text(p, "direction"), "backward"))
            (index + count - 1) % count
        else
            (index + 1) % count;
        launch.model = available.items[selected].id;
        try b.change(launch);
        if (set) return b.send(b.session.?.model);
        return b.send(.{ .model = b.session.?.model, .thinkingLevel = b.session.?.thinking });
    }

    fn compact(b: *Bridge, focus: S) !void {
        return b.session.?.maintenance.start(b, focus, false);
    }

    fn importJsonl(b: *Bridge, p: V) !void {
        if (b.ctx.no_session) return b.fail("Cannot open a saved session with --no-session");
        const input = text(p, "inputPath");
        if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(input), ".jsonl")) return b.fail("import_jsonl requires a .jsonl inputPath");
        const branch = if (field(p, "branchId") != .null) text(p, "branchId") else null;
        if (branch) |id| if (id.len == 0) return b.fail("Invalid branchId");
        if (field(p, "allBranches") != .null and field(p, "allBranches") != .bool) return b.fail("Expected a boolean allBranches");
        const all = core.boolean(p, "allBranches");
        const list = core.boolean(p, "listBranches");
        if ((branch != null and (list or all)) or (all and list)) return b.fail("Use listBranches, branchId or allBranches separately");
        if (list) {
            try b.conn.sendCommand(.{ .@"session.import" = .{ .path = try files.absolute(b.ctx, input), .list_branches = true } });
            const result = try b.wait("session.import_branches");
            return b.send(.{ .branches = field(result, "branches") });
        }
        const previous = b.ctx.paths.workspace;
        errdefer b.ctx.paths.workspace = previous;
        if (field(p, "cwdOverride") != .null) {
            const cwd = text(p, "cwdOverride");
            if (cwd.len == 0) return b.fail("Invalid cwdOverride");
            const path = try files.absolute(b.ctx, input);
            const target = try files.absolute(b.ctx, cwd);
            var dir = try std.Io.Dir.cwd().openDir(b.ctx.io, target, .{});
            defer dir.close(b.ctx.io);
            b.ctx.paths.workspace = try dir.realPathFileAlloc(b.ctx.io, ".", b.persistent);
            try b.replace(.{ .file = .{ .path = path, .branch_id = branch, .all_branches = all } });
        } else if (branch != null or all) {
            const path = try files.sourcePath(b.ctx, input, true);
            b.ctx.paths.workspace = try b.persistent.dupe(u8, b.ctx.paths.workspace);
            try b.replace(.{ .file = .{ .path = path, .branch_id = branch, .all_branches = all } });
        } else try b.open(input);
        return b.send(.{ .cancelled = false });
    }

    // Prime v3 exchange follows the attached RPC history, including the
    // current compaction summary. Native session.export keeps the Pylon schema.
    fn exportJsonl(b: *Bridge, p: V) !void {
        const s = b.session.?;
        if (s.active or s.maintenance.busy()) return b.fail("Wait for the active operation before exporting");
        const a = b.ctx.allocator;
        const raw = text(p, "outputPath");
        const path = try files.absolute(b.ctx, if (raw.len > 0) raw else try a.print("{s}.jsonl", .{s.id}));
        if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".jsonl")) return b.fail("Use a .jsonl file for export_jsonl");
        const iso = @import("../acp/acp_protocol.zig").isoDate;
        const now = try iso(a, std.Io.Clock.real.now(b.ctx.io).toMilliseconds());
        var out = std.Io.Writer.Allocating.init(a);
        const w = &out.writer;
        try std.json.Stringify.value(.{ .type = "session", .version = 3, .id = s.id, .timestamp = now, .cwd = b.ctx.paths.workspace }, .{}, w);
        try w.writeByte('\n');
        var parent: ?S = null;
        for (s.history.rows.items) |row| {
            const id = try core.uuid(b.ctx);
            const stamp = try iso(a, num(row, "timestamp"));
            try std.json.Stringify.value(.{ .type = "message", .id = id, .parentId = parent, .timestamp = stamp, .message = row }, .{}, w);
            try w.writeByte('\n');
            parent = id;
        }
        if (s.name) |name| {
            try std.json.Stringify.value(.{ .type = "session_info", .id = try core.uuid(b.ctx), .parentId = parent, .timestamp = now, .name = name }, .{}, w);
            try w.writeByte('\n');
        }
        try @import("../../core/fs.zig").atomicCreateFile(a, b.ctx.io, path, out.written(), .fromMode(0o600));
        return b.send(.{ .path = path });
    }

    fn exportHtml(b: *Bridge, p: V) !void {
        const s = b.session.?;
        if (s.path == null) return b.fail("Cannot export an in-memory session");
        const raw = text(p, "outputPath");
        const path = if (raw.len == 0) try b.ctx.allocator.print("{s}.html", .{s.id}) else raw;
        if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".html")) return b.fail("Use a .html file for export_html");
        try b.conn.sendCommand(.{ .@"session.export" = .{ .path = path } });
        const result = try b.wait("session.exported");
        return b.send(.{ .path = text(result, "path") });
    }
};

test "Prime mode detects a native controller before opening a session" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(native(arena.allocator(), "{\"type\":\"session.attach\"}"));
    try std.testing.expect(!native(arena.allocator(), "{\"type\":\"get_state\"}"));
    try std.testing.expect(!native(arena.allocator(), "bad json"));
}
