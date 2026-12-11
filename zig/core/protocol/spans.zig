//! Wire payloads shared by the span producer and trace readers.
pub const Id = u64;
pub const Kind = enum { Turn, ModelStep, ToolExecution, HostCall, MCP };
pub const Status = enum { completed, failed, interrupted, skipped };

pub const Start = struct {
    span_id: Id = 0,
    parent_span_id: ?Id = null,
    kind: Kind,
    name: []const u8,
    ts_ms: i64,
    call_id: ?[]const u8 = null,
};

pub const End = struct {
    span_id: Id,
    status: Status,
    ts_ms: i64,
    duration_ms: i64,
};
