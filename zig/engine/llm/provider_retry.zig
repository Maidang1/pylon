const std = @import("std");
const frames = @import("../../core/protocol/frames.zig");
const llm = @import("responses.zig");

pub const attempts = 3;
const max_delay_ms = 10_000;

pub const Attempt = struct {
    transient: bool = false,
    tool_seen: bool = false,
    after_ms: ?u32 = null,

    pub fn headers(self: *Attempt, head: std.http.Client.Response.Head, io: std.Io) void {
        var it = head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) {
                self.after_ms = retryAfter(h.value, std.Io.Clock.real.now(io).toMilliseconds());
            } else if (std.ascii.eqlIgnoreCase(h.name, "retry-after-ms")) {
                self.after_ms = @min(max_delay_ms, std.fmt.parseInt(u32, h.value, 10) catch continue);
            }
        }
    }

    pub fn providerError(self: *Attempt, detail: std.json.ObjectMap) void {
        const code = frames.getStringField(detail, "code") orelse frames.getStringField(detail, "type") orelse "";
        for ([_][]const u8{
            "server_error",        "internal_server_error", "api_error", "overloaded_error", "rate_limit_error",
            "rate_limit_exceeded", "service_unavailable",   "timeout",   "request_timeout",  "slow_down",
        }) |name| {
            if (std.mem.eql(u8, code, name)) self.transient = true;
        }
    }

    pub fn canRetry(self: Attempt, n: usize) bool {
        return self.transient and !self.tool_seen and n + 1 < attempts;
    }

    pub fn wait(self: Attempt, attempt: usize, hooks: llm.Hooks, cancel: *llm.Cancel) !void {
        var ms: u32 = self.after_ms orelse if (attempt == 0) 250 else 500;
        if (hooks.on_retry) |cb| {
            var buf: [128]u8 = undefined;
            cb(hooks.ctx, try std.fmt.bufPrint(&buf, "Retrying model request ({d}/{d}) in {d} ms.", .{ attempt + 2, attempts, ms }));
        }
        while (ms > 0) {
            if (cancel.isSet()) return error.Cancelled;
            const step = @min(ms, 25);
            try cancel.io.sleep(.fromMilliseconds(step), .awake);
            ms -= step;
        }
    }
};

pub fn network(err: anyerror) bool {
    return switch (err) {
        error.ReadFailed,
        error.WriteFailed,
        error.EndOfStream,
        error.HttpConnectionClosing,
        error.HttpRequestTruncated,
        error.HttpChunkTruncated,
        error.ConnectionResetByPeer,
        error.ConnectionRefused,
        error.ConnectionTimedOut,
        error.Timeout,
        error.NetworkUnreachable,
        error.HostUnreachable,
        error.TemporaryNameServerFailure,
        error.BrokenPipe,
        => true,
        else => false,
    };
}

pub fn status(code: u16) bool {
    return switch (code) {
        408, 409, 425, 429, 500, 502, 503, 504, 529 => true,
        else => false,
    };
}

// Retry-After is either delay-seconds or an IMF-fixdate in GMT.
fn retryAfter(raw: []const u8, now_ms: i64) ?u32 {
    const value = std.mem.trim(u8, raw, " \t");
    if (std.fmt.parseInt(u32, value, 10)) |secs| return @min(max_delay_ms, secs *| 1000) else |_| {}
    if (value.len != 29 or !std.mem.endsWith(u8, value, " GMT")) return null;
    const epoch = std.time.epoch;
    const day = std.fmt.parseInt(u8, value[5..7], 10) catch return null;
    const year = std.fmt.parseInt(u16, value[12..16], 10) catch return null;
    const hours = std.fmt.parseInt(u8, value[17..19], 10) catch return null;
    const minutes = std.fmt.parseInt(u8, value[20..22], 10) catch return null;
    const seconds = std.fmt.parseInt(u8, value[23..25], 10) catch return null;
    if (year < 1970) return 0;
    var days: i64 = @as(i64, day) - 1;
    for (1970..year) |y| days += epoch.getDaysInYear(@intCast(y));
    for (std.meta.tags(epoch.Month)) |month| {
        if (std.ascii.eqlIgnoreCase(@tagName(month), value[8..11])) break;
        days += epoch.getDaysInMonth(year, month);
    } else return null;
    const stamp = ((days * 24 + hours) * 60 + minutes) * 60 + seconds;
    return @intCast(std.math.clamp(stamp * 1000 - now_ms, 0, max_delay_ms));
}

test "provider retry honors seconds and HTTP dates within a finite wait" {
    try std.testing.expectEqual(2000, retryAfter("2", 0).?);
    try std.testing.expectEqual(1000, retryAfter("Sun, 06 Nov 1994 08:49:37 GMT", 784111776000).?);
    try std.testing.expectEqual(max_delay_ms, retryAfter("999", 0).?);
    try std.testing.expectEqual(null, retryAfter("bad", 0));
    try std.testing.expect(status(429) and status(503) and !status(401));
    try std.testing.expect(network(error.ReadFailed) and !network(error.InvalidKey));
}

test "provider retry resets visible output before waiting and allows interruption" {
    const Handler = struct {
        fn interrupt(ctx: ?*anyopaque, notice: []const u8) void {
            const token: *llm.Cancel = @ptrCast(@alignCast(ctx.?));
            std.testing.expect(std.mem.find(u8, notice, "9000 ms") != null) catch unreachable;
            token.trigger();
        }
    };
    var attempt: Attempt = .{};
    attempt.headers(try std.http.Client.Response.Head.parse("HTTP/1.1 429 Too Many Requests\r\nRetry-After: 9\r\n\r\n"), std.testing.io);
    var cancel = llm.Cancel.init(std.testing.io);
    try std.testing.expectError(error.Cancelled, attempt.wait(0, .{ .ctx = &cancel, .on_retry = Handler.interrupt }, &cancel));
}
