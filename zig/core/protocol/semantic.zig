const std = @import("std");

pub const Edge = struct {
    source_request_id: []const u8,
    target_request_id: []const u8,
    type: enum { continuation, compaction_attempt, compaction, subagent_call, subagent_return, subagent_cancel },
};

pub fn valid(id: []const u8) bool {
    if (id.len == 0 or id.len > 128) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._:-", c) == null) return false;
    return true;
}
