//! Invocation-scoped options. These never enter session headers or config.json.
const std = @import("std");
const S = []const u8;
pub fn thinkingLevel(value: S) ?S {
    if (std.mem.eql(u8, value, "off")) return "none";
    inline for (.{ "default", "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra" }) |level| {
        if (std.mem.eql(u8, value, level)) return level;
    }
    return null;
}

pub const Resources = struct {
    skills: []const S = &.{},
    templates: []const S = &.{},
    no_skills: bool = false,
    no_templates: bool = false,
    no_context: bool = false,
    system_prompt: ?S = null,
    append: []const S = &.{},
};
pub const Options = struct {
    provider: ?S = null,
    model: ?S = null,
    api_key: ?S = null,
    thinking: ?S = null,
    service_tier: ?S = null,
    offline: bool = false,
    auto_compaction: ?bool = null,
    auto_retry: ?bool = null,
    resources: Resources = .{},

    pub fn own(opts: Options, a: std.mem.Allocator) !std.json.Parsed(Options) {
        const data = try std.json.Stringify.valueAlloc(a, opts, .{});
        defer a.free(data);
        return std.json.parseFromSlice(Options, a, data, .{ .allocate = .alloc_always });
    }
};
