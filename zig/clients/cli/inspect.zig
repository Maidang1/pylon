//! Read-only workspace/session inspection, and a review in its own conversation.
const std = @import("std");
const core = @import("../shared/client.zig");
const workspace = @import("../../core/git.zig");
const wire = @import("../../core/protocol/wire.zig");
const eq = core.eq;
const field = core.field;
const text = core.text;

const Parsed = struct { json: bool, positional: []const []const u8 };

fn parse(a: std.mem.Allocator, args: []const []const u8) !Parsed {
    var positional: std.ArrayList([]const u8) = .empty;
    var json = false;
    for (args) |arg| {
        if (eq(arg, "--json")) json = true else try positional.append(a, arg);
    }
    return .{ .json = json, .positional = try positional.toOwnedSlice(a) };
}

fn printJson(ctx: *core.Context, value: anytype) !void {
    try ctx.print("{s}\n", .{try core.stringify(ctx.allocator, value)});
}

/// Review results and failures are session events. Model listings carry a request ID.
fn wait(ctx: *core.Context, conn: *core.Connection, kind: wire.Event, request_id: ?[]const u8, timeout_ms: i32, review: bool) !std.json.Value {
    const deadline = std.Io.Timestamp.now(ctx.io, .awake).toMilliseconds() + timeout_ms;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    while (true) {
        _ = scratch.reset(.retain_capacity);
        const remaining = deadline - std.Io.Timestamp.now(ctx.io, .awake).toMilliseconds();
        if (remaining <= 0) break;
        const event = try conn.nextAlloc(scratch.allocator(), @intCast(remaining)) orelse break;
        const event_type = text(event, "type");
        const payload = field(event, "payload");
        if (eq(event_type, "error") and (review or core.integer(event, "seq") == 0)) {
            return ctx.fail(try ctx.allocator.dupe(u8, text(payload, "message")));
        }
        if (!eq(event_type, @tagName(kind))) continue;
        if (request_id) |id| if (!eq(text(payload, "request_id"), id)) continue;
        const encoded = try core.stringify(scratch.allocator(), payload);
        return try std.json.parseFromSliceLeaky(std.json.Value, ctx.allocator, encoded, .{ .allocate = .alloc_always });
    }
    return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Timed out waiting for daemon event {s}", .{@tagName(kind)}));
}

pub fn run(ctx: *core.Context, args: []const []const u8) !u8 {
    const cmd = args[0];
    const opts = try parse(ctx.allocator, args[1..]);
    const is_model = eq(cmd, "model");
    const review = eq(cmd, "review");
    if (if (is_model) opts.positional.len == 0 or opts.positional.len > 2 or !eq(opts.positional[0], "list") else !review and opts.positional.len != 0) {
        return ctx.fail(if (is_model) "Usage: pylon-agent model list [filter] [--json]" else try std.fmt.allocPrint(ctx.allocator, "Usage: pylon-agent {s} [--json]", .{cmd}));
    }
    const selection = if (review) wire.ReviewRequest.parse(ctx.allocator, opts.positional) catch |err| switch (err) {
        error.InvalidReview => return ctx.fail(wire.ReviewRequest.usage),
        else => return err,
    } else null;
    if (eq(cmd, "diff")) {
        const patch = switch (try workspace.diff(ctx.allocator, ctx.io, ctx.paths.workspace, null)) {
            .text => |value| value,
            .failure => |reason| return ctx.fail(reason),
        };
        if (opts.json) try printJson(ctx, .{ .diff = patch }) else try ctx.print("{s}\n", .{if (patch.len == 0) "No workspace changes." else patch});
        return 0;
    }
    var conn = try ctx.connect();
    defer conn.deinit();
    if (is_model) {
        const id = try core.uuid(ctx);
        const launch = ctx.launch_options orelse @import("../../core/protocol/launch.zig").Options{};
        if (launch.offline) return ctx.fail("Model discovery is unavailable offline");
        try conn.sendCommand(.{ .@"config.models.list" = .{ .request_id = id, .provider = launch.provider, .api_key = launch.api_key } });
        const result = try wait(ctx, &conn, .@"config.models.result", id, 60_000, false);
        const message = text(result, "error");
        if (message.len > 0) return ctx.fail(message);
        const filter = try std.ascii.allocLowerString(ctx.allocator, if (opts.positional.len == 2) opts.positional[1] else "");
        var models: std.ArrayList([]const u8) = .empty;
        const entries = field(result, "models");
        if (entries == .array) for (entries.array.items) |entry| {
            if (entry != .string) continue;
            const lower = try std.ascii.allocLowerString(ctx.allocator, entry.string);
            if (std.mem.find(u8, lower, filter) != null) try models.append(ctx.allocator, entry.string);
        };
        if (opts.json) try printJson(ctx, models.items) else try ctx.print("{s}\n", .{try std.mem.join(ctx.allocator, "\n", models.items)});
        return 0;
    }
    if (review) {
        if (!conn.supports_review_target) return ctx.fail(wire.ReviewRequest.restart);
        try conn.sendCommand(.{ .@"session.create" = .{ .title = "Review", .session_id = try core.uuid(ctx) } });
        _ = try conn.waitEvent("session.snapshot");
    } else if (ctx.launch_options != null) {
        _ = try conn.snapshot(null, false);
    } else {
        // Direct latest attachment is intentional: inspection can initialize the
        // first session, while an explicit resume requires an existing session.
        try conn.sendCommand(.{ .@"session.attach" = .{ .session_id = "latest" } });
        _ = try conn.waitEvent("session.snapshot");
    }
    if (eq(cmd, "skills")) {
        try conn.sendCommand(.{ .@"skills.list" = .{} });
        const result = try wait(ctx, &conn, .@"skills.state", null, 5000, false);
        if (opts.json) {
            try printJson(ctx, result);
        } else {
            const skills = field(result, "skills");
            if (skills == .array and skills.array.items.len > 0) {
                for (skills.array.items) |skill| try ctx.print("{s}\t{s}\t{s}\n", .{ text(skill, "name"), text(skill, "visibility"), text(skill, "path") });
            } else try ctx.out("\n");
        }
        return 0;
    }
    if (review) {
        try conn.sendCommand(.{ .@"review.run" = selection.? });
    } else try conn.sendCommand(.{ .@"prompt.inspect" = .{} });
    const result = try wait(ctx, &conn, if (review) .@"review.result" else .@"prompt.instructions", null, if (review) 600_000 else 5000, review);
    if (opts.json) {
        var json = result;
        if (!review) try json.object.put(ctx.allocator, "prompt", field(result, "text"));
        try printJson(ctx, json);
    } else {
        if (!review) {
            const segments = field(result, "segments");
            if (segments == .array) for (segments.array.items) |item| {
                try ctx.print("{s:<8} {s:<12} {s:<26} {d:>7} chars\n", .{ text(item, "kind"), text(item, "name"), text(item, "source"), core.integer(item, "chars") });
            };
            const diagnostics = field(result, "diagnostics");
            if (diagnostics == .array) for (diagnostics.array.items) |diag| {
                if (diag == .string) try ctx.err(try ctx.allocator.print("Warning: {s}\n", .{diag.string}));
            };
            try ctx.print("Cached prefix: {d} bytes\n\n", .{core.integer(result, "cachedPrefixLen")});
        }
        try ctx.print("{s}\n", .{text(result, "text")});
    }
    return 0;
}

test "inspection JSON flag does not consume review instructions or model filters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parse(arena.allocator(), &.{ "focus", "--json", "on correctness" });
    try std.testing.expect(parsed.json);
    try std.testing.expectEqual(@as(usize, 2), parsed.positional.len);
    try std.testing.expectEqualStrings("focus", parsed.positional[0]);
    try std.testing.expectEqualStrings("on correctness", parsed.positional[1]);
}

test "inspection diff uses real git and includes staged, unstaged and untracked changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    const init = try std.process.run(a, io, .{ .argv = &.{ "git", "init", "--quiet" }, .cwd = .{ .path = cwd } });
    try std.testing.expect(init.term.success());
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "ignored\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tracked.txt", .data = "staged\n" });
    const add = try std.process.run(a, io, .{ .argv = &.{ "git", "add", "." }, .cwd = .{ .path = cwd } });
    try std.testing.expect(add.term.success());
    try tmp.dir.writeFile(io, .{ .sub_path = "tracked.txt", .data = "unstaged\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "new file.md", .data = "你好\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ignored", .data = "invisible text\n" });
    const result = try workspace.diff(a, io, cwd, null);
    try std.testing.expect(result == .text);
    for ([_][]const u8{ "Staged changes", "+staged", "Unstaged changes", "-staged", "+unstaged", "Untracked files", "+你好" }) |part|
        try std.testing.expect(std.mem.find(u8, result.text, part) != null);
    try std.testing.expect(std.mem.find(u8, result.text, "invisible text") == null);
}
