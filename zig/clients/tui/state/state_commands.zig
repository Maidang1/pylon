//! Interpret user input and issue daemon requests. The state reducer consumes acknowledgements.
const std = @import("std");
const j = @import("state_json.zig");
const Option = @import("../prompt.zig").Option;
const Allocator = std.mem.Allocator;
const trim = @import("../../../core/text.zig").trim;

const Spec = struct { desc: []const u8, takes_args: bool = false };
const specs = .{
    .config = Spec{ .desc = "Configure provider, base URL and API key" },
    .models = Spec{ .desc = "Browse and select a model" },
    .@"subagent-model" = Spec{ .desc = "Show or set subagent/compaction model (or 'inherit')", .takes_args = true },
    .theme = Spec{ .desc = "Show or set the terminal theme (dark or light)", .takes_args = true },
    .vars = Spec{ .desc = "Toggle Python 3.12 persistent namespace inspector" },
    .tasks = Spec{ .desc = "Toggle Background Tasks & Subagents panel (Ctrl+B)" },
    .sessions = Spec{ .desc = "Manage workspace sessions [/sessions archived]", .takes_args = true },
    .archive = Spec{ .desc = "Hide a session from the active list [/archive ID]", .takes_args = true },
    .unarchive = Spec{ .desc = "Restore an archived session by ID", .takes_args = true },
    .skills = Spec{ .desc = "Inspect & toggle discovered Skills (auto/manual/model/off)" },
    .mcp = Spec{ .desc = "Inspect & manage MCP servers, tools, and trust" },
    .hooks = Spec{ .desc = "Inspect discovered lifecycle hooks" },
    .plugins = Spec{ .desc = "Inspect or toggle installed plugins: /plugins [enable|disable <name> [user|project]]", .takes_args = true },
    .refine = Spec{ .desc = "Propose Continual Harness Skills / Memory diffs", .takes_args = true },
    .compact = Spec{ .desc = "Compact earlier conversation (preserves Python vars)", .takes_args = true },
    .undo = Spec{ .desc = "Undo the last turn: conversation, Python vars and workspace files" },
    .redo = Spec{ .desc = "Redo what the last /undo took back" },
    .rewind = Spec{ .desc = "Pick a turn and go back to before it" },
    .clear = Spec{ .desc = "Start a fresh session (the current one is kept in /sessions)" },
    .rlm = Spec{ .desc = "Open RLM Subagent tree & drill-down view" },
    .reset = Spec{ .desc = "Alias of /clear" },
    .help = Spec{ .desc = "Show keyboard shortcuts" },
    .context = Spec{ .desc = "Inspect token usage and compaction threshold" },
    .@"system-prompt" = Spec{ .desc = "Inspect instructions assembled for this session" },
    .diff = Spec{ .desc = "Show staged, unstaged and untracked workspace changes" },
    .review = Spec{ .desc = "Review Git changes [--uncommitted | --base BRANCH | --commit REV] [focus]", .takes_args = true },
    .btw = Spec{ .desc = "Ask a private follow-up, clear its history, or cancel it", .takes_args = true },
    .tier = Spec{ .desc = "Show or set service tier: auto, default, flex, priority", .takes_args = true },
    .fast = Spec{ .desc = "Toggle priority service tier" },
    .speed = Spec{ .desc = "Inspect latest response throughput" },
    .effort = Spec{ .desc = "Inspect or set the provider reasoning level", .takes_args = true },
    .verify = Spec{ .desc = "Check a task before completion: /verify TASK --gate COMMAND", .takes_args = true },
    .search = Spec{ .desc = "Search the live web for a question", .takes_args = true },
    .plan = Spec{ .desc = "Plan [task] or implement the last approved plan: /plan implement", .takes_args = true },
    .@"resume" = Spec{ .desc = "Browse sessions or attach by ID", .takes_args = true },
    .new = Spec{ .desc = "Create a fresh session" },
    .reload = Spec{ .desc = "Refresh skills, MCP state and provider settings" },
    .attach = Spec{ .desc = "Add a local image to the draft", .takes_args = true },
    .@"attach-video" = Spec{ .desc = "Add sampled video frames to the draft", .takes_args = true },
    .steer = Spec{ .desc = "Deliver guidance at the next model step", .takes_args = true },
    .queue = Spec{ .desc = "Queue a follow-up after this turn", .takes_args = true },
    .provider = Spec{ .desc = "Inspect or select responses / anthropic", .takes_args = true },
    .@"rlm-max-depth" = Spec{ .desc = "Show or set this session’s subagent depth (0–8)", .takes_args = true },
    .share = Spec{ .desc = "Publish the Markdown transcript to a secret GitHub gist: /share gist", .takes_args = true },
    .logout = Spec{ .desc = "Clear the current provider API key" },
    .changelog = Spec{ .desc = "Show the recent Pylon commits included in this build" },
    .logs = Spec{ .desc = "Show journal and artifact paths" },
    .goal = Spec{ .desc = "Set an objective, inspect progress, pause, resume, complete or clear", .takes_args = true },
    .autonomous = Spec{ .desc = "Run a goal with --turns N, --tokens N or --seconds N", .takes_args = true },
    .loop = Spec{ .desc = "Repeat a prompt: /loop [5m] [prompt]. Omit the interval for model-paced checks", .takes_args = true },
    .schedule = Spec{ .desc = "Schedule in/every/at or five-field cron (UTC), pause/resume/remove ID", .takes_args = true },
    .heartbeat = Spec{ .desc = "Repeat a prompt: /heartbeat 10m check progress", .takes_args = true },
    .fork = Spec{ .desc = "Fork here or before a turn: /fork [--turn <id>] [title]", .takes_args = true },
    .clone = Spec{ .desc = "Alias for /fork [--turn <id>] [title]", .takes_args = true },
    .tree = Spec{ .desc = "List journal branches, or open a copy through a turn: /tree <id>", .takes_args = true },
    .rename = Spec{ .desc = "Rename this session: /rename <title>", .takes_args = true },
    .@"export" = Spec{ .desc = "Export a local .html (default), .jsonl or .md file", .takes_args = true },
    .import = Spec{ .desc = "Open a local .jsonl or .md file as a new session", .takes_args = true },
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
        options[i] = .{ .cmd = "/" ++ name, .desc = spec.desc, .takes_args = spec.takes_args };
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
    const aliases = .{ .settings = .config, .model = .models, .thinking = .effort, .usage = .context, .side = .btw, .hotkeys = .help, .heartbeats = .schedule, .quit = .detach, .plugin = .plugins };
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

/// Options use the caller's render arena and include manually invocable skills.
pub fn suggestions(arena: Allocator, s: anytype) ![]const Option {
    var options: std.ArrayList(Option) = .empty;
    const anthropic = eq(setting(s, "provider", "responses"), "anthropic");
    for (builtin_commands) |option| {
        if (anthropic and eq(option.cmd, "/fast")) continue;
        var opt = option;
        if (anthropic and eq(opt.cmd, "/tier")) opt.desc = "Show or set service tier: auto, default";
        try options.append(arena, opt);
    }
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

fn effortDesc(level: []const u8) []const u8 {
    if (eq(level, "default")) return "Provider or model default";
    if (eq(level, "none")) return "Disable reasoning";
    if (eq(level, "minimal")) return "Minimal reasoning";
    if (eq(level, "low")) return "Light reasoning";
    if (eq(level, "medium")) return "Balanced reasoning";
    if (eq(level, "high")) return "Deep reasoning";
    if (eq(level, "xhigh") or eq(level, "max")) return "Maximum reasoning depth";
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
        .theme => if (prev_args.len == 0) {
            try appendOption(&out, arena, .{ .cmd = "dark", .desc = "Dark terminal theme", .active = s.theme == .dark });
            try appendOption(&out, arena, .{ .cmd = "light", .desc = "Light terminal theme", .active = s.theme == .light });
        },
        .provider => if (prev_args.len == 0) {
            const current = setting(s, "provider", "responses");
            try appendOption(&out, arena, .{ .cmd = "responses", .desc = "OpenAI Responses API", .active = eq(current, "responses") });
            try appendOption(&out, arena, .{ .cmd = "anthropic", .desc = "Anthropic Messages API", .active = eq(current, "anthropic") });
        },
        .tier => if (prev_args.len == 0) {
            const current = setting(s, "service_tier", "auto");
            const anthropic = eq(setting(s, "provider", "responses"), "anthropic");
            try appendOption(&out, arena, .{ .cmd = "auto", .desc = "Provider default routing", .active = eq(current, "auto") });
            try appendOption(&out, arena, .{ .cmd = "default", .desc = "Standard service tier", .active = eq(current, "default") });
            if (!anthropic) {
                try appendOption(&out, arena, .{ .cmd = "flex", .desc = "Lower-cost flexible tier", .active = eq(current, "flex") });
                try appendOption(&out, arena, .{ .cmd = "priority", .desc = "Faster priority tier", .active = eq(current, "priority") });
            }
        },
        .effort => if (prev_args.len == 0) {
            const current = setting(s, "reasoning_effort", "default");
            const anthropic = eq(setting(s, "provider", "responses"), "anthropic");
            try appendOption(&out, arena, .{ .cmd = "default", .desc = effortDesc("default"), .active = eq(current, "default") });
            const reported = j.get(s.panels.reasoningLevels(), s.model);
            if (reported == .array and reported.array.items.len > 0) {
                for (reported.array.items) |item| {
                    if (item == .string and item.string.len != 0 and !eq(item.string, "default")) {
                        try appendOption(&out, arena, .{ .cmd = item.string, .desc = effortDesc(item.string), .active = eq(current, item.string) });
                    }
                }
            } else {
                const fallback: []const []const u8 = if (anthropic)
                    &.{ "none", "low", "medium", "high", "xhigh", "max" }
                else
                    &.{ "none", "minimal", "low", "medium", "high", "xhigh" };
                for (fallback) |level| {
                    try appendOption(&out, arena, .{ .cmd = level, .desc = effortDesc(level), .active = eq(current, level) });
                }
            }
        },
        .@"rlm-max-depth" => if (prev_args.len == 0) {
            const depths = [_]struct { cmd: []const u8, desc: []const u8 }{
                .{ .cmd = "0", .desc = "Disable subagents" },
                .{ .cmd = "1", .desc = "1 level of subagents" },
                .{ .cmd = "2", .desc = "2 levels of subagents (default)" },
                .{ .cmd = "3", .desc = "3 levels of subagents" },
                .{ .cmd = "4", .desc = "4 levels of subagents" },
                .{ .cmd = "5", .desc = "5 levels of subagents" },
                .{ .cmd = "6", .desc = "6 levels of subagents" },
                .{ .cmd = "7", .desc = "7 levels of subagents" },
                .{ .cmd = "8", .desc = "8 levels of subagents (max)" },
            };
            for (depths, 0..) |d, i| {
                try appendOption(&out, arena, .{ .cmd = d.cmd, .desc = d.desc, .active = i == s.max_depth });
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
            try appendOption(&out, arena, .{ .cmd = "run", .desc = "Propose Continual Harness Skills / Memory diffs" });
            try appendOption(&out, arena, .{ .cmd = "history", .desc = "Show applied refinements in this session" });
            try appendOption(&out, arena, .{ .cmd = "rollback", .desc = "Rollback a refinement by ID", .takes_args = true });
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
        .schedule => if (prev_args.len == 0) {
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
    const opt = builtin_commands[@backingInt(cmd)];
    if (args.len != 0 and !opt.takes_args) {
        try s.noticeFmt("{s} takes no arguments.", .{opt.cmd});
        return .keep;
    }
    if (cmd == .theme) {
        if (args.len != 0) {
            const theme = std.meta.stringToEnum(@TypeOf(s.theme), args) orelse {
                try s.notice("Usage: /theme [dark|light]");
                return .keep;
            };
            s.theme = theme;
        }
        try s.noticeFmt("Theme: {s}", .{@tagName(s.theme)});
        return .clear_text;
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
        .attach, .@"attach-video" => return s.notice("Open the prompt editor to attach a file."),
        .detach => {
            s.want_detach = true;
            return;
        },
        .help => {
            s.panel = .help;
            return;
        },
        .rlm => {
            s.panel = if (s.panel == .rlm) .none else .rlm;
            return;
        },
        .config, .models => {
            s.panel = if (cmd == .config) .config else .models;
            if (s.connection == .connected) try s.request("config.get", .{});
            if (cmd == .models) try @import("state_panels.zig").refreshModels(s);
            return;
        },
        .speed => {
            const speed = s.latest_speed orelse return s.notice("No response measured since attaching.");
            return noticeFmt(s, "Last response: {d:.1} output tokens/s (includes request latency).", .{speed});
        },
        .diff, .review, .changelog, .share => {
            _ = try @import("../client_host.zig").command(s, name, args);
            return;
        },
        .tier, .fast, .effort, .provider, .@"subagent-model", .logout => return configCommand(s, cmd, args),
        .vars => {
            s.vars_visible = !s.vars_visible;
            if (s.vars_visible and s.connection == .connected) try s.request("vars.request", .{});
            return;
        },
        .tasks, .sessions, .skills, .mcp, .@"resume" => {
            if (cmd == .@"resume" and args.len != 0) {
                if (s.connection != .connected) return s.notice("Connect to pylond first.");
                return s.request("session.attach", .{ .session_id = args });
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
        .btw => {
            if (args.len == 0) return s.notice("Usage: /btw <question> | clear | cancel");
            if (s.connection != .connected) return s.notice("Connect to pylond before asking a side question.");
            if (eq(args, "clear")) return s.request("consult.clear", .{});
            if (eq(args, "cancel")) return s.request("consult.cancel", .{});
            try s.request("consult.ask", .{ .text = args });
            try noticeFmt(s, "/btw · {s}", .{args});
            s.entries.items[s.entries.items.len - 1].private = true;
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
        .archive, .unarchive => {
            if (cmd == .unarchive and args.len == 0) return s.notice("Usage: /unarchive ID");
            const target = .{ .session_id = if (args.len > 0) args else s.session_id };
            if (cmd == .archive) try s.request("session.archive", target) else try s.request("session.unarchive", target);
        },
        .undo => try s.request("session.undo", .{ .restore_files = true }),
        .redo => try s.request("session.redo", .{}),
        .refine => {
            if (args.len == 0 or eq(args, "run")) return s.request("refine.run", .{});
            if (eq(args, "history")) return s.request("refine.history", .{});
            const op = words(args);
            if (eq(op.first, "rollback") and op.rest.len != 0 and words(op.rest).rest.len == 0)
                return s.request("refine.rollback", .{ .id = op.rest });
            try s.notice("Usage: /refine [history | rollback ID]");
        },
        .compact => if (args.len > 0) try s.request("compact.run", .{ .focus = args }) else try s.request("compact.run", .{}),
        .context => {
            try s.request("session.inspect", .{});
            s.show_context = true;
        },
        .@"system-prompt" => try s.request("prompt.inspect", .{}),
        .logs => try s.request("session.paths", .{}),
        .hooks => try s.request("hooks.list", .{}),
        .plugins => {
            if (args.len == 0 or eq(args, "list")) return s.request("plugins.list", .{});
            const op = words(args);
            const is_enable = eq(op.first, "enable");
            const is_disable = eq(op.first, "disable");
            if (!is_enable and !is_disable) return s.notice("Usage: /plugins [enable|disable <name> [user|project]]");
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
            if (args.len != 1 or args[0] < '0' or args[0] > '8') return s.notice("Usage: /rlm-max-depth [0–8]");
            try s.request("rlm.depth", .{ .depth = args[0] - '0' });
        },
        .steer, .queue => {
            if (args.len == 0) return noticeFmt(s, "Usage: /{s} <message>", .{@tagName(cmd)});
            if (cmd == .steer) try s.request("prompt.steer", .{ .text = args }) else try s.request("prompt.queue", .{ .text = args });
        },
        .goal, .autonomous, .loop, .schedule, .heartbeat => try taskCommand(s, cmd, args),
        .fork, .clone, .tree, .rename, .@"export", .import, .copy, .session => try sessionCommand(s, cmd, args),
        else => unreachable, // Handled locally above.
    }
}

fn configCommand(s: anytype, cmd: Command, args: []const u8) !void {
    const provider = setting(s, "provider", "responses");
    switch (cmd) {
        .logout => return s.saveConfig(.{ .api_key = "" }),
        .provider => {
            if (args.len == 0) return noticeFmt(s, "Provider: {s}", .{provider});
            if (!eq(args, "responses") and !eq(args, "anthropic")) return s.notice("Use /provider responses | anthropic");
            return s.saveConfig(.{ .provider = args });
        },
        .effort => {
            if (args.len == 0) return noticeFmt(s, "Reasoning effort: {s}", .{setting(s, "reasoning_effort", "default")});
            return s.saveConfig(.{ .reasoning_effort = args });
        },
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
            const anthropic = eq(provider, "anthropic");
            if (anthropic and cmd == .fast) return s.notice("Anthropic supports /tier auto or default.");
            const tier: []const u8 = if (cmd == .fast) (if (eq(current, "priority")) "auto" else "priority") else args;
            if (tier.len == 0) return noticeFmt(s, "Service tier: {s} · available: {s}", .{ current, if (anthropic) "auto, default" else "auto, default, flex, priority" });
            if (eq(tier, "auto") or eq(tier, "default") or (!anthropic and (eq(tier, "flex") or eq(tier, "priority")))) return s.saveConfig(.{ .service_tier = tier });
            return s.notice(if (anthropic) "Use /tier auto | default" else "Use /tier auto | default | flex | priority");
        },
        else => unreachable,
    }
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
fn sessionCommand(s: anytype, cmd: Command, args: []const u8) !void {
    switch (cmd) {
        .fork, .clone => {
            const arg = words(args);
            if (!eq(arg.first, "--turn")) return s.request("session.fork", .{ .title = optional(args) });
            const turn = words(arg.rest);
            const id = turnId(turn.first) orelse return noticeFmt(s, "Usage: /{s} --turn <id> [title]", .{@tagName(cmd)});
            try s.request("session.fork", .{ .turn_id = id, .title = optional(turn.rest) });
        },
        .tree => {
            if (args.len == 0) return s.request("session.tree", .{});
            const id = turnId(args) orelse return s.notice("Usage: /tree [turn-id]");
            try s.request("session.tree", .{ .turn_id = id });
        },
        .rename => {
            if (args.len == 0) return s.notice("Usage: /rename <title>");
            try s.request("session.rename", .{ .title = args });
        },
        .import, .@"export" => {
            const path = if (args.len >= 2 and (args[0] == '\'' or args[0] == '"') and args[args.len - 1] == args[0]) args[1 .. args.len - 1] else args;
            if (cmd == .import and path.len == 0) return s.notice("Usage: /import <path.md|path.jsonl>");
            if (cmd == .import) try s.request("session.import", .{ .path = path }) else try s.request("session.export", .{ .path = optional(path) });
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

fn taskCommand(s: anytype, cmd: Command, args: []const u8) !void {
    if (cmd == .loop) return loopCommand(s, args);
    if (args.len == 0 or eq(args, "status") or eq(args, "list")) return taskRequest(s, "long_tasks.get", .{});
    if (cmd == .goal or cmd == .autonomous) return goalCommand(s, cmd, args);
    const op = words(args);
    if (op.rest.len != 0 and words(op.rest).rest.len == 0) {
        if (eq(op.first, "pause")) return taskRequest(s, "schedule.pause", .{ .id = op.rest });
        if (eq(op.first, "resume")) return taskRequest(s, "schedule.resume", .{ .id = op.rest });
        if (eq(op.first, "remove") or eq(op.first, "cancel") or eq(op.first, "stop")) return taskRequest(s, "schedule.remove", .{ .id = op.rest });
    }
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
    const implicit_every = cmd == .heartbeat and !eq(op.first, "every");
    const arg = if (implicit_every) op else words(op.rest);
    const every = implicit_every or eq(op.first, "every");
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
    const Case = struct { []const u8, []const u8, []const u8 };
    for ([_]Case{
        .{ "/verify 修复 --gate printf '%s' pass", "prompt.submit", "{\"text\":\"修复\",\"literal\":true,\"web_search\":false,\"gate\":\"printf '%s' pass\"}" },
        .{ "/goal --turns 3 --seconds 120 写一个例子 --gate printf '%s' pass", "goal.set", "{\"objective\":\"写一个例子\",\"max_turns\":3,\"max_seconds\":120,\"gate\":\"printf '%s' pass\"}" },
        .{ "/autonomous resume --tokens 750", "goal.resume", "{\"max_tokens\":750}" },
        .{ "/autonomous off", "goal.pause", "{}" },
        .{ "/loop 5m check every 2 hours", "loop.add", "{\"every_seconds\":300,\"prompt\":\"check every 2 hours\"}" },
        .{ "/loop check CI every 2 HOURS", "loop.add", "{\"every_seconds\":7200,\"prompt\":\"check CI\"}" },
        .{ "/loop status", "loop.add", "{\"prompt\":\"status\"}" },
        .{ "/heartbeat 30s check", "schedule.add", "{\"every_seconds\":30,\"prompt\":\"check\"}" },
        .{ "/heartbeats cron 30 9 * * MON-FRI review changes", "schedule.add", "{\"cron\":\"30 9 * * MON-FRI\",\"prompt\":\"review changes\"}" },
        .{ "/schedule stop reminder", "schedule.remove", "{\"id\":\"reminder\"}" },
        .{ "/schedule at 2099-01-01T05:30:00.125+05:30 tea", "schedule.add", "{\"at_ms\":4070908800125,\"prompt\":\"tea\"}" },
        .{ "/schedule at 2099-01-01 09:30 tea", "schedule.add", try s.a().print("{{\"at_ms\":{d},\"prompt\":\"tea\"}}", .{isoMillis("2099-01-01T09:30").?}) },
        .{ "/loop every 30 minutes ping", "loop.add", "{\"every_seconds\":1800,\"prompt\":\"ping\"}" },
        .{ "/clone --turn 12 branch title", "session.fork", "{\"turn_id\":12,\"title\":\"branch title\"}" },
        .{ "/import 'notes with spaces.md'", "session.import", "{\"path\":\"notes with spaces.md\"}" },
        .{ "/name", "session.info", "{}" },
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
    for ([_][]const u8{ "/goal --tokens 0 task", "/loop 0m", "/schedule at 1960-01-01 check", "/schedule at 2099-02-30 check", "/schedule at 2099-01-01 09:30", "/tree 01", "/clone --turn nope", "/new extra", "/rlm-max-depth 9" }) |input| {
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

test "palette suggestions reflect provider configuration and manually invocable skills" {
    const State = @import("state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    try std.testing.expectEqual(builtin_commands.len, (try suggestions(s.a(), &s)).len);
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
    const opts = try suggestions(s.a(), &s);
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
    try std.testing.expectEqual(@as(usize, 2), provider_opts.len);
    try std.testing.expect(provider_opts[0].active);

    const tier_opts = try argSuggestions(s.a(), &s, "/tier ");
    try std.testing.expectEqual(@as(usize, 4), tier_opts.len);
    try std.testing.expect(tier_opts[2].active);

    const effort_opts = try argSuggestions(s.a(), &s, "/thinking ");
    try std.testing.expectEqual(@as(usize, 3), effort_opts.len);
    try std.testing.expectEqualStrings("default", effort_opts[0].cmd);
    try std.testing.expectEqualStrings("low", effort_opts[1].cmd);
    try std.testing.expectEqualStrings("high", effort_opts[2].cmd);
    try std.testing.expect(effort_opts[2].active);

    const depth_opts = try argSuggestions(s.a(), &s, "/rlm-max-depth ");
    try std.testing.expectEqual(@as(usize, 9), depth_opts.len);
    try std.testing.expect(depth_opts[4].active);
    _ = try s.applyLine("{\"type\":\"rlm.depth_result\",\"session_id\":\"s1\",\"payload\":{\"depth\":6}}");
    const depth_opts2 = try argSuggestions(s.a(), &s, "/rlm-max-depth ");
    try std.testing.expect(depth_opts2[6].active);

    try std.testing.expectEqual(@as(usize, 2), (try argSuggestions(s.a(), &s, "/copy ")).len);
    try std.testing.expectEqual(@as(usize, 1), (try argSuggestions(s.a(), &s, "/share ")).len);
    try std.testing.expectEqual(@as(usize, 3), (try argSuggestions(s.a(), &s, "/refine ")).len);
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
    _ = try s.applyLine("{\"type\":\"session.snapshot\",\"session_id\":\"s1\",\"payload\":{\"model\":\"claude-unknown\"}}");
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
    try std.testing.expect(std.mem.indexOf(u8, s.entries.getLast().text, "inherit (claude-unknown)") != null);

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
