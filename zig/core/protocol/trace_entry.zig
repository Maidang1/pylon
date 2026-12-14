//! A row in session.trace_result. Journal metadata and the nested event have
//! separate discriminators. Unknown event payloads are preserved for export.
const std = @import("std");
const wire = @import("wire.zig");
const S = []const u8;
const Value = std.json.Value;
const Metadata = struct {
    type: S,
    id: u64,
    parent_id: ?u64 = null,
    ts_ms: ?i64 = null,
    event: ?S = null,
    op: ?S = null,
    label: ?S = null,
    files: ?S = null,
    kernel: ?bool = null,
    target: ?u64 = null,
    from_leaf: ?u64 = null,
    files_from: ?S = null,
    files_to: ?S = null,
    restore_files: ?bool = null,
    undo: ?u64 = null,
    notice: ?S = null,
    context_kind: ?S = null,
    context_bytes: ?u64 = null,
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    summary: ?S = null,
    source_session_id: ?S = null,
    from_id: ?u64 = null,
    common_ancestor_id: ?u64 = null,
    details: ?Value = null,
    provider: ?S = null,
    model: ?S = null,
    trigger: ?S = null,
    focus: ?S = null,
    before_items: ?u64 = null,
    before_bytes: ?u64 = null,
    after_bytes: ?u64 = null,
    threshold_bytes: ?u64 = null,
    threshold_tokens: ?u64 = null,
    estimated_tokens: ?u64 = null,
    summary_input_tokens: ?u64 = null,
    summary_output_tokens: ?u64 = null,
};

pub const Entry = struct {
    metadata: Metadata,
    payload: ?wire.EventPayload = null,
    unknown_payload: ?Value = null,

    pub fn jsonParseFromValue(a: std.mem.Allocator, value: Value, opts: std.json.ParseOptions) std.json.ParseFromValueError!Entry {
        var row: Entry = .{ .metadata = try std.json.innerParseFromValue(Metadata, a, value, opts) };
        if (row.metadata.event) |name| {
            const payload = value.object.get("payload") orelse return row;
            if (std.meta.stringToEnum(wire.Event, name)) |tag| {
                row.payload = try wire.decodeEvent(a, tag, payload);
            } else row.unknown_payload = payload;
        }
        return row;
    }

    pub fn jsonStringify(self: Entry, out: *std.json.Stringify) std.json.Stringify.Error!void {
        try out.beginObject();
        inline for (@typeInfo(Metadata).@"struct".field_names) |name| {
            const field = @field(self.metadata, name);
            if (@typeInfo(@TypeOf(field)) != .optional or field != null or comptime std.mem.eql(u8, name, "parent_id")) {
                try out.objectField(name);
                try out.write(field);
            }
        }
        if (self.payload) |ev| {
            try out.objectField("payload");
            switch (ev) {
                inline else => |body| try out.write(body),
            }
        } else if (self.unknown_payload) |raw| {
            try out.objectField("payload");
            try out.write(raw);
        }
        try out.endObject();
    }
};
