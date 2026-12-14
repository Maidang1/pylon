//! Per-request USD estimates. Persist the computed amounts, never a key or
//! endpoint, so a configuration change cannot reprice an old conversation.
const std = @import("std");
const llm = @import("responses.zig");
const catalog = @import("../../core/model_prices.zig");
const Cost = @import("../../core/protocol/usage.zig").Cost;
const Allocator = std.mem.Allocator;
const Rates = catalog.Rates;

pub const Source = enum { catalog, custom, unknown_price, invalid_price, missing_usage };

pub const Record = struct {
    provider: []const u8,
    model: []const u8,
    service_tier: llm.ServiceTier,
    input_tokens: ?u64,
    output_tokens: ?u64,
    cache_read_tokens: ?u64,
    cache_creation_tokens: ?u64,
    cache_write_1h_tokens: ?u64,
    price_source: Source = .unknown_price,
    cost_usd: ?Cost = null,
};

/// The daemon also preserves model_prices when /config saves other fields.
/// An explicit invalid rate must not silently fall through to a list price.
fn custom(a: Allocator, io: std.Io, home: []const u8, cfg: llm.Config) !?Rates {
    const path = try std.fs.path.join(a, &.{ home, "config.json" });
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const obj = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
    if (obj != .object) return error.InvalidConfig;
    return catalog.custom(a, obj.object.get("model_prices"), cfg);
}

fn amount(tokens: u64, rate: ?f64, multiplier: f64) ?f64 {
    if (tokens == 0) return 0;
    return @as(f64, @floatFromInt(tokens)) * (rate orelse return null) * multiplier / 1_000_000;
}

fn calculate(cfg: llm.Config, counts: llm.Meter, rates: Rates) ?Cost {
    const input = counts.input_tokens orelse return null;
    const output = counts.output_tokens orelse return null;
    const read = counts.cache_read_tokens orelse 0;
    const write = counts.cache_creation_tokens orelse 0;
    const hour = counts.cache_write_1h_tokens orelse 0;
    if (hour > write or read > input or write > input - read) return null;
    const multiplier: f64 = if (cfg.provider.supportsTier()) switch (counts.service_tier orelse cfg.tier) {
        .flex => 0.5,
        .priority => if (std.mem.eql(u8, cfg.model, "gpt-5.5")) 2.5 else 2,
        else => 1,
    } else 1;
    var cost = Cost{
        .input = amount(input - read - write, rates.input, multiplier) orelse return null,
        .output = amount(output, rates.output, multiplier) orelse return null,
        .cache_read = amount(read, rates.cache_read, multiplier) orelse return null,
        .cache_write = (amount(write - hour, rates.cache_write, multiplier) orelse return null) +
            (amount(hour, rates.cache_write_1h, multiplier) orelse return null),
    };
    cost.total = cost.input + cost.output + cost.cache_read + cost.cache_write;
    return if (std.math.isFinite(cost.total)) cost else null;
}

pub fn record(allocator: Allocator, io: std.Io, home: []const u8, cfg: llm.Config, counts: llm.Meter) Record {
    var row = Record{
        .provider = @tagName(cfg.provider),
        .model = cfg.model,
        .service_tier = counts.service_tier orelse cfg.tier,
        .input_tokens = counts.input_tokens,
        .output_tokens = counts.output_tokens,
        .cache_read_tokens = counts.cache_read_tokens,
        .cache_creation_tokens = counts.cache_creation_tokens,
        .cache_write_1h_tokens = counts.cache_write_1h_tokens,
    };
    if (counts.input_tokens == null or counts.output_tokens == null) {
        row.price_source = .missing_usage;
        return row;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const local = custom(arena.allocator(), io, home, cfg) catch {
        row.price_source = .invalid_price;
        return row;
    };
    const rates = local orelse catalog.find(cfg) orelse return row;
    row.cost_usd = calculate(cfg, counts, rates) orelse return row;
    row.price_source = if (local != null) .custom else .catalog;
    return row;
}

test "usage costs separate cache reads and writes, respect the returned tier and never match a proxy by model alone" {
    var cfg = llm.providerDefaults(.responses, null);
    cfg.model = "gpt-5.5";
    cfg.tier = .priority;
    const rates = catalog.find(cfg).?;
    const cost = calculate(cfg, .{ .input_tokens = 12000, .cache_read_tokens = 4000, .cache_creation_tokens = 7000, .output_tokens = 100, .service_tier = .flex }, rates).?;
    try std.testing.expectApproxEqAbs(0.005, cost.total, 1e-12);
    try std.testing.expectApproxEqAbs(12.5, calculate(cfg, .{ .input_tokens = 1_000_000, .output_tokens = 0 }, rates).?.total, 1e-12);
    cfg.base_url = "https://example.invalid/v1";
    try std.testing.expect(catalog.find(cfg) == null);
    cfg.base_url = llm.providerDefaults(.responses, null).base_url;
    cfg.model = "gpt-5.5-unlisted";
    try std.testing.expect(catalog.find(cfg) == null);
}

test "usage costs support mixed Anthropic cache durations and exact zero prices" {
    const cfg = llm.providerDefaults(.anthropic, null);
    const counts = llm.Meter{ .input_tokens = 1100, .output_tokens = 40, .cache_read_tokens = 500, .cache_creation_tokens = 500, .cache_write_1h_tokens = 200 };
    const cost = calculate(cfg, counts, catalog.find(cfg).?).?;
    try std.testing.expectApproxEqAbs(0.0003, cost.input, 1e-12);
    try std.testing.expectApproxEqAbs(0.002325, cost.cache_write, 1e-12);
    try std.testing.expectApproxEqAbs(0.003375, cost.total, 1e-12);
    try std.testing.expect(calculate(cfg, counts, .{ .input = 1, .output = 2 }) == null);
    const zero = Rates{ .input = 0, .output = 0, .cache_read = 0, .cache_write = 0, .cache_write_1h = 0 };
    try std.testing.expectEqual(0, calculate(cfg, counts, zero).?.total);
}

test "usage costs load a local rate override, reject negative prices and preserve missing counts" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const home = try dir.dir.realPathFileAlloc(io, ".", a);
    defer a.free(home);
    var cfg = llm.providerDefaults(.responses, null);
    cfg.model = "gpt-5.4";
    const counts = llm.Meter{ .input_tokens = 1_000_000, .output_tokens = 0 };
    try std.testing.expectEqual(.catalog, record(a, io, home, cfg, counts).price_source);
    try dir.dir.writeFile(io, .{ .sub_path = "config.json", .data =
        \\{"model_prices":{"responses":{"gpt-5.4":{"input":0.01,"output":0}}}}
    });
    const local = record(a, io, home, cfg, counts);
    try std.testing.expectEqual(.custom, local.price_source);
    try std.testing.expectApproxEqAbs(0.01, local.cost_usd.?.total, 1e-12);
    try std.testing.expectEqual(.missing_usage, record(a, io, home, cfg, .{ .output_tokens = 0 }).price_source);
    try dir.dir.writeFile(io, .{ .sub_path = "config.json", .data =
        \\{"model_prices":{"responses":{"gpt-5.4":{"input":-1,"output":0}}}}
    });
    try std.testing.expectEqual(.invalid_price, record(a, io, home, cfg, counts).price_source);
}
