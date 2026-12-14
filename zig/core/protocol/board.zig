//! Read-only snapshot shared by the native clients and daemon.
const std = @import("std");
const S = []const u8;

pub const Post = struct {
    seq: u64,
    topic: S,
    message: S,
    key: ?S = null,
    metadata: ?std.json.Value = null,
    author: S,
    author_session_id: S,
    created_at_ms: i64,
};

pub const Claim = struct {
    key: S,
    owner: S,
    owner_session_id: S,
    note: S,
    acquired_at_ms: i64,
    expires_at_ms: i64,
};

pub const Proposal = struct {
    proposal_id: S,
    total_voters: usize,
    leader: ?S = null,
    tied: bool,
};

pub const Snapshot = struct {
    latest_seq: u64,
    topic: ?S = null,
    post_count: usize,
    posts: []const Post,
    claims: []const Claim,
    proposals: []const Proposal,
};
