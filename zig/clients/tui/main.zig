const std = @import("std");
const view = @import("view.zig");
const editing = @import("prompt.zig");
const side_questions = @import("side_questions.zig");
const protocol = @import("state/state.zig");
const SubagentEffort = @import("../../core/protocol/frames.zig").SubagentEffort;
const Client = @import("client.zig").Client;
const Terminal = @import("terminal.zig").Terminal;
const Paths = @import("daemon.zig").Paths;
const Panels = @import("panel_ui.zig").Panels;
const Allocator = std.mem.Allocator;

// OpenTUI's image, video, audio and clipboard modules use the root I/O instance.
var native_io: std.Io.Threaded = .init_single_threaded;
pub const io = native_io.io();

pub fn main(init: std.process.Init, discover: @import("state/mcp_catalog.zig").Discover) !void {
    var args = init.minimal.args.iterate();
    _ = args.next();
    var resume_id: ?[]const u8 = null;
    var browse_sessions = false;
    var effort: ?SubagentEffort = null;
    var autonomous_config: ?[]const u8 = null;
    while (args.next()) |flag| {
        if (std.mem.eql(u8, flag, "--autonomous-config")) {
            autonomous_config = args.next() orelse return error.ExpectedAutonomousConfig;
        } else if (std.mem.eql(u8, flag, "--subagent-effort")) {
            const raw = args.next() orelse return error.InvalidSubagentEffort;
            effort = std.meta.stringToEnum(SubagentEffort, raw) orelse return error.InvalidSubagentEffort;
        } else if (std.mem.eql(u8, flag, "--browse-sessions")) {
            browse_sessions = true;
            resume_id = "latest";
        } else if (std.mem.eql(u8, flag, "--session")) {
            const id = args.next() orelse return error.ExpectedSessionId;
            if (id.len == 0) return error.ExpectedSessionId;
            resume_id = id;
        } else return error.ExpectedSessionOption;
    }
    const allocator = init.gpa;
    var startup = std.heap.ArenaAllocator.init(allocator);
    defer startup.deinit();
    const paths = try Paths.init(startup.allocator(), init.io, init.environ_map);
    try paths.stopStale(startup.allocator(), init.io);
    var state = protocol.State.init(allocator);
    defer state.deinit();
    if (browse_sessions) state.panel = .sessions;
    state.workspace = try state.str(paths.workspace);
    state.io = init.io;
    state.paths = &paths;
    state.mcp_discover = discover;
    if (init.environ_map.get("PYLON_INITIAL_MESSAGE")) |text| {
        state.launch_message = try startup.allocator().dupe(u8, text);
        _ = init.environ_map.swapRemove("PYLON_INITIAL_MESSAGE");
    }
    if (init.environ_map.get("PYLON_LAUNCH_OPTIONS")) |raw| {
        state.launch_options = try std.json.parseFromSliceLeaky(@import("../../core/protocol/launch.zig").Options, startup.allocator(), raw, .{ .allocate = .alloc_always });
        _ = init.environ_map.swapRemove("PYLON_LAUNCH_OPTIONS");
    }
    state.startup_subagent_effort = effort;
    if (autonomous_config) |raw| {
        const config = try std.json.parseFromSliceLeaky(@import("../../core/protocol/autonomous.zig").Config, startup.allocator(), raw, .{});
        if (!config.valid()) return error.InvalidAutonomousOptions;
        state.autonomous.options = config;
    }
    var settings = @import("terminal_settings.zig").Settings.init(allocator);
    defer settings.deinit();
    settings.startup(&state, init.io, paths) catch |err| {
        std.log.err("Cannot load PYLON_THEME (dark or light, a discovered name or a JSON path): {s}", .{@errorName(err)});
        std.process.exit(1);
    };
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
    var app: App = .{ .io = init.io, .env = init.environ_map, .state = &state, .prompt = &prompt, .panels = &panels, .approvals = &approvals, .tasks = &tasks, .term = &terminal, .file_arena = .init(allocator) };
    defer app.file_arena.deinit();
    defer app.side.reset();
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
    var next_factory_refresh = clock.now(init.io);
    var next_spin = clock.now(init.io).addDuration(.fromMilliseconds(100));
    var busy_started: ?std.Io.Timestamp = null;
    while (!state.want_detach) {
        _ = frame.reset(.retain_capacity);
        const a = frame.allocator();
        const now = clock.now(init.io);
        if (state.update_job != null and try @import("state/update.zig").poll(&state)) dirty = true;
        if (state.plugin_ui.job != null and try state.plugin_ui.poll(&state)) dirty = true;
        if (state.auth_job != null and try @import("state/provider_login.zig").poll(&state)) dirty = true;
        if (state.mcp_ui.job != null and try state.mcp_ui.poll(&state)) dirty = true;
        if (state.panel == .sessions and !state.panels.hasDecision() and try panels.browser.poll(&state, now)) dirty = true;
        if (state.panel == .factory_runs and state.connection == .connected and now.compare(.gte, next_factory_refresh)) {
            try state.request("factory.control", .{ .action = .runs });
            next_factory_refresh = now.addDuration(.fromMilliseconds(800));
        }
        if (hasActiveSpinner(&state) and now.compare(.gte, next_spin)) {
            spinner_frame +%= 1;
            next_spin = now.addDuration(.fromMilliseconds(100));
            dirty = true;
        }
        if (client.stream == null and now.compare(.gte, retry)) {
            client.connect(paths.socket, paths.workspace, resume_id, &state) catch |err| {
                if (!started_daemon and init.environ_map.get("PYLON_PRIVATE_DAEMON") == null) {
                    started_daemon = true;
                    paths.spawn(init.io) catch |spawn_err| {
                        @import("../shared/logs.zig").clientError(init.io, paths, "start pylond", spawn_err);
                        try state.noticeFmt("Cannot start pylond: {s} ({s})", .{ @errorName(spawn_err), @errorName(err) });
                    };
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
                @import("../shared/logs.zig").clientError(init.io, paths, "read pylond", err);
                try state.noticeFmt("Lost connection to pylond ({s}). Reconnecting…", .{@errorName(err)});
                retry = now.addDuration(.fromMilliseconds(250));
                break :blk true;
            };
            dirty = dirty or changed;
        }
        if (state.reload_terminal) {
            var active_paths = paths;
            active_paths.workspace = state.workspace;
            try settings.reload(&state, init.io, active_paths, &terminal);
            dirty = true;
        }
        try terminal.setStatus(state.terminal_status);
        if (generation != state.attachment_generation or timeline_generation != state.timeline_generation) {
            timeline_generation = state.timeline_generation;
            app.disclosures.resetTools();
            app.disclosures.resetThoughts();
        }
        if (!state.replaying and generation != state.attachment_generation) {
            if (generation == 0 and state.keybindings.diagnostic.len > 0) try state.notice(state.keybindings.diagnostic);
            generation = state.attachment_generation;
            prompt.resetHistory();
            app.previous_panel = .none;
            busy_started = null;
            terminal.scroll(std.math.minInt(i32));
        }
        const accepted = state.turn_accepted;
        state.turn_accepted = false;
        if (accepted) {
            try prompt.accepted();
        } else if (!state.pending_turn and !state.queued.submitting) try prompt.rejected();
        try state.queued.sync(&prompt);
        if (!state.replaying and (try state.drafts.bind(&prompt, state.session_id) or
            try state.drafts.restoreAccepted(&prompt, accepted, state.queued.selected != null)))
        {
            try state.notice("Restored stashed prompt");
            dirty = true;
        }
        try @import("state/state_session.zig").restoreTreeDraft(&state, &prompt);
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
        if (dirty and !state.replaying) {
            if (!state.side.open) app.side.reset();
            if (!state.mcp_ui.captures()) try app.side.captureDraft(&state, &terminal, &prompt);
            const active = if (state.side.open) try app.side.prompt(&state, &terminal) else &prompt;
            const busy_elapsed_s: ?u64 = if (busy_started) |started| @intCast(@divTrunc(@max(started.durationTo(now).toMilliseconds(), 0), 1000)) else null;
            try terminal.draw(.{
                .state = &state,
                .prompt = active,
                .modal = if (state.side.open) null else try app.focusedPanel().render(&state, a, terminal.width, terminal.ctx),
                .options = if (state.side.open) &.{} else try prompt.options(a, try app.context(a, false)),
                .disclosures = &app.disclosures,
                .steps = app.steps,
                .thinking_expanded = app.thinking,
                .spinner_frame = spinner_frame,
                .busy_elapsed_s = busy_elapsed_s,
            });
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
    env: *const std.process.Environ.Map,
    state: *protocol.State,
    prompt: *editing.Prompt,
    side: side_questions.Pane = .{},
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
        var ctx: editing.Context = .{ .width = @max(1, app.term.width -| 4), .keys = &app.state.keybindings };
        if (app.prompt.palette == .slash) ctx.commands = try protocol.commands.suggestions(a, app.state, app.prompt.text());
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
        // An in-progress API key edit keeps the config panel and ignores
        // queued questions/approvals until it is saved or cancelled.
        if (app.state.panels.hasDecision() and !app.panels.secretActive(app.state)) return app.approvals;
        return if (app.state.panel == .tasks) app.tasks else app.panels;
    }

    fn handle(app: *App, ev: view.Event, a: Allocator) !void {
        const s = app.state;
        const p = app.prompt;
        const modal = app.focusedPanel();
        // Keep typed and pasted credentials away from global shortcuts, side
        // questions and approval prompts that arrive during token entry.
        if (s.mcp_ui.captures() or app.panels.secretActive(s)) {
            switch (ev) {
                .key => |key| try modal.key(s, key, a),
                .paste => |bytes| {
                    defer std.crypto.secureZero(u8, app.term.host.paste.items);
                    try modal.paste(s, bytes);
                },
                .quit => s.want_detach = true,
                else => {},
            }
            return;
        }
        if (s.side.open) return app.side.handle(s, app.term, app.io, ev, a);
        if (try app.side.openFromApproval(s, app.term, app.io, ev, modal.reject)) return;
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
                            try modal.browser.click(s, a, hit.modal);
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
                const keys = &s.keybindings;
                const action_id = keys.find(.prompt, k);
                if (s.panel == .effort and !s.panels.hasDecision()) return modal.key(s, k, a);
                if (s.panel == .heartbeats and !s.panels.hasDecision()) return modal.key(s, k, a);
                if (s.panel == .models and !s.panels.hasDecision() and k.ctrl and k.is("c")) {
                    s.panel = .none;
                    return;
                }
                if (action_id == .@"suspend" and (!Panels.visible(s) or !k.plain())) return app.term.host.suspendJob();
                if (action_id == .exit and (!Panels.visible(s) or !k.plain())) {
                    s.want_detach = true;
                    return;
                }
                if (action_id == .focusSubagents and modal != app.approvals and (s.panel == .tasks or s.panel == .none or s.panel == .rlm or s.panel == .vars)) {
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
                    if (modal.picker.applied_command) {
                        modal.picker.applied_command = false;
                        try p.clearText();
                    }
                    if (was_tasks and s.panel == .none) {
                        s.panel = app.previous_panel;
                        app.previous_panel = .none;
                    }
                    return;
                }
                // Alt+Enter and edits of a selected queue row bypass App.submit.
                // A private command must never become a main prompt or queue edit.
                if ((action_id == .followUp or action_id == .submit) and
                    (action_id == .followUp or s.queued.selected != null or p.palette_index == null) and
                    try side_questions.submitMain(s, p, a)) return;
                if (try s.queued.handle(s, p, action_id)) return;
                if (action_id == .submit and p.palette_index == null and s.queued.selected == null) {
                    const input = protocol.commands.words(p.text());
                    if (p.palette == .slash_arg and (std.mem.eql(u8, input.first, "/heartbeat") or std.mem.eql(u8, input.first, "/cron")))
                        return app.submit(a);
                    if (p.palette == .slash_arg and (std.mem.eql(u8, input.first, "/effort") or std.mem.eql(u8, input.first, "/thinking") or std.mem.eql(u8, input.first, "/tier")))
                        return app.submit(a);
                    if (p.palette == .slash and std.mem.eql(u8, p.text(), "/tier")) try s.submit("/tier");
                }
                const empty = p.palette == .none and !p.shell and p.text().len == 0 and p.chips.items.len == 0;
                if (try @import("state/provider_login.zig").handleKey(s, k, empty and s.queued.selected == null)) return;
                if (keys.matches(.@"resume", k) and (empty or !k.plain())) {
                    try s.submit("/sessions");
                    return;
                }
                if (action_id == .promptStash) {
                    // Disarm the queue edit before clearing the composer. An
                    // empty Enter must never delete the row we were previewing.
                    if (s.queued.selected != null) _ = try s.queued.handle(s, p, .interrupt);
                    return s.notice(try s.drafts.toggle(p));
                }
                if (action_id == .externalEditor) {
                    const status = @import("external_editor.zig").edit(a, &app.term.host, app.env, p) catch |err| switch (err) {
                        error.NoEditorConfigured => return s.notice("No editor configured. Set $VISUAL or $EDITOR environment variable."),
                        else => return s.noticeFmt("External editor: {s}. Your draft was kept.", .{@errorName(err)}),
                    };
                    if (status != .exited) return s.notice("External editor interrupted. Your draft was kept.");
                    if (status.exited != 0) return s.noticeFmt("External editor exited with status {d}. Your draft was kept.", .{status.exited});
                    return;
                }
                if (action_id == .interrupt and (s.vars_visible or s.usage_visible) and (p.palette == .none or !p.hasMatches(try app.context(a, false)))) {
                    s.vars_visible = false;
                    s.usage_visible = false;
                    return;
                }
                if (action_id == .expandTools) {
                    app.disclosures.resetTools();
                    app.steps = switch (app.steps) {
                        .steps => .code,
                        .code => .summary,
                        .summary => .steps,
                    };
                    return;
                }
                if (action_id == .toggleThinking) {
                    app.disclosures.resetThoughts();
                    app.thinking = !app.thinking;
                    return;
                }
                if (action_id == .cycleMode) return s.cycleMode();
                if (action_id == .top) return app.term.scroll(std.math.maxInt(i32));
                if (action_id == .follow) return app.term.scroll(std.math.minInt(i32));
                if (action_id == .pageUp or action_id == .pageDown) {
                    const page: i32 = @intCast(@max(1, app.term.height -| 5));
                    app.term.scroll(if (action_id == .pageUp) page else -page);
                    return;
                }
                if (action_id == .clearInput) {
                    if (s.busy or s.pending_turn) return s.cancel();
                    p.shell = false;
                    p.clearChips();
                    return p.clearText();
                }
                if (action_id == .hotkeys and !k.plain()) return s.submit("/hotkeys");
                if (action_id == .newSession) return s.submit("/new");
                if (action_id == .tree) return s.submit("/tree");
                if (action_id == .fork) return s.submit("/fork");
                if (action_id == .selectModel) {
                    p.palette = .none;
                    return s.submit("/models");
                }
                if (action_id == .cycleModelForward or action_id == .cycleModelBackward)
                    return @import("state/model_catalog.zig").cycle(s, action_id == .cycleModelBackward);
                if (action_id == .tab and p.palette == .slash_arg and s.queued.selected == null) {
                    const input = protocol.commands.words(p.text());
                    if (std.mem.eql(u8, input.first, "/model") or std.mem.eql(u8, input.first, "/models")) {
                        try s.submit("/models");
                        if (s.panel != .models) return;
                        try modal.sync(s);
                        modal.picker.from_command = true;
                        return modal.picker.paste(modal.alloc, input.rest);
                    }
                }
                if (action_id == .reload) return s.submit("/reload");
                const history = action_id == .cursorUp or action_id == .cursorDown or action_id == .older or action_id == .newer;
                try app.action(try p.key(k, try app.context(a, history)), a);
            },
        }
    }

    fn action(app: *App, act: editing.Action, a: Allocator) !void {
        switch (act) {
            .none, .unhandled => {},
            .interrupt => try app.state.cancel(),
            .help => app.state.panel = .help,
            .clipboard_image => _ = try @import("client_media.zig").clipboard(app.state, app.prompt, app.io),
            .submit => try app.submit(a),
        }
    }
    fn submit(app: *App, a: Allocator) !void {
        const p = app.prompt;
        const s = app.state;
        // Dispatch can outlive the editor contents once markPending opens the next draft.
        const raw = @import("../../core/text.zig").trim(try a.dupe(u8, p.text()));
        if (try side_questions.submitMain(s, p, a)) return;
        if (!p.shell and try @import("client_media.zig").command(s, p, app.io, raw)) return;
        const slash: protocol.commands.ParsedSlash = if (!p.shell and !p.hasImages()) protocol.commands.classifySlash(s, raw) else .other;
        if (slash == .command) {
            const args = protocol.commands.words(raw).rest;
            const cmd = slash.command;
            const may_submit = cmd == .search or cmd == .verify or (cmd == .plan and args.len > 0);
            if (may_submit) {
                // These builtins start a model turn like a plain prompt, so the
                // draft follows the same admission lifecycle: kept when busy or
                // offline, restored if the daemon rejects the request.
                if (s.connection != .connected or s.busy or s.pending_turn or p.pending != null) {
                    return s.notice("Wait for the current turn to finish. Your draft was kept.");
                }
                try p.markPending();
                errdefer p.rejected() catch |err| std.log.err("Could not restore the unsent draft: {s}", .{@errorName(err)});
                const act = try protocol.commands.runBuiltin(s, cmd, args);
                if (act == .clear_all) p.clearChips();
                if (s.pending_turn) s.drafts.sent(false) else try p.rejected();
                return;
            }
            switch (try protocol.commands.runBuiltin(s, cmd, args)) {
                .keep => return,
                .clear_all => p.clearChips(),
                .clear_text => {},
            }
            return p.clearText();
        }
        if (s.connection != .connected or s.pending_turn or p.pending != null) return;
        if (s.busy) {
            if (p.shell or slash != .other) return s.notice("Wait for the current turn to finish. Your draft was kept.");
            return s.queued.submit(s, p, true);
        }
        const message = if (!p.shell and slash == .other) try p.submission(a) else null;
        const args = if (slash == .skill) try p.skillArguments(a, protocol.commands.words(raw).rest) else "";
        try p.markPending();
        errdefer p.rejected() catch |err| std.log.err("Could not restore the unsent draft: {s}", .{@errorName(err)});
        if (message) |draft| {
            try s.submitWithImages(draft.text, draft.image_urls);
        } else if (slash == .skill) {
            try protocol.commands.submitSkill(s, slash.skill, args);
        } else try s.submitShell(raw);
        if (s.pending_turn) s.drafts.sent(false) else try p.rejected();
    }
};

test {
    _ = @import("model_picker.zig");
    _ = @import("state/model_catalog.zig");
    _ = @import("state/provider_login.zig");
    _ = @import("external_editor.zig");
    _ = @import("prompt_stash.zig");
    _ = @import("keybindings.zig");
    _ = @import("terminal_settings.zig");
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
