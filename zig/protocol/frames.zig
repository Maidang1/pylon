const std = @import("std");
const Allocator = std.mem.Allocator;

pub const PermissionMode = enum {
    ask,
    auto_edit,
    plan,

    pub fn toString(self: PermissionMode) []const u8 {
        return switch (self) {
            .ask => "ask",
            .auto_edit => "auto_edit",
            .plan => "plan",
        };
    }

    pub fn fromString(s: []const u8) ?PermissionMode {
        if (std.mem.eql(u8, s, "ask")) return .ask;
        if (std.mem.eql(u8, s, "auto_edit")) return .auto_edit;
        if (std.mem.eql(u8, s, "plan")) return .plan;
        return null;
    }
};

pub const ApprovalDecision = enum {
    allow,
    always,
    reject,

    pub fn fromString(s: []const u8) ?ApprovalDecision {
        if (std.mem.eql(u8, s, "allow")) return .allow;
        if (std.mem.eql(u8, s, "always")) return .always;
        if (std.mem.eql(u8, s, "reject")) return .reject;
        return null;
    }
};

/// Appends a JSON-escaped quoted string (including surrounding quotes) to an allocating writer.
pub fn writeJsonString(writer: *std.Io.Writer, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0x08 => try writer.writeAll("\\b"),
            0x0c => try writer.writeAll("\\f"),
            else => {
                if (c < 0x20) {
                    try writer.print("\\u{x:0>4}", .{c});
                } else {
                    try writer.writeByte(c);
                }
            },
        }
    }
    try writer.writeByte('"');
}

/// Builds a single NDJSON envelope line (without trailing newline; caller adds \n if needed).
/// `payload_json` must be a valid JSON object/value literal (e.g. `"{}"` or `"{\"ok\":true}"`).
pub fn formatEnvelope(
    allocator: Allocator,
    msg_type: []const u8,
    session_id: ?[]const u8,
    seq: u64,
    payload_json: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    const w = &out.writer;
    try w.writeAll("{\"type\":");
    try writeJsonString(w, msg_type);
    if (session_id) |sid| {
        try w.writeAll(",\"session_id\":");
        try writeJsonString(w, sid);
    } else {
        try w.writeAll(",\"session_id\":null");
    }
    try w.print(",\"seq\":{d},\"payload\":{s}}}", .{ seq, payload_json });
    return out.toOwnedSlice();
}

pub fn getStringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

pub fn getIntField(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .integer => |n| n,
        else => null,
    };
}

pub fn getBoolField(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .bool => |b| b,
        else => null,
    };
}

test "writeJsonString and formatEnvelope escape special chars" {
    const alloc = std.testing.allocator;
    const frame = try formatEnvelope(
        alloc,
        "ptc.stdout_delta",
        "sess-1",
        7,
        "{\"chunk\":\"line1\\nline2\"}",
    );
    defer alloc.free(frame);

    try std.testing.expectEqualStrings(
        "{\"type\":\"ptc.stdout_delta\",\"session_id\":\"sess-1\",\"seq\":7,\"payload\":{\"chunk\":\"line1\\nline2\"}}",
        frame,
    );

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    try writeJsonString(&aw.writer, "a\"b\\c\nd");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\"", aw.written());
}
