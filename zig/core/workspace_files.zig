const std = @import("std");
const process = @import("process.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

fn listFiles(arena: Allocator, io: Io, cwd: []const u8, argv: []const []const u8) !?[]const u8 {
    const result = process.capture(arena, io, .{
        .token = null,
        .cwd = cwd,
        .argv = argv,
        .timeout_ms = 5_000,
        .max_output = 16 * 1024 * 1024,
        .discard_stderr = true,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (result.term.success()) return result.stdout;
    if (std.mem.eql(u8, argv[0], "git")) return null;
    if (result.term == .exited and result.term.exited == 1) return "";
    return error.WorkspaceFileListFailed;
}

fn pathLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const rg_argv = [_][]const u8{ "rg", "--files", "--hidden", "--null", "-g", "!.git" };
const git_argv = [_][]const u8{ "git", "ls-files", "--cached", "--others", "--exclude-standard", "-z", "--", "." };

/// File palette paths, relative to cwd and sorted. All returned storage belongs to arena.
pub fn workspaceFiles(arena: Allocator, io: Io, cwd: []const u8) ![][]const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    const output = try listFiles(arena, io, cwd, &rg_argv) orelse try listFiles(arena, io, cwd, &git_argv);
    if (output) |bytes| {
        var it = std.mem.tokenizeScalar(u8, bytes, 0);
        while (it.next()) |path| try paths.append(arena, path);
    } else {
        var dir = try Io.Dir.cwd().openDir(io, cwd, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| if (entry.kind == .file) {
            try paths.append(arena, try arena.dupe(u8, entry.name));
        };
    }
    std.mem.sort([]const u8, paths.items, {}, pathLess);
    return paths.items;
}

test "workspace file completion sorts relative paths and honors ignore files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const init = try process.capture(a, io, .{
        .token = null,
        .cwd = root,
        .argv = &.{ "git", "init", "-q" },
        .timeout_ms = 5_000,
        .max_output = 64 * 1024,
        .discard_stderr = true,
    });
    try std.testing.expect(init.term.success());
    try tmp.dir.createDirPath(io, "nested");
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "ignored\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ignored", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "nested/file.md", .data = "" });
    const files = try workspaceFiles(a, io, root);
    try std.testing.expectEqual(@as(usize, 2), files.len);
    try std.testing.expectEqualStrings(".gitignore", files[0]);
    try std.testing.expectEqualStrings("nested/file.md", files[1]);
    // Also exercise the git fallback directly so environments without rg stay covered.
    const git_bytes = (try listFiles(a, io, root, &git_argv)).?;
    var git_files: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, git_bytes, 0);
    while (it.next()) |path| try git_files.append(a, path);
    std.mem.sort([]const u8, git_files.items, {}, pathLess);
    try std.testing.expectEqual(@as(usize, 2), git_files.items.len);
    try std.testing.expectEqualStrings(".gitignore", git_files.items[0]);
    try std.testing.expectEqualStrings("nested/file.md", git_files.items[1]);
}
