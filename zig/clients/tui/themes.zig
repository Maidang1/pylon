//! Resolve native palette keys and Prime-style colors/vars into a fixed
//! OpenTUI palette once at startup. A theme file contains only data.
const std = @import("std");
const ot = @import("opentui");
const palette = @import("theme.zig");
const core = @import("../../core/values.zig");
const S = []const u8;
const Value = core.Value;
const Allocator = std.mem.Allocator;
const eq = core.eq;
pub const Definition = struct { name: S, colors: palette.Colors };
const Paths = @import("../shared/paths.zig").Paths;

fn indexed(n: u8) ot.RGBA {
    if (n < 16) {
        const values = [_]u32{ 0x000000, 0x800000, 0x008000, 0x808000, 0x000080, 0x800080, 0x008080, 0xc0c0c0, 0x808080, 0xff0000, 0x00ff00, 0xffff00, 0x0000ff, 0xff00ff, 0x00ffff, 0xffffff };
        return rgb(values[n]);
    }
    if (n >= 232) {
        const gray = 8 + (n - 232) * 10;
        return ot.rgbColor(gray, gray, gray, 255);
    }
    const steps = [_]u8{ 0, 95, 135, 175, 215, 255 };
    const pos = n - 16;
    return ot.rgbColor(steps[pos / 36], steps[(pos / 6) % 6], steps[pos % 6], 255);
}

fn rgb(value: u32) ot.RGBA {
    return ot.rgbColor(@truncate(value >> 16), @truncate(value >> 8), @truncate(value), 255);
}

fn resolve(v: Value, vars: Value) !?ot.RGBA {
    var value = v;
    const count = if (vars == .object) vars.object.count() else 0;
    for (0..count + 1) |_| {
        if (value == .integer and value.integer >= 0 and value.integer <= 255) return indexed(@intCast(value.integer));
        if (value != .string) return error.InvalidThemeColor;
        const raw = value.string;
        if (raw.len == 0) return null;
        if (raw[0] == '#') {
            if (raw.len != 7) return error.InvalidThemeColor;
            return rgb(try std.fmt.parseInt(u24, raw[1..], 16));
        }
        value = core.field(vars, raw);
    }
    return error.CyclicThemeVariable;
}

fn parse(a: Allocator, data: S, fallback: S) !Definition {
    const root = try std.json.parseFromSliceLeaky(Value, a, data, .{});
    const colors = core.field(root, "colors");
    if (colors != .object) return error.MissingThemeColors;
    const vars = core.field(root, "vars");
    const name = core.text(root, "name");
    const base: palette.Theme = if (eq(core.text(root, "base"), "light") or eq(name, "light")) .light else .dark;
    var result: Definition = .{ .name = if (name.len > 0) name else fallback, .colors = base.colors().* };
    inline for (.{ .{ "bg", "bg" }, .{ "fg", "fg" }, .{ "surface", "surface" }, .{ "panel", "modal_bg" } }) |pair| {
        const v = core.field(vars, pair[0]);
        if (v != .null) if (try resolve(v, vars)) |color| {
            @field(result.colors, pair[1]) = color;
        };
    }
    inline for (.{ .{ "text", "fg" }, .{ "borderAccent", "border_active" }, .{ "borderMuted", "border_dim" }, .{ "success", "green" }, .{ "warning", "amber" }, .{ "error", "red" }, .{ "thinkingText", "purple" }, .{ "selectedBg", "hl_bg" }, .{ "userMessageBg", "user_bg" }, .{ "toolPanelBg", "shell_bg" }, .{ "toolSuccessBg", "green_bg" }, .{ "toolErrorBg", "red_bg" }, .{ "mdLink", "cyan" }, .{ "mdCode", "inline_code" }, .{ "mdCodeBlock", "code_text" }, .{ "syntaxComment", "code_comment" } }) |pair| {
        const v = core.field(colors, pair[0]);
        if (v != .null) if (try resolve(v, vars)) |color| {
            @field(result.colors, pair[1]) = color;
        };
    }
    inline for (comptime std.meta.fieldNames(palette.Colors)) |key| {
        const v = core.field(colors, key);
        if (v != .null) if (try resolve(v, vars)) |color| {
            @field(result.colors, key) = color;
        };
    }
    return result;
}

fn load(a: Allocator, io: std.Io, path: S) !Definition {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1024 * 1024));
    return parse(a, data, std.fs.path.stem(path));
}

pub fn list(a: Allocator, io: std.Io, paths: Paths) ![]const Definition {
    const env = paths.environ_map orelse return &.{};
    var found: std.ArrayList(Definition) = .empty;
    if (env.get("PYLON_NO_THEMES") == null) {
        const roots = [_]S{ try std.fs.path.join(a, &.{ paths.workspace, ".pylon/themes" }), try std.fs.path.join(a, &.{ paths.workspace, ".prime/agent/themes" }), try std.fs.path.join(a, &.{ paths.home, "themes" }) };
        const settings = try @import("../../core/resource_settings.zig").Settings.load(a, io, paths.home, paths.workspace);
        for (roots, 0..) |base, i| {
            var dir = std.Io.Dir.cwd().openDir(io, base, .{ .iterate = true }) catch continue;
            defer dir.close(io);
            var it = dir.iterate();
            entries: while (try it.next(io)) |file| {
                if (!std.mem.endsWith(u8, file.name, ".json")) continue;
                if (i != 1 and !settings.enabled(if (i == 0) "project" else "user", "themes", file.name)) continue;
                const def = load(a, io, try std.fs.path.join(a, &.{ base, file.name })) catch continue;
                if (eq(def.name, "dark") or eq(def.name, "light")) continue;
                for (found.items) |prev| if (eq(def.name, prev.name)) continue :entries;
                try found.append(a, def);
            }
        }
    }
    return found.items;
}

pub fn select(s: anytype, name: S) !void {
    if (std.meta.stringToEnum(palette.Theme, name)) |theme| {
        s.theme = theme;
        s.custom_theme = null;
        return;
    }
    for (s.themes) |*def| if (eq(name, def.name)) {
        s.custom_theme = def;
        return;
    };
    return error.UnknownTheme;
}

pub fn setup(s: anytype, a: Allocator, io: std.Io, paths: Paths) !void {
    s.themes = try list(a, io, paths);
    const env = paths.environ_map orelse return;
    const name = env.get("PYLON_THEME") orelse return;
    const single = [_]S{name};
    const requested: []const S = if (env.get("PYLON_THEME_OPTIONS")) |raw|
        try std.json.parseFromSliceLeaky([]const S, a, raw, .{})
    else
        &single;
    var entries: std.ArrayList(Definition) = .empty;
    var selected: ?S = null;
    for (requested) |item| {
        if (!std.mem.endsWith(u8, item, ".json") and std.mem.indexOfScalar(u8, item, '/') == null) continue;
        const def = try load(a, io, item);
        try entries.insert(a, 0, def);
        if (eq(name, item)) selected = def.name;
    }
    try entries.appendSlice(a, s.themes);
    s.themes = entries.items;
    if (selected != null) s.custom_theme = &s.themes[0] else try select(s, name);
}

test "Prime theme variables and native overrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const theme = try parse(arena.allocator(),
        \\{"name":"night","vars":{"primary":"#123456","hot":"primary"},"colors":{"accent":"hot","dim":245,"text":""}}
    , "test");
    try std.testing.expectEqualDeep(ot.rgbColor(18, 52, 86, 255), theme.colors.accent);
    try std.testing.expectEqualDeep(ot.rgbColor(138, 138, 138, 255), theme.colors.dim);
    try std.testing.expectError(error.CyclicThemeVariable, parse(arena.allocator(),
        \\{"vars":{"a":"b","b":"a"},"colors":{"accent":"a"}}
    , "cycle"));
}
