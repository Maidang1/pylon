//! Small JSON helpers shared by native trace reconstruction and its problem scan.
const std = @import("std");
pub const Value = std.json.Value;
pub const Allocator = std.mem.Allocator;

pub fn same(a: []const u8, other: []const u8) bool {
    return std.mem.eql(u8, a, other);
}
pub fn get(v: Value, key: []const u8) Value {
    return if (v == .object) v.object.get(key) orelse .null else .null;
}
pub fn text(v: Value) []const u8 {
    return if (v == .string) v.string else "";
}
pub fn str(v: Value, key: []const u8) []const u8 {
    return text(get(v, key));
}
pub fn is(v: Value, key: []const u8, expected: []const u8) bool {
    return same(str(v, key), expected);
}
pub fn yes(v: Value) bool {
    return v == .bool and v.bool;
}
pub fn number(v: Value) bool {
    return v == .integer or v == .float or v == .number_string;
}
pub fn int(v: Value) i64 {
    return switch (v) {
        .integer => |v_| v_,
        .float => |v_| @intFromFloat(v_),
        else => 0,
    };
}
pub fn numeric(v: Value) f64 {
    return switch (v) {
        .integer => |v_| @floatFromInt(v_),
        .float => |v_| v_,
        else => 0,
    };
}
pub fn s(v: []const u8) Value {
    return .{ .string = v };
}
pub fn n(v: i64) Value {
    return .{ .integer = v };
}
pub fn b(v: bool) Value {
    return .{ .bool = v };
}
pub fn array(a: Allocator) Value {
    return .{ .array = std.array_list.Managed(Value).init(a) };
}
pub fn items(v: Value) []const Value {
    return if (v == .array) v.array.items else &.{};
}
pub fn object(a: Allocator, fields: anytype) !Value {
    var value: Value = .{ .object = .empty };
    inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |field| try value.object.put(a, field, @field(fields, field));
    return value;
}
pub fn optional(a: Allocator, v: *Value, key: []const u8, value: Value) !void {
    if (value != .null) try v.object.put(a, key, value);
}
pub fn append(v: *Value, key: []const u8, a: Allocator, value: Value) !void {
    if (!v.object.contains(key)) try v.object.put(a, key, array(a));
    try v.object.getPtr(key).?.array.append(value);
}
pub fn add(a: Value, b_: Value) Value {
    if (a == .null or b_ == .null) return .null;
    if (a == .integer and b_ == .integer) return n(a.integer + b_.integer);
    return .{ .float = numeric(a) + numeric(b_) };
}
pub fn string(a: Allocator, v: Value) ![]const u8 {
    return switch (v) {
        .string, .number_string => |t| t,
        .null => "null",
        .bool => |t| if (t) "true" else "false",
        .integer => |t| std.fmt.allocPrint(a, "{d}", .{t}),
        .float => |t| std.fmt.allocPrint(a, "{d}", .{t}),
        .object => "[object Object]",
        .array => |values| blk: {
            var output: std.Io.Writer.Allocating = .init(a);
            for (values.items, 0..) |value, i| {
                if (i != 0) try output.writer.writeByte(',');
                if (value != .null) try output.writer.writeAll(try string(a, value));
            }
            break :blk output.written();
        },
    };
}

// ECMAScript whitespace (also used for trim and normalized Python code).
pub fn whitespace(cp: u21) bool {
    return switch (cp) {
        0x9...0xd, 0x20, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
        else => false,
    };
}
pub fn trimStart(value: []const u8) []const u8 {
    var i: usize = 0;
    while (i < value.len) {
        const len = std.unicode.utf8ByteSequenceLength(value[i]) catch break;
        const cp = std.unicode.utf8Decode(value[i..][0..len]) catch break;
        if (!whitespace(cp)) break;
        i += len;
    }
    return value[i..];
}
pub fn trim(value: []const u8) []const u8 {
    const start = trimStart(value);
    var end = start.len;
    while (end > 0) {
        var i = end - 1;
        while (i > 0 and start[i] & 0xc0 == 0x80) i -= 1;
        const cp = std.unicode.utf8Decode(start[i..end]) catch break;
        if (!whitespace(cp)) break;
        end = i;
    }
    return start[0..end];
}
/// JS slices count UTF-16 code units, not UTF-8 bytes. A split surrogate is
/// represented as a replacement character, matching JSON consumers' rendering.
pub fn prefix(a: Allocator, value: []const u8, limit: usize) ![]const u8 {
    var i: usize = 0;
    var units: usize = 0;
    while (i < value.len and units < limit) {
        const len = try std.unicode.utf8ByteSequenceLength(value[i]);
        const count: usize = if (len == 4) 2 else 1;
        if (units + count > limit) return std.mem.concat(a, u8, &.{ value[0..i], "�" });
        units += count;
        i += len;
    }
    return value[0..i];
}
pub fn agentAction(step: Value) bool {
    if (yes(get(step, "userInitiated"))) return false;
    const kind = str(step, "kind");
    return same(kind, "assistant") or same(kind, "reasoning") or same(kind, "python") or same(kind, "mcp") or same(kind, "skipped");
}
pub fn fieldText(step: Value, label: []const u8) ?[]const u8 {
    for (items(get(step, "fields"))) |field| if (is(field, "label", label)) return str(field, "text");
    return null;
}
pub fn hostCallFailed(call: Value) bool {
    const exit = get(call, "exitCode");
    return !yes(get(call, "ok")) or yes(get(call, "timedOut")) or (exit != .null and numeric(exit) != 0);
}
