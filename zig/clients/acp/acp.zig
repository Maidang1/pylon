//! Native ACP v1 stdio adapter. Each editor session owns its daemon socket.
//! The main loop multiplexes asynchronous stdin with nonblocking socket reads;
//! a prompt/approval or a slow session open never blocks other editor requests.
const std = @import("std");
const core = @import("../shared/client.zig");
const sessionSummary = @import("../shared/session_row.zig").sessionSummary;
const wire = @import("acp_protocol.zig");
const daemon = @import("../../core/protocol/wire.zig");
const input = @import("../cli/rpc_io.zig");
const Ctx = core.Context;
const V = std.json.Value;
const field = core.field;
const text = core.text;
const eq = core.eq;

fn backingAllocator() std.mem.Allocator {
    return if (@import("builtin").is_test) std.testing.allocator else std.heap.smp_allocator;
}

pub fn run(ctx: *Ctx, args: []const []const u8) !u8 {
    if (args.len > 1) return ctx.fail("Usage: pylon-agent acp");
    var bridge = Bridge{ .ctx = ctx };
    defer bridge.deinit();
    var stdin = input.Input.init(ctx.io);
    defer stdin.deinit();
    var lines = input.Lines.init(bridge.allocator);
    defer lines.deinit();
    try stdin.start();
    while (true) {
        var progressed = false;
        if (try stdin.poll()) |bytes| {
            progressed = true;
            try lines.feed(bytes);
            while (lines.next(stdin.eof)) |line| {
                if (line.len == 0) continue;
                try bridge.receive(line);
            }
            if (stdin.eof) return 0;
            try stdin.start();
        }
        for (bridge.sessions.items) |session| {
            if (session.phase == .closed or session.phase == .disconnected) continue;
            progressed = (try bridge.poll(session)) or progressed;
        }
        bridge.sweepClosed();
        if (!progressed) try ctx.io.sleep(.fromMilliseconds(5), .awake);
    }
}

const Phase = enum { connecting, selecting, latest, snapshot, listing, ready, disconnected, closed };
const Operation = enum { new, load, list };
const Session = struct {
    ctx: Ctx,
    owned: bool = false,
    // Stable session identity is separate from opening replay / active turn
    // data. Neither lifetime contains streamed deltas or serialized output.
    storage: std.heap.ArenaAllocator = .init(backingAllocator()),
    active: std.heap.ArenaAllocator = .init(backingAllocator()),
    connection: ?core.Connection = null,
    phase: Phase = .connecting,
    operation: Operation,
    request_id: V,
    id: ?[]const u8 = null,
    requested_id: ?[]const u8 = null,
    scope: []const u8 = "workspace",
    replay: std.ArrayList(V) = .empty,
    prompt_id: ?V = null,
    review: enum { none, active, cancelling } = .none,
    generation: usize = 0,
    busy: bool = false,
    sent_text: bool = false,
    has_answer: bool = false,
    outcome: ?[]const u8 = null,
    failure: []const u8 = "",
    attempts: usize = 0,
    next_attempt: i96 = 0,
    deadline: i96 = 0,

    fn clearActive(self: *Session) void {
        self.prompt_id = null;
        self.sent_text = false;
        self.has_answer = false;
        self.review = .none;
        self.outcome = null;
        self.failure = "";
        self.replay = .empty;
        _ = self.active.reset(.free_all);
    }
    fn deinit(self: *Session) void {
        self.disconnect();
        self.active.deinit();
        self.storage.deinit();
    }
    fn disconnect(self: *Session) void {
        if (self.connection) |*conn| conn.deinit();
        self.connection = null;
        self.phase = .closed;
    }
};
const Permission = struct { id: i64, session: *Session, generation: usize, call_id: []const u8 };
const Bridge = struct {
    ctx: *Ctx,
    allocator: std.mem.Allocator = backingAllocator(),
    scratch: std.heap.ArenaAllocator = .init(backingAllocator()),
    initialized: bool = false,
    startup_checked: bool = false,
    spawned: bool = false,
    sessions: std.ArrayList(*Session) = .empty,
    permissions: std.ArrayList(Permission) = .empty,
    next_permission: i64 = 0,
    test_output: if (@import("builtin").is_test) ?*std.ArrayList(V) else void = if (@import("builtin").is_test) null else {},

    pub fn deinit(self: *Bridge) void {
        for (self.sessions.items) |s| {
            if (s.prompt_id != null and s.outcome == null) if (s.connection) |*c| c.sendCommand(.{ .@"stream.interrupt" = .{} }) catch {};
            s.deinit();
            if (s.owned) self.allocator.destroy(s);
        }
        self.sessions.deinit(self.allocator);
        self.permissions.deinit(self.allocator);
        self.scratch.deinit();
    }
    pub fn sweepClosed(self: *Bridge) void {
        var i: usize = 0;
        while (i < self.sessions.items.len) {
            const s = self.sessions.items[i];
            if (s.phase != .closed) {
                i += 1;
                continue;
            }
            self.clearPermissions(s);
            _ = self.sessions.swapRemove(i);
            s.deinit();
            if (s.owned) self.allocator.destroy(s);
        }
    }
    fn now(self: *Bridge) i96 {
        return std.Io.Clock.awake.now(self.ctx.io).toMilliseconds();
    }
    fn send(self: *Bridge, message: anytype) !void {
        if (@import("builtin").is_test) if (self.test_output) |output| {
            return output.append(self.ctx.allocator, try wire.value(self.ctx.allocator, message));
        };
        var frame_ctx = self.ctx.*;
        frame_ctx.allocator = self.scratch.allocator();
        try frame_ctx.print("{s}\n", .{try core.stringify(frame_ctx.allocator, message)});
    }
    fn result(self: *Bridge, id: V, body: anytype) !void {
        try self.send(.{ .jsonrpc = "2.0", .id = id, .result = body });
    }
    fn failure(self: *Bridge, id: V, code: i32, message: []const u8, data: ?V) !void {
        try self.send(.{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = code, .message = message, .data = data } });
    }
    fn invalid(self: *Bridge, id: V, code: i32, detail: []const u8) !void {
        const name = if (code == -32602) "Invalid params" else "Invalid request";
        try self.failure(id, code, if (detail.len == 0) name else try std.fmt.allocPrint(self.scratch.allocator(), "{s}: {s}", .{ name, detail }), null);
    }
    fn internal(self: *Bridge, id: V, detail: []const u8) !void {
        // SDK errorToResult preserves JSON error data, otherwise uses details.
        const data = std.json.parseFromSliceLeaky(V, self.scratch.allocator(), detail, .{ .allocate = .alloc_always }) catch try wire.value(self.scratch.allocator(), .{ .details = detail });
        try self.failure(id, -32603, "Internal error", data);
    }
    fn notify(self: *Bridge, sid: []const u8, update: V) !void {
        try self.send(.{ .jsonrpc = "2.0", .method = "session/update", .params = .{ .sessionId = sid, .update = update } });
    }
    pub fn receive(self: *Bridge, line: []const u8) !void {
        defer _ = self.scratch.reset(.free_all);
        const v = std.json.parseFromSliceLeaky(V, self.scratch.allocator(), line, .{ .allocate = .alloc_always, .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return self.failure(.null, -32700, "Parse error", null),
        };
        switch (wire.classify(v)) {
            .invalid => return self.failure(.null, -32600, if (v == .array) "Invalid request: JSON-RPC batches are not supported" else "Invalid request", if (v == .array) null else v),
            .response => return self.permissionResponse(v),
            .notification => {
                if (eq(text(v, "method"), "session/cancel")) {
                    const p = field(v, "params");
                    if (!wire.paramsValid("session/cancel", p)) return;
                    if (self.get(text(p, "sessionId"))) |s| {
                        if (s.prompt_id != null and s.outcome == null and s.review != .cancelling) if (s.connection) |*conn| {
                            if (s.review == .active) s.review = .cancelling;
                            conn.sendCommand(.{ .@"stream.interrupt" = .{} }) catch try self.lost(s, "Daemon disconnected while waiting for a reply");
                        };
                    }
                }
                // Other notifications (including SDK $/cancel_request) have no
                // application handler. ACP session/cancel is the turn control.
                return;
            },
            .request => {
                self.request(v) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    try self.internal(field(v, "id"), @errorName(err));
                };
            },
        }
    }
    fn get(self: *Bridge, id: []const u8) ?*Session {
        for (self.sessions.items) |s| if (s.id) |sid| {
            if (eq(sid, id)) return s;
        };
        return null;
    }
    fn request(self: *Bridge, v: V) !void {
        const method = text(v, "method");
        const id = field(v, "id");
        const p = field(v, "params");
        if (!self.initialized and !eq(method, "initialize")) return self.invalid(id, -32600, try std.fmt.allocPrint(self.scratch.allocator(), "ACP connection must be initialized before '{s}'", .{method}));
        const known = eq(method, "initialize") or eq(method, "session/new") or eq(method, "session/load") or eq(method, "session/list") or eq(method, "session/prompt") or eq(method, "session/close");
        if (!known) return self.failure(id, -32601, try std.fmt.allocPrint(self.scratch.allocator(), "\"Method not found\": {s}", .{method}), try wire.value(self.scratch.allocator(), .{ .method = method }));
        if (!wire.paramsValid(method, p)) return self.invalid(id, -32602, "");
        if (eq(method, "initialize")) {
            self.initialized = true;
            return self.result(id, .{ .protocolVersion = 1, .agentInfo = .{ .name = "pylon", .version = self.ctx.version }, .authMethods = [_]V{}, .agentCapabilities = .{ .loadSession = true, .promptCapabilities = .{ .image = true, .embeddedContext = true }, .sessionCapabilities = .{ .close = struct {}{}, .list = struct {}{} } } });
        }
        if (eq(method, "session/new") or eq(method, "session/load") or eq(method, "session/list")) return self.open(id, method, p);
        const sid = text(p, "sessionId");
        if (eq(method, "session/close")) {
            if (self.get(sid)) |s| {
                if (s.prompt_id != null and s.outcome == null) if (s.connection) |*conn| conn.sendCommand(.{ .@"stream.interrupt" = .{} }) catch {};
                try self.lost(s, "Session closed by client");
                s.phase = .closed;
                s.id = null;
            }
            return self.result(id, struct {}{});
        }
        const s = self.get(sid) orelse return self.failure(id, -32002, "Unknown ACP session", null);
        if (s.prompt_id != null) return self.invalid(id, -32600, "A prompt is already running");
        if (s.phase == .ready and s.busy) return self.invalid(id, -32600, "Session has a running turn.");
        const blocks = field(p, "prompt");
        const prompt = wire.prompt(self.scratch.allocator(), blocks) catch |err| switch (err) {
            error.EmptyPrompt => return self.invalid(id, -32602, "Empty prompt"),
            error.InvalidImage => return self.invalid(id, -32602, "Expected base64 PNG, JPEG, GIF or WebP data."),
            error.UnsupportedVideo => return self.invalid(id, -32602, "Native video is unavailable. Send sampled frames as image blocks or use /attach-video in the TUI."),
            error.UnsupportedPrompt => return self.invalid(id, -32602, "Unsupported prompt content"),
            else => return err,
        };
        if (s.connection == null) return self.internal(id, "Daemon disconnected; reload this session with session/load.");
        const review = wire.reviewRequest(self.scratch.allocator(), blocks, prompt.text) catch |err| switch (err) {
            error.InvalidReview => return self.invalid(id, -32602, daemon.ReviewRequest.usage),
            else => return err,
        };
        if (review != null and !s.connection.?.supports_review_target) return self.internal(id, daemon.ReviewRequest.restart);
        s.prompt_id = try wire.value(s.active.allocator(), id);
        s.generation += 1;
        s.outcome = null;
        s.failure = "";
        s.review = if (review != null) .active else .none;
        const command: daemon.CommandPayload = if (review) |r| .{ .@"review.run" = r } else .{ .@"prompt.submit" = prompt };
        s.connection.?.sendCommand(command) catch return self.lost(s, "Daemon disconnected while waiting for a reply");
    }
    fn claimable(self: *Bridge, id: []const u8, opening: ?*Session) bool {
        for (self.sessions.items) |other| {
            if (other == opening or other.phase == .closed) continue;
            const claimed = other.id orelse other.requested_id orelse continue;
            if (!eq(id, claimed)) continue;
            if (other.phase != .disconnected) return false;
            // A fresh load replaces the disconnected session's identity.
            other.disconnect();
            other.id = null;
        }
        return true;
    }
    fn open(self: *Bridge, id: V, method: []const u8, p: V) !void {
        const operation: Operation = if (eq(method, "session/new")) .new else if (eq(method, "session/load")) .load else .list;
        const cwd = if (operation == .list and field(p, "cwd") == .null) self.ctx.paths.workspace else text(p, "cwd");
        if (!std.fs.path.isAbsolute(cwd)) return self.invalid(id, -32602, "cwd must be absolute");
        const requested_id: ?[]const u8 = if (operation == .load) text(p, "sessionId") else null;
        if (operation != .list) {
            const dirs = field(p, "additionalDirectories");
            if (dirs == .array and dirs.array.items.len > 0) return self.invalid(id, -32602, "Only the session workspace is supported.");
            const servers = field(p, "mcpServers");
            if (servers == .array and servers.array.items.len > 0) return self.invalid(id, -32602, "Use local Pylon MCP configuration for this workspace.");
            if (requested_id) |sid| if (!self.claimable(sid, null)) return self.invalid(id, -32600, "Session is already open.");
        }
        // Do not repeatedly restart a daemon while this bridge owns sessions.
        if (!self.startup_checked) {
            try self.ctx.paths.stopStale(self.scratch.allocator(), self.ctx.io);
            self.startup_checked = true;
        }
        const s = try self.allocator.create(Session);
        s.* = .{ .ctx = self.ctx.*, .owned = true, .operation = operation, .request_id = .null, .scope = if (operation == .list and text(p, "cwd").len == 0) "all" else "workspace" };
        errdefer {
            s.deinit();
            self.allocator.destroy(s);
        }
        const stable = s.storage.allocator();
        s.ctx.allocator = self.allocator;
        s.request_id = try wire.value(stable, id);
        s.requested_id = if (requested_id) |sid| try stable.dupe(u8, sid) else null;
        s.ctx.paths.workspace = try stable.dupe(u8, cwd);
        s.ctx.mute_errors = true;
        s.deadline = self.now() + 5000;
        try self.sessions.append(self.allocator, s);
    }
    pub fn poll(self: *Bridge, s: *Session) !bool {
        defer _ = self.scratch.reset(.free_all);
        if (s.phase == .closed or s.phase == .disconnected) return false;
        if (s.phase == .connecting) {
            if (self.now() < s.next_attempt) return false;
            s.connection = core.Connection.open(&s.ctx) catch |err| {
                if (!self.spawned) {
                    self.spawned = true;
                    s.ctx.paths.spawn(s.ctx.io) catch |spawn_err| {
                        try self.lost(s, try std.fmt.allocPrint(self.scratch.allocator(), "Could not start pylond at {s}: {s}", .{ s.ctx.paths.binary, @errorName(spawn_err) }));
                        return true;
                    };
                }
                s.attempts += 1;
                if (s.attempts >= 50) {
                    try self.lost(s, try std.fmt.allocPrint(self.scratch.allocator(), "Failed to connect to pylond at {s}: {s}", .{ s.ctx.paths.socket, @errorName(err) }));
                    return true;
                }
                s.next_attempt = self.now() + 100;
                return false;
            };
            s.phase = .selecting;
            s.deadline = self.now() + 5000;
            s.connection.?.sendCommand(.{ .@"workspace.select" = .{ .path = s.ctx.paths.workspace, .questions = false, .tool_images = true, .launch = s.ctx.launch_options } }) catch try self.lost(s, "Daemon disconnected while waiting for a reply");
            return true;
        }
        var progressed = false;
        // Fairness: leave editor cancellation and other sessions a chance even
        // while loading a long replay or streaming a large model response.
        for (0..64) |_| {
            if (s.connection == null) break;
            const ev = s.connection.?.nextAlloc(self.scratch.allocator(), 0) catch {
                try self.lost(s, "Daemon disconnected while waiting for a reply");
                return true;
            } orelse break;
            progressed = true;
            self.event(s, ev) catch |err| {
                if (err == error.OutOfMemory) return err;
                try self.lost(s, @errorName(err));
            };
        }
        if (s.phase != .ready and s.phase != .closed and self.now() >= s.deadline) {
            try self.lost(s, "Timed out waiting for daemon event after 5000ms");
            return true;
        }
        return progressed;
    }
    pub fn event(self: *Bridge, s: *Session, ev: V) !void {
        defer _ = self.scratch.reset(.free_all);
        const kind = text(ev, "type");
        const p = field(ev, "payload");
        const direct = core.integer(ev, "seq") == 0;
        if (s.phase != .ready) {
            if (eq(kind, "error") and direct) return self.lost(s, text(p, "message"));
            if (s.phase == .selecting and eq(kind, "workspace.selected")) {
                const capabilities = (try daemon.decodeEvent(self.scratch.allocator(), .@"workspace.selected", p)).@"workspace.selected";
                s.connection.?.supports_review_target = capabilities.review_target;
                s.deadline = self.now() + 5000;
                if (s.operation == .list) {
                    s.phase = .listing;
                    return s.connection.?.sendCommand(.{ .@"session.list" = .{ .query = "", .scope = s.scope } });
                }
                if (s.requested_id) |sid| {
                    if (eq(sid, "latest")) {
                        s.phase = .latest;
                        return s.connection.?.sendCommand(.{ .@"session.list" = .{ .query = "", .scope = "workspace" } });
                    }
                    s.phase = .snapshot;
                    return s.connection.?.sendCommand(.{ .@"session.attach" = .{ .session_id = sid } });
                }
                s.phase = .snapshot;
                var frame_ctx = s.ctx;
                frame_ctx.allocator = self.scratch.allocator();
                return s.connection.?.sendCommand(.{ .@"session.create" = .{ .session_id = try core.uuid(&frame_ctx), .title = "Headless session" } });
            }
            if (s.phase == .latest and direct and eq(kind, "session.list_result")) {
                const rows = field(p, "sessions");
                if (rows != .array or rows.array.items.len == 0) return self.lost(s, "No sessions in this workspace");
                const resolved = (try sessionSummary(self.scratch.allocator(), rows.array.items[0])).id;
                if (resolved.len == 0) return self.lost(s, "No sessions in this workspace");
                if (!self.claimable(resolved, s)) {
                    try self.invalid(s.request_id, -32600, "Session is already open.");
                    s.disconnect();
                    return;
                }
                // "latest" is only an input alias: the snapshot check and the
                // replay buffer both match on requested_id, so they must see
                // the daemon's real id from here on.
                s.requested_id = try s.storage.allocator().dupe(u8, resolved);
                s.phase = .snapshot;
                s.deadline = self.now() + 5000;
                return s.connection.?.sendCommand(.{ .@"session.attach" = .{ .session_id = resolved } });
            }
            if (s.phase == .listing and eq(kind, "session.list_result")) {
                var sessions: std.ArrayList(V) = .empty;
                const listed = field(p, "sessions");
                if (listed != .array) return error.InvalidSessionList;
                for (listed.array.items) |row| {
                    const item = try sessionSummary(self.scratch.allocator(), row);
                    try sessions.append(self.scratch.allocator(), try wire.value(self.scratch.allocator(), .{ .sessionId = item.id, .cwd = item.workspace orelse "", .title = item.title, .updatedAt = try wire.isoDate(self.scratch.allocator(), item.updated_at_ms orelse 0) }));
                }
                try self.result(s.request_id, .{ .sessions = sessions.items });
                s.disconnect();
                return;
            }
            if (s.phase == .snapshot) {
                if (eq(kind, "session.snapshot") and direct) {
                    const snap = (try daemon.decodeEvent(self.scratch.allocator(), .@"session.snapshot", p)).@"session.snapshot";
                    if (s.requested_id) |sid| {
                        const actual = snap.session_id;
                        const workspace = try std.Io.Dir.realPathFileAbsoluteAlloc(self.ctx.io, snap.workspace, self.scratch.allocator());
                        const requested = try std.Io.Dir.realPathFileAbsoluteAlloc(self.ctx.io, s.ctx.paths.workspace, self.scratch.allocator());
                        if (!eq(sid, actual) or !eq(workspace, requested)) {
                            try self.invalid(s.request_id, -32602, "Session does not belong to the requested workspace.");
                            s.disconnect();
                            return;
                        }
                    }
                    if (snap.busy) {
                        try self.invalid(s.request_id, -32600, "Session has a running turn.");
                        s.disconnect();
                        return;
                    }
                    s.id = try s.storage.allocator().dupe(u8, snap.session_id);
                    for (s.replay.items) |update| try self.notify(s.id.?, update);
                    s.clearActive();
                    s.phase = .ready;
                    if (s.operation == .load) try self.result(s.request_id, struct {}{}) else try self.result(s.request_id, .{ .sessionId = s.id.? });
                    return;
                }
                if (s.requested_id) |sid| if (eq(text(ev, "session_id"), sid)) {
                    if (try wire.update(self.scratch.allocator(), ev, true)) |u| try s.replay.append(s.active.allocator(), try wire.value(s.active.allocator(), u));
                };
            }
            return;
        }
        const matches = eq(text(ev, "session_id"), s.id.?);
        const status = matches and eq(kind, "daemon.status");
        const state = text(p, "state");
        const was_busy = s.busy;
        if (status) {
            if (eq(state, "running")) s.busy = true;
            if (eq(state, "idle")) s.busy = false;
        }
        if (s.prompt_id == null) return;
        if (matches and s.outcome == null and s.review != .none) {
            // Reviews publish review.result (or a session error), then release
            // their turn slot. They do not emit a prompt's turn.finished.
            const cancelled = s.review == .cancelling;
            if (eq(kind, "review.result")) {
                if (!cancelled) try self.notify(s.id.?, try wire.reviewUpdate(self.scratch.allocator(), p));
                s.outcome = if (cancelled) "interrupted" else "completed";
            } else if (eq(kind, "error")) {
                s.failure = try s.active.allocator().dupe(u8, text(p, "message"));
                s.outcome = if (cancelled) "interrupted" else "failed";
            } else if (status and eq(state, "idle") and (was_busy or cancelled)) {
                s.failure = "Review finished without a result.";
                s.outcome = if (cancelled) "interrupted" else "failed";
            }
        } else if (matches and s.outcome == null) {
            if (eq(kind, "turn.finished")) s.outcome = try s.active.allocator().dupe(u8, text(p, "outcome"));
            if (eq(kind, "error")) s.failure = try s.active.allocator().dupe(u8, text(p, "message"));
            if (eq(kind, "approval.request")) try self.askPermission(s, p);
            if (eq(kind, "system.notice") and core.boolean(p, "reset_stream")) {
                // A discarded delta cannot suppress a snapshot-only retry answer.
                s.sent_text = false;
                s.has_answer = false;
            }
            if (eq(kind, "llm.usage") or eq(kind, "ptc.exec_start")) s.has_answer = false;
            const done = eq(kind, "llm.text_done");
            if (try wire.update(self.scratch.allocator(), ev, done and !s.sent_text)) |u| {
                try self.notify(s.id.?, u);
                if (eq(kind, "llm.text_delta") and text(p, "delta").len > 0) s.sent_text = true;
            }
            if (done) {
                s.sent_text = false;
                s.has_answer = @import("../../core/text.zig").trim(text(p, "text")).len != 0;
            }
        }
        if ((direct and eq(kind, "error")) or (status and (eq(state, "idle") or eq(state, "running")) and s.outcome != null)) {
            const request_id = s.prompt_id.?;
            s.prompt_id = null;
            defer s.clearActive();
            self.clearPermissions(s);
            const outcome = s.outcome orelse "failed";
            // V1 exposes a failed turn and a diagnostic, without a stop-reason
            // field. Only the provider adapters' output-limit diagnostic maps
            // to max_tokens. Unrelated failures must remain JSON-RPC errors.
            if (s.review == .none and status and eq(outcome, "failed") and
                std.mem.startsWith(u8, s.failure, "Model output was truncated at the output token limit ("))
                return self.result(request_id, .{ .stopReason = "max_tokens" });
            if (eq(kind, "error") or (!eq(outcome, "completed") and !eq(outcome, "interrupted"))) {
                return self.internal(request_id, if (s.failure.len > 0) s.failure else if (text(p, "message").len > 0) text(p, "message") else "Prompt failed");
            }
            if (eq(outcome, "completed") and s.review == .none and !s.has_answer)
                return self.internal(request_id, "The model ended its reply without a visible answer.");
            return self.result(request_id, .{ .stopReason = if (eq(outcome, "interrupted")) "cancelled" else "end_turn" });
        }
    }
    fn lost(self: *Bridge, s: *Session, reason: []const u8) !void {
        const was_ready = s.phase == .ready;
        const opening = !was_ready and s.phase != .closed and s.phase != .disconnected;
        s.disconnect();
        if (was_ready) s.phase = .disconnected;
        defer s.clearActive();
        self.clearPermissions(s);
        if (s.prompt_id) |id| {
            s.prompt_id = null;
            try self.internal(id, reason);
        } else if (opening) try self.internal(s.request_id, reason);
    }
    fn askPermission(self: *Bridge, s: *Session, p: V) !void {
        const id = self.next_permission;
        self.next_permission += 1;
        const question = try wire.permission(self.scratch.allocator(), s.id.?, p);
        try self.permissions.append(self.allocator, .{ .id = id, .session = s, .generation = s.generation, .call_id = try s.active.allocator().dupe(u8, question.call_id) });
        try self.send(.{ .jsonrpc = "2.0", .id = id, .method = "session/request_permission", .params = question.params });
    }
    fn permissionResponse(self: *Bridge, frame: V) !void {
        for (self.permissions.items, 0..) |permission, i| {
            if (!wire.sameId(field(frame, "id"), .{ .integer = permission.id })) continue;
            _ = self.permissions.swapRemove(i);
            const s = permission.session;
            if (s.prompt_id != null and s.outcome == null and s.generation == permission.generation) if (s.connection) |*conn| {
                conn.sendCommand(.{ .@"approval.resolve" = .{ .call_id = permission.call_id, .decision = if (wire.approved(frame)) .allow else .reject } }) catch try self.lost(s, "Daemon disconnected while waiting for a reply");
            };
            return;
        }
    }
    fn clearPermissions(self: *Bridge, s: *Session) void {
        var i: usize = 0;
        while (i < self.permissions.items.len) {
            if (self.permissions.items[i].session == s) _ = self.permissions.swapRemove(i) else i += 1;
        }
    }
};

test {
    _ = wire;
}
test "ACP multiplexes prompts, permission responses, cancellation and close on real sockets" {
    try @import("acp_tests.zig").exercise(Bridge, Session);
}

test "ACP distinguishes empty replies, retry snapshots, output limits and unrelated errors" {
    try @import("acp_tests.zig").incompleteReplies(Bridge, Session);
}

test "ACP loads replay only after workspace validation and isolates failed opens" {
    try @import("acp_tests.zig").opening(Bridge, Session);
}

test "ACP resolves session/load \"latest\" to the real id before validating the snapshot" {
    try @import("acp_tests.zig").latest(Bridge, Session);
}

test "ACP distinguishes client close from daemon disconnect and preserves session identity on disconnect" {
    try @import("acp_tests.zig").disconnect_and_close(Bridge, Session);
}

test "ACP releases streamed frames, completed turns and closed sessions" {
    try @import("acp_tests.zig").lifetimes(Bridge, Session);
}

test "ACP routes review prompts and finishes structured results and cancellations on the daemon socket" {
    try @import("acp_tests.zig").review(Bridge, Session);
}
