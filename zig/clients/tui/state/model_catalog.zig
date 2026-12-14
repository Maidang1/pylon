//! Merge the queried provider with user-owned model metadata. Discovery must
//! never fan out to other endpoints or carry a launch key across providers.
const std = @import("std");
const j = @import("state_json.zig");
const auth = @import("../../../core/provider_auth.zig");
const capabilities = @import("../../shared/model_capabilities.zig");
const prices = @import("../../../core/model_prices.zig");
const S = []const u8;
const A = std.mem.Allocator;
const V = j.Value;
const eq = std.mem.eql;
const trim = @import("../../../core/text.zig").trim;

pub fn active(s: anytype) S {
    if (s.launch_options) |launch| if (launch.provider) |id| return id;
    const cfg = s.panels.config();
    const profile = j.text(cfg, "provider_id");
    if (profile.len > 0) return profile;
    const protocol = j.text(cfg, "provider");
    return if (protocol.len == 0) "responses" else protocol;
}

const Source = struct { id: S, protocol: S, ready: bool };

fn read(a: A, io: std.Io, home: S, name: S) !V {
    const path = try std.fs.path.join(a, &.{ home, name });
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return .null,
        else => return err,
    };
    return std.json.parseFromSliceLeaky(V, a, bytes, .{});
}

extern "c" fn fnmatch(pattern: [*:0]const u8, value: [*:0]const u8, flags: c_int) c_int;

pub const Catalog = struct {
    storage: ?std.heap.ArenaAllocator = null,
    sources: std.ArrayList(Source) = .empty,
    local: V = .null,
    remote: S = "",
    allowed: ?[]const [:0]const u8 = null,
    recent: std.ArrayList(S) = .empty,
    overrides: ?V = null,
    cycle_backward: ?bool = null,

    pub fn deinit(c: *Catalog) void {
        if (c.storage) |*arena| arena.deinit();
        c.* = .{};
    }

    pub fn loadLocal(c: *Catalog, alloc: A, io: std.Io, home: S) !void {
        if (c.storage == null) c.storage = .init(alloc);
        c.local = j.get(try read(c.storage.?.allocator(), io, home, "models.json"), "providers");
    }

    fn source(c: *const Catalog, id: S) ?Source {
        for (c.sources.items) |row| if (eq(u8, row.id, id)) return row;
        return null;
    }

    // Retain confirmed selections for this client. A cycle should never write
    // the user's settings file just to affect the order of the next picker.
    pub fn remember(c: *Catalog, allocator: A, provider: S, model: S) !void {
        if (provider.len == 0 or model.len == 0) return;
        if (c.storage == null) c.storage = .init(allocator);
        const a = c.storage.?.allocator();
        const key = try a.print("{s}/{s}", .{ provider, model });
        for (c.recent.items, 0..) |old, i| {
            if (eq(u8, old, key)) {
                _ = c.recent.orderedRemove(i);
                break;
            }
        }
        try c.recent.insert(a, 0, key);
        if (c.recent.items.len > 20) _ = c.recent.pop();
    }

    pub fn recentRank(c: *const Catalog, key: S) usize {
        for (c.recent.items, 0..) |old, i| if (eq(u8, old, key)) return i;
        return std.math.maxInt(usize);
    }

    pub fn reload(c: *Catalog, s: anytype, requested: S) !void {
        var next = Catalog{ .storage = .init(s.allocator) };
        errdefer next.deinit();
        const a = next.storage.?.allocator();
        next.remote = try a.dupe(u8, requested);
        for (c.recent.items) |key| try next.recent.append(a, try a.dupe(u8, key));
        const id = active(s);
        const protocol = j.text(s.panels.config(), "provider");
        try next.sources.append(a, .{ .id = try a.dupe(u8, id), .protocol = try a.dupe(u8, protocol), .ready = true });
        if (s.paths) |paths| if (s.io) |io| {
            // Credentials stay in temporary storage. Only public IDs, the
            // protocol and availability survive this lookup.
            var scratch = std.heap.ArenaAllocator.init(s.allocator);
            defer scratch.deinit();
            const tmp = scratch.allocator();
            next.local = j.get(try read(a, io, paths.home, "models.json"), "providers");
            for (try @import("provider_login.zig").rows(s, tmp)) |row| {
                if (eq(u8, row.id, id)) {
                    next.sources.items[0].protocol = @tagName(row.provider);
                    continue;
                }
                if (row.source == .none and j.get(next.local, row.id) == .null) continue;
                try next.sources.append(a, .{
                    .id = try a.dupe(u8, row.id),
                    .protocol = @tagName(row.provider),
                    .ready = row.status == .configured or row.refreshable,
                });
            }
            if (next.local == .object) for (next.local.object.keys()) |provider| {
                if (next.source(provider) == null and auth.validId(provider))
                    try next.sources.append(a, .{ .id = provider, .protocol = "", .ready = false });
            };
            var recent: V = .null;
            for ([_]S{ "config.json", "settings.json" }) |file| {
                const doc = try read(tmp, io, paths.home, file);
                if (eq(u8, file, "config.json") and doc == .object) {
                    if (doc.object.get("model_prices")) |rates| {
                        const bytes = try std.json.Stringify.valueAlloc(a, rates, .{});
                        next.overrides = try std.json.parseFromSliceLeaky(V, a, bytes, .{});
                    }
                }
                if (j.get(doc, "recentModels") == .array) recent = j.get(doc, "recentModels");
                const list = j.get(doc, "allowedModels");
                if (list == .null) continue;
                if (list != .array) return error.InvalidAllowedModels;
                var patterns: std.ArrayList([:0]const u8) = .empty;
                for (list.array.items) |item| {
                    if (item != .string) return error.InvalidAllowedModels;
                    try patterns.append(a, try a.dupeSentinel(u8, try std.ascii.allocLowerString(tmp, trim(item.string)), 0));
                }
                next.allowed = patterns.items;
            }
            for (j.items(recent)) |key| {
                if (next.recent.items.len >= 20) break;
                if (key == .string and next.recentRank(key.string) == std.math.maxInt(usize))
                    try next.recent.append(a, try a.dupe(u8, key.string));
            }
        };
        c.deinit();
        c.* = next;
    }

    pub fn permits(c: *const Catalog, a: A, provider: S, model: S) !bool {
        const patterns = c.allowed orelse return true;
        const full = try a.print("{s}/{s}", .{ provider, model });
        const selector = try a.dupeSentinel(u8, try std.ascii.allocLowerString(a, full), 0);
        for (patterns) |pattern| {
            if (fnmatch(pattern, selector, 0) == 0 or fnmatch(pattern, selector[provider.len + 1 ..], 0) == 0) return true;
        }
        return false;
    }

    pub fn ready(c: *const Catalog, provider: S) bool {
        return if (c.source(provider)) |row| row.ready else false;
    }
};

pub const Row = struct {
    provider: S,
    id: S,
    key: S,
    meta: V = .null,
    current: bool = false,
    ready: bool = true,
    listed: bool = false,
    custom: bool = false,
    rank: usize = 0,
    recent: usize = std.math.maxInt(usize),
};

pub fn makeRow(s: anytype, a: A, provider: S, id: S) !Row {
    const same = eq(u8, provider, active(s));
    return .{
        .provider = provider,
        .id = id,
        .key = try a.print("{s}/{s}", .{ provider, id }),
        .current = same and eq(u8, id, s.model),
        .ready = same or s.panels.catalog.ready(provider),
    };
}

pub fn ratesFor(s: anytype, a: A, model: Row) ?prices.Rates {
    const c = &s.panels.catalog;
    const same = eq(u8, model.provider, active(s));
    const name = if (c.source(model.provider)) |src| src.protocol else j.text(s.panels.config(), "provider");
    const cfg = .{
        .provider = std.meta.stringToEnum(auth.Protocol, name) orelse return null,
        .model = model.id,
        // The public snapshot only confirms the active provider's URL.
        .base_url = if (same) j.text(s.panels.config(), "base_url") else "",
    };
    const local = prices.custom(a, c.overrides, cfg) catch return null;
    return local orelse prices.find(cfg);
}

// Identity is (provider, ID). A slash inside a gateway model ID stays intact.
pub fn rows(s: anytype, a: A) ![]Row {
    const c = &s.panels.catalog;
    var list: std.StringArrayHashMapUnmanaged(Row) = .empty;
    const remote = if (c.remote.len > 0) c.remote else active(s);
    for (s.panels.rows(.models)) |item| {
        if (item != .string or item.string.len == 0) continue;
        var model = try makeRow(s, a, remote, item.string);
        model.listed = true;
        try list.put(a, model.key, model);
    }
    if (c.local == .object) for (c.local.object.keys(), c.local.object.values()) |provider, entry| {
        if (!auth.validId(provider)) continue;
        for (j.items(j.get(entry, "models"))) |meta| {
            const id = j.text(meta, "id");
            if (id.len == 0) continue;
            var model = try makeRow(s, a, provider, id);
            model.meta = meta;
            model.listed = true;
            try list.put(a, model.key, model);
        }
    };
    if (s.model.len != 0) {
        const current = try makeRow(s, a, active(s), s.model);
        if (!list.contains(current.key)) try list.put(a, current.key, current);
    }
    return list.values();
}

const order = [_]S{ "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra" };
fn levelRank(level: S) usize {
    for (order, 0..) |name, i| if (eq(u8, level, name)) return i;
    return order.len;
}

pub fn activeTarget(s: anytype) capabilities.Target {
    const config = s.panels.config();
    return .{
        .protocol = auth.Protocol.alias(j.text(config, "provider")) orelse .responses,
        .provider = active(s),
        .base = j.text(config, "base_url"),
        .model = s.model,
    };
}

pub fn currentRow(s: anytype, a: A) !Row {
    var row = try makeRow(s, a, active(s), s.model);
    const entry = j.get(s.panels.catalog.local, row.provider);
    for (j.items(j.get(entry, "models"))) |item| {
        if (eq(u8, j.text(item, "id"), row.id)) row.meta = item;
    }
    return row;
}

pub fn levels(s: anytype, a: A, model: Row) ![]const S {
    return try declaredLevels(s, a, model) orelse &.{"default"};
}

pub fn declaredLevels(s: anytype, a: A, model: Row) !?[]const S {
    const c = &s.panels.catalog;
    var identity = activeTarget(s);
    if (!eq(u8, model.provider, identity.provider)) {
        identity.provider = model.provider;
        identity.base = "";
        if (c.source(model.provider)) |src| identity.protocol = auth.Protocol.alias(src.protocol) orelse .responses;
    }
    identity.model = model.id;
    const reasoning = j.get(model.meta, "reasoning");
    const map = j.get(model.meta, "thinkingLevelMap");
    const remote = if (c.remote.len > 0) c.remote else active(s);
    const reported = if (s.panels.model_error.len == 0 and eq(u8, model.provider, remote)) j.get(s.panels.reasoningLevels(), model.id) else V.null;
    const local = j.get(model.meta, "reasoning_levels");
    const known = if (local == .array) local else reported;
    var values: std.ArrayList(S) = .empty;
    try values.append(a, "default");
    if (map == .object) {
        // A sparse Prime map disables explicit nulls. Above high, a level
        // needs an explicit mapping. A wired map can override reasoning=false.
        const wired = for (map.object.values()) |v| {
            if (v == .string and v.string.len > 0) break true;
        } else false;
        if (!wired and !j.flag(model.meta, "reasoning")) return &.{"default"};
        for (order, 0..) |level, i| {
            const key = if (i == 0) "off" else level;
            if (map.object.get(key)) |v| {
                if (v != .string or v.string.len == 0) continue;
            } else if (i > levelRank("high")) continue;
            try values.append(a, level);
        }
    } else if (reasoning == .bool and !reasoning.bool) {
        return &.{"default"};
    } else if (known == .array) {
        outer: for (known.array.items) |item| {
            if (item != .string or item.string.len == 0) continue;
            const level = @import("../../../core/protocol/launch.zig").thinkingLevel(item.string) orelse continue;
            for (values.items) |old| if (eq(u8, level, old)) continue :outer;
            try values.append(a, level);
        }
    } else if (reasoning == .bool) {
        try values.appendSlice(a, order[0 .. levelRank("high") + 1]);
    } else {
        try values.appendSlice(a, identity.known() orelse return null);
    }
    if (identity.adapter()) |allowed| {
        var n: usize = 1;
        for (values.items[1..]) |level| {
            if (!capabilities.contains(allowed, level)) continue;
            values.items[n] = level;
            n += 1;
        }
        values.shrinkRetainingCapacity(n);
    }
    if (values.items.len == 2 and eq(u8, values.items[1], "none")) return &.{"default"};
    return values.items;
}

pub fn effortIndex(opts: []const S, current: S) usize {
    if (current.len == 0 or eq(u8, current, "default")) return 0;
    const target = levelRank(if (eq(u8, current, "off")) "none" else current);
    var higher: ?usize = null;
    var lower: usize = 0;
    for (opts[1..], 1..) |opt, i| {
        if (eq(u8, current, opt)) return i;
        const rank = levelRank(opt);
        if (rank >= target and (higher == null or rank < levelRank(opts[higher.?]))) higher = i;
        if (rank < target and (lower == 0 or rank > levelRank(opts[lower]))) lower = i;
    }
    return higher orelse lower;
}

pub fn save(s: anytype, a: A, model: Row, effort: ?S, cycling: bool) !void {
    if (!model.ready) return s.noticeFmt("{s} requires sign in. Use /login {s} first.", .{ model.provider, model.provider });
    if (!try s.panels.catalog.permits(a, model.provider, model.id)) return s.noticeFmt("{s} is blocked by allowedModels.", .{model.key});
    const declared = try declaredLevels(s, a, model);
    const opts: []const S = declared orelse &.{"default"};
    const saved = j.text(s.panels.config(), "reasoning_effort");
    if (effort) |explicit| if (!capabilities.contains(opts, explicit)) {
        s.panel = .none;
        return s.notice("The selected effort is no longer available. Open /models to choose again.");
    };
    const value = if (declared == null and saved.len > 0) saved else opts[effortIndex(opts, effort orelse saved)];
    const switching = !eq(u8, active(s), model.provider);
    // Provider changes and quick cycles stay scoped to this client. The daemon
    // discards the launch key when a provider is explicitly changed.
    if (switching or cycling) {
        return s.saveConfig(.{ .session_only = true, .provider = if (switching) @as(?S, model.provider) else null, .model = model.id, .reasoning_effort = value });
    }
    if (effort == null and !model.custom and (saved.len == 0 or eq(u8, saved, value))) return s.saveModel(.{ .model = model.id });
    return s.saveModel(.{ .model = model.id, .reasoning_effort = value });
}

pub fn cycle(s: anytype, backward: bool) !void {
    if (s.connection != .connected) return s.notice("Connect before switching models.");
    if (s.panels.catalog.cycle_backward != null) return;
    try @import("state_panels.zig").refreshModels(s);
    if (s.panels.catalog.storage == null) return;
    if (!s.panels.model_loading) return finishCycle(s, backward);
    s.panels.catalog.cycle_backward = backward;
}

pub fn finishCycle(s: anytype, backward: bool) !void {
    s.panels.catalog.cycle_backward = null;
    if (s.panel != .none or s.panels.hasDecision()) return;
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var available: std.ArrayList(Row) = .empty;
    var index: usize = 0;
    for (try rows(s, a)) |item| {
        if (!item.ready or !item.listed) continue;
        if (item.current) index = available.items.len;
        try available.append(a, item);
    }
    const count = available.items.len;
    if (count < 2) {
        if (s.panels.model_error.len != 0) return s.notice(s.panels.model_error);
        return s.notice("No other models available to cycle");
    }
    const next = if (backward) (index + count - 1) % count else (index + 1) % count;
    try save(s, a, available.items[next], null, true);
}

test "effort declarations honor explicit nulls, wired exceptions and off-only models" {
    const t = std.testing;
    var s = @import("state.zig").State.init(t.allocator);
    defer s.deinit();
    const a = s.a();
    var row = try makeRow(&s, a, "responses", "gateway/id");
    row.meta = try std.json.parseFromSliceLeaky(V, a,
        \\{"reasoning":false,"thinkingLevelMap":{"minimal":null,"medium":null,"xhigh":"heavy"}}
    , .{});
    const choices = try levels(&s, a, row);
    try t.expectEqualStrings("default none low high xhigh", try std.mem.join(a, " ", choices));
    try t.expectEqualStrings("none", choices[effortIndex(choices, "off")]);
    try t.expectEqualStrings("high", choices[effortIndex(choices, "medium")]);
    try t.expectEqualStrings("xhigh", choices[effortIndex(choices, "max")]);
    for ([_]S{ "{\"reasoning_levels\":[]}", "{\"reasoning_levels\":[\"off\"]}", "{\"reasoning\":false}", "{\"thinkingLevelMap\":{\"high\":null}}" }) |doc| {
        row.meta = try std.json.parseFromSliceLeaky(V, a, doc, .{});
        try t.expectEqualStrings("default", try std.mem.join(a, " ", try levels(&s, a, row)));
    }
}

test "the active provider owns its effort suggestions even when a different source reports the same ID" {
    const t = std.testing;
    var s = @import("state.zig").State.init(t.allocator);
    defer s.deinit();
    _ = try s.applyLine(
        \\{"type":"config.snapshot","payload":{"model":"same","provider":"responses","provider_id":"first"}}
    );
    try s.panels.catalog.reload(&s, "second");
    try s.panels.set(.models, try std.json.parseFromSliceLeaky(V, s.a(),
        \\{"models":["same","same"],"reasoning_levels":{"same":[]}}
    , .{}));
    const list = try rows(&s, s.a());
    try t.expectEqual(2, list.len);
    try t.expectEqualStrings("second/same", list[0].key);
    try t.expect(!list[0].current and list[1].current);
    try t.expectEqual(1, (try levels(&s, s.a(), list[0])).len);
    const cmds = @import("state_commands.zig");
    try t.expect(try declaredLevels(&s, s.a(), list[1]) == null);
    try t.expectEqual(1, (try cmds.argSuggestions(s.a(), &s, "/effort ")).len);
    try s.panels.catalog.reload(&s, "first");
    try t.expectEqual(1, (try declaredLevels(&s, s.a(), list[1])).?.len);
    try t.expectEqual(1, (try cmds.argSuggestions(s.a(), &s, "/thinking ")).len);
}
