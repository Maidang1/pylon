//! Rank the mixed /plugins list. Daemon results can also match marketplace
//! keywords, which aren't part of the public row. Keep those matches.
const std = @import("std");
const j = @import("state_json.zig");
const S = []const u8;

pub const Filter = enum {
    all,
    installed,
    marketplace,
    mcp,

    pub fn next(f: Filter, backwards: bool) Filter {
        const n = @typeInfo(Filter).@"enum".field_names.len;
        return @fromBackingInt(@intCast((@as(usize, @backingInt(f)) + if (backwards) n - 1 else @as(usize, 1)) % n));
    }
};

pub const Match = struct {
    row: j.Value,
    score: usize,

    pub fn less(_: void, left: Match, right: Match) bool {
        return left.score < right.score;
    }
};

fn fieldScore(field: S, token: S, identity: bool) ?usize {
    if (std.ascii.findIgnoreCase(field, token)) |at| {
        if (identity and at == 0) return if (token.len == field.len) 0 else 10000 + field.len - token.len;
        if (at == 0 or !std.ascii.isAlphanumeric(field[at - 1])) return if (identity) 20000 else 50000;
        return (if (identity) @as(usize, 30000) else 60000) + at;
    }
    // Prime accepts abbreviations with a contiguous run of at least half
    // the query. Restrict this fallback to ASCII so UTF-8 bytes stay intact.
    if (!identity or token.len < 2) return null;
    for (token) |ch| if (!std.ascii.isAscii(ch)) return null;
    var first: usize = 0;
    var run: usize = 0;
    var longest: usize = 0;
    var matched: usize = 0;
    for (field, 0..) |byte, index| {
        if (std.ascii.toLower(byte) != std.ascii.toLower(token[matched])) {
            run = 0;
            continue;
        }
        if (matched == 0) first = index;
        run += 1;
        longest = @max(longest, run);
        matched += 1;
        if (matched == token.len) {
            if (longest < @max(2, (token.len + 1) / 2)) return null;
            return 40000 + (index + 1 - first - matched) * 200;
        }
    }
    return null;
}

pub fn rank(row: j.Value, query: S, service: j.Value, daemon_match: bool) ?Match {
    var words = std.mem.tokenizeAny(u8, query, " \t\r\n");
    var total: usize = 0;
    while (words.next()) |word| {
        const missing = std.math.maxInt(usize);
        var best: usize = missing;
        for ([_]S{ j.text(row, "name"), j.text(row, "marketplace"), j.text(service, "serviceId"), j.text(service, "label") }) |field| {
            best = @min(best, fieldScore(field, word, true) orelse missing);
        }
        for (j.items(j.get(service, "aliases"))) |alias| {
            if (alias == .string) best = @min(best, fieldScore(alias.string, word, true) orelse missing);
        }
        if (best == missing) {
            for ([_]S{ j.text(row, "description"), j.text(row, "category"), j.text(row, "url"), j.text(row, "command"), j.text(service, "description"), j.text(service, "category"), j.text(service, "publisher") }) |field| {
                best = @min(best, fieldScore(field, word, false) orelse missing);
            }
        }
        if (best == missing and !daemon_match) return null;
        total += if (best == missing) 70000 else best;
    }
    return .{ .row = row, .score = total };
}

test "plugin search needs every token, ranks identity first and preserves keyword hits" {
    const t = std.testing;
    const card = try std.json.parseFromSlice(j.Value, t.allocator,
        \\{"serviceId":"offline-board","aliases":["tracker"],"description":"Find issues"}
    , .{});
    defer card.deinit();
    const v = card.value;
    try t.expect(rank(v, "TRACKER issues", v, false) != null);
    try t.expect(rank(v, "tracker other", v, false) == null);
    try t.expect(rank(v, "offbo", v, false).?.score < rank(v, "issues", v, false).?.score);
    try t.expect(rank(v, "keyword", .null, true) != null);
    try t.expectEqual(Filter.mcp, Filter.all.next(true));
}
