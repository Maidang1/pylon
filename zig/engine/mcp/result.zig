//! Convert MCP tool results to Python values and persist binary artifacts.
const std = @import("std");
const Allocator = std.mem.Allocator;
const frames = @import("../../core/protocol/frames.zig");
const atomicCreateFile = @import("../../core/fs.zig").atomicCreateFile;
const client_mod = @import("client.zig");

pub const MappedResult = union(enum) {
    ok: []u8,
    mcp_err: []u8,

    pub fn deinit(self: *MappedResult, a: Allocator) void {
        switch (self.*) {
            .ok, .mcp_err => |s| a.free(s),
        }
        self.* = undefined;
    }
};

fn extFromMime(mime: []const u8) []const u8 {
    if (std.mem.eql(u8, mime, "image/png")) return "png";
    if (std.mem.eql(u8, mime, "image/jpeg")) return "jpg";
    if (std.mem.eql(u8, mime, "image/webp")) return "webp";
    if (std.mem.eql(u8, mime, "image/gif")) return "gif";
    if (std.mem.eql(u8, mime, "image/svg+xml")) return "svg";
    if (std.mem.eql(u8, mime, "audio/wav")) return "wav";
    if (std.mem.eql(u8, mime, "audio/mpeg")) return "mp3";
    if (std.mem.eql(u8, mime, "audio/ogg")) return "ogg";
    if (std.mem.eql(u8, mime, "application/pdf")) return "pdf";
    return "bin";
}

fn saveBase64Artifact(
    a: Allocator,
    io: std.Io,
    artifact_dir: []const u8,
    seq: u64,
    mime: []const u8,
    b64: []const u8,
) ![]u8 {
    const decoder = std.base64.standard.Decoder;
    const max_len = decoder.calcSizeForSlice(b64) catch return error.InvalidBase64;
    const raw = try a.alloc(u8, max_len);
    defer a.free(raw);
    try decoder.decode(raw, b64);

    const ext = extFromMime(mime);
    const first_path = try std.fmt.allocPrint(a, "{s}/mcp/{d}.{s}", .{ artifact_dir, seq, ext });
    if (atomicCreateFile(a, io, first_path, raw, .fromMode(0o600))) |_| {
        return first_path;
    } else |err| if (err != error.PathAlreadyExists) {
        a.free(first_path);
        return err;
    }
    a.free(first_path);

    const now_ms = std.Io.Clock.real.now(io).toMilliseconds();
    var attempt: u64 = 0;
    while (attempt < 64) : (attempt += 1) {
        const path = try std.fmt.allocPrint(a, "{s}/mcp/{d}-{d}-{d}.{s}", .{ artifact_dir, seq, now_ms, attempt, ext });
        if (atomicCreateFile(a, io, path, raw, .fromMode(0o600))) |_| {
            return path;
        } else |err| {
            a.free(path);
            if (err != error.PathAlreadyExists) return err;
        }
    }
    return error.PathAlreadyExists;
}

/// Maps an MCP `CallToolResult` JSON string into a Python value JSON string per §4.5.
pub fn mapCallResult(
    a: Allocator,
    io: std.Io,
    artifact_dir: []const u8,
    seq: u64,
    raw_json: []const u8,
) !MappedResult {
    if (raw_json.len > client_mod.MAX_RESULT_BYTES) {
        return .{ .mcp_err = try std.fmt.allocPrint(a, "MCP tool result exceeds 8MB limit ({d} bytes)", .{raw_json.len}) };
    }
    var parsed = std.json.parseFromSlice(std.json.Value, a, raw_json, .{}) catch {
        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try frames.writeJsonString(&aw.writer, raw_json);
        return .{ .ok = try aw.toOwnedSlice() };
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        return .{ .ok = try frames.stringifyValue(a, parsed.value) };
    }
    const obj = parsed.value.object;

    if (frames.getBoolField(obj, "isError") orelse false) {
        var msg_w: std.Io.Writer.Allocating = .init(a);
        defer msg_w.deinit();
        if (obj.get("content")) |cv| {
            if (cv == .array) {
                for (cv.array.items) |item| {
                    if (item != .object) continue;
                    if (frames.getStringField(item.object, "text")) |t| {
                        if (msg_w.written().len > 0) try msg_w.writer.writeByte('\n');
                        try msg_w.writer.writeAll(t);
                    }
                }
            }
        }
        if (msg_w.written().len == 0) try msg_w.writer.writeAll(raw_json);
        return .{ .mcp_err = try a.dupe(u8, msg_w.written()) };
    }

    if (obj.get("structuredContent")) |sc| {
        if (sc != .null) {
            return .{ .ok = try frames.stringifyValue(a, sc) };
        }
    }

    const content_val = obj.get("content") orelse return .{ .ok = try a.dupe(u8, "[]") };
    if (content_val != .array) return .{ .ok = try frames.stringifyValue(a, content_val) };
    const items = content_val.array.items;

    if (items.len == 1 and items[0] == .object) {
        const b = items[0].object;
        if (std.mem.eql(u8, frames.getStringField(b, "type") orelse "", "text")) {
            const text = frames.getStringField(b, "text") orelse "";
            var aw: std.Io.Writer.Allocating = .init(a);
            errdefer aw.deinit();
            try frames.writeJsonString(&aw.writer, text);
            return .{ .ok = try aw.toOwnedSlice() };
        }
    }

    var arr_w: std.Io.Writer.Allocating = .init(a);
    errdefer arr_w.deinit();
    try arr_w.writer.writeByte('[');
    var blob_idx: u64 = 0;
    for (items, 0..) |item, i| {
        if (i > 0) try arr_w.writer.writeByte(',');
        if (item != .object) {
            const s = try frames.stringifyValue(a, item);
            defer a.free(s);
            try arr_w.writer.writeAll(s);
            continue;
        }
        const b = item.object;
        const btype = frames.getStringField(b, "type") orelse "";
        if (std.mem.eql(u8, btype, "image") or std.mem.eql(u8, btype, "audio")) {
            const data = frames.getStringField(b, "data") orelse "";
            const mime = frames.getStringField(b, "mimeType") orelse "application/octet-stream";
            const file_path = try saveBase64Artifact(a, io, artifact_dir, seq * 100 + blob_idx, mime, data);
            defer a.free(file_path);
            blob_idx += 1;
            var o = try frames.JsonObject.init(a);
            defer o.deinit();
            try o.str("type", btype);
            try o.str("path", file_path);
            try o.str("mime_type", mime);
            const obj_s = try o.finish();
            defer a.free(obj_s);
            try arr_w.writer.writeAll(obj_s);
        } else if (std.mem.eql(u8, btype, "resource")) {
            if (frames.getObjectField(b, "resource")) |robj| {
                if (frames.getStringField(robj, "blob")) |blob| {
                    const mime = frames.getStringField(robj, "mimeType") orelse "application/octet-stream";
                    const file_path = try saveBase64Artifact(a, io, artifact_dir, seq * 100 + blob_idx, mime, blob);
                    defer a.free(file_path);
                    blob_idx += 1;
                    var o = try frames.JsonObject.init(a);
                    defer o.deinit();
                    try o.str("type", "resource");
                    try o.str("path", file_path);
                    try o.str("mime_type", mime);
                    if (frames.getStringField(robj, "uri")) |uri| try o.str("uri", uri);
                    const obj_s = try o.finish();
                    defer a.free(obj_s);
                    try arr_w.writer.writeAll(obj_s);
                    continue;
                }
            }
            const s = try frames.stringifyValue(a, item);
            defer a.free(s);
            try arr_w.writer.writeAll(s);
        } else {
            const s = try frames.stringifyValue(a, item);
            defer a.free(s);
            try arr_w.writer.writeAll(s);
        }
    }
    try arr_w.writer.writeByte(']');
    return .{ .ok = try arr_w.toOwnedSlice() };
}

test "mapCallResult maps text, structuredContent, isError, binary artifacts, and 8MB cap" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const art_dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(art_dir);

    var r1 = try mapCallResult(a, io, art_dir, 1, "{\"content\":[{\"type\":\"text\",\"text\":\"hello\"}]}");
    defer r1.deinit(a);
    try std.testing.expectEqualStrings("\"hello\"", r1.ok);

    var r2 = try mapCallResult(a, io, art_dir, 2, "{\"structuredContent\":{\"rows\":2},\"content\":[{\"type\":\"text\",\"text\":\"ignored\"}]}");
    defer r2.deinit(a);
    try std.testing.expectEqualStrings("{\"rows\":2}", r2.ok);

    var r3 = try mapCallResult(a, io, art_dir, 3, "{\"isError\":true,\"content\":[{\"type\":\"text\",\"text\":\"bad sql\"}]}");
    defer r3.deinit(a);
    try std.testing.expectEqualStrings("bad sql", r3.mcp_err);

    var r4 = try mapCallResult(a, io, art_dir, 4, "{\"content\":[{\"type\":\"text\",\"text\":\"cap\"},{\"type\":\"image\",\"data\":\"aGk=\",\"mimeType\":\"image/png\"}]}");
    defer r4.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, r4.ok, ".png") != null);
    const expected_file = try std.fmt.allocPrint(a, "{s}/mcp/400.png", .{art_dir});
    defer a.free(expected_file);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, expected_file, a, .limited(64));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("hi", bytes);

    // Calling again with the same seq (e.g. after daemon restart) must not overwrite 400.png.
    var r4b = try mapCallResult(a, io, art_dir, 4, "{\"content\":[{\"type\":\"image\",\"data\":\"Ynll\",\"mimeType\":\"image/png\"}]}");
    defer r4b.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, r4b.ok, "400.png") == null);
    try std.testing.expect(std.mem.indexOf(u8, r4b.ok, ".png") != null);
    const orig_bytes = try std.Io.Dir.cwd().readFileAlloc(io, expected_file, a, .limited(64));
    defer a.free(orig_bytes);
    try std.testing.expectEqualStrings("hi", orig_bytes);

    const huge = try a.alloc(u8, client_mod.MAX_RESULT_BYTES + 10);
    defer a.free(huge);
    @memset(huge, 'a');
    var r5 = try mapCallResult(a, io, art_dir, 5, huge);
    defer r5.deinit(a);
    try std.testing.expect(r5 == .mcp_err);
    try std.testing.expect(std.mem.indexOf(u8, r5.mcp_err, "8MB") != null);
}
