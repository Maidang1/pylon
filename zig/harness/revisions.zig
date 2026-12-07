//! Owner-local recovery records for approved /refine changes, scoped by session.
const std = @import("std");
const Session = @import("../session/session.zig").Session;
const harness = @import("harness.zig");
const store = @import("../session/store.zig");
const Allocator = std.mem.Allocator;

const Revision = struct {
    id: []const u8,
    target: []const u8,
    kind: harness.ProposalKind,
    reason: []const u8,
    ts_ms: i64,
    before: ?[]const u8,
    after: []const u8,
    restored: bool = false,
};

fn pathFor(a: Allocator, s: *Session, id: []const u8) ![]const u8 {
    if (id.len != 16 or std.mem.findNone(u8, id, "0123456789abcdef") != null) return error.InvalidRevisionId;
    return std.fmt.allocPrint(a, "{s}/refinements/{s}.json", .{ s.artifact_dir, id });
}

pub fn apply(a: Allocator, s: *Session, p: *const harness.RefineProposal) !void {
    // Personal memory can be edited by sessions in different workspaces.
    s.rt.config_mutex.lockUncancelable(s.rt.io);
    defer s.rt.config_mutex.unlock(s.rt.io);
    var random: [8]u8 = undefined;
    s.rt.io.random(&random);
    const id = std.fmt.bytesToHex(random, .lower);
    const path = try pathFor(a, s, &id);
    const revision: Revision = .{ .id = &id, .ts_ms = s.rt.nowMs(), .kind = p.kind, .reason = p.reason, .target = p.target, .before = p.before, .after = p.new_content };
    try store.atomicCreateFile(a, s.rt.io, path, try std.json.Stringify.valueAlloc(a, revision, .{}), .fromMode(0o600));
    errdefer std.Io.Dir.cwd().deleteFile(s.rt.io, path) catch {};
    try s.workspace.harness.applyProposal(p);
}

fn load(a: Allocator, s: *Session, path: []const u8) !Revision {
    const raw = try std.Io.Dir.cwd().readFileAlloc(s.rt.io, path, a, .unlimited);
    return std.json.parseFromSliceLeaky(Revision, a, raw, .{});
}

/// All temporary allocations are owned by the caller's command arena.
pub fn list(a: Allocator, s: *Session) ![]const u8 {
    const path = try std.fs.path.join(a, &.{ s.artifact_dir, "refinements" });
    var dir = std.Io.Dir.cwd().openDir(s.rt.io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return "{\"revisions\":[]}",
        else => return err,
    };
    defer dir.close(s.rt.io);
    const Summary = struct { id: []const u8, ts_ms: i64, target: []const u8, reason: []const u8, restored: bool };
    var rows: std.ArrayList(Summary) = .empty;
    var it = dir.iterate();
    while (try it.next(s.rt.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        const r = try load(a, s, try std.fs.path.join(a, &.{ path, entry.name }));
        try rows.append(a, .{ .id = r.id, .ts_ms = r.ts_ms, .target = r.target, .reason = r.reason, .restored = r.restored });
    }
    std.mem.sort(Summary, rows.items, {}, struct {
        fn newer(_: void, x: Summary, y: Summary) bool {
            return x.ts_ms > y.ts_ms;
        }
    }.newer);
    return std.json.Stringify.valueAlloc(a, .{ .revisions = rows.items }, .{});
}

pub fn rollback(a: Allocator, s: *Session, id: []const u8) ![]const u8 {
    s.rt.config_mutex.lockUncancelable(s.rt.io);
    defer s.rt.config_mutex.unlock(s.rt.io);
    const path = try pathFor(a, s, id);
    var rev = try load(a, s, path);
    if (rev.restored) return error.AlreadyRestored;
    try s.workspace.harness.checkTarget(rev.kind, rev.target);
    const current = try harness.readPrior(a, s.rt.io, rev.target);
    if (!std.mem.eql(u8, current orelse return error.TargetChanged, rev.after)) return error.TargetChanged;
    if (rev.before) |content| {
        try store.atomicWriteFile(a, s.rt.io, rev.target, content, (try std.Io.Dir.cwd().statFile(s.rt.io, rev.target, .{})).permissions);
    } else try std.Io.Dir.cwd().deleteFile(s.rt.io, rev.target);
    rev.restored = true;
    try store.atomicWriteFile(a, s.rt.io, path, try std.json.Stringify.valueAlloc(a, rev, .{}), .fromMode(0o600));
    return rev.target;
}
