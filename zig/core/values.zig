const std = @import("std");
pub const Value = std.json.Value;
pub fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn field(v: Value, key: []const u8) Value {
    return if (v == .object) v.object.get(key) orelse .null else .null;
}
pub fn text(v: Value, key: []const u8) []const u8 {
    const x = field(v, key);
    return if (x == .string) x.string else "";
}
pub fn boolean(v: Value, key: []const u8) bool {
    const x = field(v, key);
    return x == .bool and x.bool;
}
pub fn integer(v: Value, key: []const u8) i64 {
    const x = field(v, key);
    return if (x == .integer) x.integer else 0;
}
pub fn stringify(a: std.mem.Allocator, value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
}
pub fn uuid(ctx: anytype) ![]const u8 {
    var bytes: [16]u8 = undefined;
    ctx.io.random(&bytes);
    bytes[6] = (bytes[6] & 15) | 64;
    bytes[8] = (bytes[8] & 63) | 128;
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return std.fmt.allocPrint(ctx.allocator, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] });
}
pub fn path(ctx: anytype, p: []const u8) ![]const u8 {
    return std.fs.path.resolve(ctx.allocator, &.{ ctx.paths.workspace, p });
}
