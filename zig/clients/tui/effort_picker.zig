//! The argument menu and the docked selector share the active model's choices.
const std = @import("std");
const models = @import("state/model_catalog.zig");
const commands = @import("state/state_commands.zig");
const caps = @import("../shared/model_capabilities.zig");
const editor = @import("prompt_editor.zig");
const A = std.mem.Allocator;
const S = []const u8;

pub fn command(s: anytype, args: S) !void {
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const declared = try models.declaredLevels(s, a, try models.currentRow(s, a));
    const levels: []const S = declared orelse &.{"default"};
    const name = try std.ascii.allocLowerString(a, args);
    const level = @import("../../core/protocol/launch.zig").thinkingLevel(name);
    if (!std.mem.eql(u8, name, "default")) {
        if (declared == null) return s.notice("Thinking levels unknown for this model. Load /models or use /effort default.");
        if (levels.len == 1) return s.notice("Current model does not support thinking. Use /effort default to reset.");
        if (args.len == 0) {
            s.panel = .effort;
            return;
        }
        if (level == null or !caps.contains(levels, level.?))
            return s.noticeFmt("Thinking level '{s}' unavailable. Available: {s}", .{ name, try std.mem.join(a, ", ", levels) });
    }
    if (s.panels.setting_pending != null) return s.notice("Waiting for the previous model setting to be confirmed.");
    try s.saveModel(.{ .reasoning_effort = level.? });
    if (s.connection == .connected) s.panels.setting_pending = .effort;
}

pub const Picker = struct {
    filter: ?editor.Editor = null,
    index: usize = 0,

    pub fn deinit(p: *Picker) void {
        if (p.filter) |*f| f.deinit();
        p.* = .{};
    }

    fn choices(p: *Picker, s: anytype, a: A) ![]const @import("prompt.zig").Option {
        const opts = try commands.argSuggestions(a, s, "/effort ");
        const query = if (p.filter) |f| f.contents.items else "";
        if (query.len == 0) return opts;
        var matches: std.ArrayList(@import("prompt.zig").Option) = .empty;
        for (opts) |opt| {
            if (std.ascii.findIgnoreCase(opt.cmd, query) != null or std.ascii.findIgnoreCase(opt.desc, query) != null)
                try matches.append(a, opt);
        }
        return matches.items;
    }

    pub fn render(p: *Picker, s: anytype, a: A, ctx: *@import("opentui").Context) !@import("view.zig").Modal {
        if (p.filter == null) p.filter = try editor.Editor.init(s.allocator, ctx);
        const opts = try p.choices(s, a);
        const rows = try a.alloc(S, opts.len);
        for (opts, 0..) |opt, i| rows[i] = try a.print("{s}  {s}   {s}", .{ if (opt.active) "✓" else " ", opt.cmd, opt.desc });
        p.index = @min(p.index, opts.len -| 1);
        return .{
            .placement = .docked,
            .title = "Select thinking level",
            .search = p.filter.?.contents.items,
            .search_cursor = p.filter.?.byteCursor(),
            .search_placeholder = "Filter levels…",
            .rows = rows,
            .details = if (rows.len == 0) "No matching levels" else "",
            .selected = p.index,
            .hint = "↑/↓ select · Enter / Space apply · Esc close",
        };
    }

    pub fn paste(p: *Picker, a: A, bytes: S) !void {
        const f = if (p.filter) |*f| f else return;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const clean = try @import("prompt_paste.zig").clean(arena.allocator(), bytes);
        var lines = std.mem.tokenizeAny(u8, clean, "\t\r\n");
        while (lines.next()) |line| try f.insert(line);
        p.index = 0;
    }

    pub fn scroll(p: *Picker, s: anytype, a: A, up: bool) !void {
        const n = (try p.choices(s, a)).len;
        p.index = if (up) p.index -| 3 else @min(p.index + 3, n -| 1);
    }

    pub fn key(p: *Picker, s: anytype, k: editor.Key, a: A) !void {
        const kb = &s.keybindings;
        if (kb.matches(.selectCancel, k) or kb.matches(.sideClear, k) or (k.ctrl and k.is("c"))) {
            s.panel = .none;
            return;
        }
        const opts = try p.choices(s, a);
        const n = opts.len;
        if (kb.matches(.selectConfirm, k) or (k.plain() and (k.is("space") or std.mem.eql(u8, k.text, " ")))) {
            if (p.index < n) try command(s, opts[p.index].cmd);
            return;
        }
        if (kb.matches(.selectUp, k) or kb.matches(.selectDown, k)) {
            if (n != 0) p.index = (p.index + if (kb.matches(.selectUp, k)) n - 1 else @as(usize, 1)) % n;
        } else if (kb.matches(.selectPageUp, k) or kb.matches(.selectTop, k)) {
            p.index = 0;
        } else if (kb.matches(.selectPageDown, k) or kb.matches(.selectBottom, k)) {
            p.index = n -| 1;
        } else if (p.filter) |*f| {
            if (try f.key(k, kb.find(.prompt, k)) == .edited) p.index = 0;
        }
    }
};
