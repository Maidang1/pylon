//! Browsing and labeling are local to the tree. Navigation always uses the
//! containing turn, so no tool call can be separated from its result.
const std = @import("std");
const ot = @import("opentui");
const j = @import("state/state_json.zig");
const State = @import("state/state.zig").State;
const Modal = @import("view.zig").Modal;
const Editor = @import("prompt_editor.zig").Editor;
const Key = @import("keybindings.zig").Key;
const commands = @import("../../core/protocol/commands.zig");
const tree = @import("tree_list.zig");
const A = std.mem.Allocator;
const S = []const u8;
const page_size = 10;
const choices = [_]S{ "No summary", "Summarize", "Summarize with custom prompt" };
const Selection = struct {
    turn: i64,
    choice: usize = 0,
    custom: bool = false,

    fn move(sel: *Selection, up: bool) void {
        if (!sel.custom) sel.choice = (sel.choice + if (up) choices.len - 1 else @as(usize, 1)) % choices.len;
    }
};

fn timestamp(a: A, ms: i64, now: i64) !S {
    const sec: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@divTrunc(ms, 1000)) };
    const today: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@divTrunc(now, 1000)) };
    const day = sec.getEpochDay().calculateYearDay();
    const date = day.calculateMonthDay();
    const clock = sec.getDaySeconds();
    const time = try a.print("{d:0>2}:{d:0>2}", .{ clock.getHoursIntoDay(), clock.getMinutesIntoHour() });
    if (sec.getEpochDay().day == today.getEpochDay().day) return time;
    const year: S = if (day.year == today.getEpochDay().calculateYearDay().year) "" else try a.print("{d:0>2}/", .{day.year % 100});
    return a.print("{s}{d}/{d} {s}", .{ year, @backingInt(date.month), @as(u8, date.day_index) + 1, time });
}

pub const Browser = struct {
    query: std.ArrayList(u8) = .empty,
    searching: bool = false,
    filter: tree.Filter = .@"user-only",
    folds: tree.Folds = .empty,
    selected: ?i64 = null,
    clicked: ?usize = null,
    show_time: bool = false,
    editing: ?i64 = null,
    editor: ?Editor = null,
    summary: bool = false,
    skip_prompt: bool = false,
    selection: ?Selection = null,

    fn settings(b: *Browser, a: A, io: std.Io, path: S) !void {
        const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        const doc = try std.json.parseFromSliceLeaky(j.Value, a, raw, .{});
        if (j.get(doc, "treeFilterMode") != .null)
            b.filter = std.meta.stringToEnum(tree.Filter, j.text(doc, "treeFilterMode")) orelse .@"user-only";
        const skip = j.get(j.get(doc, "branchSummary"), "skipPrompt");
        if (skip == .bool) b.skip_prompt = skip.bool;
    }

    pub fn click(b: *Browser, row: usize) void {
        if (b.selection) |*sel| {
            if (!sel.custom and row < choices.len) sel.choice = row;
        } else if (b.editing == null) b.clicked = row;
    }

    pub fn deinit(b: *Browser, a: A) void {
        b.query.deinit(a);
        b.folds.deinit(a);
        if (b.editor) |*editor| editor.deinit();
        b.* = .{};
    }

    fn view(b: *Browser, s: *State, a: A) !tree.View {
        var list = try tree.build(a, s.panels.get(.tree), b.filter, b.query.items, &b.folds, b.selected);
        if (b.clicked) |index| {
            if (index < list.rows.len) list.selected = index;
            b.clicked = null;
        }
        if (list.rows.len > 0) b.selected = list.rows[list.selected].id();
        return list;
    }

    pub fn render(b: *Browser, s: *State, a: A, ctx: *ot.Context) !Modal {
        if (b.selection) |sel| {
            if (sel.custom) return .{
                .title = try a.print("Summarize branch · switch to turn #{d}", .{sel.turn}),
                .details = "One model request may incur charges.",
                .search = b.editor.?.contents.items,
                .search_cursor = b.editor.?.byteCursor(),
                .search_label = "Focus  ",
                .search_placeholder = "Optional instructions for the summary",
                .hint = "Enter summarize and switch · Esc back",
            };
            return .{
                .title = try a.print("Summarize branch? · switch to turn #{d}", .{sel.turn}),
                .rows = &choices,
                .rows_first = true,
                .selected = sel.choice,
                .details = "Summarizing may incur model charges. No summary skips the model request.",
                .hint = "↑/↓ choose · Enter confirm · Esc back",
            };
        }
        if (b.editor == null and j.items(j.get(s.panels.get(.tree), "entries")).len != 0) {
            b.editor = try Editor.init(s.allocator, ctx);
            if (s.paths != null and s.io != null) {
                const paths = s.paths.?;
                const files = [_]S{ try a.print("{s}/settings.json", .{paths.home}), try a.print("{s}/.pylon/settings.json", .{paths.workspace}) };
                for (files) |file| b.settings(a, s.io.?, file) catch |err| {
                    try s.noticeFmt("Cannot read tree settings from {s} ({s}).", .{ file, @errorName(err) });
                };
            }
        }
        const list = try b.view(s, a);
        const rows = try a.alloc(S, list.rows.len);
        const now = if (s.io) |io| std.Io.Clock.real.now(io).toMilliseconds() else 0;
        for (list.rows, rows) |item, *line| {
            const entry = item.entry;
            if (list.legacy) {
                line.* = j.text(entry, "label");
                continue;
            }
            const fold: S = if (item.folded) "⊞ " else if (item.foldable()) "⊟ " else "";
            const marker: S = if (item.id() == list.current) "● " else if (j.flag(entry, "active")) "• " else "○ ";
            const label = j.text(entry, "label");
            const ms = j.int(entry, "label_ts_ms");
            const stamp: S = if (b.show_time and ms > 0) try a.print("{s} ", .{try timestamp(a, ms, now)}) else "";
            const tag: S = if (label.len > 0) try a.print("[{s}] {s}", .{ label, stamp }) else "";
            line.* = try a.print("{s}{s}{s}{s}#{d} {s}  {s}", .{ item.prefix, fold, marker, tag, item.id(), j.text(entry, "kind"), j.text(entry, "text") });
        }
        const kb = &s.keybindings;
        if (b.editing) |id| return .{
            .title = try a.print("Edit label · #{d}", .{id}),
            .search = b.editor.?.contents.items,
            .search_cursor = b.editor.?.byteCursor(),
            .search_label = "Label  ",
            .search_placeholder = "Leave empty to remove the label",
            .rows = rows,
            .rows_first = true,
            .selected = list.selected,
            .max_rows = page_size,
            .hint = "Enter save · Esc cancel",
        };
        const location: S = if (rows.len == 0) "No matches" else if (list.legacy) "" else blk: {
            const item = list.rows[list.selected];
            const turn = j.int(item.entry, "turn_id");
            const path: S = if (item.id() == list.current) "current" else if (j.flag(item.entry, "active")) "active" else "off branch";
            break :blk if (turn == 0) "No associated turn · label only" else try a.print("Turn #{d} · {s}", .{ turn, path });
        };
        const details: S = if (b.summary)
            "Summary ON · One model request may incur charges. Esc cancels."
        else
            "Switch/edit keep Python state and files. Copy starts a fresh kernel.";
        const shortcuts: S = if (list.legacy) "" else try a.print("\n{s} label · {s} time · {s} filter · {s} fold/up · {s} expand/down", .{
            try kb.label(a, .treeLabel), try kb.label(a, .treeTime), try kb.label(a, .treeNext), try kb.label(a, .treeFold), try kb.label(a, .treeUnfold),
        });
        return .{
            .title = try a.print("Conversation branches ({d}) [{s}] {s}", .{ rows.len, @tagName(b.filter), location }),
            .search = if (list.legacy) null else b.query.items,
            .search_placeholder = if (b.searching) "Type to search · Esc clears" else "Search history or labels · / to start with e, c or s",
            .rows = rows,
            .selected = list.selected,
            .max_rows = page_size,
            .rows_first = true,
            .details = try a.print("{s}{s}", .{ details, shortcuts }),
            .hint = if (b.searching) "Enter switch · Esc clear search" else if (b.summary) "Enter switch · e edit · c copy · s summary ON · Esc" else "Enter switch · e edit · c copy · s summary off · Esc",
        };
    }

    pub fn paste(b: *Browser, a: A, bytes: S) !void {
        if (b.editor == null) return;
        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(a);
        for (bytes) |c| if (c >= 32 and c != 127) {
            try clean.append(a, c);
        };
        if (clean.items.len == 0) return;
        if (b.selection) |sel| {
            if (sel.custom) try b.editor.?.insert(clean.items);
            return;
        }
        if (b.editing != null) return b.editor.?.insert(clean.items);
        b.folds.clearRetainingCapacity();
        b.searching = true;
        try b.query.appendSlice(a, clean.items);
    }

    pub fn scroll(b: *Browser, s: *State, a: A, up: bool) !void {
        if (b.selection) |*sel| return sel.move(up);
        if (b.editing != null) return;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const list = try b.view(s, arena.allocator());
        if (list.rows.len > 0) b.selected = list.rows[if (up) list.selected -| 1 else @min(list.rows.len - 1, list.selected + 1)].id();
    }

    fn changeFilter(b: *Browser, filter: tree.Filter) void {
        b.filter = if (b.filter == filter) .default else filter;
        b.folds.clearRetainingCapacity();
    }

    pub fn key(b: *Browser, s: *State, raw: Key, a: A) !void {
        const kb = &s.keybindings;
        const alloc = s.allocator;
        const cancel = kb.matches(.selectCancel, raw);
        const confirm = kb.matches(.selectConfirm, raw);
        if (b.selection) |*sel| {
            if (cancel) {
                if (sel.custom) sel.custom = false else b.selection = null;
            } else if (confirm) {
                if (sel.choice == 2 and !sel.custom) {
                    try b.editor.?.setText("");
                    sel.custom = true;
                    return;
                }
                const focus = std.mem.trim(u8, b.editor.?.contents.items, " \t\r\n");
                const action: commands.TreeAction = .@"switch";
                if (sel.choice == 0) {
                    try s.request("session.tree", .{ .action = action, .turn_id = sel.turn });
                } else if (sel.custom and focus.len > 0) {
                    try s.request("session.tree", .{ .action = action, .turn_id = sel.turn, .summarize = true, .custom_instructions = focus });
                } else {
                    try s.request("session.tree", .{ .action = action, .turn_id = sel.turn, .summarize = true });
                }
                s.panel = .none;
            } else if (sel.custom) {
                _ = try b.editor.?.key(raw, kb.find(.prompt, raw));
            } else if (kb.matches(.selectUp, raw) or kb.matches(.selectDown, raw)) sel.move(kb.matches(.selectUp, raw));
            return;
        }
        if (b.editing) |id| {
            if (cancel) {
                b.editing = null;
            } else if (confirm) {
                const label = std.mem.trim(u8, b.editor.?.contents.items, " \t\r\n");
                const change: commands.TreeLabel = .{ .entry_id = @intCast(id), .label = label };
                try s.request("session.tree", .{ .set_label = change });
                b.editing = null;
            } else _ = try b.editor.?.key(raw, kb.find(.prompt, raw));
            return;
        }
        if (cancel) {
            if (b.searching) {
                b.query.clearRetainingCapacity();
                b.folds.clearRetainingCapacity();
                b.searching = false;
            } else s.panel = .none;
            return;
        }
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const list = try b.view(s, arena.allocator());
        const n = list.rows.len;
        const pos = list.selected;
        var k = raw;
        if (raw.plain() and raw.text.len == 1 and std.ascii.isUpper(raw.text[0])) k.shift = true;
        if (!list.legacy) {
            if (!(b.searching and k.plain() and k.text.len > 0)) {
                if (kb.find(.tree, k)) |action| return switch (action) {
                    .treeNext, .treePrev => b.changeFilter(b.filter.cycle(action == .treePrev)),
                    .treeDefault => b.changeFilter(.default),
                    .treeNoTools => b.changeFilter(.@"no-tools"),
                    .treeUser => b.changeFilter(.@"user-only"),
                    .treeLabeled => b.changeFilter(.@"labeled-only"),
                    .treeAll => b.changeFilter(.all),
                    .treeTime => b.show_time = !b.show_time,
                    .treeLabel => if (n > 0 and b.editor != null) {
                        const row = list.rows[pos];
                        try b.editor.?.setText(j.text(row.entry, "label"));
                        b.editing = row.id();
                    },
                    .treeFold, .treeUnfold => if (n > 0) {
                        const row = list.rows[pos];
                        if (action == .treeFold and row.foldable() and !row.folded) {
                            try b.folds.put(alloc, row.id(), {});
                        } else if (action == .treeUnfold and row.folded) {
                            _ = b.folds.remove(row.id());
                        } else b.selected = list.rows[list.segment(action == .treeUnfold)].id();
                    },
                    else => unreachable,
                };
            }
            if (kb.matches(.deleteCharBackward, k)) {
                if (b.query.items.len != 0) {
                    var i = b.query.items.len - 1;
                    while (i > 0 and b.query.items[i] & 0xc0 == 0x80) i -= 1;
                    b.query.shrinkRetainingCapacity(i);
                    b.searching = i > 0;
                    b.folds.clearRetainingCapacity();
                }
                return;
            }
        }
        if (n > 0) {
            const dest: ?usize = if (kb.matches(.selectUp, k))
                (pos + n - 1) % n
            else if (kb.matches(.selectDown, k))
                (pos + 1) % n
            else if (kb.matches(.selectTop, k))
                0
            else if (kb.matches(.selectBottom, k))
                n - 1
            else if (kb.matches(.selectPageUp, k) or kb.matches(.cursorLeft, k))
                pos -| page_size
            else if (kb.matches(.selectPageDown, k) or kb.matches(.cursorRight, k))
                @min(n - 1, pos + page_size)
            else
                null;
            if (dest) |index| {
                b.selected = list.rows[index].id();
                return;
            }
            const shortcut = !b.searching and k.plain() and !k.shift;
            if (shortcut and k.is("s")) {
                b.summary = !b.summary;
                return;
            }
            if (confirm or (shortcut and (k.is("c") or k.is("e")))) {
                const row = list.rows[pos];
                const turn = if (list.legacy) row.id() else j.int(row.entry, "turn_id");
                if (turn == 0) return;
                if (confirm and !list.legacy and !b.skip_prompt and !b.summary and turn != j.int(s.panels.get(.tree), "current_turn_id")) {
                    b.selection = .{ .turn = turn };
                    return;
                }
                if (!confirm and k.is("c")) {
                    if (b.summary) try s.request("session.tree", .{ .turn_id = turn, .summarize = true }) else try s.request("session.tree", .{ .turn_id = turn });
                } else {
                    const action: commands.TreeAction = if (confirm) .@"switch" else .edit;
                    if (b.summary) try s.request("session.tree", .{ .action = action, .turn_id = turn, .summarize = true }) else try s.request("session.tree", .{ .action = action, .turn_id = turn });
                }
                s.panel = .none;
                return;
            }
        }
        if (!list.legacy and k.plain() and !confirm) {
            if (!b.searching and std.mem.eql(u8, k.text, "/")) {
                b.searching = true;
            } else try b.paste(alloc, k.text);
        }
    }
};

test "label time shortens in the same UTC year and day" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one_day = std.time.ms_per_day;
    const ms = 3 * std.time.ms_per_hour + 7 * std.time.ms_per_min;
    try std.testing.expectEqualStrings("03:07", try timestamp(a, ms, ms));
    try std.testing.expectEqualStrings("1/1 03:07", try timestamp(a, ms, ms + one_day));
    try std.testing.expectEqualStrings("70/1/1 03:07", try timestamp(a, ms, ms + one_day * 365));
}

test "tree bindings, editor and navigation keep entry IDs separate from turn IDs" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "keybindings.json", .data =
        \\{"app.tree.editLabel":"ctrl+b","app.tree.filter.cycleBackward":"alt+u","tui.select.confirm":"ctrl+y"}
    });
    var s = State.init(t.allocator);
    defer s.deinit();
    s.keybindings = try @import("keybindings.zig").load(a, t.io, home, home);
    const ctx = try ot.Context.init(t.allocator, t.io, .{});
    defer ctx.deinit() catch unreachable;
    var b: Browser = .{ .filter = .default };
    defer b.deinit(t.allocator);
    _ = try s.applyLine(
        \\{"type":"session.tree_result","payload":{"current_turn_id":2,"entries":[
        \\ {"id":2,"turn_id":2,"kind":"user","text":"first","active":true},
        \\ {"id":5,"turn_id":2,"parent_id":2,"kind":"tool","label":"猫","text":"result","active":true}]}}
    );
    const modal = try b.render(&s, a, ctx);
    try t.expect(std.mem.indexOf(u8, modal.details, "Ctrl+B label") != null);
    try t.expectEqual(1, modal.selected);
    try b.key(&s, .{ .name = "u", .meta = true }, a);
    try t.expectEqual(tree.Filter.all, b.filter);
    try b.key(&s, .{ .name = "b", .ctrl = true }, a);
    try t.expectEqualStrings("猫", (try b.render(&s, a, ctx)).search.?);
    try b.paste(s.allocator, "🐈\n\t");
    try b.key(&s, .{ .name = "backspace" }, a);
    try b.paste(s.allocator, "一");
    try b.key(&s, .{ .name = "enter" }, a);
    try t.expectEqual(0, s.outbound.items.len);
    try b.key(&s, .{ .name = "y", .ctrl = true }, a);
    try t.expectEqualStrings("{\"type\":\"session.tree\",\"payload\":{\"set_label\":{\"entry_id\":5,\"label\":\"猫一\"}}}\n", s.outbound.items);
    // The visible label is not optimistic. Only a daemon result can replace it.
    try t.expect(std.mem.indexOf(u8, (try b.render(&s, a, ctx)).rows[1], "[猫]") != null);
    s.outbound.clearRetainingCapacity();
    try b.key(&s, .{ .name = "home" }, a);
    try b.key(&s, .{ .name = "left", .meta = true }, a);
    try t.expectEqual(1, (try b.render(&s, a, ctx)).rows.len);
    try b.key(&s, .{ .name = "o", .ctrl = true }, a);
    try t.expectEqual(2, (try b.render(&s, a, ctx)).rows.len);
    try b.key(&s, .{ .name = "/", .text = "/" }, a);
    try b.key(&s, .{ .name = "s", .text = "s" }, a);
    try b.paste(s.allocator, "ult 猫");
    const match = try b.render(&s, a, ctx);
    try t.expectEqual(1, match.rows.len);
    try t.expect(!b.summary);
    try b.key(&s, .{ .name = "escape" }, a);
    try t.expectEqual(2, (try b.render(&s, a, ctx)).rows.len);
    try b.key(&s, .{ .name = "s" }, a);
    try t.expectEqual(0, s.outbound.items.len);
    try b.key(&s, .{ .name = "y", .ctrl = true }, a);
    try t.expectEqualStrings("{\"type\":\"session.tree\",\"payload\":{\"action\":\"switch\",\"turn_id\":2,\"summarize\":true}}\n", s.outbound.items);
    _ = try s.applyLine(
        \\{"type":"session.tree_result","payload":{"label_entry_id":5,"entries":[{"id":5,"label":"猫一"}]}}
    );
    try t.expectEqual(@import("state/state.zig").Panel.none, s.panel);
}

test "tree browser search accepts uppercase L and T without triggering label or timestamp shortcuts" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = State.init(t.allocator);
    defer s.deinit();
    const ctx = try ot.Context.init(t.allocator, t.io, .{});
    defer ctx.deinit() catch unreachable;
    var b: Browser = .{ .filter = .default };
    defer b.deinit(t.allocator);
    _ = try s.applyLine(
        \\{"type":"session.tree_result","payload":{"current_turn_id":1,"entries":[
        \\ {"id":1,"turn_id":1,"kind":"user","text":"LLM TODO","active":true}]}}
    );
    _ = try b.render(&s, a, ctx);
    try b.key(&s, .{ .name = "/", .text = "/" }, a);
    try t.expect(b.searching);
    try b.key(&s, .{ .name = "L", .text = "L" }, a);
    try b.key(&s, .{ .name = "T", .text = "T" }, a);
    try t.expect(b.editing == null);
    try t.expect(!b.show_time);
    try t.expectEqualStrings("LT", b.query.items);
}
