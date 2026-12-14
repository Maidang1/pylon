//! A successful compaction arms one session-local round. No timer or turn
//! counter starts model calls. The next idle boundary services a pending round.
const std = @import("std");
const fs = @import("../../core/fs.zig");
const v = @import("../../core/values.zig");
const state = @import("../extensibility/harness/continual.zig");
const llm = @import("../llm/responses.zig");
const A = std.mem.Allocator;
const S = []const u8;
const V = std.json.Value;

pub const Settings = struct {
    // Pylon requires affirmative user consent for additional model requests.
    enabled: bool = false,
    compact: bool = true,
    cooldownMs: u64 = 20 * 60 * 1000,
    turnInterval: u64 = 25,

    pub fn allows(self: Settings) bool {
        return self.enabled and self.compact;
    }
};

fn read(a: A, io: std.Io, path: S) !V {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return .{ .object = .empty },
        else => return err,
    };
    const doc = try std.json.parseFromSliceLeaky(V, a, bytes, .{});
    if (doc != .object) return error.InvalidUserSettings;
    return doc;
}

fn parse(a: A, doc: V) !Settings {
    const value = v.field(doc, "autoRefine");
    if (value == .null) return .{};
    var settings = try std.json.parseFromValueLeaky(Settings, a, value, .{ .ignore_unknown_fields = true });
    settings.turnInterval = @max(1, settings.turnInterval);
    return settings;
}

pub fn load(a: A, io: std.Io, home: S) !Settings {
    if (!try state.enabled(a, io, home)) return .{};
    // The master switch is shared with manual refine. Only a user settings
    // file can opt in to paid background work; never read workspace settings.
    return parse(a, try read(a, io, try std.fs.path.join(a, &.{ home, "settings.json" })));
}

pub fn setEnabled(a: A, io: std.Io, home: S, enabled: bool) !void {
    const path = try std.fs.path.join(a, &.{ home, "settings.json" });
    var doc = try read(a, io, path);
    var section = v.field(doc, "autoRefine");
    if (section == .null) section = .{ .object = .empty };
    if (section != .object) return error.InvalidAutoRefineSettings;
    try section.object.put(a, "enabled", .{ .bool = enabled });
    try doc.object.put(a, "autoRefine", section);
    if (enabled) {
        if (!try state.enabled(a, io, home)) return error.HarnessRefinementsDisabled;
        _ = try parse(a, doc);
    }
    const bytes = try std.json.Stringify.valueAlloc(a, doc, .{ .whitespace = .indent_2 });
    try fs.atomicWriteFile(a, io, path, bytes, .fromMode(0o600));
}

// Guarded by the session mutex. The cancellation token is independent of
// turn.cancel, so foreground admission can interrupt the worker without waiting.
pub const Control = struct {
    observers: usize = 0,
    pending: bool = false,
    running: bool = false,
    last_attempt_ms: ?i64 = null,
    cancel: llm.Cancel,

    pub fn init(io: std.Io) Control {
        return .{ .cancel = llm.Cancel.init(io) };
    }

    pub fn discard(self: *Control) void {
        self.pending = false;
        if (self.running) self.cancel.trigger();
    }

    pub fn remainingMs(self: *const Control, settings: Settings, now: i64) u64 {
        const last = self.last_attempt_ms orelse return 0;
        const elapsed: u64 = @intCast(@max(0, now - last));
        return settings.cooldownMs -| elapsed;
    }

    pub fn take(self: *Control, settings: Settings, now: i64) bool {
        if (!settings.allows()) self.pending = false;
        if (!self.pending or self.running or self.remainingMs(settings, now) > 0) return false;
        self.pending = false;
        self.running = true;
        self.cancel.reset();
        self.last_attempt_ms = now;
        return true;
    }
};

test "auto refine coalesces compactions, stamps failed attempts and retries only at a later checkpoint" {
    var c = Control.init(std.testing.io);
    const on: Settings = .{ .enabled = true };
    try std.testing.expect(!c.take(on, 0));
    c.pending = true;
    try std.testing.expect(c.take(on, 1));
    c.pending = true;
    try std.testing.expect(!c.take(.{ .enabled = true, .cooldownMs = 0 }, 2));
    c.running = false;
    try std.testing.expectEqual(@as(u64, 1), c.remainingMs(on, 1_200_000));
    try std.testing.expect(!c.take(on, 1_200_000));
    try std.testing.expect(c.pending);
    try std.testing.expect(c.take(on, 1_200_001));
    c.discard();
    try std.testing.expect(c.cancel.isSet());
    c.running = false;
    c.pending = true;
    try std.testing.expect(!c.take(.{ .enabled = true, .compact = false }, 2_500_000));
    try std.testing.expect(!c.pending);
    c.pending = true;
    try std.testing.expect(!c.take(.{}, 3_000_000));
    try std.testing.expect(!c.pending);
}

test "auto refine needs user opt-in and preserves other settings and the master switch" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = try std.fs.path.join(a, &.{ home, "settings.json" });
    try std.testing.expect(!(try load(a, io, home)).enabled);
    try fs.atomicWriteFile(a, io, path,
        \\{"other":17,"autoRefine":{"turnInterval":0,"cooldownMs":0,"future":2}}
    , .fromMode(0o600));
    try setEnabled(a, io, home, true);
    const cfg = try load(a, io, home);
    try std.testing.expect(cfg.allows());
    try std.testing.expectEqual(@as(u64, 1), cfg.turnInterval);
    try std.testing.expectEqual(@as(u64, 0), cfg.cooldownMs);
    const doc = try read(a, io, path);
    try std.testing.expectEqual(@as(i64, 17), v.integer(doc, "other"));
    try std.testing.expectEqual(@as(i64, 2), v.integer(v.field(doc, "autoRefine"), "future"));
    try fs.atomicWriteFile(a, io, path,
        \\{"harnessRefinements":false,"autoRefine":{"enabled":true}}
    , .fromMode(0o600));
    try std.testing.expect(!(try load(a, io, home)).allows());
    try std.testing.expectError(error.HarnessRefinementsDisabled, setEnabled(a, io, home, true));
    try setEnabled(a, io, home, false);
}
