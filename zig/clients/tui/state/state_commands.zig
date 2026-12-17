//! Interpret user input and issue daemon requests. The state reducer consumes acknowledgements.
const std = @import("std");
const heartbeat = @import("../../shared/heartbeat.zig");
const j = @import("state_json.zig");
const model_info = @import("model_catalog.zig");
const caps = @import("../../shared/model_capabilities.zig");
const Option = @import("../prompt.zig").Option;
const Allocator = std.mem.Allocator;
const trim = @import("../../../core/text.zig").trim;
const parseRlmDepth = @import("../../../core/protocol/frames.zig").parseRlmDepth;

const Spec = struct { desc: []const u8, takes_args: bool = false };
const specs = .{
    .config = Spec{ .desc = "Configure the API or manage /config resources", .takes_args = true },
    .login = Spec{ .desc = "API Config or provider login [list|ID [device|oauth]|refresh|cancel]", .takes_args = true },
    .models = Spec{ .desc = "Browse or select a model [/model [ID]]", .takes_args = true },
    .@"subagent-model" = Spec{ .desc = "Show or set subagent/compaction model (or 'inherit')", .takes_args = true },
    .theme = Spec{ .desc = "Select a built-in or discovered terminal theme", .takes_args = true },
    .vars = Spec{ .desc = "Toggle Python 3.12 persistent namespace inspector" },
    .usage = Spec{ .desc = "Toggle Usage workbench panel" },
    .tasks = Spec{ .desc = "Toggle Background Tasks & Subagents panel" },
    .shells = Spec{ .desc = "List kernel Bash jobs, inspect their output or stop a running job" },
    .sessions = Spec{ .desc = "Manage workspace sessions [/sessions archived]", .takes_args = true },
    .archive = Spec{ .desc = "Hide a session from the active list [/archive ID]", .takes_args = true },
    .unarchive = Spec{ .desc = "Restore an archived session by ID", .takes_args = true },
    .skills = Spec{ .desc = "Inspect & toggle discovered Skills (auto/manual/model/off)" },
    .mcp = Spec{ .desc = "Discover MCP services, log in and manage tools and trust" },
    .hooks = Spec{ .desc = "Inspect discovered lifecycle hooks" },
    .plugins = Spec{ .desc = "Search installed plugins and marketplaces with /plugins [search]", .takes_args = true },
    .refine = Spec{ .desc = "Review harness edits · /refine [--global] [instructions] · history · rollback ID · auto", .takes_args = true },
    .compact = Spec{ .desc = "Compact earlier conversation (preserves Python vars)", .takes_args = true },
    .undo = Spec{ .desc = "Undo the last turn: conversation, Python vars and workspace files" },
    .redo = Spec{ .desc = "Redo what the last /undo took back" },
    .rewind = Spec{ .desc = "Pick a turn and go back to before it" },
    .clear = Spec{ .desc = "Start a fresh session (the current one is kept in /sessions)" },
    .rlm = Spec{ .desc = "Open RLM Subagent tree & drill-down view" },
    .board = Spec{ .desc = "Show recent agent posts, claims and votes [topic]", .takes_args = true },
    .reset = Spec{ .desc = "Alias of /clear" },
    .help = Spec{ .desc = "Show keyboard shortcuts" },
    .hotkeys = Spec{ .desc = "Show current keyboard shortcuts and binding names" },
    .update = Spec{ .desc = "Confirm a background update of the installed CLI" },
    .nightly = Spec{ .desc = "Select the nightly release channel [on|off|status]", .takes_args = true },
    .context = Spec{ .desc = "Inspect token usage and compaction threshold" },
    .@"system-prompt" = Spec{ .desc = "Inspect instructions assembled for this session" },
    .diff = Spec{ .desc = "Show staged, unstaged and untracked workspace changes" },
    .review = Spec{ .desc = "Review Git changes [--uncommitted | --base BRANCH | --commit REV] [focus]", .takes_args = true },
    .btw = Spec{ .desc = "Ask privately (/side) · reply to follow up · Esc returns", .takes_args = true },
    .tier = Spec{ .desc = "Show or set service tier: auto, default, flex, priority", .takes_args = true },
    .fast = Spec{ .desc = "Toggle priority service tier" },
    .speed = Spec{ .desc = "Toggle latest and average output speed [on|off]", .takes_args = true },
    .effort = Spec{ .desc = "Select reasoning level (/thinking)", .takes_args = true },
    .verify = Spec{ .desc = "Check a task before completion: /verify TASK --gate COMMAND", .takes_args = true },
    .search = Spec{ .desc = "Search the live web for a question", .takes_args = true },
    .plan = Spec{ .desc = "Plan [task] or implement the last approved plan: /plan implement", .takes_args = true },
    .@"resume" = Spec{ .desc = "Browse sessions or resume by ID or file", .takes_args = true },
    .new = Spec{ .desc = "Start a session [--name name --] [prompt]", .takes_args = true },
    .heartbeats = Spec{ .desc = "Manage heartbeats across sessions", .takes_args = true },
    .factory = Spec{ .desc = "Manage machines and background runs", .takes_args = true },
    .reload = Spec{ .desc = "Reload keybindings, themes, skills, MCP and provider settings" },
    .attach = Spec{ .desc = "Add an image from a file or --clipboard", .takes_args = true },
    .@"attach-image" = Spec{ .desc = "Add an image from a file or --clipboard", .takes_args = true },
    .@"attach-video" = Spec{ .desc = "Attach a Gemini video or sample stills [--native|--frames N] FILE", .takes_args = true },
    .steer = Spec{ .desc = "Deliver guidance at the next model step", .takes_args = true },
    .queue = Spec{ .desc = "Queue a follow-up or inspect pending input [/queue [--resume|--clear|--abort|MESSAGE]]", .takes_args = true },
    .provider = Spec{ .desc = "Choose Responses, Anthropic, Chat Completions, Gemini, Bedrock or a saved provider", .takes_args = true },
    .@"rlm-max-depth" = Spec{ .desc = "Show or set subagent depth [N [--global]]", .takes_args = true },
    .share = Spec{ .desc = "Publish the Markdown transcript to a secret GitHub gist: /share gist", .takes_args = true },
    .logout = Spec{ .desc = "Remove a provider credential [list|ID] or clear the API key", .takes_args = true },
    .changelog = Spec{ .desc = "Show the recent Pylon commits included in this build" },
    .logs = Spec{ .desc = "List local logs, journal and artifacts" },
    .telemetry = Spec{ .desc = "Anonymous usage counters [status|on|off]", .takes_args = true },
    .traces = Spec{ .desc = "Trace metadata [status|on|off|preview|upload|upload-current|upload-all|login]", .takes_args = true },
    .goal = Spec{ .desc = "Set an objective, inspect progress, pause, resume, complete or clear", .takes_args = true },
    .autonomous = Spec{ .desc = "Run a goal with --turns N, --tokens N or --seconds N", .takes_args = true },
    .loop = Spec{ .desc = "Repeat a prompt: /loop [5m] [prompt]. Omit the interval for model-paced checks", .takes_args = true },
    .schedule = Spec{ .desc = "Schedule in/every/at or five-field cron (UTC), pause/resume/remove ID", .takes_args = true },
    .cron = Spec{ .desc = "UTC schedule [add] in/every/each/at, @daily or five fields · list/pause/resume/cancel", .takes_args = true },
    .heartbeat = Spec{ .desc = "/heartbeat [--steer|--follow-up] [5m] <prompt> or pause/resume/stop/clear [ID]", .takes_args = true },
    .fork = Spec{ .desc = "Fork here or before a turn · /fork --turn ID [title | --summarize [focus]]", .takes_args = true },
    .clone = Spec{ .desc = "Alias for /fork [--turn <id>] [title]", .takes_args = true },
    .tree = Spec{ .desc = "Browse branches · /tree [--switch|--edit] ID [--summarize [focus]] · summary may cost extra", .takes_args = true },
    .rename = Spec{ .desc = "Rename this session: /rename <title>", .takes_args = true },
    .@"export" = Spec{ .desc = "Export a local .html (default), .jsonl or .md file", .takes_args = true },
    .import = Spec{ .desc = "Import a session [/import [--list-branches | --branch ID | --all-branches] PATH]", .takes_args = true },
    .copy = Spec{ .desc = "Copy the last assistant reply, or /copy all for the transcript", .takes_args = true },
    .session = Spec{ .desc = "Show current session details" },
    .detach = Spec{ .desc = "Detach TUI (keeps pylond & Python kernel alive)" },
};
const Command = std.meta.FieldEnum(@TypeOf(specs));
pub const builtin_commands = blk: {
    const names = std.meta.fieldNames(@TypeOf(specs));
    var options: [names.len]Option = undefined;
    for (names, 0..) |name, i| {
        const spec = @field(specs, name);
        options[i] = .{ .cmd = "/" ++ name, .desc = spec.desc, .takes_args = spec.takes_args, .run_bare = switch (@field(Command, name)) {
            .login, .logout, .models, .queue, .tree, .effort, .heartbeat, .cron => true,
            .loop, .new, .speed, .nightly, .heartbeats, .factory, .board, .traces, .telemetry, .plugins, .config, .@"rlm-max-depth" => true,
            else => false,
        } };
    }
    break :blk options;
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn builtin(name: []const u8) ?Command {
    return std.meta.stringToEnum(Command, name);
}
fn resolve(name: []const u8, args: []const u8) ?Command {
    if (eq(name, "name")) return if (args.len == 0) .session else .rename;
    if (eq(name, "heartbeats") and args.len != 0) return .schedule;
    const aliases = .{ .settings = .config, .model = .models, .thinking = .effort, .side = .btw, .quit = .detach, .plugin = .plugins };
    inline for (comptime std.meta.fieldNames(@TypeOf(aliases))) |alias| {
        if (eq(name, alias)) return @field(aliases, alias);
    }
    return builtin(name);
}
fn skillVisible(row: j.Value) bool {
    const visibility = j.text(row, "visibility");
    return j.flag(row, "valid") and j.text(row, "shadowed_by").len == 0 and
        (eq(visibility, "auto") or eq(visibility, "manual"));
}
fn setting(s: anytype, key: []const u8, fallback: []const u8) []const u8 {
    const v = j.get(s.panels.config(), key);
    return if (v == .string) v.string else fallback;
}

const Protocol = @import("../../../core/provider_auth.zig").Protocol;

/// Options use the caller's render arena and include manually invocable skills.
pub fn suggestions(arena: Allocator, s: anytype, typed: []const u8) ![]const Option {
    var options: std.ArrayList(Option) = .empty;
    const tiers = model_info.activeTarget(s).tiers();
    const exact = if (typed.len > 1 and typed[0] == '/') resolve(typed[1..], "") else null;
    for (builtin_commands, 0..) |option, i| {
        if (!caps.contains(tiers, "priority") and eq(option.cmd, "/fast")) continue;
        var opt = option;
        // A complete alias like /model is already runnable even though /models
        // also matches the prefix. Keep the spelling for both Enter and Tab.
        if (exact != null and @backingInt(exact.?) == i and opt.run_bare and std.mem.startsWith(u8, opt.cmd, typed)) opt.cmd = typed;
        if (eq(opt.cmd, "/tasks")) opt.desc = try arena.print("{s} ({s})", .{ opt.desc, try s.keybindings.label(arena, .focusSubagents) });
        if (eq(opt.cmd, "/tier")) opt.desc = try arena.print("Show or set service tier: {s}", .{try std.mem.join(arena, ", ", tiers)});
        try options.append(arena, opt);
    }
    if (typed.len > 1 and std.mem.startsWith(u8, "/thinking", typed))
        try options.append(arena, .{ .cmd = "/thinking", .desc = "Select reasoning level (/effort)", .takes_args = true, .run_bare = true });
    if (typed.len > 1 and std.mem.startsWith(u8, "/side", typed))
        try options.append(arena, .{ .cmd = "/side", .desc = "Ask a private side question (/btw)", .takes_args = true });
    for (s.panels.rows(.skills)) |row| {
        if (!skillVisible(row)) continue;
        const name = j.text(row, "name");
        const prefix: []const u8 = if (resolve(name, "") != null) "/skill:" else "/";
        const hint = j.text(row, "argument_hint");
        const description = j.text(row, "description");
        const label = if (description.len == 0) j.text(row, "source") else description;
        try options.append(arena, .{ .cmd = try std.mem.concat(arena, u8, &.{ prefix, name }), .takes_args = true, .desc = if (hint.len == 0) label else try arena.print("{s} · {s}", .{ hint, label }) });
    }
    return options.items;
}

pub fn effortDesc(level: []const u8) []const u8 {
    if (eq(level, "default")) return "Provider or model default";
    if (eq(level, "none")) return "No reasoning (off)";
    if (eq(level, "minimal")) return "Very brief reasoning";
    if (eq(level, "low")) return "Light reasoning";
    if (eq(level, "medium")) return "Moderate reasoning";
    if (eq(level, "high")) return "Deep reasoning";
    if (eq(level, "xhigh")) return "Very deep reasoning";
    if (eq(level, "max")) return "Maximum reasoning";
    return "Model reasoning level";
}

fn appendOption(out: *std.ArrayList(Option), arena: Allocator, opt: Option) !void {
    try out.append(arena, opt);
}

/// Argument options for slash commands with enum values or subcommands.
pub fn argSuggestions(arena: Allocator, s: anytype, raw: []const u8) ![]const Option {
    if (raw.len <= 1 or raw[0] != '/') return &.{};
    const suffix = @import("../../../core/text.zig").lastToken(raw);
    const before = trim(raw[1 .. raw.len - suffix.len]);
    if (before.len == 0) return &.{};
    const first_tok = words(before);
    const cmd = resolve(first_tok.first, " ") orelse return &.{};

    var prev_buf: [4][]const u8 = undefined;
    var prev_len: usize = 0;
    var rest = first_tok.rest;
    while (rest.len > 0) {
        if (prev_len == prev_buf.len) return &.{};
        const tok = words(rest);
        prev_buf[prev_len] = tok.first;
        prev_len += 1;
        rest = tok.rest;
    }
    const prev_args = prev_buf[0..prev_len];

    var out: std.ArrayList(Option) = .empty;
    switch (cmd) {
        .plan => if (prev_args.len == 0 and s.prepared_plan != null and eq(s.mode, "plan")) {
            try appendOption(&out, arena, .{ .cmd = "implement", .desc = "Start a new session with the completed plan" });
        },
        .review => if (prev_args.len == 0) {
            try appendOption(&out, arena, .{ .cmd = "--uncommitted", .desc = "Review workspace changes" });
            try appendOption(&out, arena, .{ .cmd = "--base", .desc = "Review the branch against its merge base", .takes_args = true });
            try appendOption(&out, arena, .{ .cmd = "--commit", .desc = "Review one commit", .takes_args = true });
        },
        .config => if (prev_args.len == 0) {
            try appendOption(&out, arena, .{ .cmd = "resources", .desc = "Enable or disable skills, prompts and themes" });
        },
        .theme => if (prev_args.len == 0) {
            try appendOption(&out, arena, .{ .cmd = "dark", .desc = "Dark terminal theme", .active = s.custom_theme == null and s.theme == .dark });
            try appendOption(&out, arena, .{ .cmd = "light", .desc = "Light terminal theme", .active = s.custom_theme == null and s.theme == .light });
            for (s.themes) |*def| try appendOption(&out, arena, .{ .cmd = def.name, .desc = "Custom theme", .active = s.custom_theme == def });
        },
        .login, .logout => if (prev_args.len == 0) {
            try appendOption(&out, arena, .{ .cmd = "list", .desc = "Show credential status" });
            if (cmd == .login) {
                try appendOption(&out, arena, .{ .cmd = "refresh", .desc = "Refresh an OAuth token" });
                if (s.auth_job != null) try appendOption(&out, arena, .{ .cmd = "cancel", .desc = "Cancel the pending login" });
            }
            for (@import("provider_login.zig").rows(s, arena) catch &.{}) |row| {
                if (if (cmd == .logout) row.source != .stored else !row.device and !row.oauth) continue;
                try appendOption(&out, arena, .{ .cmd = row.id, .desc = @tagName(row.status), .active = row.selected });
            }
        },
        .provider => if (prev_args.len == 0) {
            const current = setting(s, "provider_id", (@import("provider_login.zig").selected(s, arena) catch null) orelse setting(s, "provider", "responses"));
            try appendOption(&out, arena, .{ .cmd = "responses", .desc = "OpenAI Responses API", .active = eq(current, "responses") });
            try appendOption(&out, arena, .{ .cmd = "anthropic", .desc = "Anthropic Messages API", .active = eq(current, "anthropic") });
            try appendOption(&out, arena, .{ .cmd = "chat_completions", .desc = "OpenAI Chat Completions API", .active = eq(current, "chat_completions") });
            try appendOption(&out, arena, .{ .cmd = "google", .desc = "Google Gemini GenerateContent API", .active = eq(current, "google") });
            try appendOption(&out, arena, .{ .cmd = "bedrock", .desc = "Amazon Bedrock ConverseStream", .active = eq(current, "bedrock") });
            for (@import("provider_login.zig").rows(s, arena) catch &.{}) |row| {
                if (row.source != .stored) continue;
                if (std.meta.stringToEnum(Protocol, row.id) == null) try appendOption(&out, arena, .{ .cmd = row.id, .desc = @tagName(row.status), .active = row.selected });
            }
        },
        .tier => if (prev_args.len == 0) {
            const current = setting(s, "service_tier", "auto");
            for (model_info.activeTarget(s).tiers()) |tier| {
                const desc: []const u8 = if (eq(tier, "auto")) "Provider default routing" else if (eq(tier, "default")) "Standard service tier" else if (eq(tier, "flex")) "Lower-cost flexible tier" else "Faster priority tier";
                try appendOption(&out, arena, .{ .cmd = tier, .desc = desc, .active = eq(current, tier) });
            }
        },
        .effort => if (prev_args.len == 0) {
            const models = @import("model_catalog.zig");
            const current = setting(s, "reasoning_effort", "default");
            const model = try models.currentRow(s, arena);
            for (try models.levels(s, arena, model)) |level| {
                try appendOption(&out, arena, .{ .cmd = level, .desc = effortDesc(level), .active = eq(current, level) or (eq(current, "off") and eq(level, "none")) });
            }
        },
        .@"rlm-max-depth" => if (prev_args.len == 0) {
            const depths = [_]struct { cmd: []const u8, desc: []const u8 }{
                .{ .cmd = "0", .desc = "Disable subagents" },
                .{ .cmd = "1", .desc = "1 level of subagents" },
                .{ .cmd = "2", .desc = "2 levels of subagents" },
                .{ .cmd = "3", .desc = "3 levels of subagents" },
                .{ .cmd = "4", .desc = "4 levels of subagents" },
                .{ .cmd = "5", .desc = "5 levels of subagents" },
                .{ .cmd = "6", .desc = "6 levels of subagents" },
                .{ .cmd = "7", .desc = "7 levels of subagents" },
                .{ .cmd = "8", .desc = "8 levels of subagents" },
            };
            for (depths, 0..) |d, i| {
                try appendOption(&out, arena, .{ .cmd = d.cmd, .desc = d.desc, .active = i == s.max_depth });
            }
            // Enter accepts the active suggestion. Never expand a typed 10 into 1024.
            if (suffix.len == 0 and s.max_depth >= depths.len) try appendOption(&out, arena, .{ .cmd = try arena.print("{d}", .{s.max_depth}), .desc = "Current depth limit", .active = true });
        } else if (prev_args.len == 1 and parseRlmDepth(prev_args[0]) != null) {
            try appendOption(&out, arena, .{ .cmd = "--global", .desc = "Also save as the default for new sessions" });
        },
        .telemetry, .traces => if (prev_args.len == 0) {
            try appendOption(&out, arena, .{ .cmd = "status", .desc = "Show collector, consent and last delivery" });
            try appendOption(&out, arena, .{ .cmd = "on", .desc = if (cmd == .traces) "Allow automatic and manual trace metadata uploads" else "Allow anonymous turn counters" });
            try appendOption(&out, arena, .{ .cmd = "off", .desc = "Revoke consent for this collector" });
            if (cmd == .traces) {
                try appendOption(&out, arena, .{ .cmd = "preview", .desc = "Inspect local findings and shareable metadata" });
                inline for (.{ "upload", "upload-current" }) |action| try appendOption(&out, arena, .{ .cmd = action, .desc = "Share active branch metadata including past turns" });
                try appendOption(&out, arena, .{ .cmd = "upload-all", .desc = "Share all unarchived root traces in this workspace" });
                try appendOption(&out, arena, .{ .cmd = "login", .desc = "Save PYLON_TRACES_TOKEN for this collector" });
            }
        },
        .speed, .factory, .nightly => if (prev_args.len == 0) {
            if (cmd == .nightly) try appendOption(&out, arena, .{ .cmd = "status", .desc = "Show update channel" });
            try appendOption(&out, arena, .{ .cmd = "on", .desc = "Enable" });
            try appendOption(&out, arena, .{ .cmd = "off", .desc = "Disable" });
            if (cmd == .factory) {
                try appendOption(&out, arena, .{ .cmd = "status", .desc = "Inspect Factory access or a run", .takes_args = true });
                try appendOption(&out, arena, .{ .cmd = "runs", .desc = "Browse background runs" });
                try appendOption(&out, arena, .{ .cmd = "start", .desc = "Start a machine in the background", .takes_args = true });
                inline for (.{ "graph", "watch", "stop", "resume" }) |action| try appendOption(&out, arena, .{ .cmd = action, .desc = "Use /factory " ++ action ++ " RUN_ID", .takes_args = true });
                try appendOption(&out, arena, .{ .cmd = "validate", .desc = "Check a local machine", .takes_args = true });
                try appendOption(&out, arena, .{ .cmd = "run", .desc = "Run a machine in a new session", .takes_args = true });
            }
        },
        .copy => if (prev_args.len == 0) {
            try appendOption(&out, arena, .{ .cmd = "last", .desc = "Copy the last assistant reply" });
            try appendOption(&out, arena, .{ .cmd = "all", .desc = "Copy the full transcript" });
        },
        .share => if (prev_args.len == 0) {
            try appendOption(&out, arena, .{ .cmd = "gist", .desc = "Publish Markdown transcript to an unlisted GitHub gist" });
        },
        .refine => if (prev_args.len == 0) {
            try appendOption(&out, arena, .{ .cmd = "run", .desc = "Propose session edits" });
            try appendOption(&out, arena, .{ .cmd = "global", .desc = "Propose durable edits shared across sessions" });
            try appendOption(&out, arena, .{ .cmd = "history", .desc = "Show session and global refinements" });
            try appendOption(&out, arena, .{ .cmd = "rollback", .desc = "Rollback a refinement by ID", .takes_args = true });
            try appendOption(&out, arena, .{ .cmd = "auto", .desc = "Manage optional paid refinement after compaction", .takes_args = true });
        } else if (prev_args.len == 1 and eq(prev_args[0], "auto")) {
            try appendOption(&out, arena, .{ .cmd = "status", .desc = "Inspect automatic refinement and cooldown" });
            try appendOption(&out, arena, .{ .cmd = "on", .desc = "Allow extra model charges and automatic local edits in full_access" });
            try appendOption(&out, arena, .{ .cmd = "off", .desc = "Cancel and disable automatic refinement" });
        },
        .plugins => {
            if (prev_args.len == 0) {
                try appendOption(&out, arena, .{ .cmd = "list", .desc = "List installed plugins" });
                try appendOption(&out, arena, .{ .cmd = "enable", .desc = "Enable a plugin: <name> [user|project]", .takes_args = true });
                try appendOption(&out, arena, .{ .cmd = "disable", .desc = "Disable a plugin: <name> [user|project]", .takes_args = true });
            } else if (prev_args.len == 2 and (eq(prev_args[0], "enable") or eq(prev_args[0], "disable"))) {
                try appendOption(&out, arena, .{ .cmd = "user", .desc = "Save toggle in user scope" });
                try appendOption(&out, arena, .{ .cmd = "project", .desc = "Save toggle in project scope" });
            }
        },
        .btw => if (prev_args.len == 0) {
            try appendOption(&out, arena, .{ .cmd = "clear", .desc = "Clear private /btw history" });
            try appendOption(&out, arena, .{ .cmd = "cancel", .desc = "Cancel the in-flight /btw request" });
        },
        .goal => if (prev_args.len == 0) {
            try appendOption(&out, arena, .{ .cmd = "status", .desc = "Inspect current goal and schedules" });
            try appendOption(&out, arena, .{ .cmd = "pause", .desc = "Pause the active goal" });
            try appendOption(&out, arena, .{ .cmd = "resume", .desc = "Resume a paused goal" });
            try appendOption(&out, arena, .{ .cmd = "complete", .desc = "Mark the active goal complete" });
            try appendOption(&out, arena, .{ .cmd = "clear", .desc = "Clear the active goal" });
        },
        .autonomous => if (prev_args.len == 0) {
            try appendOption(&out, arena, .{ .cmd = "status", .desc = "Inspect current goal and schedules" });
            try appendOption(&out, arena, .{ .cmd = "off", .desc = "Pause autonomous execution" });
            try appendOption(&out, arena, .{ .cmd = "pause", .desc = "Pause the active goal" });
            try appendOption(&out, arena, .{ .cmd = "resume", .desc = "Resume a paused goal" });
            try appendOption(&out, arena, .{ .cmd = "complete", .desc = "Mark the active goal complete" });
            try appendOption(&out, arena, .{ .cmd = "clear", .desc = "Clear the active goal" });
        },
        .heartbeat => if (prev_args.len == 0) {
            try appendOption(&out, arena, .{ .cmd = "--steer", .desc = "Deliver at the next safe model step (default)", .takes_args = true });
            try appendOption(&out, arena, .{ .cmd = "--follow-up", .desc = "Wait for an idle session", .takes_args = true });
            try appendOption(&out, arena, .{ .cmd = "--every", .desc = "Set the interval (default 5m)", .takes_args = true });
            try appendOption(&out, arena, .{ .cmd = "--deliver", .desc = "Select steer or follow_up", .takes_args = true });
            try appendOption(&out, arena, .{ .cmd = "status", .desc = "Show the current heartbeat" });
            try appendOption(&out, arena, .{ .cmd = "list", .desc = "List schedules and IDs" });
            inline for (.{ "pause", "resume", "stop", "clear" }) |op| {
                try appendOption(&out, arena, .{ .cmd = op, .desc = "Use /heartbeat " ++ op ++ " [ID]", .takes_args = true, .run_bare = true });
            }
        },
        .schedule, .cron => if (prev_args.len == 0) {
            if (cmd == .cron) {
                try appendOption(&out, arena, .{ .cmd = "add", .desc = "Schedule a prompt in this session", .takes_args = true });
                try appendOption(&out, arena, .{ .cmd = "cancel", .desc = "Remove a job by ID", .takes_args = true });
                inline for (.{ "@hourly", "@daily", "@weekly", "@monthly" }) |alias|
                    try appendOption(&out, arena, .{ .cmd = alias, .desc = "UTC " ++ alias[1..] ++ " schedule", .takes_args = true });
            }
            try appendOption(&out, arena, .{ .cmd = "status", .desc = "Inspect scheduled tasks" });
            try appendOption(&out, arena, .{ .cmd = "list", .desc = "List scheduled tasks" });
            try appendOption(&out, arena, .{ .cmd = "in", .desc = "Run once after a duration: in 5m <prompt>", .takes_args = true });
            try appendOption(&out, arena, .{ .cmd = "every", .desc = "Repeat on an interval: every 1h <prompt>", .takes_args = true });
            try appendOption(&out, arena, .{ .cmd = "at", .desc = "Run once at a time: at 2099-01-01 09:00 <prompt>", .takes_args = true });
            try appendOption(&out, arena, .{ .cmd = "cron", .desc = "Five-field UTC cron: cron MIN HOUR DAY MON WDAY <prompt>", .takes_args = true });
            try appendOption(&out, arena, .{ .cmd = "pause", .desc = "Pause a schedule by ID", .takes_args = true });
            try appendOption(&out, arena, .{ .cmd = "resume", .desc = "Resume a schedule by ID", .takes_args = true });
            try appendOption(&out, arena, .{ .cmd = "remove", .desc = "Remove a schedule by ID", .takes_args = true });
        },
        else => {},
    }
    return out.items;
}

pub const Slash = enum { command, skill, other };
pub const ParsedSlash = union(Slash) { command: Command, skill: []const u8, other: void };

fn parseSlash(s: anytype, input: Words) ParsedSlash {
    if (resolve(input.first, input.rest)) |cmd| return .{ .command = cmd };
    if (std.mem.startsWith(u8, input.first, "skill:") and input.first.len > "skill:".len)
        return .{ .skill = input.first["skill:".len..] };
    for (s.panels.rows(.skills)) |row| {
        if (skillVisible(row) and eq(j.text(row, "name"), input.first)) return .{ .skill = input.first };
        const plug = j.text(row, "plugin");
        if (plug.len > 0 and j.flag(row, "valid")) {
            const vis = j.text(row, "visibility");
            if (eq(vis, "auto") or eq(vis, "manual")) {
                const colon = std.mem.indexOfScalar(u8, input.first, ':');
                if (colon) |c| {
                    if (eq(plug, input.first[0..c]) and eq(j.text(row, "name"), input.first[c + 1 ..])) {
                        return .{ .skill = input.first };
                    }
                }
            }
        }
    }
    return .other;
}

pub fn classifySlash(s: anytype, raw: []const u8) ParsedSlash {
    const text = trim(raw);
    if (!std.mem.startsWith(u8, text, "/")) return .other;
    return parseSlash(s, words(text[1..]));
}

const Words = struct { first: []const u8, rest: []const u8 };
pub fn words(input: []const u8) Words {
    var end = input.len;
    var it = std.unicode.Utf8View.initUnchecked(input).iterator();
    while (it.nextCodepointSlice()) |bytes| {
        const at = it.i - bytes.len;
        const space = if (bytes.len == 1) std.ascii.isWhitespace(bytes[0]) else trim(bytes).len == 0;
        if (space) {
            end = @min(end, at);
        } else if (end != input.len) return .{ .first = input[0..end], .rest = input[at..] };
    }
    return .{ .first = input[0..end], .rest = "" };
}
fn noticeFmt(s: anytype, comptime fmt: []const u8, args: anytype) !void {
    try s.noticeFmt(fmt, args);
}
fn start(s: anytype, comptime event: []const u8, payload: anytype, echo_text: ?[]const u8) !void {
    if (s.connection != .connected or s.busy or s.pending_turn) return;
    try s.request(event, payload);
    s.pending_turn = true;
    s.pending_echo_text = echo_text;
}
pub fn submitShell(s: anytype, raw: []const u8) !void {
    const command = trim(raw);
    if (command.len != 0) try start(s, "shell.exec", .{ .command = command }, null);
}
pub fn submitWithImages(s: anytype, text: []const u8, images: []const []const u8) !void {
    if (s.connection != .connected or s.busy or s.pending_turn) return;
    if (s.autonomous.options != null and (text.len != 0 or images.len != 0)) return s.autonomous.submit(s, text, images);
    if (images.len != 0) {
        const echo = try s.a().print("[Images: {d}] {s}", .{ images.len, text });
        if (s.web_search) return start(s, "prompt.submit", .{ .text = text, .images = images, .web_search = true }, echo);
        return start(s, "prompt.submit", .{ .text = text, .images = images }, echo);
    }
    if (text.len != 0 and s.web_search) return start(s, "prompt.submit", .{ .text = text, .web_search = true }, try s.str(text));
    if (text.len != 0) try start(s, "prompt.submit", .{ .text = text }, try s.str(text));
}
pub const DraftAction = enum { keep, clear_text, clear_all };
pub fn runBuiltin(s: anytype, cmd: Command, args: []const u8) !DraftAction {
    if (cmd == .btw) return if (try s.side.command(s, args)) .clear_all else .keep;
    const opt = builtin_commands[@backingInt(cmd)];
    if (args.len != 0 and !opt.takes_args) {
        try s.noticeFmt("{s} takes no arguments.", .{opt.cmd});
        return .keep;
    }
    if (cmd == .theme) {
        if (args.len != 0) {
            @import("../themes.zig").select(s, args) catch {
                try s.notice("Usage: /theme [dark|light|NAME]");
                return .keep;
            };
            s.theme_chosen = true;
        }
        try s.noticeFmt("Theme: {s}", .{if (s.custom_theme) |def| def.name else @tagName(s.theme)});
        return .clear_text;
    }
    if (cmd == .new and args.len > 0 and s.connection == .connected) {
        const launch = @import("new_session.zig");
        const options = launch.parse(args) catch {
            try s.notice(launch.usage);
            return .keep;
        };
        try launch.begin(s, options);
        return .clear_all;
    }
    try dispatch(s, cmd, args);
    return switch (cmd) {
        .new, .clear, .reset => if (s.connection == .connected) .clear_all else .keep,
        else => .clear_text,
    };
}
pub fn submitSkill(s: anytype, name: []const u8, args: []const u8) !void {
    if (s.connection != .connected or s.busy or s.pending_turn) return;
    const display = if (args.len > 0) try s.a().print("/{s} {s}", .{ name, args }) else try s.a().print("/{s}", .{name});
    try start(s, "skill.invoke", .{ .name = name, .args = args }, display);
}

pub fn submit(s: anytype, raw: []const u8) !void {
    const text = trim(raw);
    if (std.mem.startsWith(u8, text, "!")) return submitShell(s, text[1..]);
    if (std.mem.startsWith(u8, text, "/")) {
        const input = words(text[1..]);
        switch (parseSlash(s, input)) {
            .command => |cmd| {
                _ = try runBuiltin(s, cmd, input.rest);
                return;
            },
            .skill => |name| return submitSkill(s, name, input.rest),
            .other => {},
        }
    }
    try submitWithImages(s, text, &.{});
}

fn dispatch(s: anytype, cmd: Command, args: []const u8) !void {
    const name = builtin_commands[@backingInt(cmd)].cmd;
    switch (cmd) {
        .attach, .@"attach-image", .@"attach-video" => return s.notice("Open the prompt editor to attach a file."),
        .detach => {
            s.want_detach = true;
            return;
        },
        .help, .hotkeys => {
            s.panel = .help;
            return;
        },
        .rlm => {
            s.panel = if (s.panel == .rlm) .none else .rlm;
            return;
        },
        .config, .login, .models => {
            if (cmd == .models and args.len != 0) {
                if (std.mem.indexOfAny(u8, args, " \t\n") != null) return s.notice("Usage: /model [ID]");
                return s.saveModel(.{ .model = args });
            }
            if (cmd == .login and args.len != 0) return @import("provider_login.zig").command(s, "login", args);
            if (cmd == .config and args.len != 0) {
                if (eq(args, "resources")) return @import("resources.zig").open(s);
                return s.notice("Usage: /config [resources]");
            }
            s.panel = if (cmd == .models) .models else .config;
            if (s.connection == .connected) try s.request("config.get", .{});
            if (cmd == .models) try @import("state_panels.zig").refreshModels(s);
            return;
        },
        .update, .nightly => return @import("update.zig").command(s, cmd == .nightly, args),
        .speed => {
            s.show_speed = if (args.len == 0) !s.show_speed else if (eq(args, "on")) true else if (eq(args, "off")) false else return s.notice("Usage: /speed [on|off]");
            if (!s.show_speed) return s.notice("Output speed hidden.");
            const speed = s.latest_speed orelse return s.notice("Output speed enabled. Waiting for a measured response.");
            return noticeFmt(s, "Last response {d:.1} tok/s · average {d:.1} tok/s including request latency.", .{ speed, s.averageSpeed() });
        },
        .diff, .review, .changelog, .share => {
            _ = try @import("../client_host.zig").command(s, name, args);
            return;
        },
        .tier, .fast, .effort, .provider, .@"subagent-model", .logout => return configCommand(s, cmd, args),
        .vars => {
            s.vars_visible = !s.vars_visible;
            if (s.vars_visible) s.usage_visible = false;
            if (s.vars_visible and s.connection == .connected) try s.request("vars.request", .{});
            return;
        },
        .usage => {
            s.usage_visible = !s.usage_visible;
            if (s.usage_visible) s.vars_visible = false;
            if (s.usage_visible and s.connection == .connected) try s.request("session.inspect", .{});
            return;
        },
        .tasks, .sessions, .skills, .mcp, .@"resume" => {
            if (cmd == .@"resume" and args.len != 0) {
                if (s.connection != .connected) return s.notice("Connect to pylond first.");
                const selector = try fileArgument(s, args);
                if (@import("../../shared/session_row.zig").isPath(selector)) return s.request("session.import", .{ .path = selector, .@"resume" = true });
                return s.request("session.attach", .{ .session_id = selector });
            }
            if (cmd == .sessions and args.len > 0 and !eq(args, "archived")) return s.notice("Usage: /sessions [archived]");
            const archived = cmd == .sessions and eq(args, "archived");
            if (s.panel == .sessions and s.show_archived != archived) s.panel = .none;
            s.show_archived = archived;
            const panel: @TypeOf(s.panel) = switch (cmd) {
                .tasks => .tasks,
                .skills => .skills,
                .mcp => .mcp,
                else => .sessions,
            };
            s.panel = if (s.panel == panel) .none else panel;
            if (s.connection != .connected) return;
            switch (panel) {
                .sessions => try s.refreshSessions(),
                .tasks => try s.request("bg.list", .{}),
                .skills => try s.request("skills.list", .{}),
                .mcp => try s.request("mcp.list", .{}),
                else => unreachable,
            }
            return;
        },
        .rewind => {
            s.panel = .rewind;
            if (s.connection == .connected) try s.request("turn.list", .{});
            return;
        },
        else => {},
    }
    if (s.connection != .connected) return s.notice(switch (cmd) {
        .fork, .clone, .tree, .rename, .@"export", .import, .copy, .session => "Session commands require a daemon connection.",
        else => "Connect to pylond first.",
    });
    switch (cmd) {
        .new, .clear, .reset => try s.request("session.create", .{ .title = "New PTC Session" }),
        .shells => try @import("state_panels.zig").openShells(s),
        .heartbeats => {
            s.panel = .heartbeats;
            try s.request("heartbeat.list", .{});
        },
        .factory => try @import("factory.zig").command(s, args),
        .archive, .unarchive => {
            if (cmd == .unarchive and args.len == 0) return s.notice("Usage: /unarchive ID");
            const target = .{ .session_id = if (args.len > 0) args else s.session_id };
            if (cmd == .archive) try s.request("session.archive", target) else try s.request("session.unarchive", target);
        },
        .undo => try s.request("session.undo", .{ .restore_files = true }),
        .redo => try s.request("session.redo", .{}),
        .refine => {
            if (args.len == 0 or eq(args, "run")) return s.request("refine.run", .{});
            if (eq(args, "global") or eq(args, "--global")) return s.request("refine.run", .{ .global = true });
            if (eq(args, "history")) return s.request("refine.history", .{});
            const op = words(args);
            if (eq(op.first, "auto")) {
                if (op.rest.len == 0 or eq(op.rest, "status")) return s.request("refine.auto", .{});
                if (eq(op.rest, "on") or eq(op.rest, "off")) return s.request("refine.auto", .{ .enabled = eq(op.rest, "on") });
                return s.notice("Usage: /refine auto [on|off|status]");
            }
            const global = eq(op.first, "--global") or eq(op.first, "global");
            const focus = if (global or eq(op.first, "run")) op.rest else args;
            const action = words(focus);
            if (eq(action.first, "rollback")) {
                const revision = words(action.rest);
                if (revision.first.len == 0 or eq(revision.first, "--global") or (revision.rest.len != 0 and !eq(revision.rest, "--global")))
                    return s.notice("Usage: /refine rollback ID");
                return s.request("refine.rollback", .{ .id = revision.first, .preview = std.mem.startsWith(u8, revision.first, "refine_") });
            }
            return s.request("refine.run", .{ .global = global, .instructions = focus });
        },
        .compact => if (args.len > 0) try s.request("compact.run", .{ .focus = args }) else try s.request("compact.run", .{}),
        .context => {
            try s.request("session.inspect", .{});
            s.show_context = true;
        },
        .@"system-prompt" => try s.request("prompt.inspect", .{}),
        .logs => {
            if (args.len != 0) return s.notice("Usage: /logs");
            try s.request("session.paths", .{});
        },
        .traces => try @import("traces.zig").open(s, args),
        .telemetry => try @import("traces.zig").control(s, .telemetry, args),
        .board => if (args.len > 0) try s.request("rlm.board", .{ .topic = args }) else try s.request("rlm.board", .{}),
        .hooks => try s.request("hooks.list", .{}),
        .plugins => {
            if (eq(args, "list")) return s.request("plugins.list", .{});
            const op = words(args);
            const is_enable = eq(op.first, "enable");
            const is_disable = eq(op.first, "disable");
            if (!is_enable and !is_disable) return @import("resources.zig").plugins(s, args);
            const rest = words(op.rest);
            if (rest.first.len == 0) return s.notice("Usage: /plugins [enable|disable <name> [user|project]]");
            if (rest.rest.len > 0 and !eq(rest.rest, "user") and !eq(rest.rest, "project")) {
                return s.notice("Usage: /plugins [enable|disable <name> [user|project]]");
            }
            if (rest.rest.len > 0) {
                try s.request("plugins.set_enabled", .{ .name = rest.first, .scope = rest.rest, .enabled = is_enable });
            } else {
                try s.request("plugins.set_enabled", .{ .name = rest.first, .enabled = is_enable });
            }
        },
        .reload => {
            try s.request("workspace.reload", .{});
            try s.request("skills.list", .{});
            try s.request("mcp.list", .{});
            try s.request("config.get", .{});
        },
        .verify => {
            if (!s.supports_gate) return s.notice("Restart pylond to use /verify.");
            if (eq(s.mode, "plan")) return s.notice("Leave plan mode before using /verify.");
            var task = args;
            const gate = splitGate(&task) orelse return s.notice("Usage: /verify TASK --gate COMMAND");
            if (task.len == 0) return s.notice("Provide a task before --gate.");
            try start(s, "prompt.submit", .{ .text = task, .literal = true, .web_search = s.web_search, .gate = gate }, try s.str(task));
        },
        .search => {
            if (args.len == 0) return s.notice("Usage: /search <question>");
            try start(s, "prompt.submit", .{ .text = args, .literal = true, .web_search = true }, try s.str(args));
        },
        .plan => {
            if (s.busy or s.pending_turn) return s.notice("Wait for the current turn to finish.");
            if (eq(args, "implement")) {
                if (!eq(s.mode, "plan") or s.prepared_plan == null) return s.notice("Complete a planning turn first.");
                return s.request("plan.implement", .{ .plan = s.prepared_plan.? });
            }
            if (!eq(s.mode, "plan")) try s.request("mode.set", .{ .mode = @import("../../../core/protocol/frames.zig").PermissionMode.plan });
            if (args.len > 0) try start(s, "prompt.submit", .{ .text = args, .literal = true }, try s.str(args));
        },
        .@"rlm-max-depth" => {
            if (args.len == 0) return s.request("rlm.depth", .{});
            const option = words(args);
            const usage = "Usage: /rlm-max-depth [0–4294967295 [--global]]";
            const depth = parseRlmDepth(option.first) orelse return s.notice(usage);
            if (option.rest.len != 0 and !eq(option.rest, "--global")) return s.notice(usage);
            if (option.rest.len > 0) return s.request("rlm.depth", .{ .depth = depth, .global = true });
            try s.request("rlm.depth", .{ .depth = depth });
        },
        .steer, .queue => {
            if (cmd == .queue and args.len == 0) {
                s.queued.listing = true;
                return s.request("prompt.queue_list", .{});
            }
            if (cmd == .queue and eq(args, "--resume")) return s.request("prompt.queue_resume", .{});
            if (cmd == .queue and (eq(args, "--clear") or eq(args, "--abort"))) return s.request("prompt.queue_clear", .{ .interrupt = eq(args, "--abort") });
            if (args.len == 0) return noticeFmt(s, "Usage: /{s} <message>", .{@tagName(cmd)});
            if (cmd == .steer) try s.request("prompt.steer", .{ .text = args }) else try s.request("prompt.queue", .{ .text = args });
        },
        .goal, .autonomous, .loop, .schedule, .heartbeat, .cron => try taskCommand(s, cmd, args),
        .fork, .clone, .tree, .rename, .@"export", .import, .copy, .session => try sessionCommand(s, cmd, args),
        else => unreachable, // Handled locally above.
    }
}

fn configCommand(s: anytype, cmd: Command, args: []const u8) !void {
    const provider = setting(s, "provider", "responses");
    switch (cmd) {
        .logout => return @import("provider_login.zig").command(s, "logout", args),
        .provider => {
            if (args.len == 0) {
                var arena = std.heap.ArenaAllocator.init(s.allocator);
                defer arena.deinit();
                const active = try @import("provider_login.zig").selected(s, arena.allocator());
                return noticeFmt(s, "Provider: {s}", .{setting(s, "provider_id", active orelse provider)});
            }
            return @import("provider_login.zig").command(s, "provider", args);
        },
        .effort => return @import("../effort_picker.zig").command(s, args),
        .@"subagent-model" => {
            const current = setting(s, "subagent_model", "");
            if (args.len == 0) {
                if (current.len > 0) return noticeFmt(s, "Subagent model: {s}", .{current});
                const main_model = setting(s, "model", "");
                return noticeFmt(s, "Subagent model: inherit ({s})", .{if (main_model.len > 0) main_model else s.model});
            }
            if (eq(args, "inherit") or eq(args, "default") or eq(args, "off") or eq(args, "clear")) {
                return s.saveConfig(.{ .subagent_model = "" });
            }
            return s.saveConfig(.{ .subagent_model = args });
        },
        .tier, .fast => {
            const current = setting(s, "service_tier", "auto");
            const tiers = model_info.activeTarget(s).tiers();
            const available = try std.mem.join(s.a(), ", ", tiers);
            if (cmd == .fast and !caps.contains(tiers, "priority")) return noticeFmt(s, "Fast mode unavailable for this model. Available: {s}", .{available});
            const tier: []const u8 = if (cmd == .fast) (if (eq(current, "priority")) "default" else "priority") else try std.ascii.allocLowerString(s.a(), args);
            if (tier.len == 0) return noticeFmt(s, "Service tier: {s} (available: {s}){s}", .{ current, available, if (caps.contains(tiers, "priority")) "" else " · priority unavailable" });
            if (!caps.contains(tiers, tier)) return noticeFmt(s, "Service tier '{s}' is not available for the current model. Available: {s}", .{ tier, available });
            if (s.panels.setting_pending != null) return s.notice("Waiting for the previous model setting to be confirmed.");
            try s.saveModel(.{ .service_tier = tier });
            if (s.connection == .connected) s.panels.setting_pending = if (cmd == .fast) .fast else .tier;
        },
        else => unreachable,
    }
}

fn fileArgument(s: anytype, args: []const u8) ![]const u8 {
    const path = if (args.len >= 2 and (args[0] == '\'' or args[0] == '"') and args[args.len - 1] == args[0]) args[1 .. args.len - 1] else args;
    if (std.mem.startsWith(u8, path, "~/")) {
        const env = if (s.paths) |paths| paths.environ_map else null;
        if (env) |map| if (map.get("HOME")) |home| return std.fs.path.resolve(s.a(), &.{ home, path[2..] });
    }
    return path;
}

fn optional(text: []const u8) ?[]const u8 {
    return if (text.len > 0) text else null;
}
const max_safe_integer: i64 = (1 << 53) - 1;
fn digits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}
fn positive(text: []const u8) ?i64 {
    if (!digits(text)) return null;
    const value = std.fmt.parseInt(i64, text, 10) catch return null;
    return if (value > 0 and value <= max_safe_integer) value else null;
}
fn turnId(text: []const u8) ?i64 {
    return if (text.len > 0 and text[0] != '0') positive(text) else null;
}

fn summarizeBranch(s: anytype, comptime name: []const u8, action: ?@import("../../../core/protocol/commands.zig").TreeAction, id: i64, args: []const u8) !void {
    const first = words(args);
    const replace = eq(first.first, "--replace");
    if (replace and first.rest.len == 0) return s.notice("Supply instructions after --replace.");
    const focus = optional(if (replace) first.rest else args);
    if (comptime std.mem.eql(u8, name, "session.fork")) {
        if (replace) return s.request("session.fork", .{ .turn_id = id, .summarize = true, .custom_instructions = focus, .replace_instructions = true });
        return s.request("session.fork", .{ .turn_id = id, .summarize = true, .custom_instructions = focus });
    }
    if (replace) return s.request("session.tree", .{ .action = action, .turn_id = id, .summarize = true, .custom_instructions = focus, .replace_instructions = true });
    try s.request("session.tree", .{ .action = action, .turn_id = id, .summarize = true, .custom_instructions = focus });
}

fn sessionCommand(s: anytype, cmd: Command, args: []const u8) !void {
    switch (cmd) {
        .fork, .clone => {
            const arg = words(args);
            if (eq(arg.first, "--summarize")) return s.notice("Use /fork --turn ID --summarize [focus].");
            if (!eq(arg.first, "--turn")) return s.request("session.fork", .{ .title = optional(args) });
            const turn = words(arg.rest);
            const id = turnId(turn.first) orelse return noticeFmt(s, "Usage: /{s} --turn <id> [title]", .{@tagName(cmd)});
            const tail = words(turn.rest);
            if (eq(tail.first, "--summarize")) return summarizeBranch(s, "session.fork", null, id, tail.rest);
            try s.request("session.fork", .{ .turn_id = id, .title = optional(turn.rest) });
        },
        .tree => {
            if (args.len == 0) return s.request("session.tree", .{});
            if (eq(args, "--abort")) return s.request("session.branch_summary.abort", .{});
            const usage = "Usage: /tree [--switch|--edit] ID [--summarize [focus]] or /tree --abort.";
            const arg = words(args);
            const action: ?@import("../../../core/protocol/commands.zig").TreeAction = if (eq(arg.first, "--edit")) .edit else if (eq(arg.first, "--switch")) .@"switch" else null;
            const turn = if (action != null) words(arg.rest) else arg;
            const id = turnId(turn.first) orelse return s.notice(usage);
            if (turn.rest.len != 0) {
                const tail = words(turn.rest);
                if (!eq(tail.first, "--summarize")) return s.notice(usage);
                return summarizeBranch(s, "session.tree", action, id, tail.rest);
            }
            try s.request("session.tree", .{ .action = action, .turn_id = id });
        },
        .rename => {
            if (args.len == 0) return s.notice("Usage: /rename <title>");
            try s.request("session.rename", .{ .title = args });
        },
        .import, .@"export" => {
            if (cmd == .@"export") return s.request("session.export", .{ .path = optional(try fileArgument(s, args)) });
            const usage = "Usage: /import [--list-branches | --branch ID | --all-branches] <path.md|path.jsonl>";
            const flag = words(args);
            const list = eq(flag.first, "--list-branches");
            const all = eq(flag.first, "--all-branches");
            const select = eq(flag.first, "--branch");
            const id = words(flag.rest);
            const path = try fileArgument(s, if (list or all) flag.rest else if (select) id.rest else args);
            if (path.len == 0 or (select and id.first.len == 0)) return s.notice(usage);
            if (list) return s.request("session.import", .{ .path = path, .list_branches = true });
            if (all) return s.request("session.import", .{ .path = path, .all_branches = true });
            if (select) return s.request("session.import", .{ .path = path, .branch_id = id.first });
            try s.request("session.import", .{ .path = path });
        },
        .copy => {
            if (args.len != 0 and !eq(args, "all") and !eq(args, "last")) return s.notice("Usage: /copy [last|all]");
            try s.request("session.copy", .{ .scope = if (eq(args, "all")) "all" else "last" });
        },
        .session => try s.request("session.info", .{}),
        else => unreachable,
    }
}

fn taskRequest(s: anytype, comptime event: []const u8, payload: anytype) !void {
    try s.request(event, payload);
    s.requested_tasks = true;
    s.requested_heartbeat = false;
}
const Goal = struct {
    objective: ?[]const u8 = null,
    max_turns: ?i64 = null,
    max_tokens: ?i64 = null,
    max_seconds: ?i64 = null,
    max_gate: ?i64 = null,
    gate_timeout_seconds: ?i64 = null,
    gate: ?[]const u8 = null,
};
fn splitGate(task: *[]const u8) ?[]const u8 {
    // Split at the literal --gate token so shell quoting stays intact.
    var tail = task.*;
    while (tail.len > 0) {
        const token = words(tail);
        if (eq(token.first, "--gate") and token.rest.len != 0) {
            task.* = trim(task.*[0 .. task.len - tail.len]);
            return token.rest;
        }
        tail = token.rest;
    }
    return null;
}

fn goalCommand(s: anytype, cmd: Command, args: []const u8) !void {
    if (eq(args, "pause") or (cmd == .autonomous and eq(args, "off"))) return taskRequest(s, "goal.pause", .{});
    if (eq(args, "complete")) return taskRequest(s, "goal.complete", .{});
    if (eq(args, "clear")) return taskRequest(s, "goal.clear", .{});
    const first = words(args);
    const resuming = eq(first.first, "resume");
    var rest = if (resuming) first.rest else args;
    var goal: Goal = .{};
    while (std.mem.startsWith(u8, rest, "--")) {
        const flag = words(rest);
        if (eq(flag.first, "--gate") and flag.rest.len != 0) break;
        const flags = .{ .turns = "max_turns", .tokens = "max_tokens", .seconds = "max_seconds", .@"max-gate" = "max_gate", .@"gate-timeout" = "gate_timeout_seconds" };
        const arg = words(flag.rest);
        const usage = "Expected --turns N, --tokens N or --seconds N before the objective.";
        inline for (comptime std.meta.fieldNames(@TypeOf(flags))) |name| {
            if (eq(flag.first, "--" ++ name)) {
                if (!digits(arg.first)) return s.notice(usage);
                @field(goal, @field(flags, name)) = positive(arg.first) orelse return s.notice("Budget must be a positive integer.");
                break;
            }
        } else return s.notice(usage);
        rest = arg.rest;
    }
    goal.gate = splitGate(&rest);
    if (resuming) {
        if (rest.len != 0) return s.notice("Use /goal resume [--turns N --tokens N --seconds N].");
        return taskRequest(s, "goal.resume", goal);
    }
    if (rest.len == 0) return s.notice("Provide a goal objective after the budget.");
    goal.objective = rest;
    return taskRequest(s, "goal.set", goal);
}

const DurationError = error{ InvalidDuration, NonpositiveDuration };
fn unitSeconds(unit: u8) i64 {
    return switch (unit) {
        's' => 1,
        'm' => 60,
        'h' => 3600,
        'd' => 86400,
        else => unreachable,
    };
}
fn scaledSeconds(number: []const u8, unit: u8) DurationError!i64 {
    if (!digits(number)) return error.InvalidDuration;
    const value = positive(number) orelse return error.NonpositiveDuration;
    const scale = unitSeconds(unit);
    if (value > @divTrunc(max_safe_integer, scale)) return error.NonpositiveDuration;
    return value * scale;
}
fn seconds(raw: []const u8) DurationError!i64 {
    if (raw.len == 0) return error.InvalidDuration;
    const last = raw[raw.len - 1];
    if (std.mem.findScalar(u8, "smhd", last) != null) return scaledSeconds(raw[0 .. raw.len - 1], last);
    return scaledSeconds(raw, 's');
}
fn durationNotice(s: anytype, err: DurationError) !void {
    return s.notice(switch (err) {
        error.InvalidDuration => "Expected a duration such as 30s, 10m, 2h or 1d.",
        error.NonpositiveDuration => "Duration must be positive.",
    });
}
fn spelledUnit(text: []const u8) ?u8 {
    const no_plural = if (text.len > 1 and std.ascii.toLower(text[text.len - 1]) == 's') text[0 .. text.len - 1] else text;
    for ([_][]const u8{ "sec", "min", "hr" }) |word| if (std.ascii.eqlIgnoreCase(no_plural, word)) return word[0];
    for ([_][]const u8{ "second", "minute", "hour", "day" }) |word| {
        if ((text.len == 1 and std.ascii.toLower(text[0]) == word[0]) or std.ascii.eqlIgnoreCase(no_plural, word)) return word[0];
    }
    return null;
}
fn loopCommand(s: anytype, args: []const u8) !void {
    const lead = words(args);
    if (std.ascii.eqlIgnoreCase(lead.first, "every") and lead.rest.len > 0) {
        const second = words(lead.rest);
        if (second.first.len >= 2) {
            const last = second.first.len - 1;
            if (digits(second.first[0..last]) and std.mem.findScalar(u8, "smhd", second.first[last]) != null) {
                const interval = seconds(second.first) catch |err| return durationNotice(s, err);
                return taskRequest(s, "loop.add", .{ .every_seconds = interval, .prompt = second.rest });
            }
        }
        if (digits(second.first) and second.rest.len > 0) {
            const third = words(second.rest);
            if (spelledUnit(third.first)) |unit| {
                const interval = scaledSeconds(second.first, unit) catch |err| return durationNotice(s, err);
                return taskRequest(s, "loop.add", .{ .every_seconds = interval, .prompt = third.rest });
            }
        }
    }
    if (lead.first.len >= 2) {
        const last = lead.first.len - 1;
        if (digits(lead.first[0..last]) and std.mem.findScalar(u8, "smhd", lead.first[last]) != null) {
            const interval = seconds(lead.first) catch |err| return durationNotice(s, err);
            return taskRequest(s, "loop.add", .{ .every_seconds = interval, .prompt = lead.rest });
        }
    }
    var tail = args;
    while (tail.len > 0) {
        const w = words(tail);
        if (std.ascii.eqlIgnoreCase(w.first, "every")) {
            var n: usize = 0;
            while (n < w.rest.len and std.ascii.isDigit(w.rest[n])) n += 1;
            if (n > 0) if (spelledUnit(trim(w.rest[n..]))) |unit| {
                const interval = scaledSeconds(w.rest[0..n], unit) catch |err| return durationNotice(s, err);
                const prompt = trim(args[0 .. args.len - tail.len]);
                return taskRequest(s, "loop.add", .{ .every_seconds = interval, .prompt = prompt });
            };
        }
        tail = w.rest;
    }
    return taskRequest(s, "loop.add", .{ .prompt = args });
}

fn isTimeToken(tok: []const u8) bool {
    if (tok.len < 5) return false;
    return digits(tok[0..2]) and tok[2] == ':' and digits(tok[3..5]);
}

fn cronCommand(s: anytype, args: []const u8) !void {
    const cron = @import("../heartbeat_commands.zig");
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const parts = cron.parseCron(arena.allocator(), args) catch |err| switch (err) {
        error.IntervalTooShort => return s.notice("Recurring interval must be at least 10 seconds."),
        error.TaskUsage => return s.notice(cron.usage),
        else => return err,
    };
    const op = words(parts.expression);
    if (eq(op.first, "cron")) return taskRequest(s, "schedule.add", .{ .cron = op.rest, .prompt = parts.prompt, .prime_cron = true });
    if (eq(op.first, "every")) return taskRequest(s, "schedule.add", .{ .every_seconds = try seconds(op.rest), .prompt = parts.prompt });
    const io = s.io orelse return s.notice("Scheduling requires the host clock.");
    const now = std.Io.Clock.real.now(io).toMilliseconds();
    const at = if (eq(op.first, "at")) isoMillis(op.rest) orelse return s.notice(cron.usage) else now +| (try seconds(op.rest)) *| 1000;
    if (at <= now or at > max_safe_integer) return s.notice("Scheduled time must be in the future and within range.");
    return taskRequest(s, "schedule.add", .{ .at_ms = at, .prompt = parts.prompt });
}

fn taskCommand(s: anytype, cmd: Command, args: []const u8) !void {
    if (cmd == .autonomous and try s.autonomous.control(s, args)) return;
    if (cmd == .loop) return loopCommand(s, args);
    if (args.len == 0 or eq(args, "status") or eq(args, "list")) {
        try taskRequest(s, "long_tasks.get", .{});
        s.requested_heartbeat = cmd == .heartbeat and !eq(args, "list");
        return;
    }
    if (cmd == .goal or cmd == .autonomous) return goalCommand(s, cmd, args);
    if (cmd == .heartbeat) if (heartbeat.action(args)) |change| return taskRequest(s, "schedule.heartbeat", .{ .action = change });
    const op = words(args);
    if (op.rest.len != 0 and words(op.rest).rest.len == 0) {
        if (cmd == .heartbeat) {
            const name = if (eq(op.first, "cancel") or eq(op.first, "remove")) "stop" else op.first;
            if (heartbeat.action(name)) |action| return taskRequest(s, "heartbeat.manage", .{ .session_id = s.session_id, .id = op.rest, .action = action });
        }
        if (eq(op.first, "pause")) return taskRequest(s, "schedule.pause", .{ .id = op.rest });
        if (eq(op.first, "resume")) return taskRequest(s, "schedule.resume", .{ .id = op.rest });
        if (eq(op.first, "remove") or eq(op.first, "cancel") or eq(op.first, "stop") or (cmd == .heartbeat and eq(op.first, "clear"))) return taskRequest(s, "schedule.remove", .{ .id = op.rest });
    }
    if (cmd == .cron) return cronCommand(s, args);
    if (cmd == .schedule and eq(op.first, "cron")) {
        var fields = op.rest;
        var end: usize = 0;
        for (0..5) |_| {
            const field = words(fields);
            end = op.rest.len - fields.len + field.first.len;
            fields = field.rest;
        }
        if (fields.len == 0) return s.notice("Use /schedule cron MIN HOUR DAY MONTH WEEKDAY <prompt> (UTC).");
        return taskRequest(s, "schedule.add", .{ .cron = op.rest[0..end], .prompt = fields });
    }
    if (cmd == .heartbeat) {
        const spec = heartbeat.parse(args, words, spelledUnit) orelse return s.notice(heartbeat.usage);
        if (spec.cron) |expr| return taskRequest(s, "schedule.add", .{ .cron = expr, .prompt = spec.prompt, .delivery_mode = spec.delivery_mode, .current_heartbeat = true });
        const interval = (if (spec.unit) |unit| scaledSeconds(spec.interval, unit) else seconds(spec.interval)) catch |err| return durationNotice(s, err);
        if (interval < 10) return s.notice("Recurring interval must be at least 10 seconds.");
        return taskRequest(s, "schedule.add", .{ .every_seconds = interval, .prompt = spec.prompt, .delivery_mode = spec.delivery_mode, .current_heartbeat = true });
    }
    const arg = words(op.rest);
    const every = eq(op.first, "every");
    if (arg.rest.len == 0 or (!every and !eq(op.first, "in") and !eq(op.first, "at")))
        return s.notice("Use /schedule in 5m <prompt>, every 1h <prompt>, at <ISO time> <prompt>, or remove <id>.");
    if (every) {
        const interval = seconds(arg.first) catch |err| return durationNotice(s, err);
        return taskRequest(s, "schedule.add", .{ .every_seconds = interval, .prompt = arg.rest });
    }
    const io = s.io orelse return s.notice("Scheduling requires the host clock.");
    const now = std.Io.Clock.real.now(io).toMilliseconds();
    const future = "Scheduled time must be in the future.";
    var prompt_text = arg.rest;
    const at = if (eq(op.first, "at")) blk: {
        var time_str = arg.first;
        var combined_buf: [64]u8 = undefined;
        if (arg.first.len == 10 and std.mem.indexOfAny(u8, arg.first, "TtZz+") == null and std.mem.indexOfScalar(u8, arg.first, ':') == null) {
            const next_tok = words(arg.rest);
            if (isTimeToken(next_tok.first)) {
                if (next_tok.rest.len == 0) {
                    return s.notice("Use /schedule in 5m <prompt>, every 1h <prompt>, at <ISO time> <prompt>, or remove <id>.");
                }
                time_str = std.fmt.bufPrint(&combined_buf, "{s}T{s}", .{ arg.first, next_tok.first }) catch "";
                prompt_text = next_tok.rest;
            }
        }
        break :blk isoMillis(time_str) orelse return s.notice("Invalid scheduled time. Use an ISO timestamp such as 2099-01-01T09:00:00.");
    } else at: {
        const interval = seconds(arg.first) catch |err| return durationNotice(s, err);
        if (interval > @divTrunc(max_safe_integer - now, 1000)) return s.notice(future);
        break :at now + interval * 1000;
    };
    if (at <= now) return s.notice(future);
    return taskRequest(s, "schedule.add", .{ .at_ms = at, .prompt = prompt_text });
}

// libc resolves local wall-clock times using the host's timezone and DST rules.
// The native terminal client targets macOS and Linux, which share these tm fields.
const Calendar = extern struct {
    sec: c_int = 0,
    min: c_int = 0,
    hour: c_int = 0,
    mday: c_int = 1,
    mon: c_int = 0,
    year: c_int = 0,
    wday: c_int = 0,
    yday: c_int = 0,
    isdst: c_int = -1,
    gmtoff: c_long = 0,
    zone: ?[*:0]const u8 = null,
};
extern "c" fn mktime(*Calendar) std.c.time_t;
extern "c" fn timegm(*Calendar) std.c.time_t;
extern "c" fn localtime_r(*const std.c.time_t, *Calendar) ?*Calendar;
extern "c" fn strftime([*]u8, usize, [*:0]const u8, *const Calendar) usize;

pub fn localScheduleTime(buffer: []u8, millis: i64) []const u8 {
    if (millis == 0) return "—";
    const sec = std.math.cast(std.c.time_t, @divFloor(millis, 1000)) orelse return "—";
    var date: Calendar = undefined;
    _ = localtime_r(&sec, &date) orelse return "—";
    const n = strftime(buffer.ptr, buffer.len, "%Y-%m-%d %H:%M:%S %Z", &date);
    return if (n > 0) buffer[0..n] else "—";
}
fn fixedInt(text: *[]const u8, count: usize) ?i32 {
    if (text.*.len < count or !digits(text.*[0..count])) return null;
    const n = std.fmt.parseInt(i32, text.*[0..count], 10) catch return null;
    text.* = text.*[count..];
    return n;
}
fn consume(text: *[]const u8, byte: u8) bool {
    if (text.*.len == 0 or text.*[0] != byte) return false;
    text.* = text.*[1..];
    return true;
}
fn isoMillis(input: []const u8) ?i64 {
    var text = input;
    const year = fixedInt(&text, 4) orelse return null;
    const month = if (consume(&text, '-')) fixedInt(&text, 2) orelse return null else 1;
    const day = if (consume(&text, '-')) fixedInt(&text, 2) orelse return null else 1;
    if (month < 1 or month > 12 or day < 1) return null;
    const epoch = std.time.epoch;
    if (day > epoch.getDaysInMonth(@intCast(year), @fromBackingInt(@intCast(month)))) return null;
    var date: Calendar = .{ .year = year - 1900, .mon = month - 1, .mday = day };
    var fraction: i64 = 0;
    const has_time = consume(&text, 'T') or consume(&text, 't');
    if (has_time) {
        date.hour = fixedInt(&text, 2) orelse return null;
        if (!consume(&text, ':')) return null;
        date.min = fixedInt(&text, 2) orelse return null;
        if (consume(&text, ':')) {
            date.sec = fixedInt(&text, 2) orelse return null;
            if (consume(&text, '.')) {
                var len: usize = 0;
                while (len < text.len and std.ascii.isDigit(text[len])) : (len += 1) {
                    if (len < 3) fraction = fraction * 10 + text[len] - '0';
                }
                if (len == 0) return null;
                if (len == 1) fraction *= 100 else if (len == 2) fraction *= 10;
                text = text[len..];
            }
        }
        if (date.hour > 24 or date.min >= 60 or date.sec >= 60 or (date.hour == 24 and (date.min != 0 or date.sec != 0 or fraction != 0))) return null;
    }
    if (text.len == 0) return mktime(&date) * 1000 + fraction;
    var offset: i64 = 0;
    if (!consume(&text, 'Z') and !consume(&text, 'z') and text.len > 0) {
        const minus = consume(&text, '-');
        if (!minus and !consume(&text, '+')) return null;
        const hours = fixedInt(&text, 2) orelse return null;
        _ = consume(&text, ':');
        const minutes = fixedInt(&text, 2) orelse return null;
        if (hours >= 24 or minutes >= 60) return null;
        offset = (hours * 60 + minutes) * 60;
        if (minus) offset = -offset;
    }
    if (text.len != 0) return null;
    return (timegm(&date) - offset) * 1000 + fraction;
}

test "schedule times display the same local date and clock used by /schedule at" {
    const local = isoMillis("2032-09-17T12:34:56") orelse return error.InvalidDate;
    var buf: [96]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, localScheduleTime(&buf, local), "2032-09-17 12:34:56"));
    try std.testing.expectEqualStrings("—", localScheduleTime(&buf, 0));
}

test "command submission preserves task and session arguments in daemon frames" {
    const State = @import("state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    s.io = std.testing.io;
    s.supports_gate = true;
    s.session_id = "root";
    const Case = struct { []const u8, []const u8, []const u8 };
    for ([_]Case{
        .{ "/verify 修复 --gate printf '%s' pass", "prompt.submit", "{\"text\":\"修复\",\"literal\":true,\"web_search\":false,\"gate\":\"printf '%s' pass\"}" },
        .{ "/goal --turns 3 --seconds 120 写一个例子 --gate printf '%s' pass", "goal.set", "{\"objective\":\"写一个例子\",\"max_turns\":3,\"max_seconds\":120,\"gate\":\"printf '%s' pass\"}" },
        .{ "/autonomous resume --tokens 750", "goal.resume", "{\"max_tokens\":750}" },
        .{ "/autonomous off", "goal.pause", "{}" },
        .{ "/loop 5m check every 2 hours", "loop.add", "{\"every_seconds\":300,\"prompt\":\"check every 2 hours\"}" },
        .{ "/loop check CI every 2 HOURS", "loop.add", "{\"every_seconds\":7200,\"prompt\":\"check CI\"}" },
        .{ "/loop status", "loop.add", "{\"prompt\":\"status\"}" },
        .{ "/heartbeat 30s check", "schedule.add", "{\"every_seconds\":30,\"prompt\":\"check\",\"delivery_mode\":\"steer\",\"current_heartbeat\":true}" },
        .{ "/heartbeat --every 2m --follow-up check", "schedule.add", "{\"every_seconds\":120,\"prompt\":\"check\",\"delivery_mode\":\"follow_up\",\"current_heartbeat\":true}" },
        .{ "/heartbeat --steer check", "schedule.add", "{\"every_seconds\":300,\"prompt\":\"check\",\"delivery_mode\":\"steer\",\"current_heartbeat\":true}" },
        .{ "/heartbeat pause", "schedule.heartbeat", "{\"action\":\"pause\"}" },
        .{ "/heartbeat clear", "schedule.heartbeat", "{\"action\":\"stop\"}" },
        .{ "/heartbeat pause job", "heartbeat.manage", "{\"session_id\":\"root\",\"id\":\"job\",\"action\":\"pause\"}" },
        .{ "/heartbeat --every=\"15 m\" check  CI --deliver=follow-up", "schedule.add", "{\"every_seconds\":900,\"prompt\":\"check  CI\",\"delivery_mode\":\"follow_up\",\"current_heartbeat\":true}" },
        .{ "/heartbeat --every @hourly check", "schedule.add", "{\"cron\":\"0 * * * *\",\"prompt\":\"check\",\"delivery_mode\":\"steer\",\"current_heartbeat\":true}" },
        .{ "/cron add '0 8 * * 1' -- check", "schedule.add", "{\"cron\":\"0 8 * * 1\",\"prompt\":\"check\",\"prime_cron\":true}" },
        .{ "/cron each 2 hrs -- watch", "schedule.add", "{\"every_seconds\":7200,\"prompt\":\"watch\"}" },
        .{ "/cron at 2099-01-01T00:00 wake", "schedule.add", "{\"at_ms\":4070908800000,\"prompt\":\"wake\"}" },
        .{ "/heartbeats cron 30 9 * * MON-FRI review changes", "schedule.add", "{\"cron\":\"30 9 * * MON-FRI\",\"prompt\":\"review changes\"}" },
        .{ "/schedule stop reminder", "schedule.remove", "{\"id\":\"reminder\"}" },
        .{ "/schedule at 2099-01-01T05:30:00.125+05:30 tea", "schedule.add", "{\"at_ms\":4070908800125,\"prompt\":\"tea\"}" },
        .{ "/schedule at 2099-01-01 09:30 tea", "schedule.add", try s.a().print("{{\"at_ms\":{d},\"prompt\":\"tea\"}}", .{isoMillis("2099-01-01T09:30").?}) },
        .{ "/loop every 30 minutes ping", "loop.add", "{\"every_seconds\":1800,\"prompt\":\"ping\"}" },
        .{ "/clone --turn 12 branch title", "session.fork", "{\"turn_id\":12,\"title\":\"branch title\"}" },
        .{ "/tree", "session.tree", "{}" },
        .{ "/tree 12", "session.tree", "{\"turn_id\":12}" },
        .{ "/tree --switch 12", "session.tree", "{\"action\":\"switch\",\"turn_id\":12}" },
        .{ "/tree --edit 12", "session.tree", "{\"action\":\"edit\",\"turn_id\":12}" },
        .{ "/tree --switch 12 --summarize tests", "session.tree", "{\"action\":\"switch\",\"turn_id\":12,\"summarize\":true,\"custom_instructions\":\"tests\"}" },
        .{ "/tree 12 --summarize", "session.tree", "{\"turn_id\":12,\"summarize\":true}" },
        .{ "/fork --turn 12 --summarize --replace errors only", "session.fork", "{\"turn_id\":12,\"summarize\":true,\"custom_instructions\":\"errors only\",\"replace_instructions\":true}" },
        .{ "/tree --abort", "session.branch_summary.abort", "{}" },
        .{ "/resume 'chat log.jsonl'", "session.import", "{\"path\":\"chat log.jsonl\",\"resume\":true}" },
        .{ "/import 'notes with spaces.md'", "session.import", "{\"path\":\"notes with spaces.md\"}" },
        .{ "/import --branch a 'old chat.jsonl'", "session.import", "{\"path\":\"old chat.jsonl\",\"branch_id\":\"a\"}" },
        .{ "/import --list-branches 'old chat.jsonl'", "session.import", "{\"path\":\"old chat.jsonl\",\"list_branches\":true}" },
        .{ "/import --all-branches 'old chat.jsonl'", "session.import", "{\"path\":\"old chat.jsonl\",\"all_branches\":true}" },
        .{ "/name", "session.info", "{}" },
        .{ "/rlm-max-depth", "rlm.depth", "{}" },
        .{ "/rlm-max-depth 001024 --global", "rlm.depth", "{\"depth\":1024,\"global\":true}" },
        .{ "/rlm-max-depth 4294967295", "rlm.depth", "{\"depth\":4294967295}" },
        .{ "/rlm-max-depth 0", "rlm.depth", "{\"depth\":0}" },
        .{ "/board", "rlm.board", "{}" },
        .{ "/board build progress", "rlm.board", "{\"topic\":\"build progress\"}" },
        .{ "/goal　--seconds　20　整合　--gate　echo 好", "goal.set", "{\"objective\":\"整合\",\"max_seconds\":20,\"gate\":\"echo 好\"}" },
        .{ "/name release prep", "session.rename", "{\"title\":\"release prep\"}" },
        .{ "/copy all", "session.copy", "{\"scope\":\"all\"}" },
        .{ "/undo", "session.undo", "{\"restore_files\":true}" },
    }) |case| {
        s.outbound.clearRetainingCapacity();
        try submit(&s, case[0]);
        const expected = try s.a().print("{{\"type\":\"{s}\",\"payload\":{s}}}\n", .{ case[1], case[2] });
        try std.testing.expectEqualStrings(expected, s.outbound.items);
    }
    s.outbound.clearRetainingCapacity();
    for ([_][]const u8{ "/goal --tokens 0 task", "/loop 0m", "/schedule at 1960-01-01 check", "/schedule at 2099-02-30 check", "/schedule at 2099-01-01 09:30", "/tree 01", "/clone --turn nope", "/new --name", "/rlm-max-depth 4294967296", "/rlm-max-depth -1", "/rlm-max-depth 1_2", "/rlm-max-depth --global", "/rlm-max-depth 3 --bogus" }) |input| {
        const before = s.entries.items.len;
        try submit(&s, input);
        try std.testing.expectEqual(before + 1, s.entries.items.len);
        try std.testing.expectEqual(@as(usize, 0), s.outbound.items.len);
    }
}

test "submitWithImages sends merged drafts verbatim even with a command prefix" {
    const State = @import("state.zig").State;
    const image = "data:image/png;base64,AQID";
    const cases = [_]struct { text: []const u8, images: []const []const u8 }{
        .{ .text = "/help", .images = &.{} },
        .{ .text = "!pwd", .images = &.{} },
        .{ .text = "/skill:review\n\n粘贴内容\n", .images = &.{image} },
        .{ .text = "!pwd\n\n粘贴内容\n", .images = &.{image} },
    };
    for (cases) |case| {
        var s = State.init(std.testing.allocator);
        defer s.deinit();
        s.connection = .connected;
        try s.submitWithImages(case.text, case.images);
        try std.testing.expect(s.pending_turn);
        const frame = try std.json.parseFromSlice(j.Value, s.allocator, s.outbound.items, .{});
        defer frame.deinit();
        try std.testing.expectEqualStrings("prompt.submit", j.text(frame.value, "type"));
        const payload = j.get(frame.value, "payload");
        try std.testing.expectEqualStrings(case.text, j.text(payload, "text"));
        if (case.images.len == 0) {
            try std.testing.expect(!payload.object.contains("images"));
        } else {
            const images = j.items(j.get(payload, "images"));
            try std.testing.expectEqual(1, images.len);
            try std.testing.expectEqualStrings(image, images[0].string);
        }
    }
}

test "prompt, shell and skill submissions wait for an acknowledgement but controls remain available" {
    const State = @import("state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    try submit(&s, " /not-a-command ask me ");
    try std.testing.expectEqualStrings("{\"type\":\"prompt.submit\",\"payload\":{\"text\":\"/not-a-command ask me\"}}\n", s.outbound.items);
    try std.testing.expect(s.pending_turn);
    s.outbound.clearRetainingCapacity();
    try submit(&s, "!pwd");
    try std.testing.expectEqual(@as(usize, 0), s.outbound.items.len);
    try submit(&s, "/queue follow up");
    try std.testing.expectEqualStrings("{\"type\":\"prompt.queue\",\"payload\":{\"text\":\"follow up\"}}\n", s.outbound.items);
    s.outbound.clearRetainingCapacity();
    s.pending_turn = false;
    try submit(&s, "! pwd ");
    try std.testing.expectEqualStrings("{\"type\":\"shell.exec\",\"payload\":{\"command\":\"pwd\"}}\n", s.outbound.items);
    s.outbound.clearRetainingCapacity();
    s.pending_turn = false;
    try submit(&s, "/skill:review test changes");
    try std.testing.expectEqualStrings("{\"type\":\"skill.invoke\",\"payload\":{\"name\":\"review\",\"args\":\"test changes\"}}\n", s.outbound.items);
}

test "Enter runs the exact model alias, while Tab and prefixes only complete" {
    const editing = @import("../prompt.zig");
    const a = std.testing.allocator;
    var s = @import("state.zig").State.init(a);
    defer s.deinit();
    const ctx = try @import("opentui").Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    var p = try editing.Prompt.init(a, ctx);
    defer p.deinit();
    for ([_]struct { []const u8, []const u8, editing.Action, []const u8 }{
        .{ "/model", "enter", .submit, "/model" },
        .{ "/models", "enter", .submit, "/models" },
        .{ "/model", "tab", .none, "/model " },
        .{ "/mo", "enter", .none, "/models " },
        .{ "/plugin", "enter", .submit, "/plugin" },
    }) |case| {
        try p.setText(case[0]);
        const action = try p.key(.{ .name = case[1] }, .{ .commands = try suggestions(s.a(), &s, p.text()) });
        try std.testing.expectEqual(case[2], action);
        try std.testing.expectEqualStrings(case[3], p.text());
    }
}

test "palette suggestions reflect provider configuration and manually invocable skills" {
    const State = @import("state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    try std.testing.expectEqual(builtin_commands.len - 1, (try suggestions(s.a(), &s, "/")).len);
    _ = try s.applyLine(
        \\{"type":"skills.state","payload":{"skills":[
        \\  {"name":"check","argument_hint":"[file]","source":"project","valid":true,"visibility":"auto"},
        \\  {"name":"review","description":"Review docs","valid":true,"visibility":"manual"},
        \\  {"name":"usage","source":"personal","valid":true,"visibility":"manual"},
        \\  {"name":"hidden","valid":true,"visibility":"model"},
        \\  {"name":"broken","valid":false,"visibility":"auto"},
        \\  {"name":"shadow","valid":true,"visibility":"auto","shadowed_by":"local"}
        \\]}}
    );
    _ = try s.applyLine("{\"type\":\"config.snapshot\",\"payload\":{\"provider\":\"anthropic\"}}");
    const opts = try suggestions(s.a(), &s, "/");
    try std.testing.expectEqual(builtin_commands.len - 1 + 3, opts.len);
    var has_tier = false;
    for (opts) |opt| {
        try std.testing.expect(!eq(opt.cmd, "/fast"));
        if (eq(opt.cmd, "/tier")) {
            try std.testing.expectEqualStrings("Show or set service tier: auto, default", opt.desc);
            has_tier = true;
        }
    }
    try std.testing.expect(has_tier);
    const added = opts[opts.len - 3 ..];
    try std.testing.expectEqualStrings("/check", added[0].cmd);
    try std.testing.expectEqualStrings("[file] · project", added[0].desc);
    try std.testing.expectEqualStrings("/skill:review", added[1].cmd);
    try std.testing.expectEqualStrings("/skill:usage", added[2].cmd);
    try std.testing.expect(classifySlash(&s, "/usage") == .command);
    try std.testing.expect(classifySlash(&s, "/check　docs") == .skill);
    try std.testing.expect(classifySlash(&s, "/hidden") == .other);
    try submit(&s, "/check　docs");
    try std.testing.expectEqualStrings("{\"type\":\"skill.invoke\",\"payload\":{\"name\":\"check\",\"args\":\"docs\"}}\n", s.outbound.items);
}

test "submitted commands track requested snapshots and start a fresh session" {
    const State = @import("state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    _ = try s.applyLine("{\"type\":\"session.attached\",\"session_id\":\"s\",\"payload\":{\"session_id\":\"s\"}}");
    try s.submit("/usage");
    try std.testing.expect(s.usage_visible);
    try std.testing.expect(!s.show_context);
    try s.submit("/vars");
    try std.testing.expect(s.vars_visible and !s.usage_visible);
    try s.submit("/vars");
    try s.submit("/context");
    try std.testing.expect(s.show_context);
    _ = try s.applyLine("{\"type\":\"session.snapshot\",\"session_id\":\"s\",\"payload\":{}}");
    try std.testing.expect(!s.show_context);
    try s.submit("/goal status");
    try std.testing.expect(s.requested_tasks);
    _ = try s.applyLine("{\"type\":\"long_tasks.state\",\"payload\":{}}");
    try std.testing.expect(!s.requested_tasks);
    s.outbound.clearRetainingCapacity();
    try s.submit("/clear");
    try std.testing.expectEqualStrings("{\"type\":\"session.create\",\"payload\":{\"title\":\"New PTC Session\"}}\n", s.outbound.items);
}

test "host commands use the workspace diff and request a transcript for explicit gist sharing" {
    const State = @import("state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    const io = std.testing.io;
    s.io = io;
    s.connection = .connected;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    s.workspace = try tmp.dir.realPathFileAlloc(io, ".", s.a());
    const git = try std.process.run(s.a(), io, .{ .cwd = .{ .path = s.workspace }, .argv = &.{ "git", "init", "--quiet" } });
    try std.testing.expect(git.term.success());
    try s.submit("/diff");
    try std.testing.expectEqualStrings("No workspace changes.", s.entries.items[0].text);
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "review this line\n" });
    try s.submit("/diff");
    const patch = s.entries.items[1].text;
    try std.testing.expect(std.mem.find(u8, patch, "+review this line") != null);
    try s.submit("/review clarity");
    try std.testing.expectEqualStrings(@import("../../../core/protocol/wire.zig").ReviewRequest.restart, s.entries.items[2].text);
    s.supports_review_target = true;
    try s.submit("/review clarity");
    const frame = try std.json.parseFromSlice(j.Value, s.a(), s.outbound.items, .{});
    defer frame.deinit();
    try std.testing.expectEqualStrings("review.run", j.text(frame.value, "type"));
    try std.testing.expectEqualStrings("clarity", j.text(j.get(frame.value, "payload"), "focus"));
    s.outbound.clearRetainingCapacity();
    try s.submit("/share");
    try std.testing.expect(!s.share_pending);
    try std.testing.expectEqual(@as(usize, 0), s.outbound.items.len);
    try s.submit("/share gist");
    try std.testing.expect(s.share_pending);
    try std.testing.expectEqualStrings("{\"type\":\"session.transcript\",\"payload\":{}}\n", s.outbound.items);
}

test "argSuggestions provides enum options, active highlights, aliases, and subcommands" {
    const State = @import("state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    s.theme = .light;
    _ = try s.applyLine("{\"type\":\"session.attached\",\"session_id\":\"s1\",\"payload\":{\"session_id\":\"s1\"}}");
    _ = try s.applyLine("{\"type\":\"session.snapshot\",\"session_id\":\"s1\",\"payload\":{\"model\":\"custom-m\",\"max_depth\":4}}");
    _ = try s.applyLine("{\"type\":\"config.snapshot\",\"payload\":{\"model\":\"custom-m\",\"provider\":\"responses\",\"service_tier\":\"flex\",\"reasoning_effort\":\"high\"}}");
    s.panel = .models;
    try @import("state_panels.zig").refreshModels(&s);
    _ = try s.applyLine("{\"type\":\"config.models.result\",\"payload\":{\"request_id\":\"1\",\"models\":[\"custom-m\"],\"reasoning_levels\":{\"custom-m\":[\"low\",\"high\"]}}}");
    s.panel = .none;

    const theme_opts = try argSuggestions(s.a(), &s, "/theme ");
    try std.testing.expectEqual(@as(usize, 2), theme_opts.len);
    try std.testing.expect(!theme_opts[0].active);
    try std.testing.expect(theme_opts[1].active);

    const provider_opts = try argSuggestions(s.a(), &s, "/provider ");
    try std.testing.expectEqual(@as(usize, 5), provider_opts.len);
    try std.testing.expectEqualStrings("bedrock", provider_opts[4].cmd);
    try std.testing.expectEqualStrings("chat_completions", provider_opts[2].cmd);
    try std.testing.expectEqualStrings("google", provider_opts[3].cmd);
    try std.testing.expect(provider_opts[0].active);

    const tier_opts = try argSuggestions(s.a(), &s, "/tier ");
    try std.testing.expectEqual(@as(usize, 2), tier_opts.len);
    try std.testing.expect(!tier_opts[0].active and !tier_opts[1].active);

    const effort_opts = try argSuggestions(s.a(), &s, "/thinking ");
    try std.testing.expectEqual(@as(usize, 3), effort_opts.len);
    try std.testing.expectEqualStrings("default", effort_opts[0].cmd);
    try std.testing.expectEqualStrings("low", effort_opts[1].cmd);
    try std.testing.expectEqualStrings("high", effort_opts[2].cmd);
    try std.testing.expect(effort_opts[2].active);

    const depth_opts = try argSuggestions(s.a(), &s, "/rlm-max-depth ");
    try std.testing.expectEqual(@as(usize, 9), depth_opts.len);
    try std.testing.expect(depth_opts[4].active);
    const global = try argSuggestions(s.a(), &s, "/rlm-max-depth 1024 ");
    try std.testing.expectEqualStrings("--global", global[0].cmd);
    _ = try s.applyLine("{\"type\":\"rlm.depth_result\",\"session_id\":\"s1\",\"payload\":{\"depth\":1024}}");
    const depth_opts2 = try argSuggestions(s.a(), &s, "/rlm-max-depth ");
    try std.testing.expectEqualStrings("1024", depth_opts2[9].cmd);
    try std.testing.expect(depth_opts2[9].active);
    for (try argSuggestions(s.a(), &s, "/rlm-max-depth 10")) |opt| {
        try std.testing.expect(!std.mem.startsWith(u8, opt.cmd, "10"));
    }
    _ = try s.applyLine("{\"type\":\"session.snapshot\",\"session_id\":\"s1\",\"payload\":{\"max_depth\":4294967295,\"busy\":true}}");
    try std.testing.expectEqual(4294967295, s.max_depth);
    s.outbound.clearRetainingCapacity();
    try submit(&s, "/rlm-max-depth 12");
    try std.testing.expectEqualStrings("{\"type\":\"rlm.depth\",\"payload\":{\"depth\":12}}\n", s.outbound.items);
    try std.testing.expect(s.busy);

    try std.testing.expectEqual(@as(usize, 2), (try argSuggestions(s.a(), &s, "/copy ")).len);
    try std.testing.expectEqual(@as(usize, 1), (try argSuggestions(s.a(), &s, "/share ")).len);
    try std.testing.expectEqual(@as(usize, 5), (try argSuggestions(s.a(), &s, "/refine ")).len);
    try std.testing.expectEqual(@as(usize, 3), (try argSuggestions(s.a(), &s, "/refine auto ")).len);
    try std.testing.expectEqual(@as(usize, 3), (try argSuggestions(s.a(), &s, "/plugin ")).len);
    try std.testing.expectEqual(@as(usize, 0), (try argSuggestions(s.a(), &s, "/plugins enable ")).len);
    try std.testing.expectEqual(@as(usize, 2), (try argSuggestions(s.a(), &s, "/plugins enable demo ")).len);
    try std.testing.expectEqual(@as(usize, 2), (try argSuggestions(s.a(), &s, "/side ")).len);
    try std.testing.expectEqual(@as(usize, 5), (try argSuggestions(s.a(), &s, "/goal ")).len);
    try std.testing.expectEqual(@as(usize, 6), (try argSuggestions(s.a(), &s, "/autonomous ")).len);
    try std.testing.expectEqual(@as(usize, 9), (try argSuggestions(s.a(), &s, "/heartbeats ")).len);
    try std.testing.expectEqual(@as(usize, 0), (try argSuggestions(s.a(), &s, "/rename ")).len);

    // Anthropic restricts /tier and falls back to Anthropic effort levels when model has no override.
    _ = try s.applyLine("{\"type\":\"config.snapshot\",\"payload\":{\"provider\":\"anthropic\",\"service_tier\":\"default\",\"reasoning_effort\":\"max\"}}");
    _ = try s.applyLine("{\"type\":\"session.snapshot\",\"session_id\":\"s1\",\"payload\":{\"model\":\"claude-opus-4-7\"}}");
    const ant_tier = try argSuggestions(s.a(), &s, "/tier ");
    try std.testing.expectEqual(@as(usize, 2), ant_tier.len);
    try std.testing.expect(ant_tier[1].active);
    const ant_effort = try argSuggestions(s.a(), &s, "/effort ");
    try std.testing.expectEqual(@as(usize, 7), ant_effort.len);
    try std.testing.expect(ant_effort[6].active);

    // Explicit default subcommands emit the same RPC frames as bare invocation.
    const SubCase = struct { []const u8, []const u8 };
    for ([_]SubCase{
        .{ "/copy last", "{\"type\":\"session.copy\",\"payload\":{\"scope\":\"last\"}}\n" },
        .{ "/refine run", "{\"type\":\"refine.run\",\"payload\":{}}\n" },
        .{ "/refine focus on tests", "{\"type\":\"refine.run\",\"payload\":{\"global\":false,\"instructions\":\"focus on tests\"}}\n" },
        .{ "/refine --global 关注测试", "{\"type\":\"refine.run\",\"payload\":{\"global\":true,\"instructions\":\"关注测试\"}}\n" },
        .{ "/refine auto", "{\"type\":\"refine.auto\",\"payload\":{}}\n" },
        .{ "/refine auto status", "{\"type\":\"refine.auto\",\"payload\":{}}\n" },
        .{ "/refine auto on", "{\"type\":\"refine.auto\",\"payload\":{\"enabled\":true}}\n" },
        .{ "/refine auto off", "{\"type\":\"refine.auto\",\"payload\":{\"enabled\":false}}\n" },
        .{ "/plugins list", "{\"type\":\"plugins.list\",\"payload\":{}}\n" },
    }) |case| {
        s.outbound.clearRetainingCapacity();
        try submit(&s, case[0]);
        try std.testing.expectEqualStrings(case[1], s.outbound.items);
    }

    // /subagent-model inspects, sets, or clears subagent_model in config.set.
    s.outbound.clearRetainingCapacity();
    try submit(&s, "/subagent-model");
    try std.testing.expectEqualStrings("", s.outbound.items);
    try std.testing.expect(std.mem.indexOf(u8, s.entries.getLast().text, "inherit (claude-opus-4-7)") != null);

    try submit(&s, "/subagent-model claude-haiku");
    try std.testing.expectEqualStrings(
        "{\"type\":\"rpc.flush\",\"payload\":{\"request_id\":\"config.save\"}}\n{\"type\":\"config.set\",\"payload\":{\"subagent_model\":\"claude-haiku\"}}\n",
        s.outbound.items,
    );

    s.outbound.clearRetainingCapacity();
    try submit(&s, "/subagent-model inherit");
    try std.testing.expectEqualStrings(
        "{\"type\":\"rpc.flush\",\"payload\":{\"request_id\":\"config.save\"}}\n{\"type\":\"config.set\",\"payload\":{\"subagent_model\":\"\"}}\n",
        s.outbound.items,
    );
}

test "planning task and completed plan handoff use the visible session and full answer" {
    const State = @import("state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    _ = try s.applyLine("{\"type\":\"session.attached\",\"payload\":{\"session_id\":\"test\"}}");
    try s.submit("/plan change filter");
    try std.testing.expect(std.mem.startsWith(u8, s.outbound.items, "{\"type\":\"mode.set\""));
    try std.testing.expect(std.mem.find(u8, s.outbound.items, "\"text\":\"change filter\"") != null);
    _ = try s.applyLine("{\"type\":\"session.attached\",\"payload\":{\"session_id\":\"test\"}}");
    _ = try s.applyLine("{\"type\":\"mode.changed\",\"session_id\":\"test\",\"payload\":{\"mode\":\"plan\"}}");
    _ = try s.applyLine("{\"type\":\"llm.text_done\",\"session_id\":\"test\",\"payload\":{\"text\":\"First step\\nSecond step\"}}");
    _ = try s.applyLine("{\"type\":\"plan.ready\",\"session_id\":\"test\",\"payload\":{}}");
    s.outbound.clearRetainingCapacity();
    try s.submit("/plan implement");
    try std.testing.expectEqualStrings("{\"type\":\"plan.implement\",\"payload\":{\"plan\":\"First step\\nSecond step\"}}\n", s.outbound.items);
}

test "heartbeat controls stay usable during an active turn" {
    const State = @import("state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    s.busy = true;
    s.session_id = "root";
    try submit(&s, "/heartbeat --steer 1m --follow-up check");
    try std.testing.expectEqual(0, s.outbound.items.len);
    try submit(&s, "/heartbeat 1m check --follow-up");
    try std.testing.expectEqualStrings("{\"type\":\"schedule.add\",\"payload\":{\"every_seconds\":60,\"prompt\":\"check\",\"delivery_mode\":\"follow_up\",\"current_heartbeat\":true}}\n", s.outbound.items);
    s.outbound.clearRetainingCapacity();
    try submit(&s, "/heartbeat pause x");
    try std.testing.expectEqualStrings("{\"type\":\"heartbeat.manage\",\"payload\":{\"session_id\":\"root\",\"id\":\"x\",\"action\":\"pause\"}}\n", s.outbound.items);
    try std.testing.expect(s.busy);
}
