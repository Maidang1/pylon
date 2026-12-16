//! Which root sessions this process may write. A standalone daemon (and every
//! unit test) owns everything. A supervised worker asks the supervisor first,
//! so each journal keeps a single writer across processes.
const std = @import("std");

/// Connection to the supervisor, installed by a worker process.
pub const Link = struct {
    ctx: *anyopaque,
    /// Records this worker as the writer of `root`. An exclusive claim is
    /// granted only while the worker owns no other root.
    claimFn: *const fn (ctx: *anyopaque, root: []const u8, exclusive: bool) bool,
    /// Gives up `root` after its session was unloaded here.
    releaseFn: *const fn (ctx: *anyopaque, root: []const u8) void,
    /// True when `root` is the root clients of this worker attach to,
    /// claiming it exclusively if the worker has none yet.
    primaryFn: *const fn (ctx: *anyopaque, root: []const u8) bool,
    /// Asks the owner of `root` (or a new worker) to load it and restore its jobs.
    ensureFn: *const fn (ctx: *anyopaque, root: []const u8) void,
    /// Tells the other workers to reload `config.json`.
    configChangedFn: *const fn (ctx: *anyopaque) void,
    /// Whether another worker writes `root`, which may not be on disk yet.
    elsewhereFn: *const fn (ctx: *anyopaque, root: []const u8) bool,
    /// Roots other workers serve right now. Allocates into `arena`.
    liveFn: *const fn (ctx: *anyopaque, arena: std.mem.Allocator) anyerror![]const LiveRoot,
    /// Runs a client command line through the supervisor, which routes it to
    /// the worker that serves the session it names. Returns the payload of
    /// the first `reply_type` frame. Allocates into `arena`.
    commandFn: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, line: []const u8, reply_type: []const u8) anyerror!std.json.Value,
};

/// What another worker reports about a root it serves.
pub const LiveRoot = struct {
    id: []const u8,
    title: []const u8 = "",
    first_prompt: []const u8 = "",
    workspace: []const u8 = "",
    mode: []const u8 = "ask",
    turn_count: i64 = 0,
    created_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
    archived: bool = false,
    busy: bool = false,
    activity: []const u8 = "idle",
    queued: usize = 0,
};

/// Set while a client command runs on this thread. Loads it causes are
/// exclusive claims, so another client's root opens in its own worker.
pub threadlocal var client_command: bool = false;

/// The root a client command needed but this worker cannot write.
/// `fresh` means a new root that any idle worker can create.
pub const Redirect = union(enum) {
    none,
    fresh,
    root: Root,
};

pub const Root = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const Root) []const u8 {
        return self.buf[0..self.len];
    }
};

pub threadlocal var redirect: Redirect = .none;

pub fn noteRoot(root: []const u8) void {
    var r: Root = .{};
    const n = @min(root.len, r.buf.len);
    @memcpy(r.buf[0..n], root[0..n]);
    r.len = n;
    redirect = .{ .root = r };
}

pub fn noteFresh() void {
    redirect = .fresh;
}

pub fn take() Redirect {
    defer redirect = .none;
    return redirect;
}
