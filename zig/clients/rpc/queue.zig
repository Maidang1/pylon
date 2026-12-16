//! The native queue is a read-only prefix of each RPC lane. Only the
//! remaining local suffix is eligible for submission by this controller.
const std = @import("std");
const core = @import("../shared/client.zig");
const pending = @import("../../core/protocol/pending.zig");
const A = std.mem.Allocator;
const S = []const u8;
const V = core.Value;
const Image = @import("../../core/image_url.zig").Image;
const List = std.ArrayList(Item);

pub const Item = struct {
    body: S,
    label: S = "",
    priority: enum(u2) { background, user, pinned } = .user,
    forced_batch: bool = false,
    visible: bool = true,
    direct: bool = false,
    key: S = "",
    custom_json: S = "",
    admission: S = "",
    images: []const S = &.{},

    pub fn standalone(item: Item) bool {
        return item.direct or item.custom_json.len != 0;
    }

    pub fn caption(item: Item) S {
        return if (item.label.len == 0) item.body else item.label;
    }

    // Restore and manual moves retain their order. New arrivals may
    // pass only a strictly lower-priority suffix of the same lane.
    pub fn enqueue(item: Item, a: A, lane: *List) !void {
        var i = lane.items.len;
        while (i > 0 and @backingInt(lane.items[i - 1].priority) < @backingInt(item.priority)) i -= 1;
        try lane.insert(a, i, item);
    }

    pub fn dupe(item: Item, a: A) !Item {
        const urls = try a.alloc(S, item.images.len);
        for (urls, item.images) |*dst, url| dst.* = try a.dupe(u8, url);
        var copy = item;
        copy.body = try a.dupe(u8, item.body);
        copy.label = try a.dupe(u8, item.label);
        copy.key = try a.dupe(u8, item.key);
        copy.custom_json = try a.dupe(u8, item.custom_json);
        copy.admission = try a.dupe(u8, item.admission);
        copy.images = urls;
        return copy;
    }

    pub fn encodeImages(a: A, parts: []const V) ![]const S {
        const result = try a.alloc(S, parts.len);
        for (result, parts) |*url, image| {
            if (!eq(text(image, "type"), "image")) return error.InvalidImage;
            const parsed = try Image.fromParts(text(image, "mimeType"), text(image, "data"));
            url.* = try parsed.urlAlloc(a);
        }
        return result;
    }
};

fn preview(a: A, remote: List, local: List) ![]const S {
    const rows = try a.alloc(S, remote.items.len + local.items.len);
    for (remote.items, 0..) |item, i| rows[i] = item.body;
    for (local.items, remote.items.len..) |item, i| rows[i] = item.caption();
    return rows;
}
const heap = std.heap.smp_allocator;
const eq = core.eq;
const text = core.text;
const field = core.field;
const Lane = pending.Lane;
const Change = pending.Change;

pub const Lanes = struct {
    steering: List = .empty,
    followUp: List = .empty,

    pub fn lane(l: *Lanes, which: Lane) *List {
        return if (which == .steering) &l.steering else &l.followUp;
    }

    /// Abort withdraws invisible admissions. A scheduler tick or cancellation
    /// supersedes only rows carrying the same key, in either delivery lane.
    pub fn withdraw(l: *Lanes, key: ?S) bool {
        const before = l.count();
        for ([_]*List{ &l.steering, &l.followUp }) |rows| {
            var keep: usize = 0;
            for (rows.items) |item| {
                if (if (key) |k| eq(item.key, k) else !item.visible) continue;
                rows.items[keep] = item;
                keep += 1;
            }
            rows.items.len = keep;
        }
        return before != l.count();
    }

    pub fn count(l: *const Lanes) usize {
        return l.steering.items.len + l.followUp.items.len;
    }
};

const Active = struct { kind: S = "turn", phase: S = "running" };
const Actions = struct {
    queuedCount: usize,
    steering: []const S,
    followUps: []const S,
    active: ?Active,
    queuedInputSuspended: ?bool,
};

pub const Queue = struct {
    local: Lanes = .{},
    /// Local queued input (bodies and uploaded image data) lives here so
    /// clearing or consuming the queue reclaims it before session teardown.
    local_arena: std.heap.ArenaAllocator = .init(heap),
    pauses: @import("admission.zig").Pauses = .{},
    running_ids: std.ArrayList(S) = .empty,

    remote: Lanes = .{},
    internal: usize = 0,
    suspended: bool = false,
    snapshot: std.heap.ArenaAllocator = .init(heap),
    last_event: ?S = null,

    pub fn localAlloc(q: *Queue) A {
        return q.local_arena.allocator();
    }

    /// Reclaims every queued body/image once both local lanes are empty.
    pub fn releaseLocalIfEmpty(q: *Queue) void {
        if (q.local.count() != 0) return;
        q.local = .{};
        _ = q.local_arena.reset(.free_all);
    }

    pub fn clearLocal(q: *Queue) void {
        q.local = .{};
        _ = q.local_arena.reset(.free_all);
    }

    pub fn admission(q: *Queue, id: S, remove: bool) enum { unknown, queued, running } {
        if (id.len == 0) return .unknown;
        for (q.running_ids.items) |owned| if (eq(id, owned)) return .running;
        for ([_]*List{ &q.local.steering, &q.local.followUp }) |lane| {
            for (lane.items, 0..) |row, index| {
                if (!eq(id, row.admission)) continue;
                if (remove) {
                    _ = lane.orderedRemove(index);
                    q.releaseLocalIfEmpty();
                }
                return .queued;
            }
        }
        return .unknown;
    }

    pub fn deinit(q: *Queue) void {
        q.snapshot.deinit();
        q.local_arena.deinit();
        if (q.last_event) |last| heap.free(last);
    }

    pub fn update(q: *Queue, p: V) !void {
        _ = q.snapshot.reset(.free_all);
        q.remote = .{};
        const a = q.snapshot.allocator();
        const data = try std.json.parseFromValueLeaky(pending.Snapshot, a, p, .{ .ignore_unknown_fields = true });
        for (data.items) |item| {
            const lane = q.remote.lane(item.lane);
            if (item.index != lane.items.len) return error.InvalidQueueIndex;
            try lane.append(a, try (Item{ .body = item.text, .images = item.images orelse &.{} }).dupe(a));
        }
        q.internal = data.internal;
        q.suspended = data.suspended;
    }

    pub fn cleared(q: *Queue, a: A, reply: V) !pending.Cleared {
        const native = try std.json.parseFromValueLeaky(pending.Cleared, a, reply, .{ .ignore_unknown_fields = true });
        var result: pending.Cleared = undefined;
        inline for (.{ "steering", "followUp" }) |name| {
            const prefix = @field(native, name);
            const suffix = @field(q.local, name).items;
            const messages = try a.alloc(S, prefix.len + suffix.len);
            @memcpy(messages[0..prefix.len], prefix);
            for (suffix, prefix.len..) |item, i| messages[i] = try a.dupe(u8, item.caption());
            @field(result, name) = messages;
        }
        q.clearLocal();
        return result;
    }

    pub fn count(q: *const Queue) usize {
        return q.remote.count() + q.local.count() + q.internal;
    }

    pub fn actions(q: *const Queue, a: A, active: bool, parked: bool) !Actions {
        return .{
            .queuedCount = q.count(),
            .steering = try preview(a, q.remote.steering, q.local.steering),
            .followUps = try preview(a, q.remote.followUp, q.local.followUp),
            .active = if (active) .{} else null,
            .queuedInputSuspended = if (q.pauses.held() or (!active and (parked or q.suspended))) true else null,
        };
    }

    pub fn emit(q: *Queue, ctx: *core.Context, active: bool, parked: bool) !void {
        if (q.last_event == null and !active and !parked and !q.suspended and !q.pauses.held() and q.count() == 0) return;
        const line = try core.stringify(ctx.allocator, .{
            .type = "session_action_update",
            .actions = try q.actions(ctx.allocator, active, parked),
        });
        if (q.last_event) |last| if (eq(last, line)) return;
        try ctx.print("{s}\n", .{line});
        const copy = try heap.dupe(u8, line);
        if (q.last_event) |last| heap.free(last);
        q.last_event = copy;
    }

    pub fn copyLocal(q: *Queue, a: A, old: *const Queue) !void {
        try q.replaceLocal(a, old.local);
        try q.pauses.copy(a, old.pauses);
    }

    /// Both lanes may borrow the request frame. Publish only session-owned
    /// rows, and only after copying every attachment in both lanes.
    pub fn replaceLocal(q: *Queue, a: A, staged: Lanes) !void {
        _ = a;
        const la = q.localAlloc();
        var owned: Lanes = .{};
        inline for (.{ Lane.steering, Lane.followUp }) |which| {
            for (@field(staged, @tagName(which)).items) |msg| try owned.lane(which).append(la, try msg.dupe(la));
        }
        q.local = owned;
    }

    /// prompt.stop discards the native queue. Retain its still-pending
    /// previews ahead of the local suffix, without re-admitting them.
    pub fn park(q: *Queue, a: A) !void {
        _ = a;
        const la = q.localAlloc();
        inline for (.{ Lane.steering, Lane.followUp }) |which| {
            const local = q.local.lane(which);
            for (q.remote.lane(which).items, 0..) |msg, i| try local.insert(la, i, try msg.dupe(la));
        }
        q.remote = .{};
        q.internal = 0;
        q.suspended = false;
    }

    /// Compute both halves before writing either. A native rejection must
    /// leave the local queue untouched, including moves across the boundary.
    pub fn plan(q: *Queue, b: anytype, p: V) !?Plan {
        const which = std.meta.stringToEnum(Lane, text(p, "lane")) orelse
            return b.fail("mutate_queued_message requires lane \"steering\" or \"followUp\"");
        const index = field(p, "index");
        if (index != .integer or index.integer < 0) return b.fail("mutate_queued_message requires an index");
        if (p.object.get("mutation") == null) return b.fail("mutate_queued_message requires a mutation");
        const op = field(p, "mutation");
        const kind = std.meta.stringToEnum(@FieldType(@FieldType(Change, "mutation"), "type"), text(op, "type")) orelse
            return b.fail("mutate_queued_message requires mutation.type \"delete\", \"move\", or \"replace\"");
        const i: usize = @intCast(index.integer);
        const prefix = q.remote.lane(which).items;
        const suffix = q.local.lane(which).items;
        const expected = text(p, "expectedText");
        if (i >= prefix.len + suffix.len) return null;
        const selected = if (i < prefix.len) prefix[i] else suffix[i - prefix.len];
        if (!eq(expected, selected.caption())) return null;
        const local = i >= prefix.len;
        var change = Change{ .lane = which, .index = if (local) i - prefix.len else i, .expectedText = expected, .mutation = .{ .type = kind } };
        switch (kind) {
            .delete => {},
            .move => {
                const direction = core.integer(op, "direction");
                const dest = index.integer +| direction;
                if (direction == 0 or dest < 0 or dest >= prefix.len + suffix.len) return null;
                const j: usize = @intCast(dest);
                if (local != (j >= prefix.len)) {
                    const n = @min(i, j);
                    const l = @max(i, j) - prefix.len;
                    // The native queue cannot carry a controller admission ID.
                    if (suffix[l].standalone() or !suffix[l].visible or suffix[l].key.len != 0 or suffix[l].admission.len != 0 or suffix[l].label.len != 0 or suffix[l].priority != .user or suffix[l].forced_batch) return null;
                    // Only one of the two slots is held by pylond. Exchange
                    // its value with the local slot via one guarded replace.
                    return .{
                        .native = .{ .lane = which, .index = n, .expectedText = prefix[n].body, .mutation = .{ .type = .replace, .text = suffix[l].body, .images = suffix[l].images } },
                        .local = .{ .lane = which, .index = l, .expectedText = suffix[l].body, .mutation = .{ .type = .replace, .text = prefix[n].body, .images = prefix[n].images } },
                    };
                }
                change.mutation.direction = direction;
            },
            .replace => {
                if (selected.custom_json.len != 0) return null;
                const body = text(op, "text");
                if (field(op, "text") != .string) return null;
                const images = field(op, "images");
                if (images == .array) {
                    change.mutation.images = Item.encodeImages(b.ctx.allocator, images.array.items) catch return null;
                } else if (images != .null) return null;
                const attachments = change.mutation.images orelse selected.images;
                if (std.mem.trim(u8, body, " \r\t\n").len == 0 and attachments.len == 0) return null;
                const target = std.meta.stringToEnum(Lane, text(op, "lane")) orelse which;
                change.mutation.text = body;
                change.mutation.lane = target;
                if (!local and target != which and !q.suspended and (b.daemon == null or q.local.lane(target).items.len != 0)) {
                    // An RPC follow-up must wait behind the existing local
                    // lane. Withdraw the native copy before enqueuing it.
                    change.mutation = .{ .type = .delete };
                    return .{ .native = change, .arrival = .{ .lane = target, .item = .{ .body = body, .images = attachments } } };
                }
            },
        }
        return if (local) .{ .local = change } else .{ .native = change };
    }
};

pub const Plan = struct {
    native: ?Change = null,
    local: ?Change = null,
    arrival: ?struct { lane: Lane, item: Item } = null,

    /// Run after native admission and before consuming the next snapshot,
    /// since a swap can borrow the previous native preview.
    pub fn commit(edit: Plan, q: *Queue, a: A) !void {
        _ = a;
        const la = q.localAlloc();
        if (edit.arrival) |item| try q.local.lane(item.lane).append(la, try item.item.dupe(la));
        const change = edit.local orelse return;
        const lane = q.local.lane(change.lane);
        const i = change.index;
        const op = change.mutation;
        switch (op.type) {
            .delete => _ = lane.orderedRemove(i),
            .move => {
                const j: usize = @intCast(@as(i64, @intCast(i)) + op.direction);
                std.mem.swap(Item, &lane.items[i], &lane.items[j]);
            },
            .replace => {
                var replacement = lane.items[i];
                replacement.body = op.text.?;
                replacement.label = "";
                replacement.key = "";
                replacement.images = op.images orelse replacement.images;
                const body = try replacement.dupe(la);
                const target = op.lane orelse change.lane;
                if (target == change.lane) {
                    lane.items[i] = body;
                } else {
                    try q.local.lane(target).append(la, body);
                    _ = lane.orderedRemove(i);
                }
            },
        }
    }
};
