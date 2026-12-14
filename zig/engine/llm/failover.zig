//! Per-request retry budgets and explicit routes for the same model.
//! Credentials borrow a short-lived arena. No login selection is changed.
const std = @import("std");
const llm = @import("responses.zig");
const retry = @import("provider_retry.zig");
const auth = @import("../../core/provider_auth.zig");
const Allocator = std.mem.Allocator;
const S = []const u8;
const eql = std.mem.eql;
const max_total_retries = 8;

const Policy = struct {
    enabled: bool = false,
    profiles: []const S = &.{},
    maxRetries: u32 = 3,
    baseDelayMs: u32 = 1000,
    maxDelayMs: u32 = 30000,

    fn delay(self: Policy, n: usize, after: ?u32, io: std.Io) u32 {
        // Apply ±20% jitter to local backoff only, then honor the server floor.
        const exponential = self.baseDelayMs *| (@as(u32, 1) << @intCast(n));
        const base: f64 = @floatFromInt(@min(exponential, self.maxDelayMs));
        var sample: [1]u8 = undefined;
        io.random(&sample);
        const factor = 0.8 + 0.4 * @as(f64, @floatFromInt(sample[0])) / 255;
        const jittered: u64 = @intFromFloat(@round(base * factor));
        const local: u32 = @intCast(@min(jittered, self.maxDelayMs));
        return @max(local, @min(after orelse 0, retry.max_delay_ms));
    }
};

fn sameRoute(a: llm.Config, b: llm.Config) bool {
    if (a.profile) |id| if (eql(u8, id, b.profile.?)) return true;
    return a.provider == b.provider and eql(u8, std.mem.trimEnd(u8, a.base_url, "/"), std.mem.trimEnd(u8, b.base_url, "/")) and
        eql(u8, a.api_key, b.api_key);
}

pub const Action = union(enum) { stop, wait: retry.Wait, backup: llm.Config };

pub const Chain = struct {
    policy: Policy = .{},
    backups: []const llm.Config = &.{},
    index: usize = 0,
    local: usize = 0,
    total: usize = 0,

    // Called only after a retryable failure. An unavailable login must never
    // fall back to environment credentials or use a different saved model.
    pub fn load(a: Allocator, io: std.Io, home: S, primary: llm.Config, req: llm.Request) !Chain {
        const Settings = struct { retry: struct { failover: Policy = .{} } = .{} };
        const path = try std.fs.path.join(a, &.{ home, "config.json" });
        const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        const settings = try std.json.parseFromSliceLeaky(Settings, a, raw, .{ .ignore_unknown_fields = true });
        const policy = settings.retry.failover;
        if (!policy.enabled or primary.model.len == 0) return .{};
        const store = auth.Store{ .a = a, .io = io, .home = home };
        var backups: std.ArrayList(llm.Config) = .empty;
        profiles: for (policy.profiles) |id| {
            if (!auth.validId(id)) continue;
            const selected = (store.resolve(id, false) catch |err| switch (err) {
                error.NoStoredCredential, error.InvalidProviderUrl, error.InvalidCredential, error.MissingCredential => continue,
                else => return err,
            }) orelse continue;
            const c = selected.credential;
            if (c.grant.access.len == 0 or !eql(u8, c.model orelse continue, primary.model)) continue;
            // A backup is scoped to one step. A paused Anthropic search
            // would need its opaque continuation on the next step.
            if (req.web_search and (c.provider == .chat_completions or c.provider == .anthropic)) continue;
            if (primary.provider == .google and c.provider != .google) {
                for (req.items) |item| if (std.mem.find(u8, item, "\"input_video\"") != null) continue :profiles;
            }
            const route = llm.Config{
                .profile = id,
                .provider = c.provider,
                .base_url = c.base_url,
                .api_key = c.grant.access,
                .oauth = c.type == .oauth,
                .codex = c.transport == .codex,
                .transport = primary.transport,
                .model = primary.model,
                .tier = if (c.provider.supportsTier()) primary.tier else .auto,
                .reasoning_effort = primary.reasoning_effort,
            };
            if (sameRoute(primary, route)) continue;
            for (backups.items) |prior| if (sameRoute(prior, route)) continue :profiles;
            try backups.append(a, route);
            if (backups.items.len == max_total_retries) break;
        }
        return .{ .policy = policy, .backups = backups.items };
    }

    pub fn next(self: *Chain, failure: retry.Attempt, hooks: llm.Hooks, io: std.Io) Action {
        if (!failure.transient or failure.tool_seen) return .stop;
        // Plain routing misses are transient only for an active failover chain.
        if (failure.http_status == 404 and self.backups.len == 0) return .stop;
        const reset = failure.quotaReset();
        const can_switch = self.index < self.backups.len;
        const skip_wait = reset != null and (hooks.quota_reset_ms != null or can_switch);
        if (self.total < max_total_retries) {
            const n = self.local;
            const quick = self.backups.len == 0;
            const limit: usize = if (quick) retry.attempts - 1 else @min(self.policy.maxRetries, max_total_retries);
            if (!skip_wait and n < limit) {
                self.local += 1;
                self.total += 1;
                return .{ .wait = if (quick) failure.quick(n) else .{
                    .ms = self.policy.delay(n, failure.after_ms, io),
                    .number = n + 2,
                    .limit = limit + 1,
                } };
            }
            if (can_switch) {
                const route = self.backups[self.index];
                self.index += 1;
                self.total += 1;
                self.local = 0;
                return .{ .backup = route };
            }
        }
        if (reset) |ms| if (hooks.quota_reset_ms) |ptr| {
            ptr.* = ms;
        };
        return .stop;
    }
};

/// The backup gets the portable journal, never another endpoint's opaque
/// thinking blocks, provider-specific tool metadata or encrypted history.
pub fn portable(a: Allocator, req: llm.Request) !llm.Request {
    var result = req;
    var items: std.ArrayList(S) = .empty;
    for (req.items) |item| if (!llm.isNativeHistory(item)) {
        try items.append(a, item);
    };
    result.items = items.items;
    return result;
}

test "provider failover bounds total replays including switches and resets local budgets" {
    const b: llm.Config = .{ .model = "m", .api_key = "fixture", .base_url = "https://example.org" };
    var chain: Chain = .{ .policy = .{ .maxRetries = 1, .baseDelayMs = 0 }, .backups = &.{ b, b, b, b, b } };
    const failure: retry.Attempt = .{ .transient = true };
    for (0..4) |_| {
        try std.testing.expect(chain.next(failure, .{}, std.testing.io) == .wait);
        try std.testing.expect(chain.next(failure, .{}, std.testing.io) == .backup);
    }
    try std.testing.expect(chain.next(failure, .{}, std.testing.io) == .stop);
    try std.testing.expectEqual(8, chain.total);
}

test "provider failover offers only the final HTTP 429 reset to quota parking" {
    const b: llm.Config = .{ .model = "m", .api_key = "fixture", .base_url = "https://example.org" };
    var chain: Chain = .{ .backups = &.{b} };
    var reset: u32 = 0;
    const hooks: llm.Hooks = .{ .quota_reset_ms = &reset };
    var failure: retry.Attempt = .{ .http_status = 429, .after_ms = 20000, .transient = true };
    try std.testing.expect(chain.next(failure, hooks, std.testing.io) == .backup);
    try std.testing.expectEqual(0, reset);
    failure.tool_seen = true;
    try std.testing.expect(chain.next(failure, hooks, std.testing.io) == .stop);
    try std.testing.expectEqual(0, reset);
    failure.tool_seen = false;
    failure.after_ms = 12345;
    try std.testing.expect(chain.next(failure, hooks, std.testing.io) == .stop);
    try std.testing.expectEqual(12345, reset);
    var fallback: Chain = .{};
    try std.testing.expectEqual(10000, fallback.next(failure, .{}, std.testing.io).wait.ms);
}
