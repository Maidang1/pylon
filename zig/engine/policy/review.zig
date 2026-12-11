const Allocator = @import("std").mem.Allocator;

/// One action awaiting approval, as the host resolved it.
pub const Action = struct {
    /// Host tool kind: `ptc.exec` (a whole cell), `sh.run` / `sh.bg`, `fs.write` / `edit.*`, `mcp.call`.
    kind: []const u8,
    /// Resolved cwd of a command, or the target file of a write.
    path: []const u8 = "",
    diff: []const u8 = "",
    /// Shell command, the cell's Python code, or `server.tool(<args>)` for `mcp.call`.
    command: []const u8 = "",
    /// The agent's own reason for an escalation.
    justification: []const u8 = "",
    /// Tool description provided by an MCP server (untrusted).
    description: []const u8 = "",
    /// Write targets protected `.git` inside the workspace.
    protected: bool = false,
};

pub const Review = union(enum) {
    allow,
    /// Owned reason.
    block: []u8,
    /// Owned description of why no decision was made.
    unavailable: []u8,

    pub fn deinit(self: *Review, a: Allocator) void {
        switch (self.*) {
            .allow => {},
            .block, .unavailable => |m| a.free(m),
        }
    }
};
