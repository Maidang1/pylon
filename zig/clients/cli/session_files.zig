//! Session selectors used by both the TUI launcher and headless execution.
const std = @import("std");
const core = @import("../shared/client.zig");
const eq = core.eq;
const Context = core.Context;

pub const isPath = @import("../shared/session_row.zig").isPath;

pub fn absolute(ctx: *Context, selector: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, selector, "~/")) {
        const home = ctx.env.get("HOME") orelse return error.MissingHome;
        return std.fs.path.resolve(ctx.allocator, &.{ home, selector[2..] });
    }
    return core.path(ctx, selector);
}

/// Resolve the file first. A plain resume follows the saved project's cwd.
/// Explicit --cwd, worktrees, imports and forks use the caller's workspace.
pub fn sourcePath(ctx: *Context, selector: []const u8, follow: bool) ![]const u8 {
    const path = try absolute(ctx, selector);
    if (!follow or ctx.workspace_override or !std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".jsonl")) return path;
    const file = try std.Io.Dir.cwd().openFile(ctx.io, path, .{});
    defer file.close(ctx.io);
    var buffer: [16 * 1024]u8 = undefined;
    var reader = file.reader(ctx.io, &buffer);
    var line: std.Io.Writer.Allocating = .init(ctx.allocator);
    _ = reader.interface.streamDelimiter(&line.writer, '\n') catch |err| switch (err) {
        error.EndOfStream => line.written().len,
        else => return err,
    };
    const header = try std.json.parseFromSliceLeaky(std.json.Value, ctx.allocator, line.written(), .{});
    if (!eq(core.text(header, "type"), "session")) return path;
    const saved = core.text(header, if (core.field(header, "cwd") == .string) "cwd" else "workspace");
    if (saved.len == 0) return path;
    var dir = std.Io.Dir.cwd().openDir(ctx.io, saved, .{}) catch
        return ctx.fail(try ctx.allocator.print("Saved session directory is unavailable: {s}. Supply --cwd to reopen elsewhere.", .{saved}));
    defer dir.close(ctx.io);
    ctx.paths.workspace = try dir.realPathFileAlloc(ctx.io, ".", ctx.allocator);
    return path;
}

pub fn importFile(conn: *core.Connection, path: []const u8, resuming: bool, title: ?[]const u8) !std.json.Value {
    try conn.sendCommand(.{ .@"session.import" = .{ .path = path, .@"resume" = resuming, .title = title } });
    return conn.waitEvent("session.snapshot");
}

pub fn forkIntoWorkspace(conn: *core.Connection, source: []const u8, title: ?[]const u8, turn_id: ?i64) !std.json.Value {
    if (eq(source, "latest")) _ = try conn.snapshot(source, false);
    try conn.sendCommand(.{ .@"session.fork" = .{
        .source_session_id = if (eq(source, "latest")) null else source,
        .turn_id = turn_id,
        .title = title,
    } });
    return conn.waitEvent("session.snapshot");
}

test "session selectors distinguish paths from Pylon IDs and expand home" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", "/home/local");
    var ctx: Context = .{
        .allocator = a,
        .io = std.testing.io,
        .env = &env,
        .paths = .{ .home = "", .socket = "", .workspace = "/project", .binary = "", .python = "" },
    };
    try std.testing.expect(!isPath("sess-42"));
    try std.testing.expect(isPath("session.jsonl"));
    try std.testing.expect(isPath("branch copy.MD"));
    try std.testing.expectEqualStrings("/home/local/old.jsonl", try absolute(&ctx, "~/old.jsonl"));
    try std.testing.expectEqualStrings("/project/old.jsonl", try absolute(&ctx, "old.jsonl"));
}
