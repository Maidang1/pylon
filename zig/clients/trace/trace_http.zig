//! HTTP routing and embedded assets for the loopback-only trace viewer.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Response = struct {
    status: std.http.Status = .ok,
    content_type: []const u8 = "application/json; charset=utf-8",
    body: []const u8,
};
pub const Session = struct { id: []const u8, leaf: ?i64 };
pub const Route = union(enum) { response: Response, sessions, session: Session };

pub fn json(allocator: Allocator, value: anytype, status: std.http.Status) !Response {
    return .{ .status = status, .body = try std.json.Stringify.valueAlloc(allocator, value, .{}) };
}
pub fn failure(allocator: Allocator, message: []const u8, status: std.http.Status) !Response {
    return json(allocator, .{ .@"error" = message }, status);
}

pub fn route(allocator: Allocator, method: std.http.Method, host: []const u8, expected_host: []const u8, target: []const u8) !Route {
    // A browser may reach loopback through a DNS-rebinding hostname. Only the
    // printed origin is allowed to read history (including static routes).
    if (!std.mem.eql(u8, host, expected_host)) return .{ .response = try failure(allocator, "Unknown host", .forbidden) };
    if (method != .GET) return .{ .response = try failure(allocator, "Expected GET", .method_not_allowed) };
    var pieces = std.mem.splitScalar(u8, target, '?');
    const path = pieces.next().?;
    const query = pieces.rest();
    const assets = .{
        .{ "/", "text/html; charset=utf-8", @embedFile("trace_assets/viewer.html") },
        .{ "/viewer.css", "text/css; charset=utf-8", @embedFile("trace_assets/viewer.css") },
        .{ "/viewer.js", "text/javascript; charset=utf-8", @embedFile("trace_assets/viewer.js") },
        .{ "/favicon.svg", "image/svg+xml", @embedFile("trace_assets/favicon.svg") },
    };
    inline for (assets) |asset| {
        if (std.mem.eql(u8, path, asset[0])) return .{ .response = .{ .content_type = asset[1], .body = asset[2] } };
    }
    if (std.mem.eql(u8, path, "/api/sessions")) return .sessions;
    const prefix = "/api/sessions/";
    if (!std.mem.startsWith(u8, path, prefix)) return .{ .response = try failure(allocator, "Not found", .not_found) };
    const id = path[prefix.len..];
    if (id.len < 1 or id.len > 64) return .{ .response = try failure(allocator, "Not found", .not_found) };
    for (id) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') {
        return .{ .response = try failure(allocator, "Not found", .not_found) };
    };
    var leaf: ?i64 = null;
    var params = std.mem.splitScalar(u8, query, '&');
    while (params.next()) |param| {
        var pair = std.mem.splitScalar(u8, param, '=');
        if (!std.mem.eql(u8, try decodeQuery(allocator, pair.next().?), "leaf")) continue;
        const value = try decodeQuery(allocator, pair.rest());
        leaf = parseLeaf(value) catch return .{ .response = try failure(allocator, "Invalid branch ID", .bad_request) };
        break; // URLSearchParams.get uses the first occurrence.
    }
    return .{ .session = .{ .id = id, .leaf = leaf } };
}

fn parseLeaf(value: []const u8) !i64 {
    if (value.len == 0) return error.InvalidLeaf;
    for (value) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidLeaf;
    const n = std.fmt.parseInt(i64, value, 10) catch return error.InvalidLeaf;
    if (n < 1 or n > 9007199254740991) return error.InvalidLeaf;
    return n;
}

fn decodeQuery(allocator: Allocator, value: []const u8) ![]const u8 {
    const buffer = try allocator.alloc(u8, value.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < value.len) : (i += 1) {
        buffer[n] = if (value[i] == '+') ' ' else value[i];
        if (value[i] == '%' and i + 2 < value.len) {
            if (std.fmt.parseInt(u8, value[i + 1 .. i + 3], 16)) |ch| {
                buffer[n] = ch;
                i += 2;
            } else |_| {}
        }
        n += 1;
    }
    return buffer[0..n];
}

test "trace routing protects origin, methods, IDs and safe integer leaves" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = "127.0.0.1:4321";
    try std.testing.expectEqual(.forbidden, (try route(a, .GET, "evil.test:4321", host, "/api/sessions")).response.status);
    try std.testing.expectEqual(.method_not_allowed, (try route(a, .POST, host, host, "/api/sessions")).response.status);
    try std.testing.expect((try route(a, .GET, host, host, "/api/sessions")) == .sessions);
    for ([_][]const u8{ "/api/sessions/../x", "/api/sessions/a/b", "/api/sessions/%61", "/missing" }) |target| {
        try std.testing.expectEqual(.not_found, (try route(a, .GET, host, host, target)).response.status);
    }
    for ([_][]const u8{ "0", "-1", "", "+1", "1.2", "1e2", "9007199254740992", "%20", "%ZZ" }) |bad| {
        const target = try std.fmt.allocPrint(a, "/api/sessions/id?leaf={s}", .{bad});
        try std.testing.expectEqual(.bad_request, (try route(a, .GET, host, host, target)).response.status);
    }
    const selected = (try route(a, .GET, host, host, "/api/sessions/session_1-A?other=x&%6Ceaf=%31%32&leaf=0")).session;
    try std.testing.expectEqualStrings("session_1-A", selected.id);
    try std.testing.expectEqual(@as(?i64, 12), selected.leaf);
    try std.testing.expectEqual(@as(?i64, null), (try route(a, .GET, host, host, "/api/sessions/a")).session.leaf);
    try std.testing.expectEqual(@as(?i64, 9007199254740991), (try route(a, .GET, host, host, "/api/sessions/a?leaf=9007199254740991")).session.leaf);
}

test "viewer assets are embedded and usable without a source tree or bundler" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = "127.0.0.1:1";
    const html = (try route(a, .GET, host, host, "/")).response;
    try std.testing.expect(std.mem.find(u8, html.body, "Trace viewer") != null);
    inline for (.{ "/viewer.css", "/viewer.js", "/favicon.svg" }) |path| {
        const response = (try route(a, .GET, host, host, path)).response;
        try std.testing.expectEqual(.ok, response.status);
        try std.testing.expect(response.body.len > 0);
    }
}
