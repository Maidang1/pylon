const std = @import("std");
const Allocator = std.mem.Allocator;

const SseReader = @This();

pub const Event = struct {
    name: []const u8,
    data: []const u8,
};

allocator: Allocator,
reader: *std.Io.Reader,
line_buf: std.Io.Writer.Allocating,
data_buf: std.Io.Writer.Allocating,
event_name: std.ArrayList(u8) = .empty,
eof: bool = false,

pub fn init(allocator: Allocator, reader: *std.Io.Reader) SseReader {
    return .{
        .allocator = allocator,
        .reader = reader,
        .line_buf = .init(allocator),
        .data_buf = .init(allocator),
    };
}

pub fn deinit(self: *SseReader) void {
    self.line_buf.deinit();
    self.data_buf.deinit();
    self.event_name.deinit(self.allocator);
    self.* = undefined;
}

/// 拉取下一个完整的 SSE 事件；返回切片在下次调用 `next()` 或 `deinit()` 前有效。
pub fn next(self: *SseReader) !?Event {
    self.data_buf.clearRetainingCapacity();
    self.event_name.clearRetainingCapacity();

    if (self.eof) return null;

    while (true) {
        self.line_buf.clearRetainingCapacity();
        const reached_eof = try self.readLine();
        if (reached_eof) self.eof = true;

        const line = std.mem.trimEnd(u8, self.line_buf.written(), "\r");

        if (line.len == 0) {
            if (self.takeEvent()) |ev| return ev;
            if (self.eof) return null;
            continue;
        }

        // 忽略 ':' 开头的注释或心跳行
        if (line[0] != ':') {
            try self.parseField(line);
        }

        if (self.eof) {
            return self.takeEvent();
        }
    }
}

fn readLine(self: *SseReader) !bool {
    _ = self.reader.streamDelimiter(&self.line_buf.writer, '\n') catch |err| switch (err) {
        error.EndOfStream => return true,
        error.ReadFailed => return error.ReadFailed,
        error.WriteFailed => return error.OutOfMemory,
    };
    self.reader.toss(1); // 跳过 '\n'
    return false;
}

fn parseField(self: *SseReader, line: []const u8) !void {
    const colon = std.mem.indexOfScalar(u8, line, ':');
    const field = if (colon) |i| line[0..i] else line;
    var value = if (colon) |i| line[i + 1 ..] else "";
    if (value.len > 0 and value[0] == ' ') value = value[1..];

    if (std.mem.eql(u8, field, "data")) {
        if (self.data_buf.written().len > 0) try self.data_buf.writer.writeByte('\n');
        try self.data_buf.writer.writeAll(value);
    } else if (std.mem.eql(u8, field, "event")) {
        self.event_name.clearRetainingCapacity();
        try self.event_name.appendSlice(self.allocator, value);
    }
}

fn takeEvent(self: *SseReader) ?Event {
    if (self.data_buf.written().len == 0) return null;
    return .{
        .name = if (self.event_name.items.len > 0) self.event_name.items else "message",
        .data = self.data_buf.written(),
    };
}

test "SseReader parses multi-line data and EOF without trailing blank line" {
    const alloc = std.testing.allocator;
    const raw =
        ": heartbeat\r\n\r\n" ++
        "event: custom\r\n" ++
        "data: line1\r\n" ++
        "data: line2\r\n\r\n" ++
        "data: tail_without_newline";

    var io_reader = std.Io.Reader.fixed(raw);
    var sse = SseReader.init(alloc, &io_reader);
    defer sse.deinit();

    const ev1 = (try sse.next()).?;
    try std.testing.expectEqualStrings("custom", ev1.name);
    try std.testing.expectEqualStrings("line1\nline2", ev1.data);

    const ev2 = (try sse.next()).?;
    try std.testing.expectEqualStrings("message", ev2.name);
    try std.testing.expectEqualStrings("tail_without_newline", ev2.data);

    try std.testing.expectEqual(@as(?Event, null), try sse.next());
}
