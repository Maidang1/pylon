const std = @import("std");
const view = @import("view.zig");
const editing = @import("prompt.zig");
const protocol = @import("state/state.zig");
const Client = @import("client.zig").Client;
const Terminal = @import("terminal.zig").Terminal;
const Paths = @import("daemon.zig").Paths;
const Panels = @import("panel_ui.zig").Panels;
const Allocator = std.mem.Allocator;

// OpenTUI's image, video, audio and clipboard modules use the root I/O instance.
var native_io: std.Io.Threaded = .init_single_threaded;
pub const io = native_io.io();

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.next();
    const resume_id: ?[]const u8 = if (args.next()) |flag| blk: {
        if (!std.mem.eql(u8, flag, "--session")) return error.ExpectedSessionOption;
        const id = args.next() orelse return error.ExpectedSessionId;
        if (id.len == 0 or args.next() != null) return error.ExpectedSessionId;
        break :blk id;
    } else null;
    const Theme = @import("theme.zig").Theme;
    const theme = if (init.environ_map.get("PYLON_THEME")) |name|
        std.meta.stringToEnum(Theme, name) orelse {
            std.log.err("PYLON_THEME must be dark or light.", .{});
            std.process.exit(1);
        }
    else
        .dark;
    const allocator = init.gpa;
    var startup = std.heap.ArenaAllocator.init(allocator);
    defer startup.deinit();
    const paths = try Paths.init(startup.allocator(), init.io, init.environ_map);
    try paths.stopStale(startup.allocator(), init.io);
    var state = protocol.State.init(allocator);
    defer state.deinit();
    state.workspace = try state.str(paths.workspace);
    state.theme = theme;
    state.web_search = std.mem.eql(u8, init.environ_map.get("PYLON_WEB_SEARCH") orelse "", "1");
    state.version = init.environ_map.get("PYLON_VERSION") orelse "dev";
    state.changelog = init.environ_map.get("PYLON_CHANGELOG") orelse "";
    var terminal = try Terminal.init(allocator, init.io, init.environ_map);
    defer terminal.deinit();
    var prompt = try editing.Prompt.init(allocator, terminal.ctx);
    defer prompt.deinit();
    var panels = Panels.init(allocator);
    defer panels.deinit();
    var approvals = Panels.init(allocator);
    defer approvals.deinit();
    var tasks = Panels.init(allocator);
    defer tasks.deinit();
    var client = Client.init(allocator, init.io);
    defer client.deinit();
    var app: App = .{ .io = init.io, .state = &state, .prompt = &prompt, .panels = &panels, .approvals = &approvals, .tasks = &tasks, .term = &terminal, .file_arena = .init(allocator) };
    defer app.file_arena.deinit();
    defer app.disclosures.deinit(allocator);

    var frame = std.heap.ArenaAllocator.init(allocator);
    defer frame.deinit();
    const clock = std.Io.Clock.awake;
    var retry = clock.now(init.io);
    var started_daemon = false;
    var dirty = true;
    var generation = state.attachment_generation;
    var timeline_generation = state.timeline_generation;
    var spinner_frame: usize = 0;
    var next_spin = clock.now(init.io).addDuration(.fromMilliseconds(100));
    var busy_started: ?std.Io.Timestamp = null;
    while (!state.want_detach) {
        _ = frame.reset(.retain_capacity);
        const a = frame.allocator();
        const now = clock.now(init.io);
        if (hasActiveSpinner(&state) and now.compare(.gte, next_spin)) {
            spinner_frame +%= 1;
            next_spin = now.addDuration(.fromMilliseconds(100));
            dirty = true;
        }
        if (client.stream == null and now.compare(.gte, retry)) {
            client.connect(paths.socket, paths.workspace, resume_id, &state) catch |err| {
                if (!started_daemon) {
                    started_daemon = true;
                    paths.spawn(init.io) catch |spawn_err| try state.noticeFmt("Cannot start pylond: {s} ({s})", .{ @errorName(spawn_err), @errorName(err) });
                    dirty = true;
                }
            };
            retry = now.addDuration(.fromMilliseconds(500));
            if (client.stream != null) {
                started_daemon = false;
                dirty = true;
            }
        }
        if (client.stream != null) {
            const changed = client.pump(&state) catch |err| blk: {
                try state.noticeFmt("Lost connection to pylond ({s}). Reconnecting…", .{@errorName(err)});
                retry = now.addDuration(.fromMilliseconds(250));
                break :blk true;
            };
            dirty = dirty or changed;
        }
        try terminal.setStatus(state.terminal_status);
        if (generation != state.attachment_generation or timeline_generation != state.timeline_generation) {
            timeline_generation = state.timeline_generation;
            app.disclosures.resetTools();
            app.disclosures.resetThoughts();
        }
        if (generation != state.attachment_generation) {
            generation = state.attachment_generation;
            prompt.resetHistory();
            app.previous_panel = .none;
            busy_started = null;
            terminal.scroll(std.math.minInt(i32));
        }
        if (state.turn_accepted) {
            state.turn_accepted = false;
            try prompt.accepted();
        } else if (!state.pending_turn) try prompt.rejected();
        const is_active = state.busy or state.pending_turn;
        if (is_active and busy_started == null) {
            busy_started = now;
        } else if (!is_active) {
            busy_started = null;
        }
        if (state.clipboard) |text| {
            if (terminal.copy(text)) |_| {
                try state.notice("Copied to the terminal clipboard.");
            } else |err| try state.noticeFmt("Clipboard: {s}", .{@errorName(err)});
            state.clipboard = null;
        }
        if (dirty) {
            const ctx = try app.context(a, false);
            const busy_elapsed_s: ?u64 = if (busy_started) |started| @intCast(@divTrunc(@max(started.durationTo(now).toMilliseconds(), 0), 1000)) else null;
            try terminal.draw(.{ .state = &state, .prompt = &prompt, .modal = try app.focusedPanel().render(&state, a, terminal.width, terminal.ctx), .options = try prompt.options(a, ctx), .disclosures = &app.disclosures, .steps = app.steps, .thinking_expanded = app.thinking, .spinner_frame = spinner_frame, .busy_elapsed_s = busy_elapsed_s });
            dirty = false;
        }
        const ev = try terminal.nextEvent(30, client.fd());
        if (ev == .none) continue;
        app.handle(ev, a) catch |err| try state.noticeFmt("{s}", .{@errorName(err)});
        dirty = true;
    }
}

const j = @import("state/state_json.zig");
fn hasActiveSpinner(s: *const protocol.State) bool {
    if (s.busy or s.pending_turn) return true;
    for (s.entries.items) |e| switch (e.kind) {
        .thinking => if (!e.complete) return true,
        .ptc, .mcp => if (e.ok == null) return true,
        .shell => if (e.exit_code == null) return true,
        else => {},
    };
    for (s.panels.rows(.tasks)) |v| {
        if (std.mem.eql(u8, j.text(v, "status"), "running")) return true;
    }
    return false;
}

const App = struct {
    io: std.Io,
    state: *protocol.State,
    prompt: *editing.Prompt,
    panels: *Panels,
    approvals: *Panels,
    tasks: *Panels,
    previous_panel: protocol.Panel = .none,
    term: *Terminal,
    file_arena: std.heap.ArenaAllocator,
    files: ?[]const []const u8 = null,
    steps: view.Steps = .steps,
    thinking: bool = false,
    disclosures: view.Disclosures = .{},

    fn context(app: *App, a: Allocator, history: bool) !editing.Context {
        var ctx: editing.Context = .{ .width = @max(1, app.term.width -| 4) };
        if (app.prompt.palette == .slash) ctx.commands = try protocol.commands.suggestions(a, app.state);
        if (app.prompt.palette == .slash_arg) ctx.args = try protocol.commands.argSuggestions(a, app.state, app.prompt.text());
        if (app.prompt.palette == .file) {
            if (app.files == null) app.files = editing.workspaceFiles(app.file_arena.allocator(), app.io, app.state.workspace) catch |err| blk: {
                try app.state.noticeFmt("File completion: {s}", .{@errorName(err)});
                break :blk &.{};
            };
            ctx.files = app.files.?;
        } else if (app.files != null) {
            _ = app.file_arena.reset(.free_all);
            app.files = null;
        }
        if (history) {
            var items: std.ArrayList([]const u8) = .empty;
            for (app.state.entries.items) |entry| if (entry.kind == .user) {
                try items.append(a, entry.text);
            };
            ctx.history = items.items;
        }
        return ctx;
    }

    fn focusedPanel(app: *App) *Panels {
        if (app.state.panels.approval() != null or app.state.panels.trust() != null) return app.approvals;
        return if (app.state.panel == .tasks) app.tasks else app.panels;
    }

    fn handle(app: *App, ev: view.Event, a: Allocator) !void {
        const s = app.state;
        const p = app.prompt;
        const modal = app.focusedPanel();
        switch (ev) {
            .none, .resize, .focus => {},
            .quit => s.want_detach = true,
            .paste => |bytes| if (Panels.visible(s)) try modal.paste(s, bytes) else try p.paste(app.io, bytes),
            .mouse => |m| switch (m.action) {
                .wheel_up, .wheel_down => if (Panels.visible(s)) {
                    try modal.scroll(s, a, m.action == .wheel_up);
                } else app.term.wheel(m.x, m.y, m.action == .wheel_up),
                .click => if (app.term.click(m.x, m.y)) |hit| {
                    if (Panels.visible(s)) {
                        if (hit == .modal and modal == app.panels and s.panel == .sessions) {
                            const page = try modal.browser.page(s, a);
                            if (!page.editing and hit.modal < page.rows.len) try modal.browser.select(s.allocator, page.rows[hit.modal]);
                        } else if (hit == .modal) modal.selectRow(s, hit.modal) else if (hit == .modal_details) {
                            modal.expanded = !modal.expanded;
                            modal.detail_scroll = 0;
                        }
                    } else switch (hit) {
                        .entry, .group => try app.disclosures.toggle(s.allocator, s.entries.items, hit, app.steps, app.thinking),
                        .prompt => |pt| try p.click(pt.x, pt.y),
                        .palette => |i| try app.action(try p.select(try app.context(a, false), i), a),
                        .modal, .modal_details => {},
                    }
                },
            },
            .key => |k| {
                if (k.ctrl and k.is("c")) {
                    s.want_detach = true;
                    return;
                }
                if (k.ctrl and k.is("b") and modal != app.approvals and (s.panel == .tasks or s.panel == .none or s.panel == .rlm or s.panel == .vars)) {
                    if (s.panel == .tasks) {
                        s.panel = app.previous_panel;
                        app.previous_panel = .none;
                    } else {
                        app.previous_panel = s.panel;
                        try s.submit("/tasks");
                    }
                    return;
                }
                if (Panels.visible(s)) {
                    const was_tasks = s.panel == .tasks;
                    try modal.key(s, k, a);
                    if (was_tasks and s.panel == .none) {
                        s.panel = app.previous_panel;
                        app.previous_panel = .none;
                    }
                    return;
                }
                if (k.is("left") and k.plain() and !k.shift and p.palette == .none and !p.shell and p.text().len == 0 and p.chips.items.len == 0) {
                    try s.submit("/sessions");
                    return;
                }
                if (k.is("escape") and s.vars_visible and (p.palette == .none or !p.hasMatches(try app.context(a, false)))) {
                    s.vars_visible = false;
                    return;
                }
                if (k.ctrl and k.is("o")) {
                    app.disclosures.resetTools();
                    app.steps = switch (app.steps) {
                        .steps => .code,
                        .code => .summary,
                        .summary => .steps,
                    };
                    return;
                }
                if (k.ctrl and k.is("t")) {
                    app.disclosures.resetThoughts();
                    app.thinking = !app.thinking;
                    return;
                }
                if (k.shift and k.is("tab")) return s.cycleMode();
                if (k.is("pageup") or k.is("pagedown")) {
                    const page: i32 = @intCast(@max(1, app.term.height -| 5));
                    app.term.scroll(if (k.is("pageup")) page else -page);
                    return;
                }
                const history = k.is("up") or k.is("down") or (k.ctrl and (k.is("p") or k.is("n")));
                try app.action(try p.key(k, try app.context(a, history)), a);
            },
        }
    }

    fn action(app: *App, act: editing.Action, a: Allocator) !void {
        switch (act) {
            .none, .unhandled => {},
            .interrupt => try app.state.cancel(),
            .help => app.state.panel = .help,
            .clipboard_image => try app.prompt.pasteClipboard(app.io),
            .submit => try app.submit(a),
        }
    }
    fn submit(app: *App, a: Allocator) !void {
        const p = app.prompt;
        const s = app.state;
        // Dispatch can outlive the editor contents once markPending opens the next draft.
        const raw = @import("../../core/text.zig").trim(try a.dupe(u8, p.text()));
        if (!p.shell and try @import("client_media.zig").command(s, p, app.io, raw)) return;
        const slash: protocol.commands.ParsedSlash = if (!p.shell and !p.hasImages()) protocol.commands.classifySlash(s, raw) else .other;
        if (slash == .command) {
            switch (try protocol.commands.runBuiltin(s, slash.command, protocol.commands.words(raw).rest)) {
                .keep => return,
                .clear_all => p.clearChips(),
                .clear_text => {},
            }
            return p.clearText();
        }
        if (s.connection != .connected or s.busy or s.pending_turn or p.pending != null) return;
        const message = if (!p.shell and slash == .other) try p.submission(a) else null;
        const args = if (slash == .skill) try p.skillArguments(a, protocol.commands.words(raw).rest) else "";
        try p.markPending();
        errdefer p.rejected() catch |err| std.log.err("Could not restore the unsent draft: {s}", .{@errorName(err)});
        if (message) |draft| {
            try s.submitWithImages(draft.text, draft.image_urls);
        } else if (slash == .skill) {
            try protocol.commands.submitSkill(s, slash.skill, args);
        } else try s.submitShell(raw);
        if (!s.pending_turn) try p.rejected();
    }
};

test {
    _ = @import("client.zig");
    _ = @import("client_media.zig");
    _ = @import("state/state.zig");
    _ = @import("prompt.zig");
    _ = @import("panel_ui.zig");
    _ = @import("terminal.zig");
    _ = @import("terminal_markdown.zig");
    _ = @import("terminal_io.zig");
    _ = @import("workspace.zig");
}
