//! Both clients render the same read-only view. Flatten control characters
//! in agent text so every entry stays on one terminal line.
const std = @import("std");
const Snapshot = @import("../../core/protocol/board.zig").Snapshot;
const Allocator = std.mem.Allocator;

fn line(a: Allocator, text: []const u8) ![]const u8 {
    const clean = try a.dupe(u8, text);
    for (clean) |*c| if (std.ascii.isControl(c.*)) {
        c.* = ' ';
    };
    return clean;
}

/// Allocations belong to the caller's arena.
pub fn format(a: Allocator, payload: std.json.Value) ![]const u8 {
    const view = try std.json.parseFromValueLeaky(Snapshot, a, payload, .{ .ignore_unknown_fields = true });
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeAll("Agent board");
    if (view.topic) |topic| try w.print(" · {s}", .{try line(a, topic)});
    try w.print(" · Posts {d}/{d} · Active claims {d} · Proposals {d}", .{
        view.posts.len, view.post_count, view.claims.len, view.proposals.len,
    });
    for (view.posts) |post| {
        try w.print("\n#{d} [{s}] {s}", .{ post.seq, try line(a, post.topic), try line(a, post.author) });
        if (post.key) |key| try w.print(" ({s})", .{try line(a, key)});
        try w.print(" · {s}", .{try line(a, post.message)});
    }
    for (view.claims) |claim| {
        try w.print("\nClaim · {s} · {s}", .{ try line(a, claim.key), try line(a, claim.owner) });
        if (claim.note.len > 0) try w.print(" · {s}", .{try line(a, claim.note)});
    }
    for (view.proposals) |poll| {
        try w.print("\nVote · {s} · Voters {d} · ", .{ try line(a, poll.proposal_id), poll.total_voters });
        if (poll.leader) |leader| try w.print("Leader {s}", .{try line(a, leader)}) else try w.writeAll("Tied");
    }
    return out.written();
}
