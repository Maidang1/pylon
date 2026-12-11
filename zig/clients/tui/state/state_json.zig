const std = @import("std");

pub const Value = std.json.Value;

/// Clone a replaceable snapshot, including every string it contains.
pub fn snapshot(allocator: std.mem.Allocator, value: Value) !std.json.Parsed(Value) {
    const bytes = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(bytes);
    return std.json.parseFromSlice(Value, allocator, bytes, .{ .allocate = .alloc_always });
}

pub fn get(object: Value, key: []const u8) Value {
    return if (object == .object) object.object.get(key) orelse .null else .null;
}

pub fn text(object: Value, key: []const u8) []const u8 {
    const value = get(object, key);
    return if (value == .string) value.string else "";
}

pub fn int(object: Value, key: []const u8) i64 {
    const value = get(object, key);
    return if (value == .integer) value.integer else 0;
}

pub fn flag(object: Value, key: []const u8) bool {
    const value = get(object, key);
    return value == .bool and value.bool;
}

pub fn items(value: Value) []const Value {
    return if (value == .array) value.array.items else &.{};
}
