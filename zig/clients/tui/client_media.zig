//! Handle attachment commands on the same prompt draft used for paste and submission.
const std = @import("std");
const Prompt = @import("prompt.zig").Prompt;
const State = @import("state/state.zig").State;
const commands = @import("state/state_commands.zig");

fn supportsVideo(s: *State) bool {
    // config.get includes the effective protocol of a saved provider profile.
    const provider = @import("state/state_json.zig").text(s.panels.config(), "provider");
    if (provider.len != 0) return std.mem.eql(u8, provider, "google");
    const opts = s.launch_options orelse return false;
    return @import("../../core/provider_auth.zig").Protocol.alias(opts.provider orelse "") == .google;
}

pub fn command(s: *State, prompt: *Prompt, io: std.Io, raw: []const u8) !bool {
    const input = commands.words(@import("../../core/text.zig").trim(raw));
    const video = std.mem.eql(u8, input.first, "/attach-video");
    if (!video and !std.mem.eql(u8, input.first, "/attach") and !std.mem.eql(u8, input.first, "/attach-image")) return false;
    if (video) {
        const option = commands.words(input.rest);
        const native = std.mem.eql(u8, option.first, "--native");
        const sampling = std.mem.eql(u8, option.first, "--frames");
        const supported = !sampling and supportsVideo(s);
        if (native and !supported) return report(s, input.first, input.rest, error.UnsupportedVideo);
        const args = commands.words(option.rest);
        const count = if (sampling) std.fmt.parseInt(u8, args.first, 10) catch 0 else 6;
        const path = if (sampling) args.rest else if (native) option.rest else input.rest;
        const before = prompt.chips.items.len;
        if (supported) {
            prompt.attachNativeVideo(io, s.workspace, path) catch |err| return report(s, input.first, path, err);
        } else {
            prompt.attachVideo(io, s.workspace, path, count) catch |err| return report(s, input.first, path, err);
            try s.noticeFmt("{s}Attached {d} sampled frames in time order without audio.", .{ if (sampling) @as([]const u8, "") else "Native video unavailable. ", prompt.chips.items.len - before });
        }
    } else if (std.mem.eql(u8, input.rest, "--clipboard")) {
        if (!try clipboard(s, prompt, io)) return true;
    } else {
        prompt.attachFile(io, s.workspace, input.rest) catch |err| return report(s, input.first, input.rest, err);
    }
    try prompt.clearText();
    return true;
}

pub fn clipboard(s: *State, prompt: *Prompt, io: std.Io) !bool {
    prompt.pasteClipboard(io) catch |err| {
        _ = try report(s, "/attach", "--clipboard", err);
        return false;
    };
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
        error.InvalidFrameCount => "Usage: /attach-video --frames N <file> (N from 1 to 12).",
        error.UnsupportedVideo => "Native video input is unavailable with this provider. Use /attach-video --frames 6 <file> to sample images.",
        error.InvalidVideo, error.StreamTooLong => "Native input requires an MP4 or WebM clip up to 5 MiB. Use /attach-video --frames 6 <file> to sample images.",
        error.NoClipboardImage => "No supported image on the clipboard. Copy an image or use /attach <file>.",
        error.NeedsWlPaste => "Install wl-clipboard or use /attach <file>.",
        error.NeedsXclip => "Install xclip or use /attach <file>.",
        error.Timeout => if (video) "Video extraction timed out. Try a shorter clip." else "Clipboard read timed out. Try /attach <file>.",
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

test "Gemini attach-video sends the original clip unless explicitly sampling frames" {
    const io = std.testing.io;
    const native = try @import("opentui").Context.init(std.testing.allocator, io, .{});
    defer native.deinit() catch unreachable;
    var prompt = try Prompt.init(std.testing.allocator, native);
    defer prompt.deinit();
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = state.a();
    state.workspace = try tmp.dir.realPathFileAlloc(io, ".", a);
    const clip = std.process.run(a, io, .{ .cwd = .{ .path = state.workspace }, .argv = &.{
        "ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=blue:s=32x24:r=2", "-t", "1", "-c:v", "mpeg4", "my clip.mp4",
    } }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    try std.testing.expect(clip.term.success());
    _ = try state.applyLine("{\"type\":\"config.snapshot\",\"payload\":{\"provider\":\"google\",\"provider_id\":\"saved\"}}");
    try std.testing.expect(try command(&state, &prompt, io, "/attach-video 'my clip.mp4'"));
    try std.testing.expect(try command(&state, &prompt, io, "/attach-video --native my clip.mp4"));
    try std.testing.expect(try command(&state, &prompt, io, "/attach-video --frames 1 my clip.mp4"));
    const urls = (try prompt.submission(a)).image_urls;
    try std.testing.expectEqual(3, urls.len);
    try std.testing.expect(std.mem.startsWith(u8, try prompt.chips.items[0].label(a), "[Video #"));
    try std.testing.expect(std.mem.startsWith(u8, urls[0], "data:video/mp4;base64,"));
    try std.testing.expectEqualStrings(urls[0], urls[1]);
    try std.testing.expect(std.mem.startsWith(u8, urls[2], "data:image/jpeg;base64,"));
}

test "attachment groups preserve order, reject native video and keep mixed pastes as text" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const native = try @import("opentui").Context.init(a, io, .{});
    defer native.deinit() catch unreachable;
    var prompt = try Prompt.init(a, native);
    defer prompt.deinit();
    var state = State.init(a);
    defer state.deinit();
    state.workspace = try tmp.dir.realPathFileAlloc(io, ".", state.a());
    try tmp.dir.writeFile(io, .{ .sub_path = "one.gif", .data = "GIF87a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "two.png", .data = "\x89PNG\r\n\x1a\n" });
    try std.testing.expect(try command(&state, &prompt, io, "/attach-image one.gif"));
    try prompt.paste(io, try state.a().print("file://{s}/two.png\r\n{s}/one.gif", .{ state.workspace, state.workspace }));
    const urls = (try prompt.submission(state.a())).image_urls;
    try std.testing.expectEqual(3, urls.len);
    try std.testing.expectEqualStrings(urls[0], urls[2]);
    try std.testing.expect(std.mem.startsWith(u8, urls[1], "data:image/png"));
    const prose = try state.a().print("{s}/one.gif\nPlease inspect this", .{state.workspace});
    try prompt.paste(io, prose);
    try std.testing.expectEqualStrings(prose, prompt.text());
    try std.testing.expectEqual(3, prompt.chips.items.len);
    try prompt.setText("/attach-video --native demo.mp4");
    try std.testing.expect(try command(&state, &prompt, io, prompt.text()));
    try std.testing.expect(std.mem.find(u8, state.entries.items[0].text, "--frames 6") != null);
    try std.testing.expectEqualStrings("/attach-video --native demo.mp4", prompt.text());
    try std.testing.expect(try command(&state, &prompt, io, "/attach-video --frames 0 demo.mp4"));
    try std.testing.expectEqual(3, prompt.chips.items.len);
    try std.testing.expectEqual(0, state.outbound.items.len);
}
