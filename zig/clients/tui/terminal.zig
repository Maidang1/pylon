const std = @import("std");
const ot = @import("opentui");
const view = @import("view.zig");
const state = @import("state/state.zig");
const Reply = @import("terminal_markdown.zig").Reply;
const Host = @import("terminal_io.zig").Host;
const Allocator = std.mem.Allocator;
const Handle = ot.context.Handle;

const Appearance = @import("theme.zig");
const Theme = Appearance.Theme;
const prompt = @import("prompt.zig");
const Surface = @import("renderer/surface.zig").Surface;
const Target = @import("renderer/surface.zig").Target;
const transcript = @import("renderer/transcript.zig");
const entries_view = @import("components/transcript_entries.zig");
const Content = entries_view.Content;
const composer = @import("components/composer.zig");
const modal_view = @import("components/modal.zig");
const status = @import("components/status.zig");
const sessions = @import("components/sessions.zig");
const Drawer = @import("components/variables.zig").Drawer;
const UsagePanel = @import("components/usage_panel.zig").Panel;

pub const Terminal = struct {
    a: Allocator,
    host: Host,
    ctx: *ot.Context,
    canvas: Handle,
    document: Handle,
    viewport: Handle,
    detail_document: Handle,
    detail_view: Handle,
    width: u32,
    height: u32,
    offset: u32 = 0,
    max_scroll: u32 = 0,
    home: []const u8,
    drawer: Drawer = .{},
    usage: UsagePanel = .{},
    hits: std.ArrayList(?Target) = .empty,
    transcript: transcript.Transcript,
    replies: std.ArrayList(?Reply) = .empty,
    prefix: transcript.PrefixCache = .{},
    composer: composer.Composer = .{},
    theme: ?Theme = null,
    colors: *const Appearance.Colors = Theme.dark.colors(),

    pub fn surface(t: *const Terminal) Surface {
        return .{
            .ctx = t.ctx,
            .canvas = t.canvas,
            .detail_document = t.detail_document,
            .detail_view = t.detail_view,
            .width = t.width,
            .height = t.height,
            .home = t.home,
            .colors = t.colors,
            .hits = t.hits.items,
        };
    }

    pub fn entryContext(t: *Terminal) entries_view.Context {
        return .{
            .a = t.a,
            .ctx = t.ctx,
            .colors = t.colors,
            .detail_document = t.detail_document,
            .detail_view = t.detail_view,
            .replies = t.replies.items,
            .markdown_scratch = &t.transcript.markdown_scratch,
        };
    }

    pub fn init(a: Allocator, io: std.Io, env: *const std.process.Environ.Map) !Terminal {
        var host = try Host.initWithEnv(a, io, env);
        errdefer host.deinit();
        return initSurface(a, host, env.get("HOME") orelse "");
    }
    fn initSurface(a: Allocator, host: Host, home: []const u8) !Terminal {
        const ctx = host.ctx;
        const canvas = try ctx.createBuffer(host.width, host.height, .{});
        errdefer ctx.destroy(canvas) catch {};
        const document = try ctx.createTextBuffer(.unicode);
        errdefer ctx.destroy(document) catch {};
        const vp = try ctx.createTextBufferView(document);
        try ctx.textViewCommand(vp, .{ .wrap_mode = .word });
        const detail_document = try ctx.createTextBuffer(.unicode);
        errdefer ctx.destroy(detail_document) catch {};
        const detail_view = try ctx.createTextBufferView(detail_document);
        try ctx.textViewCommand(detail_view, .{ .wrap_mode = .word });
        return .{ .home = home, .detail_document = detail_document, .detail_view = detail_view, .a = a, .transcript = .{ .markdown_scratch = .init(a) }, .host = host, .ctx = ctx, .width = host.width, .height = host.height, .canvas = canvas, .document = document, .viewport = vp };
    }
    // Discovered themes can change without changing the base Theme enum.
    // Drop every borrowed palette pointer before the old arena is released.
    pub fn invalidateTheme(t: *Terminal) void {
        t.theme = null;
        t.colors = Theme.dark.colors();
        t.prefix.key = null;
        t.transcript.last_chat = null;
        t.composer.last_background = null;
        for (t.replies.items) |*slot| if (slot.*) |*reply| {
            reply.colors = null;
        };
    }
    fn applyTheme(t: *Terminal, theme: Theme, colors: *const Appearance.Colors, p: *prompt.Prompt) !void {
        if (t.theme == theme and t.colors == colors) return;
        t.invalidateTheme();
        const defaults: ot.context.TextDefaults = .{ .fields = .{ .foreground = true }, .foreground = colors.fg };
        try t.ctx.textBufferSetDefaults(t.document, defaults);
        try t.ctx.textBufferSetDefaults(t.detail_document, defaults);
        try t.ctx.editSetDefaults(p.editor.edit, defaults);
        try t.ctx.setSelectionColors(colors.hl_bg, colors.hl_fg);
        t.colors = colors;
        t.theme = theme;
        t.composer.last_background = null;
    }
    pub fn deinit(t: *Terminal) void {
        t.deinitSurface();
        t.host.deinit();
    }
    fn deinitSurface(t: *Terminal) void {
        transcript.deinit(t);
        t.hits.deinit(t.a);
        t.ctx.destroy(t.detail_document) catch {};
        t.ctx.destroy(t.document) catch {};
        t.ctx.destroy(t.canvas) catch {};
    }
    pub fn nextEvent(t: *Terminal, timeout_ms: i32, wake_fd: ?std.posix.fd_t) !view.Event {
        const ev = try t.host.nextEvent(timeout_ms, wake_fd);
        if (ev == .resize) try t.resizeSurface();
        return ev;
    }
    fn resizeSurface(t: *Terminal) !void {
        if (t.width == t.host.width and t.height == t.host.height) return;
        try t.ctx.resizeBuffer(t.canvas, t.host.width, t.host.height);
        t.width = t.host.width;
        t.height = t.host.height;
    }
    pub fn copy(t: *Terminal, bytes: []const u8) !void {
        try t.host.copy(bytes);
    }
    pub fn setStatus(t: *Terminal, s: *const state.State) !void {
        try t.host.setStatus(@import("terminal_io.zig").report(s));
    }
    /// Positive lines move toward older entries. Zero offset follows the latest output.
    pub fn scroll(t: *Terminal, delta: i32) void {
        t.offset = @intCast(std.math.clamp(@as(i64, t.offset) + delta, 0, t.max_scroll));
    }
    pub fn wheel(t: *Terminal, x: u32, y: u32, up: bool) void {
        if (t.drawer.wheel(x, y, up)) return;
        if (t.usage.wheel(x, y, up)) return;
        t.scroll(if (up) 3 else -3);
    }
    pub fn click(t: *Terminal, x: u32, y: u32) ?view.Hit {
        if (y >= t.hits.items.len) return null;
        const target = t.hits.items[y] orelse return null;
        if (x < target.left or x >= target.right) return null;
        return switch (target.hit) {
            .prompt => |pt| .{ .prompt = .{ .x = x - target.left, .y = pt.y } },
            else => target.hit,
        };
    }

    fn modalBounds(t: *const Terminal, m: view.Modal, chat_top: u32) modal_view.Bounds {
        return modal_view.bounds(t.surface(), m, chat_top);
    }
    fn appendDetailSpans(t: *Terminal, a: Allocator, spans: *std.ArrayList(ot.context.StyledTextChunk), m: view.Modal) !void {
        try modal_view.appendDetailSpans(t.surface(), a, spans, m);
    }
    fn paint(t: *Terminal, f: view.Frame) !void {
        try t.resizeSurface();
        try t.applyTheme(f.state.theme, if (f.state.custom_theme) |def| &def.colors else f.state.theme.colors(), f.prompt);
        var scratch = std.heap.ArenaAllocator.init(t.a);
        defer scratch.deinit();
        const a = scratch.allocator();
        const ctx = t.ctx;
        try t.hits.resize(t.a, t.height);
        @memset(t.hits.items, null);
        try ctx.clearBuffer(t.canvas, t.colors.bg);
        const screen = t.surface();
        if (f.modal) |m| if (m.browser) |page| {
            try sessions.draw(screen, page, f.state, a, std.Io.Clock.real.now(t.host.io).toMilliseconds());
            try ctx.controlSession(t.host.session, .{ .cursor = .{ .style = .line, .position = .{ .x = 1, .y = 1, .visible = false } } });
            return;
        };
        const docked = f.modal != null and f.modal.?.placement == .docked;
        const show_working = (f.state.busy or f.state.pending_turn) and !docked and !f.state.side.open and t.height >= 6;
        var cursor: composer.Cursor = .{};
        if (f.state.side.open) {
            const layout = try composer.Layout.measure(screen, f, false);
            // Dock the conversation above its editor. Leave the main timeline
            // live above the pane without routing clicks into hidden decisions.
            var above = screen;
            above.height = @min(screen.height, layout.composer_y + 1);
            const side = try f.state.side.modal(f.state, a, t.entryContext(), screen.width);
            const top = try f.state.side.top(screen.width, layout.composer_y, side.details);
            try t.paintTimelineAndVars(f, a, 0, top);
            try modal_view.draw(above, side, a, top);
            var side_composer: composer.Composer = .{};
            cursor = try side_composer.draw(screen, f, a, layout);
        } else if (docked) {
            try t.paintTimelineAndVars(f, a, 0, t.modalBounds(f.modal.?, 0).y);
        } else {
            const layout = try composer.Layout.measure(screen, f, show_working);
            try t.paintTimelineAndVars(f, a, 0, layout.palette.y -| layout.transcript_gap);
            cursor = try t.composer.draw(screen, f, a, layout);
        }
        if (t.height > 1) try status.footer(screen, f, a, !show_working);
        if (f.modal) |m| try modal_view.draw(screen, m, a, 0);
        try ctx.controlSession(t.host.session, .{ .cursor = .{ .style = .line, .color = t.colors.fg_bright, .position = .{
            .x = @intCast(cursor.x),
            .y = @intCast(cursor.y),
            .visible = cursor.visible,
        } } });
    }

    fn paintTimelineAndVars(t: *Terminal, f: view.Frame, a: Allocator, chat_top: u32, room: u32) !void {
        const s = f.state;
        t.drawer.bounds = null;
        t.usage.bounds = null;
        if (!s.vars_visible) t.drawer.top = 0;
        if (!s.usage_visible) t.usage.top = 0;
        const drawer_width: u32 = if (s.vars_visible and t.width >= 100) 32 else 0;
        const usage_width: u32 = if (s.usage_visible and t.width >= 100) 34 else 0;
        const drawer_rows: u32 = if (s.vars_visible and drawer_width == 0) @intCast(@min(room, @as(u32, 9), @max(@as(u32, 3), room / 2), @max(@as(u32, 3), 2 + @as(u32, @intCast(s.panels.rows(.vars).len)) * 2))) else 0;
        const usage_rows: u32 = if (s.usage_visible and usage_width == 0) @min(room, @as(u32, 15), @max(@as(u32, 3), room / 2)) else 0;
        const right_width = drawer_width + usage_width;
        const bottom_rows = drawer_rows + usage_rows;
        try transcript.draw(t, f, a, chat_top, room -| bottom_rows, @max(1, t.width -| right_width -| 2));
        if (s.usage_visible and room != 0) {
            if (usage_width > 0) {
                try t.usage.draw(t.surface(), s, a, t.width - usage_width, chat_top, room, true);
            } else if (usage_rows > 0) {
                try t.usage.draw(t.surface(), s, a, 0, chat_top + (room -| usage_rows), usage_rows, false);
            }
        }
        if (s.vars_visible and room != 0) {
            if (drawer_width > 0) {
                try t.drawer.draw(t.surface(), s, a, t.width - drawer_width, chat_top, room, true);
            } else if (drawer_rows > 0) {
                try t.drawer.draw(t.surface(), s, a, 0, chat_top + (room -| drawer_rows), drawer_rows, false);
            }
        }
    }

    pub fn draw(t: *Terminal, f: view.Frame) !void {
        try t.paint(f);
        const ctx = t.ctx;
        while (true) {
            try ctx.drawSessionBuffer(t.host.session, t.canvas, 0, 0);
            switch (try ctx.renderSession(t.host.session, false)) {
                .skipped => try t.host.drain(),
                .failed => return error.FrameEncodingFailed,
                .pending, .presented => break,
            }
        }
        try t.host.drain();
    }
};

test "native transcript previews, mouse targets, cursor and reflow share visual coordinates" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 48, 14, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 48, .height = 14, .original = undefined, .handlers = undefined }, "");
    defer t.deinitSurface();
    var s = state.State.init(a);
    defer s.deinit();
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();
    var f: view.Frame = .{ .state = &s, .prompt = &p };

    // Centered empty state renders Ready.
    try t.paint(f);
    const canvas = try ctx.raw().getBuffer(t.canvas);
    var screen: [4096]u8 = undefined;
    const empty_screen = screen[0..try canvas.writeResolvedChars(&screen, true)];
    try std.testing.expect(std.mem.indexOf(u8, empty_screen, "Ready") != null);

    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    try output.writer.writeAll("START ");
    for (0..85) |_| try output.writer.writeAll("结果 ");
    try output.writer.writeAll("END");
    try s.entries.append(a, .{ .kind = .ptc, .code = "print(42)", .stdout = output.written(), .ok = true });
    const doc = (try ctx.raw().getTextBuffer(t.document)).buffer;
    var buf: [2048]u8 = undefined;
    s.sandbox = "unavailable";
    s.ctx_percent = 97;
    try p.editor.insert("hi");
    try t.paint(f);
    const visible = screen[0..try canvas.writeResolvedChars(&screen, true)];
    try std.testing.expect(std.mem.indexOf(u8, visible, "Ask · 3% left · !sbx") != null);
    try std.testing.expectEqual(t.colors.surface, canvas.get(5, 11).?.bg);
    try p.editor.setText("");
    const head = buf[0..doc.getPlainTextIntoBuffer(&buf)];
    try std.testing.expect(std.mem.indexOf(u8, head, "✓ python_repl print(42)") != null);
    try std.testing.expect(std.mem.indexOf(u8, head, "START") == null);
    try std.testing.expect(std.mem.indexOf(u8, head, "END") == null);
    try std.testing.expect(std.mem.indexOf(u8, head, "more rows") == null);
    try std.testing.expectEqual(@as(usize, 0), t.click(1, 0).?.entry);
    try std.testing.expect(t.click(0, 0) == null);
    try std.testing.expect(t.click(47, 0) == null);
    try std.testing.expectEqual(@as(u32, 0), t.click(5, 11).?.prompt.x);
    try std.testing.expect((try ctx.sceneGetCursorState(session)).visible);
    var disclosures: view.Disclosures = .{};
    defer disclosures.deinit(a);
    f.disclosures = &disclosures;
    try disclosures.toggle(a, s.entries.items, .{ .entry = 0 }, .steps, false);
    try t.paint(f);
    const expanded = buf[0..doc.getPlainTextIntoBuffer(&buf)];
    try std.testing.expect(std.mem.indexOf(u8, expanded, "print(42)") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded, output.written()) != null);
    s.entries.items[0].ok = null;
    disclosures.resetTools();
    try t.paint(f);
    const tail = buf[0..doc.getPlainTextIntoBuffer(&buf)];
    try std.testing.expect(std.mem.indexOf(u8, tail, "START") == null);
    try std.testing.expect(std.mem.indexOf(u8, tail, "END") != null);

    // Completed shell entry still shows head-truncated preview by default.
    s.entries.items[0].ok = true;
    try s.entries.append(a, .{
        .kind = .shell,
        .command = "echo hi",
        .stdout = "START\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\nEND",
        .exit_code = 0,
        .ok = true,
    });
    try t.paint(f);
    const sh_head = buf[0..doc.getPlainTextIntoBuffer(&buf)];
    try std.testing.expect(std.mem.indexOf(u8, sh_head, "START") != null);
    try std.testing.expect(std.mem.indexOf(u8, sh_head, "END") == null);
    try std.testing.expect(std.mem.indexOf(u8, sh_head, "more rows") != null);

    f.modal = .{ .title = "Choose", .rows = &.{ "first", "second" }, .selected = 1 };
    try t.paint(f);
    try std.testing.expect(!(try ctx.sceneGetCursorState(session)).visible);
    try std.testing.expect(t.click(2, 3) == null);
    try std.testing.expectEqual(@as(usize, 0), t.click(3, 3).?.modal);
    try std.testing.expectEqual(@as(usize, 1), t.click(44, 4).?.modal);
    try std.testing.expect(t.click(45, 4) == null);

    f.modal = null;
    s.entries.clearRetainingCapacity();
    s.attachment_generation += 1;
    for (0..20) |_| try s.notice(output.written());
    try t.paint(f);
    try std.testing.expectEqual(0, t.offset);
    t.scroll(18);
    try t.paint(f);
    try std.testing.expectEqual(18, t.offset);
    const native = (try ctx.raw().getTextBufferView(t.viewport)).view;
    const row = native.getVirtualLines()[0].source_line;
    const col = native.getVirtualLines()[0].source_col_start;
    try s.notice("new streaming output");
    try t.paint(f);
    try std.testing.expectEqual(row, native.getVirtualLines()[0].source_line);
    try std.testing.expectEqual(col, native.getVirtualLines()[0].source_col_start);
    t.host.width = 33;
    try ctx.resizeSessionRenderer(session, t.host.width, t.host.height);
    try t.paint(f);
    try std.testing.expectEqual(t.host.width, t.width);
    try std.testing.expectEqual(native.findVisualLineIndex(@intCast(row), col), t.max_scroll - t.offset);
    try std.testing.expectEqual(row, native.getVirtualLines()[0].source_line);
    t.scroll(std.math.maxInt(i32));
    try t.paint(f);
    try std.testing.expectEqual(t.max_scroll, t.offset);
    try std.testing.expectEqual(0, native.getVirtualLines()[0].source_line);
    t.scroll(std.math.minInt(i32));
    try t.paint(f);
    try std.testing.expectEqual(0, t.offset);
    t.host.width = 1;
    t.host.height = 1;
    try ctx.resizeSessionRenderer(session, 1, 1);
    try t.paint(f);
    try std.testing.expectEqual(t.host.height, t.height);
    try std.testing.expect(!(try ctx.sceneGetCursorState(session)).visible);
}

test "docked modal preserves conversation above and split diff colors both sides" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 80, 20, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 80, .height = 20, .original = undefined, .handlers = undefined }, "");
    defer t.deinitSurface();
    var s = state.State.init(a);
    defer s.deinit();
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();
    try s.entries.append(a, .{ .kind = .user, .text = "visible-above-dock" });
    const f: view.Frame = .{
        .state = &s,
        .prompt = &p,
        .modal = .{
            .title = "Approval · edit.replace demo.zig [1/1]",
            .placement = .docked,
            .tone = .amber,
            .split_diff = true,
            .details = "-old-line │ +new-line",
            .rows = &.{"1. 允许本次修改"},
        },
    };
    try t.paint(f);
    const canvas = try ctx.raw().getBuffer(t.canvas);
    var screen: [8192]u8 = undefined;
    const visible = screen[0..try canvas.writeResolvedChars(&screen, true)];
    try std.testing.expect(std.mem.indexOf(u8, visible, "visible-above-dock") != null);
    try std.testing.expect(std.mem.indexOf(u8, visible, "Approval") != null);

    // Wide (>= 90) status bar renders the 5-cell progress bar cleanly without overflow.
    t.host.width = 120;
    t.host.height = 36;
    try ctx.resizeSessionRenderer(session, 120, 36);
    s.ctx_percent = 0;
    s.cache_reported = true;
    s.total_input_tokens = 1000;
    s.total_cache_read_tokens = 920;
    s.subagent_model = "claude-haiku-4-5";
    try t.paint(f);
    var wide_screen: [16384]u8 = undefined;
    const wide_visible = wide_screen[0..try canvas.writeResolvedChars(&wide_screen, true)];
    try std.testing.expect(std.mem.indexOf(u8, wide_visible, "Context 100% left") != null);
    try std.testing.expect(std.mem.indexOf(u8, wide_visible, "Cache 92%") != null);
    try std.testing.expect(std.mem.indexOf(u8, wide_visible, "sub:claude-haiku-4-5") != null);

    var spans: std.ArrayList(ot.context.StyledTextChunk) = .empty;
    defer spans.deinit(a);
    try t.appendDetailSpans(a, &spans, f.modal.?);
    try std.testing.expectEqual(@as(usize, 3), spans.items.len);
    try std.testing.expectEqual(t.colors.red, spans.items[0].foreground.?);
    try std.testing.expectEqual(t.colors.border_dim, spans.items[1].foreground.?);
    try std.testing.expectEqual(t.colors.green, spans.items[2].foreground.?);
}

test "modal hit rows stay inside the visible box on small terminals" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 48, 14, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 48, .height = 14, .original = undefined, .handlers = undefined }, "");
    defer t.deinitSurface();
    var s = state.State.init(a);
    defer s.deinit();
    try s.entries.append(a, .{ .kind = .user, .text = "conversation behind the modal" });
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();
    var scroll: usize = 0;
    const base: view.Modal = .{
        .title = "Models",
        .rows = &.{ "alpha", "beta", "gamma" },
        .selected = 1,
        .details = "detail-one\ndetail-two",
        .rows_first = true,
        .toggle_details = true,
        .scroll = &scroll,
    };
    var f: view.Frame = .{ .state = &s, .prompt = &p, .modal = base };

    // A box that only fits title/detail borders must not claim (or crash on)
    // rows that are clipped away, whatever its placement, and the whole box
    // must stay on the canvas.
    var height: u32 = 1;
    while (height <= 8) : (height += 1) {
        t.host.width = 48;
        t.host.height = height;
        try ctx.resizeSessionRenderer(session, 48, height);
        for ([_]view.ModalPlacement{ .centered, .docked, .main_pane }) |placement| {
            const m = base;
            f.modal = m;
            f.modal.?.placement = placement;
            try t.paint(f);
            try std.testing.expectEqual(@as(usize, t.height), t.hits.items.len);
            const b = t.modalBounds(f.modal.?, 0);
            if (b.h == 0) {
                for (t.hits.items) |hit| try std.testing.expect(hit == null);
                continue;
            }
            try std.testing.expect(b.y + b.h <= t.height);
            for (t.hits.items, 0..) |hit, y| {
                const target = hit orelse continue;
                switch (target.hit) {
                    .modal, .modal_details => {
                        try std.testing.expect(y >= b.y and y < b.y + b.h);
                        try std.testing.expect(target.left >= b.x);
                        try std.testing.expect(target.right <= b.x + b.w);
                    },
                    else => {},
                }
            }
        }
    }

    // Room for a full box: the first visible row keeps its clickable coordinates.
    f.modal = base;
    t.host.width = 80;
    t.host.height = 24;
    try ctx.resizeSessionRenderer(session, 80, 24);
    try t.paint(f);
    const b = t.modalBounds(f.modal.?, 0);
    try std.testing.expect(b.h >= 3);
    const first_row = b.y + 1;
    try std.testing.expectEqual(@as(usize, 0), t.click(b.x + 1, first_row).?.modal);
    try std.testing.expect(t.click(b.x + 1, b.y).? == .modal_details);
    try std.testing.expect(t.click(b.x + 1, b.y + b.h) == null);
}

test "busy status appears only once across live status row and footer and becomes idle" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 100, 24, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 100, .height = 24, .original = undefined, .handlers = undefined }, "");
    defer t.deinitSurface();
    var s = state.State.init(a);
    defer s.deinit();
    s.connection = .connected;
    s.model = "bytedance/gpt-6-astra-long-model";
    s.workspace = "/Users/tester/very/long/workspace/path";
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();
    var f: view.Frame = .{ .state = &s, .prompt = &p };
    const canvas = try ctx.raw().getBuffer(t.canvas);
    var screen: [16384]u8 = undefined;
    for ([_][2]u32{ .{ 100, 24 }, .{ 48, 14 }, .{ 48, 5 } }) |size| {
        t.host.width = size[0];
        t.host.height = size[1];
        try ctx.resizeSessionRenderer(session, size[0], size[1]);
        for ([_]?view.Modal{ null, .{ .title = "Approval", .placement = .docked, .rows = &.{"Allow once"} } }) |modal| {
            f.modal = modal;
            for ([_]bool{ true, false }) |busy| {
                s.busy = busy;
                try t.paint(f);
                const visible = screen[0..try canvas.writeResolvedChars(&screen, true)];
                const count = std.mem.count(u8, visible, "Working") + std.mem.count(u8, visible, "working");
                try std.testing.expectEqual(@as(usize, @intFromBool(busy)), count);
                if (busy) {
                    const trimmed = std.mem.trimEnd(u8, visible, " \n");
                    const footer_start = if (std.mem.lastIndexOfScalar(u8, trimmed, '\n')) |i| i + 1 else 0;
                    const expect_footer = modal != null or size[1] < 6;
                    if (expect_footer) {
                        try std.testing.expect(std.mem.indexOf(u8, trimmed[footer_start..], "working") != null);
                    } else {
                        try std.testing.expect(std.mem.indexOf(u8, trimmed[footer_start..], "working") == null);
                        try std.testing.expect(std.mem.indexOf(u8, trimmed[0..footer_start], "Working") != null);
                        try std.testing.expect(std.mem.indexOf(u8, trimmed[0..footer_start], "esc") != null);
                    }
                }
            }
        }
    }
}

test "transcript prefix cache reuses settled entries across spinner ticks and streaming deltas" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 80, 24, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 80, .height = 24, .original = undefined, .handlers = undefined }, "");
    defer t.deinitSurface();
    var s = state.State.init(a);
    defer s.deinit();
    try s.entries.append(a, .{ .kind = .user, .text = "run tools" });
    try s.entries.append(a, .{ .kind = .thinking, .text = "reasoning", .complete = true });
    try s.entries.append(a, .{ .kind = .ptc, .code = "print(1)", .ok = true, .stdout = "1\n" });
    try s.entries.append(a, .{ .kind = .assistant, .text = "first part", .complete = true });
    try s.entries.append(a, .{ .kind = .shell, .command = "sleep 1" });
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();

    // Frame 1 populates settled prefix [user, thinking+ptc, assistant] (4 entries).
    try t.paint(.{ .state = &s, .prompt = &p, .spinner_frame = 0 });
    try std.testing.expectEqual(@as(usize, 4), t.prefix.count);
    const cached_bytes_before = t.prefix.text.items.len;

    // Frame 2: spinner tick only updates the trailing running shell, keeping prefix untouched.
    try t.paint(.{ .state = &s, .prompt = &p, .spinner_frame = 1 });
    try std.testing.expectEqual(@as(usize, 4), t.prefix.count);
    try std.testing.expectEqual(cached_bytes_before, t.prefix.text.items.len);

    // Frame 3: shell finishes and a streaming assistant reply starts.
    s.entries.items[4].exit_code = 0;
    s.entries.items[4].ok = true;
    try s.entries.append(a, .{ .kind = .assistant, .text = "streaming", .complete = false });
    s.transcript_revision += 1;
    try t.paint(.{ .state = &s, .prompt = &p, .spinner_frame = 2 });
    try std.testing.expectEqual(@as(usize, 5), t.prefix.count);

    // Compare rendered document text and hit owners against a fresh full render.
    var fresh = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 80, .height = 24, .original = undefined, .handlers = undefined }, "");
    defer fresh.deinitSurface();
    var fa = std.heap.ArenaAllocator.init(a);
    defer fa.deinit();
    var c_inc: Content = .{ .a = fa.allocator() };
    try c_inc.text.appendSlice(fa.allocator(), t.prefix.text.items);
    try c_inc.owners.appendSlice(fa.allocator(), t.prefix.owners.items);
    try c_inc.renderRange(&t, .{ .state = &s, .prompt = &p, .spinner_frame = 2 }, 78, t.prefix.count, s.entries.items.len, false);
    var c_full: Content = .{ .a = fa.allocator() };
    try fresh.replies.appendNTimes(a, null, s.entries.items.len);
    try c_full.transcript(&fresh, .{ .state = &s, .prompt = &p, .spinner_frame = 2 }, 78);
    try std.testing.expectEqualStrings(c_full.text.items, c_inc.text.items);
    try std.testing.expectEqualSlices(view.Hit, c_full.owners.items, c_inc.owners.items);
}

test "top header is removed and brand, workspace, model move into footer" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 120, 16, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 120, .height = 16, .original = undefined, .handlers = undefined }, "/Users/tester");
    defer t.deinitSurface();
    var s = state.State.init(a);
    defer s.deinit();
    s.workspace = "/Users/tester/codes/zig-agent";
    _ = try s.applyLine("{\"type\":\"config.snapshot\",\"payload\":{\"model\":\"bytedance/gpt-6-astra\",\"reasoning_effort\":\"high\"}}");
    try s.entries.append(a, .{ .kind = .user, .text = "first-row-message" });
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();
    try t.paint(.{ .state = &s, .prompt = &p });
    const canvas = try ctx.raw().getBuffer(t.canvas);
    var screen: [16384]u8 = undefined;
    const visible = std.mem.trimEnd(u8, screen[0..try canvas.writeResolvedChars(&screen, true)], " \n");
    const first_nl = std.mem.indexOfScalar(u8, visible, '\n') orelse visible.len;
    const top_row = visible[0..first_nl];
    const last_nl = std.mem.lastIndexOfScalar(u8, visible, '\n');
    const footer_row = if (last_nl) |i| visible[i + 1 ..] else visible;

    try std.testing.expect(std.mem.indexOf(u8, top_row, "gpt-6-astra") == null);
    try std.testing.expect(std.mem.indexOf(u8, top_row, "first-row-message") != null);

    try std.testing.expect(std.mem.indexOf(u8, footer_row, "gpt-6-astra high") != null);
    try std.testing.expect(std.mem.indexOf(u8, footer_row, "~/codes/zig-agent") != null);
    try std.testing.expect(std.mem.indexOf(u8, footer_row, "Ask ⇧Tab") != null);
    try std.testing.expect(std.mem.indexOf(u8, footer_row, "Context 100% left") != null);
    try std.testing.expect(std.mem.indexOf(u8, footer_row, "? 帮助") != null);
}

test "streaming thinking renders live tail preview and settles into folded thought" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 80, 20, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 80, .height = 20, .original = undefined, .handlers = undefined }, "");
    defer t.deinitSurface();
    var s = state.State.init(a);
    defer s.deinit();
    try s.entries.append(a, .{ .kind = .thinking, .text = "\n\nline 1\nline 2\nline 3\nline 4\nline 5\nline 6", .complete = false });
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();

    try t.paint(.{ .state = &s, .prompt = &p, .spinner_frame = 0 });
    const doc = (try ctx.raw().getTextBuffer(t.document)).buffer;
    var buf: [4096]u8 = undefined;
    const streaming_text = buf[0..doc.getPlainTextIntoBuffer(&buf)];
    try std.testing.expect(std.mem.indexOf(u8, streaming_text, "Thinking (ctrl+t)") != null);
    try std.testing.expect(std.mem.indexOf(u8, streaming_text, "line 6") != null);
    try std.testing.expect(std.mem.indexOf(u8, streaming_text, "line 1") == null);

    s.entries.items[0].complete = true;
    s.transcript_revision += 1;
    try t.paint(.{ .state = &s, .prompt = &p, .spinner_frame = 1 });
    const folded_text = buf[0..doc.getPlainTextIntoBuffer(&buf)];
    try std.testing.expect(std.mem.indexOf(u8, folded_text, "▸ Thought · line 1 (ctrl+t)") != null);

    try t.paint(.{ .state = &s, .prompt = &p, .thinking_expanded = true });
    const expanded_text = buf[0..doc.getPlainTextIntoBuffer(&buf)];
    try std.testing.expect(std.mem.indexOf(u8, expanded_text, "▾ Thought (ctrl+t)") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded_text, "line 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded_text, "line 6") != null);
}

test "live status row reflects active phase and turn.outcome renders worked summary" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 80, 20, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 80, .height = 20, .original = undefined, .handlers = undefined }, "");
    defer t.deinitSurface();
    var s = state.State.init(a);
    defer s.deinit();
    s.connection = .connected;
    s.busy = true;
    try s.entries.append(a, .{ .kind = .user, .text = "inspect repo" });
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();
    const canvas = try ctx.raw().getBuffer(t.canvas);
    var screen: [16384]u8 = undefined;

    try t.paint(.{ .state = &s, .prompt = &p, .busy_elapsed_s = 12 });
    try std.testing.expect(std.mem.indexOf(u8, screen[0..try canvas.writeResolvedChars(&screen, true)], "Working (12s · esc to interrupt)") != null);

    try s.entries.append(a, .{ .kind = .thinking, .text = "checking", .complete = false });
    try t.paint(.{ .state = &s, .prompt = &p, .busy_elapsed_s = 125 });
    try std.testing.expect(std.mem.indexOf(u8, screen[0..try canvas.writeResolvedChars(&screen, true)], "Thinking (2m 5s · esc to interrupt)") != null);

    s.entries.items[1].complete = true;
    try s.entries.append(a, .{ .kind = .ptc, .code = "fs.list('.')" });
    try t.paint(.{ .state = &s, .prompt = &p, .busy_elapsed_s = 3 });
    try std.testing.expect(std.mem.indexOf(u8, screen[0..try canvas.writeResolvedChars(&screen, true)], "Running Python · fs.list('.') (3s · esc to interrupt)") != null);

    s.entries.items[2].ok = true;
    try s.entries.append(a, .{ .kind = .assistant, .text = "Done.", .complete = false });
    try t.paint(.{ .state = &s, .prompt = &p, .busy_elapsed_s = 4 });
    try std.testing.expect(std.mem.indexOf(u8, screen[0..try canvas.writeResolvedChars(&screen, true)], "Responding (4s · esc to interrupt)") != null);

    _ = try s.applyLine("{\"type\":\"approval.request\",\"payload\":{\"call_id\":\"c1\",\"kind\":\"sh.run\",\"command\":\"ls\"}}");
    try t.paint(.{ .state = &s, .prompt = &p, .busy_elapsed_s = 4 });
    const approval_screen = screen[0..try canvas.writeResolvedChars(&screen, true)];
    try std.testing.expect(std.mem.indexOf(u8, approval_screen, "Waiting for approval (4s · esc to interrupt)") != null);
    try t.paint(.{ .state = &s, .prompt = &p, .busy_elapsed_s = 4, .modal = .{ .title = "Approval", .placement = .docked, .rows = &.{"Allow once"} } });
    const docked_approval_screen = screen[0..try canvas.writeResolvedChars(&screen, true)];
    try std.testing.expect(std.mem.indexOf(u8, docked_approval_screen, "working") != null);
    _ = try s.applyLine("{\"type\":\"approval.resolved\",\"payload\":{\"call_id\":\"c1\"}}");

    s.entries.items[3].complete = true;
    s.busy = false;
    _ = try s.applyLine("{\"type\":\"turn.outcome\",\"payload\":{\"duration_ms\":4200,\"model_steps\":2}}");
    try t.paint(.{ .state = &s, .prompt = &p });
    const done_screen = screen[0..try canvas.writeResolvedChars(&screen, true)];
    try std.testing.expect(std.mem.indexOf(u8, done_screen, "Worked for") == null);
    try std.testing.expect(std.mem.indexOf(u8, done_screen, "✓ fs.list") != null);
}

test "single-step Python renders one clickable command line and expands on click" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 44, 16, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 44, .height = 16, .original = undefined, .handlers = undefined }, "");
    defer t.deinitSurface();
    var s = state.State.init(a);
    defer s.deinit();
    try s.entries.append(a, .{
        .kind = .ptc,
        .code = "fs.list('.')\nfs.read('README.md', start_line=1, end_line=150)",
        .stdout = "row 1\nrow 2\nrow 3\nrow 4\nrow 5\nrow 6",
        .ok = true,
        .duration_ms = 160,
        .truncated = true,
    });
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();
    var disclosures: view.Disclosures = .{};
    defer disclosures.deinit(a);
    const f: view.Frame = .{ .state = &s, .prompt = &p, .disclosures = &disclosures };

    try t.paint(f);
    const doc = (try ctx.raw().getTextBuffer(t.document)).buffer;
    const native = (try ctx.raw().getTextBufferView(t.viewport)).view;
    var buf: [2048]u8 = undefined;
    const collapsed = buf[0..doc.getPlainTextIntoBuffer(&buf)];
    try std.testing.expectEqual(@as(u32, 2), native.getVirtualLineCount()); // 1 line + trailing newline
    try std.testing.expect(std.mem.indexOf(u8, collapsed, "steps · 1") == null);
    try std.testing.expect(std.mem.indexOf(u8, collapsed, "✓ python_repl fs.list(") != null);
    try std.testing.expect(std.mem.indexOf(u8, collapsed, "160ms") != null);
    try std.testing.expect(std.mem.indexOf(u8, collapsed, "row 1") == null);
    try std.testing.expect(std.mem.indexOf(u8, collapsed, "[output truncated]") == null);

    const hit = t.click(2, 0).?;
    try std.testing.expectEqual(@as(usize, 0), hit.entry);
    try disclosures.toggle(a, s.entries.items, hit, f.steps, f.thinking_expanded);
    try t.paint(f);
    const expanded = buf[0..doc.getPlainTextIntoBuffer(&buf)];
    try std.testing.expect(std.mem.indexOf(u8, expanded, "start_line=1, end_line=150") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded, "row 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded, "row 6") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded, "[output truncated]") != null);
}

test "terminal settings reload rebinds a selected theme, editor and cached transcript across attachments" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    try tmp.dir.createDirPath(io, ".pylon/themes");
    const path = ".pylon/themes/sky.json";
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data =
        \\{"colors":{"bg":"#112233"}}
    });
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const paths = @import("../shared/paths.zig").Paths{ .workspace = root, .home = root, .binary = "", .socket = "", .python = "", .environ_map = &env };
    var settings = @import("terminal_settings.zig").Settings.init(a);
    defer settings.deinit();
    var s = state.State.init(a);
    defer s.deinit();
    try settings.startup(&s, io, paths);
    try s.submit("/theme sky");
    _ = try s.applyLine(
        \\{"type":"session.attached","payload":{"session_id":"other"}}
    );
    const ctx = try ot.Context.init(a, io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 80, 24, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = io, .ctx = ctx, .session = session, .width = 80, .height = 24, .original = undefined, .handlers = undefined }, "");
    defer t.deinitSurface();
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();
    const frame: view.Frame = .{ .state = &s, .prompt = &p };
    try s.entries.append(a, .{ .kind = .assistant, .text = "unchanged **reply**", .complete = true });
    try s.notice("settled");
    try t.paint(frame);
    try std.testing.expectEqualDeep(ot.rgbColor(17, 34, 51, 255), t.colors.bg);
    try std.testing.expect(t.replies.items[0].?.colors == t.colors);

    s.connection = .connected;
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data =
        \\{"colors":{"bg":"#445566"}}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = ".pylon/keybindings.json", .data =
        \\{"tui.input.submit":"ctrl+y","tui.editor.cursorLeft":"ctrl+x"}
    });
    try s.submit("/reload");
    try std.testing.expect(std.mem.find(u8, s.outbound.items, "workspace.reload") != null);
    try std.testing.expect(!s.reload_terminal);
    _ = try s.applyLine(
        \\{"type":"workspace.reloaded","session_id":"other","payload":{"ok":true}}
    );
    try std.testing.expect(s.reload_terminal);
    try settings.reload(&s, io, paths, &t);
    try std.testing.expect(t.replies.items[0].?.colors == null);
    try t.paint(frame);
    try std.testing.expectEqualDeep(ot.rgbColor(68, 85, 102, 255), t.colors.bg);
    try std.testing.expect(t.replies.items[0].?.colors == t.colors);
    const context: prompt.Context = .{ .keys = &s.keybindings };
    try p.setText("ab");
    _ = try p.key(.{ .name = "x", .ctrl = true }, context);
    _ = try p.key(.{ .text = "!" }, context);
    try std.testing.expectEqualStrings("a!b", p.text());
    try std.testing.expectEqual(prompt.Action.unhandled, try p.key(.{ .name = "enter" }, context));
    try std.testing.expectEqual(prompt.Action.submit, try p.key(.{ .name = "y", .ctrl = true }, context));

    try s.submit("/theme light");
    try env.put("PYLON_NO_THEMES", "1");
    try settings.reload(&s, io, paths, &t);
    try t.paint(frame);
    try std.testing.expect(s.custom_theme == null and s.themes.len == 0 and t.theme == .light);
}

test "collapsed thoughts fit one line in dim, work steps tighten spacing, and footer prioritizes critical state" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 100, 18, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 100, .height = 18, .original = undefined, .handlers = undefined }, "");
    defer t.deinitSurface();
    var s = state.State.init(a);
    defer s.deinit();
    s.connection = .connected;
    s.model = "deepseek-v4";
    s.ctx_percent = 10; // 90% left -> dim
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();

    // 1. Long single-paragraph collapsed thought stays on 1 visual line and uses dim color.
    try s.entries.append(a, .{
        .kind = .thinking,
        .text = "The user asks something very long that would normally wrap across multiple lines in an eighty-column terminal if not truncated properly.",
        .complete = true,
    });
    try t.paint(.{ .state = &s, .prompt = &p });
    const native = (try ctx.raw().getTextBufferView(t.viewport)).view;
    try std.testing.expectEqual(@as(u32, 2), native.getVirtualLineCount());
    const canvas = try ctx.raw().getBuffer(t.canvas);
    try std.testing.expectEqual(t.colors.dim, canvas.get(1, 0).?.fg);

    // Footer with healthy context (>30% left) dims Context & Standard and omits py 0v.
    var screen_buf: [16384]u8 = undefined;
    const wide1 = screen_buf[0..try canvas.writeResolvedChars(&screen_buf, true)];
    try std.testing.expect(std.mem.indexOf(u8, wide1, "py 0v") == null);
    const last_nl1 = std.mem.lastIndexOfScalar(u8, std.mem.trimEnd(u8, wide1, " \n"), '\n').?;
    const footer1 = wide1[last_nl1 + 1 ..];
    const ctx_col1: u32 = @intCast(std.mem.indexOf(u8, footer1, "Context 90% left").?);
    const std_col1: u32 = @intCast(std.mem.indexOf(u8, footer1, "Standard").?);
    try std.testing.expectEqual(t.colors.dim, canvas.get(ctx_col1, t.height - 1).?.fg);
    try std.testing.expectEqual(t.colors.dim, canvas.get(std_col1, t.height - 1).?.fg);

    // Low context (<= 15% left) renders in bold red.
    s.ctx_percent = 90; // 10% left
    try t.paint(.{ .state = &s, .prompt = &p });
    const wide2 = screen_buf[0..try canvas.writeResolvedChars(&screen_buf, true)];
    const last_nl2 = std.mem.lastIndexOfScalar(u8, std.mem.trimEnd(u8, wide2, " \n"), '\n').?;
    const footer2 = wide2[last_nl2 + 1 ..];
    const ctx_col2: u32 = @intCast(std.mem.indexOf(u8, footer2, "Context 10% left").?);
    try std.testing.expectEqual(t.colors.red, canvas.get(ctx_col2, t.height - 1).?.fg);
    try std.testing.expect((canvas.get(ctx_col2, t.height - 1).?.attributes & ot.TextAttributes.BOLD) != 0);

    // 2. Tight spacing between compact thought & completed ptc, blank line before user/assistant,
    // and completed ptc uses muted fg while running ptc uses fg_bright.
    s.entries.clearRetainingCapacity();
    s.attachment_generation += 1;
    try s.entries.append(a, .{ .kind = .user, .text = "inspect" });
    try s.entries.append(a, .{ .kind = .thinking, .text = "checking", .complete = true });
    try s.entries.append(a, .{ .kind = .ptc, .code = "fs.list('.')", .ok = true, .duration_ms = 5 });
    try s.entries.append(a, .{ .kind = .thinking, .text = "next", .complete = true });
    try s.entries.append(a, .{ .kind = .ptc, .code = "fs.read('a')" }); // running
    try t.paint(.{ .state = &s, .prompt = &p });
    const doc = (try ctx.raw().getTextBuffer(t.document)).buffer;
    var doc_buf: [4096]u8 = undefined;
    const plain = doc_buf[0..doc.getPlainTextIntoBuffer(&doc_buf)];
    try std.testing.expect(std.mem.indexOf(u8, plain, "› inspect") != null and std.mem.indexOf(u8, plain, "\n\n▸ Thought · checking (ctrl+t)\n\n  ✓ fs.list .") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "5ms\n\n▸ Thought · next (ctrl+t)\n\n  ") != null);

    // User message rows use the user_bg band across the transcript width.
    try std.testing.expectEqual(t.colors.user_bg, canvas.get(2, 0).?.bg);

    // Verify completed ptc uses fg for its tool label while running ptc uses fg_bright.
    const ptc_done_y: u32 = 4; // row 0: user, 1: blank, 2: thought, 3: blank, 4: done ptc
    const ptc_run_y: u32 = 8; // row 5: blank, 6: thought, 7: blank, 8: running ptc
    try std.testing.expectEqual(t.colors.fg, canvas.get(5, ptc_done_y).?.fg);
    try std.testing.expectEqual(t.colors.fg_bright, canvas.get(5, ptc_run_y).?.fg);

    // Verify PrefixCache matches fresh full render.
    var fresh = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 100, .height = 18, .original = undefined, .handlers = undefined }, "");
    defer fresh.deinitSurface();
    var fa = std.heap.ArenaAllocator.init(a);
    defer fa.deinit();
    var c_inc: Content = .{ .a = fa.allocator() };
    try c_inc.text.appendSlice(fa.allocator(), t.prefix.text.items);
    if (!t.prefix.has_trailing_sep and t.prefix.count < s.entries.items.len and Content.needsSeparatorBetween(.{ .state = &s, .prompt = &p }, t.prefix.count - 1, t.prefix.count)) {
        try c_inc.line("", t.colors.fg, false, t.prefix.count - 1);
    }
    try c_inc.renderRange(&t, .{ .state = &s, .prompt = &p }, 98, t.prefix.count, s.entries.items.len, false);
    var c_full: Content = .{ .a = fa.allocator() };
    try fresh.replies.appendNTimes(a, null, s.entries.items.len);
    try c_full.transcript(&fresh, .{ .state = &s, .prompt = &p }, 98);
    try std.testing.expectEqualStrings(c_full.text.items, c_inc.text.items);
}

test "usage workbench panel renders context breakdown, session totals and honest unknowns" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    try ctx.attachSessionRenderer(session, 120, 30, .{ .remote_mode = .remote, .forwarded_env = &.{} });
    var t = try Terminal.initSurface(a, .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 120, .height = 30, .original = undefined, .handlers = undefined }, "");
    defer t.deinitSurface();
    var s = state.State.init(a);
    defer s.deinit();
    s.connection = .connected;
    s.model = "gpt-5.4";
    s.ctx_percent = 62;
    s.total_input_tokens = 94_800;
    s.total_output_tokens = 1_800;
    s.total_cache_read_tokens = 31_400;
    s.cache_reported = true;
    s.context_breakdown = .{ .system_tokens = 8_200, .tools_tokens = 3_100, .messages_tokens = 67_700 };
    s.session_cost_usd = 0.34;
    s.recordContext(79_000, 128_000);
    s.usage_visible = true;
    try s.entries.append(a, .{ .kind = .user, .text = "hello" });
    var p = try prompt.Prompt.init(a, ctx);
    defer p.deinit();
    try t.paint(.{ .state = &s, .prompt = &p });
    const canvas = try ctx.raw().getBuffer(t.canvas);
    var screen: [32768]u8 = undefined;
    const visible = screen[0..try canvas.writeResolvedChars(&screen, true)];
    for ([_][]const u8{
        "Usage",
        "CONTEXT",
        "79k / 128k",
        "62%",
        "system + instructions",
        "8.2k",
        "tools / skills / mcp",
        "3.1k",
        "messages",
        "67.7k",
        "SESSION",
        "cost",
        "$0.34",
        "tokens in / out",
        "94.8k / 1.8k",
        "cached",
        "31.4k",
        "src: llm.usage",
    }) |part| try std.testing.expect(std.mem.indexOf(u8, visible, part) != null);

    // Unknown breakdown/totals never fabricate values.
    s.usage_visible = true;
    s.context_breakdown = null;
    s.session_cost_usd = null;
    s.ctx_percent = 0;
    s.context_tokens = 0;
    s.context_limit_tokens = 0;
    s.total_input_tokens = 0;
    s.total_output_tokens = 0;
    s.total_cache_read_tokens = 0;
    s.cache_reported = false;
    s.usage_history_len = 0;
    s.transcript_revision += 1;
    try t.paint(.{ .state = &s, .prompt = &p });
    const empty_view = screen[0..try canvas.writeResolvedChars(&screen, true)];
    try std.testing.expect(std.mem.indexOf(u8, empty_view, "$0.00") == null);
    try std.testing.expect(std.mem.indexOf(u8, empty_view, "—") != null);
}
