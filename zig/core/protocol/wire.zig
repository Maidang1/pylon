//! Version 1 NDJSON. Unversioned records and flat v1 commands are supported.
//! Decoded messages borrow the input value and allocate in the caller's arena.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
pub const version: u16 = 1;
pub const CommandPayload = @import("commands.zig").Command;
pub const EventPayload = @import("events.zig").Event;
// Keep tag-only callers source compatible. The unions define both vocabularies.
pub const Command = std.meta.Tag(CommandPayload);
pub const Event = std.meta.Tag(EventPayload);
pub const ReviewRequest = @import("review.zig").Request;

pub fn checkVersion(object: std.json.ObjectMap) !void {
    const v = object.get("version") orelse return;
    if (v != .integer or v.integer != version) return error.UnsupportedProtocolVersion;
}

pub fn decodeEvent(a: Allocator, tag: Event, payload: Value) std.json.ParseFromValueError!EventPayload {
    return switch (tag) {
        inline else => |t| @unionInit(EventPayload, @tagName(t), try std.json.parseFromValueLeaky(@FieldType(EventPayload, @tagName(t)), a, payload, .{ .ignore_unknown_fields = true })),
    };
}

pub const EventFrame = struct {
    session_id: ?[]const u8,
    seq: u64,
    // New event names can be skipped by older consumers.
    event: ?EventPayload,
};

pub fn decodeEventFrame(a: Allocator, raw: Value) !EventFrame {
    if (raw != .object) return error.InvalidEnvelope;
    try checkVersion(raw.object);
    const header = try std.json.parseFromValueLeaky(struct { type: []const u8, session_id: ?[]const u8 = null, seq: u64 = 0 }, a, raw, .{ .ignore_unknown_fields = true });
    return .{ .seq = header.seq, .session_id = header.session_id, .event = if (std.meta.stringToEnum(Event, header.type)) |tag| try decodeEvent(a, tag, raw.object.get("payload") orelse .{ .object = .empty }) else null };
}

pub const CommandHeader = struct {
    name: []const u8,
    payload: std.json.ObjectMap,

    pub fn parse(raw: Value) !CommandHeader {
        if (raw != .object) return error.InvalidEnvelope;
        try checkVersion(raw.object);
        const name = @import("frames.zig").getStringField(raw.object, "type") orelse return error.MissingCommandType;
        // Early clients placed fields beside "type". Some Zig callers sent
        // their empty argument tuple as [].
        const object = if (raw.object.get("payload")) |p| switch (p) {
            .object => |o| o,
            .array => |arr| if (arr.items.len == 0) std.json.ObjectMap.empty else return error.InvalidPayload,
            else => return error.InvalidPayload,
        } else raw.object;
        return .{ .name = name, .payload = object };
    }
};

// std.json accepts numeric strings and arrays of bytes. Commands deliberately
// use JSON integers, arrays, and strings without those coercions.
fn readField(comptime T: type, a: Allocator, v: Value) !T {
    if (T == @import("launch.zig").Options or T == @import("launch.zig").Resources) {
        if (v != .object) return error.InvalidFieldType;
        var opts: T = .{};
        inline for (@typeInfo(T).@"struct".field_names) |key| {
            if (v.object.get(key)) |field| @field(opts, key) = try readField(@FieldType(T, key), a, field);
        }
        return opts;
    }
    if (T == @import("autonomous.zig").Config) {
        if (v != .object) return error.InvalidFieldType;
        var options: T = .{};
        var supplied: usize = 0;
        inline for (@typeInfo(T).@"struct".field_names) |key| {
            if (v.object.get(key)) |field| {
                @field(options, key) = try readField(@FieldType(T, key), a, field);
                supplied += 1;
            }
        }
        if (supplied != v.object.count() or !options.valid()) return error.InvalidAutonomousOptions;
        return options;
    }
    if (T == @import("commands.zig").SideTurn) {
        if (v != .object) return error.InvalidFieldType;
        return .{
            .question = try readField([]const u8, a, v.object.get("question") orelse return error.MissingField),
            .answer = try readField([]const u8, a, v.object.get("answer") orelse return error.MissingField),
        };
    }
    if (T == @import("commands.zig").TreeLabel) {
        if (v != .object) return error.InvalidFieldType;
        return .{
            .entry_id = try readField(u64, a, v.object.get("entry_id") orelse return error.MissingField),
            .label = if (v.object.get("label")) |label| try readField(?[]const u8, a, label) else null,
        };
    }
    if (T == @FieldType(@import("pending.zig").Change, "mutation")) {
        if (v != .object) return error.InvalidFieldType;
        const kind = v.object.get("type") orelse return error.MissingField;
        var result: T = .{ .type = try readField(@FieldType(T, "type"), a, kind) };
        inline for (.{ "lane", "direction", "text", "images" }) |key| {
            if (v.object.get(key)) |field| @field(result, key) = try readField(@FieldType(T, key), a, field);
        }
        return result;
    }
    if (T == Value) {
        if (v != .object) return error.InvalidOutputSchema;
        return v;
    }
    switch (@typeInfo(T)) {
        .optional => |opt| return if (v == .null) null else try readField(opt.child, a, v),
        .int => if (v != .integer) return error.InvalidFieldType,
        .bool => if (v != .bool) return error.InvalidFieldType,
        .@"enum" => if (v != .string) return error.InvalidFieldType,
        .pointer => |ptr| {
            if (ptr.child == u8) {
                if (v != .string) return error.InvalidFieldType;
                return v.string;
            }
            if (v != .array) return error.InvalidFieldType;
            const items = try a.alloc(ptr.child, v.array.items.len);
            for (items, v.array.items) |*item, source| item.* = try readField(ptr.child, a, source);
            return items;
        },
        else => @compileError("Unhandled command field " ++ @typeName(T)),
    }
    return std.json.parseFromValueLeaky(T, a, v, .{ .ignore_unknown_fields = true });
}

pub fn decodeCommand(a: Allocator, tag: Command, object: std.json.ObjectMap) !CommandPayload {
    return switch (tag) {
        inline else => |t| blk: {
            const T = @FieldType(CommandPayload, @tagName(t));
            const info = @typeInfo(T).@"struct";
            var payload: T = undefined;
            inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                @field(payload, name) = if (object.get(name)) |v| field: {
                    // A supplied invalid undo target must never select the latest turn.
                    if (comptime std.mem.eql(u8, name, "turn_id")) {
                        if (v == .null) return error.ExpectedTurnId;
                    }
                    if (Field == ??[]const u8) break :field @as(?[]const u8, try readField(?[]const u8, a, v));
                    if (v == .null and @typeInfo(Field) != .optional) {
                        if (comptime attrs.defaultValue(Field)) |default| break :field default;
                    }
                    break :field try readField(Field, a, v);
                } else if (comptime attrs.defaultValue(Field)) |default| default else return error.MissingField;
            }
            break :blk @unionInit(CommandPayload, @tagName(t), payload);
        },
    };
}

pub fn encodeCommand(a: Allocator, cmd: CommandPayload) ![]u8 {
    return encodeCommandVersion(a, cmd, version);
}

pub fn encodeCommandVersion(a: Allocator, cmd: CommandPayload, peer_version: ?u16) ![]u8 {
    return switch (cmd) {
        inline else => |payload, tag| std.json.Stringify.valueAlloc(a, .{ .type = @tagName(tag), .version = peer_version, .payload = payload }, .{ .emit_null_optional_fields = false }),
    };
}

pub fn encodeEventPayload(a: Allocator, event: EventPayload) ![]u8 {
    return switch (event) {
        inline else => |payload| std.json.Stringify.valueAlloc(a, payload, .{ .emit_null_optional_fields = false }),
    };
}

pub fn encodeEvent(a: Allocator, session_id: ?[]const u8, seq: u64, event: EventPayload) ![]u8 {
    const body = try encodeEventPayload(a, event);
    defer a.free(body);
    return @import("frames.zig").formatEnvelope(a, @tagName(event), session_id, seq, body);
}

test "v1 accepts flat legacy commands, explicit null defaults and additive fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = try std.json.parseFromSliceLeaky(Value, a,
        \\{"type":"session.create","session_id":null,"title":null,"future":[1,2]}
    , .{});
    const header = try CommandHeader.parse(raw);
    const cmd = try decodeCommand(a, std.meta.stringToEnum(Command, header.name).?, header.payload);
    try std.testing.expectEqualStrings("New PTC Session", cmd.@"session.create".title);
    try std.testing.expect(cmd.@"session.create".session_id == null);
    const encoded = try encodeCommand(a, cmd);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"version\":1") != null);

    const clear = try std.json.parseFromSliceLeaky(Value, a, "{\"gate\":null}", .{});
    const clear_cmd = try decodeCommand(a, .@"goal.resume", clear.object);
    try std.testing.expect(clear_cmd.@"goal.resume".gate != null);
    try std.testing.expect(clear_cmd.@"goal.resume".gate.? == null);
    try std.testing.expect(std.mem.indexOf(u8, try encodeCommand(a, clear_cmd), "\"gate\":null") != null);
    const keep = try decodeCommand(a, .@"goal.resume", .empty);
    try std.testing.expect(keep.@"goal.resume".gate == null);

    const malformed = try std.json.parseFromSliceLeaky(Value, a, "{\"turn_id\":\"2\"}", .{});
    try std.testing.expectError(error.InvalidFieldType, decodeCommand(a, .@"session.undo", malformed.object));
    const newer = try std.json.parseFromSliceLeaky(Value, a, "{\"type\":\"goal.clear\",\"version\":2}", .{});
    try std.testing.expectError(error.UnsupportedProtocolVersion, CommandHeader.parse(newer));
}

test "typed events decode unversioned and nested journal records, skipping additive fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = try std.json.parseFromSliceLeaky(Value, a,
        \\{"type":"session.trace_result","extra":true,"payload":{"entries":[
        \\{"type":"event","id":1,"parent_id":null,"event":"ptc.exec_end","payload":{"id":"c","ok":true,"vars":[{"name":"x","type":"str","size":"2B","preview":"ok","future":42}],"extra":{}}},
        \\{"type":"event","id":2,"parent_id":1,"event":"future.marker","payload":{"extension":true}}]}}
    , .{});
    const frame = try decodeEventFrame(a, raw);
    const rows = frame.event.?.@"session.trace_result".entries;
    try std.testing.expectEqualStrings("ok", rows[0].payload.?.@"ptc.exec_end".vars[0].preview);
    try std.testing.expect(rows[1].unknown_payload.?.object.get("extension").?.bool);

    const encoded = try encodeEvent(a, null, 0, frame.event.?);
    const again = try std.json.parseFromSliceLeaky(Value, a, encoded, .{});
    try std.testing.expect(again.object.get("session_id").? == .null);
    try std.testing.expectEqual(2, (try decodeEventFrame(a, again)).event.?.@"session.trace_result".entries.len);

    var unknown = try std.json.parseFromSliceLeaky(Value, a, "{\"type\":\"future.marker\",\"version\":1}", .{});
    try std.testing.expect((try decodeEventFrame(a, unknown)).event == null);
    try unknown.object.put(a, "version", .{ .integer = 2 });
    try std.testing.expectError(error.UnsupportedProtocolVersion, decodeEventFrame(a, unknown));
}

test "wire integers preserve the full span id range" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const end = @import("spans.zig").End{ .span_id = std.math.maxInt(u64), .status = .completed, .ts_ms = 1, .duration_ms = 0 };
    const payload = try @import("frames.zig").encodePayload(a, end);
    const raw = try @import("frames.zig").formatEnvelope(a, "trace.span_end", "session", std.math.maxInt(u64), payload);
    const frame = try decodeEventFrame(a, try std.json.parseFromSliceLeaky(Value, a, raw, .{}));
    try std.testing.expectEqual(std.math.maxInt(u64), frame.event.?.@"trace.span_end".span_id);
    try std.testing.expectEqual(std.math.maxInt(u64), frame.seq);
}

test "autonomous prompt rejects malformed limits and gate commands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Config = @import("autonomous.zig").Config;
    const good = try std.json.parseFromSliceLeaky(Value, a, "{\"gates\":[\"test -d src\"],\"max_turns\":2}", .{});
    const config = try readField(Config, a, good);
    try std.testing.expectEqual(2, config.max_turns);
    try std.testing.expectEqualStrings("test -d src", config.gates[0]);
    for ([_][]const u8{ "{\"max_turns\":0}", "{\"gate\":\"true\"}", "{\"gates\":[\" \"]}" }) |json| {
        try std.testing.expectError(error.InvalidAutonomousOptions, readField(Config, a, try std.json.parseFromSliceLeaky(Value, a, json, .{})));
    }
    for ([_][]const u8{ "{\"max_turns\":\"2\"}", "{\"gates\":[{}]}" }) |json| {
        try std.testing.expectError(error.InvalidFieldType, readField(Config, a, try std.json.parseFromSliceLeaky(Value, a, json, .{})));
    }
}
