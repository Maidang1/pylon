const std = @import("std");
const j = @import("state/state_json.zig");
const git = @import("../../core/git.zig");
const wire = @import("../../core/protocol/wire.zig");
const workspace = @import("workspace.zig");

pub fn command(s: anytype, cmd: []const u8, args: []const u8) !bool {
    if (std.mem.eql(u8, cmd, "/changelog")) {
        try s.notice(if (s.changelog.len > 0) s.changelog else "This build has no recorded commit history.");
    } else if (std.mem.eql(u8, cmd, "/share")) {
        if (!std.mem.eql(u8, args, "gist")) {
            try s.notice("Use /export transcript.md to inspect the content. /share gist sends this conversation and tool output to an unlisted GitHub gist accessible to anyone with its URL.");
        } else if (s.connection != .connected or s.io == null) {
            try s.notice("Sharing requires a daemon connection, GitHub CLI (gh) and an authenticated GitHub account.");
        } else if (!s.share_pending) {
            try s.request("session.transcript", .{});
            s.share_pending = true;
        }
    } else {
        const review = std.mem.eql(u8, cmd, "/review");
        if (!review and !std.mem.eql(u8, cmd, "/diff")) return false;
        try runDiff(s, review, args);
    }
    return true;
}

fn runDiff(s: anytype, review: bool, focus: []const u8) !void {
    var scratch = std.heap.ArenaAllocator.init(s.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var args: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, focus, " \t\r\n");
    while (it.next()) |word| try args.append(a, word);
    const request = wire.ReviewRequest.parse(a, args.items) catch |err| switch (err) {
        error.InvalidReview => return s.notice(wire.ReviewRequest.usage),
        else => return err,
    };
    if (review) {
        if (s.connection != .connected) return s.notice("Connect to pylond first.");
        if (!s.supports_review_target) return s.notice(wire.ReviewRequest.restart);
        return s.request(@tagName(wire.Command.@"review.run"), request);
    }
    const io = s.io orelse return s.notice("Workspace diff requires host Git access.");
    var selection = git.Review{ .request = request };
    const result = selection.patch(a, io, s.workspace, null) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => return s.notice(try a.print("Could not read workspace changes: {s}", .{@errorName(err)})),
    };
    const patch = switch (result) {
        .failure => |reason| return s.notice(if (reason.len != 0) reason else "Git could not read workspace changes."),
        .text => |text| text,
    };
    if (patch.len == 0) return s.notice(if (request.target == .uncommitted) "No workspace changes." else "No changes in the selected review range.");
    try s.notice(patch);
}

pub fn apply(s: anytype, event: []const u8, p: std.json.Value) !bool {
    if (std.mem.eql(u8, event, "session.copied")) {
        s.clipboard = try s.str(j.text(p, "text"));
    } else if (std.mem.eql(u8, event, "session.transcript") and s.share_pending) {
        s.share_pending = false;
        const io = s.io orelse {
            try s.notice("Sharing requires host access to GitHub CLI (gh).");
            return true;
        };
        var scratch = std.heap.ArenaAllocator.init(s.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const result = workspace.publishGist(a, io, s.session_id, j.text(p, "text")) catch |err| {
            switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                error.FileNotFound => try s.notice("Sharing requires GitHub CLI (gh) and an authenticated GitHub account."),
                else => try s.notice(try a.print("Could not share transcript: {s}", .{@errorName(err)})),
            }
            return true;
        };
        try s.notice(result);
    } else return false;
    return true;
}

test "host events own clipboard text and consume only a requested transcript" {
    const State = @import("state/state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    _ = try s.applyLine("{\"type\":\"session.attached\",\"payload\":{\"session_id\":\"s\"}}");
    try std.testing.expect(try s.applyLine("{\"type\":\"session.copied\",\"session_id\":\"s\",\"payload\":{\"text\":\"one\\ntwo\"}}"));
    try std.testing.expectEqualStrings("one\ntwo", s.clipboard.?);

    const transcript = "{\"type\":\"session.transcript\",\"session_id\":\"s\",\"payload\":{\"text\":\"session text\"}}";
    try std.testing.expect(!try s.applyLine(transcript));
    s.connection = .connected;
    s.io = std.testing.io;
    try s.submit("/share gist");
    try s.submit("/share gist");
    try std.testing.expectEqualStrings("{\"type\":\"session.transcript\",\"payload\":{}}\n", s.outbound.items);
    s.io = null;
    try std.testing.expect(!try s.applyLine("{\"type\":\"session.copied\",\"payload\":{\"text\":\"foreign\"},\"session_id\":\"previous\"}"));
    try std.testing.expect(!try s.applyLine("{\"type\":\"session.transcript\",\"payload\":{\"text\":\"foreign\"},\"session_id\":\"previous\"}"));
    _ = try s.applyLine("{\"type\":\"error\",\"payload\":{\"message\":\"unrelated error\"},\"session_id\":\"s\",\"seq\":4}");
    try std.testing.expect(s.share_pending);
    try std.testing.expect(try s.applyLine(transcript));
    try std.testing.expect(!s.share_pending);
    try std.testing.expect(!try s.applyLine(transcript));
    try std.testing.expectEqualStrings("one\ntwo", s.clipboard.?);
    s.io = std.testing.io;
    try s.submit("/share gist");
    _ = try s.applyLine("{\"type\":\"error\",\"payload\":{\"message\":\"session.transcript failed: ReadFailed\"}}");
    try std.testing.expect(!s.share_pending);
    try s.submit("/share gist");
    _ = try s.applyLine("{\"type\":\"session.attached\",\"payload\":{\"session_id\":\"next\"}}");
    try std.testing.expect(!s.share_pending);
    try std.testing.expect(!try s.applyLine(transcript));
}

test "changelog shows the build history even while disconnected" {
    const State = @import("state/state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    try s.submit("/changelog");
    try std.testing.expectEqualStrings("This build has no recorded commit history.", s.entries.items[0].text);
    s.changelog = "Pylon dev · recent commits\n1234abcd Add the native TUI";
    try s.submit("/changelog");
    try std.testing.expectEqualStrings(s.changelog, s.entries.items[1].text);
}

test "workspace diff distinguishes the index, working files and untracked paths" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    const cwd = try dir.realPathFileAlloc(io, ".", a);
    const init = try std.process.run(a, io, .{ .argv = &.{ "git", "init", "--quiet" }, .cwd = .{ .path = cwd } });
    try std.testing.expect(init.term.success());
    try dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "ignored.txt\n" });
    try dir.writeFile(io, .{ .sub_path = "tracked.txt", .data = "staged line\n" });
    const add = try std.process.run(a, io, .{ .argv = &.{ "git", "add", "." }, .cwd = .{ .path = cwd } });
    try std.testing.expect(add.term.success());
    try dir.writeFile(io, .{ .sub_path = "tracked.txt", .data = "edited line\n" });
    try dir.writeFile(io, .{ .sub_path = "new file.md", .data = "untracked line\n" });
    try dir.writeFile(io, .{ .sub_path = "ignored.txt", .data = "ignored contents\n" });

    const patch = (try git.diff(a, io, cwd, null)).text;
    for ([_][]const u8{ "Staged changes\n", "+staged line\n", "Unstaged changes\n", "-staged line\n+edited line\n", "Untracked files\n", "+untracked line\n" }) |part| {
        try std.testing.expect(std.mem.find(u8, patch, part) != null);
    }
    try std.testing.expect(std.mem.find(u8, patch, "ignored contents") == null);
}
