//! Caller-supplied settings for one autonomous prompt. These are separate
//! from the long-lived goal and its turn/schedule accounting.
const std = @import("std");
const S = []const u8;

pub const Config = struct {
    gates: []const S = &.{},
    continuation_prompt: ?S = null,
    subagent_keep_alive_ms: u32 = 1_500_000,
    gate_retries: u32 = 3,
    gate_timeout_ms: u64 = 300_000,
    max_continuations: u32 = 3,
    max_turns: u32 = 12,
    max_tokens: u64 = 80_000,
    timeout_ms: u64 = 1_800_000,

    pub fn valid(self: Config) bool {
        for (self.gates) |cmd| {
            if (std.mem.trim(u8, cmd, " \t\r\n").len == 0 or std.mem.indexOfScalar(u8, cmd, 0) != null) return false;
        }
        if (self.subagent_keep_alive_ms > std.math.maxInt(i32)) return false;
        inline for (@typeInfo(Config).@"struct".field_names) |key| {
            if (comptime !std.mem.eql(u8, key, "gates") and !std.mem.eql(u8, key, "continuation_prompt") and !std.mem.eql(u8, key, "subagent_keep_alive_ms")) {
                const n = @field(self, key);
                if (n == 0 or n > std.math.maxInt(i64)) return false;
            }
        }
        return true;
    }

    /// The command's decode arena disappears as soon as dispatch returns.
    pub fn clone(self: Config, a: std.mem.Allocator) !Config {
        var owned = self;
        const gates = try a.alloc(S, self.gates.len);
        var n: usize = 0;
        errdefer {
            for (gates[0..n]) |cmd| a.free(cmd);
            a.free(gates);
        }
        for (self.gates) |cmd| {
            gates[n] = try a.dupe(u8, cmd);
            n += 1;
        }
        owned.continuation_prompt = if (self.continuation_prompt) |prompt| try a.dupe(u8, prompt) else null;
        owned.gates = gates;
        return owned;
    }

    pub fn deinit(self: Config, a: std.mem.Allocator) void {
        for (self.gates) |cmd| a.free(cmd);
        a.free(self.gates);
        if (self.continuation_prompt) |prompt| a.free(prompt);
    }
};

pub const Gate = struct {
    command: S,
    attempts: u64 = 0,
    status: S = "pending",
    exit_code: ?i64 = null,
};

pub const Status = struct {
    reason: S = "running",
    continuations_used: u64 = 0,
    turns_used: u64 = 0,
    tokens_used: u64 = 0,
    elapsed_ms: u64 = 0,
    gates: []const Gate = &.{},
    limits: Config,
};
