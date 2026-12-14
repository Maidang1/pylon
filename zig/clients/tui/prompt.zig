const std = @import("std");
const ot = @import("opentui");
const editing = @import("prompt_editor.zig");
const bindings = @import("keybindings.zig");
const media = @import("prompt_media.zig");
const text_util = @import("../../core/text.zig");
const paste_text = @import("prompt_paste.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Key = editing.Key;
pub const workspaceFiles = @import("../../core/workspace_files.zig").workspaceFiles;
pub const Palette = enum { none, slash, slash_arg, file };
pub const Option = struct { cmd: []const u8, desc: []const u8 = "", takes_args: bool = false, run_bare: bool = false, active: bool = false };
pub const Context = struct {
    keys: *const bindings.Bindings = &bindings.standard,
    commands: []const Option = &.{},
    args: []const Option = &.{},
    files: []const []const u8 = &.{},
    history: []const []const u8 = &.{},
    width: usize = 80,
};
pub const Action = enum { none, submit, help, interrupt, clipboard_image, unhandled };
pub const Submission = struct { text: []const u8, image_urls: []const []const u8 };
pub const Chip = struct {
    id: usize,
    bytes: usize,
    lines: ?usize = null,
    text: ?[]const u8 = null,
    image_url: ?[]const u8 = null,

    pub fn label(self: Chip, a: Allocator) ![]const u8 {
        if (self.lines) |lines| return a.print("[Pasted #{d}: {d} lines, {d}B]", .{ self.id, lines, self.bytes });
        const kind: []const u8 = if (std.mem.startsWith(u8, self.image_url orelse "", "data:video/")) "Video" else "Image";
        return a.print("[{s} #{d}: {d}B]", .{ kind, self.id, self.bytes });
    }
    fn deinit(self: Chip, a: Allocator) void {
        if (self.text) |v| a.free(v);
        if (self.image_url) |v| a.free(v);
    }
};

pub const Draft = struct {
    raw: []const u8 = "",
    shell: bool = false,
    chips: std.ArrayList(Chip) = .empty,

    pub fn deinit(self: *Draft, a: Allocator) void {
        a.free(self.raw);
        for (self.chips.items) |chip| chip.deinit(a);
        self.chips.deinit(a);
    }
};
const History = struct { storage: std.heap.ArenaAllocator, items: []const []const u8, draft: []const u8, at: usize };

pub const Prompt = struct {
    a: Allocator,
    editor: editing.Editor,
    view: ot.context.Handle,
    cursor: usize = 0,
    shell: bool = false,
    chips: std.ArrayList(Chip) = .empty,
    palette: Palette = .none,
    palette_index: ?usize = null,
    query_start: usize = 0,
    history_cursor: ?History = null,
    pending: ?Draft = null,
    // On rejection, restore the submitted draft for retry and park any later input.
    follow_up: ?Draft = null,

    pub fn init(a: Allocator, native: *ot.Context) !Prompt {
        const editor = try editing.Editor.init(a, native);
        return .{ .a = a, .editor = editor, .view = editor.view };
    }

    pub fn deinit(self: *Prompt) void {
        if (self.pending) |*draft| draft.deinit(self.a);
        if (self.follow_up) |*draft| draft.deinit(self.a);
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
        self.palette_index = null;
        const value = self.text();
        if (self.shell or value.len == 0) return;
        if (self.history_cursor) |h| if (h.at < h.items.len and std.mem.eql(u8, h.items[h.at], value)) return;
        const suffix = text_util.lastToken(value);
        if (suffix.len == value.len and value[0] == '/') {
            self.palette = .slash;
            self.query_start = 0;
        } else if (std.mem.findScalar(u8, suffix, '@')) |at| {
            self.palette = .file;
            self.query_start = value.len - suffix.len + at;
        } else if (value[0] == '/' and std.mem.findScalar(u8, value, '\n') == null) {
            self.palette = .slash_arg;
            self.query_start = value.len - suffix.len;
        }
    }

    pub fn selectedIndex(self: *const Prompt, matches: []const Option) usize {
        if (matches.len == 0) return 0;
        if (self.palette_index) |i| return @min(i, matches.len - 1);
        if (self.palette == .slash) {
            for (matches, 0..) |opt, i| if (std.mem.eql(u8, opt.cmd, self.text())) return i;
        }
        for (matches, 0..) |opt, i| if (opt.active) return i;
        return 0;
    }

    pub fn hasMatches(self: *const Prompt, ctx: Context) bool {
        return switch (self.palette) {
            .none => false,
            .slash => for (ctx.commands) |cmd| {
                if (std.mem.startsWith(u8, cmd.cmd, self.text())) break true;
            } else false,
            .slash_arg => {
                const query = self.text()[self.query_start..];
                return for (ctx.args) |opt| {
                    if (std.ascii.startsWithIgnoreCase(opt.cmd, query)) break true;
                } else false;
            },
            .file => {
                const query = self.text()[self.query_start + 1 ..];
                return for (ctx.files) |path| {
                    if (std.ascii.findIgnoreCase(path, query) != null) break true;
                } else false;
            },
        };
    }

    /// Options and generated @file names live in the caller's render arena.
    pub fn options(self: *const Prompt, arena: Allocator, ctx: Context) ![]Option {
        var out: std.ArrayList(Option) = .empty;
        switch (self.palette) {
            .none => {},
            .slash => for (ctx.commands) |cmd| {
                if (std.mem.startsWith(u8, cmd.cmd, self.text())) try out.append(arena, cmd);
            },
            .slash_arg => {
                const query = self.text()[self.query_start..];
                for (ctx.args) |opt| {
                    if (std.ascii.startsWithIgnoreCase(opt.cmd, query)) try out.append(arena, opt);
                }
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
    fn complete(self: *Prompt, ctx: Context, index_opt: ?usize, tab: bool) !Action {
        var temp = std.heap.ArenaAllocator.init(self.a);
        defer temp.deinit();
        const a = temp.allocator();
        const matches = try self.options(a, ctx);
        const index = index_opt orelse self.selectedIndex(matches);
        if (index >= matches.len) return if (tab) .none else self.submitAction();
        const selected = matches[index];
        const was_palette = self.palette;
        const run_bare = selected.run_bare and was_palette == .slash and std.mem.eql(u8, self.text(), selected.cmd);
        const run = !tab and (was_palette == .slash or was_palette == .slash_arg) and (!selected.takes_args or run_bare);
        const prefix = self.text()[0..self.query_start];
        const value = if (run) try a.print("{s}{s}", .{ prefix, selected.cmd }) else try a.print("{s}{s} ", .{ prefix, selected.cmd });
        try self.setText(value);
        if (run) return self.submitAction();
        if (was_palette == .file or !selected.takes_args) self.palette = .none;
        return .none;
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
        return if (text_util.trim(self.text()).len != 0 or (!self.shell and self.chips.items.len != 0)) .submit else .none;
    }

    pub fn key(self: *Prompt, k: Key, ctx: Context) !Action {
        const action = ctx.keys.find(.prompt, k);
        if (!self.shell and action == .pasteImage) return .clipboard_image;
        const palette_open = self.hasMatches(ctx);
        const choice = if (palette_open) ctx.keys.find(.select, k) else null;
        if (action == .interrupt or choice == .selectCancel) {
            if (palette_open) self.palette = .none else if (self.shell) self.shell = false else return .interrupt;
            return .none;
        }
        if (action == .newLine) {
            try self.editor.insert("\n");
            self.changed();
            return .none;
        }
        if (palette_open) {
            if (choice == .selectUp or choice == .selectDown) {
                var temp = std.heap.ArenaAllocator.init(self.a);
                defer temp.deinit();
                const matches = try self.options(temp.allocator(), ctx);
                const cur = self.selectedIndex(matches);
                if (matches.len > 0) self.palette_index = (cur + if (choice == .selectUp) matches.len - 1 else @as(usize, 1)) % matches.len;
                return .none;
            }
            if (action == .tab or action == .submit) return self.complete(ctx, self.palette_index, action == .tab);
            if (choice == .selectConfirm) return self.complete(ctx, self.palette_index, true);
        }
        if (action == .submit) return self.submitAction();
        const history_arrow = action == .cursorUp or action == .cursorDown;
        const vertical = history_arrow or action == .selectAbove or action == .selectBelow;
        const shortcut = action == .older or action == .newer;
        if (vertical) {
            const vp = (try self.editor.native.raw().getEditorView(self.view)).view.getViewport();
            try self.editor.resize(ctx.width, if (vp) |v| v.height else 6);
        }
        if (!self.shell and !palette_open and self.chips.items.len == 0 and (history_arrow or shortcut)) {
            const older = action == .cursorUp or action == .older;
            const layout = try self.editor.layout();
            const row = layout.scroll + layout.row;
            const edge = if (older) row == 0 else row + 1 == layout.rows;
            if ((shortcut or edge) and try self.browse(older, ctx.history)) return .none;
        }
        if (self.text().len == 0) {
            if (!self.shell) {
                if (action == .shell) {
                    self.shell = true;
                    self.palette = .none;
                    return .none;
                }
                if (action == .hotkeys) return .help;
            }
            if (action == .deleteCharBackward) {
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
        switch (try self.editor.key(k, action)) {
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
        try self.chips.append(self.a, next);
    }
    fn image(self: *Prompt, img: media.Image) !void {
        try self.addChip(.{ .id = 0, .bytes = img.bytes, .image_url = img.url });
    }

    pub fn paste(self: *Prompt, io: Io, bytes: []const u8) !void {
        return self.pasteWithTextChips(io, bytes, true);
    }

    // The side editor interprets a leading bang as a Bash command. Preserve
    // insertion order there even when a paste spans more than four lines.
    pub fn pasteInline(self: *Prompt, io: Io, bytes: []const u8) !void {
        return self.pasteWithTextChips(io, bytes, false);
    }

    fn pasteWithTextChips(self: *Prompt, io: Io, bytes: []const u8, use_chips: bool) !void {
        if (!self.shell) {
            if (try media.imageFromPaste(self.a, io, bytes)) |img| return self.image(img);
        }
        var temp = std.heap.ArenaAllocator.init(self.a);
        defer temp.deinit();
        if (!self.shell and std.mem.findScalar(u8, bytes, '\n') != null) {
            // A file manager may paste a URI list. Only consume the group
            // when every line is an image. Mixed prose remains editable text.
            var files = std.mem.tokenizeAny(u8, bytes, "\r\n");
            var images: std.ArrayList(media.Image) = .empty;
            while (files.next()) |line| {
                const img = try media.imageFromPaste(temp.allocator(), io, line) orelse break;
                try images.append(temp.allocator(), img);
            } else if (images.items.len > 0) return self.addImages(images.items);
        }
        const value = try paste_text.clean(temp.allocator(), bytes);
        if (!self.shell and use_chips) {
            const lines = std.mem.count(u8, value, "\n") + 1;
            if (lines > 4) return self.addChip(.{ .id = 0, .lines = lines, .bytes = value.len, .text = try self.a.dupe(u8, value) });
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
    pub fn attachNativeVideo(self: *Prompt, io: Io, workspace: []const u8, arg: []const u8) !void {
        try self.image(try media.fileVideo(self.a, io, workspace, arg));
    }
    pub fn attachVideo(self: *Prompt, io: Io, workspace: []const u8, arg: []const u8, count: u8) !void {
        var temp = std.heap.ArenaAllocator.init(self.a);
        defer temp.deinit();
        try self.addImages(try media.sampleVideo(temp.allocator(), io, workspace, arg, count));
    }
    fn addImages(self: *Prompt, frames: []const media.Image) !void {
        const initial = self.chips.items.len;
        errdefer while (self.chips.items.len > initial) self.chips.pop().?.deinit(self.a);
        for (frames) |frame| try self.image(.{ .url = try self.a.dupe(u8, frame.url), .bytes = frame.bytes });
    }

    /// Text and URLs are borrowed until the draft changes. The joined text and lists use arena.
    pub fn submission(self: *const Prompt, arena: Allocator) !Submission {
        return self.expanded(arena, text_util.trim(self.text()));
    }

    pub fn externalText(self: *const Prompt, arena: Allocator) ![]const u8 {
        return (try self.expanded(arena, self.text())).text;
    }

    fn expanded(self: *const Prompt, arena: Allocator, caption: []const u8) !Submission {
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

    pub fn applyExternalEdit(self: *Prompt, value: []const u8) !void {
        self.resetHistory();
        try self.setText(value);
        if (self.shell) return;
        // Pasted text is now inline. Binary attachments never left the composer.
        var kept: usize = 0;
        for (self.chips.items) |chip| {
            if (chip.text != null) {
                chip.deinit(self.a);
            } else {
                self.chips.items[kept] = chip;
                kept += 1;
            }
        }
        self.chips.shrinkRetainingCapacity(kept);
    }

    pub fn skillArguments(self: *const Prompt, arena: Allocator, inline_args: []const u8) ![]const u8 {
        if (self.chips.items.len == 0) return inline_args;
        var parts: std.ArrayList([]const u8) = .empty;
        if (inline_args.len > 0) try parts.append(arena, inline_args);
        for (self.chips.items) |chip| {
            if (chip.text) |part| try parts.append(arena, part);
        }
        return std.mem.join(arena, "\n\n", parts.items);
    }

    pub fn exchangeDraft(self: *Prompt, next: Draft) !Draft {
        const previous: Draft = .{ .raw = try self.a.dupe(u8, self.text()), .shell = self.shell, .chips = self.chips };
        errdefer self.a.free(previous.raw);
        try self.editor.setText(next.raw);
        self.a.free(next.raw);
        self.shell = next.shell;
        self.chips = next.chips;
        self.resetHistory();
        self.changed();
        return previous;
    }

    pub fn markPending(self: *Prompt) !void {
        if (self.pending != null) return error.DraftAlreadyPending;
        self.pending = try self.exchangeDraft(self.follow_up orelse .{});
        self.follow_up = null;
    }
    pub fn rejected(self: *Prompt) !void {
        const pending = self.pending orelse return;
        self.follow_up = try self.exchangeDraft(pending);
        self.pending = null;
        self.palette = .none;
    }
    pub fn accepted(self: *Prompt) !void {
        if (self.pending) |*draft| {
            // Shell commands do not submit attachments. Keep them in the composer.
            if (draft.shell and draft.chips.items.len > 0) {
                try self.chips.insertSlice(self.a, 0, draft.chips.items);
                draft.chips.clearRetainingCapacity();
                for (self.chips.items, 1..) |*chip, id| chip.id = id;
            }
            draft.deinit(self.a);
            self.pending = null;
        }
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
    try std.testing.expectEqualStrings("", prompt.text());
    try std.testing.expect(!prompt.hasImages());
    try prompt.setText("next caption");
    try prompt.paste(io, "GIF87a");
    try prompt.rejected();
    const retry = try prompt.submission(arena.allocator());
    try std.testing.expectEqualStrings("first caption", retry.text);
    try std.testing.expectEqual(1, retry.image_urls.len);
    try std.testing.expectEqualStrings("data:image/gif;base64,R0lGODlh", retry.image_urls[0]);

    try prompt.markPending();
    try std.testing.expectEqualStrings("next caption", prompt.text());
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
        .{ .cmd = "/sessions", .takes_args = true },
        .{ .cmd = "/session" },
        .{ .cmd = "/help" },
        .{ .cmd = "/model", .takes_args = true },
        .{ .cmd = "/loop", .takes_args = true, .run_bare = true },
        .{ .cmd = "/theme", .takes_args = true },
    } };
    const cases = [_]struct { input: []const u8, completed: []const u8, palette: Palette }{
        .{ .input = "/he", .completed = "/help ", .palette = .none },
        .{ .input = "/help", .completed = "/help ", .palette = .none },
        .{ .input = "/mo", .completed = "/model ", .palette = .slash_arg },
        .{ .input = "/loop", .completed = "/loop ", .palette = .slash_arg },
        .{ .input = "/theme", .completed = "/theme ", .palette = .slash_arg },
    };
    for (cases) |case| {
        try prompt.setText(case.input);
        try std.testing.expectEqual(Action.none, try prompt.key(.{ .name = "tab" }, ctx));
        try std.testing.expectEqualStrings(case.completed, prompt.text());
        try std.testing.expectEqual(case.completed.len, prompt.cursor);
        try std.testing.expectEqual(case.palette, prompt.palette);
        try std.testing.expect(!prompt.hasMatches(ctx));
        try std.testing.expectEqual(Action.submit, try prompt.key(.{ .name = "return" }, ctx));
    }

    try prompt.setText("/session");
    try std.testing.expectEqual(Action.submit, try prompt.key(.{ .name = "return" }, ctx));
    try std.testing.expectEqualStrings("/session", prompt.text());

    try prompt.setText("/loop");
    try std.testing.expectEqual(Action.submit, try prompt.key(.{ .name = "return" }, ctx));
    try std.testing.expectEqualStrings("/loop", prompt.text());

    try prompt.setText("/he");
    try std.testing.expectEqual(Action.submit, try prompt.key(.{ .name = "return" }, ctx));
    try std.testing.expectEqualStrings("/help", prompt.text());
    try std.testing.expectEqual(Palette.none, prompt.palette);

    try prompt.setText("/mo");
    try std.testing.expectEqual(Action.none, try prompt.key(.{ .name = "return" }, ctx));
    try std.testing.expectEqualStrings("/model ", prompt.text());
    try std.testing.expectEqual(Palette.slash_arg, prompt.palette);
}

test "slash argument palette preselects active item, preserves prefix on submit, and yields to @file and free text" {
    const native = try ot.Context.init(std.testing.allocator, std.testing.io, .{});
    defer native.deinit() catch unreachable;
    var prompt = try Prompt.init(std.testing.allocator, native);
    defer prompt.deinit();

    const tier_args = [_]Option{
        .{ .cmd = "auto" },
        .{ .cmd = "default", .active = true },
        .{ .cmd = "flex" },
        .{ .cmd = "priority" },
    };
    const plugin_args = [_]Option{
        .{ .cmd = "list" },
        .{ .cmd = "enable", .takes_args = true },
    };
    const ctx_slash: Context = .{
        .commands = &.{
            .{ .cmd = "/tier", .takes_args = true },
            .{ .cmd = "/plugins", .takes_args = true },
        },
        .args = &tier_args,
        .files = &.{"src/main.zig"},
    };

    try prompt.setText("/ti");
    try std.testing.expectEqual(Action.none, try prompt.key(.{ .name = "return" }, ctx_slash));
    try std.testing.expectEqualStrings("/tier ", prompt.text());
    try std.testing.expectEqual(Palette.slash_arg, prompt.palette);
    try std.testing.expect(prompt.hasMatches(ctx_slash));
    try std.testing.expectEqual(@as(usize, 1), prompt.selectedIndex(&tier_args));

    // Down rotates from active ("default" at 1) -> 2 ("flex") -> 3 ("priority"), Enter submits "/tier priority".
    try std.testing.expectEqual(Action.none, try prompt.key(.{ .name = "down" }, ctx_slash));
    try std.testing.expectEqual(Action.none, try prompt.key(.{ .name = "down" }, ctx_slash));
    try std.testing.expectEqual(Action.submit, try prompt.key(.{ .name = "return" }, ctx_slash));
    try std.testing.expectEqualStrings("/tier priority", prompt.text());
    try std.testing.expectEqual(Palette.none, prompt.palette);

    // Tab on a leaf arg inserts trailing space and closes palette.
    try prompt.setText("/tier a");
    try std.testing.expectEqual(Action.none, try prompt.key(.{ .name = "tab" }, ctx_slash));
    try std.testing.expectEqualStrings("/tier auto ", prompt.text());
    try std.testing.expectEqual(Palette.none, prompt.palette);

    // Selecting a subcommand with takes_args = true inserts trailing space and keeps .slash_arg.
    const ctx_plugins: Context = .{ .args = &plugin_args };
    try prompt.setText("/plugins e");
    try std.testing.expectEqual(Action.none, try prompt.key(.{ .name = "return" }, ctx_plugins));
    try std.testing.expectEqualStrings("/plugins enable ", prompt.text());
    try std.testing.expectEqual(Palette.slash_arg, prompt.palette);

    // Non-matching arg text yields hasMatches == false, so Enter submits and Escape interrupts.
    try prompt.setText("/tier custom");
    try std.testing.expectEqual(Palette.slash_arg, prompt.palette);
    try std.testing.expect(!prompt.hasMatches(ctx_slash));
    try std.testing.expectEqual(Action.interrupt, try prompt.key(.{ .name = "escape" }, ctx_slash));
    try std.testing.expectEqual(Action.submit, try prompt.key(.{ .name = "return" }, ctx_slash));

    // @file completion still overrides .slash_arg inside slash commands.
    try prompt.setText("/review @src/ma");
    try std.testing.expectEqual(Palette.file, prompt.palette);
    try std.testing.expectEqual(Action.none, try prompt.key(.{ .name = "tab" }, ctx_slash));
    try std.testing.expectEqualStrings("/review @src/main.zig ", prompt.text());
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
    _ = @import("../../core/workspace_files.zig");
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
