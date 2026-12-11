const std = @import("std");
const Option = @import("prompt.zig").Option;
const State = @import("state/state.zig").State;
const j = @import("state/state_json.zig");
const builtin_commands = [_]Option{
    .{ .cmd = "/config", .desc = "Configure provider, base URL and API key" },
    .{ .cmd = "/models", .desc = "Browse and select a model" },
    .{ .cmd = "/vars", .desc = "Toggle Python 3.12 persistent namespace inspector" },
    .{ .cmd = "/tasks", .desc = "Toggle Background Tasks & Subagents panel (Ctrl+B)" },
    .{ .cmd = "/sessions", .desc = "Manage workspace sessions (← from an empty prompt)" },
    .{ .cmd = "/skills", .desc = "Inspect & toggle discovered Skills (auto/manual/model/off)" },
    .{ .cmd = "/mcp", .desc = "Inspect & manage MCP servers, tools, and trust" },
    .{ .cmd = "/hooks", .desc = "Inspect discovered lifecycle hooks" },
    .{ .cmd = "/plugins", .desc = "Inspect or toggle installed plugins", .takes_args = true },
    .{ .cmd = "/refine", .desc = "Propose Continual Harness Skills / Memory diffs", .takes_args = true },
    .{ .cmd = "/compact", .desc = "Compact earlier conversation (preserves Python vars)", .takes_args = true },
    .{ .cmd = "/undo", .desc = "Undo the last turn: conversation, Python vars and workspace files" },
    .{ .cmd = "/redo", .desc = "Redo what the last /undo took back" },
    .{ .cmd = "/rewind", .desc = "Pick a turn and go back to before it" },
    .{ .cmd = "/clear", .desc = "Start a fresh session (the current one is kept in /sessions)" },
    .{ .cmd = "/rlm", .desc = "Open RLM Subagent tree & drill-down view" },
    .{ .cmd = "/reset", .desc = "Alias of /clear" },
    .{ .cmd = "/help", .desc = "Show keyboard shortcuts" },
    .{ .cmd = "/context", .desc = "Inspect token usage and compaction threshold" },
    .{ .cmd = "/system-prompt", .desc = "Inspect instructions assembled for this session" },
    .{ .cmd = "/diff", .desc = "Show staged, unstaged and untracked workspace changes" },
    .{ .cmd = "/review", .desc = "Review current Git changes [focus]", .takes_args = true },
    .{ .cmd = "/btw", .desc = "Ask a private follow-up, clear its history, or cancel it", .takes_args = true },
    .{ .cmd = "/tier", .desc = "Show or set service tier", .takes_args = true },
    .{ .cmd = "/fast", .desc = "Toggle priority service tier" },
    .{ .cmd = "/speed", .desc = "Inspect latest response throughput" },
    .{ .cmd = "/effort", .desc = "Inspect or set the provider reasoning level", .takes_args = true },
    .{ .cmd = "/plan", .desc = "Switch to read-only planning mode" },
    .{ .cmd = "/resume", .desc = "Browse sessions or attach by ID", .takes_args = true },
    .{ .cmd = "/new", .desc = "Create a fresh session" },
    .{ .cmd = "/reload", .desc = "Refresh skills, MCP state and provider settings" },
    .{ .cmd = "/steer", .desc = "Deliver guidance at the next model step", .takes_args = true },
    .{ .cmd = "/queue", .desc = "Queue a follow-up after this turn", .takes_args = true },
    .{ .cmd = "/provider", .desc = "Inspect or select responses / anthropic", .takes_args = true },
    .{ .cmd = "/rlm-max-depth", .desc = "Show or set this session’s subagent depth (0–8)", .takes_args = true },
    .{ .cmd = "/share", .desc = "Publish the Markdown transcript to a secret GitHub gist: /share gist", .takes_args = true },
    .{ .cmd = "/logout", .desc = "Clear the current provider API key" },
    .{ .cmd = "/changelog", .desc = "Show the recent Pylon commits included in this build" },
    .{ .cmd = "/logs", .desc = "Show journal and artifact paths" },
    .{ .cmd = "/detach", .desc = "Detach TUI (keeps pylond & Python kernel alive)" },
    .{ .cmd = "/goal", .desc = "Set an objective, inspect progress, pause, resume, complete or clear", .takes_args = true },
    .{ .cmd = "/autonomous", .desc = "Run a goal with --turns N, --tokens N or --seconds N", .takes_args = true },
    .{ .cmd = "/loop", .desc = "Repeat a prompt: /loop [5m] [prompt]. Omit the interval for model-paced checks", .takes_args = true },
    .{ .cmd = "/schedule", .desc = "Schedule in/every/at or five-field cron (UTC), pause/resume/remove ID", .takes_args = true },
    .{ .cmd = "/heartbeat", .desc = "Repeat a prompt: /heartbeat 10m check progress", .takes_args = true },
    .{ .cmd = "/fork", .desc = "Fork here or before a turn: /fork [--turn <id>] [title]", .takes_args = true },
    .{ .cmd = "/clone", .desc = "Alias for /fork [--turn <id>] [title]", .takes_args = true },
    .{ .cmd = "/tree", .desc = "List journal branches, or open a copy through a turn: /tree <id>", .takes_args = true },
    .{ .cmd = "/rename", .desc = "Rename this session: /rename <title>", .takes_args = true },
    .{ .cmd = "/export", .desc = "Export a local .html (default), .jsonl or .md file", .takes_args = true },
    .{ .cmd = "/import", .desc = "Open a local .jsonl or .md file as a new session", .takes_args = true },
    .{ .cmd = "/copy", .desc = "Copy the last assistant reply, or /copy all for the transcript", .takes_args = true },
    .{ .cmd = "/session", .desc = "Show current session details" },
    .{ .cmd = "/attach", .desc = "Add a local image to the draft", .takes_args = true },
    .{ .cmd = "/attach-video", .desc = "Add sampled video frames to the draft", .takes_args = true },
};

pub fn commands(arena: std.mem.Allocator, state: *const State) ![]const Option {
    var options: std.ArrayList(Option) = .empty;
    const anthropic = std.mem.eql(u8, j.text(state.panels.config(), "provider"), "anthropic");
    for (builtin_commands) |opt| {
        if (anthropic and std.mem.eql(u8, opt.cmd, "/fast")) continue;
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
