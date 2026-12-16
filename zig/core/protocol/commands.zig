//! Client-to-daemon payloads. Tag names are the public NDJSON type strings.
const std = @import("std");
const S = []const u8;
const Empty = struct {};
const Id = struct { id: S };
const SessionId = struct { session_id: S };
const Text = struct { text: S };
const Request = struct { request_id: ?S = null };
const TaskId = struct { id: S, request_id: ?S = null };
const Branch = struct {
    title: ?S = null,
    turn_id: ?i64 = null,
    source_session_id: ?S = null,
    summarize: bool = false,
    custom_instructions: ?S = null,
    replace_instructions: bool = false,
};
pub const SideTurn = struct { question: S, answer: S };
pub const TreeAction = enum { @"switch", edit };
pub const TreeLabel = struct { entry_id: u64, label: ?S = null };
const GoalBudget = struct {
    objective: ?S = null,
    max_turns: ?i64 = null,
    max_tokens: ?i64 = null,
    max_seconds: ?i64 = null,
    max_gate: ?i64 = null,
    gate_timeout_seconds: ?i64 = null,
    // Missing leaves the gate alone on resume. Explicit null clears it.
    gate: ??S = null,
    request_id: ?S = null,
};
pub const FactoryControl = struct {
    action: enum { start, runs, status, graph, files, node, peek, stop, @"resume", enable, disable, run, overview },
    path: ?S = null,
    run_id: ?S = null,
    params: ?std.json.Value = null,
    // Scoped requests must match the daemon connection's actual attachment.
    owner_session_id: ?S = null,
    spec_id: ?S = null,
    // Bind a run to the exact registry arguments checked by the SDK.
    spec_digest: ?S = null,

    pub fn specDigest(a: std.mem.Allocator, args: std.json.Value) !S {
        const raw = try std.json.Stringify.valueAlloc(a, args, .{});
        defer a.free(raw);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        return a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
    }
};
pub const KernelBash = struct {
    action: enum { list, tail, kill, count },
    activity_id: ?S = null,
    lines: u8 = 50,
};
pub const HeartbeatDelivery = enum { steer, follow_up };
pub const HeartbeatAction = enum { pause, @"resume", stop };
pub const HeartbeatManage = struct { session_id: S, id: S, action: HeartbeatAction };
const Schedule = struct {
    prompt: S,
    delivery_mode: ?HeartbeatDelivery = null,
    current_heartbeat: ?bool = null,
    cron: ?S = null,
    prime_cron: ?bool = null,
    every_seconds: ?i64 = null,
    at_ms: ?i64 = null,
    timezone: ?S = null,
    request_id: ?S = null,
};
pub const Models = struct { provider: ?S = null, base_url: ?S = null, api_key: ?S = null, request_id: S = "" };
pub const Undo = struct {
    turn_id: ?i64 = null,
    kill_bg: bool = false,
    restore_files: bool = true,
    include_unattributed: bool = false,
};

pub const Command = union(enum) {
    @"approval.resolve": struct { call_id: S, decision: @import("frames.zig").ApprovalDecision, feedback: ?S = null },
    @"bg.kill": struct { task_id: S },
    @"bg.list": Empty,
    @"compact.run": struct { focus: S = "" },
    @"config.transport.get": Empty,
    @"config.transport.set": struct { transport: S },
    @"config.get": Empty,
    @"config.models.list": Models,
    @"config.set": struct {
        session_only: bool = false,
        provider: ?S = null,
        base_url: ?S = null,
        api_key: ?S = null,
        model: ?S = null,
        subagent_model: ?S = null,
        reasoning_effort: ?S = null,
        service_tier: ?S = null,
    },
    @"consult.ask": struct { text: S = "", previous_turns: ?[]const SideTurn = null },
    @"consult.bash": struct { command: S, exclude_from_context: bool = false },
    @"consult.bash.resolve": struct { call_id: u64, allow: bool },
    @"consult.cancel": Empty,
    @"consult.clear": Empty,
    @"goal.clear": Request,
    @"goal.complete": Request,
    @"goal.pause": Request,
    @"goal.resume": GoalBudget,
    @"goal.set": GoalBudget,
    @"factory.control": FactoryControl,
    @"telemetry.control": @import("reporting.zig").Request,
    @"heartbeat.list": Empty,
    @"heartbeat.manage": HeartbeatManage,
    @"hooks.list": Empty,
    @"session.custom": struct {
        action: enum { append_custom_message, restore_next_turn, mark_anthropic_warning_shown },
        message: ?std.json.Value = null,
        messages: ?[]const std.json.Value = null,
    },
    @"kernel.bash": KernelBash,
    @"session.semantic_edges": struct { session_id: ?S = null },
    @"long_tasks.get": Request,
    @"loop.add": Schedule,
    @"mcp.set_static_token": struct { server: S, token: S },
    @"mcp.remove_connection": struct { server: S },
    @"mcp.replace_acp_servers": struct { owner_id: S, servers: []const std.json.Value },
    @"mcp.list": Empty,
    @"mcp.reconnect": struct { server: S },
    @"mcp.set_enabled": struct { server: S, enabled: bool },
    @"mcp.trust": struct { server: S, decision: enum { allow, reject } },
    @"mode.set": struct { mode: @import("frames.zig").PermissionMode },
    @"plan.implement": struct { plan: S },
    @"plugins.list": struct { search: ?S = null },
    @"plugins.set_enabled": struct { name: S, scope: ?S = null, enabled: bool },
    @"prompt.inspect": Empty,
    @"prompt.queue": @import("pending.zig").Prompt,
    @"prompt.queue_clear": struct { interrupt: bool = false },
    @"prompt.queue_list": Empty,
    @"prompt.queue_mutate": @import("pending.zig").Change,
    @"prompt.queue_resume": Empty,
    @"prompt.steer": @import("pending.zig").Prompt,
    @"prompt.abort_retry": Empty,
    @"prompt.stop": struct { preserve_schedules: bool = false },
    @"prompt.submit": struct {
        text: S,
        custom_message: ?std.json.Value = null,
        literal: bool = false,
        images: ?[]const S = null,
        // JSON Schema is supplied by the caller and has an open vocabulary.
        output_schema: ?std.json.Value = null,
        gate: ?S = null,
        autonomous: ?@import("autonomous.zig").Config = null,
        web_search: bool = false,
    },
    // Null or omitted answer cancels the question.
    @"question.resolve": struct { call_id: S, answer: ?S = null },
    @"refine.apply": Id,
    @"refine.reject": Id,
    @"refine.history": Empty,
    @"refine.rollback": struct { id: S, preview: bool = false },
    @"refine.run": struct { global: bool = false, instructions: S = "" },
    @"refine.auto": struct { enabled: ?bool = null },
    @"review.run": @import("review.zig").Request,
    @"rlm.board": struct { topic: ?S = null },
    @"rlm.child_control": struct { child_id: S, action: enum { cancel, delete } },
    @"rlm.depth": struct { depth: ?i64 = null, global: bool = false },
    @"rlm.messages": struct { action: enum { status, pause, @"resume", clear }, target: ?S = null },
    @"rlm.deliver": struct { session_id: S, sender: std.json.Value = .null, message: S, delivery_mode: enum { steer, follow_up } = .steer },
    @"rlm.send": struct { from: ?S = null, parent_session_id: ?S = null, target: S, message: S, delivery_mode: enum { steer, follow_up } = .steer },
    @"rpc.flush": struct { request_id: S },
    @"schedule.add": Schedule,
    @"schedule.heartbeat": struct { action: HeartbeatAction, request_id: ?S = null },
    @"schedule.list": struct { session_id: ?S = null, include_inactive: bool = false },
    @"schedule.cancel": struct { session_id: ?S = null, id: S },
    @"schedule.pause": TaskId,
    @"schedule.remove": TaskId,
    @"schedule.resume": TaskId,
    @"session.archive": SessionId,
    @"session.attach": struct { session_id: S = "latest" },
    @"session.copy": struct { scope: S = "last" },
    @"session.create": struct {
        session_id: ?S = null,
        title: S = "New PTC Session",
        factory_cli: bool = false,
        subagent_effort: ?@import("frames.zig").SubagentEffort = null,
        /// Permission mode for the new root; defaults to the attached session's.
        mode: ?@import("frames.zig").PermissionMode = null,
    },
    @"session.export": struct { path: ?S = null },
    @"session.fork": Branch,
    @"session.import": struct { path: S, branch_id: ?S = null, list_branches: bool = false, all_branches: bool = false, @"resume": bool = false, title: ?S = null },
    @"session.info": Empty,
    @"session.inspect": Empty,
    @"session.list": struct { archived: bool = false, query: S = "", scope: S = "workspace", view: ?S = null },
    @"session.paths": struct { durable: bool = false },
    @"session.close": struct { reason: enum { killed, replaced, shutdown } },
    @"session.redo": struct { kill_bg: bool = false },
    @"session.delete_saved": struct { session_path: S },
    @"session.rename": struct { title: S, session_id: ?S = null },
    @"session.trace": SessionId,
    @"session.transcript": Empty,
    // With no action, list turns or open the legacy independent copy through turn_id.
    @"session.tree": struct {
        title: ?S = null,
        turn_id: ?i64 = null,
        action: ?TreeAction = null,
        set_label: ?TreeLabel = null,
        summarize: bool = false,
        custom_instructions: ?S = null,
        replace_instructions: bool = false,
    },
    @"session.branch_summary.abort": struct { if_running: bool = false },
    @"session.unarchive": SessionId,
    @"session.undo": Undo,
    @"shell.exec": struct { command: S },
    @"skill.invoke": struct { name: S, args: S = "" },
    @"skills.list": Empty,
    @"skills.set_visibility": struct { name: S, visibility: S, scope: S = "session" },
    @"stream.interrupt": Empty,
    @"turn.list": Empty,
    @"vars.request": Empty,
    @"workspace.reload": Empty,
    @"workspace.select": struct { path: S, questions: ?bool = null, launch: ?@import("launch.zig").Options = null, tool_images: ?bool = null, refinement_notices: bool = false },
};
