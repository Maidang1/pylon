//! Review data is owned by the session until the client accepts or rejects its ID.
const std = @import("std");
const h = @import("harness.zig");
const state = @import("continual.zig");
const S = []const u8;
const A = std.mem.Allocator;

pub const Proposal = union(enum) {
    file: h.RefineProposal,
    entry: std.json.Parsed(state.Plan),

    pub fn owned(a: A, plan: state.Plan) !Proposal {
        const data = try std.json.Stringify.valueAlloc(a, plan, .{});
        defer a.free(data);
        return .{ .entry = try std.json.parseFromSlice(state.Plan, a, data, .{ .allocate = .alloc_always }) };
    }
    pub fn deinit(self: *Proposal, a: A) void {
        switch (self.*) {
            .file => |*p| p.deinit(a),
            .entry => |p| p.deinit(),
        }
    }
    pub fn id(self: Proposal) S {
        return switch (self) {
            .file => |p| p.id,
            .entry => |p| p.value.id,
        };
    }
};
