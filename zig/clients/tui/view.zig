const std = @import("std");
const prompt = @import("prompt.zig");
const State = @import("state/state.zig").State;

pub const Event = union(enum) {
    none,
    quit,
    resize,
    focus,
    key: prompt.Key,
    paste: []const u8,
    mouse: struct { x: u32, y: u32, action: enum { click, wheel_up, wheel_down } },
};

pub const Hit = union(enum) { palette: usize, modal_details, modal: usize, entry: usize, group: usize, prompt: struct { x: u32, y: u32 } };
pub const ModalPlacement = enum { docked, centered, main_pane };
pub const ModalTone = enum { accent, amber, purple };
pub const Modal = struct {
    browser: ?@import("session_browser.zig").Page = null,
    title: []const u8,
    placement: ModalPlacement = .centered,
    tone: ModalTone = .accent,
    right_hint: []const u8 = "",
    diff_details: bool = false,
    split_diff: bool = false,
    rows_first: bool = false,
    toggle_details: bool = false,
    search: ?[]const u8 = null,
    search_label: []const u8 = "Search  ",
    search_placeholder: []const u8 = "Type a model name or ID",
    search_cursor: ?usize = null,
    details: []const u8 = "",
    detail_spans: []const @import("opentui").context.StyledTextChunk = &.{},
    rows: []const []const u8 = &.{},
    max_rows: usize = std.math.maxInt(usize),
    selected: usize = 0,
    scroll: ?*usize = null,
    scroll_end: ?*usize = null,
    hint: []const u8 = "↑/↓ select · Enter confirm · Esc close",
};
pub const Steps = enum { steps, code, summary };
const Entry = @import("state/state.zig").Entry;
const Overrides = std.AutoHashMapUnmanaged(usize, bool);
pub const Disclosures = struct {
    tools: Overrides = .empty,
    groups: Overrides = .empty,
    thoughts: Overrides = .empty,
    revision: usize = 0,

    pub fn deinit(d: *Disclosures, a: std.mem.Allocator) void {
        d.tools.deinit(a);
        d.groups.deinit(a);
        d.thoughts.deinit(a);
    }
    pub fn resetTools(d: *Disclosures) void {
        d.tools.clearRetainingCapacity();
        d.groups.clearRetainingCapacity();
        d.revision += 1;
    }
    pub fn resetThoughts(d: *Disclosures) void {
        d.thoughts.clearRetainingCapacity();
        d.revision += 1;
    }
    pub fn toolOpen(d: *const Disclosures, i: usize, group: ?usize, default: bool) bool {
        if (d.tools.get(i)) |open| return open;
        if (group) |g| return d.groups.get(g) orelse default;
        return default;
    }
    pub fn toggle(d: *Disclosures, a: std.mem.Allocator, entries: []const Entry, hit: Hit, mode: Steps, thinking: bool) !void {
        const default = mode == .code;
        switch (hit) {
            .entry => |i| {
                if (i >= entries.len) return;
                switch (entries[i].kind) {
                    .thinking => try d.thoughts.put(a, i, !(d.thoughts.get(i) orelse thinking)),
                    .ptc => {
                        var g = i;
                        while (g > 0 and entries[g - 1].kind == .ptc) g -= 1;
                        try d.tools.put(a, i, !d.toolOpen(i, g, default));
                    },
                    .mcp, .shell => try d.tools.put(a, i, !d.toolOpen(i, null, default)),
                    else => return,
                }
            },
            .group => |g| {
                if (g >= entries.len or entries[g].kind != .ptc) return;
                var end = g;
                var all = true;
                while (end < entries.len and entries[end].kind == .ptc) : (end += 1) {
                    all = all and d.toolOpen(end, g, default);
                }
                try d.groups.put(a, g, !all);
                for (g..end) |i| _ = d.tools.remove(i);
            },
            else => return,
        }
        d.revision += 1;
    }
};
pub const Frame = struct {
    state: *State,
    prompt: *prompt.Prompt,
    options: []const prompt.Option = &.{},
    modal: ?Modal = null,
    thinking_expanded: bool = false,
    steps: Steps = .steps,
    disclosures: ?*const Disclosures = null,
    spinner_frame: usize = 0,
    busy_elapsed_s: ?u64 = null,
    pub fn toolOpen(f: Frame, i: usize, group: ?usize) bool {
        return if (f.disclosures) |d| d.toolOpen(i, group, f.steps == .code) else f.steps == .code;
    }
    pub fn thoughtOpen(f: Frame, i: usize) bool {
        return if (f.disclosures) |d| d.thoughts.get(i) orelse f.thinking_expanded else f.thinking_expanded;
    }
};
