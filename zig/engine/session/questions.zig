//! Transient questions belong to the root session. The host call owns its
//! pending entry until it wakes. The root mutex guards registration, replay,
//! and resolution, and the kernel's per-call cancellation wakes the same cond.
const std = @import("std");
const Session = @import("session.zig").Session;
const CancelToken = @import("../../core/process.zig").CancelToken;
const wire = @import("../../core/protocol/wire.zig");
const frames = @import("../../core/protocol/frames.zig");
const S = []const u8;
const Status = @FieldType(@FieldType(wire.EventPayload, "question.resolved"), "status");

const Pending = struct {
    id: S,
    payload: S,
    status: ?Status = null,
    answer_json: ?[]u8 = null,
};

pub const Questions = struct {
    clients: usize = 0,
    next: u64 = 1,
    pending: std.ArrayList(*Pending) = .empty,

    pub fn attach(s: *Session) void {
        s.mutex.lockUncancelable(s.rt.io);
        defer s.mutex.unlock(s.rt.io);
        s.questions.clients += 1;
    }

    pub fn detach(s: *Session) void {
        s.mutex.lockUncancelable(s.rt.io);
        defer s.mutex.unlock(s.rt.io);
        s.questions.clients -= 1;
        if (s.questions.clients != 0) return;
        for (s.questions.pending.items) |item| {
            if (item.status == null) item.status = .unavailable;
        }
        s.cond.broadcast(s.rt.io);
    }

    pub fn replay(s: *Session, ctx: anytype, comptime cb: fn (@TypeOf(ctx), S) void) void {
        s.mutex.lockUncancelable(s.rt.io);
        defer s.mutex.unlock(s.rt.io);
        for (s.questions.pending.items) |item| {
            if (item.status == null) cb(ctx, item.payload);
        }
    }

    pub fn resolve(s: *Session, id: S, answer: ?S) !bool {
        s.mutex.lockUncancelable(s.rt.io);
        defer s.mutex.unlock(s.rt.io);
        for (s.questions.pending.items) |item| {
            if (item.status != null or !std.mem.eql(u8, item.id, id)) continue;
            if (answer) |text| {
                if (std.mem.trim(u8, text, " \r\n\t").len == 0) return error.EmptyAnswer;
                item.answer_json = try std.json.Stringify.valueAlloc(s.allocator, text, .{});
            }
            item.status = if (answer != null) .answered else .cancelled;
            s.cond.broadcast(s.rt.io);
            return true;
        }
        return false;
    }

    pub fn ask(origin: *Session, token: *CancelToken, args: std.json.ObjectMap) ![]u8 {
        const question = frames.getStringField(args, "question") orelse return error.MissingQuestion;
        if (std.mem.trim(u8, question, " \r\n\t").len == 0) return error.EmptyQuestion;
        const s = origin.root();
        const a = s.allocator;
        const io = s.rt.io;
        var options: std.ArrayList(S) = .empty;
        defer options.deinit(a);
        if (args.get("options")) |values| switch (values) {
            .null => {},
            .array => |list| for (list.items) |v| {
                if (v != .string or std.mem.trim(u8, v.string, " \r\n\t").len == 0) return error.InvalidOptions;
                try options.append(a, v.string);
            },
            else => return error.InvalidOptions,
        };

        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        const q = &s.questions;
        if (origin.isCancelled() or token.isCancelled()) return error.Interrupted;
        if (q.clients == 0) return a.dupe(u8, "null");
        const id = try a.print("{s}:q{d}", .{ origin.id, q.next });
        defer a.free(id);
        q.next += 1;
        const payload = try wire.encodeEventPayload(a, .{ .@"question.request" = .{
            .call_id = id,
            .session_id = origin.id,
            .question = question,
            .options = options.items,
        } });
        defer a.free(payload);
        var item: Pending = .{ .id = id, .payload = payload };
        try q.pending.append(a, &item);
        defer _ = q.pending.orderedRemove(std.mem.indexOfScalar(*Pending, q.pending.items, &item).?);
        s.emitJson(.@"question.request", payload, false);
        const status: Status = while (!origin.isCancelled() and !token.isCancelled()) {
            if (item.status) |done| break done;
            s.cond.waitUncancelable(io, &s.mutex);
        } else .interrupted;
        s.emitEvent(.{ .@"question.resolved" = .{ .call_id = id, .session_id = origin.id, .status = status } }, false);
        if (status == .interrupted) {
            if (item.answer_json) |answer| a.free(answer);
            return error.Interrupted;
        }
        return item.answer_json orelse try a.dupe(u8, "null");
    }
};

test "questions wake on the first answer, last detach or host cancellation" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var rt: @import("../runtime.zig").Runtime = undefined;
    rt.io = io;
    rt.stopping = .init(false);
    var s: Session = undefined;
    s.rt = &rt;
    s.allocator = a;
    s.id = try a.dupe(u8, "root");
    defer a.free(s.id);
    s.parent = null;
    s.questions = .{};
    defer s.questions.pending.deinit(a);
    s.mutex = .init;
    s.cond = .init;
    s.turn = .init(io, &s.mutex);
    defer s.turn.deinit(a);
    s.event_log = try .init(a, io, "unused", 0, .full_access);
    defer s.event_log.deinit();

    const Probe = struct {
        session: *Session,
        args: std.json.ObjectMap,
        token: CancelToken = .{},
        sent: std.Io.Event = .unset,
        result: ?[]u8 = null,
        failure: ?anyerror = null,

        fn publish(ctx: ?*anyopaque, _: S, frame: S) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.indexOf(u8, frame, "question.request") != null) self.sent.set(std.testing.io);
        }

        fn run(self: *@This()) void {
            self.result = self.session.askUser(&self.token, self.args) catch |err| {
                self.failure = err;
                return;
            };
        }
    };
    const args = try std.json.parseFromSlice(std.json.Value, a,
        \\{"question":"Which?","options":["one","two"]}
    , .{});
    defer args.deinit();
    var token: CancelToken = .{};
    const offline = try s.askUser(&token, args.value.object);
    defer a.free(offline);
    try std.testing.expectEqualStrings("null", offline);
    rt.publish_fn = Probe.publish;
    for ([_]Status{ .answered, .cancelled, .unavailable, .interrupted }) |status| {
        var probe: Probe = .{ .session = &s, .args = args.value.object };
        rt.publish_ctx = &probe;
        defer if (probe.result) |value| a.free(value);
        Questions.attach(&s);
        Questions.attach(&s);
        {
            const worker = try std.Thread.spawn(.{}, Probe.run, .{&probe});
            defer worker.join();
            errdefer {
                probe.token.cancel();
                s.mutex.lockUncancelable(io);
                s.cond.broadcast(io);
                s.mutex.unlock(io);
            }
            try probe.sent.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } });
            Questions.detach(&s);
            const id = try a.dupe(u8, s.questions.pending.items[0].id);
            defer a.free(id);
            switch (status) {
                .answered, .cancelled => {
                    try std.testing.expect(try Questions.resolve(&s, id, if (status == .answered) "custom" else null));
                    try std.testing.expect(!try Questions.resolve(&s, id, "duplicate"));
                },
                .interrupted => probe.token.cancel(),
                .unavailable => {},
            }
            Questions.detach(&s);
        }
        try std.testing.expectEqual(0, s.questions.pending.items.len);
        if (status == .interrupted) {
            try std.testing.expectEqual(error.Interrupted, probe.failure.?);
        } else {
            try std.testing.expectEqualStrings(if (status == .answered) "\"custom\"" else "null", probe.result.?);
        }
    }
}
