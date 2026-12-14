//! Search the locally registered marketplace manifests. Queries do not install or fetch.
const std = @import("std");
const review = @import("review.zig");
const sources = @import("../management/package_source.zig");
const plugins = @import("store.zig");
const S = []const u8;
const Value = std.json.Value;
const values = @import("../../../core/values.zig");

pub const Hit = struct { name: S, marketplace: S, version: S, category: S, description: S, source_kind: S, source_path: ?S, source_review: ?review.Review = null };
const Registry = struct { marketplaces: []const struct { name: S, local_dir: S, kind: S = "", source: S = "" } = &.{} };
const Market = struct { name: S, market_review: review.Review };
const Panel = struct {
    diagnostics: std.ArrayList(S) = .empty,
    markets: std.ArrayList(Market) = .empty,
};

fn matches(query: S, fields: []const S, keywords: []const S) bool {
    var words = std.mem.tokenizeAny(u8, query, " \t\r\n");
    tokens: while (words.next()) |word| {
        for (fields) |field| if (std.ascii.findIgnoreCase(field, word) != null) continue :tokens;
        for (keywords) |kw| if (std.ascii.findIgnoreCase(kw, word) != null) continue :tokens;
        return false;
    }
    return true;
}

pub fn search(a: std.mem.Allocator, io: std.Io, home: S, query: S) ![]const Hit {
    return searchMarkets(a, io, home, query, &.{}, null);
}

// An installed manifest can have a different description than its catalog
// entry. Keep the corresponding source available when that description matches.
fn matchesEntry(query: S, market: S, entry: plugins.MarketplaceEntry, installed: []const Value) bool {
    const fields = [_]S{ market, entry.name, entry.description, entry.category orelse "" };
    if (matches(query, &fields, entry.keywords.items)) return true;
    for (installed) |row| {
        if (!values.eq(values.text(row, "name"), entry.name) or !values.eq(values.text(row, "marketplace"), market)) continue;
        if (matches(query, &(fields ++ [_]S{ values.text(row, "description"), values.text(row, "source") }), entry.keywords.items)) return true;
    }
    return false;
}

fn searchMarkets(a: std.mem.Allocator, io: std.Io, home: S, query: S, installed: []const Value, panel: ?*Panel) ![]const Hit {
    const reg = try plugins.marketplacesRegistryPath(a, home);
    const raw = std.Io.Dir.cwd().readFileAlloc(io, reg, a, .limited(plugins.MAX_MANIFEST_BYTES)) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    const markets = try std.json.parseFromSliceLeaky(Registry, a, raw, .{ .ignore_unknown_fields = true });
    var hits: std.ArrayList(Hit) = .empty;
    for (markets.marketplaces) |m| {
        if (panel) |out| try out.markets.append(a, .{ .name = m.name, .market_review = try review.marketReview(a, m) });
        var man = plugins.parseMarketplaceManifest(a, io, m.local_dir) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (panel) |out| try out.diagnostics.append(a, try a.print("Marketplace '{s}' failed to load ({s}).", .{ m.name, @errorName(err) }));
            continue;
        };
        defer man.deinit(a);
        for (man.plugins.items) |entry| {
            if (matchesEntry(query, m.name, entry, installed)) {
                const path = if (entry.source.kind == .local)
                    try std.fs.path.join(a, &.{ m.local_dir, entry.source.path.? })
                else
                    null;
                try hits.append(a, .{
                    .name = try a.dupe(u8, entry.name),
                    .marketplace = try a.dupe(u8, m.name),
                    .version = try a.dupe(u8, entry.version orelse "0.0.0"),
                    .category = try a.dupe(u8, entry.category orelse ""),
                    .description = try a.dupe(u8, entry.description),
                    .source_kind = @tagName(entry.source.kind),
                    .source_review = if (panel != null and entry.source.kind != .local) try review.entry(a, m.name, entry.source) else null,
                    .source_path = if (path) |dir| std.Io.Dir.cwd().realPathFileAlloc(io, dir, a) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => null,
                    } else null,
                });
            }
        }
    }

    return hits.items;
}

// Preserve the original installed-plugin records and diagnostics in search replies.
pub fn state(a: std.mem.Allocator, io: std.Io, home: S, query: S, installed: S) !S {
    const snapshot = try std.json.parseFromSliceLeaky(Value, a, installed, .{});
    var panel: Panel = .{};
    const installed_rows = values.field(snapshot, "plugins").array.items;
    for (installed_rows) |*plugin| {
        const source = values.text(plugin.*, "source");
        if (values.text(plugin.*, "marketplace").len != 0 or !sources.remotePath(source)) continue;
        const remote = try review.direct(a, source);
        const json = try std.json.Stringify.valueAlloc(a, remote, .{});
        try plugin.object.put(a, "source", .{ .string = remote.label });
        try plugin.object.put(a, "source_review", try std.json.parseFromSliceLeaky(Value, a, json, .{}));
    }
    const hits = try searchMarkets(a, io, home, query, installed_rows, &panel);
    for (values.field(snapshot, "diagnostics").array.items) |item| try panel.diagnostics.append(a, item.string);
    var rows: std.ArrayList(Value) = .empty;
    for (installed_rows) |plugin| {
        if (matches(query, &.{ values.text(plugin, "name"), values.text(plugin, "description"), values.text(plugin, "marketplace"), values.text(plugin, "source") }, &.{})) {
            try rows.append(a, plugin);
            continue;
        }
        // A keyword or category can match only the marketplace entry. After
        // installation that same query should offer management, not a second install.
        for (hits) |hit| {
            if (values.eq(values.text(plugin, "name"), hit.name) and values.eq(values.text(plugin, "marketplace"), hit.marketplace)) {
                try rows.append(a, plugin);
                break;
            }
        }
    }
    return std.json.Stringify.valueAlloc(a, .{
        .plugins = rows.items,
        .diagnostics = panel.diagnostics.items,
        .marketplaces = panel.markets.items,
        .search = query,
        .catalog = hits,
    }, .{});
}
