const std = @import("std");
const core = @import("values.zig");
const Value = std.json.Value;

const driver = "!await rlm.factory._run_cli(__import__('json').loads(__import__('base64').b64decode('";
const end = "')))";

/// Show the user-facing command in the timeline. Keep the exact request in the
/// journal and the expanded Python step for inspection.
pub fn displayPrompt(a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (!std.mem.startsWith(u8, raw, driver) or !std.mem.endsWith(u8, raw, end) or raw.len <= driver.len + end.len) return raw;
    const encoded = raw[driver.len .. raw.len - end.len];
    const decoder = std.base64.standard.Decoder;
    const bytes = try a.alloc(u8, decoder.calcSizeForSlice(encoded) catch return raw);
    decoder.decode(bytes, encoded) catch return raw;
    const request = std.json.parseFromSliceLeaky(Value, a, bytes, .{ .parse_numbers = false, .duplicate_field_behavior = .use_last }) catch return raw;
    const path = core.text(request, "path");
    if (path.len == 0) return raw;
    const suffix = if (request.object.contains("params")) " (with parameters)" else "";
    return a.print("/factory run {s}{s}", .{ path, suffix });
}

pub fn prompt(a: std.mem.Allocator, request_json: []const u8) ![]const u8 {
    const encoder = std.base64.standard.Encoder;
    const encoded = try a.alloc(u8, encoder.calcSize(request_json.len));
    _ = encoder.encode(encoded, request_json);
    return std.fmt.allocPrint(a, driver ++ "{s}" ++ end, .{encoded});
}
