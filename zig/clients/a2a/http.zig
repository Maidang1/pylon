const std = @import("std");
const core = @import("../shared/client.zig");
const config = @import("config.zig");
const wire = @import("protocol.zig");
const tasks = @import("tasks.zig");
const Server = @import("server.zig").Server;
const Request = std.http.Server.Request;
const S = []const u8;
const eq = core.eq;
const same = std.ascii.eqlIgnoreCase;
const limit = 4 * 1024 * 1024;

pub fn loopback(ip: std.Io.net.IpAddress) bool {
    return switch (ip) {
        .ip4 => |v| v.bytes[0] == 127,
        .ip6 => |v| v.eql(.loopback(v.port)),
    };
}

fn localHost(host: S) bool {
    if (same(host, "localhost")) return true;
    if (std.ascii.startsWithIgnoreCase(host, "localhost:")) {
        if (host.len == 10) return false;
        for (host[10..]) |c| if (!std.ascii.isDigit(c)) return false;
        return true;
    }
    return loopback(std.Io.net.IpAddress.parseLiteral(host) catch return false);
}

fn plain(req: *Request, status: std.http.Status, value: S) !void {
    const mime = std.http.Header{ .name = "Content-Type", .value = "text/plain" };
    try req.respond(value, .{
        .keep_alive = false,
        .status = status,
        .extra_headers = if (status == .unauthorized) &.{ mime, .{ .name = "WWW-Authenticate", .value = "Bearer" } } else &.{mime},
    });
}

fn json(req: *Request, value: S) !void {
    try req.respond(value, .{ .keep_alive = false, .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }} });
}

fn sendCard(req: *Request, a: std.mem.Allocator, url: S, version: S, cached: S) !void {
    const body = try wire.card(a, url, version);
    const hash = config.digest(body);
    const tag = try std.fmt.allocPrint(a, "\"{s}\"", .{std.fmt.bytesToHex(hash[0..8].*, .lower)});
    const headers = [_]std.http.Header{
        .{ .name = "ETag", .value = tag },
        .{ .name = "Vary", .value = "Host" },
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Cache-Control", .value = "max-age=300" },
    };
    if (eq(cached, tag)) return req.respond("", .{ .status = .not_modified, .keep_alive = false, .extra_headers = headers[0..2] });
    try req.respond(body, .{ .keep_alive = false, .extra_headers = &headers });
}

fn sendLine(body: *std.http.BodyWriter, frame: S) !void {
    try body.writer.print("data: {s}\n\n", .{frame});
    try body.writer.flush();
    try body.flush();
}

fn sse(req: *Request, r: wire.Request, stream: *tasks.Stream) !void {
    defer stream.close();
    var buffer: [4096]u8 = undefined;
    var body = try req.respondStreaming(&buffer, .{ .respond_options = .{
        .keep_alive = false,
        .transfer_encoding = .none,
        .extra_headers = &.{ .{ .name = "Content-Type", .value = "text/event-stream" }, .{ .name = "Cache-Control", .value = "no-cache" } },
    } });
    try sendLine(&body, stream.first);
    while (stream.next()) |next| {
        const frame = next orelse break;
        defer tasks.gpa.free(frame);
        try sendLine(&body, frame);
    } else |err| switch (err) {
        error.StreamLag => try sendLine(&body, try r.err(-32603, "the stream fell behind and was closed; read the task with GetTask")),
        else => return err,
    }
    try body.end();
}

pub const Gate = struct {
    server: *Server,
    clients: config.Clients,
    local: bool,
    public_url: ?S,

    fn publicHost(self: *const Gate, host: S) bool {
        const url = self.public_url orelse return false;
        const tail = url[(std.mem.indexOf(u8, url, "://") orelse return false) + 3 ..];
        return same(host, tail[0 .. std.mem.indexOfAny(u8, tail, "/?#") orelse tail.len]);
    }

    pub fn handle(self: *const Gate, stream: std.Io.net.Stream) void {
        const io = self.server.ctx.io;
        defer stream.close(io);
        var arena = std.heap.ArenaAllocator.init(tasks.gpa);
        defer arena.deinit();
        var read_buf: [32 * 1024]u8 = undefined;
        var write_buf: [8192]u8 = undefined;
        var reader = stream.reader(io, &read_buf);
        var writer = stream.writer(io, &write_buf);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var req = http.receiveHead() catch return;
        self.route(&req, arena.allocator()) catch |err| switch (err) {
            error.WriteFailed, error.ReadFailed, error.Canceled => {},
            else => std.log.warn("a2a: request failed: {s}", .{@errorName(err)}),
        };
    }

    fn route(self: *const Gate, req: *Request, a: std.mem.Allocator) !void {
        var host: ?S = null;
        var auth: S = "";
        var mime: S = "";
        var version: S = "";
        var cached: S = "";
        var it = req.iterateHeaders();
        while (it.next()) |h| {
            if (same(h.name, "origin")) return plain(req, .forbidden, "forbidden");
            if (same(h.name, "host")) {
                if (host != null) return plain(req, .forbidden, "forbidden");
                host = h.value;
            }
            if (same(h.name, "authorization")) auth = h.value;
            if (same(h.name, "content-type")) mime = h.value;
            if (same(h.name, "a2a-version")) version = h.value;
            if (same(h.name, "if-none-match")) cached = h.value;
        }
        if (self.local and !localHost(host orelse "") and !self.publicHost(host orelse "")) return plain(req, .forbidden, "forbidden");
        var target = std.mem.splitScalar(u8, req.head.target, '?');
        const path = target.first();
        if (req.head.method == .GET and eq(path, "/.well-known/agent-card.json")) {
            const url = self.public_url orelse try std.fmt.allocPrint(a, "http://{s}/", .{host orelse ""});
            return sendCard(req, a, url, self.server.ctx.version, cached);
        }
        const client = self.clients.authenticate(auth) orelse return plain(req, .unauthorized, "unauthorized");
        if (req.head.method != .POST or !eq(path, "/")) return plain(req, .not_found, "not found");
        if (version.len == 0) {
            var pairs = std.mem.splitScalar(u8, target.rest(), '&');
            while (pairs.next()) |pair| if (std.mem.startsWith(u8, pair, "A2A-Version=")) {
                version = pair["A2A-Version=".len..];
                break;
            };
        }
        // Reading the body invalidates the head slices.
        const valid_version = eq(version, "1.0") or std.mem.startsWith(u8, version, "1.0.");
        const valid_type = wire.mediaType(mime, "application/json");
        if ((req.head.content_length orelse 0) > limit) return plain(req, .payload_too_large, "request body too large");
        var buffer: [8192]u8 = undefined;
        const reader = try req.readerExpectContinue(&buffer);
        const raw = reader.allocRemaining(a, .limited(limit)) catch |err| switch (err) {
            error.StreamTooLong => return plain(req, .payload_too_large, "request body too large"),
            else => return err,
        };
        const unknown: wire.Request = .{ .a = a };
        const body = std.json.parseFromSliceLeaky(core.Value, a, raw, .{ .duplicate_field_behavior = .use_last }) catch
            return json(req, try unknown.err(-32700, "Invalid JSON payload"));
        const r = wire.Request.parse(a, body) orelse return json(req, try unknown.err(-32600, "Invalid Request"));
        if (!valid_type) return json(req, try r.problem(.CONTENT_TYPE_NOT_SUPPORTED, .{ .supported = "application/json" }));
        if (!valid_version) return json(req, try r.problem(.VERSION_NOT_SUPPORTED, .{ .supported = "1.0" }));
        var stream: ?*tasks.Stream = null;
        const result = self.server.dispatch(client, r, &stream) catch |err| switch (err) {
            error.Canceled => return err,
            else => return json(req, try r.err(-32603, @errorName(err))),
        };
        if (stream) |sub| return sse(req, r, sub);
        try json(req, result);
    }
};

test "A2A Host gate accepts only loopback authorities" {
    for ([_]S{ "Localhost:7800", "127.1.1.1", "[::1]", "[::1]:0" }) |host| try std.testing.expect(localHost(host));
    for ([_]S{ "", "localhost:", "127.0.0.1.example", "localhost:80@evil", "[::1]@other", "0.0.0.0", "192.168.0.1" }) |host| try std.testing.expect(!localHost(host));
}
