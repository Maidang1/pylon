//! The kernel selects a scope, never a filesystem target. Mutation plans are
//! reviewed via the same host policy gate as other write tools.
const std = @import("std");
const values = @import("../../core/values.zig");
const fs = @import("../../core/fs.zig");
const review = @import("../extensibility/harness/review.zig");
const state = @import("../extensibility/harness/continual.zig");
const A = std.mem.Allocator;
const S = []const u8;
const V = std.json.Value;
const eq = values.eq;
const text = values.text;

pub fn select(a: A, s: anytype, args: V) !state.Store {
    if (!try state.enabled(a, s.rt.io, s.rt.paths.home_dir)) return error.HarnessRefinementsDisabled;
    const scope = std.meta.stringToEnum(state.Scope, text(args, "scope")) orelse return error.InvalidScope;
    return state.Store.forSession(a, s, scope);
}

pub fn snapshot(a: A, store: state.Store, s: anytype) ![]u8 {
    const root = try store.load();
    return std.json.Stringify.valueAlloc(a, .{
        .file_path = store.path,
        .scope = store.scope,
        .factory_registry = store.scope == .local and s.parent == null and !s.factory_cli,
        .entries = values.field(root, "entries"),
        .refinements = values.field(root, "refinements"),
    }, .{});
}

const Event = struct {
    id: S,
    trigger: S,
    changes: []const S,
    evidence: S,
    outcome: S,
    created_at: S,
};

pub const Mutation = union(enum) {
    entry: state.Plan,
    event: Event,

    pub fn prepare(store: state.Store, args: V) !Mutation {
        const a = store.a;
        if (eq(text(args, "action"), "record")) {
            const changes = try std.json.parseFromValueLeaky([]const S, a, values.field(args, "changes"), .{});
            if (changes.len == 0 or text(args, "trigger").len == 0) return error.InvalidRefinementEvent;
            for (changes) |change| if (change.len == 0) return error.InvalidRefinementEvent;
            return .{ .event = .{
                .id = if (text(args, "id").len > 0) text(args, "id") else try state.uid(a, store.io, "event_"),
                .trigger = text(args, "trigger"),
                .changes = changes,
                .evidence = text(args, "evidence"),
                .outcome = text(args, "outcome"),
                .created_at = try state.iso(a, std.Io.Clock.real.now(store.io).toMilliseconds()),
            } };
        }
        var plan = try store.plan(try store.load(), args, args);
        if (plan.change.after) |*entry| entry.source = if (text(args, "source").len > 0) text(args, "source") else "agent";
        return .{ .entry = plan };
    }

    pub fn diff(self: Mutation, a: A) !S {
        return switch (self) {
            .entry => |plan| review.planDiff(a, plan),
            .event => |event| try values.stringify(a, event),
        };
    }

    pub fn apply(self: Mutation, a: A, s: anytype, store: state.Store) ![]u8 {
        s.rt.config_mutex.lockUncancelable(s.rt.io);
        defer s.rt.config_mutex.unlock(s.rt.io);
        if (!try state.enabled(store.a, store.io, s.rt.paths.home_dir)) return error.HarnessRefinementsDisabled;
        switch (self) {
            .entry => |plan| {
                try store.apply(plan);
                return if (plan.change.after) |entry| std.json.Stringify.valueAlloc(a, entry, .{}) else a.dupe(u8, "true");
            },
            .event => |event| {
                var root = try store.load();
                const bytes = try values.stringify(store.a, event);
                try root.object.getPtr("refinements").?.array.append(try std.json.parseFromSliceLeaky(V, store.a, bytes, .{}));
                try fs.atomicWriteFile(store.a, store.io, store.path, try std.json.Stringify.valueAlloc(store.a, root, .{ .whitespace = .indent_2 }), .fromMode(0o600));
                return a.dupe(u8, bytes);
            },
        }
    }
};
