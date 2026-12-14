//! Discover pi manifest contributions and convention-based resources.
const std = @import("std");
const core = @import("../../../core/protocol/management.zig");
const glob = @import("../../../core/path_glob.zig").globMatch;
const store = @import("manage_store.zig");
const Ctx = core.Context;
const eq = core.eq;
const Value = std.json.Value;
const cwd = std.Io.Dir.cwd();

pub const Resource = struct { path: []const u8, source: []const u8 };

pub fn validResource(path: []const u8) bool {
    var iter = std.mem.splitScalar(u8, path, '/');
    const kind = iter.next() orelse return false;
    const name = iter.next() orelse return false;
    if (name.len == 0 or eq(name, ".") or eq(name, "..") or iter.next() != null) return false;
    return eq(kind, "skills") or (eq(kind, "prompts") and std.mem.endsWith(u8, name, ".md")) or
        (eq(kind, "themes") and std.mem.endsWith(u8, name, ".json"));
}

fn isOverride(pat: []const u8) bool {
    return pat.len > 0 and std.mem.indexOfScalar(u8, "!+-", pat[0]) != null;
}

fn normalize(pat: []const u8) []const u8 {
    return std.mem.trimEnd(u8, if (std.mem.startsWith(u8, pat, "./")) pat[2..] else pat, "/");
}

fn allowed(entries: []const Value, path: []const u8, skill: bool) bool {
    var enabled = true;
    for (entries) |entry| {
        if (entry != .string or !isOverride(entry.string)) continue;
        const pattern = normalize(entry.string[1..]);
        const name = std.fs.path.basename(path);
        if (glob(pattern, path) or glob(pattern, name) or
            (skill and (glob(pattern, std.fs.path.dirname(path) orelse ".") or glob(pattern, std.fs.path.basename(std.fs.path.dirname(path) orelse ".")))))
            enabled = entry.string[0] == '+';
    }
    return enabled;
}

const Collector = struct {
    ctx: *Ctx,
    root: []const u8,
    resources: std.ArrayList(Resource) = .empty,

    fn add(self: *Collector, kind: []const u8, source: []const u8) !void {
        const ctx = self.ctx;
        const flat = eq(kind, "skills") and (try store.stat(ctx, source, true)).?.kind == .file;
        const path = try store.join(ctx, &.{ kind, if (flat) std.fs.path.stem(source) else std.fs.path.basename(source) });
        if (!validResource(path)) return store.fail(ctx, "Unsupported capability filename: {s}", .{source});
        for (self.resources.items) |item| {
            if (!eq(path, item.path)) continue;
            if (eq(item.source, source)) return;
            return store.fail(ctx, "Multiple package resources map to {s}", .{path});
        }
        try self.resources.append(ctx.allocator, .{ .path = path, .source = source });
    }

    fn walk(self: *Collector, relative: []const u8, kind: []const u8, entries: []const Value, pattern: ?[]const u8) anyerror!void {
        const ctx = self.ctx;
        const path = if (relative.len == 0) self.root else try store.join(ctx, &.{ self.root, relative });
        const info = (try store.stat(ctx, path, false)) orelse return;
        const skill = eq(kind, "skills");
        const filter = if (pattern) |p| (if (glob(p, relative)) null else p) else null;
        if (info.kind == .directory) {
            if (skill and try store.stat(ctx, try store.join(ctx, &.{ path, "SKILL.md" }), true) != null) {
                const md = try store.join(ctx, &.{ relative, "SKILL.md" });
                if ((filter == null or glob(filter.?, md)) and allowed(entries, md, true)) try self.add(kind, path);
                return;
            }
            for (try store.names(ctx, path)) |name| {
                if (name[0] == '.' or eq(name, "node_modules")) continue;
                try self.walk(try store.join(ctx, &.{ relative, name }), kind, entries, filter);
            }
        } else if (info.kind == .file and filter == null and allowed(entries, relative, skill)) {
            if (skill and eq(std.fs.path.basename(path), "SKILL.md")) {
                try self.add(kind, std.fs.path.dirname(path).?);
            } else if (std.mem.endsWith(u8, relative, if (eq(kind, "themes")) @as([]const u8, ".json") else ".md")) {
                try self.add(kind, path);
            }
        }
    }

    fn manifest(self: *Collector) !void {
        const ctx = self.ctx;
        const file = try store.join(ctx, &.{ self.root, "package.json" });
        const raw = cwd.readFileAlloc(ctx.io, file, ctx.allocator, .unlimited) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        const pi = if (raw) |bytes| core.field(std.json.parseFromSliceLeaky(Value, ctx.allocator, bytes, .{}) catch .null, "pi") else Value.null;
        for ([_][]const u8{ "skills", "prompts", "themes" }) |kind| {
            if (pi != .object) {
                try self.walk(kind, kind, &.{}, null);
                continue;
            }
            const list = core.field(pi, kind);
            if (list != .array) continue;
            for (list.array.items) |entry| {
                if (entry != .string or isOverride(entry.string)) continue;
                const pattern = normalize(entry.string);
                if (std.fs.path.isAbsolute(pattern)) return ctx.fail("Package manifest paths must be relative.");
                var parts = std.mem.splitScalar(u8, pattern, '/');
                while (parts.next()) |part| if (eq(part, "..")) return ctx.fail("Package manifest path escapes the package.");
                const wildcard = std.mem.indexOfAny(u8, pattern, "*?");
                const base = if (wildcard) |i| std.fs.path.dirname(pattern[0 .. i + 1]) orelse "" else pattern;
                try self.walk(if (eq(base, ".")) "" else base, kind, list.array.items, if (wildcard != null) pattern else null);
            }
        }
    }
};

pub fn collect(ctx: *Ctx, source: []const u8) ![]Resource {
    const info = (try store.stat(ctx, source, true)) orelse return store.fail(ctx, "Local package source was not found: {s}", .{source});
    var collector: Collector = .{ .ctx = ctx, .root = source };
    if (info.kind == .file and std.mem.endsWith(u8, source, ".md")) {
        if (eq(std.fs.path.basename(source), "SKILL.md")) try collector.add("skills", std.fs.path.dirname(source).?) else try collector.add("prompts", source);
    } else if (info.kind == .directory) {
        if (try store.stat(ctx, try store.join(ctx, &.{ source, "SKILL.md" }), true) != null)
            try collector.add("skills", source)
        else
            try collector.manifest();
    }
    if (collector.resources.items.len == 0) return store.fail(ctx, "No supported skills, Markdown prompts or themes in {s}", .{source});
    return collector.resources.items;
}
