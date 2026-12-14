//! Small strict parser for the session/control commands. Task objectives intentionally
//! use their own parser, because flags there may be literal prompt text.
const std = @import("std");

pub const Options = struct {
    json: bool = false,
    all: bool = false,
    delivery: bool = false,
    turn: bool = false,
    branches: bool = false,
};

pub const Parsed = struct {
    json: bool = false,
    all: bool = false,
    archived: bool = false,
    steer: bool = false,
    follow_up: bool = false,
    from: ?[]const u8 = null,
    message: ?[]const u8 = null,
    turn: ?[]const u8 = null,
    branch: ?[]const u8 = null,
    list_branches: bool = false,
    all_branches: bool = false,
    positionals: []const []const u8,
};

pub fn parse(a: std.mem.Allocator, args: []const []const u8, options: Options) !Parsed {
    var result: Parsed = .{ .positionals = &.{} };
    var words: std.ArrayList([]const u8) = .empty;
    var literal = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (literal or !std.mem.startsWith(u8, arg, "-") or std.mem.eql(u8, arg, "-")) {
            try words.append(a, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            literal = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--json") and options.json) {
            result.json = true;
        } else if (std.mem.eql(u8, arg, "--list-branches") and options.branches) {
            result.list_branches = true;
        } else if (std.mem.eql(u8, arg, "--all-branches") and options.branches) {
            result.all_branches = true;
        } else if ((std.mem.eql(u8, arg, "--all") or std.mem.eql(u8, arg, "-a")) and options.all) {
            result.all = true;
        } else if (std.mem.eql(u8, arg, "--archived") and options.all) {
            result.archived = true;
        } else if (std.mem.eql(u8, arg, "--steer") and options.delivery) {
            result.steer = true;
        } else if (std.mem.eql(u8, arg, "--follow-up") and options.delivery) {
            result.follow_up = true;
        } else {
            const equals = std.mem.findScalar(u8, arg, '=');
            const name = arg[0 .. equals orelse arg.len];
            const message = std.mem.eql(u8, name, "--message") and options.delivery;
            const from = std.mem.eql(u8, name, "--from") and options.delivery;
            const turn = std.mem.eql(u8, name, "--turn") and options.turn;
            const branch = std.mem.eql(u8, name, "--branch") and options.branches;
            if (!message and !turn and !from and !branch) return error.UnknownOption;
            const value = if (equals) |at| arg[at + 1 ..] else blk: {
                i += 1;
                if (i >= args.len) return error.MissingOptionValue;
                if (std.mem.startsWith(u8, args[i], "-")) return error.MissingOptionValue;
                break :blk args[i];
            };
            if (branch) {
                if (value.len == 0) return error.MissingOptionValue;
                if (result.branch != null) return error.DuplicateBranch;
                result.branch = value;
            } else if (from) {
                if (value.len == 0) return error.MissingOptionValue;
                result.from = value;
            } else if (message) result.message = value else result.turn = value;
        }
    }
    result.positionals = try words.toOwnedSlice(a);
    return result;
}

/// CLI archive options used JavaScript's Number()/isSafeInteger(), including
/// decimal exponents; retain the safe-integer range on the wire.
pub fn positiveInteger(raw: []const u8) !i64 {
    const text = @import("../../core/text.zig").trim(raw);
    if (text.len == 0) return error.InvalidPositiveInteger;
    for (text) |c| if (c == '_' or c == 'p' or c == 'P') return error.InvalidPositiveInteger;
    if ((text[0] == '+' or text[0] == '-') and text.len >= 3 and text[1] == '0' and std.mem.findScalar(u8, "xXoObB", text[2]) != null) return error.InvalidPositiveInteger;
    const n = std.fmt.parseInt(i64, text, 0) catch {
        const f = std.fmt.parseFloat(f64, text) catch return error.InvalidPositiveInteger;
        if (!std.math.isFinite(f) or f < 1 or f > 9007199254740991 or @trunc(f) != f) return error.InvalidPositiveInteger;
        return @intFromFloat(f);
    };
    if (n < 1 or n > 9007199254740991) return error.InvalidPositiveInteger;
    return n;
}

test "session options stay strict and the delimiter protects literal values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try parse(a, &.{ "--json", "id", "--message=--literal" }, .{ .json = true, .delivery = true });
    try std.testing.expect(parsed.json);
    try std.testing.expectEqualStrings("id", parsed.positionals[0]);
    try std.testing.expectEqualStrings("--literal", parsed.message.?);
    const literal = try parse(a, &.{ "--", "--json" }, .{});
    try std.testing.expectEqualStrings("--json", literal.positionals[0]);
    try std.testing.expectError(error.UnknownOption, parse(a, &.{"--json"}, .{}));
    try std.testing.expectError(error.UnknownOption, parse(a, &.{"--all"}, .{ .json = true }));
    try std.testing.expectError(error.MissingOptionValue, parse(a, &.{"--message"}, .{ .delivery = true }));
}

test "archive turn IDs are positive safe integers" {
    try std.testing.expectEqual(@as(i64, 3), try positiveInteger("3"));
    try std.testing.expectEqual(@as(i64, 100), try positiveInteger("1e2"));
    inline for (.{ "0", "-1", "1.5", "NaN", "9007199254740992", "", "1_0", "0x1p2", "+0x10", "-0x10" }) |value|
        try std.testing.expectError(error.InvalidPositiveInteger, positiveInteger(value));
}
