//! Plain text for the timeline and native history/search. Never render
//! details or image bytes, which belong to the structured RPC projection.
const std = @import("std");
const v = @import("values.zig");

pub fn text(row: v.Value, out: *std.Io.Writer.Allocating) ![]const u8 {
    const content = v.field(row, "content");
    if (content == .string) return content.string;
    if (content != .array) return "";
    for (content.array.items) |block| {
        const kind = v.text(block, "type");
        const part = if (block == .string) block.string else if (v.eq(kind, "image")) "[image]" else v.text(block, "text");
        if (part.len == 0) continue;
        if (out.written().len != 0) try out.writer.writeByte('\n');
        try out.writer.writeAll(part);
    }
    return out.written();
}

pub fn invalid(row: v.Value, comptime malformed: []const u8) ?[]const u8 {
    const content = v.field(row, "content");
    if (v.field(row, "customType") != .string or (content != .string and content != .array)) return malformed;
    const kind = v.text(row, "customType");
    if (v.eq(kind, "rlm_child_terminal_notice") or v.eq(kind, "rlm_child_failure"))
        return "Invalid customMessage: the rlm_child_terminal_notice/rlm_child_failure custom types are reserved for daemon-injected RLM child status notices";
    if (v.eq(kind, "inbox_notice"))
        return "Invalid customMessage: the inbox_notice custom type is reserved for daemon-authored agent-inbox notices";
    return null;
}
