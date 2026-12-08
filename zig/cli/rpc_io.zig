//! Cancelable stdin reads for the JSONL bridges. Only the main loop touches the
//! allocator and protocol state; the I/O task fills a fixed byte buffer.
const std = @import("std");

pub const Input = struct {
    io: std.Io,
    file: std.Io.File,
    buffer: [8192]u8 = undefined,
    ready: std.atomic.Value(bool) = .init(false),
    future: ?std.Io.Future(anyerror!usize) = null,
    eof: bool = false,

    pub fn init(io: std.Io) Input {
        return initFile(io, std.Io.File.stdin());
    }
    /// The caller owns file and must keep it open until deinit() has returned.
    pub fn initFile(io: std.Io, file: std.Io.File) Input {
        return .{ .io = io, .file = file };
    }
    pub fn deinit(self: *Input) void {
        if (self.future) |*future| {
            _ = future.cancel(self.io) catch 0;
        }
        self.future = null;
    }
    pub fn start(self: *Input) !void {
        if (self.eof or self.future != null) return;
        self.ready.store(false, .release);
        self.future = try std.Io.concurrent(self.io, read, .{self});
    }
    /// Returned bytes remain valid until start() is called again. A zero-byte
    /// result means EOF, whereas null means the read is still pending.
    pub fn poll(self: *Input) !?[]const u8 {
        if (self.future == null or !self.ready.load(.acquire)) return null;
        const result = self.future.?.await(self.io);
        self.future = null;
        const n = try result;
        self.eof = n == 0;
        return self.buffer[0..n];
    }
    fn read(self: *Input) anyerror!usize {
        defer self.ready.store(true, .release);
        return self.file.readStreaming(self.io, &.{&self.buffer}) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => return err,
        };
    }
};

pub const Lines = struct {
    allocator: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    offset: usize = 0,
    skip_lf: bool = false,

    pub fn init(a: std.mem.Allocator) Lines {
        return .{ .allocator = a };
    }
    pub fn deinit(self: *Lines) void {
        self.bytes.deinit(self.allocator);
    }
    pub fn feed(self: *Lines, bytes: []const u8) !void {
        if (self.offset != 0) {
            const rest = self.bytes.items.len - self.offset;
            std.mem.copyForwards(u8, self.bytes.items[0..rest], self.bytes.items[self.offset..]);
            self.bytes.items.len = rest;
            self.offset = 0;
        }
        try self.bytes.appendSlice(self.allocator, bytes);
    }
    /// A partial last line is emitted at EOF. Valid until feed()/deinit().
    pub fn next(self: *Lines, eof: bool) ?[]const u8 {
        // Node readline treats lone CR as a delimiter and coalesces CRLF,
        // including when its two bytes arrive in different reads.
        if (self.skip_lf and self.offset < self.bytes.items.len) {
            if (self.bytes.items[self.offset] == '\n') self.offset += 1;
            self.skip_lf = false;
        }
        const rest = self.bytes.items[self.offset..];
        if (std.mem.indexOfAny(u8, rest, "\r\n")) |end| {
            self.offset += end + 1;
            self.skip_lf = rest[end] == '\r';
            return std.mem.trim(u8, rest[0..end], " \t");
        }
        if (eof and rest.len > 0) {
            self.offset = self.bytes.items.len;
            return std.mem.trim(u8, rest, " \t\r");
        }
        return null;
    }
};

test "JSONL input retains partial UTF-8 and emits final unterminated line" {
    var lines = Lines.init(std.testing.allocator);
    defer lines.deinit();
    try lines.feed(" first\r\n\xe6");
    try std.testing.expectEqualStrings("first", lines.next(false).?);
    try std.testing.expect(lines.next(false) == null);
    try lines.feed("\x97\xa5\nlast");
    try std.testing.expectEqualStrings("日", lines.next(false).?);
    try std.testing.expect(lines.next(false) == null);
    try std.testing.expectEqualStrings("last", lines.next(true).?);
    try std.testing.expect(lines.next(true) == null);
}

test "JSONL input handles readline CR, LF and split CRLF boundaries" {
    var lines = Lines.init(std.testing.allocator);
    defer lines.deinit();
    try lines.feed("one\rtwo\r");
    try std.testing.expectEqualStrings("one", lines.next(false).?);
    try std.testing.expectEqualStrings("two", lines.next(false).?);
    try std.testing.expect(lines.next(false) == null);
    try lines.feed("\nthree\n \t\r\nlast");
    try std.testing.expectEqualStrings("three", lines.next(false).?);
    try std.testing.expectEqualStrings("", lines.next(false).?);
    try std.testing.expect(lines.next(false) == null);
    try std.testing.expectEqualStrings("last", lines.next(true).?);
    try std.testing.expect(lines.next(true) == null);
}

test "async input reports pipe EOF and deinit cancels an open read" {
    const io = std.testing.io;
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    const source: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    defer source.close(io);
    const sink: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    var sink_open = true;
    defer if (sink_open) sink.close(io);
    var reader = Input.initFile(io, source);
    defer reader.deinit();
    try reader.start();
    try std.testing.expect(try reader.poll() == null);
    reader.deinit(); // Must not wait for a writer to close stdin.
    try reader.start();
    try sink.writeStreamingAll(io, "command\n");
    const deadline = std.Io.Clock.awake.now(io).addDuration(.fromMilliseconds(1000));
    while (true) {
        if (try reader.poll()) |bytes| {
            try std.testing.expectEqualStrings("command\n", bytes);
            break;
        }
        if (std.Io.Clock.awake.now(io).compare(.gte, deadline)) return error.TestTimeout;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try std.testing.expect(!reader.eof);
    sink.close(io);
    sink_open = false;
    try reader.start();
    while (true) {
        if (try reader.poll()) |bytes| {
            try std.testing.expectEqual(@as(usize, 0), bytes.len);
            try std.testing.expect(reader.eof);
            break;
        }
        if (std.Io.Clock.awake.now(io).compare(.gte, deadline)) return error.TestTimeout;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try reader.start();
    try std.testing.expect(try reader.poll() == null);
}
