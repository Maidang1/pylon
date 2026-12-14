//! Owner-local recovery records for approved /refine changes, scoped by session.
const std = @import("std");
const Session = @import("../../session/session.zig").Session;
const harness = @import("harness.zig");
const fs = @import("../../../core/fs.zig");
const Allocator = std.mem.Allocator;
const state = @import("continual.zig");
const review = @import("review.zig");
const S = []const u8;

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

pub fn apply(a: Allocator, s: *Session, proposal: review.Proposal) !S {
    // Personal memory can be edited by sessions in different workspaces.
    s.rt.config_mutex.lockUncancelable(s.rt.io);
    defer s.rt.config_mutex.unlock(s.rt.io);
    const p = switch (proposal) {
        .entry => |parsed| {
            const plan = parsed.value;
            if (plan.automatic) {
                const settings = try @import("../../session/auto_refine.zig").load(a, s.rt.io, s.rt.paths.home_dir);
                if (!settings.allows() or plan.scope != .local or s.policy().getMode() == .plan)
                    return error.AutoRefineDisabled;
            }
            const store = try state.Store.forSession(a, s, plan.scope);
            try store.apply(plan);
            return plan.target(a);
        },
        .file => |*file| file,
    };
    var random: [8]u8 = undefined;
    s.rt.io.random(&random);
    const id = std.fmt.bytesToHex(random, .lower);
    const path = try pathFor(a, s, &id);
    const revision: Revision = .{ .id = &id, .ts_ms = s.rt.nowMs(), .kind = p.kind, .reason = p.reason, .target = p.target, .before = p.before, .after = p.new_content };
    try fs.atomicCreateFile(a, s.rt.io, path, try std.json.Stringify.valueAlloc(a, revision, .{}), .fromMode(0o600));
    errdefer std.Io.Dir.cwd().deleteFile(s.rt.io, path) catch {};
    try s.workspace.harness.applyProposal(p);
    return p.target;
}

fn load(a: Allocator, s: *Session, path: []const u8) !Revision {
    const raw = try std.Io.Dir.cwd().readFileAlloc(s.rt.io, path, a, .unlimited);
    return std.json.parseFromSliceLeaky(Revision, a, raw, .{});
}

const Summary = struct {
    id: S,
    ts_ms: i64,
    target: S,
    reason: S,
    restored: bool,
    kind: S,
    scope: S,
    action: ?S = null,
    entry_id: ?S = null,
    summary: ?S = null,
    rationale: ?S = null,
    expectedOutcome: ?S = null,
    rollbackOf: ?S = null,
    automatic: ?bool = null,
};

fn files(a: Allocator, s: *Session, rows: *std.ArrayList(Summary)) !void {
    const path = try std.fs.path.join(a, &.{ s.artifact_dir, "refinements" });
    var dir = std.Io.Dir.cwd().openDir(s.rt.io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(s.rt.io);
    var it = dir.iterate();
    while (try it.next(s.rt.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        const r = try load(a, s, try std.fs.path.join(a, &.{ path, entry.name }));
        try rows.append(a, .{ .id = r.id, .ts_ms = r.ts_ms, .target = r.target, .reason = r.reason, .restored = r.restored, .kind = @tagName(r.kind), .scope = "file" });
    }
}

pub fn list(a: Allocator, s: *Session) !S {
    var rows: std.ArrayList(Summary) = .empty;
    try files(a, s, &rows);
    for ([_]state.Scope{ .local, .global }) |scope| {
        const store = try state.Store.forSession(a, s, scope);
        const records = try store.history();
        var restored: std.StringHashMapUnmanaged(void) = .empty;
        for (records) |r| if (r.rollbackOf) |id| {
            try restored.put(a, id, {});
        };
        for (records) |r| {
            const change = r.appliedEdits[0];
            try rows.append(a, .{
                .id = r.id,
                .ts_ms = r.ts_ms,
                .kind = @tagName(change.kind),
                .scope = @tagName(scope),
                .action = @tagName(change.action),
                .target = try a.print("{s}/{s}/{s}", .{ @tagName(scope), @tagName(change.kind), change.id }),
                .reason = change.reason,
                .restored = restored.contains(r.id),
                .entry_id = change.id,
                .summary = r.summary,
                .rationale = r.rationale,
                .expectedOutcome = r.expectedOutcome,
                .rollbackOf = r.rollbackOf,
                .automatic = if (r.automatic) true else null,
            });
        }
    }
    std.mem.sort(Summary, rows.items, {}, struct {
        fn newer(_: void, x: Summary, y: Summary) bool {
            return x.ts_ms > y.ts_ms;
        }
    }.newer);
    return std.json.Stringify.valueAlloc(a, .{ .revisions = rows.items }, .{ .emit_null_optional_fields = false });
}

pub fn inverse(a: Allocator, s: *Session, id: S) !state.Plan {
    for ([_]state.Scope{ .local, .global }) |scope| {
        const store = try state.Store.forSession(a, s, scope);
        if (try store.inverse(id)) |plan| return plan;
    }
    return error.UnknownRevision;
}

pub fn preview(a: Allocator, s: *Session, id: S) !S {
    const plan = try inverse(a, s, id);
    var props: std.ArrayList(review.Proposal) = .empty;
    try props.ensureTotalCapacity(s.allocator, 1);
    errdefer {
        for (props.items) |*prop| prop.deinit(s.allocator);
        props.deinit(s.allocator);
    }
    props.appendAssumeCapacity(try review.Proposal.owned(s.allocator, plan));
    const data = try review.json(a, props.items);
    s.storeProposals(props);
    return data;
}

pub fn rollback(a: Allocator, s: *Session, id: []const u8) ![]const u8 {
    s.rt.config_mutex.lockUncancelable(s.rt.io);
    defer s.rt.config_mutex.unlock(s.rt.io);
    if (std.mem.startsWith(u8, id, "refine_")) {
        const plan = try inverse(a, s, id);
        const store = try state.Store.forSession(a, s, plan.scope);
        try store.apply(plan);
        return plan.target(a);
    }
    const path = try pathFor(a, s, id);
    var rev = try load(a, s, path);
    if (rev.restored) return error.AlreadyRestored;
    try s.workspace.harness.checkTarget(rev.kind, rev.target);
    const current = try harness.readPrior(a, s.rt.io, rev.target);
    if (!std.mem.eql(u8, current orelse return error.TargetChanged, rev.after)) return error.TargetChanged;
    if (rev.before) |content| {
        try fs.atomicWriteFile(a, s.rt.io, rev.target, content, (try std.Io.Dir.cwd().statFile(s.rt.io, rev.target, .{})).permissions);
    } else try std.Io.Dir.cwd().deleteFile(s.rt.io, rev.target);
    rev.restored = true;
    try fs.atomicWriteFile(a, s.rt.io, path, try std.json.Stringify.valueAlloc(a, rev, .{}), .fromMode(0o600));
    return rev.target;
}
