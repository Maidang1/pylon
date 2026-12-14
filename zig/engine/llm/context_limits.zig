//! Local context budgeting defaults. Provider-specific deployments can override all three.
const std = @import("std");
const llm = @import("responses.zig");
const Env = ?*const std.process.Environ.Map;
const starts = std.mem.startsWith;

pub const Limits = struct {
    window: u64,
    output: u64,
    threshold: u64 = 0,
};

fn defaults(cfg: llm.Config) Limits {
    const model = std.fs.path.basename(cfg.model);
    if (cfg.provider == .google and (starts(u8, model, "gemini-2.5") or starts(u8, model, "gemini-3"))) return .{ .window = 1_048_576, .output = 65_536 };
    if (cfg.provider == .anthropic) {
        // Messages requests currently cap generation at 8192.
        const extended = starts(u8, model, "claude-sonnet-4-6") or starts(u8, model, "claude-opus-4-6") or
            starts(u8, model, "claude-opus-4-7") or starts(u8, model, "claude-opus-4-8") or
            starts(u8, model, "claude-opus-5") or starts(u8, model, "claude-sonnet-5");
        return .{ .window = if (extended) 1_000_000 else 200_000, .output = 8192 };
    }
    if (starts(u8, model, "gpt-4.1")) return .{ .window = 1_047_576, .output = 32_768 };
    if (starts(u8, model, "gpt-6")) return .{ .window = 1_050_000, .output = 128_000 };
    if (starts(u8, model, "gpt-5")) {
        const extended = (starts(u8, model, "gpt-5.4") or starts(u8, model, "gpt-5.5")) and
            std.mem.indexOf(u8, model, "mini") == null and std.mem.indexOf(u8, model, "nano") == null;
        return .{ .window = if (extended) 1_050_000 else 400_000, .output = 128_000 };
    }
    if (starts(u8, model, "o3") or starts(u8, model, "o4")) return .{ .window = 200_000, .output = 100_000 };
    return .{ .window = 128_000, .output = 16_384 };
}

fn positive(env: Env, name: []const u8) ?u64 {
    const value = (env orelse return null).get(name) orelse return null;
    const n = std.fmt.parseInt(u32, value, 10) catch return null;
    return if (n > 0) n else null;
}

pub fn limits(cfg: llm.Config, env: Env) Limits {
    const base = defaults(cfg);
    const window = positive(env, "PYLON_CONTEXT_WINDOW") orelse base.window;
    const requested = positive(env, "PYLON_MAX_OUTPUT_TOKENS") orelse base.output;
    const output = if (requested < window) requested else @min(base.output, window / 2);
    const usable = @max(1, window -| output);
    return .{
        .window = window,
        .output = output,
        .threshold = @min(usable, positive(env, "PYLON_AUTO_COMPACT_TOKENS") orelse (usable - usable / 10)),
    };
}
