//! Only user-entered prompts are addressable. Indices are per lane.
const S = []const u8;
pub const Lane = enum { steering, followUp };
pub const Prompt = struct { text: S, images: ?[]const S = null };
pub const Row = struct { lane: Lane, index: usize, text: S, images: ?[]const S = null };
pub const Cleared = struct { steering: []const S, followUp: []const S };
pub const Snapshot = struct {
    items: []const Row,
    internal: usize = 0,
    suspended: bool = false,
};

pub const Change = struct {
    lane: Lane,
    index: usize,
    expectedText: S,
    mutation: struct {
        type: enum { delete, move, replace },
        text: ?S = null,
        images: ?[]const S = null,
        direction: i64 = 0,
        lane: ?Lane = null,
    },
};
