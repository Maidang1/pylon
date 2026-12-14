const std = @import("std");
const valid = @import("../../core/protocol/semantic.zig").valid;
const S = []const u8;

/// Only byte-identical transport retries share a key.
pub const Request = struct {
    ctx: *anyopaque,
    session_id: S,
    begin: *const fn (*anyopaque, S, bool) bool,
    summary: bool,
    id: ?[32]u8 = null,
    fingerprint: ?[32]u8 = null,

    pub fn headers(self: *Request, a: std.mem.Allocator, io: std.Io, payload: S, base: []const std.http.Header) ![]const std.http.Header {
        var digest: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(payload, &digest, .{});
        if (self.fingerprint == null or !std.mem.eql(u8, &self.fingerprint.?, &digest)) {
            var bytes: [16]u8 = undefined;
            io.random(&bytes);
            const id = std.fmt.bytesToHex(bytes, .lower);
            self.id = if (self.begin(self.ctx, &id, self.summary)) id else null;
            self.fingerprint = digest;
        }
        const id = if (self.id) |*value| value else return base;
        const extra = [_]std.http.Header{
            .{ .name = "X-ACP-Model-Request-ID", .value = id },
            .{ .name = "Idempotency-Key", .value = id },
            .{ .name = "X-ACP-Agent-Session-ID", .value = self.session_id },
        };
        const count: usize = if (valid(self.session_id)) 3 else 2;
        return std.mem.concat(a, std.http.Header, &.{ base, extra[0..count] });
    }
};
