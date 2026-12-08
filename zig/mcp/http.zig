const std = @import("std");
const frames = @import("../protocol/frames.zig");
const SseReader = @import("../llm/sse.zig");
const shell = @import("../ptc/shell.zig");
const TaskGroup = @import("../util/tasks.zig").TaskGroup;
const jsonrpc = @import("jsonrpc.zig");

const Allocator = std.mem.Allocator;

pub const MAX_HTTP_BODY_BYTES = 8 * 1024 * 1024 + 64 * 1024;

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const MessageCallback = struct {
    ctx: ?*anyopaque = null,
    on_message: *const fn (ctx: ?*anyopaque, json_text: []const u8) void,
};

pub const PostOutcome = enum { responded, accepted_empty };

pub const HttpTransport = struct {
    allocator: Allocator,
    io: std.Io,
    tasks: *TaskGroup,
    url: []u8,
    headers: []Header,
    mutex: std.Io.Mutex = .init,
    session_id: ?[]u8 = null,
    protocol_version: []u8,
    last_error: ?[]u8 = null,

    pub fn init(
        allocator: Allocator,
        io: std.Io,
        tasks: *TaskGroup,
        url: []const u8,
        headers_in: []const Header,
    ) !*HttpTransport {
        const self = try allocator.create(HttpTransport);
        errdefer allocator.destroy(self);
        const url_dup = try allocator.dupe(u8, url);
        errdefer allocator.free(url_dup);
        const ver_dup = try allocator.dupe(u8, "2025-03-26");
        errdefer allocator.free(ver_dup);

        const hdrs = try allocator.alloc(Header, headers_in.len);
        var copied: usize = 0;
        errdefer {
            for (hdrs[0..copied]) |h| {
                allocator.free(h.name);
                allocator.free(h.value);
            }
            allocator.free(hdrs);
        }
        for (headers_in, 0..) |h, i| {
            const n = try allocator.dupe(u8, h.name);
            errdefer allocator.free(n);
            const v = try allocator.dupe(u8, h.value);
            hdrs[i] = .{ .name = n, .value = v };
            copied = i + 1;
        }

        self.* = .{
            .allocator = allocator,
            .io = io,
            .tasks = tasks,
            .url = url_dup,
            .headers = hdrs,
            .protocol_version = ver_dup,
        };
        return self;
    }

    pub fn deinit(self: *HttpTransport) void {
        self.allocator.free(self.url);
        if (self.session_id) |sid| self.allocator.free(sid);
        if (self.last_error) |msg| self.allocator.free(msg);
        self.allocator.free(self.protocol_version);
        for (self.headers) |h| {
            self.allocator.free(h.name);
            self.allocator.free(h.value);
        }
        self.allocator.free(self.headers);
        self.allocator.destroy(self);
    }

    pub fn setProtocolVersion(self: *HttpTransport, ver: []const u8) void {
        const dup = self.allocator.dupe(u8, ver) catch return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.allocator.free(self.protocol_version);
        self.protocol_version = dup;
    }

    fn getSessionIdDup(self: *HttpTransport) ?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.session_id) |sid| return self.allocator.dupe(u8, sid) catch null;
        return null;
    }

    fn setSessionId(self: *HttpTransport, sid: []const u8) void {
        const dup = self.allocator.dupe(u8, sid) catch return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.session_id) |old| self.allocator.free(old);
        self.session_id = dup;
    }

    fn clearSessionId(self: *HttpTransport) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.session_id) |old| {
            self.allocator.free(old);
            self.session_id = null;
        }
    }

    pub fn lastErrorDup(self: *HttpTransport) ?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.last_error) |msg| return self.allocator.dupe(u8, msg) catch null;
        return null;
    }

    fn setLastError(self: *HttpTransport, msg: ?[]const u8) void {
        const dup = if (msg) |m| (self.allocator.dupe(u8, m) catch null) else null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.last_error) |old| self.allocator.free(old);
        self.last_error = dup;
    }

    fn getVersionDup(self: *HttpTransport) []u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.allocator.dupe(u8, self.protocol_version) catch @constCast("2025-03-26");
    }

    const WatchCtx = struct {
        io: std.Io,
        fd: std.posix.fd_t,
        timeout_ms: u64,
        cancel_token: ?*shell.CancelToken,
        done: std.Io.Event = .unset,
        aborted_by_cancel: std.atomic.Value(bool) = .init(false),
        aborted_by_timeout: std.atomic.Value(bool) = .init(false),

        fn run(self: *WatchCtx) void {
            const start = std.Io.Clock.awake.now(self.io);
            while (true) {
                if (self.done.isSet()) return;
                if (self.cancel_token) |tok| {
                    if (tok.isCancelled()) {
                        self.aborted_by_cancel.store(true, .release);
                        _ = std.c.shutdown(self.fd, 2);
                        return;
                    }
                }
                const elapsed: u64 = @intCast(@max(start.durationTo(std.Io.Clock.awake.now(self.io)).toMilliseconds(), 0));
                if (elapsed >= self.timeout_ms) {
                    self.aborted_by_timeout.store(true, .release);
                    _ = std.c.shutdown(self.fd, 2);
                    return;
                }
                const slice: i64 = @intCast(@min(25, self.timeout_ms - elapsed));
                self.done.waitTimeout(self.io, .{ .duration = .{ .raw = .fromMilliseconds(slice), .clock = .awake } }) catch {};
                if (self.done.isSet()) return;
            }
        }
    };

    /// Sends one JSON-RPC payload via Streamable HTTP POST.
    /// Any server-initiated JSON-RPC messages (SSE events or JSON response) are
    /// fed to `cb`; for direct `application/json` responses this feeds the body
    /// to `cb` too so `PendingTable` and server requests/notifications share one path.
    pub fn post(
        self: *HttpTransport,
        payload: []const u8,
        timeout_ms: u64,
        cancel_token: ?*shell.CancelToken,
        cb: MessageCallback,
    ) !PostOutcome {
        self.setLastError(null);
        const a = self.allocator;
        var http_client: std.http.Client = .{ .allocator = a, .io = self.io };
        defer http_client.deinit();

        const sid = self.getSessionIdDup();
        defer if (sid) |s| a.free(s);
        const ver = self.getVersionDup();
        defer a.free(ver);

        var auth_override: ?[]const u8 = null;
        var extra: std.ArrayList(std.http.Header) = .empty;
        defer extra.deinit(a);
        try extra.append(a, .{ .name = "Accept", .value = "application/json, text/event-stream" });
        try extra.append(a, .{ .name = "MCP-Protocol-Version", .value = ver });
        if (sid) |s| try extra.append(a, .{ .name = "Mcp-Session-Id", .value = s });
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                auth_override = h.value;
            } else if (std.ascii.eqlIgnoreCase(h.name, "content-type") or
                std.ascii.eqlIgnoreCase(h.name, "accept") or
                std.ascii.eqlIgnoreCase(h.name, "mcp-session-id") or
                std.ascii.eqlIgnoreCase(h.name, "mcp-protocol-version"))
            {
                continue;
            } else {
                try extra.append(a, .{ .name = h.name, .value = h.value });
            }
        }

        const uri = try std.Uri.parse(self.url);
        var request = try http_client.request(.POST, uri, .{
            .headers = .{
                .authorization = if (auth_override) |au| .{ .override = au } else .default,
                .content_type = .{ .override = "application/json" },
            },
            .extra_headers = extra.items,
            .keep_alive = false,
        });
        defer request.deinit();

        var watch: ?*WatchCtx = null;
        var watch_thread: ?std.Thread = null;
        if (request.connection) |conn| {
            const w = try a.create(WatchCtx);
            w.* = .{
                .io = self.io,
                .fd = conn.stream_reader.stream.socket.handle,
                .timeout_ms = timeout_ms,
                .cancel_token = cancel_token,
            };
            watch = w;
            watch_thread = std.Thread.spawn(.{}, WatchCtx.run, .{w}) catch null;
        }
        defer {
            if (watch) |w| {
                w.done.set(self.io);
                if (watch_thread) |th| th.join();
                a.destroy(w);
            }
        }

        request.transfer_encoding = .{ .content_length = payload.len };
        var body_w = request.sendBodyUnflushed(&.{}) catch |err| return mapAbort(watch, err);
        body_w.writer.writeAll(payload) catch |err| return mapAbort(watch, err);
        body_w.end() catch |err| return mapAbort(watch, err);
        request.connection.?.flush() catch |err| return mapAbort(watch, err);

        var redirect_buf: [4096]u8 = undefined;
        var resp = request.receiveHead(&redirect_buf) catch |err| return mapAbort(watch, err);

        var content_type: []const u8 = "";
        var hit = resp.head.iterateHeaders();
        while (hit.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "mcp-session-id")) {
                if (h.value.len > 0) self.setSessionId(h.value);
            } else if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
                content_type = h.value;
            }
        }

        var transfer_buf: [16 * 1024]u8 = undefined;
        // `std.http.Client` advertises `accept-encoding: gzip, deflate` by
        // default, so the body may arrive compressed: decode it by the declared
        // content-encoding instead of handing raw deflate bytes to the JSON/SSE
        // parsers. Identity needs no buffer.
        const encoding = resp.head.content_encoding;
        const decompress_buf = try a.alloc(u8, encoding.minBufferCapacity());
        defer a.free(decompress_buf);
        var decompress: std.http.Decompress = undefined;
        const body_reader = resp.readerDecompressing(&transfer_buf, &decompress, decompress_buf);

        const status = @backingInt(resp.head.status);
        if (status == 404 and sid != null) {
            self.clearSessionId();
            return error.InvalidSession;
        }
        if (status == 202 or status == 204) return .accepted_empty;
        if (status < 200 or status >= 300) {
            const err_body = body_reader.allocRemaining(a, .limited(64 * 1024)) catch try a.dupe(u8, "");
            defer a.free(err_body);
            if (watch) |w| {
                if (w.aborted_by_cancel.load(.acquire)) return error.Cancelled;
                if (w.aborted_by_timeout.load(.acquire)) return error.TimedOut;
            }
            const snippet = std.mem.trim(u8, err_body[0..@min(err_body.len, 240)], " \r\n\t");
            std.log.warn("MCP HTTP {d}: {s}", .{ status, snippet });
            const msg = if (snippet.len > 0)
                std.fmt.allocPrint(a, "HTTP {d}: {s}", .{ status, snippet }) catch null
            else
                std.fmt.allocPrint(a, "HTTP {d}", .{status}) catch null;
            if (msg) |m| {
                defer a.free(m);
                self.setLastError(m);
            }
            return error.HttpError;
        }

        if (containsIgnoreCase(content_type, "text/event-stream")) {
            var sse = SseReader.init(a, body_reader);
            defer sse.deinit();
            while (true) {
                const ev = (sse.next() catch |err| return mapAbort(watch, err)) orelse break;
                if (std.mem.eql(u8, ev.data, "[DONE]")) break;
                const trimmed = std.mem.trim(u8, ev.data, " \r\n\t");
                if (trimmed.len > 0) cb.on_message(cb.ctx, trimmed);
            }
        } else {
            const body = body_reader.allocRemaining(a, .limited(MAX_HTTP_BODY_BYTES)) catch |err| return mapAbort(watch, err);
            defer a.free(body);
            const trimmed = std.mem.trim(u8, body, " \r\n\t");
            if (trimmed.len > 0) cb.on_message(cb.ctx, trimmed);
        }
        if (watch) |w| {
            if (w.aborted_by_cancel.load(.acquire)) return error.Cancelled;
            if (w.aborted_by_timeout.load(.acquire)) return error.TimedOut;
        }
        return .responded;
    }

    fn mapAbort(watch: ?*WatchCtx, err: anyerror) anyerror {
        if (watch) |w| {
            if (w.aborted_by_cancel.load(.acquire)) return error.Cancelled;
            if (w.aborted_by_timeout.load(.acquire)) return error.TimedOut;
        }
        return err;
    }

    /// Best-effort DELETE on shutdown per MCP Streamable HTTP spec (§4.3).
    pub fn closeSession(self: *HttpTransport) void {
        const sid = self.getSessionIdDup() orelse return;
        defer self.allocator.free(sid);
        var http_client: std.http.Client = .{ .allocator = self.allocator, .io = self.io };
        defer http_client.deinit();
        const uri = std.Uri.parse(self.url) catch return;

        var extra: std.ArrayList(std.http.Header) = .empty;
        defer extra.deinit(self.allocator);
        extra.append(self.allocator, .{ .name = "Mcp-Session-Id", .value = sid }) catch return;
        var auth_override: ?[]const u8 = null;
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                auth_override = h.value;
            } else if (!std.ascii.eqlIgnoreCase(h.name, "mcp-session-id")) {
                extra.append(self.allocator, .{ .name = h.name, .value = h.value }) catch {};
            }
        }
        var request = http_client.request(.DELETE, uri, .{
            .headers = .{
                .authorization = if (auth_override) |au| .{ .override = au } else .default,
            },
            .extra_headers = extra.items,
            .keep_alive = false,
        }) catch return;
        defer request.deinit();
        var rbuf: [1024]u8 = undefined;
        _ = request.receiveHead(&rbuf) catch {};
    }
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}
