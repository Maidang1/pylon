pub const Source = enum { user, reviewer, cancelled };
pub const Decision = struct {
    session_id: []const u8,
    call_id: ?[]const u8 = null,
    kind: []const u8,
    command: []const u8,
    path: ?[]const u8 = null,
    decision: []const u8,
    source: Source,
};

pub const Request = struct {
    call_id: []const u8,
    session_id: []const u8,
    kind: []const u8,
    path: []const u8,
    diff: []const u8,
    command: []const u8,
    outside_workspace: bool,
    escalate: bool,
    review_fallback: bool,
    justification: []const u8,
    mcp_server: ?[]const u8 = null,
    mcp_tool: ?[]const u8 = null,
    description: ?[]const u8 = null,
};
