//! Convert worker creation options once. Command frames are temporary, while
//! skills, prompts and autonomous gates must live until the controller exits.
const std = @import("std");
const core = @import("../shared/client.zig");
const Config = @import("../../core/protocol/autonomous.zig").Config;
const V = core.Value;
const S = []const u8;
const field = core.field;

const GateOptions = struct {
    commands: []const S = &.{},
    maxRetries: ?u32 = null,
    timeoutMs: ?u64 = null,
};

const Autonomous = struct {
    enabled: bool = false,
    maxContinuations: ?u32 = null,
    maxTurns: ?u32 = null,
    maxTokens: ?u64 = null,
    timeoutMs: ?u64 = null,
    continuationPrompt: ?S = null,
    gates: ?GateOptions = null,
    subagentKeepAliveMs: ?u64 = null,
};

fn strings(b: anytype, p: V, key: S, paths: bool) ![]const S {
    const list = field(p, key);
    const a = b.persistent;
    if (list != .array) return b.fail(try b.ctx.allocator.print("{s} requires a list of strings", .{key}));
    const items = try a.alloc(S, list.array.items.len);
    for (list.array.items, items) |v, *dst| {
        if (v != .string) return b.fail(try b.ctx.allocator.print("{s} requires strings", .{key}));
        if (!paths) {
            dst.* = try a.dupe(u8, v.string);
            continue;
        }
        const path = try std.fs.path.resolve(a, &.{ b.ctx.paths.workspace, v.string });
        try std.Io.Dir.cwd().access(b.ctx.io, path, .{});
        dst.* = path;
    }
    return items;
}

pub fn apply(b: anytype, p: V) !void {
    const r = &b.launch.resources;
    if (field(p, "systemPrompt") != .null) {
        if (field(p, "systemPrompt") != .string) return b.fail("systemPrompt must be a string");
        r.system_prompt = try b.persistent.dupe(u8, core.text(p, "systemPrompt"));
    }
    if (field(p, "appendSystemPrompt") != .null) r.append = try strings(b, p, "appendSystemPrompt", false);
    if (field(p, "skills") != .null) r.skills = try strings(b, p, "skills", true);
    if (field(p, "promptTemplates") != .null) r.templates = try strings(b, p, "promptTemplates", true);
    if (field(p, "subagentEffort") != .null) {
        b.ctx.subagent_effort = std.meta.stringToEnum(core.SubagentEffort, core.text(p, "subagentEffort")) orelse
            return b.fail("Invalid subagent effort. Use off, low, medium or high");
    }
    if (field(p, "autonomous") == .null) return;
    const conf = std.json.parseFromValueLeaky(Autonomous, b.ctx.allocator, field(p, "autonomous"), .{}) catch return b.fail("Invalid autonomous configuration");
    if (!conf.enabled) {
        b.ctx.autonomous = null;
        return;
    }
    var cfg: Config = .{};
    if (conf.gates) |gates| {
        cfg.gates = gates.commands;
        cfg.gate_retries = gates.maxRetries orelse cfg.gate_retries;
        cfg.gate_timeout_ms = gates.timeoutMs orelse cfg.gate_timeout_ms;
    }
    if (conf.subagentKeepAliveMs) |ms| cfg.subagent_keep_alive_ms = @intCast(@min(ms, std.math.maxInt(i32)));
    cfg.max_continuations = conf.maxContinuations orelse cfg.max_continuations;
    cfg.max_turns = conf.maxTurns orelse cfg.max_turns;
    cfg.max_tokens = conf.maxTokens orelse cfg.max_tokens;
    cfg.timeout_ms = conf.timeoutMs orelse cfg.timeout_ms;
    if (conf.continuationPrompt) |prompt| {
        const trimmed = std.mem.trim(u8, prompt, " \r\n\t");
        if (trimmed.len != 0) cfg.continuation_prompt = trimmed;
    }
    if (!cfg.valid()) return b.fail("Invalid autonomous limits or gate commands");
    b.ctx.autonomous = try cfg.clone(b.persistent);
}
