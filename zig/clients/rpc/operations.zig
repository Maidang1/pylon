//! Session-local work whose replies can arrive after later stdin requests.
//! Only the daemon executes commands or owns an interactive permission decision.
const std = @import("std");
const core = @import("../shared/client.zig");
const messages = @import("messages.zig");
const S = []const u8;
const V = core.Value;
const eq = core.eq;
const text = core.text;
const field = core.field;
const write = messages.write;

// The CLI frees the input arena after each line. Retain only this request's
// correlation and state until its native terminal event.
pub const Request = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator),
    id: ?V = null,
    command: S = "",

    pub fn capture(r: *Request, b: anytype) !void {
        const a = r.arena.allocator();
        r.command = try a.dupe(u8, b.command);
        if (b.id) |id| r.id = try messages.value(a, id);
    }

    pub fn success(r: *const Request, ctx: *core.Context, data: anytype) !void {
        try write(ctx, .{ .id = r.id, .type = "response", .command = r.command, .success = true, .data = data });
    }

    pub fn failure(r: *const Request, ctx: *core.Context, reason: S) !void {
        if (eq(r.command, "prompt")) return write(ctx, .{ .type = "error", .message = reason });
        try write(ctx, .{ .id = r.id, .type = "response", .command = r.command, .success = false, .@"error" = reason });
    }
};

pub const Bash = struct {
    request: Request = .{},
    command: S = "",
    run_id: ?S = null,
    transient: bool = false,
    exclude: bool = false,
    streamed: bool = false,
    started: bool = false,
    denied: bool = false,
    stopping: bool = false,
    preview: std.ArrayList(u8) = .empty,

    pub fn busy(self: *const Bash) bool {
        return self.command.len > 0;
    }

    pub fn reset(self: *Bash) void {
        self.request.arena.deinit();
        self.* = .{};
    }

    pub fn start(self: *Bash, b: anytype, p: V) !void {
        if (self.busy()) return b.fail("A bash command is already running");
        const command = text(p, "command");
        if (std.mem.trim(u8, command, " \t\r\n").len == 0 or std.mem.findScalar(u8, command, 0) != null)
            return b.fail("Bash requires a nonempty command without NUL bytes");
        for ([_]S{ "transient", "excludeFromContext" }) |name| {
            const option = field(p, name);
            if (option != .null and option != .bool) return b.fail("transient and excludeFromContext must be booleans");
        }
        errdefer self.reset();
        try self.request.capture(b);
        const a = self.request.arena.allocator();
        self.command = try a.dupe(u8, command);
        self.streamed = eq(b.command, "execute_bash");
        self.exclude = core.boolean(p, "excludeFromContext");
        self.transient = core.boolean(p, "transient");
        if (field(p, "runId") == .string) self.run_id = try a.dupe(u8, text(p, "runId"));
        // consult.bash checks the live session policy, sandbox and hooks and
        // has its own cancellation token. shell.exec would start a model turn.
        try b.conn.sendCommand(.{ .@"consult.bash" = .{ .command = command, .exclude_from_context = true } });
    }

    pub fn cancel(self: *Bash, b: anytype) !void {
        if (!self.busy() or self.stopping or self.denied) return;
        try b.conn.sendCommand(.{ .@"consult.cancel" = .{} });
        self.stopping = true;
    }

    fn publish(b: anytype, payload: anytype) !void {
        try write(b.ctx, .{ .type = "session_event", .activeSessionId = b.session.?.id, .event = payload });
    }

    fn end(self: *Bash, b: anytype, exit_code: ?i64, cancelled: bool, truncated: bool, failure: ?S, output: ?S) !void {
        try publish(b, .{
            .type = "bash_end",
            .exitCode = if (exit_code) |n| V{ .integer = n } else V.null,
            .cancelled = cancelled,
            .truncated = truncated,
            .errorMessage = failure,
            .output = output,
            .runId = self.run_id,
            .transient = if (self.transient) @as(?bool, true) else null,
        });
    }

    pub fn event(self: *Bash, b: anytype, kind: S, p: V) !void {
        if (!self.busy()) return;
        const r = &self.request;
        const s = b.session.?;
        if (eq(kind, "consult.bash.approval")) {
            if (self.stopping) return;
            self.denied = true;
            try b.conn.sendCommand(.{ .@"consult.bash.resolve" = .{ .call_id = @intCast(core.integer(p, "call_id")), .allow = false } });
        } else if (eq(kind, "consult.bash.start")) {
            self.started = true;
            if (self.streamed) {
                try publish(b, .{
                    .type = "bash_start",
                    .command = self.command,
                    .excludeFromContext = self.exclude,
                    .runId = self.run_id,
                    .transient = if (self.transient) @as(?bool, true) else null,
                });
                try write(b.ctx, .{ .type = "response", .id = r.id, .command = r.command, .success = true });
            }
        } else if (eq(kind, "consult.bash.delta")) {
            const chunk = text(p, "text");
            try self.preview.appendSlice(r.arena.allocator(), chunk);
            if (self.streamed) try publish(b, .{ .type = "bash_output", .chunk = chunk });
        } else if (eq(kind, "consult.error")) {
            defer self.reset();
            const reason = if (self.denied) "Bash requires interactive approval. Prime RPC rejected the request without running it." else text(p, "text");
            if (self.streamed and self.started) return self.end(b, null, false, false, reason, null);
            return r.failure(b.ctx, reason);
        } else if (eq(kind, "consult.bash.end") or eq(kind, "consult.cancelled")) {
            defer self.reset();
            const cancelled = eq(kind, "consult.cancelled");
            if (self.streamed and !self.started) return r.failure(b.ctx, "Bash cancelled before execution");
            const output = if (cancelled) self.preview.items else text(p, "text");
            const exit_code: ?i64 = if (cancelled) null else core.integer(p, "exit_code");
            const truncated = core.boolean(p, "truncated") or (cancelled and output.len > 50 * 1024);
            if (!self.transient and self.started) {
                const a = s.arena.allocator();
                const row = try messages.value(a, .{
                    .role = "bashExecution",
                    .command = self.command,
                    .output = output,
                    .exitCode = exit_code,
                    .cancelled = cancelled,
                    .truncated = truncated,
                    .timestamp = std.Io.Clock.real.now(b.ctx.io).toMilliseconds(),
                    .excludeFromContext = if (self.exclude) @as(?bool, true) else null,
                });
                try s.history.rows.append(a, row);
                if (!self.exclude) try s.bash_context.append(a, row);
            }
            // The live preview caps at 50 KiB; hand the authoritative final
            // tail to streaming clients when their preview was truncated.
            if (self.streamed) return self.end(b, exit_code, cancelled, truncated, null, if (!cancelled and truncated) output else null);
            try r.success(b.ctx, .{ .output = output, .exitCode = exit_code, .cancelled = cancelled, .truncated = truncated });
        }
    }
};

// Pylon serializes manual compaction and refinement in the session's turn
// slot. A native response frame may arrive long after the initial command.
pub const Maintenance = struct {
    request: Request = .{},
    instructions: ?S = null,
    global: bool = false,
    started: bool = false,
    stopping: bool = false,
    interrupted: bool = false,
    result: V = .null,
    failure: ?S = null,
    notice: ?S = null,

    pub fn busy(self: *const Maintenance) bool {
        return self.request.command.len > 0;
    }
    pub fn compacting(self: *const Maintenance) bool {
        return self.busy() and !eq(self.request.command, "refine");
    }
    pub fn reset(self: *Maintenance) void {
        self.request.arena.deinit();
        self.* = .{};
    }

    pub fn start(self: *Maintenance, b: anytype, focus: S, global: bool) !void {
        if (self.busy() or b.session.?.active) return b.fail("Wait for the current operation before starting compaction or refinement.");
        errdefer self.reset();
        try self.request.capture(b);
        self.global = global;
        if (self.compacting()) {
            if (focus.len > 0) self.instructions = try self.request.arena.allocator().dupe(u8, focus);
            try write(b.ctx, .{ .type = "compaction_start", .reason = "requested", .customInstructions = self.instructions });
            try b.conn.sendCommand(.{ .@"compact.run" = .{ .focus = focus } });
        } else {
            try b.conn.sendCommand(.{ .@"refine.run" = .{ .global = global, .instructions = focus } });
        }
        // Neither native command has an admission ack. Drain only through a
        // flush barrier to attribute direct errors before accepting an abort.
        try b.conn.sendCommand(.{ .@"rpc.flush" = .{ .request_id = "maintenance" } });
        while (true) {
            const ev = try b.conn.nextAlloc(b.ctx.allocator, 10_000) orelse return b.fail("Timed out waiting for command admission");
            const kind = text(ev, "type");
            const p = field(ev, "payload");
            if (eq(kind, "rpc.flushed") and eq(text(p, "request_id"), "maintenance")) break;
            if (eq(kind, "error") and core.integer(ev, "seq") == 0 and self.busy()) {
                self.failure = text(p, "message");
                try self.finish(b);
            } else try b.event(ev);
        }
    }

    pub fn cancel(self: *Maintenance, b: anytype) !void {
        // Never interrupt a different turn after a committed summary.
        if (!self.started or self.stopping or self.result != .null or self.failure != null) return;
        try b.conn.sendCommand(.{ .@"stream.interrupt" = .{} });
        self.stopping = true;
    }

    pub fn event(self: *Maintenance, b: anytype, kind: S, p: V, seq: i64) !void {
        const a = self.request.arena.allocator();
        if (eq(kind, "daemon.status")) {
            if (eq(text(p, "state"), "running")) {
                self.started = true;
            } else if (self.started and eq(text(p, "state"), "idle")) try self.finish(b);
        } else if (self.started) {
            if (eq(kind, "error")) {
                self.failure = try a.dupe(u8, text(p, "message"));
            } else if (eq(kind, "system.notice")) {
                const notice = text(p, "text");
                if (eq(notice, "Compaction interrupted.") or eq(notice, "Refine interrupted.")) self.interrupted = true;
                self.notice = try a.dupe(u8, notice);
            } else if (self.compacting() and eq(kind, "compact.summary")) {
                // Manual compaction result metadata only; the shared event
                // path applies the summary to the transcript.
                const s = b.session.?;
                self.result = try messages.value(a, .{
                    .summary = text(p, "summary"),
                    .firstKeptEntryId = try a.print("{d}", .{seq}),
                    .tokensBefore = s.history.context_tokens,
                });
            } else if (!self.compacting() and (eq(kind, "harness.refine_proposal") or eq(kind, "refine.proposals"))) {
                self.result = try messages.value(a, p);
            }
        }
    }

    fn finish(self: *Maintenance, b: anytype) !void {
        defer self.reset();
        const r = &self.request;
        const ctx = b.ctx;
        const aborted = self.result == .null and (self.interrupted or (self.stopping and self.failure == null));
        if (self.compacting()) {
            try write(ctx, .{ .type = "compaction_end", .reason = "requested", .aborted = aborted, .willRetry = false, .result = self.result, .customInstructions = self.instructions });
            if (aborted) return r.failure(ctx, "Compaction aborted");
            if (self.failure) |msg| return r.failure(ctx, msg);
            if (self.result == .null) return r.failure(ctx, "Session is too short to compact — try again once it grows");
            if (!eq(r.command, "prompt")) try r.success(ctx, self.result);
        } else {
            if (aborted) return r.failure(ctx, "Refinement aborted");
            if (self.failure) |msg| return r.failure(ctx, msg);
            if (self.result == .null) return r.failure(ctx, self.notice orelse "Refinement returned no proposal result");
            const rows = field(self.result, "proposals");
            if (self.notice) |msg| {
                if (rows == .array and rows.array.items.len == 0 and std.mem.startsWith(u8, msg, "Dropped invalid /refine"))
                    return r.failure(ctx, msg);
            }
            try r.success(ctx, try proposals(ctx.allocator, self.result, self.global, null, self.notice));
        }
    }
};

pub fn proposals(a: std.mem.Allocator, payload: V, global: bool, rollback: ?S, notice: ?S) !V {
    const rows = field(payload, "proposals");
    if (rows != .array) return error.InvalidRefinementResult;
    const review = rows.array.items.len > 0;
    const first = if (review) rows.array.items[0] else V.null;
    const scope = text(first, "scope");
    // A generated proposal is not a committed revision. Only a native
    // reviewer can approve a particular proposal ID.
    return messages.value(a, .{
        .status = @as(S, if (review) "pending_review" else "no_changes"),
        .requiresReview = review,
        .proposals = rows,
        .id = if (review) text(first, "id") else @as(?S, null),
        .scope = if (scope.len > 0) scope else @as(S, if (global) "global" else "local"),
        .summary = text(first, "summary"),
        .rationale = text(first, "rationale"),
        .expectedOutcome = text(first, "expectedOutcome"),
        .appliedEdits = &[_]V{},
        .rollbackOf = rollback,
        .notice = notice,
    });
}
