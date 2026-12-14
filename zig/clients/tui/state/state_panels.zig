const TrustDecision = @FieldType(@FieldType(@import("../../../core/protocol/wire.zig").CommandPayload, "mcp.trust"), "decision");
const std = @import("std");
const j = @import("state_json.zig");
const Value = j.Value;
const Allocator = std.mem.Allocator;
const Parsed = std.json.Parsed(Value);
const eq = std.mem.eql;
const Tone = @import("state_timeline.zig").Tone;

pub const Panel = enum {
    none,
    vars,
    tasks,
    shells,
    heartbeats,
    factory,
    factory_runs,
    update,
    logs,
    traces,
    sessions,
    import_branches,
    tree,
    rewind,
    rlm,
    refine,
    skills,
    resources,
    plugins,
    mcp,
    config,
    models,
    effort,
    help,

    fn rowKey(panel: Panel) ?[]const u8 {
        return switch (panel) {
            .models => "models",
            .vars => "vars",
            .tasks => "tasks",
            .shells => "activities",
            .heartbeats => "heartbeats",
            .factory => "machines",
            .factory_runs => "runs",
            .traces => "rows",
            .sessions => "sessions",
            .import_branches => "branches",
            .tree => "rows",
            .rewind => "items",
            .rlm => "nodes",
            .skills => "skills",
            .resources, .plugins => "rows",
            .mcp => "servers",
            .refine => "proposals",
            else => null,
        };
    }
};

const Queue = std.ArrayList(Parsed);
fn remove(q: *Queue, key: []const u8, id: []const u8) void {
    for (q.items, 0..) |o, i| if (eq(u8, j.text(o.value, key), id)) {
        q.orderedRemove(i).deinit();
        break;
    };
}
fn clear(q: *Queue) void {
    for (q.items) |o| o.deinit();
    q.clearRetainingCapacity();
}
fn enqueue(q: *Queue, a: Allocator, v: Value) !void {
    const copy = try j.snapshot(a, v);
    errdefer copy.deinit();
    try q.append(a, copy);
}
pub const Panels = struct {
    a: Allocator,
    storage: [@typeInfo(Panel).@"enum".field_names.len]?Parsed = @splat(null),
    questions: Queue = .empty,
    question_sent: bool = false,
    approvals: Queue = .empty,
    approval_sent: bool = false,
    trust_requests: Queue = .empty,
    trust_sent: bool = false,
    shell_tail: ?Parsed = null,
    model_query: u64 = 0,
    model_loading: bool = false,
    model_error: []const u8 = "",
    catalog: @import("model_catalog.zig").Catalog = .{},
    setting_pending: ?enum { effort, tier, fast } = null,
    pub fn init(a: Allocator) Panels {
        return .{ .a = a };
    }
    pub fn deinit(p: *Panels) void {
        p.catalog.deinit();
        p.clearTail();
        for (&p.storage) |*slot| if (slot.*) |old| old.deinit();
        clear(&p.questions);
        clear(&p.approvals);
        clear(&p.trust_requests);
        p.questions.deinit(p.a);
        p.approvals.deinit(p.a);
        p.trust_requests.deinit(p.a);
    }
    fn drop(p: *Panels, panel: Panel) void {
        if (panel == .models) p.model_error = "";
        const slot = &p.storage[@backingInt(panel)];
        if (slot.*) |old| old.deinit();
        slot.* = null;
    }
    pub fn clearTail(p: *Panels) void {
        if (p.shell_tail) |tail| tail.deinit();
        p.shell_tail = null;
    }
    pub fn clearSession(p: *Panels) void {
        p.setting_pending = null;
        p.drop(.shells);
        p.clearTail();
        p.catalog.cycle_backward = null;
        p.drop(.resources);
        p.drop(.plugins);
        p.drop(.tree);
        p.drop(.import_branches);
        // The daemon republishes the attached session's skills, MCP state and task tree.
        inline for (.{ Panel.vars, .tasks, .rlm, .rewind, .refine, .skills, .mcp, .traces, .logs, .factory, .factory_runs, .heartbeats }) |panel| p.drop(panel);
        p.clearDecisions();
    }
    pub fn clearDecisions(p: *Panels) void {
        clear(&p.questions);
        clear(&p.approvals);
        clear(&p.trust_requests);
        p.question_sent = false;
        p.approval_sent = false;
        p.trust_sent = false;
    }
    pub fn set(p: *Panels, panel: Panel, v: Value) !void {
        const copy = try j.snapshot(p.a, v);
        p.drop(panel);
        p.storage[@backingInt(panel)] = copy;
    }
    /// Borrows the owned snapshot until the next update or reset of this panel.
    pub fn get(p: *const Panels, panel: Panel) Value {
        return if (p.storage[@backingInt(panel)]) |v| v.value else .null;
    }
    pub fn config(p: *const Panels) Value {
        return p.get(.config);
    }
    pub fn reasoningLevels(p: *const Panels) Value {
        return j.get(p.get(.models), "reasoning_levels");
    }
    pub fn modelStatus(p: *const Panels) []const u8 {
        if (p.model_loading) return "Loading models…";
        if (p.model_error.len > 0) return p.model_error;
        return if (p.rows(.models).len == 0) "No models returned · enter a model ID" else "";
    }
    pub fn hasDecision(p: *const Panels) bool {
        return p.question() != null or p.approval() != null or p.trust() != null;
    }
    pub fn question(p: *const Panels) ?Value {
        return if (p.questions.items.len != 0) p.questions.items[0].value else null;
    }
    fn finishQuestion(p: *Panels, id: []const u8) void {
        if (p.question()) |head| {
            if (eq(u8, j.text(head, "call_id"), id)) p.question_sent = false;
        }
        remove(&p.questions, "call_id", id);
    }
    pub fn approval(p: *const Panels) ?Value {
        return if (p.approvals.items.len != 0) p.approvals.items[0].value else null;
    }
    pub fn trust(p: *const Panels) ?Value {
        return if (p.trust_requests.items.len != 0) p.trust_requests.items[0].value else null;
    }
    pub fn rows(p: *const Panels, panel: Panel) []const Value {
        if (panel == .models and p.model_error.len > 0) return &.{};
        const key = panel.rowKey() orelse return &.{};
        return j.items(j.get(p.get(panel), key));
    }
    fn finishApproval(p: *Panels, id: []const u8) void {
        if (p.approval()) |head| {
            if (eq(u8, j.text(head, "call_id"), id)) p.approval_sent = false;
        }
        remove(&p.approvals, "call_id", id);
    }
    fn updateNodes(p: *Panels, v: Value) !void {
        const next = try j.snapshot(p.a, v);
        errdefer next.deinit();
        const a = next.arena.allocator();
        const nodes = j.get(next.value, "nodes");
        if (nodes == .array) for (nodes.array.items) |*node| {
            if (node.* != .object or j.get(node.*, "logs") == .array) continue;
            for (p.rows(.rlm)) |old| {
                if (!eq(u8, j.text(node.*, "session_id"), j.text(old, "session_id"))) continue;
                var logs = std.array_list.Managed(Value).init(a);
                for (j.items(j.get(old, "logs"))) |line| if (line == .string) {
                    try logs.append(.{ .string = try a.dupe(u8, line.string) });
                };
                try node.object.put(a, "logs", .{ .array = logs });
                break;
            }
        };
        p.drop(.rlm);
        p.storage[@backingInt(Panel.rlm)] = next;
    }
    fn childLog(p: *Panels, v: Value) !void {
        const snap = p.storage[@backingInt(Panel.rlm)] orelse return;
        const nodes = j.get(snap.value, "nodes");
        if (nodes != .array) return;
        const a = snap.arena.allocator();
        for (nodes.array.items) |*node| {
            if (node.* != .object or !eq(u8, j.text(node.*, "session_id"), j.text(v, "session_id"))) continue;
            var logs = j.get(node.*, "logs");
            if (logs != .array) logs = .{ .array = .init(a) };
            const max_lines = 200;
            const line = Value{ .string = try a.dupe(u8, j.text(v, "line")) };
            if (logs.array.items.len >= max_lines) {
                const discard = logs.array.items.len - (max_lines - 1);
                logs.array.replaceRangeAssumeCapacity(0, discard, &.{});
            }
            try logs.array.append(line);
            try node.object.put(a, "logs", logs);
            break;
        }
    }
};
// The native client tracks connectivity, transcript tones and status-bar counters.
// A host that supplies only request and notice can still use the panel reducer.
fn connected(s: anytype) bool {
    return !@hasField(@TypeOf(s.*), "connection") or s.connection == .connected;
}

fn notice(s: anytype, tone: Tone, comptime format: []const u8, args: anytype) !void {
    const message = try s.panels.a.print(format, args);
    defer s.panels.a.free(message);
    try s.notice(message);
    if (@hasField(@TypeOf(s.*), "entries")) s.entries.items[s.entries.items.len - 1].tone = tone;
}

pub fn openShells(s: anytype) !void {
    s.panels.drop(.shells);
    s.panels.clearTail();
    s.panel = .shells;
    try s.request("kernel.bash", .{ .action = .list });
}

pub fn apply(s: anytype, event: []const u8, v: Value) !bool {
    const Host = @TypeOf(s.*);
    const p = &s.panels;
    if (eq(u8, event, "kernel.bash_result")) {
        if (s.panel != .shells) return true;
        if (j.get(v, "error") == .string) {
            s.panel = .none;
            try s.notice(j.text(v, "error"));
        } else if (j.get(v, "activities") == .array) {
            try p.set(.shells, v);
        } else if (j.get(v, "tail") == .string) {
            p.clearTail();
            p.shell_tail = try j.snapshot(p.a, v);
        } else if (j.get(v, "killed") == .bool) {
            try openShells(s);
        } else return false;
        return true;
    }
    const lists = .{
        .{ "vars.snapshot", Panel.vars },
        .{ "session.list_result", Panel.sessions },
        .{ "heartbeat.list_result", Panel.heartbeats },
        .{ "turn.list_result", Panel.rewind },
        .{ "bg.task_update", Panel.tasks },
        .{ "rlm.tree_update", Panel.rlm },
        .{ "harness.refine_proposal", Panel.refine },
    };
    inline for (lists) |entry| {
        const name, const panel = entry;
        if (eq(u8, event, name)) {
            if (j.get(v, panel.rowKey().?) != .array) return false;
            if (panel == .rlm) try p.updateNodes(v) else try p.set(panel, v);
            if (panel == .refine) {
                if (p.rows(.refine).len == 0) {
                    s.panel = .none;
                    try s.notice("No refinement proposals to review.");
                } else s.panel = .refine;
            }
            return true;
        }
    }
    if (eq(u8, event, "question.request")) {
        const id = j.text(v, "call_id");
        if (id.len == 0 or j.text(v, "question").len == 0) return false;
        for (j.items(j.get(v, "options"))) |opt| if (opt != .string) return false;
        for (p.questions.items) |item| if (eq(u8, j.text(item.value, "call_id"), id)) return true;
        try enqueue(&p.questions, p.a, v);
    } else if (eq(u8, event, "question.resolved")) {
        p.finishQuestion(j.text(v, "call_id"));
    } else if (eq(u8, event, "approval.request")) {
        for (p.approvals.items) |item| if (eq(u8, j.text(item.value, "call_id"), j.text(v, "call_id"))) return true;
        try enqueue(&p.approvals, p.a, v);
    } else if (eq(u8, event, "approval.resolved")) {
        p.finishApproval(j.text(v, "call_id"));
    } else if (eq(u8, event, "mcp.trust_request")) {
        const name = j.text(v, "server");
        if (name.len == 0) return false;
        for (p.trust_requests.items) |*item| if (eq(u8, j.text(item.value, "server"), name)) {
            const updated = try j.snapshot(p.a, v);
            item.deinit();
            item.* = updated;
            return true;
        };
        try enqueue(&p.trust_requests, p.a, v);
    } else if (eq(u8, event, "config.snapshot")) {
        const previous = p.config();
        const had_config = previous == .object;
        const endpoint_changed = !eq(u8, j.text(previous, "provider"), j.text(v, "provider")) or
            !eq(u8, j.text(previous, "provider_id"), j.text(v, "provider_id")) or
            !eq(u8, j.text(previous, "base_url"), j.text(v, "base_url"));
        if (s.panel == .effort and (endpoint_changed or !eq(u8, s.model, j.text(v, "model")))) s.panel = .none;
        if (had_config and endpoint_changed and s.panel != .models) p.drop(.models);
        try p.set(.config, v);
        s.model = j.text(p.config(), "model");
        if (@hasField(Host, "subagent_model")) {
            const sub = j.text(p.config(), "subagent_model");
            if (!eq(u8, s.subagent_model, sub)) s.subagent_model = try s.str(sub);
        }
        if (@hasField(Host, "awaiting_config_save") and s.awaiting_config_save) {
            s.awaiting_config_save = false;
            const setting = p.setting_pending;
            p.setting_pending = null;
            const profile = j.text(v, "provider_id");
            try p.catalog.remember(p.a, if (profile.len != 0) profile else j.text(v, "provider"), s.model);
            if (j.flag(v, "session_only")) {
                var opts = s.launch_options orelse @import("../../../core/protocol/launch.zig").Options{};
                const id = j.text(v, "provider_id");
                if (!j.flag(v, "launch_key")) opts.api_key = null;
                opts.provider = id;
                opts.model = s.model;
                opts.thinking = j.text(v, "reasoning_effort");
                opts.service_tier = j.text(v, "service_tier");
                // A new chat resets the transcript arena. Invocation overrides
                // have the lifetime of this client, including reconnects.
                const saved = try opts.own(s.allocator);
                if (s.saved_launch) |old| old.deinit();
                s.saved_launch = saved;
                s.launch_options = saved.value;
                if (setting == null) try notice(s, .success, "Session model · {s}/{s} · effort {s} · tier {s}", .{ id, s.model, opts.thinking.?, opts.service_tier.? });
            }
            if (setting) |kind| {
                const tier = j.text(v, "service_tier");
                const applied = if (kind == .effort) j.text(v, "reasoning_effort") else tier;
                if (applied.len == 0) {
                    try notice(s, .warn, "The daemon did not confirm the model setting.", .{});
                    return true;
                }
                const scope: []const u8 = if (j.flag(v, "session_only")) " (session only)" else "";
                switch (kind) {
                    .effort => try notice(s, .success, "Thinking level: {s}{s}", .{ applied, scope }),
                    .tier => try notice(s, .success, "Service tier: {s}{s}", .{ tier, scope }),
                    .fast => try notice(s, .success, "Fast mode: {s}{s}", .{ if (eq(u8, tier, "priority")) "on" else "off", scope }),
                }
                return true;
            }
            if (j.flag(v, "session_only")) return true;
            const has_key = j.flag(v, "has_api_key");
            const effort = j.text(v, "reasoning_effort");
            const tier = j.text(v, "service_tier");
            const sub = j.text(v, "subagent_model");
            const sub_part = if (sub.len > 0) try s.a().print(" · subagent_model={s}", .{sub}) else "";
            const key = j.text(v, "api_key_masked");
            try notice(s, if (has_key) .success else .warn, "Saved API config (~/.pylon/config.json): model={s}{s} · effort={s} · tier={s} · base_url={s} · api_key={s}", .{
                s.model,
                sub_part,
                if (effort.len > 0) effort else "default",
                if (tier.len > 0) tier else "auto",
                j.text(v, "base_url"),
                if (!has_key) "NOT SET" else if (key.len > 0) key else "set",
            });
        }
        if (s.panel == .models and endpoint_changed and (had_config or !p.model_loading)) try refreshModels(s);
    } else if (eq(u8, event, "config.models.result")) {
        const id = std.fmt.parseInt(u64, j.text(v, "request_id"), 10) catch return false;
        if (!p.model_loading or p.model_query != id) return false;
        if (s.panel != .models and p.catalog.cycle_backward == null) {
            p.model_loading = false;
            return false;
        }
        try p.set(.models, v);
        const msg = j.text(v, "error");
        if (msg.len > 0) {
            const snapshot = p.storage[@backingInt(Panel.models)].?;
            p.model_error = try snapshot.arena.allocator().print("{s} · Ctrl+R to retry", .{msg});
        } else {
            p.model_error = "";
        }
        p.model_loading = false;
        if (p.catalog.cycle_backward) |backward| {
            try @import("model_catalog.zig").finishCycle(s, backward);
        }
    } else if (eq(u8, event, "error") and p.model_loading and eq(u8, j.text(v, "message"), "Unknown command: config.models.list")) {
        p.model_loading = false;
        p.model_error = "Restart pylond to load models, or enter a model ID.";
        if (p.catalog.cycle_backward != null) try s.notice(p.model_error);
        p.catalog.cycle_backward = null;
    } else if (eq(u8, event, "skills.state")) {
        try p.set(.skills, v);
        const visible = j.get(v, "model_visible");
        if (@hasField(Host, "skills_count") and visible == .integer) s.skills_count = visible.integer;
        const total = j.get(v, "total");
        if (@hasField(Host, "skills_total") and total == .integer) s.skills_total = total.integer;
        if (j.get(v, "applied") == .string) {
            try notice(s, .success, "Applied harness proposal → {s}", .{j.text(v, "applied")});
        }
    } else if (eq(u8, event, "mcp.state")) {
        try p.set(.mcp, v);
        for (p.rows(.mcp)) |server| {
            const pending = j.get(server, "trust_pending");
            if (pending != .bool or pending.bool) continue;
            const name = j.text(server, "name");
            if (p.trust()) |head| {
                if (eq(u8, j.text(head, "server"), name)) p.trust_sent = false;
            }
            remove(&p.trust_requests, "server", name);
        }
        if (@hasField(Host, "mcp_ready")) s.mcp_ready = j.int(v, "ready");
        if (@hasField(Host, "mcp_enabled")) s.mcp_enabled = j.int(v, "enabled");
        if (@hasField(Host, "mcp_failed")) s.mcp_failed = j.int(v, "failed");
    } else if (eq(u8, event, "rlm.child_event")) {
        try p.childLog(v);
    } else if (eq(u8, event, "bg.task_done")) {
        const name = j.get(v, "name");
        const id = j.get(v, "id");
        const label = if (name == .string) name.string else if (id == .string) id.string else "task";
        const status_value = j.get(v, "status");
        const status = if (status_value == .string) status_value.string else "unknown";
        const summary = j.text(v, "summary");
        const tone: Tone = if (eq(u8, status, "done")) .success else if (eq(u8, status, "failed")) .@"error" else if (eq(u8, status, "killed")) .warn else .info;
        try notice(s, tone, "{s} Background task [{s}] {s}{s}{s}", .{
            @import("../panel_rows.zig").glyph(status), label, status, if (summary.len > 0) ": " else "", summary,
        });
    } else return false;
    return true;
}
pub fn refreshModels(s: anytype) !void {
    return lookupModels(s, null, false);
}

pub fn lookupModels(s: anytype, source: ?[]const u8, keep_selection: bool) !void {
    startModelLookup(s, source, keep_selection) catch |err| {
        const p = &s.panels;
        p.model_loading = false;
        p.drop(.models);
        p.catalog.deinit();
        p.model_error = "Model lookup failed. Check the provider and model settings.";
        if (s.panel == .models or s.panel == .effort) s.panel = .none;
        try s.noticeFmt("Model lookup failed ({s}). Check the provider and model settings.", .{@errorName(err)});
    };
}

fn startModelLookup(s: anytype, source: ?[]const u8, keep_selection: bool) !void {
    const p = &s.panels;
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const launch = s.launch_options orelse @import("../../../core/protocol/launch.zig").Options{};
    const profile = j.text(p.config(), "provider_id");
    const current = launch.provider orelse if (profile.len != 0) profile else (try @import("provider_login.zig").selected(s, arena.allocator())) orelse j.text(p.config(), "provider");
    const provider = source orelse current;
    const same = source == null or eq(u8, provider, current);
    if (!same and !p.catalog.ready(provider)) return s.noticeFmt("Use /login {s} before fetching its models.", .{provider});
    // Ctrl+R keeps the last valid rows usable until the same provider replies.
    // Opening a different picker, endpoint, or profile clears the old data.
    const retain = keep_selection and p.model_error.len == 0 and eq(u8, p.catalog.remote, provider);
    try p.catalog.reload(s, provider);
    if (!retain) p.drop(.models);
    p.model_query += 1;
    if (s.launch_options) |opts| {
        if (opts.offline) {
            p.model_loading = false;
            p.model_error = "Offline · model discovery disabled";
            return;
        }
    }
    const online = connected(s);
    if (online) {
        var buf: [20]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "{d}", .{p.model_query});
        try s.request("config.models.list", .{ .request_id = id, .provider = if (p.catalog.remote.len != 0) @as(?[]const u8, p.catalog.remote) else null, .api_key = if (same) launch.api_key else null });
    }
    p.model_loading = online;
    p.model_error = if (online) "" else "Daemon disconnected · Ctrl+R to retry";
}

pub fn resolutionError(p: *Panels, message: []const u8) void {
    const question_missing = "No pending question ";
    if (std.mem.startsWith(u8, message, question_missing)) p.finishQuestion(message[question_missing.len..]);
    if (std.mem.startsWith(u8, message, "question.resolve failed: ")) p.question_sent = false;
    const missing = "No pending approval ";
    if (std.mem.startsWith(u8, message, missing)) p.finishApproval(message[missing.len..]);
    if (std.mem.startsWith(u8, message, "approval.resolve failed: ")) p.approval_sent = false;
    if (std.mem.startsWith(u8, message, "mcp.trust failed: ")) p.trust_sent = false;
}

pub fn resolveQuestion(s: anytype, answer: ?[]const u8) !void {
    const v = s.panels.question() orelse return;
    if (s.panels.question_sent or !connected(s)) return;
    if (answer) |value| {
        if (std.mem.trim(u8, value, " \r\n\t").len == 0) return;
    }
    try s.request("question.resolve", .{ .call_id = j.text(v, "call_id"), .answer = answer });
    s.panels.question_sent = true;
}

pub fn resolveApproval(s: anytype, decision: @import("../../../core/protocol/frames.zig").ApprovalDecision, feedback: []const u8) !void {
    const v = s.panels.approval() orelse return;
    if (s.panels.approval_sent or !connected(s)) return;
    const msg: ?[]const u8 = if (feedback.len > 0) feedback else if (decision == .reject) "Rejected by user" else null;
    try s.request("approval.resolve", .{ .call_id = j.text(v, "call_id"), .decision = decision, .feedback = msg });
    s.panels.approval_sent = true;
}
pub fn resolveTrust(s: anytype, allow: bool) !void {
    const v = s.panels.trust() orelse return;
    if (s.panels.trust_sent or !connected(s)) return;
    try s.request("mcp.trust", .{ .server = j.text(v, "server"), .decision = if (allow) @as(TrustDecision, .allow) else .reject });
    s.panels.trust_sent = true;
}
pub const SkillScope = enum { session, project, user };
pub const McpAction = enum { toggle_enabled, reconnect, allow, reject };

fn selected(s: anytype, panel: Panel, index: usize) ?Value {
    if (s.panel != panel or !connected(s)) return null;
    const rows = s.panels.rows(panel);
    return if (index < rows.len) rows[index] else null;
}

pub fn rewind(s: anytype, index: usize, restore_files: bool) !void {
    const row = selected(s, .rewind, index) orelse return;
    const id = j.get(row, "id");
    if (id != .integer) return;
    try s.request("session.undo", .{ .turn_id = id.integer, .restore_files = restore_files });
    s.panel = .none;
}

pub fn cycleSkillVisibility(s: anytype, index: usize, scope: SkillScope) !void {
    const row = selected(s, .skills, index) orelse return;
    const name = j.text(row, "name");
    if (name.len == 0) return;
    const order = [_][]const u8{ "auto", "manual", "model", "off" };
    const current = j.text(row, "visibility");
    const next = for (order, 0..) |value, i| {
        if (eq(u8, current, value)) break order[(i + 1) % order.len];
    } else order[0];
    try s.request("skills.set_visibility", .{ .name = name, .visibility = next, .scope = @tagName(scope) });
}

pub fn toggleAllSkills(s: anytype, scope: SkillScope) !void {
    if (selected(s, .skills, 0) == null) return;
    const next: []const u8 = for (s.panels.rows(.skills)) |row| {
        const visibility = j.text(row, "visibility");
        if (!eq(u8, visibility, "manual") and !eq(u8, visibility, "off")) break "manual";
    } else "auto";
    try s.request("skills.set_visibility", .{ .name = "*", .visibility = next, .scope = @tagName(scope) });
}

pub fn mcpAction(s: anytype, index: usize, action: McpAction) !void {
    const row = selected(s, .mcp, index) orelse return;
    const name = j.text(row, "name");
    if (name.len == 0) return;
    switch (action) {
        .toggle_enabled => try s.request("mcp.set_enabled", .{ .server = name, .enabled = !j.flag(row, "enabled") }),
        .reconnect => try s.request("mcp.reconnect", .{ .server = name }),
        .allow, .reject => {
            if (!eq(u8, j.text(row, "source"), "project")) return;
            if (s.panels.trust()) |head| {
                if (eq(u8, name, j.text(head, "server"))) return resolveTrust(s, action == .allow);
            }
            try s.request("mcp.trust", .{ .server = name, .decision = if (action == .allow) @as(TrustDecision, .allow) else .reject });
        },
    }
}

pub fn rejectRefinement(s: anytype, index: usize) !void {
    return decideRefinement(s, index, false);
}

fn decideRefinement(s: anytype, index: usize, accept: bool) !void {
    if (!connected(s)) return s.notice("Daemon is disconnected. Reconnect to review the proposal.");
    const snapshot = s.panels.get(.refine);
    if (snapshot != .object) return;
    const proposals = snapshot.object.getPtr("proposals") orelse return;
    if (proposals.* != .array or index >= proposals.array.items.len) return;
    const id = j.text(proposals.array.items[index], "id");
    if (id.len == 0) return;
    if (accept) try s.request("refine.apply", .{ .id = id }) else try s.request("refine.reject", .{ .id = id });
    _ = proposals.array.orderedRemove(index);
    if (proposals.array.items.len == 0) s.panel = .none;
}

/// Activate a row using the panel's default scope or file-restore setting.
pub fn choose(s: anytype, index: usize) !void {
    switch (s.panel) {
        .sessions => {
            const row = selected(s, .sessions, index) orelse return;
            const id = j.text(row, "id");
            if (id.len == 0) return;
            try s.request("session.attach", .{ .session_id = id });
            s.panel = .none;
        },
        .rewind => try rewind(s, index, true),
        .skills => try cycleSkillVisibility(s, index, .session),
        .refine => try decideRefinement(s, index, true),
        else => {},
    }
}

test "config refreshes use the current snapshot for the model name" {
    const State = @import("state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    const initial = s.arena.queryCapacity();
    const config = "{\"type\":\"config.snapshot\",\"payload\":{\"model\":\"config-model\"}}";
    _ = try s.applyLine(config);
    _ = try s.applyLine(config);
    try std.testing.expectEqualStrings("config-model", s.model);
    try std.testing.expectEqual(initial, s.arena.queryCapacity());
    _ = try s.applyLine("{\"type\":\"session.attached\",\"payload\":{\"session_id\":\"s\"}}");
    _ = try s.applyLine("{\"type\":\"session.snapshot\",\"session_id\":\"s\",\"payload\":{\"model\":\"session-model\"}}");
    try std.testing.expectEqualStrings("session-model", s.model);
    _ = try s.applyLine(config);
    try std.testing.expectEqualStrings("config-model", s.model);
}

test "model lookup ignores late replies and can be retried after a disconnect" {
    const State = @import("state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    try s.submit("/models");
    try std.testing.expect(s.panels.model_loading);
    s.disconnected();
    try std.testing.expect(!s.panels.model_loading);
    try std.testing.expect(std.mem.find(u8, s.panels.modelStatus(), "retry") != null);
    try s.selectWorkspace("/tmp/workspace", null);
    _ = try s.applyLine("{\"type\":\"workspace.selected\",\"payload\":{}}");
    try std.testing.expect(s.panels.model_loading);
    try std.testing.expect(!try s.applyLine("{\"type\":\"config.models.result\",\"payload\":{\"request_id\":\"1\",\"models\":[\"old\"]}}"));
    try std.testing.expect(try s.applyLine("{\"type\":\"config.models.result\",\"payload\":{\"request_id\":\"2\",\"models\":[\"current\"]}}"));
    try std.testing.expectEqualStrings("current", s.panels.rows(.models)[0].string);
    try std.testing.expectEqualStrings("", s.panels.modelStatus());

    const config = "{\"type\":\"config.snapshot\",\"payload\":{\"provider\":\"anthropic\",\"base_url\":\"https://example.test\"}}";
    s.outbound.clearRetainingCapacity();
    _ = try s.applyLine(config);
    try std.testing.expectEqualStrings("{\"type\":\"config.models.list\",\"payload\":{\"request_id\":\"3\",\"provider\":\"anthropic\"}}\n", s.outbound.items);
    s.outbound.clearRetainingCapacity();
    _ = try s.applyLine(config);
    try std.testing.expectEqual(@as(usize, 0), s.outbound.items.len);
    _ = try s.applyLine("{\"type\":\"config.models.result\",\"payload\":{\"request_id\":\"3\",\"models\":[\"discard\"],\"error\":\"Lookup failed\",\"reasoning_levels\":{\"manual\":[\"high\"]}}}");
    try std.testing.expectEqual(0, s.panels.rows(.models).len);
    try std.testing.expectEqualStrings("Lookup failed · Ctrl+R to retry", s.panels.modelStatus());
    try std.testing.expectEqualStrings("high", j.items(j.get(s.panels.reasoningLevels(), "manual"))[0].string);
    try refreshModels(&s);
    _ = try s.applyLine("{\"type\":\"config.models.result\",\"payload\":{\"request_id\":\"4\",\"models\":[]}}");
    try std.testing.expectEqualStrings("No models returned · enter a model ID", s.panels.modelStatus());
    try refreshModels(&s);
    s.panel = .none;
    try std.testing.expect(!try s.applyLine("{\"type\":\"config.models.result\",\"payload\":{\"request_id\":\"5\",\"models\":[\"closed\"]}}"));
    try std.testing.expect(!s.panels.model_loading);
    try std.testing.expectEqual(0, s.panels.rows(.models).len);
    try s.submit("/models");
    _ = try s.applyLine("{\"type\":\"config.models.result\",\"payload\":{\"request_id\":\"6\",\"models\":[\"reopened\"]}}");
    try std.testing.expectEqualStrings("reopened", s.panels.rows(.models)[0].string);
}

test "opening /models does not duplicate config.models.list when initial config.snapshot arrives" {
    const State = @import("state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    try s.submit("/models");
    try std.testing.expectEqualStrings(
        "{\"type\":\"config.get\",\"payload\":{}}\n{\"type\":\"config.models.list\",\"payload\":{\"request_id\":\"1\"}}\n",
        s.outbound.items,
    );
    s.outbound.clearRetainingCapacity();
    _ = try s.applyLine("{\"type\":\"config.snapshot\",\"payload\":{\"provider\":\"anthropic\",\"base_url\":\"https://api.anthropic.com/v1\"}}");
    try std.testing.expectEqual(@as(usize, 0), s.outbound.items.len);
}

test "approval and MCP trust decisions wait for their own acknowledgements" {
    var s = @import("state.zig").State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    _ = try s.applyLine("{\"type\":\"session.attached\",\"payload\":{\"session_id\":\"s\"}}");
    _ = try s.applyLine("{\"type\":\"approval.request\",\"payload\":{\"call_id\":\"a\"},\"session_id\":\"s\"}");
    _ = try s.applyLine("{\"type\":\"approval.request\",\"payload\":{\"call_id\":\"b\"},\"session_id\":\"s\"}");
    try resolveApproval(&s, .allow, "");
    _ = try s.applyLine("{\"type\":\"approval.resolved\",\"payload\":{\"call_id\":\"b\"},\"session_id\":\"s\"}");
    try std.testing.expect(!try s.applyLine("{\"type\":\"approval.resolved\",\"payload\":{\"call_id\":\"a\"},\"session_id\":\"old\"}"));
    try resolveApproval(&s, .reject, "late key");
    try std.testing.expectEqual(1, std.mem.count(u8, s.outbound.items, "approval.resolve"));
    _ = try s.applyLine("{\"type\":\"error\",\"payload\":{\"message\":\"No pending approval a\"},\"session_id\":\"s\"}");
    try std.testing.expect(s.panels.approval() == null);
    _ = try s.applyLine("{\"type\":\"mcp.trust_request\",\"payload\":{\"server\":\"first\"},\"session_id\":\"s\"}");
    _ = try s.applyLine("{\"type\":\"mcp.trust_request\",\"payload\":{\"server\":\"next\"},\"session_id\":\"s\"}");
    try resolveTrust(&s, false);
    _ = try s.applyLine("{\"type\":\"mcp.trust_request\",\"payload\":{\"server\":\"first\",\"command\":\"tool\"},\"session_id\":\"s\"}");
    _ = try s.applyLine("{\"type\":\"mcp.state\",\"payload\":{\"servers\":[{\"name\":\"first\",\"trust_pending\":true},{\"name\":\"next\",\"trust_pending\":false}]}}");
    try resolveTrust(&s, true);
    try std.testing.expectEqual(1, std.mem.count(u8, s.outbound.items, "mcp.trust"));
    try std.testing.expectEqualStrings("first", j.text(s.panels.trust().?, "server"));
    _ = try s.applyLine("{\"type\":\"error\",\"payload\":{\"message\":\"mcp.trust failed: TestFailure\"}}");
    try resolveTrust(&s, false);
    try std.testing.expectEqual(2, std.mem.count(u8, s.outbound.items, "mcp.trust"));
    _ = try s.applyLine("{\"type\":\"mcp.state\",\"payload\":{\"servers\":[{\"name\":\"first\",\"trust_pending\":false}]}}");
    try std.testing.expect(s.panels.trust() == null);
    _ = try s.applyLine("{\"type\":\"approval.request\",\"payload\":{\"call_id\":\"c\"},\"session_id\":\"s\"}");
    try resolveApproval(&s, .reject, "declined");
    s.disconnected();
    try resolveApproval(&s, .allow, "");
    try std.testing.expectEqual(0, s.outbound.items.len);
    _ = try s.applyLine("{\"type\":\"session.attached\",\"payload\":{\"session_id\":\"new\"}}");
    try std.testing.expect(s.panels.approval() == null);
}

test "config save acknowledges the write after an outstanding panel refresh" {
    const State = @import("state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    try s.submit("/config");
    try s.submit("/logout");
    try std.testing.expectEqualStrings("{\"type\":\"config.get\",\"payload\":{}}\n" ++
        "{\"type\":\"rpc.flush\",\"payload\":{\"request_id\":\"config.save\"}}\n" ++
        "{\"type\":\"config.set\",\"payload\":{\"api_key\":\"\"}}\n", s.outbound.items);
    _ = try s.applyLine("{\"type\":\"config.snapshot\",\"payload\":{\"has_api_key\":true}}");
    try std.testing.expectEqual(0, s.entries.items.len);
    _ = try s.applyLine("{\"type\":\"rpc.flushed\",\"payload\":{\"request_id\":\"config.save\"}}");
    _ = try s.applyLine("{\"type\":\"config.snapshot\",\"payload\":{\"model\":\"test\",\"has_api_key\":false}}");
    try std.testing.expectEqual(1, s.entries.items.len);
    try std.testing.expectEqual(.warn, s.entries.items[0].tone);
    try std.testing.expect(std.mem.endsWith(u8, s.entries.items[0].text, "api_key=NOT SET"));
}

test "refinement proposals can be applied in selection order" {
    const State = @import("state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    _ = try s.applyLine("{\"type\":\"harness.refine_proposal\",\"payload\":{\"proposals\":[{\"id\":\"a\"},{\"id\":\"b\"}]}}");
    try choose(&s, 1);
    try std.testing.expectEqual(Panel.refine, s.panel);
    try std.testing.expectEqualStrings("a", j.text(s.panels.rows(.refine)[0], "id"));
    try choose(&s, 0);
    try std.testing.expectEqual(Panel.none, s.panel);
    try std.testing.expectEqualStrings("{\"type\":\"refine.apply\",\"payload\":{\"id\":\"b\"}}\n" ++
        "{\"type\":\"refine.apply\",\"payload\":{\"id\":\"a\"}}\n", s.outbound.items);
}

test "rejecting a refinement sends just its ID and leaves the next proposal available" {
    var s = @import("state.zig").State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    _ = try s.applyLine("{\"type\":\"harness.refine_proposal\",\"payload\":{\"proposals\":[{\"id\":\"a\"},{\"id\":\"b\"}]}}");
    try rejectRefinement(&s, 0);
    try std.testing.expectEqual(Panel.refine, s.panel);
    try std.testing.expectEqualStrings("b", j.text(s.panels.rows(.refine)[0], "id"));
    try std.testing.expectEqualStrings("{\"type\":\"refine.reject\",\"payload\":{\"id\":\"a\"}}\n", s.outbound.items);
}

test "panel snapshots own the input and reset on session attachment" {
    var s = @import("state.zig").State.init(std.testing.allocator);
    defer s.deinit();
    const frames = .{
        .{ "vars.snapshot", Panel.vars },
        .{ "bg.task_update", Panel.tasks },
        .{ "turn.list_result", Panel.rewind },
        .{ "rlm.tree_update", Panel.rlm },
        .{ "harness.refine_proposal", Panel.refine },
        .{ "skills.state", Panel.skills },
        .{ "mcp.state", Panel.mcp },
        .{ "session.list_result", Panel.sessions },
    };
    inline for (frames) |frame| {
        const event, const panel = frame;
        const bytes = try std.testing.allocator.dupe(u8, "{\"type\":\"" ++ event ++ "\",\"payload\":{\"" ++ (comptime panel.rowKey().?) ++ "\":[{\"name\":\"工具\"}]}}");
        defer std.testing.allocator.free(bytes);
        try std.testing.expect(try s.applyLine(bytes));
        @memset(bytes, 0);
        try std.testing.expectEqualStrings("工具", j.text(s.panels.rows(panel)[0], "name"));
    }
    try std.testing.expect(!try s.applyLine("{\"type\":\"vars.snapshot\",\"payload\":{}}"));
    try std.testing.expectEqual(1, s.panels.rows(.vars).len);
    _ = try s.applyLine("{\"type\":\"config.snapshot\",\"payload\":{\"model\":\"configured\"}}");
    _ = try s.applyLine("{\"type\":\"session.attached\",\"payload\":{\"session_id\":\"next\"}}");
    inline for (.{ Panel.vars, .tasks, .rlm, .rewind, .refine, .skills, .mcp }) |panel| {
        try std.testing.expect(s.panels.get(panel) == .null);
    }
    try std.testing.expectEqualStrings("工具", j.text(s.panels.rows(.sessions)[0], "name"));
    try std.testing.expectEqualStrings("configured", j.text(s.panels.config(), "model"));
}

test "subagent snapshots preserve live lines by child session unless logs are supplied" {
    var s = @import("state.zig").State.init(std.testing.allocator);
    defer s.deinit();
    const tree = "{\"type\":\"rlm.tree_update\",\"payload\":{\"nodes\":[{\"session_id\":\"a\"},{\"session_id\":\"b\",\"logs\":[\"existing\"]}]}}";
    _ = try s.applyLine(tree);
    var buffer: [128]u8 = undefined;
    for (0..202) |i| {
        const frame = try std.fmt.bufPrint(&buffer, "{{\"type\":\"rlm.child_event\",\"payload\":{{\"session_id\":\"a\",\"line\":\"{d}\"}}}}", .{i});
        _ = try s.applyLine(frame);
    }
    _ = try s.applyLine("{\"type\":\"rlm.tree_update\",\"payload\":{\"nodes\":[{\"session_id\":\"b\",\"logs\":[]},{\"session_id\":\"a\"}]}}");
    const nodes = s.panels.rows(.rlm);
    try std.testing.expectEqual(0, j.items(j.get(nodes[0], "logs")).len);
    const logs = j.items(j.get(nodes[1], "logs"));
    try std.testing.expectEqual(200, logs.len);
    try std.testing.expectEqualStrings("2", logs[0].string);
    try std.testing.expectEqualStrings("201", logs[199].string);
}

test "panel notices carry task outcomes and refinement acknowledgements" {
    var s = @import("state.zig").State.init(std.testing.allocator);
    defer s.deinit();
    _ = try s.applyLine("{\"type\":\"bg.task_done\",\"payload\":{\"id\":\"build\",\"status\":\"failed\",\"summary\":\"compiler error\"}}");
    _ = try s.applyLine("{\"type\":\"bg.task_done\",\"payload\":{\"name\":\"build\",\"status\":\"killed\"}}");
    _ = try s.applyLine("{\"type\":\"skills.state\",\"payload\":{\"model_visible\":1,\"total\":2}}");
    _ = try s.applyLine("{\"type\":\"skills.state\",\"payload\":{\"applied\":\"notes\"}}");
    try std.testing.expectEqualStrings("✗ Background task [build] failed: compiler error", s.entries.items[0].text);
    try std.testing.expectEqual(.@"error", s.entries.items[0].tone);
    try std.testing.expectEqualStrings("■ Background task [build] killed", s.entries.items[1].text);
    try std.testing.expectEqual(.warn, s.entries.items[1].tone);
    try std.testing.expectEqualStrings("Applied harness proposal → notes", s.entries.items[2].text);
    try std.testing.expectEqual(.success, s.entries.items[2].tone);
    try std.testing.expectEqual(1, s.skills_count);
    try std.testing.expectEqual(2, s.skills_total);
}

test "panel row actions address the selected daemon record and scope" {
    var s = @import("state.zig").State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    _ = try s.applyLine(
        \\{"type":"session.list_result","payload":{"sessions":[{"id":"a"},{"id":"b"}]}}
    );
    s.panel = .sessions;
    try choose(&s, 2);
    try std.testing.expectEqual(Panel.sessions, s.panel);
    try choose(&s, 1);
    try std.testing.expectEqual(Panel.none, s.panel);
    _ = try s.applyLine(
        \\{"type":"turn.list_result","payload":{"items":[{"id":17}]}}
    );
    s.panel = .rewind;
    try rewind(&s, 0, false);
    try std.testing.expectEqual(Panel.none, s.panel);
    s.panel = .rewind;
    try choose(&s, 0);
    _ = try s.applyLine(
        \\{"type":"skills.state","payload":{"skills":[{"name":"learn","visibility":"manual"},{"name":"write","visibility":"off"}]}}
    );
    s.panel = .skills;
    try choose(&s, 0);
    try cycleSkillVisibility(&s, 1, .project);
    try toggleAllSkills(&s, .user);
    _ = try s.applyLine(
        \\{"type":"mcp.state","payload":{"servers":[{"name":"global","source":"user"},{"name":"peer","source":"project","enabled":true}]}}
    );
    s.panel = .mcp;
    try mcpAction(&s, 0, .allow);
    try mcpAction(&s, 1, .toggle_enabled);
    try mcpAction(&s, 1, .reconnect);
    _ = try s.applyLine(
        \\{"type":"mcp.trust_request","payload":{"server":"peer"}}
    );
    try mcpAction(&s, 1, .reject);
    try resolveTrust(&s, true);
    try std.testing.expectEqualStrings(
        \\{"type":"session.attach","payload":{"session_id":"b"}}
        \\{"type":"session.undo","payload":{"turn_id":17,"restore_files":false}}
        \\{"type":"session.undo","payload":{"turn_id":17,"restore_files":true}}
        \\{"type":"skills.set_visibility","payload":{"name":"learn","visibility":"model","scope":"session"}}
        \\{"type":"skills.set_visibility","payload":{"name":"write","visibility":"auto","scope":"project"}}
        \\{"type":"skills.set_visibility","payload":{"name":"*","visibility":"auto","scope":"user"}}
        \\{"type":"mcp.set_enabled","payload":{"server":"peer","enabled":false}}
        \\{"type":"mcp.reconnect","payload":{"server":"peer"}}
        \\{"type":"mcp.trust","payload":{"server":"peer","decision":"reject"}}
        \\
    , s.outbound.items);
}

test "Panels.drop(.models) clears model_error so no dangling slice survives provider switch" {
    const State = @import("state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    _ = try s.applyLine("{\"type\":\"config.snapshot\",\"payload\":{\"provider\":\"responses\",\"provider_id\":\"responses\",\"base_url\":\"https://a.test/v1\",\"model\":\"m1\"}}");
    s.panel = .models;
    s.panels.model_loading = true;
    s.panels.model_query = 1;
    _ = try s.applyLine("{\"type\":\"config.models.result\",\"payload\":{\"request_id\":\"1\",\"error\":\"HTTP 401\"}}");
    try std.testing.expect(s.panels.model_error.len > 0);
    s.panel = .none;
    _ = try s.applyLine("{\"type\":\"config.snapshot\",\"payload\":{\"provider\":\"anthropic\",\"provider_id\":\"anthropic\",\"base_url\":\"https://b.test/v1\",\"model\":\"m2\"}}");
    try std.testing.expectEqualStrings("", s.panels.model_error);
}
