//! Pending controller replies stay on the same event loop as cancellation.
const std = @import("std");
const core = @import("../shared/client.zig");
const autonomous = @import("../../core/protocol/autonomous.zig");
const Request = @import("operations.zig").Request;
const messages = @import("messages.zig");
const V = core.Value;
const S = []const u8;
const eq = core.eq;
const field = core.field;
const text = core.text;
const heap = std.heap.smp_allocator;

const Wait = struct {
    request: Request = .{},
    children: bool,
    headless: bool,
    deadline: ?i64,
};

fn now(ctx: *core.Context) i64 {
    return std.Io.Timestamp.now(ctx.io, .awake).toMilliseconds();
}

fn active(row: V) bool {
    const status = text(row, "status");
    return eq(status, "running") or eq(status, "queued");
}

pub fn liveChildren(s: anytype) bool {
    if (s.children == .array) for (s.children.array.items) |row| {
        if (!eq(text(row, "session_id"), s.id) and active(row)) return true;
    };
    return false;
}

pub const Completion = struct {
    prompt: ?Request = null,
    waits: std.ArrayList(Wait) = .empty,
    jobs: usize = 0,
    last_error: ?S = null,
    status: ?autonomous.Status = null,

    pub fn updateStatus(self: *Completion, a: std.mem.Allocator, payload: V) !void {
        const state = field(payload, "autonomous");
        self.status = if (state == .object)
            try std.json.parseFromValueLeaky(autonomous.Status, a, state, .{ .allocate = .alloc_always, .ignore_unknown_fields = true })
        else
            null;
    }

    pub fn deinit(self: *Completion) void {
        self.clearPrompt();
        for (self.waits.items) |*item| item.request.arena.deinit();
        self.waits.deinit(heap);
    }

    pub fn updateJobs(self: *Completion, payload: V) void {
        self.jobs = 0;
        const tasks = field(payload, "tasks");
        if (tasks == .array) for (tasks.array.items) |row| {
            if (!eq(text(row, "kind"), "subagent") and active(row)) self.jobs += 1;
        };
    }

    pub fn clearPrompt(self: *Completion) void {
        if (self.prompt) |*request| request.arena.deinit();
        self.prompt = null;
    }

    pub fn finishPrompt(self: *Completion, ctx: *core.Context) !void {
        if (self.prompt) |*request| {
            defer self.clearPrompt();
            if (self.last_error) |err| return request.failure(ctx, err);
            try messages.write(ctx, .{ .type = "response", .id = request.id, .command = request.command, .success = true });
        }
    }

    pub fn start(self: *Completion, b: anytype, p: V) !void {
        const timeout = field(p, "timeoutMs");
        if (timeout != .null and (timeout != .integer or timeout.integer < 0))
            return b.fail("timeoutMs must be a non-negative integer");
        const children = field(p, "waitForRlmQuiescence");
        if (children != .null and children != .bool) return b.fail("waitForRlmQuiescence must be a boolean");
        var item = Wait{
            .headless = eq(b.command, "wait_for_headless_completion"),
            .children = core.boolean(p, "waitForRlmQuiescence"),
            .deadline = if (timeout == .integer) now(b.ctx) +| timeout.integer else null,
        };
        {
            errdefer item.request.arena.deinit();
            try item.request.capture(b);
            try self.waits.append(heap, item);
        }
        try self.poll(b);
    }

    pub fn poll(self: *Completion, b: anytype) !void {
        if (self.waits.items.len == 0) return;
        const s = b.session.?;
        const current = now(b.ctx);
        const idle = !s.active and !s.bash.busy() and !s.maintenance.busy() and !s.resume_pending;
        var index: usize = 0;
        while (index < self.waits.items.len) {
            const w = &self.waits.items[index];
            const settled = idle and (!w.children or !liveChildren(s));
            if (!settled and current < (w.deadline orelse std.math.maxInt(i64))) {
                index += 1;
                continue;
            }
            var done = self.waits.orderedRemove(index);
            defer done.request.arena.deinit();
            const req = &done.request;
            if (!settled) {
                try req.success(b.ctx, .{ .timedOut = true });
            } else if (done.headless) {
                const shells = @import("kernel_bash.zig").liveCount(b) catch |err| switch (err) {
                    error.CommandFailed => {
                        try req.failure(b.ctx, b.ctx.last_error orelse "Could not query kernel shells");
                        continue;
                    },
                    else => return err,
                };
                const state = self.status orelse autonomous.Status{ .reason = "disabled", .limits = .{} };
                const limits = state.limits;
                var attempts = V{ .object = .empty };
                for (state.gates) |gate| {
                    try attempts.object.put(b.ctx.allocator, gate.command, .{ .integer = @intCast(gate.attempts) });
                }
                try req.success(b.ctx, .{
                    .enabled = self.status != null,
                    .outstandingBackgroundJobs = self.jobs + shells,
                    .lastTurnError = self.last_error,
                    .continuationsUsed = state.continuations_used,
                    .subagentKeepAliveMs = if (self.status != null) @as(?u32, limits.subagent_keep_alive_ms) else null,
                    .turnsUsed = state.turns_used,
                    .tokensUsed = state.tokens_used,
                    .reason = state.reason,
                    .limits = .{
                        .maxContinuations = limits.max_continuations,
                        .maxTurns = limits.max_turns,
                        .maxTokens = limits.max_tokens,
                        .timeoutMs = limits.timeout_ms,
                    },
                    .gates = .{ .commands = limits.gates, .maxRetries = limits.gate_retries, .timeoutMs = limits.gate_timeout_ms },
                    .gateAttempts = attempts,
                });
            } else {
                try messages.write(b.ctx, .{ .type = "response", .id = req.id, .command = req.command, .success = true });
            }
        }
    }
};
