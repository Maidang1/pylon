//! A collector receives only one of two closed, content-free schemas. Neither
//! endpoint nor bearer token appears in argv. Never follow redirects or log
//! collector bodies, which may echo credentials or contain untrusted output.
const std = @import("std");
const settings = @import("settings.zig");
const trace = @import("trace.zig");
const process = @import("../process.zig");
const fs = @import("../fs.zig");
const A = std.mem.Allocator;
const S = []const u8;

pub const Turn = struct {
    schema: u8 = 1,
    kind: enum { turn } = .turn,
    outcome: trace.Outcome,
    child: bool,
    model_steps: u64,
    duration_ms: u64,
    requests: u64,
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_creation_tokens: u64,
};
pub const Payload = union(@import("../protocol/reporting.zig").Channel) { telemetry: Turn, traces: trace.Trace };
pub const Delivery = struct {
    http_status: ?u16,
    pub fn accepted(self: Delivery) bool {
        const code = self.http_status orelse return false;
        return code >= 200 and code < 300;
    }
};

pub fn send(c: settings.Context, a: A, nonce: [16]u8, payload: Payload) !Delivery {
    const channel = std.meta.activeTag(payload);
    const body = switch (payload) {
        inline else => |v| try std.json.Stringify.valueAlloc(a, v, .{ .emit_null_optional_fields = false }),
    };
    const ticket = try c.ticket(a, channel) orelse return error.Disabled;
    if (!std.mem.eql(u8, &nonce, &ticket.nonce)) return error.Disabled;
    const token = if (channel == .traces) try c.credential(a, ticket.url) else null;
    const delivered = Delivery{ .http_status = post(c.io, a, ticket.url, token, body) catch null };
    const endpoint_hash = settings.digest(ticket.url);
    const receipt = settings.Receipt{
        .endpoint_hash = &endpoint_hash,
        .timestamp = std.Io.Clock.real.now(c.io).toSeconds(),
        .ok = delivered.accepted(),
        .http_status = delivered.http_status,
    };
    const bytes = try std.json.Stringify.valueAlloc(a, receipt, .{});
    fs.atomicWriteFile(a, c.io, try c.path(a, channel, "last"), bytes, .fromMode(0o600)) catch {};
    return delivered;
}

fn post(io: std.Io, a: A, url: S, token: ?S, body: S) !?u16 {
    var config: std.Io.Writer.Allocating = .init(a);
    try config.writer.print("url = \"{s}\"\nheader = \"Content-Type: application/json\"\n", .{url});
    if (token) |t| try config.writer.print("header = \"Authorization: Bearer {s}\"\n", .{t});
    try config.writer.print("data-binary = {s}\n", .{try std.json.Stringify.valueAlloc(a, body, .{})});
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", "/usr/bin:/bin");
    const result = try process.capture(a, io, .{
        .token = null,
        .argv = &.{ "curl", "--disable", "--globoff", "--proto", "=http,https", "--noproxy", "*", "--max-time", "5", "--silent", "--output", "/dev/null", "--write-out", "%{http_code}", "--config", "-" },
        .stdin_data = config.written(),
        .environ_map = &env,
        .timeout_ms = 5500,
        .max_output = 32,
        .discard_stderr = true,
    });
    if (result.term != .exited or result.term.exited != 0 or result.stdout.len != 3) return null;
    return try std.fmt.parseInt(u16, result.stdout, 10);
}
