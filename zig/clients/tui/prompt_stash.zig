//! Process-local drafts. The session arena is replaced on every attachment,
//! so both the stable id and the drafts here use the prompt's allocator.
const std = @import("std");
const editing = @import("prompt.zig");
const Draft = editing.Draft;
const Prompt = editing.Prompt;
const trim = @import("../../core/text.zig").trim;
const Allocator = std.mem.Allocator;
const S = []const u8;

const Parked = struct {
    live: Draft,
    manual: ?Draft,
    follow_up: ?Draft,
};

pub const Store = struct {
    session: S = "",
    parked: std.StringHashMapUnmanaged(Parked) = .empty,
    manual: ?Draft = null,
    restore_after: enum { none, turn, delivery, ready } = .none,
    deliveries: usize = 0,

    pub fn deinit(self: *Store, a: Allocator) void {
        a.free(self.session);
        if (self.manual) |*d| d.deinit(a);
        var it = self.parked.iterator();
        while (it.next()) |entry| {
            a.free(entry.key_ptr.*);
            const saved = entry.value_ptr;
            saved.live.deinit(a);
            if (saved.manual) |*d| d.deinit(a);
            if (saved.follow_up) |*d| d.deinit(a);
        }
        self.parked.deinit(a);
    }

    pub fn bind(self: *Store, p: *Prompt, session: S) !bool {
        if (std.mem.eql(u8, self.session, session)) return false;
        const id = try p.a.dupe(u8, session);
        errdefer p.a.free(id);
        if (self.session.len == 0) {
            // Input typed before the first attach belongs to this session.
            self.session = id;
            return false;
        }
        try self.parked.ensureUnusedCapacity(p.a, 1);
        const next = self.parked.get(id) orelse Parked{ .live = .{}, .manual = null, .follow_up = null };
        var live = try p.exchangeDraft(next.live);
        if (live.raw.len > 0 or live.shell or live.chips.items.len > 0 or self.manual != null or p.follow_up != null) {
            self.parked.putAssumeCapacity(self.session, .{ .live = live, .manual = self.manual, .follow_up = p.follow_up });
        } else {
            p.a.free(self.session);
            live.deinit(p.a);
        }
        if (self.parked.fetchRemove(id)) |old| p.a.free(old.key);
        self.session = id;
        self.manual = next.manual;
        p.follow_up = next.follow_up;
        self.resetAdmission();
        return !empty(p);
    }

    fn empty(p: *const Prompt) bool {
        return trim(p.text()).len == 0 and p.chips.items.len == 0;
    }

    pub fn toggle(self: *Store, p: *Prompt) !S {
        if (empty(p)) {
            const held = self.manual orelse return "No prompt to stash";
            var previous = try p.exchangeDraft(held);
            previous.deinit(p.a);
            self.manual = null;
            self.restore_after = .none;
            return "Restored stashed prompt";
        }
        if (self.manual != null) return "Prompt stash already has a draft";
        self.manual = try p.exchangeDraft(.{});
        self.restore_after = .none;
        return "Stashed prompt";
    }

    pub fn resetAdmission(self: *Store) void {
        self.restore_after = .none;
        self.deliveries = 0;
    }

    // A manual change invalidates the captured head. Normal submissions are
    // serialized by Prompt.pending. Queued inputs have ordered, unnumbered ACKs.
    pub fn sent(self: *Store, queued: bool) void {
        if (queued) self.deliveries += 1;
        if (self.manual != null) self.restore_after = if (queued) .delivery else .turn;
    }

    pub fn received(self: *Store) void {
        if (self.deliveries == 0) return;
        self.deliveries -= 1;
        if (self.deliveries == 0 and self.restore_after == .delivery) self.restore_after = .ready;
    }

    pub fn restoreAccepted(self: *Store, p: *Prompt, turn_accepted: bool, browsing: bool) !bool {
        if (self.restore_after != .ready and !(turn_accepted and self.restore_after == .turn)) return false;
        self.restore_after = .none;
        if (browsing or p.shell or !empty(p)) return false;
        _ = try self.toggle(p);
        return true;
    }
};

test "switching sessions restores the live editor while preserving manual and rejected drafts" {
    const a = std.testing.allocator;
    const ctx = try @import("opentui").Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    var p = try Prompt.init(a, ctx);
    defer p.deinit();
    var store: Store = .{};
    defer store.deinit(a);

    try p.paste(std.testing.io, "GIF89a");
    _ = try store.bind(&p, "one");
    try std.testing.expectEqualStrings("Stashed prompt", try store.toggle(&p));
    try p.setText("retry");
    try p.markPending();
    try p.setText("next");
    try p.rejected();
    try std.testing.expectEqualStrings("Prompt stash already has a draft", try store.toggle(&p));
    try std.testing.expect(!try store.bind(&p, "two"));
    try std.testing.expect(Store.empty(&p) and p.follow_up == null);
    try std.testing.expectEqualStrings("No prompt to stash", try store.toggle(&p));
    p.shell = true;
    try p.setText("pwd");
    _ = try store.toggle(&p);
    try std.testing.expect(try store.bind(&p, "one"));
    try std.testing.expectEqualStrings("retry", p.text());
    try std.testing.expectEqualStrings("next", p.follow_up.?.raw);
    try p.clearText();
    _ = try store.toggle(&p);
    try std.testing.expect(p.hasImages());
    try std.testing.expect(!try store.bind(&p, "two"));
    try std.testing.expect(!p.shell and !p.hasImages());
    _ = try store.toggle(&p);
    try std.testing.expect(p.shell);
    try std.testing.expectEqualStrings("pwd", p.text());
}

test "admission restores only an unchanged stash into an empty non-queue editor" {
    const a = std.testing.allocator;
    const ctx = try @import("opentui").Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    var p = try Prompt.init(a, ctx);
    defer p.deinit();
    var store: Store = .{};
    defer store.deinit(a);
    try p.setText("held");
    _ = try store.toggle(&p);
    store.sent(false);
    _ = try store.toggle(&p);
    try p.setText("new stash");
    _ = try store.toggle(&p);
    try std.testing.expect(!try store.restoreAccepted(&p, true, false));
    store.sent(false);
    try p.setText("typed ahead");
    try std.testing.expect(!try store.restoreAccepted(&p, true, false));
    try std.testing.expectEqualStrings("typed ahead", p.text());
    try p.clearText();
    store.sent(true);
    store.received();
    try std.testing.expect(!try store.restoreAccepted(&p, false, true));
    store.sent(true);
    store.sent(true);
    store.received();
    try std.testing.expect(!try store.restoreAccepted(&p, false, false));
    store.received();
    try std.testing.expect(try store.restoreAccepted(&p, false, false));
    try std.testing.expectEqualStrings("new stash", p.text());
}
