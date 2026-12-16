//! The picker owns search and tentative effort changes. Only Enter writes a model.
const std = @import("std");
const models = @import("state/model_catalog.zig");
const j = @import("state/state_json.zig");
const S = []const u8;
const A = std.mem.Allocator;
const Row = models.Row;
const Key = @import("keybindings.zig").Key;
const Modal = @import("view.zig").Modal;
const eq = std.mem.eql;
const trim = @import("../../core/text.zig").trim;
const page_size = 10;

fn normalized(a: A, value: S) !S {
    var out: std.ArrayList(u8) = .empty;
    for (value) |c| {
        if (std.mem.indexOfScalar(u8, " \t-_.:/", c) == null) try out.append(a, std.ascii.toLower(c));
    }
    return out.items;
}

fn fuzzy(field: S, token: S) ?usize {
    if (std.mem.indexOf(u8, field, token)) |pos| return @intFromBool(pos != 0);
    var i: usize = 0;
    for (token) |b| {
        i = (std.mem.indexOfScalarPos(u8, field, i, b) orelse return null) + 1;
    }
    return 2 + i - token.len;
}

fn score(a: A, item: Row, query: S) !?usize {
    const short = std.fs.path.basename(item.id);
    const q = try normalized(a, query);
    const fields = [_]S{ try normalized(a, short), try normalized(a, item.id), try normalized(a, item.key), try normalized(a, j.text(item.meta, "name")), try normalized(a, item.provider) };
    if (q.len == 0) return null;
    if (eq(u8, fields[0], q)) return 0;
    if (eq(u8, fields[1], q) or eq(u8, fields[2], q)) return 1;
    var weight: usize = 2;
    var tokens = std.mem.tokenizeAny(u8, query, " \t");
    while (tokens.next()) |raw| {
        const term = try normalized(a, raw);
        if (term.len == 0) continue;
        var best: ?usize = null;
        for (fields) |field| {
            if (fuzzy(field, term)) |n| best = @min(best orelse n, n);
        }
        weight += best orelse return null;
    }
    return weight;
}

fn number(rest: *S) ?S {
    while (rest.len > 0 and !std.ascii.isDigit(rest.*[0])) rest.* = rest.*[1..];
    if (rest.len == 0) return null;
    const run = rest.*;
    while (rest.len > 0 and std.ascii.isDigit(rest.*[0])) rest.* = rest.*[1..];
    return std.mem.trimStart(u8, run[0 .. run.len - rest.len], "0");
}

fn less(searching: bool, left: Row, right: Row) bool {
    if (left.ready != right.ready) return left.ready;
    if (left.rank != right.rank) return left.rank < right.rank;
    if (searching) {
        var l = left.id;
        var r = right.id;
        while (true) {
            const x = number(&l);
            const y = number(&r);
            if (x == null or y == null) {
                if (x != null or y != null) return x != null;
                break;
            }
            if (x.?.len != y.?.len) return x.?.len > y.?.len;
            const cmp = std.mem.order(u8, x.?, y.?);
            if (cmp != .eq) return cmp == .gt;
        }
    }
    if (left.current != right.current) return left.current;
    if (left.recent != right.recent) return left.recent < right.recent;
    return j.flag(left.meta, "featured") and !j.flag(right.meta, "featured");
}

fn rotate(index: usize, count: usize, back: bool) usize {
    return if (back) (index + count - 1) % count else (index + 1) % count;
}

const Matches = struct { rows: []Row, count: usize, total: usize };

pub const Picker = struct {
    query: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    index: usize = 0,
    in_list: bool = false,
    source_index: usize = 0,
    edits: std.StringHashMapUnmanaged(S) = .empty,
    refreshing: ?S = null,
    /// The user moved the selection while a refresh was in flight; a late
    /// reply must not jump back to the old highlight.
    refresh_moved: bool = false,
    from_command: bool = false,
    applied_command: bool = false,

    pub fn deinit(p: *Picker, a: A) void {
        var it = p.edits.iterator();
        while (it.next()) |kv| {
            a.free(kv.key_ptr.*);
            a.free(kv.value_ptr.*);
        }
        p.edits.deinit(a);
        if (p.refreshing) |key_id| a.free(key_id);
        p.query.deinit(a);
        p.* = .{};
    }

    fn source(p: *const Picker, s: anytype) ?S {
        const entries = s.panels.catalog.sources.items;
        if (p.source_index == 0 or p.source_index > entries.len) return null;
        return entries[p.source_index - 1].id;
    }

    fn choices(p: *Picker, s: anytype, a: A) !Matches {
        const query = trim(p.query.items);
        const provider = p.source(s);
        const target = provider orelse models.active(s);
        var out: std.ArrayList(Row) = .empty;
        var total: usize = 0;
        var exact = false;
        for (try models.rows(s, a)) |item| {
            if (provider) |id| if (!eq(u8, id, item.provider)) continue;
            total += 1;
            var candidate = item;
            if (query.len != 0) candidate.rank = try score(a, item, query) orelse continue;
            candidate.recent = s.panels.catalog.recentRank(item.key);
            if (eq(u8, query, item.id) or eq(u8, query, item.key)) exact = true;
            try out.append(a, candidate);
        }
        // Keep the endpoint's ordering for ties on an unfiltered list.
        std.mem.sort(Row, out.items, query.len > 0, less);
        const count = out.items.len;
        if (!exact and query.len > 0 and std.mem.indexOfAny(u8, query, " \t") == null) {
            var custom = try models.makeRow(s, a, target, query);
            custom.custom = true;
            try out.append(a, custom);
        }
        // An input event can arrive after a catalog reply but before render.
        // Resolve the highlighted model by identity on both paths.
        if (!s.panels.model_loading) {
            if (p.refreshing) |key_id| {
                if (!p.refresh_moved) {
                    for (out.items, 0..) |item, i| {
                        if (eq(u8, item.key, key_id)) {
                            p.index = i;
                            break;
                        }
                    }
                }
                s.allocator.free(key_id);
                p.refreshing = null;
                p.refresh_moved = false;
            }
        }
        return .{ .rows = out.items, .count = count, .total = total };
    }

    pub fn select(p: *Picker, index: usize) void {
        p.index = index;
        p.in_list = true;
        if (p.refreshing != null) p.refresh_moved = true;
    }

    fn clearRefresh(p: *Picker, a: A) void {
        if (p.refreshing) |key_id| a.free(key_id);
        p.refreshing = null;
        p.refresh_moved = false;
    }

    pub fn scroll(p: *Picker, s: anytype, a: A, up: bool, by: usize) !void {
        const n = (try p.choices(s, a)).rows.len;
        p.select(if (up) p.index -| by else @min(p.index + by, n -| 1));
    }

    fn resetSelection(p: *Picker) void {
        p.index = 0;
        p.in_list = false;
    }

    pub fn paste(p: *Picker, a: A, bytes: S) !void {
        p.clearRefresh(a);
        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(a);
        for (bytes) |b| {
            if (b == '\t') try clean.appendSlice(a, "    ") else if (b >= ' ' and b != 127) try clean.append(a, b);
        }
        try p.query.insertSlice(a, p.cursor, clean.items);
        p.cursor += clean.items.len;
        p.resetSelection();
    }

    fn adjacent(p: *Picker, back: bool) usize {
        const value = p.query.items;
        var i = p.cursor;
        if (back) {
            i -|= 1;
            while (i > 0 and value[i] & 0xc0 == 0x80) i -= 1;
        } else {
            i = @min(i + 1, value.len);
            while (i < value.len and value[i] & 0xc0 == 0x80) i += 1;
        }
        return i;
    }

    fn effort(p: *const Picker, s: anytype, item: Row, levels: []const S) usize {
        return models.effortIndex(levels, p.edits.get(item.key) orelse j.text(s.panels.config(), "reasoning_effort"));
    }

    fn changeEffort(p: *Picker, s: anytype, a: A, item: Row, back: bool) !void {
        const levels = try models.levels(s, a, item);
        if (levels.len <= 1) return;
        const next = levels[rotate(p.effort(s, item, levels), levels.len, back)];
        const saved = try s.allocator.dupe(u8, next);
        if (p.edits.getPtr(item.key)) |old| {
            s.allocator.free(old.*);
            old.* = saved;
        } else try p.edits.put(s.allocator, try s.allocator.dupe(u8, item.key), saved);
    }

    pub fn key(p: *Picker, s: anytype, k: Key, a: A) !void {
        const kb = &s.keybindings;
        if (k.plain() and k.text.len > 0 and k.text[0] >= ' ' and !k.is("backspace") and !k.is("delete"))
            return p.paste(s.allocator, k.text);
        if (kb.matches(.selectCancel, k) or (k.ctrl and k.is("c"))) {
            s.panel = .none;
            return;
        }
        if (k.ctrl and k.is("r")) {
            const result = try p.choices(s, a);
            p.clearRefresh(s.allocator);
            if (p.index < result.rows.len) p.refreshing = try s.allocator.dupe(u8, result.rows[p.index].key);
            return @import("state/state_panels.zig").lookupModels(s, p.source(s), true);
        }
        if (k.is("tab") and k.plain()) {
            p.clearRefresh(s.allocator);
            p.source_index = rotate(p.source_index, s.panels.catalog.sources.items.len + 1, k.shift);
            p.resetSelection();
            return;
        }
        const back = kb.matches(.deleteCharBackward, k);
        if (back or kb.matches(.deleteCharForward, k)) {
            if (p.query.items.len > 0) p.clearRefresh(s.allocator);
            const other = p.adjacent(back);
            const start = @min(other, p.cursor);
            try p.query.replaceRange(s.allocator, start, @max(other, p.cursor) - start, "");
            p.cursor = start;
            p.resetSelection();
            return;
        }
        const left = kb.matches(.cursorLeft, k);
        const horizontal = left or kb.matches(.cursorRight, k);
        if (horizontal and p.query.items.len > 0 and !p.in_list) {
            p.cursor = p.adjacent(left);
            return;
        }
        if (kb.matches(.selectPageUp, k) or kb.matches(.selectPageDown, k))
            return p.scroll(s, a, kb.matches(.selectPageUp, k), page_size);
        const rows = (try p.choices(s, a)).rows;
        if (rows.len == 0) return;
        const index = @min(p.index, rows.len - 1);
        if (kb.matches(.selectUp, k) or kb.matches(.selectDown, k)) return p.select(rotate(index, rows.len, kb.matches(.selectUp, k)));
        if (kb.matches(.selectTop, k)) return p.select(0);
        if (kb.matches(.selectBottom, k)) return p.select(rows.len - 1);
        const item = rows[index];
        if (horizontal) return p.changeEffort(s, a, item, left);
        if (kb.matches(.selectConfirm, k)) {
            if (!item.ready) {
                s.panel = .none;
                return s.noticeFmt("{s} requires sign in. Use /login {s} first.", .{ item.provider, item.provider });
            }
            try models.save(s, a, item, p.edits.get(item.key), false);
            p.applied_command = p.from_command and s.panel == .none;
        }
    }

    pub fn render(p: *Picker, s: anytype, a: A, width: usize) !Modal {
        const result = try p.choices(s, a);
        const labels = try a.alloc(S, result.rows.len);
        p.index = @min(p.index, labels.len -| 1);
        for (labels, result.rows) |*label, item| {
            const name = j.text(item.meta, "name");
            const extra = if (name.len != 0 and !eq(u8, name, item.id)) try a.print(" · {s}", .{name}) else "";
            const status = if (item.current) " · current" else if (!item.ready) " · require sign in" else if (item.recent != std.math.maxInt(usize)) " · recent" else "";
            label.* = if (item.custom) try a.print("Use model ID: {s}", .{item.id}) else try a.print("{s}{s} · {s}{s}", .{ item.id, extra, item.provider, status });
        }
        var details = std.Io.Writer.Allocating.init(a);
        try details.writer.print("Source: {s}", .{p.source(s) orelse "all"});
        if (labels.len != 0) {
            const item = result.rows[p.index];
            const levels = try models.levels(s, a, item);
            try details.writer.print(" · {s} · Effort: {s}", .{ item.provider, if (levels.len == 1) "unavailable" else levels[p.effort(s, item, levels)] });
            if (!item.ready) try details.writer.print(" · /login {s}", .{item.provider});
            if (!try s.panels.catalog.permits(a, item.provider, item.id)) try details.writer.writeAll(" · blocked by allowedModels");
            if (width > 90 and levels.len > 1) try details.writer.print("  [{s}]", .{try std.mem.join(a, " / ", levels)});
            if (width >= 72) {
                if (models.ratesFor(s, a, item)) |rates| {
                    const cached = if (rates.cache_read) |price| try a.print("{d}", .{price}) else "unknown";
                    try details.writer.print("\nUSD / 1M tokens · input {d} · cached {s} · output {d}", .{ rates.input, cached, rates.output });
                } else try details.writer.writeAll("\nPrice unknown");
                const context = j.int(item.meta, "contextWindow");
                if (context > 0) try details.writer.print(" · context {d}", .{context});
            }
        }
        const query = trim(p.query.items);
        const status = s.panels.modelStatus();
        if (status.len != 0) {
            try details.writer.print("\n{s}", .{status});
        } else if (query.len > 0 and result.count == 0) try details.writer.writeAll("\nNo matching models");
        return .{
            .placement = .docked,
            .title = "Select model",
            .right_hint = if (query.len > 0) try a.print("{d}/{d} models", .{ result.count, result.total }) else try a.print("{d} models", .{result.total}),
            .search = p.query.items,
            .search_cursor = p.cursor,
            .details = details.written(),
            .rows = labels,
            .max_rows = page_size,
            .selected = p.index,
            .hint = if (width >= 80) "↑/↓ browse · ←/→ effort · Tab source · Ctrl+R fetch · Enter save · Esc close" else if (width >= 40) "↑↓ browse · ←→ effort · Enter · Esc" else "↑↓ Enter Esc",
        };
    }
};

test "a fast Enter preserves the selected model before or after the refresh reply without a render" {
    const t = std.testing;
    for ([_]bool{ false, true }) |reply_first| {
        var s = @import("state/state.zig").State.init(t.allocator);
        defer s.deinit();
        s.connection = .connected;
        const a = s.a();
        var p: Picker = .{};
        defer p.deinit(t.allocator);
        _ = try s.applyLine(
            \\{"type":"config.snapshot","payload":{"provider":"responses","model":"main","has_api_key":true}}
        );
        try s.submit("/models");
        _ = try s.applyLine(
            \\{"type":"config.models.result","payload":{"request_id":"1","models":["main","m-2","m-10"]}}
        );
        p.select(1);
        try p.key(&s, .{ .name = "r", .ctrl = true }, a);
        try t.expect(s.panels.model_loading);
        if (reply_first) _ = try s.applyLine(
            \\{"type":"config.models.result","payload":{"request_id":"2","models":["m-10","main","m-2"]}}
        );
        s.outbound.clearRetainingCapacity();
        try p.key(&s, .{ .name = "enter" }, a);
        try t.expect(std.mem.find(u8, s.outbound.items, "\"model\":\"m-2\"") != null);
    }
}

test "picker ranks provider-aware recent hits, version runs and multi-word display names" {
    const t = std.testing;
    var s = @import("state/state.zig").State.init(t.allocator);
    defer s.deinit();
    const a = s.a();
    var p: Picker = .{};
    defer p.deinit(t.allocator);
    try s.panels.set(.models, try std.json.parseFromSliceLeaky(j.Value, a,
        \\{"models":["gw/demo-2","gw/demo-10","gw/demo-10-2026"]}
    , .{}));
    try s.panels.catalog.remember(t.allocator, "responses", "gw/demo-10");
    try s.panels.catalog.reload(&s, "responses");
    try t.expectEqualStrings("gw/demo-10", (try p.choices(&s, a)).rows[0].id);
    try p.paste(t.allocator, "resP demo");
    const list = (try p.choices(&s, a)).rows;
    try t.expectEqual(3, list.len);
    try t.expectEqualStrings("gw/demo-10-2026", list[0].id);
    try t.expectEqualStrings("gw/demo-2", list[2].id);
    var named = try models.makeRow(&s, a, "team", "gateway/code-123");
    named.meta = try std.json.parseFromSliceLeaky(j.Value, a, "{\"name\":\"Bright Oak\"}", .{});
    try t.expect(try score(a, named, "tea oak") != null);
    try t.expect(try score(a, named, "tea elm") == null);
}
