//! Offline resource controls and the searchable installed-plugin / MCP / marketplace panel.
const std = @import("std");
const resources = @import("../../../core/resource_settings.zig");
const themes = @import("../themes.zig");
const j = @import("state_json.zig");
const S = []const u8;
const eq = @import("../../../core/values.zig").eq;
const text = j.text;
const Value = j.Value;

fn save(s: anytype, a: std.mem.Allocator, panel: @TypeOf(s.panel), data: anytype) !void {
    const raw = try std.json.Stringify.valueAlloc(a, data, .{});
    try s.panels.set(panel, try std.json.parseFromSliceLeaky(Value, a, raw, .{}));
}

pub fn open(s: anytype) !void {
    const paths = s.paths orelse return s.notice("Resource configuration requires a workspace.");
    const io = s.io orelse return s.notice("Resource configuration is unavailable.");
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = resources.list(a, io, paths.home, s.workspace) catch |err| {
        s.panel = .none;
        return s.noticeFmt("Cannot list resources ({s}).", .{@errorName(err)});
    };
    try save(s, a, .resources, .{ .rows = rows });
    s.panel = .resources;
}

pub fn toggle(s: anytype, row: Value) !void {
    const paths = s.paths orelse return;
    const io = s.io orelse return;
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    resources.set(arena.allocator(), io, paths.home, s.workspace, text(row, "id"), !j.flag(row, "enabled")) catch |err| {
        s.panel = .none;
        return s.noticeFmt("Cannot save resource settings ({s}).", .{@errorName(err)});
    };
    if (eq(text(row, "kind"), "themes")) {
        const active = s.custom_theme;
        var fresh = std.heap.ArenaAllocator.init(s.allocator);
        errdefer fresh.deinit();
        var current = paths.*;
        current.workspace = s.workspace;
        s.themes = try themes.list(fresh.allocator(), io, current);
        if (active) |def| themes.select(s, def.name) catch {
            s.custom_theme = null;
        };
        if (s.theme_arena) |*old| old.deinit();
        s.theme_arena = fresh;
    } else if (s.connection == .connected) try s.request("workspace.reload", .{});
    try open(s);
}

const picker = @import("plugin_search.zig");
pub const plugin_page_size = 8;

pub fn plugins(s: anytype, query: S) !void {
    if (s.plugin_ui.job == null) s.plugin_ui.reset();
    if (s.panel != .plugins) {
        s.plugin_ui.filter = .all;
        s.plugin_ui.markets = false;
        try s.request("mcp.list", .{});
    }
    try search(s, query, s.panel != .plugins);
}

pub fn refresh(s: anytype) !void {
    try s.request("mcp.list", .{});
    try search(s, text(s.panels.get(.plugins), "search"), true);
}

fn discover(s: anytype, a: std.mem.Allocator) !Value {
    const load = s.mcp_discover orelse return .null;
    const paths = s.paths orelse return .null;
    const bytes = try load(a, s.io orelse return .null, paths.home);
    return j.get(try std.json.parseFromSliceLeaky(Value, a, bytes, .{}), "plugins");
}

fn search(s: anytype, query: S, reload: bool) !void {
    try s.request("plugins.list", .{ .search = query });
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const services = if (reload) discover(s, a) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => Value{ .bool = false },
    } else j.get(s.panels.get(.plugins), "services");
    try save(s, a, .plugins, .{ .search = query, .pending = true, .rows = &[_]Value{}, .services = services });
    s.panel = .plugins;
}

pub fn update(s: anytype, p: Value) !void {
    const current = s.panels.get(.plugins);
    const query = text(current, "search");
    // plugins.set_enabled also replies with an unfiltered list. A search
    // follows it, so only accept the snapshot matching the current input.
    if (j.get(p, "search") != .string or !eq(query, text(p, "search"))) return;
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const filter = s.plugin_ui.filter;
    const services = j.get(current, "services");
    var matches: std.ArrayList(picker.Match) = .empty;
    const installed = j.items(j.get(p, "plugins"));
    if (filter == .all or filter == .installed) {
        for (installed) |row| try matches.append(a, picker.rank(row, query, .null, true).?);
    }
    if (filter == .all or filter == .mcp) {
        const live = s.panels.rows(.mcp);
        for (live) |row| {
            const card = for (j.items(services)) |card| {
                if (eq(text(row, "name"), text(card, "serviceId"))) break card;
            } else Value.null;
            if (picker.rank(row, query, card, false)) |match| try matches.append(a, match);
        }
        cards: for (j.items(services)) |card| {
            for (live) |row| if (eq(text(row, "name"), text(card, "serviceId"))) continue :cards;
            if (picker.rank(card, query, card, false)) |match| try matches.append(a, match);
        }
    }
    const hits = if (j.get(p, "catalog") == .array) j.get(p, "catalog") else j.get(current, "catalog");
    outer: for (j.items(hits)) |hit| {
        if (filter != .all and filter != .marketplace) break;
        for (installed) |item| {
            if (eq(text(item, "name"), text(hit, "name")) and eq(text(item, "marketplace"), text(hit, "marketplace"))) continue :outer;
        }
        try matches.append(a, picker.rank(hit, query, .null, true).?);
    }
    if (query.len > 0) std.mem.sort(picker.Match, matches.items, {}, picker.Match.less);
    const rows = try a.alloc(Value, matches.items.len);
    for (matches.items, rows) |match, *row| row.* = match.row;
    try save(s, a, .plugins, .{ .search = query, .rows = rows, .plugins = installed, .catalog = hits, .marketplaces = j.get(p, "marketplaces"), .services = services, .diagnostics = j.get(p, "diagnostics") });
}

pub fn connectionsChanged(s: anytype) !void {
    const current = s.panels.get(.plugins);
    if (!j.flag(current, "pending")) try update(s, current);
}

pub fn server(row: Value) bool {
    return j.get(row, "transport") != .null or j.get(row, "status") != .null;
}

pub fn suggestion(row: Value) bool {
    return text(row, "serviceId").len > 0 and !server(row);
}

pub fn catalogEntry(panel: Value, row: Value) Value {
    if (j.get(row, "scope") == .null) return row;
    for (j.items(j.get(panel, "catalog"))) |hit| {
        if (eq(text(row, "name"), text(hit, "name")) and eq(text(row, "marketplace"), text(hit, "marketplace"))) return hit;
    }
    return .null;
}

pub fn remoteSource(row: Value, hit: Value) Value {
    return j.get(if (text(row, "marketplace").len > 0) hit else row, "source_review");
}

pub fn marketRows(s: anytype) []const Value {
    return j.items(j.get(s.panels.get(.plugins), "marketplaces"));
}

pub fn marketModal(s: anytype, a: std.mem.Allocator, index: *usize) !@import("../view.zig").Modal {
    const markets = marketRows(s);
    index.* = @min(index.*, markets.len -| 1);
    const rows = try a.alloc(S, markets.len);
    for (markets, rows) |market, *row| {
        const review = j.get(market, "market_review");
        row.* = try a.print("{s}  [{s}]", .{ text(market, "name"), text(review, "kind") });
    }
    const info = if (markets.len > 0) text(j.get(markets[index.*], "market_review"), "label") else if (j.flag(s.panels.get(.plugins), "pending")) "Loading…" else "No registered marketplaces. Press Ctrl+A to add one.";
    const message = s.plugin_ui.message;
    return .{
        .title = try a.print("Plugin marketplaces ({d}) · user", .{markets.len}),
        .rows = rows,
        .rows_first = true,
        .max_rows = plugin_page_size,
        .selected = index.*,
        .details = if (message.len > 0) try a.print("{s}\n{s}", .{ message, info }) else info,
        .hint = "Ctrl+A add · Enter browse · Ctrl+U update · Del remove · Ctrl+R refresh · Esc back",
    };
}

pub fn localSource(row: Value, hit: Value) S {
    const path = if (text(row, "marketplace").len != 0) text(hit, "source_path") else text(row, "source");
    return if (std.fs.path.isAbsolute(path)) path else "";
}

pub fn pluginRow(a: std.mem.Allocator, r: Value) !S {
    if (suggestion(r)) return a.print("{s}  [MCP · setup]  {s}", .{ text(r, "label"), text(r, "serviceId") });
    if (server(r)) return a.print("{s}  [MCP · {s}]  {s}", .{ text(r, "name"), text(r, "source"), text(r, "status") });
    if (j.get(r, "scope") == .null) return a.print("{s}@{s}  [catalog]  {s}", .{ text(r, "name"), text(r, "marketplace"), text(r, "description") });
    return a.print("{s}  [{s} · {s}]  v{s} · {s}", .{ text(r, "name"), text(r, "scope"), if (j.flag(r, "enabled")) "on" else "off", text(r, "version"), text(r, "description") });
}

pub fn origin(kind: S) S {
    if (eq(kind, "local")) return "Source · local marketplace directory\n";
    if (eq(kind, "git") or eq(kind, "git_subdir")) return "Source · marketplace Git checkout (may use the network)\n";
    return "Source · registered marketplace (may use the network)\n";
}

pub fn details(a: std.mem.Allocator, s: anytype, r: Value) !S {
    const panel = s.panels.get(.plugins);
    const message = s.plugin_ui.message;
    if (message.len > 0 and j.flag(panel, "pending")) return message;
    const info = try rowDetails(a, panel, r);
    const diags = j.items(j.get(panel, "diagnostics"));
    const diagnostic = if (diags.len > 0 and diags[0] == .string) diags[0].string else if (j.get(panel, "services") == .bool) "MCP catalog unavailable. Check mcp-services.json." else "";
    const result = if (diagnostic.len == 0) info else try a.print("{s}\n{s}", .{ diagnostic, info });
    return if (message.len == 0) result else a.print("{s}\n{s}", .{ message, result });
}

fn rowDetails(a: std.mem.Allocator, panel: Value, r: Value) !S {
    if (j.flag(panel, "pending")) return "Searching…";
    if (r == .null) return "No matching plugins or MCP servers.";
    if (suggestion(r)) return a.print("{s} · {s}\n{s}\nRequires a trusted endpoint. No server is registered.", .{ text(r, "publisher"), text(r, "category"), text(r, "description") });
    if (server(r)) {
        const state = if (text(r, "error").len > 0) text(r, "error") else if (j.flag(r, "trust_pending")) "Waiting for project trust." else text(r, "status");
        return a.print("External MCP connection · {s} · {d} tools\n{s}\nUse /mcp for tools, trust and reconnect.", .{ text(r, "transport"), j.int(r, "tools_count"), state });
    }
    const hit = catalogEntry(panel, r);
    const local = localSource(r, hit);
    const remote = remoteSource(r, hit);
    const path = if (local.len > 0) local else text(remote, "label");
    if (j.get(r, "scope") == .null) return a.print("{s}{s}{s}{s} · v{s}", .{ origin(text(r, "source_kind")), path, if (path.len > 0) "\n" else "", text(r, "description"), text(r, "version") });
    const c = j.get(r, "components");
    const market = text(r, "marketplace");
    const catalog = if (hit != .null) try a.print(" · catalog v{s}", .{text(hit, "version")}) else "";
    const source = if (remote != .null) try a.print("{s} · {s}", .{ text(remote, "kind"), path }) else if (path.len > 0) path else "Source unavailable · review with the CLI";
    return a.print("v{s} · {s}{s}\n{s}\n{d} skills · {d} prompts · {d} commands · {d} MCP servers · {d} hooks", .{ text(r, "version"), if (market.len > 0) market else "direct install", catalog, source, j.int(c, "skills"), j.int(c, "prompts"), j.int(c, "commands"), j.int(c, "mcp_servers"), j.int(c, "hooks") });
}

pub fn hint(row: Value) S {
    if (row == .null) return "Type to search · Tab filter · Ctrl+R refresh · Esc close";
    if (suggestion(row)) return "Tab filter · Enter setup guidance · Ctrl+R refresh · Esc close";
    if (server(row)) return "Tab filter · Enter toggle MCP · Ctrl+O manage · Ctrl+R refresh · Esc close";
    if (j.get(row, "scope") == .null) return "Tab filter · ↑/↓ browse · Enter install · Ctrl+R refresh · Esc close";
    return "Tab filter · Enter toggle · Ctrl+U update · Del remove · Ctrl+R refresh · Esc close";
}

test "offline resources.open guards null io and opens while disconnected" {
    const t = std.testing;
    const state = @import("state.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(home);
    var paths: @import("../../shared/paths.zig").Paths = .{ .home = home, .workspace = home, .socket = "", .binary = "", .python = "" };
    var s = state.State.init(t.allocator);
    defer s.deinit();
    s.workspace = try s.str(home);
    s.paths = &paths;
    try open(&s);
    try t.expectEqual(state.Panel.none, s.panel);
    s.io = t.io;
    try open(&s);
    try t.expectEqual(state.Panel.resources, s.panel);
}
