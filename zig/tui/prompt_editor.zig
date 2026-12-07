const std = @import("std");
const ot = @import("opentui");
const Handle = ot.context.Handle;
const Allocator = std.mem.Allocator;

pub const Key = struct {
    name: []const u8 = "",
    text: []const u8 = "",
    ctrl: bool = false,
    shift: bool = false,
    meta: bool = false,
    super: bool = false,

    pub fn is(self: Key, name: []const u8) bool {
        return std.mem.eql(u8, self.name, name);
    }
    pub fn plain(self: Key) bool {
        return !self.ctrl and !self.meta and !self.super;
    }
};

const Motion = enum { left, right, up, down, prev_word, next_word, line_home, line_end, visual_home, visual_end, home, end };
const Delete = enum { back, forward, prev_word, next_word, line, to_home, to_end };

pub const Editor = struct {
    a: Allocator,
    native: *ot.Context,
    edit: Handle,
    view: Handle,
    contents: std.ArrayList(u8) = .empty,
    anchor: ?u32 = null,

    pub fn init(a: Allocator, native: *ot.Context) !Editor {
        const edit = try native.createEditBuffer(.unicode);
        errdefer native.destroy(edit) catch unreachable;
        const view = try native.createEditorView(edit, 80, 6);
        try native.editorCommand(view, .{ .wrap_mode = .word });
        return .{ .a = a, .native = native, .edit = edit, .view = view };
    }

    pub fn deinit(self: *Editor) void {
        self.native.destroy(self.edit) catch unreachable;
        self.contents.deinit(self.a);
    }

    fn buffer(self: *const Editor) @FieldType(ot.context.Edit, "buffer") {
        return (self.native.raw().getEditBuffer(self.edit) catch unreachable).buffer;
    }

    fn refresh(self: *Editor) !void {
        const tb = self.buffer().tb;
        try self.contents.resize(self.a, tb.getByteSize());
        const copied = tb.getPlainTextIntoBuffer(self.contents.items);
        std.debug.assert(copied == self.contents.items.len);
    }

    pub fn byteCursor(self: *const Editor) usize {
        const buf = self.buffer();
        return buf.tb.byteAtCell(buf.getPrimaryCursor().offset, true);
    }

    pub fn resize(self: *Editor, width: usize, height: usize) !void {
        const vp = (try self.native.raw().getEditorView(self.view)).view.getViewport();
        const w: u32 = @intCast(@max(1, width));
        const h: u32 = @intCast(@max(1, height));
        if (vp != null and vp.?.width == w and vp.?.height == h) return;
        try self.native.editorSetViewport(self.view, .{ .x = 0, .y = 0, .width = w, .height = h }, true, false);
    }

    pub const Layout = struct { row: u32, col: u32, scroll: u32, rows: u32 };
    pub fn layout(self: *const Editor) !Layout {
        const view = (try self.native.editorPrepareView(self.view, true)).view;
        const cursor = view.getVisualCursor();
        const scroll = if (view.getViewport()) |vp| vp.y else 0;
        return .{ .row = cursor.visual_row, .col = cursor.visual_col, .scroll = scroll, .rows = view.getTotalVirtualLineCount() };
    }

    pub fn click(self: *Editor, x: u32, y: u32) !void {
        const view = (try self.native.editorPrepareView(self.view, true)).view;
        const vp = view.getViewport() orelse return;
        const pos = view.visualToLogicalCursor(vp.y + y, x) orelse return;
        try self.clearSelection();
        try self.native.editCommand(self.edit, .{ .cursor_offset = pos.offset });
    }

    fn clearSelection(self: *Editor) !void {
        self.anchor = null;
        _ = try self.native.editorSelect(self.view, .{ .operation = .reset });
    }

    fn setSelection(self: *Editor, from: u32, to: u32) !void {
        if (from == to) return self.clearSelection();
        self.anchor = from;
        _ = try self.native.editorSelect(self.view, .{ .operation = .set, .start = @min(from, to), .end = @max(from, to) });
    }

    pub fn setText(self: *Editor, value: []const u8) !void {
        try self.clearSelection();
        try self.native.editSetText(self.edit, value, false);
        try self.native.editCommand(self.edit, .{ .goto_line = std.math.maxInt(u32) });
        try self.refresh();
    }

    pub fn insert(self: *Editor, bytes: []const u8) !void {
        _ = try self.native.editorReplaceSelection(self.view, bytes);
        self.anchor = null;
        try self.refresh();
    }

    fn move(self: *Editor, motion: Motion, select: bool) !void {
        const buf = self.buffer();
        const from = buf.getPrimaryCursor();
        const view = (try self.native.editorPrepareView(self.view, true)).view;
        const anchor = self.anchor orelse from.offset;
        if (!select) {
            const selection = view.getSelection();
            try self.clearSelection();
            if (selection) |range| {
                const edge = switch (motion) {
                    .up, .down => null,
                    .left, .prev_word, .line_home, .visual_home, .home => @as(?u32, range.start),
                    else => @as(?u32, range.end),
                };
                if (edge) |offset| return self.native.editCommand(self.edit, .{ .cursor_offset = offset });
            }
        }
        switch (motion) {
            .left => try self.native.editCommand(self.edit, .{ .move_left = false }),
            .right => try self.native.editCommand(self.edit, .{ .move_right = false }),
            .up => try self.native.editorCommand(self.view, .{ .move_up = false }),
            .down => try self.native.editorCommand(self.view, .{ .move_down = false }),
            .home => try self.native.editSetCursor(self.edit, 0, 0),
            .end => try self.native.editCommand(self.edit, .{ .goto_line = std.math.maxInt(u32) }),
            .prev_word, .next_word => {
                const pos = if (motion == .next_word) buf.getNextWordBoundary() else buf.getPrevWordBoundary();
                try self.native.editCommand(self.edit, .{ .cursor_offset = pos.offset });
            },
            .visual_home => try self.native.editCommand(self.edit, .{ .cursor_offset = view.getVisualSOL().offset }),
            .visual_end => try self.native.editorCommand(self.view, .goto_line_end),
            .line_home => if (from.col == 0 and from.row > 0) {
                try self.native.editCommand(self.edit, .{ .move_left = false });
            } else try self.native.editSetCursor(self.edit, from.row, 0),
            .line_end => {
                const eol = buf.getEOL();
                if (from.col == eol.col and from.row + 1 < buf.tb.getLineCount()) {
                    try self.native.editSetCursor(self.edit, from.row + 1, 0);
                } else try self.native.editSetCursor(self.edit, eol.row, eol.col);
            },
        }
        if (select) try self.setSelection(anchor, buf.getPrimaryCursor().offset);
    }

    fn erase(self: *Editor, op: Delete) !void {
        const buf = self.buffer();
        const cursor = buf.getPrimaryCursor();
        const view = (try self.native.raw().getEditorView(self.view)).view;
        if (view.getSelection() != null) {
            try self.native.editorCommand(self.view, .delete_selection);
        } else switch (op) {
            .back => try self.native.editCommand(self.edit, .{ .backspace = false }),
            .forward => try self.native.editCommand(self.edit, .{ .delete_forward = false }),
            .line => try self.native.editCommand(self.edit, .delete_line),
            .next_word => try self.native.editDeleteRange(self.edit, cursor, buf.getNextWordBoundary()),
            .prev_word => try self.native.editDeleteRange(self.edit, buf.getPrevWordBoundary(), cursor),
            .to_end => try self.native.editDeleteRange(self.edit, cursor, buf.getEOL()),
            .to_home => if (cursor.col == 0) {
                try self.native.editCommand(self.edit, .{ .backspace = false });
            } else try self.native.editDeleteRange(self.edit, .{ .row = cursor.row, .col = 0 }, cursor),
        }
        self.anchor = null;
        try self.refresh();
    }

    pub const Result = enum { unhandled, moved, edited };
    pub fn key(self: *Editor, k: Key) !Result {
        if (movement(k)) |motion| {
            try self.move(motion, k.shift);
            return .moved;
        }
        if (deletion(k)) |op| {
            try self.erase(op);
            return .edited;
        }
        if (k.super and k.is("a")) {
            try self.clearSelection();
            try self.native.editSetCursor(self.edit, 0, 0);
            try self.move(.end, true);
            return .moved;
        }
        if ((k.ctrl and (k.is("-") or k.is("."))) or (k.super and k.is("z"))) {
            try self.clearSelection();
            _ = try self.native.editHistory(self.edit, k.is(".") or k.shift);
            try self.refresh();
            return .edited;
        }
        if (k.plain() and k.text.len != 0 and k.text[0] >= ' ' and k.text[0] != 127) {
            try self.insert(k.text);
            return .edited;
        }
        return .unhandled;
    }
};

fn movement(k: Key) ?Motion {
    if (k.super) {
        if (k.is("left")) return .visual_home;
        if (k.is("right")) return .visual_end;
        if (k.is("up")) return .home;
        if (k.is("down")) return .end;
    } else if (k.meta or k.ctrl) {
        if (k.is("left") or (k.meta and k.is("b"))) return .prev_word;
        if (k.is("right") or (k.meta and k.is("f"))) return .next_word;
        if (k.is("a")) return if (k.meta) .visual_home else .line_home;
        if (k.is("e")) return if (k.meta) .visual_end else .line_end;
        if (k.ctrl and k.is("f")) return .right;
        if (k.ctrl and k.is("b")) return .left;
    } else {
        inline for (.{ Motion.left, .right, .up, .down, .home, .end }) |motion| {
            if (k.is(@tagName(motion))) return motion;
        }
    }
    return null;
}

fn deletion(k: Key) ?Delete {
    if (k.is("backspace")) return if (k.super) .to_home else if (k.ctrl or k.meta) .prev_word else .back;
    if (k.is("delete")) return if (k.ctrl or k.meta) .next_word else .forward;
    if (k.ctrl) {
        if (k.is("w")) return .prev_word;
        if (k.is("d")) return if (k.shift) .line else .forward;
        if (k.is("k")) return .to_end;
        if (k.is("u")) return .to_home;
    }
    if (k.meta and k.is("d")) return .next_word;
    return null;
}
