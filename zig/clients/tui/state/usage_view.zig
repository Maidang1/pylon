//! Render data for the "Usage" workbench panel.
//! Pure mapping from the current State plus forward-compatible optional fields
//! that token breakdown, context window, cost and turn history can populate later.
const std = @import("std");
const state = @import("state.zig");

pub const History = [7]f32;

pub const Data = struct {
    /// Current prompt window in tokens.
    context_used: ?u64 = null,
    context_limit: ?u64 = null,
    /// 0..100, rounded by the panel at render time.
    context_percent: ?f64 = null,
    /// Prompt composition in tokens. Null means unknown; never fabricated.
    system_tokens: ?u64 = null,
    tools_tokens: ?u64 = null,
    messages_tokens: ?u64 = null,
    /// Session totals.
    cost_usd: ?f64 = null,
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    /// Prompt-cache read tokens (matches the cache-hit percentage in State).
    cached_tokens: ?u64 = null,
    /// Seven recent turn heights normalized to 0..1.
    history: ?History = null,
    model: []const u8 = "",
    sandbox: []const u8 = "",
};

/// Uses only fields already reported by the daemon. Unknown values stay null.
pub fn fromState(s: *const state.State) Data {
    var d: Data = .{ .model = s.model, .sandbox = s.sandbox };
    const usage_seen = s.ctx_percent > 0 or s.total_input_tokens > 0 or s.total_output_tokens > 0 or
        s.total_cache_read_tokens > 0 or s.cache_reported or s.context_tokens > 0;
    if (usage_seen) d.context_percent = @floatFromInt(s.ctx_percent);
    if (s.context_tokens > 0) d.context_used = s.context_tokens;
    if (s.context_limit_tokens > 0) d.context_limit = s.context_limit_tokens;
    if (s.context_breakdown) |b| {
        d.system_tokens = b.system_tokens;
        d.tools_tokens = b.tools_tokens;
        d.messages_tokens = b.messages_tokens;
    }
    if (s.session_cost_usd) |cost| d.cost_usd = cost;
    if (s.total_input_tokens > 0 or s.total_output_tokens > 0 or s.cache_reported) {
        d.input_tokens = s.total_input_tokens;
        d.output_tokens = s.total_output_tokens;
    }
    if (s.cache_reported or s.total_cache_read_tokens > 0) d.cached_tokens = s.total_cache_read_tokens;
    if (s.usage_history_len > 0) {
        var history: History = .{ 0, 0, 0, 0, 0, 0, 0 };
        const len: usize = @min(s.usage_history_len, history.len);
        const offset = history.len - len;
        var i: usize = 0;
        while (i < len) : (i += 1) {
            history[offset + i] = @as(f32, @floatFromInt(s.usage_history[s.usage_history_len - len + i])) / 100.0;
        }
        d.history = history;
    }
    return d;
}

test "usage view maps existing session totals and keeps unknown fields null" {
    var s = state.State.init(std.testing.allocator);
    defer s.deinit();

    const empty = fromState(&s);
    try std.testing.expect(empty.context_percent == null);
    try std.testing.expect(empty.input_tokens == null);
    try std.testing.expect(empty.output_tokens == null);
    try std.testing.expect(empty.cached_tokens == null);
    try std.testing.expect(empty.system_tokens == null);
    try std.testing.expect(empty.cost_usd == null);
    try std.testing.expect(empty.history == null);

    s.ctx_percent = 37;
    s.total_input_tokens = 48_300;
    s.total_output_tokens = 1_800;
    s.total_cache_read_tokens = 31_400;
    s.total_cache_creation_tokens = 2_100;
    s.cache_reported = true;
    s.model = "claude-opus-4-5";
    s.sandbox = "on";
    const d = fromState(&s);
    try std.testing.expectEqual(@as(?f64, 37), d.context_percent);
    try std.testing.expectEqual(@as(?u64, 48_300), d.input_tokens);
    try std.testing.expectEqual(@as(?u64, 1_800), d.output_tokens);
    try std.testing.expectEqual(@as(?u64, 31_400), d.cached_tokens);
    try std.testing.expectEqualStrings("claude-opus-4-5", d.model);
    try std.testing.expectEqualStrings("on", d.sandbox);
    try std.testing.expect(d.context_used == null and d.context_limit == null);
    try std.testing.expect(d.system_tokens == null and d.tools_tokens == null and d.messages_tokens == null);
    try std.testing.expect(d.cost_usd == null);
    try std.testing.expect(d.history == null);

    s.recordContext(79_000, 128_000);
    s.context_breakdown = .{ .system_tokens = 8_200, .tools_tokens = 3_100, .messages_tokens = 67_700 };
    s.session_cost_usd = 0.34;
    const full = fromState(&s);
    try std.testing.expectEqual(@as(?u64, 79_000), full.context_used);
    try std.testing.expectEqual(@as(?u64, 128_000), full.context_limit);
    try std.testing.expectEqual(@as(?u64, 8_200), full.system_tokens);
    try std.testing.expectEqual(@as(?u64, 3_100), full.tools_tokens);
    try std.testing.expectEqual(@as(?u64, 67_700), full.messages_tokens);
    try std.testing.expectEqual(@as(?f64, 0.34), full.cost_usd);
    try std.testing.expect(full.history != null);
    try std.testing.expect(full.history.?[6] > 0.6 and full.history.?[6] < 0.63);
}
