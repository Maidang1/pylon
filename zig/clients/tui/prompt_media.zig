const std = @import("std");
const builtin = @import("builtin");
const process = @import("../../core/process.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ws = &std.ascii.whitespace;
const types = [_][]const u8{ "png", "jpeg", "gif", "webp" };

pub const Image = struct { url: []const u8, bytes: usize };

pub fn imageFromBytes(a: Allocator, bytes: []const u8) !?Image {
    const mime = if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) "png" else if (std.mem.startsWith(u8, bytes, "\xff\xd8\xff")) "jpeg" else if (std.mem.startsWith(u8, bytes, "GIF87a") or std.mem.startsWith(u8, bytes, "GIF89a")) "gif" else if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) "webp" else return null;
    return try dataUrl(a, bytes, "image", mime);
}

fn dataUrl(a: Allocator, bytes: []const u8, kind: []const u8, mime: []const u8) !Image {
    const encoder = std.base64.standard.Encoder;
    const prefix_len = "data:/".len + kind.len + mime.len + ";base64,".len;
    const url = try a.alloc(u8, prefix_len + encoder.calcSize(bytes.len));
    _ = std.mem.print(url[0..prefix_len], "data:{s}/{s};base64,", .{ kind, mime }) catch unreachable;
    _ = encoder.encode(url[prefix_len..], bytes);
    return .{ .url = url, .bytes = bytes.len };
}

fn imageFromBase64(a: Allocator, encoded: []const u8) !?Image {
    const decoder = std.base64.standard.decoderWithIgnore(ws);
    const bytes = try a.alloc(u8, decoder.calcSizeUpperBound(encoded.len));
    defer a.free(bytes);
    const n = decoder.decode(bytes, encoded) catch return null;
    return imageFromBytes(a, bytes[0..n]);
}

fn unquote(input: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, input, ws);
    if (trimmed.len >= 2 and (trimmed[0] == '\'' or trimmed[0] == '"') and trimmed[trimmed.len - 1] == trimmed[0]) return trimmed[1 .. trimmed.len - 1];
    return trimmed;
}

fn localPath(arena: Allocator, input: []const u8) ![]const u8 {
    const path = unquote(input);
    if (path.len == 0) return error.MissingFilePath;
    if (std.ascii.startsWithIgnoreCase(path, "file://")) {
        const uri = std.Uri.parse(path) catch return error.InvalidFileUrl;
        if (uri.host) |host| if (!std.ascii.eqlIgnoreCase(try host.toRawMaybeAlloc(arena), "localhost")) return error.ExpectedLocalFile;
        const decoded = try uri.path.toRawMaybeAlloc(arena);
        if (!std.fs.path.isAbsolute(decoded) or std.mem.findScalar(u8, decoded, 0) != null) return error.InvalidFileUrl;
        return decoded;
    }
    if (std.mem.find(u8, path, "://") != null) return error.ExpectedLocalFile;
    return std.mem.replaceOwned(u8, arena, path, "\\ ", " ");
}

pub fn imageFromPaste(a: Allocator, io: Io, bytes: []const u8) !?Image {
    if (try imageFromBytes(a, bytes)) |image| return image;
    const trimmed = std.mem.trim(u8, bytes, ws);
    inline for (types) |mime| {
        const prefix = "data:image/" ++ mime ++ ";base64,";
        if (std.ascii.startsWithIgnoreCase(trimmed, prefix)) return imageFromBase64(a, trimmed[prefix.len..]);
    }
    const input = unquote(trimmed);
    if (!(std.fs.path.isAbsolute(input) or std.ascii.startsWithIgnoreCase(input, "file://"))) return null;
    var temp = std.heap.ArenaAllocator.init(a);
    defer temp.deinit();
    const path = localPath(temp.allocator(), input) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => return null,
    };
    const ext = std.fs.path.extension(path);
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp" }) |suffix| {
        if (std.ascii.eqlIgnoreCase(ext, suffix)) break;
    } else return null;
    return loadImage(a, io, path) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => null,
    };
}

fn loadImage(a: Allocator, io: Io, path: []const u8) !Image {
    const dir = Io.Dir.cwd();
    if ((try dir.statFile(io, path, .{})).kind != .file) return error.ExpectedRegularFile;
    const data = try dir.readFileAlloc(io, path, a, .unlimited);
    defer a.free(data);
    return try imageFromBytes(a, data) orelse error.UnsupportedImage;
}

fn mediaPath(arena: Allocator, io: Io, workspace: []const u8, argument: []const u8) ![]const u8 {
    const path = try localPath(arena, argument);
    const resolved = if (std.mem.startsWith(u8, path, "~/")) blk: {
        const home = std.c.getenv("HOME") orelse return error.MissingHomeDirectory;
        break :blk try std.fs.path.join(arena, &.{ std.mem.span(home), path[2..] });
    } else try std.fs.path.resolveAlloc(arena, &.{ workspace, path });
    return Io.Dir.cwd().realPathFileAlloc(io, resolved, arena);
}

pub fn fileImage(a: Allocator, io: Io, workspace: []const u8, argument: []const u8) !Image {
    var temp = std.heap.ArenaAllocator.init(a);
    defer temp.deinit();
    return loadImage(a, io, try mediaPath(temp.allocator(), io, workspace, argument));
}

pub fn fileVideo(a: Allocator, io: Io, workspace: []const u8, argument: []const u8) !Image {
    var temp = std.heap.ArenaAllocator.init(a);
    defer temp.deinit();
    const path = try mediaPath(temp.allocator(), io, workspace, argument);
    const dir = Io.Dir.cwd();
    if ((try dir.statFile(io, path, .{})).kind != .file) return error.ExpectedRegularFile;
    const data = try dir.readFileAlloc(io, path, temp.allocator(), .limited(5 * 1024 * 1024));
    if (data.len >= 12 and std.mem.eql(u8, data[4..8], "ftyp") and std.mem.find(u8, data, "moov") != null and std.mem.find(u8, data, "vide") != null) {
        for ([_][]const u8{ "isom", "iso2", "iso4", "iso5", "iso6", "mp41", "mp42", "avc1", "M4V ", "dash", "mmp4" }) |brand| {
            if (std.mem.eql(u8, data[8..12], brand)) return dataUrl(a, data, "video", "mp4");
        }
    }
    if (std.mem.startsWith(u8, data, "\x1aE\xdf\xa3") and std.mem.find(u8, data[0..@min(128, data.len)], "webm") != null and
        std.mem.find(u8, data, "\x83\x81\x01") != null) return dataUrl(a, data, "video", "webm");
    return error.InvalidVideo;
}

const appkit =
    \\ObjC.import('AppKit');
    \\const image = $.NSImage.alloc.initWithPasteboard($.NSPasteboard.generalPasteboard);
    \\if (!image.isNil()) {
    \\  const bitmap = $.NSBitmapImageRep.imageRepWithData(image.TIFFRepresentation);
    \\  const png = bitmap.representationUsingTypeProperties($.NSBitmapImageFileTypePNG, $({}));
    \\  ObjC.unwrap(png.base64EncodedStringWithOptions(0));
    \\}
;

pub fn clipboardImage(a: Allocator, io: Io) !Image {
    const max_output = 64 * 1024 * 1024;
    if (builtin.os.tag == .macos) {
        const r = try process.capture(a, io, .{
            .token = null,
            .argv = &.{ "osascript", "-l", "JavaScript", "-e", appkit },
            .timeout_ms = 5_000,
            .max_output = max_output,
            .discard_stderr = true,
        });
        defer a.free(r.stdout);
        defer a.free(r.stderr);
        if (r.term.success()) if (try imageFromBase64(a, r.stdout)) |image| return image;
    } else if (builtin.os.tag == .linux) {
        const wayland = if (std.c.getenv("WAYLAND_DISPLAY")) |v| v[0] != 0 else if (std.c.getenv("XDG_SESSION_TYPE")) |v| std.mem.eql(u8, std.mem.span(v), "wayland") else false;
        inline for (types) |subtype| {
            const mime = "image/" ++ subtype;
            const argv: []const []const u8 = if (wayland) &.{ "wl-paste", "--type", mime, "--no-newline" } else &.{ "xclip", "-selection", "clipboard", "-t", mime, "-o" };
            const r = process.capture(a, io, .{
                .token = null,
                .argv = argv,
                .timeout_ms = 5_000,
                .max_output = max_output,
                .discard_stderr = true,
            }) catch |e| switch (e) {
                error.FileNotFound => return if (wayland) error.NeedsWlPaste else error.NeedsXclip,
                else => return e,
            };
            defer a.free(r.stdout);
            defer a.free(r.stderr);
            if (r.term.success()) if (try imageFromBytes(a, r.stdout)) |image| return image;
        }
    }
    return error.NoClipboardImage;
}

fn samplingInterval(arena: Allocator, io: Io, path: []const u8, count: u8) !f64 {
    const r = process.capture(arena, io, .{
        .token = null,
        .argv = &.{ "ffprobe", "-v", "error", "-protocol_whitelist", "file,pipe", "-select_streams", "V:0", "-show_entries", "stream=duration:format=duration", "-of", "default=noprint_wrappers=1:nokey=1", path },
        .timeout_ms = 5_000,
        .discard_stderr = true,
    }) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => return 2,
    };
    if (!r.term.success()) return 2;
    var values = std.mem.tokenizeAny(u8, r.stdout, ws);
    while (values.next()) |value| {
        const duration = std.fmt.parseFloat(f64, value) catch continue;
        if (std.math.isFinite(duration) and duration > 0) return duration / @as(f64, @floatFromInt(count));
    }
    return 2;
}

/// Returns up to six images in chronological order. All results belong to arena.
pub fn videoFrames(arena: Allocator, io: Io, workspace: []const u8, argument: []const u8) ![]Image {
    return sampleVideo(arena, io, workspace, argument, 6);
}

pub fn sampleVideo(arena: Allocator, io: Io, workspace: []const u8, argument: []const u8, count: u8) ![]Image {
    if (count == 0 or count > 12) return error.InvalidFrameCount;
    const dir = Io.Dir.cwd();
    const path = try mediaPath(arena, io, workspace, argument);
    if ((try dir.statFile(io, path, .{})).kind != .file) return error.ExpectedRegularFile;
    var random: [12]u8 = undefined;
    io.random(&random);
    const tmpdir = if (std.c.getenv("TMPDIR")) |v| std.mem.span(v) else "/tmp";
    const folder = try std.fs.path.join(arena, &.{ tmpdir, try arena.print("pylon-frames-{x}", .{&random}) });
    try dir.createDir(io, folder, .fromMode(0o700));
    defer dir.deleteTree(io, folder) catch {};
    const filter = try arena.print("setpts=PTS-STARTPTS,select='gte(t,selected_n*{d})',scale='min(iw,1024)':'min(ih,1024)':force_original_aspect_ratio=decrease", .{try samplingInterval(arena, io, path, count)});
    const r = process.capture(arena, io, .{
        .token = null,
        .cwd = folder,
        .argv = &.{ "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-protocol_whitelist", "file,pipe", "-i", path, "-map", "0:V:0", "-vf", filter, "-fps_mode", "vfr", "-frames:v", try arena.print("{d}", .{count}), "-c:v", "mjpeg", "-q:v", "4", "frame-%02d.jpg" },
        .timeout_ms = 60_000,
        .discard_stderr = true,
    }) catch |e| switch (e) {
        error.FileNotFound => return error.NeedsFfmpeg,
        else => return e,
    };
    if (!r.term.success()) return error.VideoFrameExtractionFailed;
    var frames: std.ArrayList(Image) = .empty;
    for (1..count + 1) |i| {
        const file = try arena.print("{s}/frame-{d:0>2}.jpg", .{ folder, i });
        const image = loadImage(arena, io, file) catch |e| switch (e) {
            error.FileNotFound => break,
            else => return e,
        };
        try frames.append(arena, image);
    }
    if (frames.items.len == 0) return error.NoVideoFrames;
    return frames.items;
}

test "binary, data URL, quoted file, and percent-encoded file URL paste" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gif = "GIF89a\x02";
    try tmp.dir.writeFile(io, .{ .sub_path = "My Image.gif", .data = gif });
    const path = try tmp.dir.realPathFileAlloc(io, "My Image.gif", a);
    const url = "data:image/gif;base64,R0lGODlhAg==";
    const inputs = [_][]const u8{ gif, url, " DATA:IMAGE/PNG;BASE64,R0lGODlhAg==\n", try a.print("\"{s}\"", .{path}), try a.print("file://{s}", .{try std.mem.replaceOwned(u8, a, path, " ", "%20")}) };
    for (inputs) |input| {
        const image = (try imageFromPaste(a, io, input)) orelse return error.MissingImage;
        try std.testing.expectEqualStrings(url, image.url);
        try std.testing.expectEqual(gif.len, image.bytes);
    }
    try std.testing.expect((try imageFromPaste(a, io, "data:image/png;base64,SGVsbG8=")) == null);
    try std.testing.expect((try imageFromPaste(a, io, "/missing-image.jpg")) == null);
}

test "media commands require local regular files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.ExpectedLocalFile, fileImage(a, std.testing.io, ".", "https://example.com/cat.png"));
    try std.testing.expectError(error.MissingFilePath, videoFrames(a, std.testing.io, ".", ""));
    try std.testing.expectError(error.ExpectedLocalFile, fileImage(a, std.testing.io, ".", "file://otherhost/foo.png"));
}
