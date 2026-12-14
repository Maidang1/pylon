//! Budget the next request. Provider usage measures the immutable prefix;
//! estimate only the subsequent messages until the next measurement.
const std = @import("std");
const llm = @import("../llm/responses.zig");
const Session = @import("../session/session.zig").Session;
const Measurement = @import("../session/context_window.zig").ContextWindow.Measurement;
pub const limits = @import("../llm/context_limits.zig").limits;

fn textTokens(text: []const u8) u64 {
    // Code and JSON are punctuation-heavy. UTF-8 prose often needs more
    // tokens per byte than English, especially in mixed-language prompts.
    var weight: u64 = 0;
    for (text) |c| weight += if (c < 128) @as(u64, 2) else 3;
    return (weight + 5) / 6;
}

pub fn itemTokens(item: []const u8) u64 {
    var remaining = item;
    var total: u64 = 4;
    // Inline media is tokenized by the provider. Counting base64 as prose
    // can compact a small video out of the very request that attached it.
    const suffix = "_url\":\"data:";
    while (std.mem.indexOf(u8, remaining, suffix)) |pos| {
        const url = remaining[pos + suffix.len ..];
        const end = std.mem.indexOfScalar(u8, url, '"') orelse return total;
        if (std.mem.startsWith(u8, url, "video/") or std.mem.startsWith(u8, url, "image/")) {
            total += textTokens(remaining[0..pos]) + 1024;
        } else total += textTokens(remaining[0 .. pos + suffix.len + end]);
        remaining = url[end + 1 ..];
    }
    return total + textTokens(remaining);
}

fn estimateItems(a: std.mem.Allocator, cfg: llm.Config, items: []const []const u8) u64 {
    // Use the provider's actual projection for native Responses turns.
    // This includes opaque content and avoids counting portable mirrors twice.
    var total: u64 = 0;
    for (items) |item| {
        if (!llm.isNativeHistory(item)) {
            total += itemTokens(item);
        } else if (cfg.provider == .responses) {
            var input: std.Io.Writer.Allocating = .init(a);
            defer input.deinit();
            llm.writeInput(&input.writer, cfg, items) catch continue;
            return itemTokens(input.written());
        }
    }
    return total;
}

fn requestKey(cfg: llm.Config, instructions: []const u8, schema: []const u8, search: bool) u64 {
    var h = std.hash.Wyhash.init(@intFromBool(search));
    h.update(@tagName(cfg.provider));
    h.update(cfg.base_url);
    h.update(cfg.model);
    h.update(instructions);
    h.update(schema);
    return h.final();
}

pub fn observe(s: *Session, cfg: llm.Config, r: *const llm.TurnResult, instructions: []const u8) void {
    // Both providers already include cache reads in input_tokens. A helper
    // completion or cumulative session usage is not a window measurement.
    const input = r.input_tokens orelse return;
    if (input == 0) return;
    s.mutex.lockUncancelable(s.rt.io);
    defer s.mutex.unlock(s.rt.io);
    s.context.measurement = .{
        .key = requestKey(cfg, instructions, s.turn.schema orelse "", s.turn.search),
        .items = s.context.history.items.len,
        .tokens = input,
    };
}

fn estimate(a: std.mem.Allocator, cfg: llm.Config, items: []const []const u8, instructions: []const u8, schema: []const u8, search: bool, measurement: ?Measurement) u64 {
    if (measurement) |m| {
        if (m.items <= items.len and m.key == requestKey(cfg, instructions, schema, search))
            return m.tokens +| estimateItems(a, cfg, items[m.items..]);
    }
    return textTokens(instructions) + textTokens(schema) + textTokens(llm.PTC_TOOL_SCHEMA_JSON) + estimateItems(a, cfg, items);
}

pub fn estimatedTokens(s: *Session, cfg: llm.Config) !u64 {
    const a = s.allocator;
    var current = try @import("loop.zig").instructions(s);
    defer current.deinit(a);
    return estimate(a, cfg, s.historyItems(), current.text, s.turn.schema orelse "", s.turn.search, s.context.measurement);
}

pub fn shouldCompact(s: *Session) bool {
    if (s.historyItems().len == 0) return false;
    var settings = s.llmSnapshot() catch return false;
    defer settings.deinit(s.allocator);
    const model = s.modelOverrideDup(s.allocator) catch return false;
    defer if (model) |m| s.allocator.free(m);
    var cfg = settings.config();
    if (model) |m| cfg.model = m;
    const tokens = estimatedTokens(s, cfg) catch return false;
    return tokens >= limits(cfg, s.rt.paths.environ_map).threshold;
}

test "context budget measures only new items, including images, after usage" {
    const a = std.testing.allocator;
    var cfg = llm.Config{ .base_url = "endpoint", .model = "gpt-5.2-codex", .api_key = "" };
    const image = "{\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64," ++ @as([10000]u8, @splat('A')) ++ "\"}]}";
    const items = [_][]const u8{ "old", image };
    const m = Measurement{ .key = requestKey(cfg, "rules", "", false), .tokens = 125000, .items = 1 };
    try std.testing.expectEqual(125000 + itemTokens(image), estimate(a, cfg, &items, "rules", "", false, m));
    try std.testing.expect(itemTokens(image) >= 1024 and itemTokens(image) < 1100);
    const video = "{\"type\":\"input_video\",\"video_url\":\"data:video/mp4;base64," ++ @as([10000]u8, @splat('A')) ++ "\"}";
    try std.testing.expect(itemTokens(video) >= 1024 and itemTokens(video) < 1100);
    try std.testing.expect(estimate(a, cfg, &items, "changed", "", false, m) < 2000);
    cfg.model = "mock";
    try std.testing.expect(estimate(a, cfg, &items, "rules", "", false, m) < 2000);
    try std.testing.expect(estimate(a, cfg, &items, &@as([5000]u8, @splat('r')), "", false, null) > 2000);
}

test "context budget reserves model output and honors bounded environment overrides" {
    const cfg = llm.Config{ .base_url = "", .model = "gpt-5.2-codex", .api_key = "" };
    try std.testing.expectEqual(244800, limits(cfg, null).threshold);
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PYLON_CONTEXT_WINDOW", "12000");
    try env.put("PYLON_MAX_OUTPUT_TOKENS", "2000");
    try std.testing.expectEqual(9000, limits(cfg, &env).threshold);
    try env.put("PYLON_AUTO_COMPACT_TOKENS", "7000");
    try std.testing.expectEqual(7000, limits(cfg, &env).threshold);
    try env.put("PYLON_AUTO_COMPACT_TOKENS", "18000");
    try std.testing.expectEqual(10000, limits(cfg, &env).threshold);
}

test "context budget only counts the compatible representation of native compaction" {
    const a = std.testing.allocator;
    var cfg = llm.Config{ .base_url = "url", .model = "m", .api_key = "" };
    const items = [_][]const u8{
        \\{"type":"pylon_responses_content","compaction":true,"items":[{"type":"compaction","encrypted_content":"opaque"}],"model":"m","base_url":"url/"}
        ,
        \\{"role":"user","content":"summary"}
    };
    const projected =
        \\[{"type":"compaction","encrypted_content":"opaque"}]
    ;
    try std.testing.expectEqual(itemTokens(projected), estimateItems(a, cfg, &items));
    cfg.model = "another";
    try std.testing.expectEqual(itemTokens("[" ++ items[1] ++ "]"), estimateItems(a, cfg, &items));
}
