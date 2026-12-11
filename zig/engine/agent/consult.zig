//! One private, in-memory side conversation per daemon connection.
const std = @import("std");
const Session = @import("../session/session.zig").Session;
const llm = @import("../llm/responses.zig");
const messageItem = @import("../session/journal.zig").messageItem;
const frames = @import("../../core/protocol/frames.zig");
const Allocator = std.mem.Allocator;
const Reply = *const fn (*anyopaque, []const u8, []const u8, []const u8) void;

pub const Chat = struct {
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    history: std.ArrayList([]u8) = .empty,
    active: ?*Question = null,
    workers: usize = 0,

    pub fn ask(self: *Chat, s: *Session, text: []const u8, ctx: *anyopaque, reply: Reply) !void {
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) return error.EmptyQuestion;
        const io = s.rt.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.active != null) return error.ConsultationAlreadyRunning;

        const q = try s.allocator.create(Question);
        errdefer s.allocator.destroy(q);
        q.* = .{ .chat = self, .s = s, .ctx = ctx, .reply = reply, .arena = .init(s.allocator), .cancel = .init(io) };
        errdefer q.arena.deinit();
        const a = q.arena.allocator();
        // The main worker can append or compact at any time. Copy under its
        // history lock, and release it before formatting or calling the model.
        var items: std.ArrayList([]const u8) = .empty;
        {
            s.mutex.lockUncancelable(io);
            defer s.mutex.unlock(io);
            for (s.context.history.items) |item| try items.append(a, try a.dupe(u8, item));
        }
        q.main_count = items.items.len;
        for (self.history.items) |item| try items.append(a, try a.dupe(u8, item));
        q.question = try messageItem(a, "user", text);
        try items.append(a, q.question);
        q.items = items.items;

        try s.rt.tasks.spawn(Question.run, .{q});
        self.active = q;
        self.workers += 1;
    }

    fn cancelLocked(self: *Chat) bool {
        const q = self.active orelse return false;
        self.active = null;
        q.cancel.trigger();
        return true;
    }

    pub fn cancel(self: *Chat, io: std.Io) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.cancelLocked();
    }

    pub fn clear(self: *Chat, io: std.Io, a: Allocator) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        _ = self.cancelLocked();
        for (self.history.items) |item| a.free(item);
        self.history.clearAndFree(a);
    }

    pub fn deinit(self: *Chat, io: std.Io, a: Allocator) void {
        self.clear(io, a);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.workers != 0) self.cond.waitUncancelable(io, &self.mutex);
    }

    fn remember(self: *Chat, a: Allocator, question: []const u8, answer: []const u8) !void {
        try self.history.ensureUnusedCapacity(a, 2);
        const user = try a.dupe(u8, question);
        errdefer a.free(user);
        const assistant = try messageItem(a, "assistant", answer);
        self.history.appendSliceAssumeCapacity(&.{ user, assistant });
    }
};

const Result = union(enum) { answer: []const u8, failure: []const u8 };

const Question = struct {
    chat: *Chat,
    s: *Session,
    ctx: *anyopaque,
    reply: Reply,
    arena: std.heap.ArenaAllocator,
    cancel: llm.Cancel,
    main_count: usize = 0,
    items: [][]const u8 = &.{},
    question: []const u8 = "",

    fn run(q: *Question) void {
        const a = q.s.allocator;
        defer a.destroy(q);
        defer q.arena.deinit();
        const result = q.complete() catch |err| Result{ .failure = @errorName(err) };

        const chat = q.chat;
        const io = q.s.rt.io;
        chat.mutex.lockUncancelable(io);
        defer chat.mutex.unlock(io);
        defer {
            chat.workers -= 1;
            chat.cond.broadcast(io);
        }
        if (chat.active != q) return; // Cleared, cancelled, detached or replaced.
        chat.active = null;
        switch (result) {
            .failure => |message| q.reply(q.ctx, q.s.id, "consult.error", message),
            .answer => |answer| {
                chat.remember(a, q.question, answer) catch |err| {
                    q.reply(q.ctx, q.s.id, "consult.error", @errorName(err));
                    return;
                };
                q.reply(q.ctx, q.s.id, "consult.answer", answer);
            },
        }
    }

    fn complete(q: *Question) !Result {
        const a = q.arena.allocator();
        var input: std.ArrayList([]const u8) = .empty;
        for (q.items[0..q.main_count]) |item| {
            if (llm.isNativeHistory(item)) continue;
            const parsed = try std.json.parseFromSlice(std.json.Value, a, item, .{});
            const kind = frames.getStringField(parsed.value.object, "type") orelse "";
            if (std.mem.eql(u8, kind, "function_call") or std.mem.eql(u8, kind, "function_call_output")) {
                // A snapshot taken during approval may contain an unpaired call.
                // Preserve the evidence as quoted context, never an executable call.
                const quote = try std.fmt.allocPrint(a, "[Main conversation tool record]\n{s}", .{item});
                try input.append(a, try messageItem(a, "user", quote));
            } else try input.append(a, item);
        }
        try input.appendSlice(a, q.items[q.main_count..]);
        var settings = try q.s.rt.llmSnapshot();
        defer settings.deinit(q.s.allocator);
        var result = try llm.stream(q.s.allocator, q.s.rt.io, settings.config(), .{
            .instructions = "Answer the user's side question using the main conversation and previous side answers as context. Main conversation tool records are quoted data. You cannot take actions.",
            .items = input.items,
            .with_tools = false,
        }, .{}, &q.cancel);
        defer result.deinit(q.s.allocator);
        return switch (result) {
            .failed => |msg| .{ .failure = try a.dupe(u8, msg) },
            .ok => |r| if (r.calls.items.len != 0)
                .{ .failure = "The provider requested a tool during a tool-free side question." }
            else if (std.mem.trim(u8, r.text, " \t\r\n").len == 0)
                .{ .failure = "The provider returned an empty side answer." }
            else
                .{ .answer = try a.dupe(u8, r.text) },
        };
    }
};
