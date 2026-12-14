//! Resource keys are independent of absolute paths, so project settings move with the project.
//! Callers use a short-lived arena for a scan or mutation.
const std = @import("std");
const fs = @import("fs.zig");
const eq = @import("values.zig").eq;
const S = []const u8;
const Allocator = std.mem.Allocator;
const cwd = std.Io.Dir.cwd();

pub const bundled = [_]S{
    "agent-message",
    "agent-observe",
    "artifact",
    "attach-image",
    "attach-video",
    "compact",
    "edit",
    "factory",
    "goal",
    "mcp",
    "prime-intellect",
    "refine",
    "review-evidence",
    "rlm-heartbeat",
    "rlm-review-evidence",
    "skill-creator",
    "websearch",
};
pub const Resource = struct {
    id: S,
    scope: S,
    kind: S,
    name: S,
    path: S,
    source: S,
    enabled: bool,
};

const File = struct { disabled: []const S = &.{} };
fn read(a: Allocator, io: std.Io, path: S) !File {
    const bytes = cwd.readFileAlloc(io, path, a, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    return std.json.parseFromSliceLeaky(File, a, bytes, .{}) catch return error.InvalidResourceSettings;
}

pub const Settings = struct {
    user: File,
    project: File,

    pub fn load(a: Allocator, io: std.Io, home: S, workspace: S) !Settings {
        return .{
            .user = try read(a, io, try std.fs.path.join(a, &.{ home, "resources.json" })),
            .project = try read(a, io, try std.fs.path.join(a, &.{ workspace, ".pylon", "resources.json" })),
        };
    }

    pub fn enabled(self: Settings, scope: S, kind: S, name: S) bool {
        const file = if (eq(scope, "project")) self.project else self.user;
        for (file.disabled) |id| {
            var parts = std.mem.splitScalar(u8, id, '/');
            if (eq(parts.next() orelse "", scope) and eq(parts.next() orelse "", kind) and eq(parts.rest(), name)) return false;
        }
        return true;
    }
};

fn packageSource(a: Allocator, io: std.Io, root: S, path: S) !?S {
    var link: [std.fs.max_path_bytes]u8 = undefined;
    const n = try cwd.readLink(io, path, &link);
    const target = try std.fs.path.resolve(a, &.{ std.fs.path.dirname(path).?, link[0..n] });
    const pkg = std.fs.path.dirname(std.fs.path.dirname(target) orelse return null) orelse return null;
    const parent = std.fs.path.dirname(pkg) orelse return null;
    if (!eq(parent, try std.fs.path.join(a, &.{ root, "packages" }))) return null;
    const bytes = cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ pkg, "receipt.json" }), a, .unlimited) catch return null;
    const receipt = std.json.parseFromSliceLeaky(struct { source: S }, a, bytes, .{ .ignore_unknown_fields = true }) catch return null;
    return receipt.source;
}

pub fn list(a: Allocator, io: std.Io, home: S, workspace: S) ![]Resource {
    const settings = try Settings.load(a, io, home, workspace);
    var rows: std.ArrayList(Resource) = .empty;
    for ([_]S{ "user", "project" }) |scope| {
        const base = if (eq(scope, "user")) home else try std.fs.path.join(a, &.{ workspace, ".pylon" });
        const root = cwd.realPathFileAlloc(io, base, a) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        for ([_]S{ "skills", "prompts", "themes" }) |kind| {
            const folder = try std.fs.path.join(a, &.{ root, kind });
            var dir = cwd.openDir(io, folder, .{ .iterate = true }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            defer dir.close(io);
            var iter = dir.iterate();
            while (try iter.next(io)) |entry| {
                if (entry.name[0] == '.') continue;
                const skill = eq(kind, "skills");
                if (!skill and !std.mem.endsWith(u8, entry.name, if (eq(kind, "themes")) @as(S, ".json") else ".md")) continue;
                const path = try std.fs.path.join(a, &.{ folder, entry.name });
                const file = if (skill) try std.fs.path.join(a, &.{ path, "SKILL.md" }) else path;
                const stat = cwd.statFile(io, file, .{}) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir => continue,
                    else => return err,
                };
                if (stat.kind != .file) continue;
                const source = if (entry.kind == .sym_link) try packageSource(a, io, root, path) else null;
                try rows.append(a, .{
                    .id = try std.fs.path.join(a, &.{ scope, kind, entry.name }),
                    .scope = scope,
                    .kind = kind,
                    .name = if (skill) std.fs.path.basename(path) else std.fs.path.stem(path),
                    .path = file,
                    .source = source orelse scope,
                    .enabled = settings.enabled(scope, kind, entry.name),
                });
            }
        }
    }
    for (bundled) |name| {
        try rows.append(a, .{
            .id = try std.fs.path.join(a, &.{ "builtin", "skills", name }),
            .scope = "builtin",
            .kind = "skills",
            .name = name,
            .path = try a.print("builtin://skills/{s}/SKILL.md", .{name}),
            .source = "builtin",
            .enabled = settings.enabled("builtin", "skills", name),
        });
    }
    std.mem.sort(Resource, rows.items, {}, struct {
        fn less(_: void, x: Resource, y: Resource) bool {
            const order = std.mem.order(u8, x.scope, y.scope);
            if (order != .eq) return order == .lt;
            const source = std.mem.order(u8, x.source, y.source);
            if (source != .eq) return source == .lt;
            return std.mem.lessThan(u8, x.id, y.id);
        }
    }.less);
    return rows.items;
}

pub fn set(a: Allocator, io: std.Io, home: S, workspace: S, id: S, enabled: bool) !void {
    const project = std.mem.startsWith(u8, id, "project/");
    const root = if (project) try std.fs.path.join(a, &.{ workspace, ".pylon" }) else home;
    if (project and (try cwd.statFile(io, root, .{ .follow_symlinks = false })).kind == .sym_link) return error.ProjectConfigSymlink;
    const path = try std.fs.path.join(a, &.{ root, "resources.json" });
    const before = try read(a, io, path);
    var disabled: std.ArrayList(S) = .empty;
    for (before.disabled) |key| if (!eq(key, id)) {
        try disabled.append(a, key);
    };
    if (!enabled) try disabled.append(a, id);
    const bytes = try std.json.Stringify.valueAlloc(a, File{ .disabled = disabled.items }, .{ .whitespace = .indent_2 });
    try fs.atomicWriteFile(a, io, path, bytes, .fromMode(0o600));
}

test "a disabled resource is scoped and persists without changing the package" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, ".pylon/prompts");
    try tmp.dir.writeFile(io, .{ .sub_path = ".pylon/prompts/review.md", .data = "check" });
    try set(a, io, root, root, "project/prompts/review.md", false);
    const result = try Settings.load(a, io, root, root);
    try std.testing.expect(!result.enabled("project", "prompts", "review.md"));
    try std.testing.expect(result.enabled("user", "prompts", "review.md"));
    try std.testing.expectEqual(@as(usize, bundled.len + 1), (try list(a, io, root, root)).len);
    try set(a, io, root, root, "project/prompts/review.md", true);
    try std.testing.expect((try Settings.load(a, io, root, root)).enabled("project", "prompts", "review.md"));
}
