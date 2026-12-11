//! Handle attachment commands on the same prompt draft used for paste and submission.
const std = @import("std");
const Prompt = @import("prompt.zig").Prompt;
const State = @import("state/state.zig").State;
const commands = @import("state/state_commands.zig");

pub fn command(s: *State, prompt: *Prompt, io: std.Io, raw: []const u8) !bool {
    const input = commands.words(@import("../../core/text.zig").trim(raw));
    const video = std.mem.eql(u8, input.first, "/attach-video");
    if (!video and !std.mem.eql(u8, input.first, "/attach")) return false;
    const result = if (video) prompt.attachVideo(io, s.workspace, input.rest) else prompt.attachFile(io, s.workspace, input.rest);
    result catch |err| return report(s, input.first, input.rest, err);
    try prompt.clearText();
    return true;
}

fn report(s: *State, cmd: []const u8, path: []const u8, err: anyerror) !bool {
    const video = std.mem.eql(u8, cmd, "/attach-video");
    const a = s.a();
    const message: []const u8 = switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        error.MissingFilePath => if (video) "Usage: /attach-video <video-file>" else "Usage: /attach <image-file>",
        error.InvalidFileUrl, error.ExpectedLocalFile => try a.print("{s} requires a local file path.", .{cmd}),
        error.FileNotFound => try a.print("File not found: {s}", .{path}),
        error.ExpectedRegularFile => try a.print("Expected a regular file: {s}", .{path}),
        error.UnsupportedImage => if (video)
            try a.print("ffmpeg produced an invalid frame for {s}.", .{path})
        else
            try a.print("Unsupported image: {s}. Expected PNG, JPEG, GIF or WebP.", .{path}),
        error.NeedsFfmpeg => "/attach-video requires ffmpeg on PATH. Install ffmpeg and try again.",
        error.VideoFrameExtractionFailed => try a.print("Could not extract video frames from {s}.", .{path}),
        error.NoVideoFrames => try a.print("No video frames found in {s}.", .{path}),
        else => try a.print("{s} {s}: {s}", .{ cmd, path, @errorName(err) }),
    };
    try s.notice(message);
    return true;
}

test "local attachment commands preserve the draft on errors and serialize ordered image URLs" {
    const io = std.testing.io;
    const native = try @import("opentui").Context.init(std.testing.allocator, io, .{});
    defer native.deinit() catch unreachable;
    var prompt = try Prompt.init(std.testing.allocator, native);
    defer prompt.deinit();
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    state.workspace = try dir.dir.realPathFileAlloc(io, ".", state.a());
    state.connection = .connected;
    const png = "\x89PNG\r\n\x1a\n";
    try dir.dir.writeFile(io, .{ .sub_path = "photo draft.bin", .data = png });
    try dir.dir.writeFile(io, .{ .sub_path = "other", .data = "GIF87a" });
    try dir.dir.writeFile(io, .{ .sub_path = "notes", .data = "not an image" });

    try std.testing.expect(!try command(&state, &prompt, io, "/attachment unused"));
    try prompt.setText("/attach 'photo draft.bin'");
    try std.testing.expect(try command(&state, &prompt, io, prompt.text()));
    try std.testing.expectEqualStrings("", prompt.text());
    try std.testing.expect(try command(&state, &prompt, io, "/attach　other"));
    const images = (try prompt.submission(state.a())).image_urls;
    try std.testing.expectEqual(@as(usize, 2), images.len);
    try std.testing.expectEqualStrings("data:image/png;base64,iVBORw0KGgo=", images[0]);
    try std.testing.expectEqualStrings("data:image/gif;base64,R0lGODdh", images[1]);
    for ([_][2][]const u8{
        .{ "/attach", "Usage: /attach <image-file>" },
        .{ "/attach .", "Expected a regular file: ." },
        .{ "/attach gone", "File not found: gone" },
        .{ "/attach notes", "Unsupported image: notes. Expected PNG, JPEG, GIF or WebP." },
        .{ "/attach-video https://example.org/clip.mp4", "/attach-video requires a local file path." },
    }) |failure| {
        try prompt.setText(failure[0]);
        try std.testing.expect(try command(&state, &prompt, io, prompt.text()));
        try std.testing.expectEqualStrings(failure[0], prompt.text());
        try std.testing.expectEqualStrings(failure[1], state.entries.items[state.entries.items.len - 1].text);
    }
    try std.testing.expectEqual(@as(usize, 0), state.outbound.items.len);

    const image_list = "[\"data:image/png;base64,iVBORw0KGgo=\",\"data:image/gif;base64,R0lGODdh\"]";
    for ([_][]const u8{ "", "/help", "!describe" }) |caption| {
        try prompt.setText(caption);
        const draft = try prompt.submission(state.a());
        try prompt.markPending();
        try state.submitWithImages(draft.text, draft.image_urls);
        const expected = try state.a().print("{{\"type\":\"prompt.submit\",\"payload\":{{\"text\":\"{s}\",\"images\":{s}}}}}\n", .{ caption, image_list });
        try std.testing.expectEqualStrings(expected, state.outbound.items);
        try std.testing.expect(state.pending_turn);
        state.outbound.clearRetainingCapacity();
        _ = try state.applyLine("{\"type\":\"error\",\"payload\":{\"message\":\"busy\"}}");
        try prompt.rejected();
    }
    const draft = try prompt.submission(state.a());
    try prompt.markPending();
    try state.submitWithImages(draft.text, draft.image_urls);
    _ = try state.applyLine("{\"type\":\"turn.accepted\",\"payload\":{}}");
    try std.testing.expect(state.turn_accepted);
    try prompt.accepted();
    try std.testing.expect(!prompt.hasImages());
    state.outbound.clearRetainingCapacity();
    try state.submit("next");
    try std.testing.expectEqualStrings("{\"type\":\"prompt.submit\",\"payload\":{\"text\":\"next\"}}\n", state.outbound.items);
}

test "attach-video samples six JPEGs across the clip in presentation order" {
    const io = std.testing.io;
    const native = try @import("opentui").Context.init(std.testing.allocator, io, .{});
    defer native.deinit() catch unreachable;
    var prompt = try Prompt.init(std.testing.allocator, native);
    defer prompt.deinit();
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    state.workspace = try tmp.dir.realPathFileAlloc(io, ".", state.a());
    const a = state.a();
    const probe = std.process.run(a, io, .{ .argv = &.{ "ffprobe", "-version" } }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    try std.testing.expect(probe.term.success());
    const generated = std.process.run(a, io, .{ .cwd = .{ .path = state.workspace }, .argv = &.{
        "ffmpeg", "-v", "error", "-f",   "lavfi",       "-i", "nullsrc=s=32x24:r=2,geq=lum=16+N*4:cb=128:cr=128",
        "-t",     "18", "-c:v",  "ffv1", "my clip.mkv",
    } }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    try std.testing.expect(generated.term.success());
    try std.testing.expect(try command(&state, &prompt, io, "/attach-video my clip.mkv"));
    const images = (try prompt.submission(a)).image_urls;
    try std.testing.expectEqual(@as(usize, 6), images.len);

    const prefix = "data:image/jpeg;base64,";
    var stream: std.ArrayList(u8) = .empty;
    const decoder = std.base64.standard.Decoder;
    for (images) |url| {
        try std.testing.expect(std.mem.startsWith(u8, url, prefix));
        const encoded = url[prefix.len..];
        try decoder.decode(try stream.addManyAsSlice(a, try decoder.calcSizeForSlice(encoded)), encoded);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "frames.mjpg", .data = stream.items });
    const decoded = try std.process.run(a, io, .{ .cwd = .{ .path = state.workspace }, .argv = &.{
        "ffmpeg", "-v", "error", "-f", "mjpeg", "-i", "frames.mjpg", "-vf", "scale=1:1", "-pix_fmt", "gray", "-f", "rawvideo", "pipe:1",
    } });
    try std.testing.expect(decoded.term.success());
    try std.testing.expectEqual(@as(usize, 6), decoded.stdout.len);
    for (decoded.stdout[0..5], decoded.stdout[1..]) |earlier, later| try std.testing.expect(later > earlier + 15);

    // A failed second decode must leave all six draft images available for submission.
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.mkv", .data = "invalid video" });
    try std.testing.expect(try command(&state, &prompt, io, "/attach-video bad.mkv"));
    try std.testing.expectEqual(@as(usize, 6), (try prompt.submission(a)).image_urls.len);
    try std.testing.expectEqualStrings("Could not extract video frames from bad.mkv.", state.entries.items[state.entries.items.len - 1].text);
}
