//! The same parser handles launch options and flags following exec/print.
const std = @import("std");
const Config = @import("../../core/protocol/autonomous.zig").Config;
const S = []const u8;
const eq = @import("../shared/client.zig").eq;

pub const usage =
    "Use --autonomous, --autonomous-gate COMMAND (repeatable) or a positive integer with " ++
    "--autonomous-gate-retries, --autonomous-gate-timeout-ms, --autonomous-max-continuations, " ++
    "--autonomous-max-turns, --autonomous-max-tokens or --autonomous-timeout-ms.";

pub fn isOption(flag: S) bool {
    return eq(flag, "--autonomous") or std.mem.startsWith(u8, flag, "--autonomous-");
}

/// Returns the number of argv entries consumed. A gate stays a single shell
/// string, including whitespace or leading dashes. Only explicit flags enable it.
pub fn consume(a: std.mem.Allocator, config: *?Config, args: []const S) !usize {
    const flag = args[0];
    var options = config.* orelse Config{};
    if (eq(flag, "--autonomous")) {
        config.* = options;
        return 1;
    }
    if (args.len < 2) return error.InvalidAutonomousOption;
    const value = args[1];
    if (eq(flag, "--autonomous-gate")) {
        if (isOption(value)) return error.InvalidAutonomousOption;
        options.gates = try std.mem.concat(a, S, &.{ options.gates, &.{value} });
    } else {
        if (value.len == 0) return error.InvalidAutonomousOption;
        for (value) |c| if (!std.ascii.isDigit(c)) return error.InvalidAutonomousOption;
        inline for (.{
            .{ "--autonomous-gate-retries", "gate_retries" },
            .{ "--autonomous-gate-timeout-ms", "gate_timeout_ms" },
            .{ "--autonomous-max-continuations", "max_continuations" },
            .{ "--autonomous-max-turns", "max_turns" },
            .{ "--autonomous-max-tokens", "max_tokens" },
            .{ "--autonomous-timeout-ms", "timeout_ms" },
        }) |pair| {
            if (eq(flag, pair[0])) {
                const T = @FieldType(Config, pair[1]);
                @field(options, pair[1]) = std.fmt.parseInt(T, value, 10) catch return error.InvalidAutonomousOption;
                if (!options.valid()) return error.InvalidAutonomousOption;
                config.* = options;
                return 2;
            }
        }
        return error.InvalidAutonomousOption;
    }
    if (!options.valid()) return error.InvalidAutonomousOption;
    config.* = options;
    return 2;
}

test "autonomous options compose and reject invalid limits before connecting" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg: ?Config = null;
    try std.testing.expectEqual(2, try consume(a, &cfg, &.{ "--autonomous-gate", "printf 'one two'" }));
    _ = try consume(a, &cfg, &.{ "--autonomous-gate", "true" });
    _ = try consume(a, &cfg, &.{ "--autonomous-max-turns", "2" });
    _ = try consume(a, &cfg, &.{"--autonomous"});
    const owned = try cfg.?.clone(std.testing.allocator);
    defer owned.deinit(std.testing.allocator);
    try std.testing.expectEqual(2, owned.max_turns);
    try std.testing.expectEqual(3, owned.max_continuations);
    try std.testing.expectEqualStrings("printf 'one two'", owned.gates[0]);
    try std.testing.expectEqualStrings("true", owned.gates[1]);
    for ([_]S{ "0", "-1", "1.5", "1_0", "4294967296" }) |n| {
        try std.testing.expectError(error.InvalidAutonomousOption, consume(a, &cfg, &.{ "--autonomous-gate-retries", n }));
    }
    try std.testing.expectError(error.InvalidAutonomousOption, consume(a, &cfg, &.{"--autonomous-timeout-ms"}));
    try std.testing.expectError(error.InvalidAutonomousOption, consume(a, &cfg, &.{ "--autonomous-gate", "  " }));
}

pub fn initialMessage(a: std.mem.Allocator, config: *?Config, args: []const S) !S {
    var words: std.ArrayList(S) = .empty;
    var i: usize = 0;
    while (i < args.len) {
        if (eq(args[i], "--")) {
            try words.appendSlice(a, args[i + 1 ..]);
            break;
        }
        if (isOption(args[i])) {
            i += try consume(a, config, args[i..]);
            continue;
        }
        if (std.mem.startsWith(u8, args[i], "-")) return error.InvalidAutonomousOption;
        try words.append(a, args[i]);
        i += 1;
    }
    return std.mem.join(a, " ", words.items);
}

test "autonomous interactive launch keeps gates out of the task and respects --" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg: ?Config = .{};
    const message = try initialMessage(arena.allocator(), &cfg, &.{
        "Repair", "it", "--autonomous-gate", "test -f ok", "--", "--autonomous",
    });
    try std.testing.expectEqualStrings("Repair it --autonomous", message);
    try std.testing.expectEqualStrings("test -f ok", cfg.?.gates[0]);
}
