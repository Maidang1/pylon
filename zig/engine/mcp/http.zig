const std = @import("std");
const SseReader = @import("../../core/sse.zig");
const oauth = @import("oauth.zig");
const process = @import("../../core/process.zig");
const TaskGroup = @import("../../core/tasks.zig").TaskGroup;

comptime {
    _ = oauth; // Include cache tests in the daemon test root.
}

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
    closed: *const std.atomic.Value(bool),
    headers: []Header,
    oauth_cache: ?oauth.Cache = null,
    oauth_required: bool,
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
        oauth_path: ?[]const u8,
        oauth_required: bool,
        closed: *const std.atomic.Value(bool),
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
            .closed = closed,
            .headers = hdrs,
            .oauth_cache = if (oauth_path) |path| try oauth.Cache.init(allocator, io, path, url_dup) else null,
            .oauth_required = oauth_required,
            .protocol_version = ver_dup,
        };
        return self;
    }

    pub fn deinit(self: *HttpTransport) void {
        self.allocator.free(self.url);
        if (self.oauth_cache) |*cache| cache.deinit();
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
        if (ver.len == 0 or ver.len > 64) return;
        for (ver) |ch| if (ch < 0x21 or ch > 0x7e) return;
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

    fn getVersionDup(self: *HttpTransport) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.allocator.dupe(u8, self.protocol_version);
    }

    pub fn post(self: *HttpTransport, payload: []const u8, timeout_ms: u64, token: ?*process.CancelToken, cb: MessageCallback, sent: ?*bool) !PostOutcome {
        self.setLastError(null);
        return self.exchange(.POST, payload, timeout_ms, token, cb, sent, .refresh);
    }

    /// Protocol replies and cancellation notices may use a near-expiry grant.
    pub fn postBestEffort(self: *HttpTransport, payload: []const u8, timeout_ms: u64, cb: MessageCallback) void {
        _ = self.exchange(.POST, payload, timeout_ms, null, cb, null, .existing) catch {};
    }

    /// Best-effort shutdown uses an unexpired grant and never initiates a refresh.
    pub fn closeSession(self: *HttpTransport) void {
        _ = self.exchange(.DELETE, "", 2000, null, null, null, .existing) catch {};
    }

    fn exchange(self: *HttpTransport, method: std.http.Method, payload: []const u8, timeout_ms: u64, token: ?*process.CancelToken, cb: ?MessageCallback, sent: ?*bool, credentials: enum { refresh, existing }) !PostOutcome {
        const budget = oauth.Budget.init(self.io, timeout_ms, token, if (method == .DELETE) null else self.closed);
        const a = self.allocator;
        const sid = self.getSessionIdDup();
        defer if (sid) |id| a.free(id);
        if (method == .DELETE and sid == null) return .accepted_empty;

        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const refresh_budget = if (credentials == .refresh) budget else null;
        var grant = try self.authorization(arena.allocator(), refresh_budget, null);
        // Legacy registrations may connect anonymously. Explicit OAuth must
        // never send an unauthenticated request, including after logout.
        if (self.oauth_required and grant == null) {
            self.setLastError("OAuth login required. Run 'pylon-agent mcp login <name>' and reconnect.");
            return error.OAuthLoginRequired;
        }
        var may_retry = credentials == .refresh and grant != null and !grant.?.is_static;
        while (true) {
            const header = if (grant) |g| g.header else null;
            return self.sendWithinBudget(method, payload, sid, header, cb, sent, budget, may_retry) catch |err| {
                if (err != error.RetryUnauthorized) return err;
                // The server rejected this POST. Only the replay can now need a
                // cancellation notification. Keep its payload, id and deadline.
                if (sent) |flag| flag.* = false;
                grant = try self.authorization(arena.allocator(), budget, grant.?.revision);
                if (grant == null) {
                    self.setLastError("HTTP 401: MCP OAuth credentials were removed or replaced.");
                    return error.HttpError;
                }
                may_retry = false;
                continue;
            };
        }
    }

    fn authorization(self: *HttpTransport, a: Allocator, budget: ?oauth.Budget, rejected: ?oauth.Revision) !?oauth.Authorization {
        const cache = if (self.oauth_cache) |*c| c else return null;
        return cache.authorization(a, budget, rejected) catch |err| {
            if (budget == null) return err;
            switch (err) {
                error.TimedOut => return error.OAuthRefreshTimedOut,
                error.Cancelled => return error.OAuthRefreshCancelled,
                error.ClientClosed => return err,
                else => self.setLastError("MCP OAuth credentials need attention. Run pylon-agent mcp login again."),
            }
            return err;
        };
    }

    fn sendWithinBudget(self: *HttpTransport, method: std.http.Method, payload: []const u8, sid: ?[]const u8, header: ?[]const u8, cb: ?MessageCallback, sent: ?*bool, budget: oauth.Budget, may_retry: bool) !PostOutcome {
        _ = try budget.remaining(self.io);
        var done: std.Io.Event = .unset;
        var future = try self.io.concurrent(send, .{ self, method, payload, sid, header, cb, sent, may_retry, &done });
        defer _ = future.cancel(self.io) catch {};
        try budget.wait(self.io, &done);
        return future.await(self.io);
    }

    fn send(self: *HttpTransport, method: std.http.Method, payload: []const u8, sid: ?[]const u8, grant: ?[]const u8, cb: ?MessageCallback, sent: ?*bool, may_retry: bool, done: *std.Io.Event) !PostOutcome {
        defer done.set(self.io);
        const a = self.allocator;
        var http_client: std.http.Client = .{ .allocator = a, .io = self.io };
        defer http_client.deinit();
        const ver = try self.getVersionDup();
        defer a.free(ver);
        var auth_override = grant;
        var extra: std.ArrayList(std.http.Header) = .empty;
        defer extra.deinit(a);
        try extra.append(a, .{ .name = "Accept", .value = "application/json, text/event-stream" });
        try extra.append(a, .{ .name = "MCP-Protocol-Version", .value = ver });
        if (sid) |s| try extra.append(a, .{ .name = "Mcp-Session-Id", .value = s });
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                if (auth_override == null) auth_override = h.value;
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
        var request = try http_client.request(method, uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{
                .authorization = if (auth_override) |au| .{ .override = au } else .default,
                .content_type = if (method == .POST) .{ .override = "application/json" } else .omit,
            },
            .extra_headers = extra.items,
            .keep_alive = false,
        });
        defer request.deinit();

        if (method == .DELETE) {
            try request.sendBodiless();
            var rbuf: [1024]u8 = undefined;
            _ = try request.receiveHead(&rbuf);
            return .accepted_empty;
        }

        request.transfer_encoding = .{ .content_length = payload.len };
        var body_w = try request.sendBodyUnflushed(&.{});
        try body_w.writer.writeAll(payload);
        try body_w.end();
        try request.connection.?.flush();
        if (sent) |flag| flag.* = true;

        var redirect_buf: [4096]u8 = undefined;
        var resp = try request.receiveHead(&redirect_buf);

        const status = @backingInt(resp.head.status);
        if (status == 401 and may_retry) return error.RetryUnauthorized;

        var content_type: []const u8 = "";
        var hit = resp.head.iterateHeaders();
        while (hit.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "mcp-session-id")) {
                if (status >= 200 and status < 300 and h.value.len > 0) self.setSessionId(h.value);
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

        if (status == 404 and sid != null) {
            self.clearSessionId();
            return error.InvalidSession;
        }
        if (status == 202 or status == 204) return .accepted_empty;
        if (status < 200 or status >= 300) {
            // Error pages can echo Authorization and other private headers.
            const msg = std.fmt.allocPrint(a, "HTTP {d}", .{status}) catch null;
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
                const ev = (try sse.next()) orelse break;
                if (std.mem.eql(u8, ev.data, "[DONE]")) break;
                const trimmed = std.mem.trim(u8, ev.data, " \r\n\t");
                if (trimmed.len > 0) cb.?.on_message(cb.?.ctx, trimmed);
            }
        } else {
            const body = try body_reader.allocRemaining(a, .limited(MAX_HTTP_BODY_BYTES));
            defer a.free(body);
            const trimmed = std.mem.trim(u8, body, " \r\n\t");
            if (trimmed.len > 0) cb.?.on_message(cb.?.ctx, trimmed);
        }
        return .responded;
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

test "HttpTransport.setProtocolVersion rejects CRLF, whitespace and control bytes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tg = TaskGroup.init(io);
    const closed = std.atomic.Value(bool).init(false);
    const t = try HttpTransport.init(a, io, &tg, "https://mcp.example.test/rpc", &.{}, null, false, &closed);
    defer t.deinit();
    t.setProtocolVersion("2025-03-26\r\nX-Injected: 1");
    const v1 = try t.getVersionDup();
    defer a.free(v1);
    try std.testing.expectEqualStrings("2025-03-26", v1);
    t.setProtocolVersion("2025 06 18");
    const v2 = try t.getVersionDup();
    defer a.free(v2);
    try std.testing.expectEqualStrings("2025-03-26", v2);
    t.setProtocolVersion("2025-06-18");
    const v3 = try t.getVersionDup();
    defer a.free(v3);
    try std.testing.expectEqualStrings("2025-06-18", v3);
}
