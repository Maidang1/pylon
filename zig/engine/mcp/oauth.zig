const std = @import("std");
const helper = @import("../../core/oauth_helper.zig");
const process = @import("../../core/process.zig");

pub const credentialPath = helper.credentialPath;
pub const script = helper.script;

pub const Budget = struct {
    deadline_ms: i64,
    token: ?*process.CancelToken,
    closed: ?*const std.atomic.Value(bool) = null,

    pub fn remaining(self: Budget, io: std.Io) !u64 {
        if (self.closed) |flag| if (flag.load(.acquire)) return error.ClientClosed;
        if (self.token) |t| if (t.isCancelled()) return error.Cancelled;
        const ms = self.deadline_ms - std.Io.Clock.awake.now(io).toMilliseconds();
        if (ms <= 0) return error.TimedOut;
        return @intCast(ms);
    }

    pub fn wait(self: Budget, io: std.Io, done: *std.Io.Event) !void {
        while (!done.isSet()) {
            const ms = try self.remaining(io);
            const slice = if (self.token == null and self.closed == null) ms else @min(25, ms);
            done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(@intCast(slice)), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => continue,
                else => return err,
            };
        }
    }
};

// Also compared by the Python writer under flock. Atomic replacement changes
// the inode even when a login or refresh issues the same access token again.
pub const Revision = struct {
    inode: std.Io.File.INode,
    mtime_ns: i96,
    ctime_ns: i96,

    fn fromStat(stat: std.Io.File.Stat) Revision {
        return .{ .inode = stat.inode, .mtime_ns = stat.mtime.nanoseconds, .ctime_ns = stat.ctime.nanoseconds };
    }
};

pub const Authorization = struct {
    revision: Revision,
    header: []const u8,
};

pub const Cache = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []u8,
    url: []const u8,
    mutex: std.Io.Mutex = .init,
    entry: ?Entry = null,
    flight: ?*Flight = null,
    workers: std.Io.Group = .init,

    const Entry = struct {
        revision: Revision,
        header: []u8,
        expires: ?f64,
    };

    const Flight = struct {
        revision: Revision,
        done: std.Io.Event = .unset,
        stop: process.CancelToken = .{},
        // The worker and each caller waiting on done own one reference.
        refs: usize = 1,
        result: anyerror!?Revision = undefined,
    };

    pub fn init(a: std.mem.Allocator, io: std.Io, path: []const u8, url: []const u8) !Cache {
        const path_copy = try a.dupe(u8, path);
        errdefer a.free(path_copy);
        return .{ .allocator = a, .io = io, .path = path_copy, .url = try a.dupe(u8, url) };
    }

    pub fn deinit(self: *Cache) void {
        self.workers.cancel(self.io);
        std.debug.assert(self.flight == null);
        self.clear();
        self.allocator.free(self.url);
        self.allocator.free(self.path);
    }

    fn clear(self: *Cache) void {
        if (self.entry) |e| self.allocator.free(e.header);
        self.entry = null;
    }

    // Check the path on every use, including best-effort sends. On a miss,
    // obtain both bytes and identity from the same open file.
    fn load(self: *Cache) !?Entry {
        const dir = std.Io.Dir.cwd();
        const stat = dir.statFile(self.io, self.path, .{}) catch |err| {
            self.clear();
            if (err == error.FileNotFound) return null;
            return err;
        };
        if (self.entry) |entry| {
            if (std.meta.eql(entry.revision, Revision.fromStat(stat))) return entry;
            self.clear();
        }

        const file = dir.openFile(self.io, self.path, .{}) catch |err| {
            if (err == error.FileNotFound) return null;
            return err;
        };
        defer file.close(self.io);
        const revision = Revision.fromStat(try file.stat(self.io));
        var reader = file.reader(self.io, &.{});
        const raw = try reader.interface.allocRemaining(self.allocator, .limited(1024 * 1024));
        defer self.allocator.free(raw);
        const Grant = struct { url: []const u8, access: []const u8, expires: ?f64 };
        const parsed = try std.json.parseFromSlice(Grant, self.allocator, raw, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const grant = parsed.value;
        if (!std.mem.eql(u8, grant.url, self.url) or grant.access.len == 0) return null;
        for (grant.access) |c| if (c < 33 or c >= 127) return error.InvalidBearerToken;
        self.entry = .{ .revision = revision, .header = try self.allocator.print("Bearer {s}", .{grant.access}), .expires = grant.expires };
        return self.entry;
    }

    /// The caller owns the header copy. A null budget permits only existing,
    /// unexpired grants and never waits for another request's refresh.
    pub fn authorization(self: *Cache, a: std.mem.Allocator, budget: ?Budget, rejected: ?Revision) !?Authorization {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var refreshed: ?Revision = null;
        while (true) {
            const entry = try self.load() orelse return null;
            const now = @as(f64, @floatFromInt(std.Io.Clock.real.now(self.io).toMilliseconds())) / 1000.0;
            const expires = entry.expires orelse std.math.inf(f64);
            const already_refreshed = if (refreshed) |r| std.meta.eql(r, entry.revision) else false;
            const force = if (rejected) |r| std.meta.eql(r, entry.revision) else false;
            const refreshing_this = if (self.flight) |f| std.meta.eql(f.revision, entry.revision) else false;

            const usable = expires > now + (if (rejected == null) @as(f64, 30) else 0);
            if (budget == null or already_refreshed or (!force and !refreshing_this and usable)) {
                if (expires <= now) return error.OAuthExpired;
                return .{ .revision = entry.revision, .header = try a.dupe(u8, entry.header) };
            }
            _ = try budget.?.remaining(self.io);
            refreshed = try self.refreshLocked(entry.revision, budget.?);
        }
    }

    // Enter and leave with the mutex held. The helper owns the exchange
    // through atomic save, even when its last caller leaves.
    fn refreshLocked(self: *Cache, revision: Revision, budget: Budget) !?Revision {
        const flight = self.flight orelse try self.startRefresh(revision);
        const same_grant = std.meta.eql(flight.revision, revision);
        // A different credential is already on disk. A hung exchange for the
        // superseded revision must release flock before we can refresh this one.
        if (!same_grant) flight.stop.cancel();
        flight.refs += 1;
        self.mutex.unlock(self.io);
        const waited = budget.wait(self.io, &flight.done);
        self.mutex.lockUncancelable(self.io);
        defer self.release(flight);
        try waited;
        _ = try budget.remaining(self.io);
        if (!same_grant or flight.stop.isCancelled()) return null;
        return flight.result;
    }

    fn startRefresh(self: *Cache, revision: Revision) !*Flight {
        const flight = try self.allocator.create(Flight);
        errdefer self.allocator.destroy(flight);
        flight.* = .{ .revision = revision };
        try self.workers.concurrent(self.io, refresh, .{ self, flight });
        self.flight = flight;
        return flight;
    }

    fn refresh(self: *Cache, flight: *Flight) void {
        const result = self.refreshFile(flight);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        flight.result = result;
        self.flight = null;
        flight.done.set(self.io);
        self.release(flight);
    }

    fn release(self: *Cache, flight: *Flight) void {
        flight.refs -= 1;
        if (flight.refs == 0) self.allocator.destroy(flight);
    }

    fn refreshFile(self: *Cache, flight: *Flight) !?Revision {
        const a = self.allocator;
        const expected = try std.json.Stringify.valueAlloc(a, flight.revision, .{});
        defer a.free(expected);
        var run = try process.run(a, self.io, .{
            .argv = &.{ "python3", "-I", "-c", helper.script, "refresh", self.path, self.url, "--revision", expected },
            .cwd = ".",
            // urllib has its own 20s timeout. Bound lock acquisition and the
            // entire helper lifetime independently of any one MCP call.
            .timeout_ms = 30_000,
            .token = &flight.stop,
        });
        defer run.deinit(a);
        if (run.cancelled) return error.Cancelled;
        if (run.timed_out) return error.TimedOut;
        if (run.exit_code != 0 or run.truncated) return error.OAuthRefreshFailed;
        // The file changed while we waited for flock. Re-evaluate it locally.
        if (run.stdout.len == 0) return null;
        const parsed = try std.json.parseFromSlice(Revision, a, run.stdout, .{});
        defer parsed.deinit();
        return parsed.value;
    }
};

test "OAuth cache reuses access and expiration until the file changes" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "grant", .data =
        \\{"url":"resource","access":"first","expires":null}
    });
    const path = try tmp.dir.realPathFileAlloc(io, "grant", a);
    defer a.free(path);
    var counted = std.testing.FailingAllocator.init(a, .{});
    var cache = try Cache.init(counted.allocator(), io, path, "resource");
    defer cache.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const first = (try cache.authorization(arena.allocator(), null, null)).?;
    const warm_allocations = counted.allocations;
    const hit = (try cache.authorization(arena.allocator(), null, null)).?;
    try std.testing.expectEqualStrings(first.header, hit.header);
    try std.testing.expectEqual(warm_allocations, counted.allocations);

    try tmp.dir.writeFile(io, .{ .sub_path = "grant", .data =
        \\{"url":"resource","access":"first","expires":0}
    });
    try std.testing.expectError(error.OAuthExpired, cache.authorization(a, null, null));
    const expired_allocations = counted.allocations;
    try std.testing.expect(expired_allocations > warm_allocations);
    try std.testing.expectError(error.OAuthExpired, cache.authorization(a, null, null));
    try std.testing.expectEqual(expired_allocations, counted.allocations);
}

test "OAuth cache waiters keep independent budgets while refresh waits on flock" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const url = "https://mcp.test";
    try tmp.dir.writeFile(io, .{ .sub_path = "grant", .data =
        \\{"url":"https://mcp.test","access":"old","expires":null}
    });
    const path = try tmp.dir.realPathFileAlloc(io, "grant", a);
    defer a.free(path);
    var cache = try Cache.init(a, io, path, url);
    defer cache.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const current = (try cache.authorization(arena.allocator(), null, null)).?;
    const lock = try tmp.dir.openFile(io, ".", .{ .allow_directory = true, .lock = .exclusive });
    defer lock.close(io);
    const end = std.Io.Clock.awake.now(io).toMilliseconds() + 5000;
    var owner_token: process.CancelToken = .{};
    const owner_budget: Budget = .{ .deadline_ms = end, .token = &owner_token };
    var owner = try io.concurrent(Cache.authorization, .{ &cache, a, owner_budget, current.revision });
    defer _ = owner.cancel(io) catch {};
    try waitForRefreshUsers(&cache, 1, end);

    const short: Budget = .{ .deadline_ms = std.Io.Clock.awake.now(io).toMilliseconds() + 60, .token = null };
    try std.testing.expectError(error.TimedOut, cache.authorization(a, short, null));
    const best_effort = (try cache.authorization(arena.allocator(), null, null)).?;
    try std.testing.expectEqualStrings("Bearer old", best_effort.header);

    var waiter_token: process.CancelToken = .{};
    const waiter_budget: Budget = .{ .deadline_ms = end, .token = &waiter_token };
    var interrupted = try io.concurrent(Cache.authorization, .{ &cache, a, waiter_budget, null });
    defer _ = interrupted.cancel(io) catch {};
    try waitForRefreshUsers(&cache, 2, end);
    waiter_token.cancel();
    try std.testing.expectError(error.Cancelled, interrupted.await(io));

    const long: Budget = .{ .deadline_ms = end, .token = null };
    var survivor = try io.concurrent(Cache.authorization, .{ &cache, a, long, current.revision });
    defer _ = survivor.cancel(io) catch {};
    try waitForRefreshUsers(&cache, 2, end);
    owner_token.cancel();
    try std.testing.expectError(error.Cancelled, owner.await(io));
    try waitForRefreshUsers(&cache, 1, end);

    // Login publishes a different credential before releasing the same lock.
    try tmp.dir.writeFile(io, .{ .sub_path = "login", .data =
        \\{"url":"https://mcp.test","access":"new","expires":null}
    });
    try tmp.dir.rename("login", tmp.dir, "grant", io);
    lock.unlock(io);
    const replacement = (try survivor.await(io)).?;
    defer a.free(replacement.header);
    try std.testing.expectEqualStrings("Bearer new", replacement.header);
    try std.testing.expectEqualStrings("Bearer old", current.header);

    try tmp.dir.writeFile(io, .{ .sub_path = "grant", .data =
        \\{"url":"https://other.test","access":"other","expires":null}
    });
    try std.testing.expectEqual(null, try cache.authorization(a, long, null));
    try tmp.dir.deleteFile(io, "grant");
    try std.testing.expectEqual(null, try cache.authorization(a, null, null));
}

test "OAuth cache reports a proactive refresh failure for a still-valid grant" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const expires = @divFloor(std.Io.Clock.real.now(io).toMilliseconds(), 1000) + 25;
    const record = try a.print("{{\"url\":\"resource\",\"access\":\"valid\",\"expires\":{d}}}", .{expires});
    defer a.free(record);
    try tmp.dir.writeFile(io, .{ .sub_path = "grant", .data = record });
    const path = try tmp.dir.realPathFileAlloc(io, "grant", a);
    defer a.free(path);
    var cache = try Cache.init(a, io, path, "resource");
    defer cache.deinit();
    const budget: Budget = .{ .deadline_ms = std.Io.Clock.awake.now(io).toMilliseconds() + 5000, .token = null };
    // This grant has no refresh token. The failed refresh reaches the caller.
    try std.testing.expectError(error.OAuthRefreshFailed, cache.authorization(a, budget, null));
}

fn waitForRefreshUsers(cache: *Cache, count: usize, deadline: i64) !void {
    while (std.Io.Clock.awake.now(cache.io).toMilliseconds() < deadline) {
        cache.mutex.lockUncancelable(cache.io);
        const users = if (cache.flight) |f| f.refs - 1 else 0;
        cache.mutex.unlock(cache.io);
        if (users == count) return;
        try cache.io.sleep(.fromMilliseconds(2), .awake);
    }
    return error.RefreshDidNotStart;
}
