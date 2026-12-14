//! Online state comes exclusively from mcp.state. Offline descriptions can
//! suggest a registration, but never supply its endpoint or login target.
const std = @import("std");
const j = @import("state_json.zig");
const text = j.text;
const S = []const u8;
const A = std.mem.Allocator;
const State = @import("state.zig").State;
const Key = @import("../keybindings.zig").Key;
pub const Discover = *const fn (A, std.Io, S) anyerror![]u8;

const Row = struct {
    value: j.Value,
    index: ?usize = null,

    fn matches(row: Row, query: S) bool {
        var words = std.mem.tokenizeAny(u8, query, " \t");
        tokens: while (words.next()) |word| {
            for ([_]S{ "name", "serviceId", "label", "publisher", "category", "description" }) |key| {
                if (std.ascii.findIgnoreCase(text(row.value, key), word) != null) continue :tokens;
            }
            for (j.items(j.get(row.value, "aliases"))) |alias| {
                if (alias == .string and std.ascii.findIgnoreCase(alias.string, word) != null) continue :tokens;
            }
            return false;
        }
        return true;
    }
};

pub const Catalog = struct {
    active: bool = false,
    data: ?std.json.Parsed(j.Value) = null,
    query: std.ArrayList(u8) = .empty,
    index: usize = 0,
    setup: bool = false,

    pub fn reset(c: *Catalog, a: A) void {
        if (c.data) |data| data.deinit();
        c.query.deinit(a);
        c.* = .{};
    }

    pub fn open(c: *Catalog, s: *State) !void {
        c.reset(s.allocator);
        c.active = true;
        const load = s.mcp_discover orelse return;
        const paths = s.paths orelse return;
        const bytes = load(s.allocator, s.io orelse return, paths.home) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return,
        };
        defer s.allocator.free(bytes);
        c.data = try std.json.parseFromSlice(j.Value, s.allocator, bytes, .{ .allocate = .alloc_always });
    }

    fn filtered(c: *Catalog, s: *State, a: A) ![]const Row {
        var rows: std.ArrayList(Row) = .empty;
        const live = s.panels.rows(.mcp);
        for (live, 0..) |server, i| {
            const row = Row{ .value = server, .index = i };
            if (row.matches(c.query.items)) try rows.append(a, row);
        }
        if (c.data) |data| {
            cards: for (j.items(j.get(data.value, "plugins"))) |card| {
                for (live) |server| {
                    if (std.mem.eql(u8, text(server, "name"), text(card, "serviceId"))) continue :cards;
                }
                const row = Row{ .value = card };
                if (row.matches(c.query.items)) try rows.append(a, row);
            }
        }
        c.index = @min(c.index, rows.items.len -| 1);
        return rows.items;
    }

    pub fn paste(c: *Catalog, a: A, bytes: S) !void {
        if (!std.unicode.utf8ValidateSlice(bytes)) return;
        for (bytes) |byte| if (byte >= 32 and byte != 127) {
            try c.query.append(a, byte);
        };
        c.index = 0;
        c.setup = false;
    }

    pub fn key(c: *Catalog, s: *State, k: Key, selected: *usize, a: A) !void {
        if ((k.ctrl and k.is("c")) or k.is("escape")) return c.reset(s.allocator);
        if (!k.plain()) return;
        if (k.is("backspace")) {
            var n = c.query.items.len -| 1;
            while (n > 0 and c.query.items[n] & 0xc0 == 0x80) n -= 1;
            c.query.shrinkRetainingCapacity(n);
            c.index = 0;
            c.setup = false;
        } else if (k.is("up") or k.is("down") or k.is("pageup") or k.is("pagedown")) {
            const step: usize = if (k.is("pageup") or k.is("pagedown")) 8 else 1;
            c.index = if (k.is("up") or k.is("pageup")) c.index -| step else c.index +| step;
            c.setup = false;
        } else if (k.is("enter") or k.is("return") or k.is("kpenter")) {
            const rows = try c.filtered(s, a);
            if (rows.len == 0) return;
            if (rows[c.index].index) |index| {
                selected.* = index;
                c.reset(s.allocator);
            } else c.setup = true;
        } else if (k.text.len > 0) try c.paste(s.allocator, k.text);
    }

    pub fn modal(c: *Catalog, s: *State, a: A) !@import("../view.zig").Modal {
        const rows = try c.filtered(s, a);
        const labels = try a.alloc(S, rows.len);
        var details: S = "No matching services.";
        var hint: S = "Type to search · ↑/↓ select · Esc back";
        for (rows, 0..) |row, i| {
            const v = row.value;
            if (row.index != null) {
                labels[i] = try a.print("{s}  [{s} · {s}]  {d} tools", .{ text(v, "name"), text(v, "source"), text(v, "status"), j.int(v, "tools_count") });
                if (i == c.index) {
                    details = "Registered server. Review its status and available actions in /mcp.";
                    hint = "Type to search · ↑/↓ select · Enter manage · Esc back";
                }
            } else {
                const id = text(v, "serviceId");
                labels[i] = try a.print("{s}  [{s}]  · Requires setup", .{ text(v, "label"), id });
                if (i == c.index) {
                    details = if (c.setup)
                        try a.print("Register a trusted endpoint first, then use /reload.\npylon-agent mcp add {s} --url <URL>\nThe catalog supplies no credentials or endpoint.", .{id})
                    else
                        try a.print("{s}  {s}\n{s}", .{ text(v, "publisher"), text(v, "category"), text(v, "description") });
                    hint = "Type to search · ↑/↓ select · Enter setup guidance · Esc back";
                }
            }
        }
        if (c.data == null) details = try a.print("⚠ Catalog unavailable. Check mcp-services.json.\n{s}", .{details});
        return .{
            .title = try a.print("MCP discovery · {d} service{s}", .{ rows.len, if (rows.len == 1) "" else "s" }),
            .search = c.query.items,
            .search_placeholder = "Search MCP connections",
            .max_rows = 10,
            .rows = labels,
            .selected = c.index,
            .details = details,
            .hint = hint,
        };
    }
};

test "MCP catalog with no registrations offers guidance and cannot initiate login" {
    const t = std.testing;
    var s = State.init(t.allocator);
    defer s.deinit();
    const c = &s.mcp_ui.catalog;
    c.active = true;
    c.data = try std.json.parseFromSlice(j.Value, t.allocator,
        \\{"plugins":[{"label":"Offline example","serviceId":"local","aliases":["demo"],"url":"https://ignored.invalid/"}]}
    , .{});
    try c.paste(t.allocator, "demo");
    var selected: usize = 99;
    try c.key(&s, .{ .name = "enter" }, &selected, s.a());
    const view = try c.modal(&s, s.a());
    try t.expectEqual(1, view.rows.len);
    try t.expect(std.mem.indexOf(u8, view.details, "mcp add local") != null);
    try t.expect(std.mem.indexOf(u8, view.details, "ignored.invalid") == null);
    try t.expectEqual(99, selected);
    try t.expect(s.mcp_ui.job == null);
    try t.expectEqual(0, s.outbound.items.len);
}
