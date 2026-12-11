//! Construct and run one representative lifecycle event for offline hook inspection.
const std = @import("std");
const api = @import("../../../core/protocol/hook_inspection.zig");
const frames = @import("../../../core/protocol/frames.zig");
const hooks = @import("hooks.zig");

pub const service: api.Service = .{ .list = hooks.stateJson, .inspect = inspect };

fn inspect(allocator: std.mem.Allocator, io: std.Io, workspace: []const u8, home: []const u8, claude_home: ?[]const u8, env: *const std.process.Environ.Map, sample: api.Sample) ![]u8 {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const event = sample.event;
    const tool_name = sample.tool;
    const prompt_text = sample.prompt;
    var target: []const u8 = "";
    var alias_slots: [2][]const u8 = undefined;
    var mcp_buf: [128]u8 = undefined;
    var aliases: []const []const u8 = &.{};
    var payload: []const u8 = undefined;

    switch (event) {
        .PreToolUse, .PostToolUse => {
            target = tool_name;
            aliases = hooks.toolAliases(
                tool_name,
                frames.getStringField(sample.input, "server") orelse "",
                frames.getStringField(sample.input, "tool") orelse "",
                &alias_slots,
                &mcp_buf,
            );
            payload = try hooks.buildToolPayloadJson(
                a,
                event,
                "cli-test",
                workspace,
                tool_name,
                sample.input,
                if (event == .PostToolUse) true else null,
                if (event == .PostToolUse) "" else null,
            );
        },
        .UserPromptSubmit => {
            var aw: std.Io.Writer.Allocating = .init(a);
            const w = &aw.writer;
            try w.writeAll("{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":\"cli-test\",\"cwd\":");
            try frames.writeJsonString(w, workspace);
            try w.writeAll(",\"prompt\":");
            try frames.writeJsonString(w, prompt_text);
            try w.writeByte('}');
            payload = try aw.toOwnedSlice();
        },
        .SessionStart => {
            target = "startup";
            var o = try frames.JsonObject.init(a);
            try o.str("hook_event_name", "SessionStart");
            try o.str("session_id", "cli-test");
            try o.str("cwd", workspace);
            try o.str("source", "startup");
            payload = try o.finish();
        },
        .Stop, .SubagentStop => {
            var o = try frames.JsonObject.init(a);
            try o.str("hook_event_name", event.toString());
            try o.str("session_id", "cli-test");
            try o.str("cwd", workspace);
            try o.boolean("stop_hook_active", false);
            try o.str("last_assistant_message", prompt_text);
            payload = try o.finish();
        },
        .Notification => {
            target = if (std.mem.eql(u8, tool_name, "sh.run")) "idle_prompt" else tool_name;
            var o = try frames.JsonObject.init(a);
            try o.str("hook_event_name", "Notification");
            try o.str("session_id", "cli-test");
            try o.str("cwd", workspace);
            try o.str("notification_type", target);
            try o.str("message", prompt_text);
            payload = try o.finish();
        },
        .PreCompact => {
            target = "manual";
            var o = try frames.JsonObject.init(a);
            try o.str("hook_event_name", "PreCompact");
            try o.str("session_id", "cli-test");
            try o.str("cwd", workspace);
            try o.str("trigger", "manual");
            try o.str("custom_instructions", prompt_text);
            payload = try o.finish();
        },
    }

    var out = try hooks.runEvent(a, io, .{
        .workspace = workspace,
        .home_dir = home,
        .claude_home = claude_home,
        .session_id = "cli-test",
        .base_env = env,
    }, event, target, aliases, payload);
    defer out.deinit(a);

    var runs_json: std.ArrayList(api.Run) = .empty;
    for (out.runs.items) |r| {
        try runs_json.append(a, .{
            .command = r.command,
            .source = r.source.toString(),
            .plugin = r.plugin_name,
            .exit_code = r.exit_code,
            .timed_out = r.timed_out,
            .duration_ms = r.duration_ms,
            .decision = @tagName(r.decision),
            .reason = r.reason,
        });
    }
    return std.json.Stringify.valueAlloc(allocator, api.Report{
        .event = event.toString(),
        .decision = @tagName(out.decision),
        .reason = out.reason,
        .additional_context = out.additional_context,
        .updated_input = out.updated_input_json,
        .runs = runs_json.items,
        .diagnostics = out.diagnostics.items,
    }, .{});
}
