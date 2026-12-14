//! Child launch preferences. Persist protocol/model/levels, never credentials.
const std = @import("std");
const frames = @import("../../../core/protocol/frames.zig");
const launch = @import("../../../core/protocol/launch.zig");
const Session = @import("../../session/session.zig").Session;
const Runtime = @import("../../runtime.zig");
const models = @import("../../llm/models.zig");
const Provider = @import("../../llm/responses.zig").Provider;
const S = []const u8;
const eq = std.mem.eql;

pub const Options = struct {
    provider: Provider,
    profile: S,
    model: S,
    thinking: S,
    effort: ?frames.SubagentEffort,

    pub fn apply(opts: Options, child: *Session) !void {
        child.child_provider = opts.provider;
        child.child_profile = try child.allocator.dupe(u8, opts.profile);
        child.child_thinking = opts.thinking;
        child.root_subagent_effort = opts.effort;
        try child.setModelOverride(opts.model);
    }
};

fn optional(args: ?std.json.ObjectMap, key: S) !?S {
    const obj = args orelse return null;
    const value = obj.get(key) orelse return null;
    if (value == .null) return null;
    if (value != .string) return error.ExpectedString;
    return value.string;
}

pub fn resolve(a: std.mem.Allocator, owner: *Session, settings: Runtime.LlmSettings, model_arg: ?S, args: ?std.json.ObjectMap) !Options {
    const explicit = if (model_arg) |s| std.mem.trim(u8, s, " \t\n\r") else "";
    const provided = try optional(args, "thinking");
    const thinking = launch.thinkingLevel(provided orelse settings.reasoning_effort) orelse return error.InvalidReasoningEffort;
    if (settings.provider == .anthropic and (eq(u8, thinking, "minimal") or eq(u8, thinking, "ultra"))) return error.UnsupportedReasoningEffort;
    const effort = if (try optional(args, "subagent_effort")) |raw|
        std.meta.stringToEnum(frames.SubagentEffort, raw) orelse return error.InvalidSubagentEffort
    else
        null;
    var model = if (explicit.len > 0) explicit else if (settings.subagent_model.len > 0) settings.subagent_model else try owner.effectiveModelDup(a, settings.model);
    // The qualified selectors returned by find_models refer to the current
    // authenticated provider. Never send a foreign selector to this endpoint.
    if (explicit.len != 0 and !eq(u8, explicit, settings.model) and !eq(u8, explicit, settings.subagent_model)) {
        if (std.mem.indexOfScalar(u8, explicit, '/')) |slash| {
            if (!eq(u8, explicit[0..slash], settings.providerId())) return error.UnsupportedModelProvider;
            model = explicit[slash + 1 ..];
            if (model.len == 0) return error.MissingModel;
            if (!eq(u8, model, settings.model) and !eq(u8, model, settings.subagent_model)) {
                if (owner.launchOptions()) |opts| if (opts.offline) return error.OfflineModelUnavailable;
                const catalog = try models.list(a, owner.rt.io, models.Endpoint.select(settings.config(), null, null));
                for (catalog.ids) |id| {
                    if (eq(u8, id, model)) break;
                } else return error.UnknownModel;
                if (provided != null and !eq(u8, thinking, "default") and !eq(u8, thinking, "none")) {
                    if (catalog.levels.map.get(model)) |levels| {
                        for (levels) |level| {
                            if (eq(u8, level, thinking)) break;
                        } else return error.UnsupportedReasoningEffort;
                    }
                }
            }
        }
    }
    return .{ .model = model, .provider = settings.provider, .profile = settings.providerId(), .thinking = thinking, .effort = effort };
}

/// Older routes lack launch preferences and use their recorded model.
pub fn checkProvider(owner: *Session, args: std.json.ObjectMap) !?Provider {
    const provider = if (try optional(args, "provider")) |name|
        std.meta.stringToEnum(Provider, name) orelse return error.InvalidProvider
    else
        null;
    if (provider) |expected| {
        var current = try owner.llmSnapshot();
        defer current.deinit(owner.allocator);
        if (current.provider != expected) return error.AgentProviderChanged;
        if (try optional(args, "profile")) |id| if (!eq(u8, id, current.providerId())) return error.AgentProviderChanged;
    }
    return provider;
}

pub fn restore(provider: ?Provider, child: *Session, args: std.json.ObjectMap, model: ?S) !void {
    const thinking = if (try optional(args, "thinking")) |level| launch.thinkingLevel(level) orelse return error.InvalidReasoningEffort else null;
    const effort = if (try optional(args, "subagent_effort")) |level|
        std.meta.stringToEnum(frames.SubagentEffort, level) orelse return error.InvalidSubagentEffort
    else
        null;
    if (model) |id| try child.setModelOverride(id);
    if (try optional(args, "profile")) |id| {
        const owned = try child.allocator.dupe(u8, id);
        if (child.child_profile) |old| child.allocator.free(old);
        child.child_profile = owned;
    }
    child.child_provider = provider;
    child.child_thinking = thinking;
    child.root_subagent_effort = effort;
}
