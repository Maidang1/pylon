//! Single-threaded Unix socket transport for the native UI event loop.
const std = @import("std");
const State = @import("state/state.zig").State;

pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    stream: ?std.Io.net.Stream = null,
    partial: std.ArrayList(u8) = .empty,
    written: usize = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Client {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *Client) void {
        if (self.stream) |stream| stream.close(self.io);
        self.partial.deinit(self.allocator);
    }

    pub fn fd(self: *const Client) ?std.posix.fd_t {
        return if (self.stream) |stream| stream.socket.handle else null;
    }

    pub fn disconnect(self: *Client, state: *State) void {
        if (self.stream) |stream| stream.close(self.io);
        self.stream = null;
        self.partial.clearRetainingCapacity();
        self.written = 0;
        state.disconnected();
    }

    /// A reconnect selects the workspace again and attaches the acknowledged session.
    pub fn connect(self: *Client, path: []const u8, workspace: []const u8, resume_id: ?[]const u8, state: *State) !void {
        self.disconnect(state);
        const address = try std.Io.net.UnixAddress.init(path);
        self.stream = try address.connect(self.io);
        errdefer self.disconnect(state);
        state.io = self.io;
        try state.selectWorkspace(workspace, resume_id);
        try self.flush(state);
    }

    /// DONTWAIT lets a pasted prompt larger than the socket buffer drain across frames.
    pub fn flush(self: *Client, state: *State) !void {
        const stream = self.stream orelse return error.Disconnected;
        errdefer self.disconnect(state);
        while (self.written < state.outbound.items.len) {
            const remaining = state.outbound.items[self.written..];
            const n = std.c.send(stream.socket.handle, remaining.ptr, remaining.len, std.c.MSG.DONTWAIT | std.c.MSG.NOSIGNAL);
            switch (std.c.errno(n)) {
                .SUCCESS => if (n > 0) {
                    self.written += @intCast(n);
                } else return error.Disconnected,
                .INTR => continue,
                .AGAIN => return,
                .PIPE, .CONNRESET, .NOTCONN => return error.Disconnected,
                else => |err| return std.posix.unexpectedErrno(err),
            }
        }
        state.clearOutbound();
        self.written = 0;
    }

    /// Run once per UI tick. Bound socket reads so replay yields to keyboard input.
    pub fn pump(self: *Client, state: *State) !bool {
        const stream = self.stream orelse return error.Disconnected;
        errdefer self.disconnect(state);
        try self.flush(state);
        var changed = false;
        var buf: [32 * 1024]u8 = undefined;
        for (0..8) |_| {
            const n = std.c.recv(stream.socket.handle, &buf, buf.len, std.c.MSG.DONTWAIT);
            switch (std.c.errno(n)) {
                .SUCCESS => {
                    if (n == 0) return error.Disconnected;
                    changed = try self.feed(state, buf[0..@intCast(n)]) or changed;
                },
                .INTR => continue,
                .AGAIN => break,
                .CONNRESET, .NOTCONN => return error.Disconnected,
                else => |err| return std.posix.unexpectedErrno(err),
            }
        }
        try self.flush(state);
        return changed;
    }

    /// Lines can span reads, including a read boundary within a UTF-8 character.
    pub fn feed(self: *Client, state: *State, chunk: []const u8) !bool {
        var changed = false;
        var tail = chunk;
        while (std.mem.indexOfScalar(u8, tail, '\n')) |end| {
            const line = if (self.partial.items.len == 0) tail[0..end] else blk: {
                try self.partial.appendSlice(self.allocator, tail[0..end]);
                break :blk self.partial.items;
            };
            if (std.mem.trim(u8, line, " \t\r").len > 0) {
                changed = try state.applyLine(line) or changed;
            }
            self.partial.clearRetainingCapacity();
            tail = tail[end + 1 ..];
        }
        try self.partial.appendSlice(self.allocator, tail);
        return changed;
    }
};

test "workspace selection and reconnect wait for the requested session before querying its kernel" {
    const a = std.testing.allocator;
    var client = Client.init(a, std.testing.io);
    defer client.deinit();
    var state = State.init(a);
    defer state.deinit();
    try state.selectWorkspace("/workspace", "initial");
    try std.testing.expectEqualStrings("{\"type\":\"workspace.select\",\"payload\":{\"path\":\"/workspace\",\"refinement_notices\":true}}\n", state.outbound.items);
    state.outbound.clearRetainingCapacity();
    try std.testing.expect(try client.feed(&state, "{\"type\":\"workspace.selected\",\"payload\":{}}\n"));
    try std.testing.expectEqualStrings("{\"type\":\"session.attach\",\"payload\":{\"session_id\":\"initial\"}}\n" ++
        "{\"type\":\"config.get\",\"payload\":{}}\n", state.outbound.items);
    state.outbound.clearRetainingCapacity();
    try std.testing.expect(try client.feed(&state, "{\"type\":\"session.attached\",\"payload\":{\"session_id\":\"actual\"}}\n" ++
        "{\"type\":\"session.snapshot\",\"session_id\":\"actual\",\"payload\":{\"kernel_alive\":true}}\n"));
    try std.testing.expectEqualStrings("{\"type\":\"vars.request\",\"payload\":{}}\n", state.outbound.items);

    const line = "{\"type\":\"user.message\",\"payload\":{\"text\":\"日本語\"}}\n";
    const split = std.mem.find(u8, line, "日").? + 1;
    try std.testing.expect(!try client.feed(&state, line[0..split]));
    try std.testing.expect(try client.feed(&state, line[split..]));
    try std.testing.expectEqualStrings("日本語", state.entries.items[0].text);
    _ = try client.feed(&state, "{\"partial\"");
    try state.submit("unsent draft");
    client.disconnect(&state);
    try std.testing.expectEqual(@as(usize, 0), state.outbound.items.len);
    try std.testing.expectEqual(@as(usize, 0), client.partial.items.len);
    try std.testing.expect(!state.pending_turn);
    try state.selectWorkspace("/workspace", "initial");
    state.outbound.clearRetainingCapacity();
    _ = try client.feed(&state, "{\"type\":\"workspace.selected\",\"payload\":{}}\n");
    try std.testing.expect(std.mem.find(u8, state.outbound.items, "\"session_id\":\"actual\"") != null);
    _ = try client.feed(&state, "{\"type\":\"session.attached\",\"payload\":{\"session_id\":\"actual\"}}\n");
    try std.testing.expectEqual(@as(usize, 0), state.entries.items.len);
    try std.testing.expectEqual(@as(usize, 2), state.attachment_generation);
}
