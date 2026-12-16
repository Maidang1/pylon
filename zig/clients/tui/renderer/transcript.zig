const std = @import("std");
const ot = @import("opentui");
const view = @import("../view.zig");
const state = @import("../state/state.zig");
const Theme = @import("../theme.zig").Theme;
const Terminal = @import("../terminal.zig").Terminal;
const Allocator = std.mem.Allocator;
const text = @import("text.zig");

const Content = @import("../components/transcript_entries.zig").Content;

const PrefixKey = struct { theme: Theme, generation: usize, timeline_gen: usize, width: u32, disclosure_revision: usize, steps: view.Steps, thinking: bool };
pub const PrefixCache = struct {
    key: ?PrefixKey = null,
    count: usize = 0,
    has_trailing_sep: bool = false,
    text: std.ArrayList(u8) = .empty,
    chunks: std.ArrayList(ot.context.StyledTextChunk) = .empty,
    owners: std.ArrayList(view.Hit) = .empty,

    fn extend(self: *PrefixCache, t: *Terminal, f: view.Frame, a: Allocator, width: u32) !void {
        const prefix_key: PrefixKey = .{
            .theme = f.state.theme,
            .generation = f.state.attachment_generation,
            .timeline_gen = f.state.timeline_generation,
            .width = width,
            .disclosure_revision = if (f.disclosures) |d| d.revision else 0,
            .steps = f.steps,
            .thinking = f.thinking_expanded,
        };
        const settled = settledPrefixLen(f);
        if (self.key == null or !std.meta.eql(self.key.?, prefix_key) or settled < self.count) {
            self.clear();
            self.key = prefix_key;
        }
        if (settled > self.count) {
            var p_content: Content = .{ .a = a };
            if (self.count > 0 and !self.has_trailing_sep and Content.needsSeparatorBetween(f, self.count - 1, self.count)) {
                try p_content.line("", t.colors.fg, false, self.count - 1);
            }
            const trailing = settled < f.state.entries.items.len and Content.needsSeparatorBetween(f, settled - 1, settled);
            try p_content.renderRange(t, f, width, self.count, settled, trailing);
            try self.text.appendSlice(t.a, p_content.text.items);
            try self.chunks.appendSlice(t.a, p_content.chunks.items);
            try self.owners.appendSlice(t.a, p_content.owners.items);
            self.count = settled;
            self.has_trailing_sep = trailing;
        }
    }

    fn clear(self: *PrefixCache) void {
        self.key = null;
        self.count = 0;
        self.has_trailing_sep = false;
        self.text.clearRetainingCapacity();
        self.chunks.clearRetainingCapacity();
        self.owners.clearRetainingCapacity();
    }

    fn deinit(self: *PrefixCache, a: Allocator) void {
        self.text.deinit(a);
        self.chunks.deinit(a);
        self.owners.deinit(a);
    }
};
const ChatKey = struct { theme: Theme, generation: usize, revision: usize, count: usize, width: u32, disclosure_revision: usize, steps: view.Steps, thinking: bool, spinner: usize };

fn settledPrefixLen(frame: view.Frame) usize {
    const entries = frame.state.entries.items;
    var i: usize = 0;
    while (i < entries.len) {
        const e = entries[i];
        const fold = e.kind == .thinking and frame.steps == .summary and !frame.thoughtOpen(i) and i + 1 < entries.len and entries[i + 1].kind == .ptc;
        if (fold or e.kind == .ptc) {
            const start = if (fold) i + 1 else i;
            var end = start;
            while (end < entries.len and entries[end].kind == .ptc) : (end += 1) {
                if (entries[end].ok == null) return i;
            }
            if (end == entries.len) return i;
            i = end;
            continue;
        }
        switch (e.kind) {
            .assistant, .thinking => {
                if (!e.complete or i + 1 == entries.len) return i;
            },
            .shell => if (e.exit_code == null) return i,
            .mcp => if (e.ok == null) return i,
            .user => if (e.pending_echo) return i,
            .compact, .skill, .system => {},
            .ptc => unreachable,
        }
        i += 1;
    }
    return i;
}

pub const Transcript = struct {
    markdown_scratch: std.heap.ArenaAllocator,
    owners: std.ArrayList(view.Hit) = .empty,
    last_chat: ?ChatKey = null,

    fn rebuild(self: *Transcript, t: *Terminal, f: view.Frame, a: Allocator, width: u32, key: ChatKey) !void {
        if (self.last_chat != null and self.last_chat.?.generation != key.generation) {
            clearReplies(t);
            t.prefix.clear();
            t.offset = 0;
        }
        const entries = f.state.entries.items;
        while (t.replies.items.len > entries.len) {
            var last = t.replies.pop().?;
            if (last) |*r| r.deinit();
        }
        try t.replies.appendNTimes(t.a, null, entries.len - t.replies.items.len);

        try t.prefix.extend(t, f, a, width);

        var c: Content = .{ .a = a };
        if (t.prefix.count > 0) {
            try c.text.appendSlice(a, t.prefix.text.items);
            try c.chunks.appendSlice(a, t.prefix.chunks.items);
            try c.owners.appendSlice(a, t.prefix.owners.items);
            if (!t.prefix.has_trailing_sep and t.prefix.count < entries.len and Content.needsSeparatorBetween(f, t.prefix.count - 1, t.prefix.count)) {
                try c.line("", t.colors.fg, false, t.prefix.count - 1);
            }
        }
        try c.renderRange(t, f, width, t.prefix.count, entries.len, false);
        try t.ctx.textBufferSetStyledText(t.document, c.text.items, c.chunks.items);
        self.owners.clearRetainingCapacity();
        try self.owners.appendSlice(t.a, c.owners.items);
        self.last_chat = key;
    }
};

fn clearReplies(t: *Terminal) void {
    for (t.replies.items) |*slot| if (slot.*) |*r| r.deinit();
    t.replies.clearRetainingCapacity();
}

pub fn deinit(t: *Terminal) void {
    clearReplies(t);
    t.replies.deinit(t.a);
    t.transcript.markdown_scratch.deinit();
    t.prefix.deinit(t.a);
    t.transcript.owners.deinit(t.a);
}

fn hasRunningEntry(s: *const state.State) bool {
    for (s.entries.items) |e| switch (e.kind) {
        .thinking => if (!e.complete) return true,
        .ptc, .mcp => if (e.ok == null) return true,
        .shell => if (e.exit_code == null) return true,
        else => {},
    };
    return false;
}

pub fn draw(t: *Terminal, f: view.Frame, a: Allocator, top: u32, rows: u32, width: u32) !void {
    if (rows == 0) return;
    const ctx = t.ctx;
    if (f.state.entries.items.len == 0) {
        t.offset = 0;
        t.max_scroll = 0;
        t.prefix.clear();
        if (t.transcript.last_chat != null) {
            t.transcript.last_chat = null;
            clearReplies(t);
            try ctx.textBufferClear(t.document, false);
        }
        const s = f.state;
        const surface = t.surface();
        const header_y = top + (if (rows >= 4) @as(u32, 1) else 0);
        try surface.fitted(2, header_y, @min(width, 3), ">_", t.colors.accent, true);
        if (width > 4) try surface.fitted(5, header_y, width -| 4, "pylon", t.colors.fg_bright, true);
        if (width > 11) try surface.fitted(11, header_y, width -| 10, "(Ready)", t.colors.muted, false);
        if (header_y + 1 < top + rows) {
            const path = try surface.displayWorkspace(a, s.workspace);
            try surface.fitted(5, header_y + 1, width -| 4, if (path.len > 0) path else ".", t.colors.muted, false);
        }
        return;
    }
    const native = (try ctx.raw().getTextBufferView(t.viewport)).view;
    // A visual row number changes when the terminal rewraps. Retain the
    // logical row and cell at the top while the user is reading history.
    const anchor: ?struct { row: u32, col: u32 } = if (t.offset > 0 and t.transcript.last_chat != null and t.transcript.last_chat.?.generation == f.state.attachment_generation and t.transcript.last_chat.?.width != width) blk: {
        const visible = native.getVirtualLines();
        if (visible.len != 0) break :blk .{ .row = @intCast(visible[0].source_line), .col = visible[0].source_col_start };
        break :blk null;
    } else null;
    const live_spinner = if (hasRunningEntry(f.state)) f.spinner_frame % text.spinner_frames.len else 0;
    const key: ChatKey = .{ .theme = f.state.theme, .generation = f.state.attachment_generation, .revision = f.state.transcript_revision, .count = f.state.entries.items.len, .width = width, .disclosure_revision = if (f.disclosures) |d| d.revision else 0, .steps = f.steps, .thinking = f.thinking_expanded, .spinner = live_spinner };
    if (t.transcript.last_chat == null or !std.meta.eql(t.transcript.last_chat.?, key)) {
        try t.transcript.rebuild(t, f, a, width, key);
    }
    var vp: ot.text_buffer_view.Viewport = .{ .x = 0, .y = 0, .width = width, .height = rows };
    try ctx.textViewSetViewport(t.viewport, vp, false);
    const previous_top = if (anchor) |line| native.findVisualLineIndex(line.row, line.col) else t.max_scroll -| t.offset;
    const line_count = native.getVirtualLineCount();
    // The native rope includes an empty line after our final newline.
    t.max_scroll = (line_count -| 1) -| rows;
    vp.y = if (t.offset == 0) t.max_scroll else @min(previous_top, t.max_scroll);
    t.offset = t.max_scroll - vp.y;
    try ctx.textViewSetViewport(t.viewport, vp, false);
    try ctx.drawTextBufferView(t.canvas, null, t.viewport, 1, @intCast(top));
    for (native.getVirtualLines(), 0..) |line, y| if (line.source_line < t.transcript.owners.items.len and y + top < t.hits.items.len) {
        t.hits.items[y + top] = .{ .left = 1, .right = width + 1, .hit = t.transcript.owners.items[line.source_line] };
    };
}
