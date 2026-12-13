//! Client-to-daemon payloads. Tag names are the public NDJSON type strings.
const std = @import("std");
const S = []const u8;
const Empty = struct {};
const Id = struct { id: S };
const SessionId = struct { session_id: S };
const Text = struct { text: S };
const Request = struct { request_id: ?S = null };
const TaskId = struct { id: S, request_id: ?S = null };
const Branch = struct { title: ?S = null, turn_id: ?i64 = null };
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
const Schedule = struct {
    prompt: S,
    cron: ?S = null,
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
    @"config.get": Empty,
    @"config.models.list": Models,
    @"config.set": struct {
        provider: ?S = null,
        base_url: ?S = null,
        api_key: ?S = null,
        model: ?S = null,
        subagent_model: ?S = null,
        reasoning_effort: ?S = null,
        service_tier: ?S = null,
    },
    @"consult.ask": struct { text: S = "" },
    @"consult.cancel": Empty,
    @"consult.clear": Empty,
    @"goal.clear": Request,
    @"goal.complete": Request,
    @"goal.pause": Request,
    @"goal.resume": GoalBudget,
    @"goal.set": GoalBudget,
    @"hooks.list": Empty,
    @"long_tasks.get": Request,
    @"loop.add": Schedule,
    @"mcp.list": Empty,
    @"mcp.reconnect": struct { server: S },
    @"mcp.set_enabled": struct { server: S, enabled: bool },
    @"mcp.trust": struct { server: S, decision: enum { allow, reject } },
    @"mode.set": struct { mode: @import("frames.zig").PermissionMode },
    @"plan.implement": struct { plan: S },
    @"plugins.list": Empty,
    @"plugins.set_enabled": struct { name: S, scope: ?S = null, enabled: bool },
    @"prompt.inspect": Empty,
    @"prompt.queue": Text,
    @"prompt.steer": Text,
    @"prompt.stop": Empty,
    @"prompt.submit": struct {
        text: S,
        literal: bool = false,
        images: ?[]const S = null,
        // JSON Schema is supplied by the caller and has an open vocabulary.
        output_schema: ?std.json.Value = null,
        gate: ?S = null,
        web_search: bool = false,
    },
    // Null or omitted answer cancels the question.
    @"question.resolve": struct { call_id: S, answer: ?S = null },
    @"refine.apply": Id,
    @"refine.history": Empty,
    @"refine.rollback": Id,
    @"refine.run": Empty,
    @"review.run": @import("review.zig").Request,
    @"rlm.depth": struct { depth: ?i64 = null },
    @"rpc.flush": struct { request_id: S },
    @"schedule.add": Schedule,
    @"schedule.pause": TaskId,
    @"schedule.remove": TaskId,
    @"schedule.resume": TaskId,
    @"session.archive": SessionId,
    @"session.attach": struct { session_id: S = "latest" },
    @"session.copy": struct { scope: S = "last" },
    @"session.create": struct { session_id: ?S = null, title: S = "New PTC Session", factory_cli: bool = false },
    @"session.export": struct { path: ?S = null },
    @"session.fork": Branch,
    @"session.import": struct { path: S },
    @"session.info": Empty,
    @"session.inspect": Empty,
    @"session.list": struct { archived: bool = false, query: S = "", scope: S = "workspace", view: ?S = null },
    @"session.paths": Empty,
    @"session.redo": struct { kill_bg: bool = false },
    @"session.rename": struct { title: S, session_id: ?S = null },
    @"session.trace": SessionId,
    @"session.transcript": Empty,
    @"session.tree": Branch,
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
    @"workspace.select": struct { path: S, questions: ?bool = null },
};
