//! Documents come from a saved template table or the selected report row.
//! A name here is only a presentation label, never a path to open.
const std = @import("std");
const j = @import("state/state_json.zig");
const Key = @import("keybindings.zig").Key;
const Modal = @import("view.zig").Modal;
const markdown = @import("factory_markdown.zig");
const Allocator = std.mem.Allocator;
const Value = j.Value;
const S = []const u8;

pub fn clean(a: Allocator, bytes: S, multiline: bool) !S {
    var copy: ?[]u8 = null;
    for (bytes, 0..) |c, i| {
        if ((c < 32 and !(multiline and c == '\n')) or c == 127) {
            if (copy == null) copy = try a.dupe(u8, bytes);
            copy.?[i] = ' ';
        }
    }
    return copy orelse bytes;
}

const Document = struct {
    name: S,
    value: Value,
    template: bool = false,
    truncated: bool = false,
};

fn collect(a: Allocator, documents: Value, sid: S, item: Value) ![]const Document {
    var docs: std.ArrayList(Document) = .empty;
    for (j.items(j.get(documents, "state_files"))) |row| {
        if (!std.mem.eql(u8, j.text(row, "state"), sid)) continue;
        for (j.items(j.get(row, "paths"))) |path| {
            if (path != .string) continue;
            for (j.items(j.get(documents, "files"))) |file| {
                if (!std.mem.eql(u8, j.text(file, "path"), path.string)) continue;
                try docs.append(a, .{
                    .name = try clean(a, path.string, false),
                    .value = j.get(file, "text"),
                    .template = true,
                    .truncated = j.flag(file, "truncated"),
                });
                break;
            }
        }
        break;
    }
    const outputs = j.get(item, "outputs");
    if (outputs == .object) {
        var it = outputs.object.iterator();
        while (it.next()) |port| {
            const value = port.value_ptr.*;
            try docs.append(a, .{
                .name = try a.print("outputs/{s}.{s}", .{ try clean(a, port.key_ptr.*, false), if (value == .string) "txt" else "json" }),
                .value = value,
            });
        }
    }
    for ([_][2]S{ .{ "result", "result.md" }, .{ "error", "error.txt" } }) |pair| {
        if (j.text(item, pair[0]).len > 0) try docs.append(a, .{ .name = pair[1], .value = j.get(item, pair[0]) });
    }
    return docs.items;
}

pub const Browser = struct {
    open: bool = false,
    reading: bool = false,
    index: usize = 0,
    count: usize = 0,
    return_scroll: usize = 0,
    preview_scroll: usize = 0,
    markdown_file: bool = false,
    source: bool = false,
    other_scroll: usize = 0,

    pub fn select(self: *Browser, index: usize) void {
        if (self.reading or index >= self.count or index == self.index) return;
        self.index = index;
        self.source = false;
        self.other_scroll = 0;
    }

    pub fn key(self: *Browser, k: Key, enter: bool, scroll: *usize) void {
        if (k.is("v") and self.markdown_file) {
            self.source = !self.source;
            std.mem.swap(usize, scroll, &self.other_scroll);
            self.preview_scroll = 0;
        } else if (k.is("escape") or k.is("left") or k.is("f")) {
            if (self.reading and !k.is("f")) {
                self.reading = false;
                scroll.* = self.preview_scroll;
            } else {
                scroll.* = self.return_scroll;
                self.* = .{};
            }
        } else if (self.reading) {
            if (k.is("up")) scroll.* -|= 1 else if (k.is("down")) scroll.* +|= 1 else if (k.is("home")) scroll.* = 0 else if (k.is("end")) scroll.* = std.math.maxInt(usize);
        } else if (self.count > 0) {
            if (enter or k.is("right")) {
                self.preview_scroll = scroll.*;
                self.reading = true;
            } else if (k.is("up") or k.is("down") or k.is("home") or k.is("end")) {
                self.select(if (k.is("home")) 0 else if (k.is("end")) self.count - 1 else if (k.is("up")) self.index -| 1 else @min(self.count - 1, self.index + 1));
            } else return;
            scroll.* = 0;
        }
    }

    pub fn render(self: *Browser, a: Allocator, documents: Value, sid: S, item: Value, state: S, width: usize, scroll: *usize) !Modal {
        var modal: Modal = .{
            .placement = .main_pane,
            .title = try a.print("Factory · files · {s} · {s}", .{ try clean(a, sid, false), state }),
            .rows_first = true,
            .max_rows = 6,
            .scroll = scroll,
            .hint = "r refresh · Esc back",
        };
        if (documents == .null) {
            modal.details = "Loading saved templates…";
            return modal;
        }
        const docs = try collect(a, documents, sid, item);
        self.count = docs.len;
        if (self.index >= docs.len) {
            self.index = docs.len -| 1;
            self.reading = false;
            self.source = false;
            self.other_scroll = 0;
            scroll.* = 0;
        }
        if (docs.len == 0) {
            modal.details = "No templates or artifacts recorded for this node.";
            return modal;
        }
        const doc = docs[self.index];
        self.markdown_file = markdown.isMarkdown(doc.name);
        modal.right_hint = try a.print("{d}/{d} · read only", .{ self.index + 1, docs.len });
        if (self.reading) {
            modal.title = try a.print("Factory · {s} · {s} · {s}", .{ doc.name, try clean(a, sid, false), state });
            modal.hint = if (width < 65) "↑↓ scroll · Esc files" else "↑↓ PgUp/Dn scroll · Home/End · Esc files · f back";
        } else {
            const rows = try a.alloc(S, docs.len);
            for (docs, rows) |file, *row| {
                row.* = try a.print("{s}  {s}{s}", .{ if (file.template) "Template" else "Artifact", file.name, if (file.truncated) "  (truncated)" else "" });
            }
            modal.rows = rows;
            modal.selected = self.index;
            modal.hint = if (width < 65) "↑↓ files · Enter open · Esc back" else "↑↓ files · Enter open · PgUp/Dn preview · r refresh · Esc back";
        }
        const body = if (doc.value == .string) doc.value.string else try std.json.Stringify.valueAlloc(a, doc.value, .{ .whitespace = .indent_2 });
        var content = try clean(a, body, true);
        if (self.markdown_file) {
            const toggle = if (self.source) "v render" else "v source";
            modal.hint = try a.print("{s} · {s}", .{ toggle, modal.hint });
            if (self.source) {
                modal.right_hint = "Source · read only";
            } else {
                content = try markdown.render(a, content, width);
                modal.tone = .purple;
            }
        }
        modal.details = try a.print("{s}Path: {s}\n{s}\n{s}", .{
            if (!self.reading and !docs[0].template) "No templates recorded for this node.\n" else "",
            doc.name,
            if (doc.truncated) "⚠ Template snapshot truncated.\n" else "",
            if (content.len > 0) try clean(a, content, true) else if (doc.truncated) "" else "(empty)",
        });
        return modal;
    }
};

test "Factory files filter templates and open only saved text and selected output values" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const documents = try std.json.parseFromSliceLeaky(Value, a,
        \\{"files":[{"path":"review\u001b.md","text":"frozen\u0007content","truncated":true},{"path":"other","text":"hidden"}],
        \\ "state_files":[{"state":"other","paths":["other"]},{"state":"review","paths":["review\u001b.md"]}]}
    , .{});
    const item = try std.json.parseFromSliceLeaky(Value, a,
        \\{"outputs":{"note":"/tmp/private","data":[true,3]},"result":"answer","error":"failed"}
    , .{});
    var browser: Browser = .{ .open = true, .return_scroll = 9 };
    var scroll: usize = 0;
    const list = try browser.render(a, documents, "review", item, "failed", 80, &scroll);
    try t.expectEqual(5, list.rows.len);
    try t.expectEqualStrings("Template  review .md  (truncated)", list.rows[0]);
    try t.expect(std.mem.indexOf(u8, list.details, "frozen content") != null);
    try t.expect(std.mem.indexOf(u8, list.details, "hidden") == null);
    browser.key(.{ .name = "down" }, false, &scroll);
    scroll = 2;
    browser.key(.{ .name = "enter" }, true, &scroll);
    try t.expectEqual(0, scroll);
    const output = try browser.render(a, documents, "review", item, "failed", 50, &scroll);
    try t.expectEqual(0, output.rows.len);
    try t.expectEqualStrings("Path: outputs/note.txt\n\n/tmp/private", output.details);
    browser.key(.{ .name = "end" }, false, &scroll);
    try t.expectEqual(std.math.maxInt(usize), scroll);
    browser.key(.{ .name = "escape" }, false, &scroll);
    try t.expectEqual(2, scroll);
    browser.select(2);
    const data = try browser.render(a, documents, "review", item, "failed", 40, &scroll);
    try t.expect(std.mem.endsWith(u8, data.details, "[\n  true,\n  3\n]"));
    browser.key(.{ .name = "end" }, false, &scroll);
    const failure = try browser.render(a, documents, "review", item, "failed", 40, &scroll);
    try t.expect(std.mem.endsWith(u8, failure.details, "failed"));
    browser.key(.{ .name = "escape" }, false, &scroll);
    try t.expect(!browser.open);
    try t.expectEqual(9, scroll);
}

test "Factory files distinguish loading, empty and legacy output-only records" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var browser: Browser = .{ .open = true };
    var scroll: usize = 0;
    const doc = try std.json.parseFromSliceLeaky(Value, a, "{\"files\":null}", .{});
    const item = try std.json.parseFromSliceLeaky(Value, a, "{\"result\":\"done\"}", .{});
    try t.expect(std.mem.startsWith(u8, (try browser.render(a, .null, "s", item, "done", 70, &scroll)).details, "Loading"));
    try t.expect(std.mem.startsWith(u8, (try browser.render(a, doc, "s", .null, "pending", 70, &scroll)).details, "No templates"));
    const answer = try browser.render(a, doc, "s", item, "done", 70, &scroll);
    try t.expectEqualStrings("Artifact  result.md", answer.rows[0]);
    try t.expect(std.mem.endsWith(u8, answer.details, "done"));
}

test "Factory files toggle the virtual prompt source without formatting literal outputs" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try std.json.parseFromSliceLeaky(Value, a,
        \\{"files":[{"path":"MACHINE.md · job","text":"## Saved\n\nSee **this**."}],
        \\ "state_files":[{"state":"job","paths":["MACHINE.md · job"]}]}
    , .{});
    const item = try std.json.parseFromSliceLeaky(Value, a,
        \\{"outputs":{"raw":"## Literal **data**"},"result":"## Answer\n\n> Done"}
    , .{});
    var browser: Browser = .{ .open = true };
    var scroll: usize = 4;
    const rendered = try browser.render(a, doc, "job", item, "done", 80, &scroll);
    try t.expect(std.mem.endsWith(u8, rendered.details, "▌ Saved\n\nSee this."));
    browser.key(.{ .name = "v" }, false, &scroll);
    try t.expectEqual(0, scroll);
    const source = try browser.render(a, doc, "job", item, "done", 80, &scroll);
    try t.expect(std.mem.endsWith(u8, source.details, "## Saved\n\nSee **this**."));
    browser.key(.{ .name = "v" }, false, &scroll);
    try t.expectEqual(4, scroll);
    browser.key(.{ .name = "down" }, false, &scroll);
    const literal = try browser.render(a, doc, "job", item, "done", 80, &scroll);
    try t.expect(std.mem.endsWith(u8, literal.details, "## Literal **data**"));
    try t.expect(std.mem.indexOf(u8, literal.hint, "v source") == null);
    browser.key(.{ .name = "down" }, false, &scroll);
    const answer = try browser.render(a, doc, "job", item, "done", 80, &scroll);
    try t.expect(std.mem.endsWith(u8, answer.details, "▌ Answer\n\n│ Done"));
}
