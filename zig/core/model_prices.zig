//! Exact USD per million token rates from Prime Agent 35ca7fa,
//! crates/pa-models/tests/fixtures/catalog.v1.json. The picker and the
//! request meter share endpoint matching and user-defined base rates.
const std = @import("std");
const frames = @import("protocol/frames.zig");
const Value = std.json.Value;

pub const Rates = struct {
    input: f64,
    output: f64,
    cache_read: ?f64 = null,
    cache_write: ?f64 = null,
    cache_write_1h: ?f64 = null,
};

const Entry = struct { id: []const u8, input: f64, output: f64, read: f64, write: f64 };

const openai = [_]Entry{
    .{ .id = "gpt-4", .input = 30, .output = 60, .read = 0, .write = 0 },
    .{ .id = "gpt-4-turbo", .input = 10, .output = 30, .read = 0, .write = 0 },
    .{ .id = "gpt-4.1", .input = 2, .output = 8, .read = 0.5, .write = 0 },
    .{ .id = "gpt-4.1-mini", .input = 0.4, .output = 1.6, .read = 0.1, .write = 0 },
    .{ .id = "gpt-4.1-nano", .input = 0.1, .output = 0.4, .read = 0.025, .write = 0 },
    .{ .id = "gpt-4o", .input = 2.5, .output = 10, .read = 1.25, .write = 0 },
    .{ .id = "gpt-4o-2024-05-13", .input = 5, .output = 15, .read = 0, .write = 0 },
    .{ .id = "gpt-4o-2024-08-06", .input = 2.5, .output = 10, .read = 1.25, .write = 0 },
    .{ .id = "gpt-4o-2024-11-20", .input = 2.5, .output = 10, .read = 1.25, .write = 0 },
    .{ .id = "gpt-4o-mini", .input = 0.15, .output = 0.6, .read = 0.075, .write = 0 },
    .{ .id = "gpt-5", .input = 1.25, .output = 10, .read = 0.125, .write = 0 },
    .{ .id = "gpt-5-chat-latest", .input = 1.25, .output = 10, .read = 0.125, .write = 0 },
    .{ .id = "gpt-5-mini", .input = 0.25, .output = 2, .read = 0.025, .write = 0 },
    .{ .id = "gpt-5-nano", .input = 0.05, .output = 0.4, .read = 0.005, .write = 0 },
    .{ .id = "gpt-5-pro", .input = 15, .output = 120, .read = 0, .write = 0 },
    .{ .id = "gpt-5.1", .input = 1.25, .output = 10, .read = 0.125, .write = 0 },
    .{ .id = "gpt-5.1-codex", .input = 1.25, .output = 5, .read = 0.125, .write = 1.25 },
    .{ .id = "gpt-5.1-codex-max", .input = 1.25, .output = 10, .read = 0.125, .write = 0 },
    .{ .id = "gpt-5.2", .input = 1.75, .output = 14, .read = 0.175, .write = 0 },
    .{ .id = "gpt-5.2-chat-latest", .input = 1.75, .output = 14, .read = 0.175, .write = 0 },
    .{ .id = "gpt-5.2-pro", .input = 21, .output = 168, .read = 0, .write = 0 },
    .{ .id = "gpt-5.3-chat-latest", .input = 1.75, .output = 14, .read = 0.175, .write = 0 },
    .{ .id = "gpt-5.3-codex", .input = 1.75, .output = 14, .read = 0.175, .write = 0 },
    .{ .id = "gpt-5.3-codex-spark", .input = 1.75, .output = 14, .read = 0.175, .write = 0 },
    .{ .id = "gpt-5.4", .input = 2.5, .output = 15, .read = 0.25, .write = 0 },
    .{ .id = "gpt-5.4-mini", .input = 0.75, .output = 4.5, .read = 0.075, .write = 0 },
    .{ .id = "gpt-5.4-nano", .input = 0.2, .output = 1.25, .read = 0.02, .write = 0 },
    .{ .id = "gpt-5.4-pro", .input = 30, .output = 180, .read = 0, .write = 0 },
    .{ .id = "gpt-5.5", .input = 5, .output = 30, .read = 0.5, .write = 0 },
    .{ .id = "gpt-5.5-pro", .input = 30, .output = 180, .read = 0, .write = 0 },
    .{ .id = "gpt-5.6", .input = 4, .output = 20, .read = 0.4, .write = 5 },
    .{ .id = "gpt-5.6-luna", .input = 0.2, .output = 1.2, .read = 0.02, .write = 0.25 },
    .{ .id = "gpt-5.6-sol", .input = 4, .output = 20, .read = 0.4, .write = 5 },
    .{ .id = "gpt-5.6-terra", .input = 2, .output = 12, .read = 0.2, .write = 2.5 },
    .{ .id = "gpt-6-astra", .input = 10, .output = 50, .read = 1, .write = 12.5 },
    .{ .id = "gpt-6-luna", .input = 0.1, .output = 0.5, .read = 0.01, .write = 0.125 },
    .{ .id = "gpt-6-sol", .input = 2, .output = 10, .read = 0.2, .write = 2.5 },
    .{ .id = "gpt-realtime-2.1", .input = 4, .output = 24, .read = 0.4, .write = 0 },
    .{ .id = "o1", .input = 15, .output = 60, .read = 7.5, .write = 0 },
    .{ .id = "o1-pro", .input = 150, .output = 600, .read = 0, .write = 0 },
    .{ .id = "o3", .input = 2, .output = 8, .read = 0.5, .write = 0 },
    .{ .id = "o3-mini", .input = 1.1, .output = 4.4, .read = 0.55, .write = 0 },
    .{ .id = "o3-pro", .input = 20, .output = 80, .read = 0, .write = 0 },
    .{ .id = "o4-mini", .input = 1.1, .output = 4.4, .read = 0.275, .write = 0 },
};

const anthropic = [_]Entry{
    .{ .id = "claude-fable-5", .input = 10, .output = 50, .read = 1, .write = 12.5 },
    .{ .id = "claude-fable-5-1", .input = 10, .output = 50, .read = 0.25, .write = 12.5 },
    .{ .id = "claude-haiku-4-5", .input = 1, .output = 5, .read = 0.1, .write = 1.25 },
    .{ .id = "claude-haiku-4-5-20251001", .input = 1, .output = 5, .read = 0.1, .write = 1.25 },
    .{ .id = "claude-opus-4-5", .input = 5, .output = 25, .read = 0.5, .write = 6.25 },
    .{ .id = "claude-opus-4-5-20251101", .input = 5, .output = 25, .read = 0.5, .write = 6.25 },
    .{ .id = "claude-opus-4-6", .input = 5, .output = 25, .read = 0.5, .write = 6.25 },
    .{ .id = "claude-opus-4-7", .input = 5, .output = 25, .read = 0.5, .write = 6.25 },
    .{ .id = "claude-opus-4-8", .input = 5, .output = 25, .read = 0.5, .write = 6.25 },
    .{ .id = "claude-opus-5", .input = 5, .output = 25, .read = 0.5, .write = 6.25 },
    .{ .id = "claude-opus-5-5", .input = 4, .output = 20, .read = 0.2, .write = 5 },
    .{ .id = "claude-sonnet-4-5", .input = 3, .output = 15, .read = 0.3, .write = 3.75 },
    .{ .id = "claude-sonnet-4-5-20250929", .input = 3, .output = 15, .read = 0.3, .write = 3.75 },
    .{ .id = "claude-sonnet-4-6", .input = 3, .output = 15, .read = 0.3, .write = 3.75 },
    .{ .id = "claude-sonnet-5", .input = 2, .output = 10, .read = 0.2, .write = 2.5 },
};

/// A matching malformed override is an error, not a reason to show a list price.
pub fn custom(a: std.mem.Allocator, overrides: ?Value, cfg: anytype) !?Rates {
    const prices = overrides orelse return null;
    if (prices != .object) return error.InvalidPrices;
    const provider = prices.object.get(@tagName(cfg.provider)) orelse return null;
    if (provider != .object) return error.InvalidPrices;
    const row = provider.object.get(cfg.model) orelse return null;
    if (row != .object) return error.InvalidRate;
    if (row.object.contains("base_url")) {
        const url = frames.getStringField(row.object, "base_url") orelse return error.InvalidEndpoint;
        if (!std.mem.eql(u8, std.mem.trimEnd(u8, cfg.base_url, "/"), std.mem.trimEnd(u8, url, "/"))) return null;
    }
    const rates = try std.json.parseFromValueLeaky(Rates, a, row, .{ .ignore_unknown_fields = true });
    for ([_]?f64{ rates.input, rates.output, rates.cache_read, rates.cache_write, rates.cache_write_1h }) |maybe| {
        if (maybe) |rate| if (rate < 0 or !std.math.isFinite(rate)) return error.InvalidRate;
    }
    return rates;
}

pub fn find(cfg: anytype) ?Rates {
    const url = std.mem.trimEnd(u8, cfg.base_url, "/");
    if (!std.mem.eql(u8, url, cfg.provider.defaults(null).base_url)) return null;
    const entries: []const Entry = switch (cfg.provider) {
        .responses, .chat_completions => &openai,
        .google, .bedrock => return null,
        .anthropic => &anthropic,
    };
    for (entries) |entry| {
        if (std.mem.eql(u8, cfg.model, entry.id)) return .{
            .input = entry.input,
            .output = entry.output,
            .cache_read = entry.read,
            .cache_write = entry.write,
            .cache_write_1h = if (cfg.provider == .anthropic and entry.write == 1.25 * entry.input) 2 * entry.input else null,
        };
    }
    return null;
}
