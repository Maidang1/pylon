//! Command help comes from the same synopsis as --help and never starts a client.
const std = @import("std");
const core = @import("../shared/client.zig");
const S = []const u8;
const synopsis = @embedFile("help.txt");
const prefix = "  pylon-agent ";

fn matches(line: S, parts: []const S) bool {
    var words = std.mem.tokenizeScalar(u8, line, ' ');
    for (parts) |part| {
        var word = words.next() orelse return false;
        while (std.mem.startsWith(u8, word, "[--")) word = words.next() orelse return false;
        var alternatives = std.mem.tokenizeAny(u8, word, "<>[]|");
        while (alternatives.next()) |candidate| {
            if (core.eq(candidate, part)) break;
        } else return false;
    }
    return true;
}

pub fn show(ctx: *core.Context, parts: []const S) !u8 {
    if (parts.len == 0) {
        try ctx.print("pylon {s}\n\n{s}", .{ ctx.version, synopsis });
        return 0;
    }
    var selected = false;
    var found = false;
    var lines = std.mem.splitScalar(u8, synopsis, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, prefix)) {
            selected = matches(line[prefix.len..], parts);
        } else if (!std.mem.startsWith(u8, line, "    ")) selected = false;
        if (selected) {
            if (!found) try ctx.print("pylon {s}\n\nUsage:\n", .{ctx.version});
            try ctx.print("{s}\n", .{line});
            found = true;
        }
    }
    if (!found) return ctx.fail(try ctx.allocator.print("Unknown help topic: {s}. See pylon-agent help.", .{try std.mem.join(ctx.allocator, " ", parts)}));
    return 0;
}

test "match a command path by whole names and aliases" {
    try std.testing.expect(matches("schedule [--json] add AGENT every", &.{ "schedule", "add" }));
    try std.testing.expect(matches("factory status|graph|watch RUN_ID", &.{ "factory", "graph" }));
    try std.testing.expect(matches("list|agents|sessions [-a]", &.{"agents"}));
    try std.testing.expect(!matches("sessions [-a]", &.{"session"}));
}
