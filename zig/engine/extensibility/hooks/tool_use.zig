//! Shared execution lifecycle for model cells and SDK host calls.
const std = @import("std");
const hooks = @import("hooks.zig");
const frames = @import("../../../core/protocol/frames.zig");
const Session = @import("../../session/session.zig").Session;
const Token = @import("../../../core/process.zig").CancelToken;

pub const ToolPipeline = struct {
    pub const Response = struct { ok: bool, output: []const u8 };

    /// The executor owns approval, tracing and the caller's native result.
    /// It supplies a post-hook response only when it has an execution outcome.
    pub fn run(inv: Invocation, arena: std.mem.Allocator, executor: anytype) !@TypeOf(executor).Result {
        if (inv.hooks_enabled) {
            if (try inv.preHook(arena)) |reason| return executor.blocked(inv, reason);
        }
        var response: ?Response = null;
        const result = try executor.execute(inv, &response);
        if (inv.hooks_enabled) {
            if (response) |r| inv.postHook(r);
        }
        return result;
    }
};

pub const Invocation = struct {
    session: *Session,
    token: *Token,
    name: []const u8,
    input: *Arguments,
    hooks_enabled: bool = true,

    pub const Arguments = struct {
        value: std.json.ObjectMap,
        original: ?std.json.ObjectMap = null,
    };

    fn preHook(self: Invocation, arena: std.mem.Allocator) !?[]const u8 {
        const requested = self.input.value;
        var pre = self.invoke(.PreToolUse, null, null) orelse return null;
        defer pre.deinit(self.session.allocator);
        if (pre.decision == .block) return try arena.print("Blocked by PreToolUse hook: {s}", .{pre.reason});
        if (pre.additional_context.len != 0) self.session.queueNotice(pre.additional_context);
        if (pre.updated_input_json) |raw| {
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{ .allocate = .alloc_always }) catch return null;
            if (parsed == .object) self.input.* = .{ .value = parsed.object, .original = requested };
        }
        return null;
    }

    fn postHook(self: Invocation, response: ToolPipeline.Response) void {
        var post = self.invoke(.PostToolUse, response.ok, response.output) orelse return;
        defer post.deinit(self.session.allocator);
        if (post.additional_context.len != 0) self.session.queueNotice(post.additional_context) else if (post.decision == .block and post.reason.len != 0) self.session.queueNotice(post.reason);
    }

    fn invoke(self: Invocation, event: hooks.Event, ok: ?bool, output: ?[]const u8) ?hooks.RunOutcome {
        const s = self.session;
        var slots: [2][]const u8 = undefined;
        var buf: [128]u8 = undefined;
        const requested = self.input.original orelse self.input.value;
        const aliases = hooks.toolAliases(self.name, frames.getStringField(requested, "server") orelse "", frames.getStringField(requested, "tool") orelse "", &slots, &buf);
        const payload = hooks.buildToolPayloadJson(s.allocator, event, s.id, s.workspace.path, self.name, self.input.value, ok, output) catch return null;
        defer s.allocator.free(payload);
        const result = hooks.runEvent(s.allocator, s.rt.io, s.hookContext(self.token), event, self.name, aliases, payload) catch return null;
        s.emitHookRuns(event, self.name, result.runs.items);
        return result;
    }
};
