//! Native lifecycle hooks inspection and dry-run CLI.
const std = @import("std");
const core = @import("../shared/client.zig");
const fs = @import("../../core/fs.zig");
const api = @import("../../core/protocol/hook_inspection.zig");

const eq = core.eq;

pub const help =
    \\Usage:
    \\  pylon-agent hooks list [--json]
    \\  pylon-agent hooks test <event> [--tool NAME] [--input JSON] [--prompt TEXT] [--json]
    \\
    \\Events: SessionStart, UserPromptSubmit, PreToolUse, PostToolUse, Stop, SubagentStop, Notification, PreCompact
;

pub fn run(ctx: *core.Context, service: api.Service, argv: []const []const u8) ![]const u8 {
    if (argv.len == 0) return ctx.fail(help);
    const sub = argv[0];
    const rest = argv[1..];
    if (eq(sub, "list") or eq(sub, "ls")) return cmdList(ctx, service, rest);
    if (eq(sub, "test")) return cmdTest(ctx, service, rest);
    return ctx.fail(help);
}

fn claudeHome(ctx: *core.Context) ?[]const u8 {
    const h = ctx.env.get("HOME") orelse return null;
    return std.fs.path.join(ctx.allocator, &.{ h, ".claude" }) catch null;
}

fn userHome(ctx: *core.Context) ![]const u8 {
    return fs.canonical(ctx.allocator, ctx.io, try std.fs.path.resolve(ctx.allocator, &.{ ctx.paths.workspace, ctx.paths.home }));
}

fn cmdList(ctx: *core.Context, service: api.Service, argv: []const []const u8) ![]const u8 {
    var json_out = false;
    for (argv) |arg| {
        if (eq(arg, "--json")) json_out = true else return ctx.fail(help);
    }
    const uh = try userHome(ctx);
    const ch = claudeHome(ctx);
    const raw = try service.list(ctx.allocator, ctx.io, ctx.paths.workspace, uh, ch);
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

fn cmdTest(ctx: *core.Context, service: api.Service, argv: []const []const u8) ![]const u8 {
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
    const event = api.Event.fromString(ev_str) orelse
        return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Unknown hook event '{s}'. Valid: SessionStart, UserPromptSubmit, PreToolUse, PostToolUse, Stop, SubagentStop, Notification, PreCompact", .{ev_str}));

    const a = ctx.allocator;
    const uh = try userHome(ctx);
    const ch = claudeHome(ctx);

    var input: std.json.ObjectMap = .empty;
    if (event == .PreToolUse or event == .PostToolUse) {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, input_json, .{}) catch
            return ctx.fail("--input must be valid JSON");
        if (parsed != .object) return ctx.fail("--input must be a JSON object");
        input = parsed.object;
    }
    const raw = try service.inspect(a, ctx.io, ctx.paths.workspace, uh, ch, ctx.env, .{
        .event = event,
        .tool = tool_name,
        .input = input,
        .prompt = prompt_text,
    });
    if (json_out) return raw;
    const out = try std.json.parseFromSliceLeaky(api.Report, a, raw, .{ .ignore_unknown_fields = true });
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.append(a, try std.fmt.allocPrint(a, "Event: {s} | Decision: {s} | Runs: {d}", .{ event.toString(), out.decision, out.runs.len }));
    if (out.reason.len > 0) try lines.append(a, try std.fmt.allocPrint(a, "Reason: {s}", .{out.reason}));
    if (out.additional_context.len > 0) try lines.append(a, try std.fmt.allocPrint(a, "Additional context: {s}", .{out.additional_context}));
    if (out.updated_input) |uj| try lines.append(a, try std.fmt.allocPrint(a, "Updated input: {s}", .{uj}));
    for (out.runs) |r| {
        try lines.append(a, try std.fmt.allocPrint(a, "  [{s}] exit={d} ({d} ms): {s}", .{ r.source, r.exit_code, r.duration_ms, r.command }));
    }
    for (out.diagnostics) |d| {
        try lines.append(a, try std.fmt.allocPrint(a, "  diag: {s}", .{d}));
    }
    return std.mem.join(a, "\n", lines.items);
}

test "hooks help mentions supported events" {
    try std.testing.expect(std.mem.indexOf(u8, help, "PreToolUse") != null);
    try std.testing.expect(std.mem.indexOf(u8, help, "SubagentStop") != null);
}
