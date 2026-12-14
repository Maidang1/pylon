const std = @import("std");
const Option = @import("prompt.zig").Option;
const State = @import("state/state.zig").State;
const j = @import("state/state_json.zig");
const builtin_commands = [_]Option{
    .{ .cmd = "/config", .desc = "Configure the API or manage /config resources", .takes_args = true },
    .{ .cmd = "/login", .desc = "API Config or provider login [list|ID [device|oauth]|refresh|cancel]", .takes_args = true, .run_bare = true },
    .{ .cmd = "/models", .desc = "Browse and select a model" },
    .{ .cmd = "/vars", .desc = "Toggle Python 3.12 persistent namespace inspector" },
    .{ .cmd = "/tasks", .desc = "Toggle Background Tasks & Subagents panel" },
    .{ .cmd = "/sessions", .desc = "Manage workspace sessions" },
    .{ .cmd = "/skills", .desc = "Inspect & toggle discovered Skills (auto/manual/model/off)" },
    .{ .cmd = "/mcp", .desc = "Discover MCP services, log in and manage tools and trust" },
    .{ .cmd = "/hooks", .desc = "Inspect discovered lifecycle hooks" },
    .{ .cmd = "/plugins", .desc = "Search installed plugins and marketplaces", .takes_args = true },
    .{ .cmd = "/refine", .desc = "Review prompt, memory, skill and subagent edits", .takes_args = true },
    .{ .cmd = "/compact", .desc = "Compact earlier conversation (preserves Python vars)", .takes_args = true },
    .{ .cmd = "/undo", .desc = "Undo the last turn: conversation, Python vars and workspace files" },
    .{ .cmd = "/redo", .desc = "Redo what the last /undo took back" },
    .{ .cmd = "/rewind", .desc = "Pick a turn and go back to before it" },
    .{ .cmd = "/clear", .desc = "Start a fresh session (the current one is kept in /sessions)" },
    .{ .cmd = "/rlm", .desc = "Open RLM Subagent tree & drill-down view" },
    .{ .cmd = "/board", .desc = "Show recent agent posts, claims and votes [topic]", .takes_args = true },
    .{ .cmd = "/reset", .desc = "Alias of /clear" },
    .{ .cmd = "/help", .desc = "Show keyboard shortcuts" },
    .{ .cmd = "/hotkeys", .desc = "Show current keyboard shortcuts and binding names" },
    .{ .cmd = "/context", .desc = "Inspect token usage and compaction threshold" },
    .{ .cmd = "/system-prompt", .desc = "Inspect instructions assembled for this session" },
    .{ .cmd = "/diff", .desc = "Show staged, unstaged and untracked workspace changes" },
    .{ .cmd = "/review", .desc = "Review current Git changes [focus]", .takes_args = true },
    .{ .cmd = "/btw", .desc = "Ask privately (/side) · reply to follow up · Esc returns", .takes_args = true },
    .{ .cmd = "/tier", .desc = "Show or set service tier", .takes_args = true },
    .{ .cmd = "/fast", .desc = "Toggle priority service tier" },
    .{ .cmd = "/speed", .desc = "Toggle latest and average output speed [on|off]", .takes_args = true },
    .{ .cmd = "/effort", .desc = "Select reasoning level (/thinking)", .takes_args = true, .run_bare = true },
    .{ .cmd = "/plan", .desc = "Switch to read-only planning mode" },
    .{ .cmd = "/resume", .desc = "Browse sessions or attach by ID", .takes_args = true },
    .{ .cmd = "/new", .desc = "Start a session [--name name --] [prompt]", .takes_args = true },
    .{ .cmd = "/heartbeats", .desc = "Manage heartbeats across sessions" },
    .{ .cmd = "/factory", .desc = "Open machines or use on/off/status, validate or run", .takes_args = true },
    .{ .cmd = "/reload", .desc = "Reload keybindings, themes, skills, MCP and provider settings" },
    .{ .cmd = "/steer", .desc = "Deliver guidance at the next model step", .takes_args = true },
    .{ .cmd = "/queue", .desc = "Queue a follow-up · --resume · --clear · --abort", .takes_args = true },
    .{ .cmd = "/provider", .desc = "Select the model provider or saved profile", .takes_args = true },
    .{ .cmd = "/rlm-max-depth", .desc = "Show or set subagent depth [N [--global]]", .takes_args = true },
    .{ .cmd = "/share", .desc = "Publish the Markdown transcript to a secret GitHub gist: /share gist", .takes_args = true },
    .{ .cmd = "/logout", .desc = "Remove a provider credential [list|ID] or clear the API key", .takes_args = true, .run_bare = true },
    .{ .cmd = "/changelog", .desc = "Show the recent Pylon commits included in this build" },
    .{ .cmd = "/logs", .desc = "Show journal and artifact paths" },
    .{ .cmd = "/telemetry", .desc = "Anonymous usage counters [status|on|off]", .takes_args = true },
    .{ .cmd = "/traces", .desc = "Trace metadata [status|on|off|preview|upload|upload-current|upload-all|login]", .takes_args = true },
    .{ .cmd = "/detach", .desc = "Detach TUI (keeps pylond & Python kernel alive)" },
    .{ .cmd = "/goal", .desc = "Set an objective, inspect progress, pause, resume, complete or clear", .takes_args = true },
    .{ .cmd = "/autonomous", .desc = "Run a goal with --turns N, --tokens N or --seconds N", .takes_args = true },
    .{ .cmd = "/loop", .desc = "Repeat a prompt: /loop [5m] [prompt]. Omit the interval for model-paced checks", .takes_args = true },
    .{ .cmd = "/schedule", .desc = "Schedule in/every/at or five-field cron (UTC), pause/resume/remove ID", .takes_args = true },
    .{ .cmd = "/cron", .desc = "Schedule prompts by UTC expression, interval or time", .takes_args = true, .run_bare = true },
    .{ .cmd = "/heartbeat", .desc = "Show, set or pause/resume/clear the session heartbeat", .takes_args = true, .run_bare = true },
    .{ .cmd = "/fork", .desc = "Fork here or before a turn: /fork [--turn <id>] [title]", .takes_args = true },
    .{ .cmd = "/clone", .desc = "Alias for /fork [--turn <id>] [title]", .takes_args = true },
    .{ .cmd = "/tree", .desc = "Switch branches in place with /tree [--switch|--edit <id>], or copy with /tree <id>", .takes_args = true },
    .{ .cmd = "/rename", .desc = "Rename this session: /rename <title>", .takes_args = true },
    .{ .cmd = "/export", .desc = "Export a local .html (default), .jsonl or .md file", .takes_args = true },
    .{ .cmd = "/import", .desc = "Open Prime JSONL, a Pylon journal or Markdown as a new session", .takes_args = true },
    .{ .cmd = "/copy", .desc = "Copy the last assistant reply, or /copy all for the transcript", .takes_args = true },
    .{ .cmd = "/session", .desc = "Show current session details" },
    .{ .cmd = "/attach", .desc = "Add an image from a file or --clipboard", .takes_args = true },
    .{ .cmd = "/attach-image", .desc = "Add an image from a file or --clipboard", .takes_args = true },
    .{ .cmd = "/attach-video", .desc = "Attach a Gemini video or sample stills [--native|--frames N] FILE", .takes_args = true },
};

pub fn commands(arena: std.mem.Allocator, state: *const State) ![]const Option {
    var options: std.ArrayList(Option) = .empty;
    const tiers = @import("state/model_catalog.zig").activeTarget(state).tiers();
    for (builtin_commands) |opt| {
        if (!@import("../shared/model_capabilities.zig").contains(tiers, "priority") and std.mem.eql(u8, opt.cmd, "/fast")) continue;
        try options.append(arena, opt);
    }
    for (state.panels.rows(.skills)) |skill| {
        const visibility = j.text(skill, "visibility");
        if (!j.flag(skill, "valid") or j.text(skill, "shadowed_by").len > 0 or
            !(std.mem.eql(u8, visibility, "manual") or std.mem.eql(u8, visibility, "auto"))) continue;
        try options.append(arena, .{ .cmd = try arena.print("/{s}", .{j.text(skill, "name")}), .desc = j.text(skill, "description"), .takes_args = true });
    }
    return options.items;
}
