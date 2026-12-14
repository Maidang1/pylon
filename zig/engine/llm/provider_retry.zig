const std = @import("std");
const frames = @import("../../core/protocol/frames.zig");
const llm = @import("responses.zig");

pub const attempts = 3;
pub const max_delay_ms = 10_000;

// Some gateways echo the Authorization header in an error body.
pub fn redact(message: []u8, key: []const u8) void {
    if (key.len == 0) return;
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, message, start, key)) |at| {
        start = at + key.len;
        @memset(message[at..start], '*');
    }
}

pub const Attempt = struct {
    /// A terminal provider error may still carry billable usage.
    reported: ?llm.Meter = null,
    transient: bool = false,
    tool_seen: bool = false,
    http_status: ?u16 = null,
    /// Preserve the server delay for quota parking. Only the local wait is capped.
    after_ms: ?u32 = null,

    pub fn headers(self: *Attempt, head: std.http.Client.Response.Head, io: std.Io) void {
        self.http_status = @backingInt(head.status);
        var it = head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) {
                self.after_ms = retryAfter(h.value, std.Io.Clock.real.now(io).toMilliseconds());
            } else if (std.ascii.eqlIgnoreCase(h.name, "retry-after-ms")) {
                self.after_ms = delayNumber(h.value, 1) orelse continue;
                return;
            }
        }
    }

    pub fn quotaReset(self: Attempt) ?u32 {
        const delay = self.after_ms orelse return null;
        return if (self.http_status == 429 and !self.tool_seen and delay > max_delay_ms) delay else null;
    }

    pub fn classifyFailure(self: *Attempt, message: []const u8) void {
        if (self.http_status == 404) {
            self.transient = std.ascii.findIgnoreCase(message, "no endpoints found that support tool use") == null;
        }
        // Hand overflow back to the context-compaction path. Repeating this
        // exact request does not make it fit the same model.
        for ([_][]const u8{ "context_length_exceeded", "model_context_window_exceeded", "prompt is too long", "exceeds the context window" }) |marker| {
            if (std.ascii.findIgnoreCase(message, marker) != null) {
                self.transient = false;
                return;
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

    pub fn quick(self: Attempt, n: usize) Wait {
        return .{
            .ms = @min(max_delay_ms, self.after_ms orelse if (n == 0) @as(u32, 250) else 500),
            .number = n + 2,
            .limit = attempts,
        };
    }
};

pub const Wait = struct {
    ms: u32,
    number: usize,
    limit: usize,

    pub fn run(self: Wait, hooks: llm.Hooks, cancel: *llm.Cancel) !void {
        if (cancel.isSet()) return error.Cancelled;
        if (hooks.on_retry) |cb| {
            var buf: [128]u8 = undefined;
            cb(hooks.ctx, try std.fmt.bufPrint(&buf, "Retrying model request ({d}/{d}) in {d} ms.", .{ self.number, self.limit, self.ms }));
        }
        var ms = self.ms;
        while (true) {
            if (cancel.isSet()) return error.Cancelled;
            if (ms == 0) break;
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

// Gateways can send fractional seconds or milliseconds.
fn delayNumber(raw: []const u8, scale: f64) ?u32 {
    const n = std.fmt.parseFloat(f64, std.mem.trim(u8, raw, " \t")) catch return null;
    if (!std.math.isFinite(n) or n < 0) return null;
    return @intFromFloat(@min(n * scale, std.math.maxInt(u32)));
}

fn retryAfter(raw: []const u8, now_ms: i64) ?u32 {
    const value = std.mem.trim(u8, raw, " \t");
    if (delayNumber(value, 1000)) |ms| return ms;
    if (value.len != 29 or !std.mem.endsWith(u8, value, " GMT")) return null;
    const epoch = std.time.epoch;
    const day = std.fmt.parseInt(u8, value[5..7], 10) catch return null;
    const year = std.fmt.parseInt(u16, value[12..16], 10) catch return null;
    const hours = std.fmt.parseInt(u8, value[17..19], 10) catch return null;
    const minutes = std.fmt.parseInt(u8, value[20..22], 10) catch return null;
    const seconds = std.fmt.parseInt(u8, value[23..25], 10) catch return null;
    if (day < 1 or day > 31 or hours > 23 or minutes > 59 or seconds > 59) return null;
    if (year < 1970) return 0;
    var days: i64 = @as(i64, day) - 1;
    for (1970..year) |y| days += epoch.getDaysInYear(@intCast(y));
    for (std.meta.tags(epoch.Month)) |month| {
        if (std.ascii.eqlIgnoreCase(@tagName(month), value[8..11])) break;
        days += epoch.getDaysInMonth(year, month);
    } else return null;
    const stamp = ((days * 24 + hours) * 60 + minutes) * 60 + seconds;
    return @intCast(std.math.clamp(stamp * 1000 - now_ms, 0, std.math.maxInt(u32)));
}

test "provider retry preserves raw server delays and bounds local quick waits" {
    try std.testing.expectEqual(2000, retryAfter("2", 0).?);
    try std.testing.expectEqual(1000, retryAfter("Sun, 06 Nov 1994 08:49:37 GMT", 784111776000).?);
    try std.testing.expectEqual(999000, retryAfter("999", 0).?);
    try std.testing.expectEqual(12500, retryAfter("12.5", 0).?);
    try std.testing.expectEqual(17000, retryAfter("Sun, 06 Nov 1994 08:49:37 GMT", 784111760000).?);
    try std.testing.expectEqual(null, retryAfter("-1", 0));
    try std.testing.expectEqual(null, retryAfter("nan", 0));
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
    try std.testing.expectError(error.Cancelled, attempt.quick(0).run(.{ .ctx = &cancel, .on_retry = Handler.interrupt }, &cancel));
}

test "provider retry parks only over-limit HTTP 429 and prefers retry-after-ms" {
    var a: Attempt = .{};
    a.headers(try std.http.Client.Response.Head.parse("HTTP/1.1 429 Too Many Requests\r\nRetry-After-Ms: 12345\r\nRetry-After: 1\r\n\r\n"), std.testing.io);
    try std.testing.expectEqual(12345, a.quotaReset().?);
    try std.testing.expectEqual(max_delay_ms, a.quick(0).ms);
    a.tool_seen = true;
    try std.testing.expectEqual(null, a.quotaReset());
    a.tool_seen = false;
    a.http_status = 503;
    try std.testing.expectEqual(null, a.quotaReset());
    a.http_status = 429;
    a.after_ms = 10000;
    try std.testing.expectEqual(null, a.quotaReset());
}

test "provider retry distinguishes routing misses, unsupported tools and context overflow" {
    var a: Attempt = .{ .http_status = 404 };
    a.classifyFailure("No endpoints found that support tool use.");
    try std.testing.expect(!a.transient);
    a.classifyFailure("model route not found");
    try std.testing.expect(a.transient);
    a.http_status = 503;
    a.classifyFailure("context_length_exceeded");
    try std.testing.expect(!a.transient);
}

test {
    _ = @import("failover.zig");
    _ = @import("chat_completions.zig");
}
