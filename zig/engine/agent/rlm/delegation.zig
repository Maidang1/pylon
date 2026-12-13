//! Optional task contract. Paths are resolved at delegation time so later
//! symlink changes cannot silently broaden the grant.
const std = @import("std");
const policy = @import("../../policy/policy.zig");
const Allocator = std.mem.Allocator;
const ResolvedPath = policy.ResolvedPath;
const Strings = []const []const u8;

pub const Scope = struct {
    names: Strings,
    paths: []const ResolvedPath,

    fn within(root: []const u8, path: []const u8) bool {
        const base = std.mem.trimEnd(u8, root, "/");
        return std.mem.startsWith(u8, path, base) and (path.len == base.len or path[base.len] == '/');
    }

    pub fn allows(self: Scope, target: *const ResolvedPath) bool {
        if (!target.inside or target.protected_git) return false;
        for (self.paths) |p| {
            if (within(p.full, target.full) and within(p.real, target.real)) return true;
        }
        return false;
    }

    pub fn overlaps(self: Scope, other: Scope) bool {
        for (self.paths) |p| {
            for (other.paths) |q| {
                if (within(p.real, q.real) or within(q.real, p.real) or
                    within(p.full, q.full) or within(q.full, p.full)) return true;
            }
        }
        return false;
    }
};

const Brief = struct {
    contract: ?[]const u8 = null,
    constraints: ?Strings = null,
    success_criteria: ?Strings = null,
    owned_paths: ?Strings = null,
};

fn string(value: std.json.Value) ![]const u8 {
    if (value != .string or std.mem.trim(u8, value.string, " \t\r\n").len == 0 or
        std.mem.indexOfScalar(u8, value.string, 0) != null) return error.ExpectedNonEmptyDelegationString;
    return value.string;
}

fn strings(a: Allocator, value: std.json.Value) !Strings {
    if (value != .array) return error.ExpectedDelegationStringList;
    const list = try a.alloc([]const u8, value.array.items.len);
    for (list, value.array.items) |*dest, item| dest.* = try a.dupe(u8, try string(item));
    return list;
}

pub const Delegation = struct {
    arena: std.heap.ArenaAllocator,
    scope: ?Scope = null,
    verify: ?[]const u8 = null,
    note: ?[]const u8 = null,

    pub fn init(a: Allocator, io: std.Io, workspace: []const u8, parent: ?Scope, args: ?std.json.ObjectMap) !Delegation {
        // A task and its ancestors live in the registry until scheduler teardown.
        var d = Delegation{ .arena = .init(a), .scope = parent };
        errdefer d.arena.deinit();
        const mem = d.arena.allocator();
        var brief: Brief = .{};
        if (args) |obj| {
            if (obj.get("contract")) |v| brief.contract = try string(v);
            if (obj.get("constraints")) |v| brief.constraints = try strings(mem, v);
            if (obj.get("success_criteria")) |v| brief.success_criteria = try strings(mem, v);
            if (obj.get("verify")) |v| d.verify = try mem.dupe(u8, try string(v));
            if (obj.get("owned_paths")) |v| {
                const names = try strings(mem, v);
                const paths = try mem.alloc(ResolvedPath, names.len);
                for (names, paths) |name, *path| {
                    if (std.fs.path.isAbsolute(name)) return error.InvalidOwnedPath;
                    var parts = std.mem.tokenizeScalar(u8, name, '/');
                    while (parts.next()) |part| {
                        if (std.mem.eql(u8, part, "..")) return error.InvalidOwnedPath;
                    }
                    path.* = try policy.resolvePath(mem, io, workspace, name);
                    if (!path.inside or path.protected_git) return error.InvalidOwnedPath;
                    if (parent) |outer| if (!outer.allows(path)) return error.OutsideParentOwnedPaths;
                }
                d.scope = .{ .names = names, .paths = paths };
            }
        }
        if (d.scope) |scope| brief.owned_paths = scope.names;
        if (brief.contract != null or brief.constraints != null or brief.success_criteria != null or d.scope != null) {
            const json = try std.json.Stringify.valueAlloc(mem, brief, .{ .emit_null_optional_fields = false });
            d.note = try mem.print("Parent task contract: {s}{s}", .{ json, if (d.scope != null)
                "\nOnly modify owned_paths (workspace-relative paths and their descendants). An empty list means read-only. Respect this in Python and shell too."
            else
                "" });
        }
        return d;
    }
};

test "rlm coordination scopes cover descendants, exclude adjacent names and narrow inherited grants" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const ws = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", a);
    defer a.free(ws);
    var input = try std.json.parseFromSlice(std.json.Value, a,
        \\{"owned_paths":["src/lib/"],"constraints":["keep API"],"verify":"exit 7"}
    , .{});
    defer input.deinit();
    var d = try Delegation.init(a, io, ws, null, input.value.object);
    defer d.arena.deinit();
    const scope = d.scope.?;
    try std.testing.expect(std.mem.indexOf(u8, d.note.?, "keep API") != null);
    try std.testing.expectEqualStrings("exit 7", d.verify.?);
    var child = try Delegation.init(a, io, ws, scope, null);
    defer child.arena.deinit();
    for ([_][]const u8{ "src/lib", "src/lib/a", "src/library", "src", "src/lib/../elsewhere" }, 0..) |name, i| {
        var p = try policy.resolvePath(a, io, ws, name);
        defer p.deinit(a);
        try std.testing.expectEqual(i < 2, child.scope.?.allows(&p));
        const other = Scope{ .names = &.{name}, .paths = &.{p} };
        try std.testing.expectEqual(i < 2 or i == 3, scope.overlaps(other));
    }
    var outside = try std.json.parseFromSlice(std.json.Value, a,
        \\{"owned_paths":["src"]}
    , .{});
    defer outside.deinit();
    try std.testing.expectError(error.OutsideParentOwnedPaths, Delegation.init(a, io, ws, scope, outside.value.object));
}
