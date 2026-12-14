//! Public model identity only. Never infer premium routing from a protocol alone.
const std = @import("std");
const Protocol = @import("../../core/provider_auth.zig").Protocol;
const S = []const u8;
const eq = std.mem.eql;

pub fn contains(values: []const S, value: S) bool {
    for (values) |v| if (eq(u8, v, value)) return true;
    return false;
}

fn hostIs(base: S, domain: S) bool {
    const uri = std.Uri.parse(base) catch return false;
    var buf: [256]u8 = undefined;
    const host = (uri.host orelse return false).toRaw(&buf) catch return false;
    return std.ascii.eqlIgnoreCase(host, domain) or (host.len > domain.len and host[host.len - domain.len - 1] == '.' and std.ascii.endsWithIgnoreCase(host, domain));
}

pub const Target = struct {
    protocol: Protocol,
    provider: S,
    model: S,
    base: S = "",

    fn codex(t: Target) bool {
        return eq(u8, t.provider, "openai-codex") or eq(u8, t.provider, "codex") or
            hostIs(t.base, "chatgpt.com") or std.mem.endsWith(u8, std.mem.trimEnd(u8, t.base, "/"), "/codex");
    }

    fn openai(t: Target) bool {
        return eq(u8, t.provider, "openai") or t.codex() or hostIs(t.base, "api.openai.com") or
            (t.base.len == 0 and eq(u8, t.provider, "responses"));
    }

    // Prime 35ca7fa, pa-types/src/ai/mod.rs. Pylon additionally uses "auto"
    // to clear the wire override on protocols without a service_tier field.
    pub fn tiers(t: Target) []const S {
        const basic: []const S = &.{ "auto", "default" };
        const both: []const S = &.{ "default", "flex", "priority", "auto" };
        if (t.model.len == 0) return basic;
        if (t.protocol == .chat_completions and (eq(u8, t.provider, "openrouter") or hostIs(t.base, "openrouter.ai")))
            return &.{ "default", "flex", "priority" };
        if (t.protocol != .responses or !t.openai()) return basic;
        if (!contains(&.{ "gpt-5.4", "gpt-5.5", "gpt-5.6", "gpt-6-astra" }, t.model) and !std.mem.startsWith(u8, t.model, "gpt-5.6-")) return basic;
        return if (t.codex()) &.{ "default", "priority", "auto" } else both;
    }

    // Native adapters have narrower controls than the launch vocabulary.
    // In particular some expose a single reasoning toggle, or alias values
    // to a different budget. Do not present those aliases as distinct levels.
    pub fn adapter(t: Target) ?[]const S {
        const m = t.model;
        switch (t.protocol) {
            .responses => return null,
            .chat_completions => {
                if (!std.ascii.eqlIgnoreCase(t.provider, "mistral") and !hostIs(t.base, "mistral.ai")) return null;
                if (contains(&.{ "mistral-small-2603", "mistral-small-latest", "mistral-medium-3.5" }, m) or std.mem.startsWith(u8, m, "magistral-"))
                    return &.{ "none", "high" };
                return &.{};
            },
            .bedrock => {
                if (std.mem.find(u8, m, "anthropic.claude-") == null) return &.{};
                if (std.mem.find(u8, m, "4-6") != null) return &.{ "low", "medium", "high", "max" };
                if (std.mem.find(u8, m, "4-7") != null) return &.{ "low", "medium", "high", "xhigh", "max" };
                return &.{};
            },
            .anthropic => return &.{ "none", "low", "medium", "high", "xhigh", "max" },
            .google => {
                if (std.mem.find(u8, m, "gemini-2.5-") != null)
                    return if (std.mem.find(u8, m, "-pro") != null) &.{ "minimal", "low", "medium", "high" } else &.{ "none", "minimal", "low", "medium", "high" };
                if (std.mem.find(u8, m, "gemini-2") != null or std.mem.find(u8, m, "gemini-1") != null) return &.{};
                if (std.mem.find(u8, m, "gemma-4") != null) return &.{ "minimal", "high" };
                if (std.mem.find(u8, m, "-pro") != null) return &.{ "low", "high" };
                for ([_]S{ "gemini-3-flash", "gemini-3.1-flash", "gemini-3.5-flash", "gemini-3.6-flash", "gemini-flash-lite" }) |family|
                    if (std.mem.find(u8, m, family) != null) return &.{ "minimal", "low", "medium", "high" };
                return &.{ "low", "medium", "high" };
            },
        }
    }

    // Compact groups from pa-models/tests/fixtures/catalog.v1.json at 35ca7fa.
    // A missing entry is unknown, distinct from an explicit empty capability.
    pub fn known(t: Target) ?[]const S {
        const m = t.model;
        if (t.protocol == .anthropic) {
            if (contains(&.{ "claude-fable-5", "claude-fable-5-1", "claude-opus-5-5" }, m)) return &.{ "low", "medium", "high", "xhigh", "max" };
            if (contains(&.{ "claude-opus-4-6", "claude-sonnet-4-6" }, m)) return &.{ "none", "low", "medium", "high", "max" };
            if (contains(&.{ "claude-opus-4-7", "claude-opus-4-8", "claude-opus-5", "claude-sonnet-5" }, m)) return t.adapter();
            if (contains(&.{ "claude-haiku-4-5", "claude-haiku-4-5-20251001", "claude-sonnet-4-5", "claude-sonnet-4-5-20250929", "claude-opus-4-5", "claude-opus-4-5-20251101" }, m)) return &.{ "none", "low", "medium", "high" };
            return null;
        }
        if (t.protocol == .google and !std.mem.startsWith(u8, m, "gemini-") and !std.mem.startsWith(u8, m, "gemma-4")) return null;
        if (t.protocol != .responses and t.protocol != .chat_completions) return t.adapter();
        if (!t.openai()) return t.adapter();
        if (eq(u8, m, "gpt-6-astra")) return &.{ "low", "medium", "high", "xhigh", "max" };
        if (contains(&.{ "gpt-5.6", "gpt-5.6-luna", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-6-luna", "gpt-6-sol" }, m)) return &.{ "none", "low", "medium", "high", "xhigh", "max" };
        if (t.codex()) {
            if (contains(&.{ "gpt-5.1", "gpt-5.1-codex-max", "gpt-5.1-codex-mini" }, m)) return &.{ "none", "minimal", "low", "medium", "high" };
            if (contains(&.{ "gpt-5.2", "gpt-5.2-codex", "gpt-5.3-codex", "gpt-5.3-codex-spark", "gpt-5.4", "gpt-5.4-mini", "gpt-5.5" }, m)) return &.{ "none", "minimal", "low", "medium", "high", "xhigh" };
            return null;
        }
        if (std.mem.startsWith(u8, m, "gpt-4") or eq(u8, m, "gpt-5-chat-latest")) return &.{};
        if (contains(&.{ "gpt-5", "gpt-5-mini", "gpt-5-nano", "gpt-5.1-codex", "gpt-5.1-codex-max" }, m)) return &.{ "minimal", "low", "medium", "high" };
        if (eq(u8, m, "gpt-5-pro")) return &.{"high"};
        if (eq(u8, m, "gpt-5.1")) return &.{ "none", "low", "medium", "high" };
        if (contains(&.{ "gpt-5.2", "gpt-5.3-codex", "gpt-5.4", "gpt-5.4-mini", "gpt-5.4-nano", "gpt-5.5" }, m)) return &.{ "none", "low", "medium", "high", "xhigh" };
        if (eq(u8, m, "gpt-5.2-chat-latest")) return &.{ "medium", "xhigh" };
        if (contains(&.{ "gpt-5.2-pro", "gpt-5.4-pro", "gpt-5.5-pro" }, m)) return &.{ "medium", "high", "xhigh" };
        if (contains(&.{ "gpt-5.3-chat-latest", "gpt-realtime-2.1" }, m)) return &.{ "minimal", "low", "medium", "high", "xhigh" };
        if (eq(u8, m, "gpt-5.3-codex-spark")) return &.{ "low", "medium", "high", "xhigh" };
        if (contains(&.{ "o1", "o1-pro", "o3", "o3-mini", "o3-pro", "o4-mini" }, m)) return &.{ "low", "medium", "high" };
        return null;
    }
};
