const std = @import("std");
const policy = @import("../../policy/policy.zig");

const Allocator = std.mem.Allocator;
pub const MAX_CONTEXT_BYTES = 128 * 1024;

/// The workspace is the boundary for project-supplied paths. Personal files
/// come from the daemon's configured home, including when --home is used.
pub fn write(
    a: Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    diagnostics: *std.ArrayList([]u8),
    home: []const u8,
    workspace: []const u8,
) !void {
    var ctx = Loader{ .a = a, .io = io, .out = out, .diagnostics = diagnostics };
    try ctx.instructions(home);
    try ctx.rules(home, "rules");
    try ctx.project(workspace);
}

/// Return additional instructions between the workspace root (exclusive) and
/// the selected directory (inclusive), with the nearest instructions last.
pub fn forDirectory(a: Allocator, io: std.Io, workspace: []const u8, directory: []const u8) ![]u8 {
    var target = try policy.resolvePath(a, io, workspace, directory);
    defer target.deinit(a);
    if (!target.inside) return error.OutsideWorkspace;
    const st = try std.Io.Dir.cwd().statFile(io, target.real, .{});
    if (st.kind != .directory) return error.NotDir;
    const root = try std.Io.Dir.realPathFileAbsoluteAlloc(io, workspace, a);
    defer a.free(root);
    var dirs: std.ArrayList([]const u8) = .empty;
    defer dirs.deinit(a);
    var path: []const u8 = target.real;
    while (!std.mem.eql(u8, path, root)) {
        try dirs.append(a, path);
        path = std.fs.path.dirname(path) orelse return error.OutsideWorkspace;
    }
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    var diags: std.ArrayList([]u8) = .empty;
    defer {
        for (diags.items) |d| a.free(d);
        diags.deinit(a);
    }
    var ctx = Loader{ .a = a, .io = io, .out = &out.writer, .diagnostics = &diags };
    var it = std.mem.reverseIterator(dirs.items);
    while (it.next()) |dir| try ctx.project(dir);
    for (diags.items) |d| try out.writer.print("\n{s}\n", .{d});
    return out.toOwnedSlice();
}

const Loader = struct {
    a: Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    diagnostics: *std.ArrayList([]u8),
    remaining: usize = MAX_CONTEXT_BYTES,

    fn warn(self: *Loader, path: []const u8, reason: []const u8) !void {
        const msg = try std.fmt.allocPrint(self.a, "Skipped context {s}: {s}", .{ path, reason });
        errdefer self.a.free(msg);
        try self.diagnostics.append(self.a, msg);
    }

    fn project(self: *Loader, base: []const u8) !void {
        try self.instructions(base);
        try self.rules(base, ".pylon/rules");
        try self.rules(base, ".claude/rules");
    }

    fn instructions(self: *Loader, base: []const u8) !void {
        for ([_][]const u8{ "AGENTS.override.md", "AGENTS.md", "CLAUDE.md", ".claude/CLAUDE.md" }) |name| {
            if (try self.file(base, name, false)) break;
        }
    }

    fn rules(self: *Loader, base: []const u8, directory: []const u8) !void {
        var root = try policy.resolvePath(self.a, self.io, base, directory);
        defer root.deinit(self.a);
        if (!root.inside) return self.warn(root.full, "directory resolves outside its root");
        var dir = std.Io.Dir.cwd().openDir(self.io, root.real, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return self.warn(root.full, @errorName(err)),
        };
        defer dir.close(self.io);
        var walker = try dir.walk(self.a);
        defer walker.deinit();
        var paths: std.ArrayList([]const u8) = .empty;
        defer {
            for (paths.items) |p| self.a.free(p);
            paths.deinit(self.a);
        }
        while (true) {
            const entry = (walker.next(self.io) catch |err| {
                try self.warn(root.full, @errorName(err));
                break;
            }) orelse break;
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            if (!std.mem.endsWith(u8, entry.path, ".md")) continue;
            const path = try std.fs.path.join(self.a, &.{ directory, entry.path });
            errdefer self.a.free(path);
            try paths.append(self.a, path);
        }
        std.mem.sort([]const u8, paths.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        for (paths.items) |path| _ = try self.file(base, path, true);
    }

    fn file(self: *Loader, base: []const u8, name: []const u8, rule: bool) !bool {
        var path = try policy.resolvePath(self.a, self.io, base, name);
        defer path.deinit(self.a);
        if (!path.inside) {
            try self.warn(path.full, "file resolves outside its root");
            return false;
        }
        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, path.real, self.a, .limited(MAX_CONTEXT_BYTES)) catch |err| {
            if (err != error.FileNotFound) try self.warn(path.full, @errorName(err));
            return false;
        };
        defer self.a.free(raw);
        var content = std.mem.trim(u8, raw, " \t\r\n");
        if (content.len == 0) return false;
        if (!std.unicode.utf8ValidateSlice(content)) {
            try self.warn(path.full, "invalid UTF-8");
            return false;
        }
        // Claude rules with frontmatter can be conditional. Advertise their
        // selector so the model reads the body only when working on a match.
        var scoped = false;
        if (rule) {
            var lines = std.mem.splitScalar(u8, content, '\n');
            if (std.mem.eql(u8, std.mem.trimEnd(u8, lines.first(), "\r"), "---")) {
                const start = lines.index orelse content.len;
                while (lines.index) |line_start| {
                    const line = std.mem.trimEnd(u8, lines.next().?, "\r");
                    if (std.mem.eql(u8, line, "---")) {
                        if (scoped) content = content[start..line_start];
                        break;
                    }
                    if (std.mem.startsWith(u8, line, "paths:")) scoped = true;
                } else {
                    try self.warn(path.full, "unterminated rule frontmatter");
                    return false;
                }
            }
        }
        if (content.len > self.remaining) {
            try self.warn(path.full, "combined context exceeds 128 KiB");
            return true;
        }
        self.remaining -= content.len;
        if (scoped) {
            try self.out.print("\n## Conditional rule ({s})\nRead this file with fs.read when working on a path matching its selector:\n{s}\n", .{ path.full, content });
        } else {
            try self.out.print("\n## Project instructions ({s})\n{s}\n", .{ path.full, content });
        }
        return true;
    }
};

test "instructions use the first nonempty candidate and ordered rules respect scope and symlinks" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "ws/.claude/rules/frontend");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/AGENTS.md", .data = "Personal instruction" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/AGENTS.override.md", .data = "  " });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/CLAUDE.md", .data = "Workspace fallback" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/.claude/rules/z.md", .data = "Last rule" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/.claude/rules/frontend/style.md", .data = "---\r\npaths:\r\n  - 'src/**'\r\n---\r\nScoped body" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.md", .data = "Outside body" });
    try tmp.dir.symLink(io, "../../../outside.md", "ws/.claude/rules/escape.md", .{});
    const home = try tmp.dir.realPathFileAlloc(io, "home", a);
    defer a.free(home);
    const ws = try tmp.dir.realPathFileAlloc(io, "ws", a);
    defer a.free(ws);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var diags: std.ArrayList([]u8) = .empty;
    defer {
        for (diags.items) |d| a.free(d);
        diags.deinit(a);
    }
    try write(a, io, &out.writer, &diags, home, ws);
    const text = out.written();
    const personal = std.mem.indexOf(u8, text, "Personal instruction").?;
    const project = std.mem.indexOf(u8, text, "Workspace fallback").?;
    const selector = std.mem.indexOf(u8, text, "src/**").?;
    const last = std.mem.indexOf(u8, text, "Last rule").?;
    try std.testing.expect(personal < project and project < selector and selector < last);
    try std.testing.expect(std.mem.indexOf(u8, text, "Scoped body") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Outside body") == null);
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
}

test "nested directory instructions load only the selected workspace branch" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ws/lib/ui");
    try tmp.dir.createDirPath(io, "ws/other");
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/AGENTS.md", .data = "already in system prompt" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/lib/AGENTS.md", .data = "outer instruction" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/lib/ui/CLAUDE.md", .data = "inner instruction" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/other/AGENTS.md", .data = "sibling instruction" });
    const ws = try tmp.dir.realPathFileAlloc(io, "ws", a);
    defer a.free(ws);
    const text = try forDirectory(a, io, ws, "lib/ui");
    defer a.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "outer instruction").? < std.mem.indexOf(u8, text, "inner instruction").?);
    try std.testing.expect(std.mem.indexOf(u8, text, "already in system prompt") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "sibling instruction") == null);
    try std.testing.expectError(error.OutsideWorkspace, forDirectory(a, io, ws, ".."));
}
