const std = @import("std");
const Allocator = std.mem.Allocator;

/// Match the effective recursion bound used by Prime's child host.
pub fn parseRlmDepth(raw: []const u8) ?u32 {
    for (raw) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseUnsigned(u32, raw, 10) catch null;
}

/// Delegation guidance for one session tree. Null leaves the prompt unchanged.
pub const SubagentEffort = enum(u8) {
    off = 0,
    low = 1,
    medium = 2,
    high = 3,

    pub fn atDepth(self: SubagentEffort, depth: u8) SubagentEffort {
        return @fromBackingInt(@backingInt(self) -| depth);
    }
};

pub const PermissionMode = enum {
    /// Read-only: the kernel runs in a read-only sandbox, SDK writes are blocked.
    plan,
    /// Sandboxed kernel; SDK edits and sandbox escalations ask the user.
    ask,
    /// Like `ask`, but SDK edits inside the workspace are applied without asking.
    auto_edit,
    /// Sandboxed kernel; a model reviewer approves actions that leave the sandbox (or whole cells when no sandbox is available).
    auto,
    /// No sandbox, no approvals.
    full_access,

    pub fn toString(self: PermissionMode) []const u8 {
        return @tagName(self);
    }

    pub fn fromString(s: []const u8) ?PermissionMode {
        return std.meta.stringToEnum(PermissionMode, s);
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
/// Invalid UTF-8 (binary file contents, output cut mid-character) becomes U+FFFD,
/// so every frame and history item stays valid UTF-8 JSON.
pub fn writeJsonString(writer: *std.Io.Writer, s: []const u8) !void {
    try writer.writeByte('"');
    var i: usize = 0;
    var run_start: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 0x80) {
            if (c == '"' or c == '\\' or c == '\n' or c == '\r' or c == '\t' or c == 0x08 or c == 0x0c or c < 0x20) {
                if (i > run_start) try writer.writeAll(s[run_start..i]);
                switch (c) {
                    '"' => try writer.writeAll("\\\""),
                    '\\' => try writer.writeAll("\\\\"),
                    '\n' => try writer.writeAll("\\n"),
                    '\r' => try writer.writeAll("\\r"),
                    '\t' => try writer.writeAll("\\t"),
                    0x08 => try writer.writeAll("\\b"),
                    0x0c => try writer.writeAll("\\f"),
                    else => try writer.print("\\u{x:0>4}", .{c}),
                }
                i += 1;
                run_start = i;
            } else {
                i += 1;
            }
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(c) catch 0;
        if (n > 0 and i + n <= s.len and std.unicode.utf8ValidateSlice(s[i .. i + n])) {
            i += n;
        } else {
            if (i > run_start) try writer.writeAll(s[run_start..i]);
            try writer.writeAll("\u{FFFD}");
            i += 1;
            run_start = i;
        }
    }
    if (i > run_start) try writer.writeAll(s[run_start..i]);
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
    try w.print(",\"version\":{d},\"seq\":{d},\"payload\":{s}}}", .{ @import("wire.zig").version, seq, payload_json });
    return out.toOwnedSlice();
}

/// Incremental builder for a flat JSON object: `{"k":v,...}`.
pub const JsonObject = struct {
    aw: std.Io.Writer.Allocating,
    first: bool = true,

    pub fn init(allocator: Allocator) !JsonObject {
        var self: JsonObject = .{ .aw = .init(allocator) };
        errdefer self.aw.deinit();
        try self.aw.writer.writeByte('{');
        return self;
    }

    pub fn deinit(self: *JsonObject) void {
        self.aw.deinit();
    }

    fn key(self: *JsonObject, k: []const u8) !void {
        if (!self.first) try self.aw.writer.writeByte(',');
        self.first = false;
        try writeJsonString(&self.aw.writer, k);
        try self.aw.writer.writeByte(':');
    }

    pub fn str(self: *JsonObject, k: []const u8, v: []const u8) !void {
        try self.key(k);
        try writeJsonString(&self.aw.writer, v);
    }

    pub fn optStr(self: *JsonObject, k: []const u8, v: ?[]const u8) !void {
        if (v) |s| return self.str(k, s);
        try self.key(k);
        try self.aw.writer.writeAll("null");
    }

    pub fn int(self: *JsonObject, k: []const u8, v: i64) !void {
        try self.key(k);
        try self.aw.writer.print("{d}", .{v});
    }

    pub fn boolean(self: *JsonObject, k: []const u8, v: bool) !void {
        try self.key(k);
        try self.aw.writer.writeAll(if (v) "true" else "false");
    }

    /// `json` must already be a valid JSON value.
    pub fn raw(self: *JsonObject, k: []const u8, json: []const u8) !void {
        try self.key(k);
        try self.aw.writer.writeAll(json);
    }

    /// Finishes the object and returns the owned bytes.
    pub fn finish(self: *JsonObject) ![]u8 {
        try self.aw.writer.writeByte('}');
        return self.aw.toOwnedSlice();
    }
};

/// Writes flat protocol payloads with the same UTF-8 replacement as envelope strings.
pub fn encodePayload(allocator: Allocator, payload: anytype) ![]u8 {
    var obj = try JsonObject.init(allocator);
    defer obj.deinit();
    inline for (@typeInfo(@TypeOf(payload)).@"struct".field_names) |field| {
        const value = @field(payload, field);
        if (@typeInfo(@TypeOf(value)) == .optional) {
            if (value) |v| try writePayloadField(&obj, field, v);
        } else try writePayloadField(&obj, field, value);
    }
    return obj.finish();
}

fn writePayloadField(obj: *JsonObject, key: []const u8, value: anytype) !void {
    switch (@typeInfo(@TypeOf(value))) {
        .pointer => try obj.str(key, value),
        .@"enum" => try obj.str(key, @tagName(value)),
        .int => {
            try obj.key(key);
            try obj.aw.writer.print("{d}", .{value});
        },
        .bool => try obj.boolean(key, value),
        else => @compileError("Unsupported protocol field " ++ @typeName(@TypeOf(value))),
    }
}

/// Serializes any std.json.Value (used to re-emit parsed model items).
pub fn stringifyValue(allocator: Allocator, value: std.json.Value) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, value, .{});
}

/// Session ids become directory names, so only a conservative charset is allowed.
pub fn isValidSessionId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    }
    return true;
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

pub fn getObjectField(obj: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .object => |o| o,
        else => null,
    };
}

test "isValidSessionId rejects path traversal" {
    try std.testing.expect(isValidSessionId("sess-abc_1"));
    try std.testing.expect(!isValidSessionId("../etc"));
    try std.testing.expect(!isValidSessionId("a/b"));
    try std.testing.expect(!isValidSessionId(""));
}

test "JsonObject builds escaped object" {
    const alloc = std.testing.allocator;
    var o = try JsonObject.init(alloc);
    defer o.deinit();
    try o.str("a", "x\"y");
    try o.int("n", 3);
    try o.boolean("ok", true);
    try o.raw("arr", "[1]");
    const out = try o.finish();
    defer alloc.free(out);
    try std.testing.expectEqualStrings("{\"a\":\"x\\\"y\",\"n\":3,\"ok\":true,\"arr\":[1]}", out);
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
        "{\"type\":\"ptc.stdout_delta\",\"session_id\":\"sess-1\",\"version\":1,\"seq\":7,\"payload\":{\"chunk\":\"line1\\nline2\"}}",
        frame,
    );

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    try writeJsonString(&aw.writer, "a\"b\\c\nd");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\"", aw.written());
}

test "writeJsonString replaces invalid UTF-8 and keeps valid multibyte text" {
    const alloc = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    // "中" followed by a truncated "文" (first two of three bytes) and a lone 0xff.
    try writeJsonString(&aw.writer, "\xe4\xb8\xad\xe6\x96\xff");
    try std.testing.expectEqualStrings("\"中\u{FFFD}\u{FFFD}\u{FFFD}\"", aw.written());
}
