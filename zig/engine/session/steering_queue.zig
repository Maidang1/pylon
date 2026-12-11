const std = @import("std");

const Input = struct { text: []u8, steer: bool };

/// Guarded by Session.mutex, including the transition from busy to idle.
pub const Queue = struct {
    items: std.ArrayList(Input) = .empty,
    accepts_steer: bool = false,

    pub fn clear(self: *Queue, a: std.mem.Allocator) void {
        for (self.items.items) |msg| a.free(msg.text);
        self.items.clearAndFree(a);
    }

    pub fn next(self: *Queue) ?[]u8 {
        if (self.items.items.len == 0) return null;
        return self.items.orderedRemove(0).text;
    }
};
