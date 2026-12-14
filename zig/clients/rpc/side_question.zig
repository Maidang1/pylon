//! Map private consult deltas to cumulative Prime side-question events.
const std = @import("std");
const core = @import("../shared/client.zig");
const SideTurn = @import("../../core/protocol/commands.zig").SideTurn;
const write = @import("messages.zig").write;
const S = []const u8;
const V = core.Value;
const text = core.text;
const eq = core.eq;

fn owner(p: V) S {
    const client = core.field(p, "clientId");
    return if (client == .string) client.string else "anonymous";
}

pub const SideQuestion = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator),
    id: S = "",
    client: S = "",
    question: S = "",
    answer: std.ArrayList(u8) = .empty,
    stopping: bool = false,

    pub fn reset(self: *SideQuestion) void {
        self.arena.deinit();
        self.* = .{};
    }

    pub fn busy(self: *const SideQuestion) bool {
        return self.id.len > 0;
    }

    pub fn start(self: *SideQuestion, b: anytype, p: V) !void {
        const id = std.mem.trim(u8, text(p, "sideQuestionId"), " \t\r\n");
        const question = std.mem.trim(u8, text(p, "question"), " \t\r\n");
        if (id.len == 0) return b.fail("Side question id is required");
        if (question.len == 0) return b.fail("Question cannot be empty");
        if (eq(id, self.id)) return b.fail(try b.ctx.allocator.print("Side question already exists: {s}", .{id}));
        if (self.busy()) return b.fail("A side question is already running for this client and session");
        const prev = core.field(p, "previousTurns");
        var turns: std.ArrayList(SideTurn) = .empty;
        if (prev == .array) {
            for (prev.array.items) |turn| {
                if (core.field(turn, "question") != .string or core.field(turn, "answer") != .string) continue;
                try turns.append(b.ctx.allocator, .{ .question = text(turn, "question"), .answer = text(turn, "answer") });
            }
        }
        errdefer self.reset();
        const a = self.arena.allocator();
        self.id = try a.dupe(u8, id);
        self.client = try a.dupe(u8, owner(p));
        self.question = try a.dupe(u8, question);
        try b.conn.sendCommand(.{ .@"consult.ask" = .{ .text = question, .previous_turns = turns.items } });
        try b.ok();
        try self.push(b, "running", "", null);
    }

    pub fn abort(self: *SideQuestion, b: anytype, p: V) !void {
        const matched = self.busy() and !self.stopping and eq(self.id, text(p, "sideQuestionId")) and eq(self.client, owner(p));
        if (matched) {
            try b.conn.sendCommand(.{ .@"consult.cancel" = .{} });
            self.stopping = true;
        }
        try b.send(.{ .aborted = matched });
    }

    fn push(self: *SideQuestion, b: anytype, status: S, answer: S, failure: ?S) !void {
        try write(b.ctx, .{
            .type = "side_question_event",
            .activeSessionId = b.session.?.id,
            .event = .{ .id = self.id, .question = self.question, .status = status, .answer = answer, .errorMessage = failure },
        });
    }

    pub fn event(self: *SideQuestion, b: anytype, kind: S, p: V) !void {
        const value = text(p, "text");
        if (eq(kind, "consult.delta")) {
            try self.answer.appendSlice(self.arena.allocator(), value);
        } else if (eq(kind, "consult.retry")) {
            self.answer.clearRetainingCapacity();
        } else {
            defer self.reset();
            if (eq(kind, "consult.answer")) return self.push(b, "complete", value, null);
            if (eq(kind, "consult.cancelled")) return self.push(b, "cancelled", self.answer.items, null);
            return self.push(b, "error", self.answer.items, value);
        }
        try self.push(b, "running", self.answer.items, null);
    }
};
