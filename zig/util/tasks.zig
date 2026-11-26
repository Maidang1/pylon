const std = @import("std");

/// Tracks detached worker threads so shutdown can wait for all of them before
/// freeing shared state (no thread outlives the objects it references).
pub const TaskGroup = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    active: usize = 0,
    closed: bool = false,

    pub fn init(io: std.Io) TaskGroup {
        return .{ .io = io };
    }

    /// Spawns `func(args...)` on a new thread tracked by this group.
    /// Returns error.ShuttingDown once `close()` has been called.
    pub fn spawn(self: *TaskGroup, comptime func: anytype, args: anytype) !void {
        self.mutex.lockUncancelable(self.io);
        if (self.closed) {
            self.mutex.unlock(self.io);
            return error.ShuttingDown;
        }
        self.active += 1;
        self.mutex.unlock(self.io);
        errdefer self.done();

        const Args = @TypeOf(args);
        const Wrapper = struct {
            fn run(group: *TaskGroup, inner: Args) void {
                defer group.done();
                @call(.auto, func, inner);
            }
        };
        const th = try std.Thread.spawn(.{}, Wrapper.run, .{ self, args });
        th.detach();
    }

    fn done(self: *TaskGroup) void {
        self.mutex.lockUncancelable(self.io);
        self.active -= 1;
        if (self.active == 0) self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
    }

    /// Rejects new tasks from now on.
    pub fn close(self: *TaskGroup) void {
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        self.mutex.unlock(self.io);
    }

    /// Blocks until every tracked thread has exited.
    pub fn wait(self: *TaskGroup) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.active > 0) self.cond.waitUncancelable(self.io, &self.mutex);
    }
};

test "TaskGroup waits for spawned threads" {
    var group = TaskGroup.init(std.testing.io);
    var counter = std.atomic.Value(u32).init(0);
    const Worker = struct {
        fn run(c: *std.atomic.Value(u32)) void {
            _ = c.fetchAdd(1, .monotonic);
        }
    };
    for (0..8) |_| try group.spawn(Worker.run, .{&counter});
    group.close();
    group.wait();
    try std.testing.expectEqual(@as(u32, 8), counter.load(.monotonic));
    try std.testing.expectError(error.ShuttingDown, group.spawn(Worker.run, .{&counter}));
}
