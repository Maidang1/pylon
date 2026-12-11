const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Request = struct {
    target: enum { uncommitted, base, commit },
    revision: []const u8 = "",
    focus: []const u8 = "",

    pub fn valid(self: Request) bool {
        return if (self.target == .uncommitted) self.revision.len == 0 else self.revision.len > 0 and self.revision[0] != '-';
    }

    pub const restart = "This daemon does not support review targets. Run pylon-agent daemon restart.";
    pub const usage = "Usage: review [--uncommitted | --base BRANCH | --commit REV] [focus]";

    pub fn parse(a: Allocator, args: []const []const u8) !Request {
        var self: Request = .{ .target = .uncommitted };
        var has_target = false;
        var words: std.ArrayList([]const u8) = .empty;
        var positional = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (!positional and std.mem.eql(u8, arg, "--")) {
                positional = true;
                continue;
            }
            if (positional or !std.mem.startsWith(u8, arg, "-")) {
                try words.append(a, arg);
                continue;
            }
            if (has_target) return error.InvalidReview;
            has_target = true;
            if (std.mem.eql(u8, arg, "--uncommitted")) continue;
            self.target = if (std.mem.eql(u8, arg, "--base")) .base else if (std.mem.eql(u8, arg, "--commit")) .commit else return error.InvalidReview;
            i += 1;
            if (i == args.len or args[i].len == 0 or args[i][0] == '-') return error.InvalidReview;
            self.revision = args[i];
        }
        self.focus = try std.mem.join(a, " ", words.items);
        return self;
    }
};
