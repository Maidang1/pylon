//! Terminal resources outlive session attachments. A failed refresh leaves
//! the corresponding live configuration intact.
const std = @import("std");
const themes = @import("themes.zig");
const bindings = @import("keybindings.zig");
const Paths = @import("../shared/paths.zig").Paths;
const State = @import("state/state.zig").State;
const Terminal = @import("terminal.zig").Terminal;
const Arena = std.heap.ArenaAllocator;

pub const Settings = struct {
    theme_arena: Arena,
    key_arena: Arena,

    pub fn init(a: std.mem.Allocator) Settings {
        return .{ .theme_arena = .init(a), .key_arena = .init(a) };
    }
    pub fn deinit(self: *Settings) void {
        self.theme_arena.deinit();
        self.key_arena.deinit();
    }

    pub fn startup(self: *Settings, s: *State, io: std.Io, paths: Paths) !void {
        try themes.setup(s, self.theme_arena.allocator(), io, paths);
        s.panels.catalog.loadLocal(s.allocator, io, paths.home) catch |err| try s.noticeFmt("Cannot load models.json ({s}).", .{@errorName(err)});
        self.loadKeys(s, io, paths) catch |err| {
            s.keybindings.diagnostic = try self.key_arena.allocator().print("Could not load keybindings.json ({s}). Using defaults.", .{@errorName(err)});
        };
    }

    fn loadKeys(self: *Settings, s: *State, io: std.Io, paths: Paths) !void {
        var arena = Arena.init(s.allocator);
        errdefer arena.deinit();
        s.keybindings = try bindings.load(arena.allocator(), io, paths.home, paths.workspace);
        self.key_arena.deinit();
        self.key_arena = arena;
    }

    fn loadThemes(self: *Settings, s: *State, io: std.Io, paths: Paths, term: *Terminal) !void {
        var arena = Arena.init(s.allocator);
        errdefer arena.deinit();
        var next = struct {
            theme: @import("theme.zig").Theme = .dark,
            custom_theme: ?*const themes.Definition = null,
            themes: []const themes.Definition = &.{},
        }{};
        try themes.setup(&next, arena.allocator(), io, paths);
        if (s.theme_chosen) try themes.select(&next, if (s.custom_theme) |def| def.name else @tagName(s.theme));
        term.invalidateTheme();
        s.theme = next.theme;
        s.themes = next.themes;
        s.custom_theme = next.custom_theme;
        self.theme_arena.deinit();
        self.theme_arena = arena;
    }

    pub fn reload(self: *Settings, s: *State, io: std.Io, paths: Paths, term: *Terminal) !void {
        s.reload_terminal = false;
        s.panels.catalog.loadLocal(s.allocator, io, paths.home) catch |err| try s.noticeFmt("Cannot reload models.json ({s}).", .{@errorName(err)});
        var keys_ok = true;
        self.loadKeys(s, io, paths) catch |err| {
            keys_ok = false;
            try s.noticeFmt("Kept previous keybindings. Cannot load keybindings.json ({s}).", .{@errorName(err)});
        };
        var themes_ok = true;
        self.loadThemes(s, io, paths, term) catch |err| {
            themes_ok = false;
            try s.noticeFmt("Kept previous theme. Cannot reload themes ({s}).", .{@errorName(err)});
        };
        try s.noticeFmt("Reloaded {s}{s}skills and MCP state.", .{
            if (keys_ok) @as([]const u8, "keybindings, ") else "",
            if (themes_ok) @as([]const u8, "themes, ") else "",
        });
        if (keys_ok and s.keybindings.diagnostic.len > 0) try s.notice(s.keybindings.diagnostic);
    }
};
