pub const ExecStart = struct { id: []const u8 = "", code: []const u8 = "" };
pub const ExecEnd = struct { id: []const u8, ok: bool };

pub const McpCall = struct {
    id: []const u8 = "",
    exec_id: ?[]const u8 = null,
    server: []const u8 = "",
    tool: []const u8 = "",
    args_summary: []const u8 = "",
    requested_summary: ?[]const u8 = null,
    read_only: bool = false,
    duration_ms: ?i64 = null,
    ok: ?bool = null,
    @"error": ?[]const u8 = null,
    ts_ms: ?i64 = null,
};
pub const HostCall = struct {
    exec_id: ?[]const u8 = null,
    tool: []const u8 = "",
    summary: ?[]const u8 = null,
    input_rewritten: ?bool = null,
    requested_summary: ?[]const u8 = null,
    duration_ms: ?i64 = null,
    ok: bool,
    exit_code: ?i64 = null,
    timed_out: ?bool = null,
    @"error": ?[]const u8 = null,
};

pub const Variable = struct { name: []const u8, type: []const u8, size: []const u8, preview: []const u8 };
pub const CellResult = struct {
    type: ?[]const u8 = null,
    image_count: ?usize = null,
    id: []const u8 = "",
    turn: ?u64 = null,
    code: []const u8 = "",
    ok: ?bool = null,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    subprocess_output: []const u8 = "",
    @"error": ?[]const u8 = null,
    // Older Python workers also recorded the evaluated expression's value.
    value: ?@import("std").json.Value = null,
    duration_ms: ?i64 = null,
    spawned_subagents: ?i64 = null,
    truncated: bool = false,
    timed_out: bool = false,
    cancelled: bool = false,
    vars: []const Variable = &.{},
};
pub const ShellResult = struct {
    id: []const u8 = "",
    command: []const u8 = "",
    cwd: ?[]const u8 = null,
    stdout: ?[]const u8 = null,
    stderr: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
    ok: ?bool = null,
    duration_ms: ?i64 = null,
    exit_code: ?i64 = null,
    timed_out: bool = false,
    cancelled: bool = false,
    truncated: bool = false,
};
