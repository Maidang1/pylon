const std = @import("std");
const ot = @import("opentui");
const editing = @import("prompt_editor.zig");
const media = @import("prompt_media.zig");
const paste_text = @import("prompt_paste.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Key = editing.Key;
pub const workspaceFiles = @import("prompt_files.zig").workspaceFiles;
pub const Palette = enum { none, slash, file };
pub const Option = struct { cmd: []const u8, desc: []const u8 = "", takes_args: bool = false };
pub const Context = struct {
    commands: []const Option = &.{},
    files: []const []const u8 = &.{},
    history: []const []const u8 = &.{},
    width: usize = 80,
};
pub const Action = enum { none, submit, help, interrupt, clipboard_image, unhandled };
pub const Submission = struct { text: []const u8, image_urls: []const []const u8 };
pub const Chip = struct {
    id: usize,
    serial: usize,
    bytes: usize,
    lines: ?usize = null,
    text: ?[]const u8 = null,
    image_url: ?[]const u8 = null,

    pub fn label(self: Chip, a: Allocator) ![]const u8 {
        if (self.lines) |lines| return a.print("[Pasted #{d}: {d} lines, {d}B]", .{ self.id, lines, self.bytes });
        return a.print("[Image #{d}: {d}B]", .{ self.id, self.bytes });
    }
    fn deinit(self: Chip, a: Allocator) void {
        if (self.text) |v| a.free(v);
        if (self.image_url) |v| a.free(v);
    }
};

const Pending = struct { raw: []const u8, shell: bool, serial: usize };
const History = struct { storage: std.heap.ArenaAllocator, items: []const []const u8, draft: []const u8, at: usize };

pub const Prompt = struct {
    a: Allocator,
    editor: editing.Editor,
    view: ot.context.Handle,
    cursor: usize = 0,
    shell: bool = false,
    chips: std.ArrayList(Chip) = .empty,
    serial: usize = 0,
    palette: Palette = .none,
    palette_index: usize = 0,
    query_start: usize = 0,
    history_cursor: ?History = null,
    pending: ?Pending = null,

    pub fn init(a: Allocator, native: *ot.Context) !Prompt {
        const editor = try editing.Editor.init(a, native);
        return .{ .a = a, .editor = editor, .view = editor.view };
    }

    pub fn deinit(self: *Prompt) void {
        self.rejected();
        self.resetHistory();
        self.clearChips();
        self.chips.deinit(self.a);
        self.editor.deinit();
    }

    pub fn text(self: *const Prompt) []const u8 {
        return self.editor.contents.items;
    }
    pub fn setText(self: *Prompt, value: []const u8) !void {
        try self.editor.setText(value);
        self.changed();
    }
    pub fn clearText(self: *Prompt) !void {
        self.resetHistory();
        try self.setText("");
    }
    pub fn click(self: *Prompt, x: u32, y: u32) !void {
        try self.editor.click(x, y);
        self.cursor = self.editor.byteCursor();
    }
    pub fn clearChips(self: *Prompt) void {
        for (self.chips.items) |chip| chip.deinit(self.a);
        self.chips.clearRetainingCapacity();
    }
    pub fn resetHistory(self: *Prompt) void {
        if (self.history_cursor) |*h| h.storage.deinit();
        self.history_cursor = null;
    }

    fn changed(self: *Prompt) void {
        self.cursor = self.editor.byteCursor();
        self.palette = .none;
        self.palette_index = 0;
        const value = self.text();
        if (self.shell or value.len == 0) return;
        if (self.history_cursor) |h| if (h.at < h.items.len and std.mem.eql(u8, h.items[h.at], value)) return;
        const suffix = paste_text.lastToken(value);
        if (suffix.len == value.len and value[0] == '/') {
            self.palette = .slash;
            self.query_start = 0;
        } else if (std.mem.findScalar(u8, suffix, '@')) |at| {
            self.palette = .file;
            self.query_start = value.len - suffix.len + at;
        }
    }

    /// Options and generated @file names live in the caller's render arena.
    pub fn options(self: *const Prompt, arena: Allocator, ctx: Context) ![]Option {
        var out: std.ArrayList(Option) = .empty;
        switch (self.palette) {
            .none => {},
            .slash => for (ctx.commands) |cmd| {
                if (std.mem.startsWith(u8, cmd.cmd, self.text())) try out.append(arena, cmd);
            },
            .file => {
                const query = self.text()[self.query_start + 1 ..];
                for (ctx.files) |path| {
                    if (std.ascii.findIgnoreCase(path, query) == null) continue;
                    try out.append(arena, .{ .cmd = try arena.print("@{s}", .{path}), .desc = path });
                    if (out.items.len == 100) break;
                }
            },
        }
        return out.items;
    }

    pub fn select(self: *Prompt, ctx: Context, index: usize) !Action {
        return self.complete(ctx, index, false);
    }
    fn complete(self: *Prompt, ctx: Context, index: usize, tab: bool) !Action {
        var temp = std.heap.ArenaAllocator.init(self.a);
        defer temp.deinit();
        const a = temp.allocator();
        const matches = try self.options(a, ctx);
        if (index >= matches.len) return if (tab) .none else self.submitAction();
        const selected = matches[index];
        const run_bare = std.mem.eql(u8, self.text(), selected.cmd) and
            (std.mem.eql(u8, selected.cmd, "/loop") or std.mem.eql(u8, selected.cmd, "/theme"));
        const run = !tab and self.palette == .slash and (!selected.takes_args or run_bare);
        const value = if (run) selected.cmd else try a.print("{s}{s} ", .{ self.text()[0..self.query_start], selected.cmd });
        try self.setText(value);
        self.palette = .none;
        return if (run) self.submitAction() else .none;
    }

    fn browse(self: *Prompt, older: bool, items: []const []const u8) !bool {
        if (self.history_cursor == null) {
            if (!older or items.len == 0) return false;
            var storage = std.heap.ArenaAllocator.init(self.a);
            errdefer storage.deinit();
            const a = storage.allocator();
            const snapshot = try a.alloc([]const u8, items.len);
            for (items, snapshot) |item, *copy| copy.* = try a.dupe(u8, item);
            const draft = try a.dupe(u8, self.text());
            self.history_cursor = .{ .storage = storage, .items = snapshot, .at = snapshot.len, .draft = draft };
        }
        const h = &self.history_cursor.?;
        if (older and h.at == 0) return true;
        h.at = if (older) h.at - 1 else h.at + 1;
        if (h.at == h.items.len) {
            try self.setText(h.draft);
            self.resetHistory();
        } else try self.setText(h.items[h.at]);
        return true;
    }

    pub fn hasImages(self: *const Prompt) bool {
        for (self.chips.items) |chip| if (chip.image_url != null) return true;
        return false;
    }

    fn submitAction(self: *Prompt) Action {
        self.resetHistory();
        self.palette = .none;
        return if (paste_text.trim(self.text()).len != 0 or (!self.shell and self.chips.items.len != 0)) .submit else .none;
    }

    pub fn key(self: *Prompt, k: Key, ctx: Context) !Action {
        if (!self.shell and k.ctrl and k.is("v")) return .clipboard_image;
        if (k.is("escape")) {
            if (self.palette != .none) self.palette = .none else if (self.shell) self.shell = false else return .interrupt;
            return .none;
        }
        if (k.is("tab") and k.shift) return .unhandled;
        const enter = k.is("return") or k.is("enter") or k.is("kpenter");
        if ((enter and (k.shift or k.meta)) or k.is("linefeed") or (k.ctrl and k.is("j"))) {
            try self.editor.insert("\n");
            self.changed();
            return .none;
        }
        if (self.palette != .none) {
            if (k.is("up") or k.is("down")) {
                var temp = std.heap.ArenaAllocator.init(self.a);
                defer temp.deinit();
                const count = (try self.options(temp.allocator(), ctx)).len;
                if (count > 0) self.palette_index = (self.palette_index + if (k.is("up")) count - 1 else @as(usize, 1)) % count;
                return .none;
            }
            if (k.is("tab") or enter) return self.complete(ctx, self.palette_index, k.is("tab"));
        }
        if (enter and k.plain()) return self.submitAction();
        const vertical = k.is("up") or k.is("down");
        const history_arrow = vertical and k.plain() and !k.shift;
        const shortcut = k.ctrl and (k.is("p") or k.is("n"));
        if (vertical) {
            const vp = (try self.editor.native.raw().getEditorView(self.view)).view.getViewport();
            try self.editor.resize(ctx.width, if (vp) |v| v.height else 6);
        }
        if (!self.shell and self.palette == .none and self.chips.items.len == 0 and (history_arrow or shortcut)) {
            const older = k.is("up") or k.is("p");
            const layout = try self.editor.layout();
            const row = layout.scroll + layout.row;
            const edge = if (older) row == 0 else row + 1 == layout.rows;
            if ((shortcut or edge) and try self.browse(older, ctx.history)) return .none;
        }
        if (self.text().len == 0) {
            if (!self.shell and k.plain()) {
                if (std.mem.eql(u8, k.text, "!")) {
                    self.shell = true;
                    self.palette = .none;
                    return .none;
                }
                if (std.mem.eql(u8, k.text, "?")) return .help;
            }
            if (k.is("backspace")) {
                if (self.shell) {
                    self.shell = false;
                    return .none;
                }
                if (self.chips.getLastOrNull() != null) {
                    self.chips.pop().?.deinit(self.a);
                    return .none;
                }
            }
        }
        switch (try self.editor.key(k)) {
            .edited => self.changed(),
            .moved => self.cursor = self.editor.byteCursor(),
            .unhandled => return .unhandled,
        }
        return .none;
    }

    fn addChip(self: *Prompt, chip: Chip) !void {
        errdefer chip.deinit(self.a);
        var next = chip;
        next.id = if (self.chips.getLastOrNull()) |last| last.id + 1 else 1;
        self.serial += 1;
        next.serial = self.serial;
        try self.chips.append(self.a, next);
    }
    fn image(self: *Prompt, img: media.Image) !void {
        try self.addChip(.{ .id = 0, .serial = 0, .bytes = img.bytes, .image_url = img.url });
    }

    pub fn paste(self: *Prompt, io: Io, bytes: []const u8) !void {
        if (!self.shell) {
            if (try media.imageFromPaste(self.a, io, bytes)) |img| return self.image(img);
        }
        var temp = std.heap.ArenaAllocator.init(self.a);
        defer temp.deinit();
        const value = try paste_text.clean(temp.allocator(), bytes);
        if (!self.shell) {
            const lines = std.mem.count(u8, value, "\n") + 1;
            if (lines > 4) return self.addChip(.{ .id = 0, .serial = 0, .lines = lines, .bytes = value.len, .text = try self.a.dupe(u8, value) });
        }
        if (value.len != 0) {
            try self.editor.insert(value);
            self.changed();
        }
    }

    pub fn pasteClipboard(self: *Prompt, io: Io) !void {
        try self.image(try media.clipboardImage(self.a, io));
    }
    pub fn attachFile(self: *Prompt, io: Io, workspace: []const u8, arg: []const u8) !void {
        try self.image(try media.fileImage(self.a, io, workspace, arg));
    }
    pub fn attachVideo(self: *Prompt, io: Io, workspace: []const u8, arg: []const u8) !void {
        var temp = std.heap.ArenaAllocator.init(self.a);
        defer temp.deinit();
        const frames = try media.videoFrames(temp.allocator(), io, workspace, arg);
        const initial = self.chips.items.len;
        errdefer while (self.chips.items.len > initial) self.chips.pop().?.deinit(self.a);
        for (frames) |frame| try self.image(.{ .url = try self.a.dupe(u8, frame.url), .bytes = frame.bytes });
    }

    /// Text and URLs are borrowed until the draft changes. The joined text and lists use arena.
    pub fn submission(self: *const Prompt, arena: Allocator) !Submission {
        const caption = paste_text.trim(self.text());
        if (self.shell) return .{ .text = caption, .image_urls = &.{} };
        var parts: std.ArrayList([]const u8) = .empty;
        var urls: std.ArrayList([]const u8) = .empty;
        for (self.chips.items) |chip| {
            if (chip.text) |part| try parts.append(arena, part);
            if (chip.image_url) |url| try urls.append(arena, url);
        }
        if (caption.len != 0) try parts.append(arena, caption);
        return .{ .text = try std.mem.join(arena, "\n\n", parts.items), .image_urls = urls.items };
    }

    pub fn markPending(self: *Prompt) !void {
        if (self.pending != null) return error.DraftAlreadyPending;
        self.pending = .{ .raw = try self.a.dupe(u8, self.text()), .shell = self.shell, .serial = self.serial };
        self.palette = .none;
    }
    pub fn rejected(self: *Prompt) void {
        if (self.pending) |draft| self.a.free(draft.raw);
        self.pending = null;
    }
    pub fn accepted(self: *Prompt) !void {
        const draft = self.pending orelse return;
        if (std.mem.eql(u8, self.text(), draft.raw)) try self.clearText();
        if (draft.shell) self.shell = false else {
            var count: usize = 0;
            for (self.chips.items) |chip| {
                if (chip.serial > draft.serial) break;
                chip.deinit(self.a);
                count += 1;
            }
            self.chips.replaceRangeAssumeCapacity(0, count, &.{});
        }
        self.rejected();
    }
};

test "history holds its session snapshot and restores the draft after the newest entry" {
    const native = try ot.Context.init(std.testing.allocator, std.testing.io, .{});
    defer native.deinit() catch unreachable;
    var prompt = try Prompt.init(std.testing.allocator, native);
    defer prompt.deinit();

    const history: Context = .{ .history = &.{ "first question", "read @README.md" } };
    try prompt.setText("unfinished draft");
    _ = try prompt.key(.{ .name = "up" }, history);
    try std.testing.expectEqualStrings("read @README.md", prompt.text());
    try std.testing.expectEqual(Palette.none, prompt.palette);

    const updated: Context = .{ .history = &.{"new session entry"} };
    _ = try prompt.key(.{ .name = "up" }, updated);
    try std.testing.expectEqualStrings("first question", prompt.text());
    _ = try prompt.key(.{ .name = "down" }, updated);
    try std.testing.expectEqualStrings("read @README.md", prompt.text());
    _ = try prompt.key(.{ .name = "down" }, updated);
    try std.testing.expectEqualStrings("unfinished draft", prompt.text());
    _ = try prompt.key(.{ .name = "p", .ctrl = true }, updated);
    try std.testing.expectEqualStrings("new session entry", prompt.text());
}

test "arrows traverse scrolled CJK wraps before recalling history" {
    const native = try ot.Context.init(std.testing.allocator, std.testing.io, .{});
    defer native.deinit() catch unreachable;
    var prompt = try Prompt.init(std.testing.allocator, native);
    defer prompt.deinit();

    const draft = "甲乙丙丁戊己庚";
    const ctx: Context = .{ .width = 6, .history = &.{"earlier"} };
    try prompt.editor.resize(ctx.width, 1);
    try prompt.setText(draft);
    const layout = try prompt.editor.layout();
    try std.testing.expectEqual(3, layout.rows);
    try std.testing.expectEqual(2, layout.scroll);
    try std.testing.expectEqual(2, layout.col);
    _ = try prompt.key(.{ .name = "up" }, ctx);
    try std.testing.expectEqualStrings(draft, prompt.text());
    try std.testing.expectEqual("甲乙丙丁".len, prompt.cursor);
    _ = try prompt.key(.{ .name = "up" }, ctx);
    try std.testing.expectEqual("甲".len, prompt.cursor);
    _ = try prompt.key(.{ .name = "up" }, ctx);
    try std.testing.expectEqualStrings("earlier", prompt.text());
    _ = try prompt.key(.{ .name = "down" }, ctx);
    try std.testing.expectEqualStrings(draft, prompt.text());
    try std.testing.expectEqual(draft.len, prompt.cursor);
}

test "paste replaces the selection once and submits long text and images in order" {
    const native = try ot.Context.init(std.testing.allocator, std.testing.io, .{});
    defer native.deinit() catch unreachable;
    var prompt = try Prompt.init(std.testing.allocator, native);
    defer prompt.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    try prompt.setText("replace me");
    _ = try prompt.key(.{ .name = "a", .super = true }, .{});
    try prompt.paste(io, "\x1b[31m猫\x1b[m\none\ntwo\nthree");
    try std.testing.expectEqualStrings("猫\none\ntwo\nthree", prompt.text());
    try std.testing.expectEqual(0, prompt.chips.items.len);

    const snippet = "1\n2\n3\n4\n5";
    try prompt.paste(io, snippet);
    try prompt.paste(io, "GIF89a");
    try std.testing.expectEqual(2, prompt.chips.items.len);
    try std.testing.expectEqualStrings("[Pasted #1: 5 lines, 9B]", try prompt.chips.items[0].label(arena.allocator()));
    try std.testing.expectEqual(Action.submit, try prompt.key(.{ .name = "enter" }, .{}));
    const payload = try prompt.submission(arena.allocator());
    try std.testing.expectEqualStrings(snippet ++ "\n\n猫\none\ntwo\nthree", payload.text);
    try std.testing.expectEqual(1, payload.image_urls.len);
    try std.testing.expectEqualStrings("data:image/gif;base64,R0lGODlh", payload.image_urls[0]);
}

test "a rejected turn is retryable and acknowledgement consumes only the submitted draft" {
    const native = try ot.Context.init(std.testing.allocator, std.testing.io, .{});
    defer native.deinit() catch unreachable;
    var prompt = try Prompt.init(std.testing.allocator, native);
    defer prompt.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    try prompt.setText("first caption");
    try prompt.paste(io, "GIF89a");
    try prompt.markPending();
    prompt.rejected();
    try prompt.accepted();
    try std.testing.expectEqualStrings("first caption", prompt.text());
    try std.testing.expect(prompt.hasImages());

    try prompt.markPending();
    try prompt.setText("next caption");
    try prompt.paste(io, "GIF87a");
    try prompt.accepted();
    const next = try prompt.submission(arena.allocator());
    try std.testing.expectEqualStrings("next caption", next.text);
    try std.testing.expectEqual(1, next.image_urls.len);
    try std.testing.expectEqualStrings("data:image/gif;base64,R0lGODdh", next.image_urls[0]);
    try prompt.markPending();
    try prompt.accepted();
    try std.testing.expectEqualStrings("", prompt.text());
    try std.testing.expectEqual(0, prompt.chips.items.len);
}

test "pressing Up at the oldest entry preserves edits to the recalled text" {
    const native = try ot.Context.init(std.testing.allocator, std.testing.io, .{});
    defer native.deinit() catch unreachable;
    var prompt = try Prompt.init(std.testing.allocator, native);
    defer prompt.deinit();

    const ctx: Context = .{ .history = &.{"oldest"} };
    try prompt.setText("draft");
    _ = try prompt.key(.{ .name = "up" }, ctx);
    _ = try prompt.key(.{ .text = "!" }, ctx);
    _ = try prompt.key(.{ .name = "up" }, ctx);
    try std.testing.expectEqualStrings("oldest!", prompt.text());
    _ = try prompt.key(.{ .name = "down" }, ctx);
    try std.testing.expectEqualStrings("draft", prompt.text());
}

test "Tab completes slash commands without submitting until Enter" {
    const native = try ot.Context.init(std.testing.allocator, std.testing.io, .{});
    defer native.deinit() catch unreachable;
    var prompt = try Prompt.init(std.testing.allocator, native);
    defer prompt.deinit();

    const ctx: Context = .{ .commands = &.{
        .{ .cmd = "/help" },
        .{ .cmd = "/model", .takes_args = true },
        .{ .cmd = "/loop", .takes_args = true },
        .{ .cmd = "/theme", .takes_args = true },
    } };
    const cases = [_]struct { input: []const u8, completed: []const u8 }{
        .{ .input = "/he", .completed = "/help " },
        .{ .input = "/help", .completed = "/help " },
        .{ .input = "/mo", .completed = "/model " },
        .{ .input = "/loop", .completed = "/loop " },
        .{ .input = "/theme", .completed = "/theme " },
    };
    for (cases) |case| {
        try prompt.setText(case.input);
        try std.testing.expectEqual(Action.none, try prompt.key(.{ .name = "tab" }, ctx));
        try std.testing.expectEqualStrings(case.completed, prompt.text());
        try std.testing.expectEqual(case.completed.len, prompt.cursor);
        try std.testing.expectEqual(Palette.none, prompt.palette);
        try std.testing.expectEqual(Action.submit, try prompt.key(.{ .name = "return" }, ctx));
    }

    try prompt.setText("/he");
    try std.testing.expectEqual(Action.submit, try prompt.key(.{ .name = "return" }, ctx));
    try std.testing.expectEqualStrings("/help", prompt.text());
    try std.testing.expectEqual(Palette.none, prompt.palette);

    try prompt.setText("/mo");
    try std.testing.expectEqual(Action.none, try prompt.key(.{ .name = "return" }, ctx));
    try std.testing.expectEqualStrings("/model ", prompt.text());
    try std.testing.expectEqual(Palette.none, prompt.palette);
}

test "file completion replaces the whole mention for scoped package paths" {
    const native = try ot.Context.init(std.testing.allocator, std.testing.io, .{});
    defer native.deinit() catch unreachable;
    var prompt = try Prompt.init(std.testing.allocator, native);
    defer prompt.deinit();

    const ctx: Context = .{ .files = &.{"node_modules/@types/node/index.d.ts"} };
    try prompt.setText("check @node_modules/@types/no");
    _ = try prompt.key(.{ .name = "tab" }, ctx);
    try std.testing.expectEqualStrings("check @node_modules/@types/node/index.d.ts ", prompt.text());
    try std.testing.expectEqual(Palette.none, prompt.palette);
}

test {
    _ = @import("prompt_files.zig");
    _ = @import("prompt_media.zig");
    _ = @import("prompt_paste.zig");
}

test "shrinking a selection to its anchor leaves Backspace available for editing" {
    const native = try ot.Context.init(std.testing.allocator, std.testing.io, .{});
    defer native.deinit() catch unreachable;
    var prompt = try Prompt.init(std.testing.allocator, native);
    defer prompt.deinit();

    try prompt.setText("abc");
    _ = try prompt.key(.{ .name = "left", .shift = true }, .{});
    _ = try prompt.key(.{ .name = "right", .shift = true }, .{});
    _ = try prompt.key(.{ .name = "backspace" }, .{});
    try std.testing.expectEqualStrings("ab", prompt.text());
}

test "pasted multi-line text chips strip ANSI escapes and can be deleted with Backspace" {
    const native = try ot.Context.init(std.testing.allocator, std.testing.io, .{});
    defer native.deinit() catch unreachable;
    var prompt = try Prompt.init(std.testing.allocator, native);
    defer prompt.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try prompt.paste(std.testing.io, "\x1b[31mone\x1b[0m\ntwo\nthree\nfour\nfive");
    try std.testing.expectEqual(@as(usize, 1), prompt.chips.items.len);
    const sub = try prompt.submission(arena.allocator());
    try std.testing.expectEqualStrings("one\ntwo\nthree\nfour\nfive", sub.text);

    _ = try prompt.key(.{ .name = "backspace" }, .{});
    try std.testing.expectEqual(@as(usize, 0), prompt.chips.items.len);
}
