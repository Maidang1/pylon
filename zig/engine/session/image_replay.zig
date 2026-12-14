//! Private attachments for display events. Model items have a different
//! lifetime and call ID, and a direct Python cell has no model output item.
const std = @import("std");
const frames = @import("../../core/protocol/frames.zig");
const fs = @import("../../core/fs.zig");
const Image = @import("../../core/image_url.zig").Image;
const Session = @import("session.zig").Session;
const S = []const u8;
const V = std.json.Value;
const A = std.mem.Allocator;

pub fn emitUser(s: *Session, text: S, item: ?S) void {
    if (item) |raw| {
        var arena = std.heap.ArenaAllocator.init(s.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const prompt = userImages(a, raw) catch |err| blk: {
            std.log.warn("Could not extract prompt images: {s}", .{@errorName(err)});
            break :blk Prompt{};
        };
        if (prompt.images.len != 0) {
            // prompt.submit adds a display prefix. Queued input uses the
            // literal caption, which can itself start with "[Images: N] ".
            const payload = frames.encodePayload(a, .{
                .text = text,
                .image_count = prompt.images.len,
                .image_caption_wrapped = !std.mem.eql(u8, text, prompt.caption),
            }) catch return;
            return s.emitJsonWithImages(.@"user.message", payload, true, prompt.images);
        }
    }
    s.emitEvent(.{ .@"user.message" = .{ .text = text } }, true);
}

const Prompt = struct { caption: S = "", images: []const V = &.{} };

fn userImages(a: A, raw: S) !Prompt {
    const item = try std.json.parseFromSliceLeaky(V, a, raw, .{});
    const content = item.object.get("content") orelse return .{};
    if (content != .array) return .{};
    var caption: S = "";
    var images: std.ArrayList(V) = .empty;
    for (content.array.items) |part| {
        if (part != .object) continue;
        const kind = frames.getStringField(part.object, "type") orelse continue;
        if (std.mem.eql(u8, kind, "input_text")) caption = frames.getStringField(part.object, "text") orelse "";
        if (!std.mem.eql(u8, kind, "input_image")) continue;
        const url = frames.getStringField(part.object, "image_url") orelse continue;
        try images.append(a, .{ .string = url });
    }
    return .{ .caption = caption, .images = images.items };
}

fn path(a: A, dir: S, seq: u64) !S {
    return a.print("{s}/attachments/{d}.json", .{ dir, seq });
}

pub fn save(s: *Session, seq: u64, images: []const V) !void {
    const a = s.allocator;
    const file = try path(a, s.artifact_dir, seq);
    defer a.free(file);
    const bytes = try std.json.Stringify.valueAlloc(a, images, .{});
    defer a.free(bytes);
    try fs.atomicWriteFile(a, s.rt.io, file, bytes, .fromMode(0o600));
}

pub fn copyAttachment(source: *Session, from: u64, destination: *Session, to: u64) !void {
    const a = source.allocator;
    const src = try path(a, source.artifact_dir, from);
    defer a.free(src);
    const bytes = std.Io.Dir.cwd().readFileAlloc(source.rt.io, src, a, .unlimited) catch |err| switch (err) {
        // Keep the same unavailable-image marker as the source.
        error.FileNotFound => return,
        else => return err,
    };
    defer a.free(bytes);
    const dst = try path(a, destination.artifact_dir, to);
    defer a.free(dst);
    try fs.atomicWriteFile(a, destination.rt.io, dst, bytes, .fromMode(0o600));
}

// Only called for an opted-in socket. Never interpret a path from a journal
// row, and never forward arbitrary JSON or a file name as an image.
pub fn hydrate(a: A, s: *Session, frame: S) !?[]u8 {
    if (std.mem.indexOf(u8, frame, "\"image_count\":") == null) return null;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const envelope = try std.json.parseFromSliceLeaky(V, tmp, frame, .{});
    const kind = frames.getStringField(envelope.object, "type") orelse return null;
    if (!std.mem.eql(u8, kind, "ptc.exec_end") and !std.mem.eql(u8, kind, "user.message")) return null;
    const seq = frames.getIntField(envelope.object, "seq") orelse return null;
    if (seq <= 0) return null;
    const payload = envelope.object.getPtr("payload") orelse return null;
    if (payload.* != .object) return null;
    const count = frames.getIntField(payload.object, "image_count") orelse return null;
    if (count <= 0) return null;
    const file = try path(tmp, s.artifact_dir, @intCast(seq));
    const bytes = try std.Io.Dir.cwd().readFileAlloc(s.rt.io, file, tmp, .unlimited);
    const urls = try std.json.parseFromSliceLeaky(V, tmp, bytes, .{});
    if (urls != .array or urls.array.items.len != count) return error.InvalidImages;
    for (urls.array.items) |url| {
        if (url != .string) return error.InvalidImage;
        _ = try Image.parse(url.string);
    }
    try payload.object.put(tmp, "images", urls);
    return try frames.stringifyValue(a, envelope);
}
