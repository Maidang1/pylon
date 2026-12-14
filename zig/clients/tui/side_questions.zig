//! Client-private /btw state. The main prompt, timeline and approval editor
//! remain mounted while the side editor owns keyboard and paste events.
const std = @import("std");
const view = @import("view.zig");
const editing = @import("prompt.zig");
const transcript = @import("components/transcript_entries.zig");
const protocol = @import("state/state.zig");
const json = @import("state/state_json.zig");
const State = protocol.State;
const commands = protocol.commands;
const trim = @import("../../core/text.zig").trim;
const Allocator = std.mem.Allocator;
const Text = []const u8;

fn eq(left: Text, right: Text) bool {
    return std.mem.eql(u8, left, right);
}

const Kind = enum { question, answer, output, notice, failure };
const Block = struct { kind: Kind, text: Text };
const answer_label = "Pylon · ";

pub const Conversation = struct {
    open: bool = false,
    phase: enum { ready, asking, bash, approving, cancelling } = .ready,
    approval: u64 = 0,
    log: std.ArrayList(Block) = .empty,
    // Local notices can arrive below an unfinished answer. Keep updating
    // that answer in place so it stays paired with the question that ran.
    answer_at: ?usize = null,
    live_kind: Kind = .answer,
    live: std.ArrayList(u8) = .empty,
    recall: std.ArrayList(Text) = .empty,
    scroll: usize = 0,
    scroll_end: usize = 0,
    expanded: bool = false,
    page_step: usize = 1,
    clears: usize = 0,
    notify_clear: bool = false,

    pub fn reset(c: *Conversation, a: Allocator) void {
        for (c.recall.items) |item| a.free(item);
        c.recall.deinit(a);
        for (c.log.items) |block| a.free(block.text);
        c.log.deinit(a);
        c.live.deinit(a);
        c.* = .{};
    }

    fn line(c: *Conversation, a: Allocator, label: Text, text: Text) !void {
        try c.append(a, .notice, label, text);
    }

    fn append(c: *Conversation, a: Allocator, kind: Kind, label: Text, text: Text) !void {
        try c.insert(a, c.log.items.len, kind, label, text);
    }

    fn insert(c: *Conversation, a: Allocator, at: usize, kind: Kind, label: Text, text: Text) !void {
        try c.log.ensureUnusedCapacity(a, 1);
        c.log.insertAssumeCapacity(at, .{ .kind = kind, .text = try a.print("{s}{s}", .{ label, text }) });
        c.follow();
    }

    fn follow(c: *Conversation) void {
        if (c.scroll >= c.scroll_end) c.scroll = std.math.maxInt(usize);
    }

    fn toggleDetails(c: *Conversation) void {
        c.expanded = !c.expanded;
        c.follow();
    }

    fn close(c: *Conversation, s: *State, notify: bool) !void {
        try s.request("consult.clear", .{});
        const pending = c.clears + 1;
        c.reset(s.allocator);
        c.clears = pending;
        c.notify_clear = notify;
    }

    fn cancel(c: *Conversation, s: *State) !void {
        if (c.phase == .cancelling) return;
        if (c.phase == .ready) return c.line(s.allocator, "", "No side question is running.");
        try s.request("consult.cancel", .{});
        c.phase = .cancelling;
    }

    pub fn command(c: *Conversation, s: *State, args: Text) !bool {
        if (args.len == 0) {
            try s.notice("Usage: /btw <question> | clear | cancel");
            return false;
        }
        if (s.connection != .connected or !s.session_attached) {
            try s.notice("Connect to pylond before asking a side question.");
            return false;
        }
        if (eq(args, "clear")) {
            try c.close(s, true);
        } else if (eq(args, "cancel")) {
            if (c.open) try c.cancel(s) else try s.notice("No side question is running.");
        } else return c.submit(s, args, false);
        return true;
    }

    fn submit(c: *Conversation, s: *State, question: Text, bash: bool) !bool {
        const excluded = bash and std.mem.startsWith(u8, question, "!!");
        const prefix: usize = if (excluded) 2 else 1;
        const cmd = if (bash) trim(question[prefix..]) else "";
        if (bash and cmd.len == 0) return true;
        if (c.phase != .ready) {
            try c.line(s.allocator, "", if (c.phase == .bash) "Side Bash is running. Wait or cancel it first." else "A side question is running. Wait or cancel it first.");
            return false;
        }
        try c.recall.ensureUnusedCapacity(s.allocator, 1);
        // Replaying a literal "/btw !..." or "/btw /clear" must still ask a
        // question, even though recall now takes place inside the pane.
        const copy = if (!bash and (question[0] == '!' or commands.classifySlash(s, question) != .other))
            try s.allocator.print("/btw {s}", .{question})
        else
            try s.allocator.dupe(u8, question);
        errdefer s.allocator.free(copy);
        c.scroll = std.math.maxInt(usize);
        try c.append(s.allocator, .question, "› ", question);
        if (bash) {
            try s.request("consult.bash", .{ .command = cmd, .exclude_from_context = excluded });
        } else try s.request("consult.ask", .{ .text = question });
        c.recall.appendAssumeCapacity(copy);
        c.open = true;
        c.phase = if (bash) .bash else .asking;
        c.answer_at = if (bash) null else c.log.items.len;
        c.live_kind = if (bash) .output else .answer;
        return true;
    }

    pub fn receive(c: *Conversation, s: *State, event: Text, payload: json.Value) !void {
        const text = json.text(payload, "text");
        // Replies and clear acknowledgements share an ordered connection.
        // A quick reopen must never expose a reply queued before the clear.
        if (c.clears != 0) {
            if (eq(event, "consult.cleared")) {
                c.clears -= 1;
                if (c.clears == 0 and !c.open and c.notify_clear) try s.notice(text);
            }
            return;
        }
        if (!c.open) return;
        if (eq(event, "consult.delta") or eq(event, "consult.bash.delta")) {
            const bash = eq(event, "consult.bash.delta");
            if (text.len == 0 or (if (bash) c.phase != .bash else c.phase != .asking)) return;
            if (c.live.items.len == 0 and !bash) try c.live.appendSlice(s.allocator, answer_label);
            try c.live.appendSlice(s.allocator, text);
            c.follow();
        } else if (eq(event, "consult.retry") and c.phase == .asking) {
            c.live.clearRetainingCapacity();
            try c.insert(s.allocator, c.answer_at.?, .notice, "", text);
            c.answer_at.? += 1;
        } else if (eq(event, "consult.bash.approval") and c.phase == .bash) {
            const id = json.int(payload, "call_id");
            if (id <= 0) return;
            c.approval = @intCast(id);
            c.phase = .approving;
            c.scroll = std.math.maxInt(usize);
            try c.line(s.allocator, "", text);
        } else if (eq(event, "consult.bash.start") and c.phase == .bash) {
            try c.line(s.allocator, "Bash · sandbox ", text);
        } else if (eq(event, "consult.answer") or eq(event, "consult.bash.end")) {
            const answer = eq(event, "consult.answer");
            if (c.phase == .ready or answer != (c.live_kind == .answer)) return;
            // The final response replaces the preview. It may differ after a
            // model retry or when a long Bash run returns its bounded tail.
            c.live.clearRetainingCapacity();
            if (answer) {
                try c.insert(s.allocator, c.answer_at orelse return, .answer, answer_label, text);
                c.answer_at = null;
            } else {
                if (json.flag(payload, "truncated")) try c.line(s.allocator, "", "[Output truncated. Showing tail.]");
                try c.append(s.allocator, .output, "", if (text.len == 0) "(no output)" else std.mem.trimEnd(u8, text, "\n"));
                const code = json.int(payload, "exit_code");
                var buf: [32]u8 = undefined;
                try c.append(s.allocator, if (code == 0) .notice else .failure, "Bash · exit ", try std.fmt.bufPrint(&buf, "{d}", .{code}));
            }
            // If the answer won a cancel race the daemon still owes us
            // the cancel acknowledgement ("No side question is running").
            if (c.phase != .cancelling) c.phase = .ready;
        } else if (eq(event, "consult.error") or eq(event, "consult.cancelled")) {
            if (c.phase == .ready) return;
            var at = c.answer_at orelse c.log.items.len;
            c.answer_at = null;
            if (c.live.items.len != 0) {
                try c.insert(s.allocator, at, .notice, "Partial · ", c.live.items);
                at += 1;
                c.live.clearRetainingCapacity();
            }
            c.phase = .ready;
            const failed = eq(event, "consult.error");
            try c.insert(s.allocator, at, if (failed) .failure else .notice, if (failed) "Error · " else "", if (text.len > 0) text else "Side question failed.");
        }
    }

    // Most answers are prose with very few hard breaks. Reserve space for
    // wrapped lines and keep at least part of the live thread above them.
    pub fn top(c: *Conversation, width: u32, available: u32, details: Text) !u32 {
        const columns = @max(1, width -| 6);
        const limit = if (c.expanded) @max(2, available -| 2) else @min(16, @max(2, available * 3 / 4 -| 2));
        var rows: u32 = 0;
        var lines = std.mem.splitScalar(u8, details, '\n');
        while (lines.next()) |line_text| {
            const cells = try @import("renderer/text.zig").countLineCells(line_text);
            rows += 1 + (cells -| 1) / columns;
            if (rows >= limit) break;
        }
        const visible = @min(available -| 2, std.math.clamp(rows, 2, limit));
        c.page_step = @max(1, visible -| 1);
        return available -| (visible + 2);
    }

    // Reuse the main renderer, with private frame-local reply slots. Never
    // install a side answer or its Markdown links in the main reply cache.
    fn render(c: *Conversation, a: Allocator, main: transcript.Context, width: u32) !transcript.Content {
        var body: transcript.Content = .{ .a = a };
        var t = main;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        t.markdown_scratch = &scratch;
        t.a = a;
        t.replies = try a.alloc(?@import("terminal_markdown.zig").Reply, c.log.items.len + 1);
        @memset(t.replies, null);
        const live_at = c.answer_at orelse c.log.items.len;
        const count = c.log.items.len + @as(usize, @intFromBool(c.live.items.len > 0 or c.answer_at != null));
        for (0..count) |i| {
            const block = if (i < live_at) c.log.items[i] else if (i > live_at) c.log.items[i - 1] else if (c.live.items.len > 0)
                Block{ .kind = c.live_kind, .text = c.live.items }
            else
                Block{ .kind = .notice, .text = "Thinking…" };
            switch (block.kind) {
                .question => try body.lineStyled(block.text, t.colors.fg_bright, t.colors.user_bg, 0, i),
                .answer => {
                    try body.span(answer_label, t.colors.purple, null, 0);
                    try body.markdown(t, .{ .kind = .assistant, .text = block.text[answer_label.len..], .complete = true }, i, width, false);
                },
                .output => try body.preview(t, block.text, width, if (c.expanded) 0 else 20, true, t.colors.muted, null, i),
                .failure => try body.line(block.text, t.colors.red, false, i),
                .notice => try body.line(block.text, t.colors.fg, false, i),
            }
        }
        // The text buffer draws an extra empty row for a trailing newline.
        if (body.text.getLastOrNull() == '\n') {
            _ = body.text.pop();
            const last = &body.chunks.items[body.chunks.items.len - 1];
            last.byte_count -= 1;
            if (last.byte_count == 0) _ = body.chunks.pop();
        }
        return body;
    }

    pub fn modal(c: *Conversation, s: *const State, a: Allocator, main: transcript.Context, width: u32) !view.Modal {
        const body = try c.render(a, main, @max(1, width -| 6));
        const status: Text = switch (c.phase) {
            .ready => "Private side question",
            .asking => "Answering…",
            .bash => "Side Bash…",
            .approving => "Approve side Bash?",
            .cancelling => "Cancelling…",
        };
        const pending = s.panels.approval() != null;
        const keys = &s.keybindings;
        const cancel_key = try keys.label(a, .sideClear);
        return .{
            .placement = .main_pane,
            .tone = .purple,
            .title = try a.print("/btw · {s}{s}", .{ status, if (pending) " · 审批待处理" else "" }),
            .details = if (body.text.items.len == 0)
                "在这里提问。!命令 将结果用于追问，!!命令 仅在面板显示。"
            else
                body.text.items,
            .detail_spans = body.chunks.items,
            .scroll = &c.scroll,
            .scroll_end = &c.scroll_end,
            .toggle_details = true,
            .right_hint = try a.print("{s} {s}", .{ try keys.label(a, .expandTools), if (c.expanded) "收起" else "展开" }),
            .hint = if (c.phase == .approving) try a.print("y 仅允许本次 Bash · n 拒绝 · {s} 取消 · Esc 清空并返回", .{cancel_key}) else try a.print("Esc {s} · {s} · {s}/{s} 滚动", .{
                if (pending) "清空并返回审批" else "清空并返回主线",
                if (c.phase == .ready) try a.print("{s}/{s} 发送 · ! Bash · !! 仅显示", .{ try keys.label(a, .submit), try keys.label(a, .followUp) }) else try a.print("{s} 取消侧问", .{cancel_key}),
                try keys.label(a, .pageUp),
                try keys.label(a, .pageDown),
            }),
        };
    }
};

fn isCommand(s: *State, text: Text) bool {
    const slash = commands.classifySlash(s, text);
    return slash == .command and slash.command == .btw;
}

const images_notice = "Images are not supported in side questions. Remove the image to continue.";

fn isDraft(s: *State, draft: *const editing.Prompt) bool {
    if (draft.shell) return false;
    if (isCommand(s, draft.text())) return true;
    // A long bracketed paste is stored as a text chip, even when the paste
    // starts with /btw. Never fall through to prompt.submit with that chip.
    for (draft.chips.items) |chip| if (chip.text) |text| return isCommand(s, text);
    return false;
}

pub fn submitMain(s: *State, draft: *editing.Prompt, a: Allocator) !bool {
    if (!isDraft(s, draft)) return false;
    if (draft.hasImages()) {
        try s.notice(images_notice);
        return true;
    }
    const args = if (isCommand(s, draft.text()))
        try draft.skillArguments(a, commands.words(trim(draft.text())).rest)
    else
        commands.words(trim((try draft.submission(a)).text)).rest;
    if (try commands.runBuiltin(s, .btw, args) != .keep) {
        draft.clearChips();
        try draft.clearText();
        if (s.queued.selected != null) _ = try s.queued.handle(s, draft, .interrupt);
    }
    return true;
}

// A separate editor keeps approval feedback, main drafts, undo and recall isolated.
pub const Pane = struct {
    editor: ?editing.Prompt = null,

    pub fn reset(p: *Pane) void {
        if (p.editor) |*editor| editor.deinit();
        p.editor = null;
    }

    pub fn prompt(p: *Pane, s: *State, term: anytype) !*editing.Prompt {
        if (p.editor == null) p.editor = try editing.Prompt.init(s.allocator, term.ctx);
        return &p.editor.?;
    }

    pub fn captureDraft(p: *Pane, s: *State, term: anytype, main: *editing.Prompt) !void {
        // An approval can arrive between typing "/btw ..." and hitting Enter.
        // Keep the remaining keystrokes away from the approval's single-key actions.
        if (s.side.open or s.panels.approval() == null or s.panels.question() != null or !isDraft(s, main)) return;
        const draft = try p.prompt(s, term);
        if (main.hasImages()) {
            try draft.setText(main.text());
            std.mem.swap(std.ArrayList(editing.Chip), &draft.chips, &main.chips);
        } else {
            var temp = std.heap.ArenaAllocator.init(s.allocator);
            defer temp.deinit();
            const a = temp.allocator();
            try draft.setText(if (isCommand(s, main.text())) try main.skillArguments(a, main.text()) else try main.externalText(a));
            main.clearChips();
        }
        try main.clearText();
        if (s.queued.selected != null) _ = try s.queued.handle(s, main, .interrupt);
        s.side.open = true;
    }

    pub fn openFromApproval(p: *Pane, s: *State, term: anytype, io: std.Io, ev: view.Event, feedback: bool) !bool {
        if (s.panels.approval() == null or s.panels.question() != null) return false;
        // Feedback remains a text field, including literal slashes.
        const input: Text = switch (ev) {
            .key => |k| if (k.ctrl and !k.meta and !k.super and k.is("b"))
                ""
            else if (!feedback and k.plain() and eq(k.text, "/"))
                "/"
            else
                return false,
            .paste => |bytes| if (!feedback and std.unicode.utf8ValidateSlice(bytes) and isCommand(s, bytes)) bytes else return false,
            else => return false,
        };
        const draft = try p.prompt(s, term);
        if (input.len > 0) try draft.pasteInline(io, input);
        s.side.open = true;
        return true;
    }

    pub fn handle(p: *Pane, s: *State, term: anytype, io: std.Io, ev: view.Event, a: Allocator) !void {
        const c = &s.side;
        const draft = try p.prompt(s, term);
        switch (ev) {
            .quit => s.want_detach = true,
            .paste => |bytes| if (c.phase != .approving) try draft.pasteInline(io, bytes),
            .mouse => |m| switch (m.action) {
                .wheel_up => c.scroll -|= @min(3, c.page_step),
                .wheel_down => c.scroll +|= @min(3, c.page_step),
                .click => if (term.click(m.x, m.y)) |hit| {
                    if (hit == .prompt) try draft.click(hit.prompt.x, hit.prompt.y);
                    if (hit == .modal_details) c.toggleDetails();
                },
            },
            .key => |k| {
                const action = s.keybindings.find(.prompt, k);
                if ((k.plain() and k.is("escape")) or action == .clearInput) {
                    if (draft.editor.anchor != null) return draft.editor.clearSelection();
                    return c.close(s, false);
                }
                if (s.keybindings.matches(.sideClear, k) or action == .interrupt) {
                    if (c.phase != .ready) return c.cancel(s);
                    draft.clearChips();
                    return draft.clearText();
                }
                if (k.ctrl and k.is("d") and !k.meta and !k.super and draft.text().len == 0 and draft.chips.items.len == 0) {
                    s.want_detach = true;
                    return;
                }
                if (action == .expandTools) return c.toggleDetails();
                if (action == .top) {
                    c.scroll = 0;
                    return;
                }
                if (action == .follow) {
                    c.scroll = std.math.maxInt(usize);
                    return;
                }
                if (action == .pageUp) {
                    c.scroll -|= c.page_step;
                    return;
                }
                if (action == .pageDown) {
                    c.scroll +|= c.page_step;
                    return;
                }
                if (c.phase == .approving) {
                    if (k.plain() and (k.is("y") or k.is("n"))) {
                        try s.request("consult.bash.resolve", .{ .call_id = c.approval, .allow = k.is("y") });
                        c.phase = .bash;
                    }
                    return;
                }
                if (action == .pasteImage) return c.line(s.allocator, "", images_notice);
                if (action == .shell or action == .hotkeys) {
                    if (k.plain()) try draft.paste(io, k.text);
                    return;
                }
                if (action != .followUp) {
                    const act = try draft.key(k, .{ .keys = &s.keybindings, .width = @max(1, term.width -| 7), .history = c.recall.items });
                    if (act != .submit) return;
                }
                if (draft.hasImages()) return c.line(s.allocator, "", images_notice);
                const raw = trim((try draft.submission(a)).text);
                if (raw.len == 0) return;
                const slash = commands.classifySlash(s, raw);
                if (slash == .command and slash.command == .btw) {
                    const args = commands.words(raw).rest;
                    if (args.len == 0) return c.line(s.allocator, "", "Usage: /btw <question> | clear | cancel");
                    if (!try c.command(s, args)) return;
                } else if (slash != .other) {
                    try c.append(s.allocator, .question, "› ", raw);
                    try c.line(s.allocator, "", "Commands are disabled in side questions. Press Esc to return.");
                } else if (!try c.submit(s, raw, raw[0] == '!')) return;
                draft.clearChips();
                try draft.clearText();
            },
            else => {},
        }
    }
};

test "private answers never displace a busy main turn, its approval or the next side pane" {
    const a = std.testing.allocator;
    var s = State.init(a);
    defer s.deinit();
    s.connection = .connected;
    _ = try s.applyLine(
        \\{"type":"session.attached","payload":{"session_id":"main"}}
    );
    _ = try s.applyLine(
        \\{"type":"approval.request","session_id":"main","payload":{"call_id":"write","kind":"fs.write"}}
    );
    s.busy = true;
    s.pending_turn = true;
    try s.submit("/side private first");
    try std.testing.expect(s.side.open);
    try std.testing.expectEqual(.asking, s.side.phase);
    _ = try s.applyLine(
        \\{"type":"consult.answer","seq":0,"session_id":"main","payload":{"text":"private reply"}}
    );
    try std.testing.expectEqualStrings("Pylon · private reply", s.side.log.getLast().text);
    try s.submit("/btw second");
    try s.submit("/btw overlap");
    try std.testing.expectEqual(2, s.side.recall.items.len);
    try std.testing.expect(std.mem.find(u8, s.outbound.items, "overlap") == null);
    try s.side.close(&s, false);
    try s.submit("/btw new thread");
    _ = try s.applyLine(
        \\{"type":"consult.answer","seq":0,"session_id":"main","payload":{"text":"late reply"}}
    );
    _ = try s.applyLine(
        \\{"type":"consult.cleared","seq":0,"session_id":"main","payload":{"text":"cleared"}}
    );
    try std.testing.expectEqual(.asking, s.side.phase);
    try std.testing.expectEqual(1, s.side.log.items.len);
    try std.testing.expectEqualStrings("› new thread", s.side.log.getLast().text);
    try std.testing.expectEqual(1, s.side.recall.items.len);
    _ = try s.applyLine(
        \\{"type":"consult.error","seq":0,"session_id":"main","payload":{"text":"real provider error"}}
    );
    try std.testing.expectEqual(.ready, s.side.phase);
    try std.testing.expectEqualStrings("Error · real provider error", s.side.log.getLast().text);
    try std.testing.expectEqual(0, s.entries.items.len);
    try std.testing.expect(s.busy and s.pending_turn and s.panels.approval() != null);
    try std.testing.expect(std.mem.find(u8, s.outbound.items, "approval.resolve") == null);
    s.disconnected();
    try std.testing.expect(!s.side.open);
    try std.testing.expectEqual(0, s.side.recall.items.len);
}

test "side cancellation preserves the prior thread and never sends a main interrupt" {
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    _ = try s.applyLine(
        \\{"type":"session.attached","payload":{"session_id":"main"}}
    );
    s.busy = true;
    try s.submit("/btw keep");
    _ = try s.applyLine(
        \\{"type":"consult.answer","payload":{"text":"previous success"}}
    );
    try s.submit("/btw slow");
    s.outbound.clearRetainingCapacity();
    try s.submit("/btw cancel");
    try s.submit("/btw cancel");
    try std.testing.expectEqualStrings("{\"type\":\"consult.cancel\",\"payload\":{}}\n", s.outbound.items);
    _ = try s.applyLine(
        \\{"type":"consult.cancelled","payload":{"text":"cancelled"}}
    );
    try std.testing.expect(s.busy and s.side.open);
    try std.testing.expectEqual(.ready, s.side.phase);
    try std.testing.expectEqualStrings("Pylon · previous success", s.side.log.items[1].text);
    _ = try s.applyLine(
        \\{"type":"session.attached","payload":{"session_id":"other"}}
    );
    try std.testing.expect(!s.side.open);
    try std.testing.expectEqual(0, s.side.log.items.len);
    try std.testing.expect(!try s.applyLine(
        \\{"type":"consult.answer","seq":0,"session_id":"main","payload":{"text":"wrong session"}}
    ));
}

test "side streams replace previews and isolate retries, partial answers and Bash" {
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    _ = try s.applyLine(
        \\{"type":"session.attached","payload":{"session_id":"main"}}
    );
    try s.submit("/btw first");
    _ = try s.applyLine(
        \\{"type":"consult.delta","payload":{"text":"failed attempt"}}
    );
    _ = try s.applyLine(
        \\{"type":"consult.retry","payload":{"text":"retrying"}}
    );
    try std.testing.expectEqual(0, s.side.live.items.len);
    _ = try s.applyLine(
        \\{"type":"consult.delta","payload":{"text":"私"}}
    );
    _ = try s.applyLine(
        \\{"type":"consult.delta","payload":{"text":"人"}}
    );
    try std.testing.expectEqualStrings("Pylon · 私人", s.side.live.items);
    _ = try s.applyLine(
        \\{"type":"consult.answer","payload":{"text":"私人回答"}}
    );
    try std.testing.expectEqual(3, s.side.log.items.len);
    try std.testing.expectEqualStrings("› first", s.side.log.items[0].text);
    try std.testing.expectEqualStrings("retrying", s.side.log.items[1].text);
    try std.testing.expectEqualStrings("Pylon · 私人回答", s.side.log.items[2].text);
    try std.testing.expectEqual(0, s.side.live.items.len);
    s.outbound.clearRetainingCapacity();
    try std.testing.expect(try s.side.submit(&s, "!!", true));
    try std.testing.expectEqual(0, s.outbound.items.len);
    try std.testing.expect(try s.side.submit(&s, "!! date", true));
    try std.testing.expectEqualStrings("{\"type\":\"consult.bash\",\"payload\":{\"command\":\"date\",\"exclude_from_context\":true}}\n", s.outbound.items);
    try std.testing.expect(!try s.side.submit(&s, "follow-up", false));
    _ = try s.applyLine(
        \\{"type":"consult.bash.delta","payload":{"text":"stdout"}}
    );
    try s.side.cancel(&s);
    _ = try s.applyLine(
        \\{"type":"consult.cancelled","payload":{"text":"cancelled"}}
    );
    try std.testing.expectEqualStrings("Partial · stdout", s.side.log.items[s.side.log.items.len - 2].text);
    try std.testing.expectEqualStrings("cancelled", s.side.log.getLast().text);
    try std.testing.expectEqual(0, s.entries.items.len);
    try s.side.close(&s, false);
    try s.submit("/btw next");
    _ = try s.applyLine(
        \\{"type":"consult.bash.delta","payload":{"text":"late output"}}
    );
    _ = try s.applyLine(
        \\{"type":"consult.delta","payload":{"text":"late reply"}}
    );
    _ = try s.applyLine(
        \\{"type":"consult.cleared","payload":{}}
    );
    try std.testing.expectEqual(0, s.side.live.items.len);
    try std.testing.expectEqual(1, s.side.log.items.len);
    try std.testing.expectEqualStrings("› next", s.side.log.getLast().text);
}
