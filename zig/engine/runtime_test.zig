const std = @import("std");
const Runtime = @import("runtime.zig").Runtime;
const composition = @import("composition.zig");
const llm = @import("llm/responses.zig");
const frames = @import("../core/protocol/frames.zig");
const atomicWriteFile = @import("../core/fs.zig").atomicWriteFile;

test "updateLlmConfig and config mutators preserve unrelated keys in config.json" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp_buf: [128]u8 = undefined;
    const home = try std.fmt.bufPrint(&tmp_buf, "/tmp/pylon_rt_cfg_{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer std.Io.Dir.cwd().deleteTree(io, home) catch {};
    const ws = try std.fmt.allocPrint(a, "{s}/ws", .{home});
    defer a.free(ws);
    try std.Io.Dir.cwd().createDirPath(io, ws);

    const cfg_path = try std.fmt.allocPrint(a, "{s}/config.json", .{home});
    defer a.free(cfg_path);
    try atomicWriteFile(a, io, cfg_path,
        \\{"skills":{"claude_compat":false},"mcpServers":{"sqlite":{"command":"uvx"}}}
    , .fromMode(0o600));

    var rt: Runtime = undefined;
    try composition.init(&rt, a, io, .{ .home_dir = home, .workspace = ws, .python_script = "runtime.py" }, .{
        .base_url = "https://api.openai.com/v1",
        .api_key = "sk-old",
        .model = "gpt-5.2-codex",
    });
    defer rt.deinit();

    try std.testing.expectEqualStrings("default", rt.llm_settings.reasoning_effort);
    try rt.updateLlmConfig(null, null, null, "xhigh", .flex);
    try rt.updateLlmConfig(null, "sk-new", "claude-sonnet-4", null, null);
    try rt.updateProviderConfig(null, null, null, "claude-haiku-4-5", null, null, null);
    try rt.setSkillVisibilityConfig(.user, ws, "deploy", "manual");
    try rt.saveMcpTrust(ws, "proj", "node", &.{"srv.js"}, &.{}, "server dir", null, &.{});
    try rt.setMcpServerEnabledConfig(.user, ws, "sqlite", false);

    const raw = try std.Io.Dir.cwd().readFileAlloc(io, cfg_path, a, .limited(64 * 1024));
    defer a.free(raw);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("sk-new", frames.getStringField(obj, "api_key").?);
    try std.testing.expectEqualStrings("claude-sonnet-4", frames.getStringField(obj, "model").?);
    try std.testing.expectEqualStrings("xhigh", frames.getStringField(obj, "reasoning_effort").?);

    var restored: Runtime = undefined;
    try composition.init(&restored, a, io, rt.paths, .{ .base_url = "", .model = "", .api_key = "" });
    defer restored.deinit();
    var snap = try restored.llmSnapshot();
    defer snap.deinit(a);
    try std.testing.expectEqualStrings("xhigh", snap.config().reasoning_effort);
    try std.testing.expectEqualStrings("claude-haiku-4-5", snap.subagent_model);
    const public_json = try restored.configSnapshotJson();
    defer a.free(public_json);
    var public = try std.json.parseFromSlice(std.json.Value, a, public_json, .{});
    defer public.deinit();
    try std.testing.expectEqualStrings("xhigh", frames.getStringField(public.value.object, "reasoning_effort").?);
    try std.testing.expectEqualStrings("claude-haiku-4-5", frames.getStringField(public.value.object, "subagent_model").?);

    try restored.updateProviderConfig(null, null, null, "", null, null, null);
    var cleared = try restored.llmSnapshot();
    defer cleared.deinit(a);
    try std.testing.expectEqualStrings("", cleared.subagent_model);

    const skills = frames.getObjectField(obj, "skills").?;
    try std.testing.expectEqual(false, frames.getBoolField(skills, "claude_compat").?);
    const vis = frames.getObjectField(skills, "visibility").?;
    try std.testing.expectEqualStrings("manual", frames.getStringField(vis, "deploy").?);
    const servers = frames.getObjectField(obj, "mcpServers").?;
    const sqlite = frames.getObjectField(servers, "sqlite").?;
    try std.testing.expectEqual(false, frames.getBoolField(sqlite, "enabled").?);
    const trust = frames.getObjectField(obj, "mcp_trust").?;
    const trust_key = try std.fmt.allocPrint(a, "{s}::proj", .{ws});
    defer a.free(trust_key);
    try std.testing.expectEqualStrings("server dir", frames.getStringField(frames.getObjectField(trust, trust_key).?, "cwd").?);
}

test "Runtime.workspace canonicalizes equivalent workspace paths" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp_buf: [128]u8 = undefined;
    const home = try std.fmt.bufPrint(&tmp_buf, "/tmp/pylon_rt_ws_{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer std.Io.Dir.cwd().deleteTree(io, home) catch {};
    const ws_dir = try std.fmt.allocPrint(a, "{s}/ws", .{home});
    defer a.free(ws_dir);
    try std.Io.Dir.cwd().createDirPath(io, ws_dir);

    var rt: Runtime = undefined;
    try composition.init(&rt, a, io, .{ .home_dir = home, .workspace = ws_dir, .python_script = "runtime.py" }, .{ .base_url = "", .api_key = "", .model = "" });
    defer rt.deinit();

    const ws_dot = try std.fmt.allocPrint(a, "{s}/.", .{ws_dir});
    defer a.free(ws_dot);
    const w1 = try rt.workspace(ws_dir);
    const w2 = try rt.workspace(ws_dot);
    try std.testing.expectEqual(w1, w2);
}

test "loadPersistedConfig warns and falls back on invalid provider in config.json" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp_buf: [128]u8 = undefined;
    const home = try std.fmt.bufPrint(&tmp_buf, "/tmp/pylon_rt_badprov_{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer std.Io.Dir.cwd().deleteTree(io, home) catch {};
    const ws = try std.fmt.allocPrint(a, "{s}/ws", .{home});
    defer a.free(ws);
    try std.Io.Dir.cwd().createDirPath(io, ws);

    const cfg_path = try std.fmt.allocPrint(a, "{s}/config.json", .{home});
    defer a.free(cfg_path);
    try atomicWriteFile(a, io, cfg_path, "{\"provider\":\"bogus\",\"model\":\"gpt-5\"}", .fromMode(0o600));

    var rt: Runtime = undefined;
    try composition.init(&rt, a, io, .{ .home_dir = home, .workspace = ws, .python_script = "runtime.py" }, .{ .base_url = "", .api_key = "", .model = "" });
    defer rt.deinit();
    var snap = try rt.llmSnapshot();
    defer snap.deinit(a);
    try std.testing.expectEqual(llm.Provider.responses, snap.provider);
    try std.testing.expectEqualStrings("gpt-5", snap.model);
}
