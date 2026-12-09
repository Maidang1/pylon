//! Native lifecycle hooks inspection and dry-run CLI.
const std = @import("std");
const core = @import("../client.zig");
const store = @import("manage_store.zig");
const hooks = @import("../hooks/hooks.zig");
const frames = @import("../protocol/frames.zig");

const eq = core.eq;

pub const help =
    \\Usage:
    \\  pylon-agent hooks list [--json]
    \\  pylon-agent hooks test <event> [--tool NAME] [--input JSON] [--prompt TEXT] [--json]
    \\
    \\Events: SessionStart, UserPromptSubmit, PreToolUse, PostToolUse, Stop, SubagentStop, Notification, PreCompact
;

pub fn run(ctx: *core.Context, argv: []const []const u8) ![]const u8 {
    if (argv.len == 0) return ctx.fail(help);
    const sub = argv[0];
    const rest = argv[1..];
    if (eq(sub, "list") or eq(sub, "ls")) return cmdList(ctx, rest);
    if (eq(sub, "test")) return cmdTest(ctx, rest);
    return ctx.fail(help);
}

fn claudeHome(ctx: *core.Context) ?[]const u8 {
    const h = ctx.env.get("HOME") orelse return null;
    return std.fs.path.join(ctx.allocator, &.{ h, ".claude" }) catch null;
}

fn userHome(ctx: *core.Context) ![]const u8 {
    return store.canonical(ctx, try std.fs.path.resolve(ctx.allocator, &.{ ctx.paths.workspace, ctx.paths.home }));
}

fn cmdList(ctx: *core.Context, argv: []const []const u8) ![]const u8 {
    var json_out = false;
    for (argv) |arg| {
        if (eq(arg, "--json")) json_out = true else return ctx.fail(help);
    }
    const uh = try userHome(ctx);
    const ch = claudeHome(ctx);
    const raw = try hooks.stateJson(ctx.allocator, ctx.io, ctx.paths.workspace, uh, ch);
    if (json_out) return raw;

    const parsed = try std.json.parseFromSlice(std.json.Value, ctx.allocator, raw, .{});
    const arr = core.field(parsed.value, "hooks");
    const diags = core.field(parsed.value, "diagnostics");

    var lines: std.ArrayList([]const u8) = .empty;
    if (arr == .array) {
        for (arr.array.items) |h| {
            const matcher = core.text(h, "matcher");
            const plug = core.text(h, "plugin");
            const src = if (plug.len > 0)
                try std.fmt.allocPrint(ctx.allocator, "{s}:{s}", .{ core.text(h, "source"), plug })
            else
                core.text(h, "source");
            try lines.append(ctx.allocator, try std.fmt.allocPrint(ctx.allocator, "{s}\t{s}\t{s}\t{s}", .{
                core.text(h, "event"),
                if (matcher.len == 0) "*" else matcher,
                src,
                core.text(h, "command"),
            }));
        }
    }
    if (lines.items.len == 0) try lines.append(ctx.allocator, "No hooks configured.");
    if (diags == .array and diags.array.items.len > 0) {
        try lines.append(ctx.allocator, "");
        try lines.append(ctx.allocator, "Diagnostics:");
        for (diags.array.items) |d| {
            if (d == .string) try lines.append(ctx.allocator, try std.fmt.allocPrint(ctx.allocator, "  {s}", .{d.string}));
        }
    }
    return std.mem.join(ctx.allocator, "\n", lines.items);
}

fn cmdTest(ctx: *core.Context, argv: []const []const u8) ![]const u8 {
    var event_name: ?[]const u8 = null;
    var tool_name: []const u8 = "sh.run";
    var input_json: []const u8 = "{}";
    var prompt_text: []const u8 = "test prompt";
    var json_out = false;

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (eq(arg, "--json")) {
            json_out = true;
        } else if (eq(arg, "--tool")) {
            i += 1;
            if (i >= argv.len) return ctx.fail("--tool requires a value");
            tool_name = argv[i];
        } else if (eq(arg, "--input")) {
            i += 1;
            if (i >= argv.len) return ctx.fail("--input requires a JSON object");
            input_json = argv[i];
        } else if (eq(arg, "--prompt")) {
            i += 1;
            if (i >= argv.len) return ctx.fail("--prompt requires a value");
            prompt_text = argv[i];
        } else if (arg.len > 0 and arg[0] == '-') {
            return ctx.fail(help);
        } else if (event_name == null) {
            event_name = arg;
        } else {
            return ctx.fail(help);
        }
    }

    const ev_str = event_name orelse return ctx.fail(help);
    const event = hooks.Event.fromString(ev_str) orelse
        return store.fail(ctx, "Unknown hook event '{s}'. Valid: SessionStart, UserPromptSubmit, PreToolUse, PostToolUse, Stop, SubagentStop, Notification, PreCompact", .{ev_str});

    const a = ctx.allocator;
    const uh = try userHome(ctx);
    const ch = claudeHome(ctx);

    var target: []const u8 = "";
    var alias_slots: [2][]const u8 = undefined;
    var mcp_buf: [128]u8 = undefined;
    var aliases: []const []const u8 = &.{};
    var payload: []const u8 = undefined;

    switch (event) {
        .PreToolUse, .PostToolUse => {
            const parsed_in = std.json.parseFromSlice(std.json.Value, a, input_json, .{}) catch
                return ctx.fail("--input must be valid JSON");
            if (parsed_in.value != .object) return ctx.fail("--input must be a JSON object");
            target = tool_name;
            aliases = hooks.toolAliases(
                tool_name,
                core.text(parsed_in.value, "server"),
                core.text(parsed_in.value, "tool"),
                &alias_slots,
                &mcp_buf,
            );
            payload = try hooks.buildToolPayloadJson(
                a,
                event,
                "cli-test",
                ctx.paths.workspace,
                tool_name,
                parsed_in.value.object,
                if (event == .PostToolUse) true else null,
                if (event == .PostToolUse) "" else null,
            );
        },
        .UserPromptSubmit => {
            var aw: std.Io.Writer.Allocating = .init(a);
            const w = &aw.writer;
            try w.writeAll("{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":\"cli-test\",\"cwd\":");
            try frames.writeJsonString(w, ctx.paths.workspace);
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
            try o.str("cwd", ctx.paths.workspace);
            try o.str("source", "startup");
            payload = try o.finish();
        },
        .Stop, .SubagentStop => {
            var o = try frames.JsonObject.init(a);
            try o.str("hook_event_name", event.toString());
            try o.str("session_id", "cli-test");
            try o.str("cwd", ctx.paths.workspace);
            try o.boolean("stop_hook_active", false);
            try o.str("last_assistant_message", prompt_text);
            payload = try o.finish();
        },
        .Notification => {
            target = if (eq(tool_name, "sh.run")) "idle_prompt" else tool_name;
            var o = try frames.JsonObject.init(a);
            try o.str("hook_event_name", "Notification");
            try o.str("session_id", "cli-test");
            try o.str("cwd", ctx.paths.workspace);
            try o.str("notification_type", target);
            try o.str("message", prompt_text);
            payload = try o.finish();
        },
        .PreCompact => {
            target = "manual";
            var o = try frames.JsonObject.init(a);
            try o.str("hook_event_name", "PreCompact");
            try o.str("session_id", "cli-test");
            try o.str("cwd", ctx.paths.workspace);
            try o.str("trigger", "manual");
            try o.str("custom_instructions", prompt_text);
            payload = try o.finish();
        },
    }

    var out = try hooks.runEvent(a, ctx.io, .{
        .workspace = ctx.paths.workspace,
        .home_dir = uh,
        .claude_home = ch,
        .session_id = "cli-test",
        .base_env = ctx.env,
    }, event, target, aliases, payload);
    defer out.deinit(a);

    if (json_out) {
        const RunJson = struct {
            command: []const u8,
            source: []const u8,
            plugin: ?[]const u8,
            exit_code: i64,
            timed_out: bool,
            duration_ms: i64,
            decision: []const u8,
            reason: []const u8,
        };
        var runs_json: std.ArrayList(RunJson) = .empty;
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
        return store.json(ctx, .{
            .event = event.toString(),
            .decision = @tagName(out.decision),
            .reason = out.reason,
            .additional_context = out.additional_context,
            .updated_input = out.updated_input_json,
            .runs = runs_json.items,
            .diagnostics = out.diagnostics.items,
        }, false);
    }

    var lines: std.ArrayList([]const u8) = .empty;
    try lines.append(a, try std.fmt.allocPrint(a, "Event: {s} | Decision: {s} | Runs: {d}", .{ event.toString(), @tagName(out.decision), out.runs.items.len }));
    if (out.reason.len > 0) try lines.append(a, try std.fmt.allocPrint(a, "Reason: {s}", .{out.reason}));
    if (out.additional_context.len > 0) try lines.append(a, try std.fmt.allocPrint(a, "Additional context: {s}", .{out.additional_context}));
    if (out.updated_input_json) |uj| try lines.append(a, try std.fmt.allocPrint(a, "Updated input: {s}", .{uj}));
    for (out.runs.items) |r| {
        try lines.append(a, try std.fmt.allocPrint(a, "  [{s}] exit={d} ({d} ms): {s}", .{ r.source.toString(), r.exit_code, r.duration_ms, r.command }));
    }
    for (out.diagnostics.items) |d| {
        try lines.append(a, try std.fmt.allocPrint(a, "  diag: {s}", .{d}));
    }
    return std.mem.join(a, "\n", lines.items);
}

test "hooks help mentions supported events" {
    try std.testing.expect(std.mem.indexOf(u8, help, "PreToolUse") != null);
    try std.testing.expect(std.mem.indexOf(u8, help, "SubagentStop") != null);
}
