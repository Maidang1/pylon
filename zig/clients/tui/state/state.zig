const protocol = @import("../../../core/protocol/wire.zig");
const std = @import("std");
const json = @import("state_json.zig");
const timeline = @import("state_timeline.zig");
const launch = @import("new_session.zig");
const sessions = @import("state_session.zig");
pub const commands = @import("state_commands.zig");
pub const panels_api = @import("state_panels.zig");
pub const Panel = panels_api.Panel;
pub const Entry = timeline.Entry;
pub const TerminalStatus = enum { idle, working, done, @"error" };
pub const Connection = enum { disconnected, selecting, connected };
const Val = std.json.Value;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

pub const Breakdown = struct {
    system_tokens: u64 = 0,
    tools_tokens: u64 = 0,
    messages_tokens: u64 = 0,
};

fn number(value: Val) ?f64 {
    return switch (value) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}

fn parseBreakdown(value: Val) ?Breakdown {
    if (value != .object) return null;
    return .{
        .system_tokens = @intCast(@max(0, json.int(value, "system_tokens"))),
        .tools_tokens = @intCast(@max(0, json.int(value, "tools_tokens"))),
        .messages_tokens = @intCast(@max(0, json.int(value, "messages_tokens"))),
    };
}

pub const State = struct {
    allocator: Allocator,
    io: ?std.Io = null,
    arena: std.heap.ArenaAllocator,
    /// Timeline entries and their strings live in their own arena so a
    /// compaction can reclaim them without touching other session state.
    timeline_arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,
    side: @import("../side_questions.zig").Conversation = .{},
    panels: panels_api.Panels,
    panel: Panel = .none,
    tree_draft: ?[]const u8 = null,
    theme: @import("../theme.zig").Theme = .dark,
    themes: []const @import("../themes.zig").Definition = &.{},
    theme_arena: ?std.heap.ArenaAllocator = null,
    custom_theme: ?*const @import("../themes.zig").Definition = null,
    theme_chosen: bool = false,
    keybindings: @import("../keybindings.zig").Bindings = .{},
    reload_terminal: bool = false,
    max_depth: u32 = 2,
    vars_visible: bool = false,
    protocol_version: ?u16 = null,
    supports_review_target: bool = false,
    connection: Connection = .disconnected,
    session_id: []const u8 = "",
    workspace: []const u8 = "",
    model: []const u8 = "",
    subagent_model: []const u8 = "",
    web_search: bool = false,
    prepared_plan: ?[]const u8 = null,
    supports_gate: bool = false,
    autonomous: @import("autonomous.zig").Mode = .{},
    mode: []const u8 = "ask",
    sandbox: []const u8 = "",
    title: []const u8 = "",
    show_archived: bool = false,
    sessions_in_flight: bool = false,
    session_browser_error: []const u8 = "",
    version: []const u8 = "dev",
    changelog: []const u8 = "",
    busy: bool = false,
    terminal_status: TerminalStatus = .idle,
    settled_status: TerminalStatus = .idle,
    session_attached: bool = false,
    replaying: bool = false,
    want_detach: bool = false,
    latest_speed: ?f64 = null,
    show_speed: bool = false,
    measured_tokens: u64 = 0,
    measured_ms: u64 = 0,
    new_session: ?launch.Pending = null,
    paths: ?*const @import("../../shared/paths.zig").Paths = null,
    update_job: ?@import("update.zig").Job = null,
    plugin_ui: @import("plugin_actions.zig").Control = .{},
    auth_job: ?*@import("provider_login.zig").Job = null,
    launch_options: ?@import("../../../core/protocol/launch.zig").Options = null,
    saved_launch: ?std.json.Parsed(@import("../../../core/protocol/launch.zig").Options) = null,
    queued: @import("queued.zig").Browser = .{},
    drafts: @import("../prompt_stash.zig").Store = .{},
    launch_message: ?[]const u8 = null,
    factory_enabled: bool = false,
    factory_focus: ?[32]u8 = null,
    factory_open_graph: bool = false,
    factory_documents: ?std.json.Parsed(Val) = null,
    ctx_percent: u8 = 0,
    total_input_tokens: u64 = 0,
    total_output_tokens: u64 = 0,
    total_cache_read_tokens: u64 = 0,
    total_cache_creation_tokens: u64 = 0,
    cache_reported: bool = false,
    prefix_frozen: bool = false,
    skills_count: i64 = 0,
    skills_total: i64 = 0,
    mcp_ready: i64 = 0,
    mcp_enabled: i64 = 0,
    mcp_failed: i64 = 0,
    mcp_ui: @import("mcp_connections.zig").Control = .{},
    mcp_discover: ?@import("mcp_catalog.zig").Discover = null,
    pending_turn: bool = false,
    turn_accepted: bool = false,
    pending_echo_text: ?[]const u8 = null,
    /// Incremented on each attach, including an undo/redo replay of the same ID.
    attachment_generation: usize = 0,
    /// Changes to existing rows, including removals later offset by appends in one frame.
    transcript_revision: usize = 0,
    /// Row positions can be reused after a transcript is compacted or private entries are removed.
    timeline_generation: usize = 0,
    show_context: bool = false,
    usage_visible: bool = false,
    context_tokens: u64 = 0,
    context_limit_tokens: u64 = 0,
    context_breakdown: ?Breakdown = null,
    session_cost_usd: ?f64 = null,
    usage_history: [7]u8 = .{ 0, 0, 0, 0, 0, 0, 0 },
    usage_history_len: u8 = 0,
    requested_tasks: bool = false,
    requested_heartbeat: bool = false,
    awaiting_config_save: bool = false,
    share_pending: bool = false,
    clipboard: ?[]const u8 = null,
    task_state: ?std.json.Parsed(Val) = null,
    outbound: std.ArrayList(u8) = .empty,
    outbound_has_token: bool = false,
    requested_session: ?[]const u8 = null,
    startup_subagent_effort: ?@import("../../../core/protocol/frames.zig").SubagentEffort = null,

    pub fn init(allocator: Allocator) State {
        return .{ .allocator = allocator, .arena = .init(allocator), .timeline_arena = .init(allocator), .panels = .init(allocator) };
    }

    pub fn deinit(s: *State) void {
        s.timeline_arena.deinit();
        if (s.saved_launch) |opts| opts.deinit();
        s.drafts.deinit(s.allocator);
        s.queued.deinit();
        s.clearFactoryDocuments();
        s.side.reset(s.allocator);
        if (s.theme_arena) |*arena| arena.deinit();
        if (s.update_job) |job| s.allocator.free(job.log);
        if (s.plugin_ui.job) |job| job.output.close(s.io.?);
        if (s.auth_job) |job| job.stop();
        launch.clear(s);
        s.entries.deinit(s.allocator);
        s.panels.deinit();
        s.mcp_ui.reset(s.allocator);
        s.clearOutbound();
        s.outbound.deinit(s.allocator);
        if (s.task_state) |tasks| tasks.deinit();
        s.arena.deinit();
    }

    pub fn clearFactoryDocuments(s: *State) void {
        if (s.factory_documents) |docs| docs.deinit();
        s.factory_documents = null;
    }

    pub fn a(s: *State) Allocator {
        return s.arena.allocator();
    }

    pub fn str(s: *State, text: []const u8) ![]const u8 {
        return s.a().dupe(u8, text);
    }

    pub fn ea(s: *State) Allocator {
        return s.timeline_arena.allocator();
    }

    pub fn estr(s: *State, text: []const u8) ![]const u8 {
        return s.ea().dupe(u8, text);
    }

    pub fn resetTimeline(s: *State) void {
        _ = s.timeline_arena.reset(.free_all);
    }

    pub fn notice(s: *State, text: []const u8) !void {
        try s.entries.append(s.allocator, .{ .kind = .system, .text = try s.estr(text) });
    }

    pub fn noticeFmt(s: *State, comptime fmt: []const u8, args: anytype) !void {
        try s.entries.append(s.allocator, .{ .kind = .system, .text = try s.ea().print(fmt, args) });
    }

    pub fn clearOutbound(s: *State) void {
        if (!s.outbound_has_token) return s.outbound.clearRetainingCapacity();
        std.crypto.secureZero(u8, s.outbound.items);
        s.outbound.items.len = 0;
        s.outbound_has_token = false;
    }

    /// Appends one complete frame atomically. Each payload is an object even when empty.
    pub fn request(s: *State, comptime event: []const u8, payload: anytype) !void {
        var out: std.Io.Writer.Allocating = .init(s.allocator);
        defer out.deinit();
        const sensitive = comptime eq(u8, event, "mcp.set_static_token");
        defer if (sensitive) std.crypto.secureZero(u8, out.written());
        // Commands can omit optional/defaulted fields. Preserve exactly the
        // supplied fields on the wire, including when talking to older daemons.
        const Schema = @FieldType(protocol.CommandPayload, event);
        const P = @TypeOf(payload);
        inline for (comptime std.meta.fieldNames(P)) |field| {
            _ = @as(@FieldType(Schema, field), @field(payload, field));
        }
        const info = @typeInfo(Schema).@"struct";
        inline for (info.field_names, info.field_attrs) |field, attrs| {
            if (comptime !@hasField(P, field) and attrs.default_value_ptr == null)
                @compileError("missing " ++ event ++ " field " ++ field);
        }
        const wire = if (@typeInfo(P) == .@"struct" and @typeInfo(P).@"struct".is_tuple and @typeInfo(P).@"struct".field_names.len == 0) struct {}{} else payload;
        std.json.Stringify.value(.{ .type = event, .version = s.protocol_version, .payload = wire }, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
        try out.writer.writeByte('\n');
        try s.outbound.appendSlice(s.allocator, out.written());
        if (sensitive) s.outbound_has_token = true;
        if (comptime eq(u8, event, "prompt.queue") or eq(u8, event, "prompt.steer")) s.drafts.sent(true);
    }

    pub fn refreshSessions(s: *State) !void {
        s.session_browser_error = "";
        if (s.show_archived) {
            try s.request("session.list", .{ .scope = "workspace", .view = "manager", .archived = true });
        } else {
            try s.request("session.list", .{ .scope = "workspace", .view = "manager" });
        }
        s.sessions_in_flight = true;
    }

    pub fn scopedModel(s: *State) bool {
        if (json.flag(s.panels.config(), "session_only")) return true;
        const opts = s.launch_options orelse return false;
        return opts.provider != null or opts.model != null or opts.api_key != null or opts.thinking != null or opts.service_tier != null;
    }

    pub fn saveModel(s: *State, fields: anytype) !void {
        if (!s.scopedModel()) return s.saveConfig(fields);
        const Params = @FieldType(protocol.CommandPayload, "config.set");
        var p: Params = .{ .session_only = true };
        inline for (comptime std.meta.fieldNames(@TypeOf(fields))) |key| @field(p, key) = @field(fields, key);
        try s.saveConfig(p);
    }

    pub fn saveConfig(s: *State, fields: anytype) !void {
        if (s.connection != .connected) return s.notice("Daemon is not connected; cannot save /config.");
        // A config.get from opening the panel can still be in flight. The daemon
        // processes these frames in order, so only the following snapshot confirms a save.
        const start = s.outbound.items.len;
        errdefer s.outbound.shrinkRetainingCapacity(start);
        try s.request("rpc.flush", .{ .request_id = "config.save" });
        try s.request("config.set", fields);
        s.panel = .none;
    }

    pub fn selectWorkspace(s: *State, workspace: []const u8, resume_id: ?[]const u8) !void {
        s.workspace = try s.str(workspace);
        s.requested_session = if (s.session_id.len > 0) s.session_id else if (resume_id) |id| try s.str(id) else null;
        try s.request("workspace.select", .{ .path = workspace, .launch = s.launch_options, .refinement_notices = true });
        s.connection = .selecting;
    }

    pub fn disconnected(s: *State) void {
        s.mcp_ui.interrupt(s.allocator);
        s.plugin_ui.reset();
        if (s.panel == .plugins or s.panel == .config) s.panel = .none;
        s.side.reset(s.allocator);
        launch.clear(s);
        s.connection = .disconnected;
        s.sessions_in_flight = false;
        s.queued.cancelRequest();
        s.drafts.resetAdmission();
        s.protocol_version = null;
        s.session_attached = false;
        s.replaying = false;
        s.panels.clearDecisions();
        s.terminal_status = .idle;
        s.settled_status = .idle;
        s.busy = false;
        s.awaiting_config_save = false;
        s.panels.setting_pending = null;
        if (s.panel == .effort) s.panel = .none;
        s.pending_turn = false;
        s.pending_echo_text = null;
        s.requested_tasks = false;
        s.show_context = false;
        s.share_pending = false;
        if (s.panels.model_loading) {
            s.panels.catalog.cycle_backward = null;
            s.panels.model_loading = false;
            s.panels.model_error = "Daemon disconnected · Ctrl+R to retry";
        }
        // Never resend an operation whose delivery is unknown after disconnect.
        s.clearOutbound();
    }

    fn attach(s: *State, id: []const u8) !void {
        s.mcp_ui.interrupt(s.allocator);
        s.plugin_ui.reset();
        if (!eq(u8, s.session_id, id)) s.side.reset(s.allocator);
        if (s.session_id.len > 0 and !eq(u8, s.session_id, id)) s.autonomous = .{};
        s.autonomous.last = null;
        var arena = std.heap.ArenaAllocator.init(s.allocator);
        errdefer arena.deinit();
        const new_id = try arena.allocator().dupe(u8, id);
        const workspace = try arena.allocator().dupe(u8, s.workspace);
        // Leave a queue preview before the main loop parks the outgoing draft.
        const original = if (s.queued.draft) |text| try arena.allocator().dupe(u8, text) else null;
        s.panels.clearSession();
        s.queued.deinit();
        s.queued.draft = original;
        s.queued.restore = original != null;
        s.drafts.resetAdmission();
        s.clearFactoryDocuments();
        if (s.panel == .plugins or s.panel == .resources) s.panel = .none;
        if (s.panel == .tree or s.panel == .import_branches) s.panel = .none;
        s.tree_draft = null;
        if (s.panel == .traces or s.panel == .factory or s.panel == .factory_runs or s.panel == .heartbeats) s.panel = .none;
        s.entries.clearRetainingCapacity();
        if (s.task_state) |tasks| tasks.deinit();
        s.task_state = null;
        s.arena.deinit();
        s.arena = arena;
        s.resetTimeline();
        s.attachment_generation += 1;
        s.session_browser_error = "";
        s.session_id = new_id;
        s.session_attached = true;
        s.replaying = true;
        s.terminal_status = .idle;
        s.settled_status = .idle;
        s.max_depth = 2;
        s.vars_visible = false;
        s.usage_visible = false;
        s.context_tokens = 0;
        s.context_limit_tokens = 0;
        s.context_breakdown = null;
        s.session_cost_usd = null;
        s.usage_history = .{ 0, 0, 0, 0, 0, 0, 0 };
        s.usage_history_len = 0;
        s.workspace = workspace;
        s.requested_session = null;
        s.busy = false;
        s.pending_turn = false;
        s.turn_accepted = false;
        s.pending_echo_text = null;
        s.show_context = false;
        s.requested_tasks = false;
        s.share_pending = false;
        s.clipboard = null;
        s.model = "";
        s.subagent_model = "";
        s.mode = "ask";
        s.prepared_plan = null;
        s.title = "";
        s.sandbox = "";
        s.ctx_percent = 0;
        s.latest_speed = null;
        s.measured_tokens = 0;
        s.measured_ms = 0;
        s.total_input_tokens = 0;
        s.total_output_tokens = 0;
        s.total_cache_read_tokens = 0;
        s.total_cache_creation_tokens = 0;
        s.cache_reported = false;
        s.prefix_frozen = false;
        s.skills_count = 0;
        s.skills_total = 0;
        s.mcp_ready = 0;
        s.mcp_enabled = 0;
        s.mcp_failed = 0;
    }

    pub fn submit(s: *State, text: []const u8) !void {
        try commands.submit(s, text);
    }

    pub fn submitShell(s: *State, text: []const u8) !void {
        try commands.submitShell(s, text);
    }

    pub fn submitWithImages(s: *State, text: []const u8, images: []const []const u8) !void {
        try commands.submitWithImages(s, text, images);
    }

    pub fn cycleMode(s: *State) !void {
        const modes = [_]@import("../../../core/protocol/frames.zig").PermissionMode{ .ask, .auto_edit, .plan, .auto, .full_access };
        for (modes, 0..) |mode, i| {
            if (eq(u8, s.mode, @tagName(mode))) {
                const next = modes[(i + 1) % modes.len];
                try s.request("mode.set", .{ .mode = next });
                s.mode = @tagName(next);
                return;
            }
        }
    }

    pub fn cancel(s: *State) !void {
        if (s.busy) try s.request("stream.interrupt", .{});
    }

    /// Replay includes audit and trace rows that no TUI panel draws. Their
    /// payloads can carry full hook commands, so avoid building a JSON tree.
    fn ignoredLine(line: []const u8) bool {
        return std.mem.startsWith(u8, line, "{\"type\":\"hook.executed\"") or
            std.mem.startsWith(u8, line, "{\"type\":\"trace.span_start\"") or
            std.mem.startsWith(u8, line, "{\"type\":\"trace.span_end\"") or
            std.mem.startsWith(u8, line, "{\"type\":\"host.call\"");
    }

    /// The parser owns the envelope until this call returns. Reducers retain only display state.
    pub fn applyLine(s: *State, line: []const u8) !bool {
        if (ignoredLine(line)) return false;
        const parsed = std.json.parseFromSlice(Val, s.allocator, line, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return false,
        };
        defer parsed.deinit();
        if (parsed.value != .object) return false;
        protocol.checkVersion(parsed.value.object) catch {
            try s.notice("Unsupported daemon protocol version. Run pylon-agent daemon restart.");
            return true;
        };
        const event = json.text(parsed.value, "type");
        const p = json.get(parsed.value, "payload");
        if (event.len == 0 or p != .object) return false;
        const seq = json.int(parsed.value, "seq");
        const session_id = json.text(parsed.value, "session_id");
        const requires_session = eq(u8, event, "daemon.status") or eq(u8, event, "session.snapshot") or eq(u8, event, "turn.finished");
        if (s.session_attached and eq(u8, session_id, s.session_id) and eq(u8, event, "user.message")) s.prepared_plan = null;
        if (eq(u8, event, "workspace.selected")) {
            if (s.connection != .selecting) return false;
            s.protocol_version = if (parsed.value.object.contains("version")) protocol.version else null;
            s.supports_review_target = json.flag(p, "review_target");
            if (s.requested_session) |id| {
                try s.request("session.attach", .{ .session_id = id });
            } else {
                try s.request("session.create", .{ .title = "New PTC Session", .subagent_effort = s.startup_subagent_effort });
            }
            // Session-scoped requests on an unattached socket implicitly attach "latest".
            // Wait for the requested session's snapshot before querying its kernel.
            try s.request("config.get", .{});
            s.connection = .connected;
            if (s.panel == .models) try panels_api.refreshModels(s);
        } else if (eq(u8, event, "session.attached")) {
            const id = json.text(p, "session_id");
            if (id.len == 0) return false;
            try s.attach(id);
            launch.attached(s);
            if (s.panel == .sessions) try s.refreshSessions();
        } else if ((requires_session or session_id.len != 0) and (!s.session_attached or !eq(u8, session_id, s.session_id))) {
            return false;
        } else if (seq == 0 and try s.mcp_ui.receive(s, event, p)) {
            return true;
        } else if (seq == 0 and s.session_attached and std.mem.startsWith(u8, event, "consult.")) {
            try s.side.receive(s, event, p);
        } else if (eq(u8, event, "prompt.queue_state")) {
            try s.queued.receive(s, p);
        } else if (eq(u8, event, "prompt.queue_cleared")) {
            const cleared = try std.json.parseFromValueLeaky(@import("../../../core/protocol/pending.zig").Cleared, s.a(), p, .{ .ignore_unknown_fields = true });
            try s.noticeFmt("Queue cleared · {d} steering · {d} follow-up", .{ cleared.steering.len, cleared.followUp.len });
        } else if (eq(u8, event, "prompt.queue_result")) {
            try s.queued.result(s, json.text(p, "status"));
        } else if (eq(u8, event, "factory.activity")) {
            try @import("factory.zig").activity(s, p);
        } else if (eq(u8, event, "session.archive_changed")) {
            try s.noticeFmt("Session {s} {s}.", .{ json.text(p, "session_id"), if (json.flag(p, "archived")) "archived" else "restored" });
            if (s.panel == .sessions) try s.refreshSessions();
        } else if (eq(u8, event, "rpc.flushed")) {
            if (eq(u8, json.text(p, "request_id"), "config.save")) s.awaiting_config_save = true;
            return false;
        } else if (eq(u8, event, "session.snapshot")) {
            s.replaying = false;
            s.supports_gate = json.flag(p, "turn_gate");
            inline for (.{ "workspace", "model", "subagent_model", "mode", "sandbox", "title" }) |key| {
                const value = json.get(p, key);
                if (value == .string and !eq(u8, @field(s, key), value.string)) @field(s, key) = try s.str(value.string);
            }
            inline for (.{ "skills_total", "mcp_ready", "mcp_enabled", "mcp_failed" }) |key| {
                const v = json.get(p, key);
                if (v == .integer) @field(s, key) = v.integer;
            }
            inline for (.{
                .{ "input_tokens", "total_input_tokens" },
                .{ "output_tokens", "total_output_tokens" },
                .{ "cache_read_tokens", "total_cache_read_tokens" },
                .{ "cache_creation_tokens", "total_cache_creation_tokens" },
            }) |pair| {
                const v = json.get(p, pair[0]);
                if (v == .integer) @field(s, pair[1]) = @intCast(@max(0, v.integer));
            }
            if (json.get(p, "cache_reported") == .bool) s.cache_reported = json.flag(p, "cache_reported");
            if (json.get(p, "prefix_frozen") == .bool) s.prefix_frozen = json.flag(p, "prefix_frozen");
            const visible = json.get(p, "skills_model_visible");
            if (visible == .integer) s.skills_count = visible.integer else if (json.get(p, "skills_count") == .integer) s.skills_count = json.int(p, "skills_count");
            const d = json.get(p, "max_depth");
            if (d == .integer) s.max_depth = std.math.cast(u32, d.integer) orelse s.max_depth;
            if (json.get(p, "busy") == .bool) {
                const busy = json.flag(p, "busy");
                if (busy and !s.busy) s.settled_status = .idle;
                s.busy = busy;
                s.terminal_status = if (busy) .working else s.settled_status;
            }
            if (json.flag(p, "kernel_alive")) try s.request("vars.request", .{});
            try s.autonomous.ready(s, p);
            if (s.launch_message) |message| {
                s.launch_message = null;
                if (s.autonomous.options != null) {
                    if (s.busy or s.pending_turn) try s.notice("Session busy. Autonomous prompt was not sent.") else try s.autonomous.submit(s, message, &.{});
                } else try s.request("prompt.submit", .{ .text = message, .literal = true });
            }
            if (json.get(p, "context_breakdown") == .object) s.context_breakdown = parseBreakdown(json.get(p, "context_breakdown"));
            const billing = json.get(p, "billing");
            if (billing == .object) {
                const own = json.get(billing, "own");
                if (own == .object and json.int(own, "requests") > 0) {
                    const known = json.get(own, "known_cost_usd");
                    if (number(json.get(known, "total"))) |total| s.session_cost_usd = total;
                }
            }
            s.updateContext(p);
            try launch.ready(s, p, false);
            if (s.show_context) {
                s.show_context = false;
                const sub_part = if (s.subagent_model.len > 0) try s.a().print(" · sub:{s}", .{s.subagent_model}) else "";
                const hit = s.cacheHitPercent();
                const cache_part = if (hit) |pct|
                    try s.a().print(" (in {d} · cache {d} [{d}%] · out {d})", .{ s.total_input_tokens, s.total_cache_read_tokens, pct, s.total_output_tokens })
                else if (s.total_input_tokens > 0 or s.total_output_tokens > 0)
                    try s.a().print(" (in {d} · out {d})", .{ s.total_input_tokens, s.total_output_tokens })
                else
                    "";
                const prefix_part = if (s.prefix_frozen) "frozen" else "unfrozen";
                const budget = if (json.int(p, "compact_threshold_tokens") > 0) blk: {
                    const last = if (json.get(p, "context_input_tokens") == .integer)
                        try s.a().print("{d}", .{json.int(p, "context_input_tokens")})
                    else
                        "unknown";
                    break :blk try s.a().print("last input {s} / {d} tokens · history {d} bytes", .{ last, json.int(p, "compact_threshold_tokens"), json.int(p, "history_bytes") });
                } else try s.a().print("history {d} / {d} bytes", .{ json.int(p, "history_bytes"), json.int(p, "compact_threshold") });
                var scratch = std.heap.ArenaAllocator.init(s.allocator);
                defer scratch.deinit();
                try s.noticeFmt("{s} · {s}{s} · {s}\n{d} tokens{s} · prefix: {s}\n{s} · {d} turns{s}", .{
                    s.title,
                    s.model,
                    sub_part,
                    s.mode,
                    json.int(p, "total_tokens"),
                    cache_part,
                    prefix_part,
                    budget,
                    json.int(p, "turn_count"),
                    try sessions.describeChildren(s, scratch.allocator(), p),
                });
            }
        } else if (eq(u8, event, "mode.changed")) {
            s.mode = try s.str(json.text(p, "mode"));
            s.prepared_plan = null;
        } else if (eq(u8, event, "daemon.status")) {
            const was_busy = s.busy;
            const phase = json.text(p, "state");
            if (eq(u8, phase, "running")) {
                s.busy = true;
                s.settled_status = .idle;
                s.terminal_status = .working;
            } else if (eq(u8, phase, "idle")) {
                s.busy = false;
                s.terminal_status = s.settled_status;
                for (s.entries.items) |*e| if (e.kind == .user and e.pending_echo) {
                    e.pending_echo = false;
                };
            } else return false;
            if (s.panel == .sessions and was_busy != s.busy) try s.refreshSessions();
        } else if (eq(u8, event, "plan.ready")) {
            s.prepared_plan = null;
            var i = s.entries.items.len;
            while (i > 0) {
                i -= 1;
                const entry = s.entries.items[i];
                if (entry.kind == .user) break;
                if (entry.kind == .assistant and !entry.private and entry.text.len > 0) {
                    s.prepared_plan = entry.text;
                    try s.notice("Run /plan implement to start a fresh execution session with this plan.");
                    break;
                }
            }
        } else if (eq(u8, event, "turn.finished")) {
            s.autonomous.in_flight = false;
            const outcome = json.text(p, "outcome");
            s.settled_status = if (eq(u8, outcome, "completed"))
                .done
            else if (eq(u8, outcome, "failed"))
                .@"error"
            else if (eq(u8, outcome, "interrupted"))
                .idle
            else
                return false;
            // A queued follow-up can retain the busy slot after this turn finishes.
            if (!s.busy) s.terminal_status = s.settled_status;
        } else if (eq(u8, event, "turn.accepted")) {
            s.turn_accepted = s.pending_turn;
            s.pending_turn = false;
            if (s.turn_accepted) {
                if (s.pending_echo_text) |echo_text| {
                    s.pending_echo_text = null;
                    try s.entries.append(s.allocator, .{ .kind = .user, .id = "user-pending", .text = try s.estr(echo_text), .pending_echo = true });
                }
            } else {
                s.pending_echo_text = null;
            }
        } else if (eq(u8, event, "error")) {
            if (seq == 0) s.drafts.resetAdmission();
            if (try panels_api.apply(s, event, p)) return true;
            const message = json.text(p, "message");
            if (seq == 0 and (std.mem.startsWith(u8, message, "prompt.queue") or std.mem.startsWith(u8, message, "prompt.steer"))) s.queued.cancelRequest();
            if (seq == 0 and s.panel == .shells and (std.mem.startsWith(u8, message, "Kernel ") or std.mem.startsWith(u8, message, "kernel.bash"))) s.panel = .none;
            if (seq == 0 and s.panel == .plugins and (std.mem.startsWith(u8, message, "plugins.") or
                std.mem.startsWith(u8, message, "Plugin '") or std.mem.startsWith(u8, message, "mcp.set_enabled failed") or
                std.mem.startsWith(u8, message, "mcp.list failed") or std.mem.startsWith(u8, message, "workspace.reload failed")))
            {
                s.plugin_ui.message = try s.a().print("Error · {s}", .{message});
                return true;
            }
            if (seq == 0 and s.new_session != null) launch.clear(s);
            if (seq == 0 and (s.panel == .factory or s.panel == .factory_runs) and std.mem.startsWith(u8, message, "Factory:")) s.panel = .none;
            if (seq == 0 and s.panel == .traces) s.panel = .none;
            if (seq == 0 and s.panel == .heartbeats and std.mem.startsWith(u8, message, "heartbeat.")) s.panel = .none;
            if (seq == 0 and std.mem.startsWith(u8, message, "session.list failed:")) s.sessions_in_flight = false;
            if (seq == 0 and s.panel == .sessions and (std.mem.startsWith(u8, message, "session.list failed:") or std.mem.startsWith(u8, message, "session.rename failed:"))) {
                s.session_browser_error = try s.str(message);
                return true;
            }
            if (seq == 0) {
                s.replaying = false;
                if (s.pending_turn) s.autonomous.in_flight = false;
                s.awaiting_config_save = false;
                s.panels.setting_pending = null;
                panels_api.resolutionError(&s.panels, json.text(p, "message"));
            }
            s.pending_turn = false;
            s.pending_echo_text = null;
            s.show_context = false;
            s.requested_tasks = false;
            const msg = json.text(p, "message");
            if (seq == 0 and std.mem.startsWith(u8, msg, "session.transcript failed: ")) s.share_pending = false;
            try s.entries.append(s.allocator, .{ .kind = .system, .text = try s.estr(if (msg.len == 0) "Error" else msg), .tone = .@"error" });
        } else if (try sessions.apply(s, event, p)) {
            if (eq(u8, event, "session.renamed") and json.text(p, "session_id").len == 0) try launch.ready(s, p, true);
        } else if (try panels_api.apply(s, event, p)) {
            if (eq(u8, event, "session.list_result")) s.sessions_in_flight = false;
            if (s.panel == .plugins and eq(u8, event, "mcp.state")) try @import("resources.zig").connectionsChanged(s);
            if (s.panel == .sessions and eq(u8, event, "rlm.tree_update") and !s.sessions_in_flight) try s.refreshSessions();
        } else if (try @import("../client_host.zig").apply(s, event, p)) {} else {
            if (eq(u8, event, "turn.outcome")) try s.autonomous.observe(s, p);
            if (seq == 0 and eq(u8, event, "prompt.received")) {
                s.drafts.received();
                if (s.queued.submitting) {
                    s.queued.submitting = false;
                    s.turn_accepted = true;
                }
            }
            const previous_count = s.entries.items.len;
            const changed = try timeline.apply(s, event, p, seq);
            if (changed and (eq(u8, event, "compact.summary") or eq(u8, event, "consult.cleared"))) s.timeline_generation +%= 1;
            if (changed and s.entries.items.len <= previous_count and !eq(u8, event, "llm.usage")) s.transcript_revision +%= 1;
            return changed;
        }
        return true;
    }

    pub fn averageSpeed(s: *const State) f64 {
        if (s.measured_ms == 0) return 0;
        return @as(f64, @floatFromInt(s.measured_tokens)) * 1000 / @as(f64, @floatFromInt(s.measured_ms));
    }

    pub fn recordContext(s: *State, used: i64, limit: i64) void {
        if (used < 0 or limit <= 0) return;
        s.context_tokens = @intCast(used);
        s.context_limit_tokens = @intCast(limit);
        const pct: u8 = @intCast(@min(100, @divTrunc(@as(i64, used) * 100 + @divTrunc(limit, 2), limit)));
        if (s.usage_history_len < s.usage_history.len) {
            s.usage_history[s.usage_history_len] = pct;
            s.usage_history_len += 1;
        } else {
            std.mem.copyForwards(u8, s.usage_history[0 .. s.usage_history.len - 1], s.usage_history[1..]);
            s.usage_history[s.usage_history.len - 1] = pct;
        }
    }

    pub fn updateContext(s: *State, p: Val) void {
        const tokens = json.int(p, "compact_threshold_tokens") > 0;
        const threshold = json.int(p, if (tokens) "compact_threshold_tokens" else "compact_threshold");
        const key = if (tokens) "context_input_tokens" else "history_bytes";
        if (tokens and json.get(p, key) != .integer) s.ctx_percent = 0;
        if (threshold > 0 and json.get(p, key) == .integer) {
            const used: i128 = @max(0, json.int(p, key));
            s.ctx_percent = @intCast(@min(100, @divTrunc(used * 100 + @divTrunc(threshold, 2), threshold)));
            if (tokens) s.recordContext(json.int(p, key), threshold);
        }
    }

    pub fn cacheHitPercent(s: *const State) ?u8 {
        if (!s.cache_reported or s.total_input_tokens == 0) return null;
        return @intCast(@min(100, (s.total_cache_read_tokens * 100 + s.total_input_tokens / 2) / s.total_input_tokens));
    }
};

test "terminal status events require an envelope for the attached session" {
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    const frames = .{
        .{ "session.snapshot", "{\"busy\":true,\"model\":\"other\",\"kernel_alive\":true}" },
        .{ "daemon.status", "{\"state\":\"running\"}" },
        .{ "turn.finished", "{\"outcome\":\"failed\"}" },
    };
    inline for (frames) |frame| {
        try std.testing.expect(!try s.applyLine("{\"type\":\"" ++ frame[0] ++ "\",\"session_id\":\"s\",\"payload\":" ++ frame[1] ++ "}"));
    }
    _ = try s.applyLine("{\"type\":\"session.attached\",\"session_id\":\"s\",\"payload\":{\"session_id\":\"s\"}}");
    inline for (frames) |frame| {
        inline for (.{ "", "\"session_id\":\"\",", "\"session_id\":\"other\"," }) |session| {
            try std.testing.expect(!try s.applyLine("{\"type\":\"" ++ frame[0] ++ "\"," ++ session ++ "\"payload\":" ++ frame[1] ++ "}"));
        }
    }
    try std.testing.expectEqual(.idle, s.terminal_status);
    try std.testing.expect(!s.busy);
    try std.testing.expectEqualStrings("", s.model);
    try std.testing.expectEqual(0, s.outbound.items.len);
}

test "terminal status follows the attached session and publishes outcomes when it becomes idle" {
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    const running = "{\"type\":\"daemon.status\",\"session_id\":\"s\",\"payload\":{\"state\":\"running\"}}";
    const idle = "{\"type\":\"daemon.status\",\"session_id\":\"s\",\"payload\":{\"state\":\"idle\"}}";
    const done = "{\"type\":\"turn.finished\",\"session_id\":\"s\",\"payload\":{\"outcome\":\"completed\"}}";
    const failed = "{\"type\":\"turn.finished\",\"session_id\":\"s\",\"payload\":{\"outcome\":\"failed\"}}";
    _ = try s.applyLine("{\"type\":\"session.attached\",\"payload\":{\"session_id\":\"s\"}}");
    _ = try s.applyLine("{\"type\":\"session.snapshot\",\"session_id\":\"s\",\"payload\":{\"busy\":true}}");
    _ = try s.applyLine(done);
    try std.testing.expectEqual(.working, s.terminal_status);
    _ = try s.applyLine(running);
    _ = try s.applyLine(failed);
    _ = try s.applyLine(idle);
    try std.testing.expectEqual(.@"error", s.terminal_status);
    _ = try s.applyLine(running);
    _ = try s.applyLine(done);
    try std.testing.expect(!try s.applyLine("{\"type\":\"turn.finished\",\"session_id\":\"child\",\"payload\":{\"outcome\":\"failed\"}}"));
    _ = try s.applyLine(idle);
    try std.testing.expectEqual(.done, s.terminal_status);
    _ = try s.applyLine("{\"type\":\"session.attached\",\"payload\":{\"session_id\":\"new\"}}");
    try std.testing.expectEqual(.idle, s.terminal_status);
    try std.testing.expect(!try s.applyLine(failed));
    _ = try s.applyLine("{\"type\":\"daemon.status\",\"session_id\":\"new\",\"payload\":{\"state\":\"running\"}}");
    _ = try s.applyLine("{\"type\":\"turn.finished\",\"session_id\":\"new\",\"payload\":{\"outcome\":\"interrupted\"}}");
    _ = try s.applyLine("{\"type\":\"daemon.status\",\"session_id\":\"new\",\"payload\":{\"state\":\"idle\"}}");
    try std.testing.expectEqual(.idle, s.terminal_status);
    s.disconnected();
    try std.testing.expect(!try s.applyLine(running));
    try std.testing.expectEqual(.idle, s.terminal_status);
}

test "reasoning and answer completions reconcile with interleaved live rows" {
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    _ = try s.applyLine("{\"type\":\"llm.reasoning_delta\",\"payload\":{\"delta\":\"Thinking\"}}");
    _ = try s.applyLine("{\"type\":\"llm.text_delta\",\"payload\":{\"delta\":\"Answer\"}}");
    _ = try s.applyLine("{\"type\":\"consult.answer\",\"payload\":{\"text\":\"Side reply\"}}");
    _ = try s.applyLine("{\"type\":\"llm.reasoning_done\",\"payload\":{\"text\":\"Thought\"}}");
    _ = try s.applyLine("{\"type\":\"llm.text_done\",\"payload\":{\"text\":\"Final answer\"}}");
    try std.testing.expectEqual(3, s.entries.items.len);
    try std.testing.expectEqualStrings("Thought", s.entries.items[0].text);
    try std.testing.expectEqualStrings("Final answer", s.entries.items[1].text);
    try std.testing.expect(s.entries.items[0].complete and s.entries.items[1].complete);
    try std.testing.expectEqual(2, s.transcript_revision);
    _ = try s.applyLine("{\"type\":\"consult.cleared\",\"payload\":{\"text\":\"cleared\"}}");
    try std.testing.expectEqual(3, s.entries.items.len);
    try std.testing.expectEqualStrings("/btw · cleared", s.entries.getLast().text);
    try std.testing.expectEqual(3, s.transcript_revision);
}

test "transcript revision covers edits, empty completions, and replacements within a frame" {
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    const delta = "{\"type\":\"llm.text_delta\",\"payload\":{\"delta\":\"Hello\"}}";
    const done = "{\"type\":\"llm.text_done\",\"payload\":{}}";
    const compact = "{\"type\":\"compact.summary\",\"payload\":{\"summary\":\"recap\"}}";
    _ = try s.applyLine(delta);
    try std.testing.expectEqual(0, s.transcript_revision);
    _ = try s.applyLine(delta);
    try std.testing.expectEqual(1, s.transcript_revision);
    try std.testing.expect(try s.applyLine(done));
    try std.testing.expectEqual(2, s.transcript_revision);
    try std.testing.expect(s.entries.getLast().complete);
    try std.testing.expectEqualStrings("HelloHello", s.entries.getLast().text);
    try std.testing.expect(!try s.applyLine(done));
    _ = try s.applyLine("{\"type\":\"llm.usage\",\"payload\":{\"output_tokens\":1,\"elapsed_ms\":10}}");
    try std.testing.expectEqual(2, s.transcript_revision);
    _ = try s.applyLine(compact);
    try std.testing.expectEqual(3, s.transcript_revision);
    try std.testing.expectEqual(1, s.entries.items.len);
    _ = try s.applyLine("{\"type\":\"ptc.exec_start\",\"payload\":{\"id\":\"a\"}}");
    _ = try s.applyLine("{\"type\":\"ptc.stdout_delta\",\"payload\":{\"id\":\"a\",\"chunk\":\"output\"}}");
    try std.testing.expectEqual(4, s.transcript_revision);
    _ = try s.applyLine("{\"type\":\"ptc.exec_end\",\"payload\":{\"id\":\"a\",\"ok\":true}}");
    try std.testing.expectEqual(5, s.transcript_revision);
    try std.testing.expect(s.entries.getLast().complete);
    _ = try s.applyLine(compact);
    _ = try s.applyLine(delta);
    try std.testing.expectEqual(2, s.entries.items.len);
    try std.testing.expectEqual(6, s.transcript_revision);
}

test "new session waits for its own attach and rename, and only submits the initial prompt once" {
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.io = std.testing.io;
    s.connection = .connected;
    const opts = launch.Options{ .name = "Audit", .prompt = "!literal" };
    try launch.begin(&s, opts);
    _ = try s.applyLine("{\"type\":\"session.attached\",\"payload\":{\"session_id\":\"unrelated\"}}");
    try std.testing.expect(s.new_session == null);
    try launch.begin(&s, opts);
    _ = try s.applyLine("{\"type\":\"error\",\"payload\":{\"message\":\"session.create failed\"}}");
    try std.testing.expect(s.new_session == null);

    try launch.begin(&s, opts);
    const id = s.new_session.?.id;
    const attach = try std.testing.allocator.print("{{\"type\":\"session.attached\",\"payload\":{{\"session_id\":\"{s}\"}}}}", .{id});
    defer std.testing.allocator.free(attach);
    _ = try s.applyLine(attach);
    s.outbound.clearRetainingCapacity();
    const snap = try s.a().print("{{\"type\":\"session.snapshot\",\"session_id\":\"{s}\",\"payload\":{{}}}}", .{id});
    _ = try s.applyLine(snap);
    _ = try s.applyLine(snap);
    try std.testing.expectEqualStrings("{\"type\":\"session.rename\",\"payload\":{\"title\":\"Audit\"}}\n", s.outbound.items);
    s.outbound.clearRetainingCapacity();
    _ = try s.applyLine("{\"type\":\"session.renamed\",\"session_id\":\"unrelated\",\"payload\":{\"title\":\"Audit\"}}");
    try std.testing.expectEqual(0, s.outbound.items.len);
    const rename = try s.a().print("{{\"type\":\"session.renamed\",\"session_id\":\"{s}\",\"payload\":{{\"title\":\"Audit\"}}}}", .{id});
    _ = try s.applyLine(rename);
    _ = try s.applyLine(rename);
    try std.testing.expectEqualStrings("{\"type\":\"prompt.submit\",\"payload\":{\"text\":\"!literal\",\"literal\":true,\"web_search\":false}}\n", s.outbound.items);
    try std.testing.expect(s.new_session == null);
}

test "turn.accepted displays optimistic user entry and reconciles with user.message" {
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    _ = try s.applyLine("{\"type\":\"session.attached\",\"session_id\":\"s1\",\"payload\":{\"session_id\":\"s1\"}}");

    // 1. turn.accepted before user.message appends pending_echo entry and reconciles in place.
    try s.submitWithImages("hello world", &.{});
    try std.testing.expect(s.pending_turn);
    try std.testing.expect(try s.applyLine("{\"type\":\"turn.accepted\",\"session_id\":\"s1\",\"payload\":{}}"));
    try std.testing.expect(s.turn_accepted);
    try std.testing.expect(!s.pending_turn);
    try std.testing.expectEqual(@as(usize, 1), s.entries.items.len);
    try std.testing.expectEqual(timeline.Kind.user, s.entries.items[0].kind);
    try std.testing.expect(s.entries.items[0].pending_echo);
    try std.testing.expectEqualStrings("hello world", s.entries.items[0].text);

    try std.testing.expect(try s.applyLine("{\"type\":\"user.message\",\"session_id\":\"s1\",\"seq\":7,\"payload\":{\"text\":\"hello world\"}}"));
    try std.testing.expectEqual(@as(usize, 1), s.entries.items.len);
    try std.testing.expect(!s.entries.items[0].pending_echo);
    try std.testing.expectEqualStrings("user-7", s.entries.items[0].id);
    try std.testing.expectEqualStrings("hello world", s.entries.items[0].text);
    try std.testing.expectEqual(@as(usize, 1), s.transcript_revision);

    // 2. user.message arriving before turn.accepted does not duplicate the entry.
    try s.submitWithImages("second", &.{});
    try std.testing.expect(try s.applyLine("{\"type\":\"user.message\",\"session_id\":\"s1\",\"seq\":8,\"payload\":{\"text\":\"second\"}}"));
    try std.testing.expectEqual(@as(usize, 2), s.entries.items.len);
    try std.testing.expect(try s.applyLine("{\"type\":\"turn.accepted\",\"session_id\":\"s1\",\"payload\":{}}"));
    try std.testing.expectEqual(@as(usize, 2), s.entries.items.len);

    // 3. error rejection clears pending_echo_text without adding a user entry.
    try s.submitWithImages("rejected", &.{});
    try std.testing.expect(s.pending_echo_text != null);
    try std.testing.expect(try s.applyLine("{\"type\":\"error\",\"session_id\":\"s1\",\"seq\":0,\"payload\":{\"message\":\"busy\"}}"));
    try std.testing.expect(s.pending_echo_text == null);
    try std.testing.expectEqual(@as(usize, 3), s.entries.items.len);
    try std.testing.expectEqual(timeline.Kind.system, s.entries.items[2].kind);

    // 4. shell.exec + turn.accepted does not add a user entry.
    try s.submitShell("ls");
    try std.testing.expect(try s.applyLine("{\"type\":\"turn.accepted\",\"session_id\":\"s1\",\"payload\":{}}"));
    try std.testing.expectEqual(@as(usize, 3), s.entries.items.len);
}

test "cache hit metrics, prefix_frozen, subagent_model and /context summary update from snapshots and usage" {
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    _ = try s.applyLine("{\"type\":\"session.attached\",\"session_id\":\"s1\",\"payload\":{\"session_id\":\"s1\"}}");
    try std.testing.expectEqual(@as(?u8, null), s.cacheHitPercent());

    try s.submit("/context");
    _ = try s.applyLine("{\"type\":\"session.snapshot\",\"session_id\":\"s1\",\"payload\":{\"title\":\"Demo\",\"model\":\"claude-opus\",\"subagent_model\":\"claude-haiku\",\"mode\":\"ask\",\"total_tokens\":1200,\"input_tokens\":1000,\"output_tokens\":200,\"cache_read_tokens\":850,\"cache_creation_tokens\":100,\"cache_reported\":true,\"prefix_frozen\":true,\"history_bytes\":512,\"compact_threshold\":1024,\"turn_count\":3}}");
    try std.testing.expectEqual(@as(?u8, 85), s.cacheHitPercent());
    try std.testing.expect(s.prefix_frozen);
    try std.testing.expectEqualStrings("claude-haiku", s.subagent_model);
    const ctx_notice = s.entries.getLast().text;
    try std.testing.expect(std.mem.indexOf(u8, ctx_notice, "sub:claude-haiku") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx_notice, "cache 850 [85%]") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx_notice, "prefix: frozen") != null);
    try std.testing.expect(std.mem.indexOf(u8, ctx_notice, "cost unknown") != null);

    _ = try s.applyLine("{\"type\":\"llm.usage\",\"session_id\":\"s1\",\"payload\":{\"elapsed_ms\":100,\"output_tokens\":50,\"total_input_tokens\":2000,\"total_output_tokens\":250,\"total_cache_read_tokens\":1800,\"total_cache_creation_tokens\":100,\"cache_reported\":true,\"prefix_frozen\":true}}");
    try std.testing.expectEqual(@as(?u8, 90), s.cacheHitPercent());
}

test "/context sums each child once across a model switch and labels unknown costs" {
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    _ = try s.applyLine(
        \\{"type":"session.attached","session_id":"root","payload":{"session_id":"root"}}
    );
    _ = try s.applyLine(
        \\{"type":"rlm.tree_update","session_id":"root","payload":{"nodes":[{"name":"child","session_id":"c","parent_session_id":"root","status":"done","billing":{"own":{"input_tokens":100,"output_tokens":4,"requests":1,"known_cost_usd":{"total":0.02}},"by_model":[{"provider":"responses","model":"mo","usage":{"input_tokens":100,"output_tokens":4,"requests":1,"known_cost_usd":{"total":0.02}}}]}},{"name":"leaf","session_id":"d","parent_session_id":"c","status":"done","billing":{"own":{"input_tokens":10,"requests":1,"unpriced_requests":1},"by_model":[{"provider":"anthropic","model":"other","usage":{"input_tokens":10,"requests":1,"unpriced_requests":1}}]}}]}}
    );
    try s.submit("/context");
    _ = try s.applyLine(
        \\{"type":"session.snapshot","session_id":"root","payload":{"session_id":"root","input_tokens":50,"output_tokens":2,"total_tokens":52,"billing":{"own":{"input_tokens":50,"output_tokens":2,"cache_read_tokens":12,"cache_creation_tokens":8,"requests":1,"known_cost_usd":{"total":0.1}},"by_model":[{"provider":"responses","model":"mo","usage":{"input_tokens":50,"output_tokens":2,"requests":1,"known_cost_usd":{"total":0.1}}}]}}}
    );
    const text = s.entries.getLast().text;
    for ([_][]const u8{
        "Uncached input 30 · cache read 12 · cache write 8 · output 2",
        "child → leaf · done",
        "Session tree · 166 tokens · est. $0.120000 known + 1 unpriced",
        "responses/mo · 156 tokens · est. $0.120000",
        "anthropic/other · 10 tokens · cost unknown",
    }) |part| try std.testing.expect(std.mem.indexOf(u8, text, part) != null);
}

test {
    _ = @import("state_commands.zig");
    _ = @import("state_timeline.zig");
    _ = @import("state_session.zig");
    _ = @import("state_panels.zig");
    _ = @import("../client_host.zig");
}

test "autonomous startup uses the acknowledged root once and never crosses a session switch" {
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    s.autonomous.options = .{ .gates = &.{"test -f done"}, .max_turns = 2 };
    s.launch_message = "!literal";
    _ = try s.applyLine("{\"type\":\"session.attached\",\"payload\":{\"session_id\":\"one\"}}");
    const snapshot = "{\"type\":\"session.snapshot\",\"session_id\":\"one\",\"payload\":{\"turn_autonomous\":true}}";
    _ = try s.applyLine(snapshot);
    _ = try s.applyLine(snapshot);
    try std.testing.expectEqual(1, std.mem.count(u8, s.outbound.items, "prompt.submit"));
    try std.testing.expect(std.mem.indexOf(u8, s.outbound.items, "\"gates\":[\"test -f done\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, s.outbound.items, "\"literal\":true") != null);
    try s.submit("/autonomous off");
    try std.testing.expect(std.mem.indexOf(u8, s.outbound.items, "stream.interrupt") != null);
    try std.testing.expect(s.autonomous.options == null);
    try s.submit("/autonomous on");
    try std.testing.expect(s.autonomous.options != null);
    _ = try s.applyLine("{\"type\":\"session.attached\",\"payload\":{\"session_id\":\"two\"}}");
    try std.testing.expect(s.autonomous.options == null);
}

test "replaying tracks history replay until snapshot, direct error, or disconnect" {
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    try std.testing.expect(!s.replaying);

    _ = try s.applyLine("{\"type\":\"session.attached\",\"session_id\":\"s1\",\"payload\":{\"session_id\":\"s1\"}}");
    try std.testing.expect(s.replaying);

    // Replayed timeline items and journal errors (seq > 0) keep replaying active.
    _ = try s.applyLine("{\"type\":\"user.message\",\"session_id\":\"s1\",\"seq\":1,\"payload\":{\"text\":\"hi\"}}");
    try std.testing.expect(s.replaying);
    _ = try s.applyLine("{\"type\":\"error\",\"session_id\":\"s1\",\"seq\":2,\"payload\":{\"message\":\"past failure\"}}");
    try std.testing.expect(s.replaying);

    // Snapshot for the attached session finishes replay.
    _ = try s.applyLine("{\"type\":\"session.snapshot\",\"session_id\":\"s1\",\"payload\":{}}");
    try std.testing.expect(!s.replaying);

    // A direct replay/attach error (seq == 0) also finishes replay.
    _ = try s.applyLine("{\"type\":\"session.attached\",\"session_id\":\"s2\",\"payload\":{\"session_id\":\"s2\"}}");
    try std.testing.expect(s.replaying);
    _ = try s.applyLine("{\"type\":\"error\",\"session_id\":\"s2\",\"seq\":0,\"payload\":{\"message\":\"Replay failed\"}}");
    try std.testing.expect(!s.replaying);

    // Disconnecting while replaying clears the flag.
    _ = try s.applyLine("{\"type\":\"session.attached\",\"session_id\":\"s3\",\"payload\":{\"session_id\":\"s3\"}}");
    try std.testing.expect(s.replaying);
    s.disconnected();
    try std.testing.expect(!s.replaying);
}

test "usage panel state captures context breakdown, cost and history from snapshot and llm.usage" {
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    _ = try s.applyLine(
        \\{"type":"session.attached","session_id":"u","payload":{"session_id":"u"}}
    );
    _ = try s.applyLine(
        \\{"type":"session.snapshot","session_id":"u","payload":{"model":"gpt-5.4","input_tokens":50000,"output_tokens":1000,"cache_read_tokens":20000,"cache_reported":true,"context_input_tokens":79000,"compact_threshold_tokens":128000,"context_breakdown":{"system_tokens":8200,"tools_tokens":3100,"messages_tokens":67700},"billing":{"own":{"requests":1,"known_cost_usd":{"total":0.34}}}}}
    );
    try std.testing.expectEqual(@as(u64, 79_000), s.context_tokens);
    try std.testing.expectEqual(@as(u64, 128_000), s.context_limit_tokens);
    try std.testing.expectEqual(@as(u8, 62), s.ctx_percent);
    try std.testing.expectEqual(@as(u64, 8_200), s.context_breakdown.?.system_tokens);
    try std.testing.expectEqual(@as(u64, 3_100), s.context_breakdown.?.tools_tokens);
    try std.testing.expectEqual(@as(u64, 67_700), s.context_breakdown.?.messages_tokens);
    try std.testing.expectEqual(@as(?f64, 0.34), s.session_cost_usd);
    try std.testing.expectEqual(@as(u8, 1), s.usage_history_len);

    _ = try s.applyLine(
        \\{"type":"llm.usage","session_id":"u","payload":{"input_tokens":100,"output_tokens":50,"total_input_tokens":94800,"total_output_tokens":1800,"total_cache_read_tokens":31400,"cache_reported":true,"context_input_tokens":80000,"compact_threshold_tokens":128000,"context_breakdown":{"system_tokens":8000,"tools_tokens":3000,"messages_tokens":69000},"billing":{"own":{"requests":2,"known_cost_usd":{"total":0.5}}}}}
    );
    try std.testing.expectEqual(@as(u64, 80_000), s.context_tokens);
    try std.testing.expectEqual(@as(u8, 63), s.ctx_percent);
    try std.testing.expectEqual(@as(u64, 69_000), s.context_breakdown.?.messages_tokens);
    try std.testing.expectEqual(@as(?f64, 0.5), s.session_cost_usd);
    try std.testing.expectEqual(@as(u8, 2), s.usage_history_len);
    try std.testing.expectEqual(@as(u64, 94_800), s.total_input_tokens);
}
