//! Skill resolution warnings belong to the root timeline. Only the live
//! kernel's module availability belongs in model instructions.
const std = @import("std");
const skills = @import("skills.zig");
const policy = @import("../../policy/policy.zig");
const A = std.mem.Allocator;
const S = []const u8;
const Package = struct { name: S, path: S };
const Import = struct { name: S, module: S, @"error": S };

fn problems(a: A, records: []const skills.SkillRecord) !S {
    var out: std.Io.Writer.Allocating = .init(a);
    for (records) |sk| {
        if (sk.kind != .skill or (sk.valid and sk.shadowed_by == null)) continue;
        if (out.written().len == 0) try out.writer.writeAll("Some skills did not load:");
        try out.writer.print("\n- {s} ({s}): ", .{ sk.name, sk.path });
        if (sk.shadowed_by) |winner| {
            try out.writer.print("shadowed by {s}", .{winner.label()});
        } else try out.writer.writeAll(sk.error_msg orelse "invalid SKILL.md");
    }
    if (out.written().len != 0) try out.writer.writeAll("\nInspect /skills or run pylon-agent skills --json for details.");
    return out.written();
}

fn personalFile(a: A, io: std.Io, home: S, path: S) !?S {
    const info = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    if (info.kind != .file) return null;
    const resolved = try policy.resolvePath(a, io, home, path);
    return if (resolved.inside) resolved.real else null;
}

fn packages(a: A, io: std.Io, home: S, records: []const skills.SkillRecord) ![]const Package {
    var out: std.ArrayList(Package) = .empty;
    for (records) |sk| {
        if (sk.source != .user or sk.kind != .skill or !sk.valid or sk.shadowed_by != null or !sk.visibility.modelVisible()) continue;
        _ = try personalFile(a, io, home, try std.fs.path.join(a, &.{ sk.dir, "pyproject.toml" })) orelse continue;
        const module = try std.mem.replaceOwned(u8, a, sk.name, "-", "_");
        const init = try std.fs.path.join(a, &.{ sk.dir, "src", module, "__init__.py" });
        const path = try personalFile(a, io, home, init) orelse continue;
        try out.append(a, .{ .name = sk.name, .path = path });
    }
    return out.items;
}

const Report = struct { context: S, warning: S, failed: []const S };

fn format(a: A, rows: []const Import) !Report {
    var failed: std.ArrayList(S) = .empty;
    var out: std.Io.Writer.Allocating = .init(a);
    for (rows) |row| {
        if (row.@"error".len > 0) continue;
        if (out.written().len == 0) try out.writer.writeAll("\nPython skills loaded in the REPL. Use await skills.invoke(name) before calling a module's documented functions.\n");
        try out.writer.print("- {s} as {s}\n", .{ row.name, row.module });
    }
    const start = out.written().len;
    for (rows) |row| {
        if (row.@"error".len == 0) continue;
        if (failed.items.len == 0) try out.writer.writeAll("\n[python-skills-unavailable]\n\nThe kernel could not import these Python skills:\n");
        try failed.append(a, row.name);
        try out.writer.print("- {s}: {s}\n", .{ row.name, row.@"error" });
    }
    if (failed.items.len > 0) try out.writer.writeAll("Use another approach or fix the import in the kernel environment and restart the kernel.\n");
    return .{ .context = out.written(), .warning = std.mem.trim(u8, out.written()[start..], "\n"), .failed = failed.items };
}

fn update(s: anytype, report: Report) !void {
    {
        s.mutex.lockUncancelable(s.rt.io);
        defer s.mutex.unlock(s.rt.io);
        if (std.mem.eql(u8, s.context.python_skills, report.context)) return;
        const owned = try s.allocator.dupe(u8, report.context);
        s.allocator.free(s.context.python_skills);
        s.context.python_skills = owned;
    }
    if (report.failed.len > 0) s.emitEvent(.{ .@"system.notice" = .{
        .text = report.warning,
        .custom_type = "python_skills_unavailable",
        .details = .{ .skills = report.failed },
    } }, false);
}

/// Called before appending an admitted user/skill prompt. Inspection, attach,
/// direct Python cells and model retries never consume a skill warning.
pub fn admit(s: anytype) !void {
    if (s.root().factory_cli or s.isCancelled()) return;
    const fresh = s.parent == null and s.historyItems().len == 0;
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = s.rt.paths.home_dir;
    if (!fresh) {
        const dir = try std.fs.path.join(a, &.{ home, "skills" });
        std.Io.Dir.cwd().access(s.rt.io, dir, .{}) catch return update(s, try format(a, &.{}));
    }
    const rules = try s.copySkillVisibility(a);
    var disc = try s.harness().discoverSkills(rules);
    defer disc.deinit(s.allocator);
    if (fresh) {
        const text = try problems(a, disc.skills.items);
        if (text.len > 0) s.emitEvent(.{ .@"system.notice" = .{ .text = text, .custom_type = "skill_problems" } }, true);
    }
    const selected = try packages(a, s.rt.io, home, disc.skills.items);
    if (selected.len == 0) return update(s, try format(a, &.{}));
    const raw = try s.kernel.loadSkills(try std.json.Stringify.valueAlloc(a, selected, .{}));
    defer s.allocator.free(raw);
    const result = try std.json.parseFromSliceLeaky(struct { skills: []const Import }, a, raw, .{ .ignore_unknown_fields = true });
    try update(s, try format(a, result.skills));
}

pub fn appendContext(s: anytype, base: *[]u8) !void {
    s.mutex.lockUncancelable(s.rt.io);
    defer s.mutex.unlock(s.rt.io);
    if (s.context.python_skills.len == 0) return;
    const text = try std.mem.concat(s.allocator, u8, &.{ base.*, s.context.python_skills });
    s.allocator.free(base.*);
    base.* = text;
}

test "skill diagnostics list only broken and shadowed skills, never hidden or manual entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sk: skills.SkillRecord = .{
        .name = try a.dupe(u8, "lint"),
        .path = try a.dupe(u8, "/project/lint/SKILL.md"),
        .dir = &.{},
        .description = &.{},
        .body = &.{},
        .source = .project,
        .visibility = .off,
    };
    try std.testing.expectEqualStrings("", try problems(a, &.{sk}));
    sk.visibility = .manual;
    try std.testing.expectEqualStrings("", try problems(a, &.{sk}));
    sk.shadowed_by = .user;
    var broken = sk;
    broken.valid = false;
    broken.shadowed_by = null;
    broken.error_msg = try a.dupe(u8, "unclosed frontmatter");
    const text = try problems(a, &.{ sk, broken });
    try std.testing.expect(std.mem.indexOf(u8, text, "lint (/project/lint/SKILL.md): shadowed by user") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "unclosed frontmatter") != null);
    try std.testing.expectEqual(1, std.mem.count(u8, text, "Some skills did not load"));
}

test "kernel skill notices group only failed imports and keep available modules out of the warning" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("", (try format(a, &.{})).context);
    const report = try format(a, &.{
        .{ .name = "test-data", .module = "test_data", .@"error" = "" },
        .{ .name = "lint", .module = "lint", .@"error" = "missing dependency" },
        .{ .name = "format", .module = "format", .@"error" = "broken import" },
    });
    try std.testing.expectEqual(2, report.failed.len);
    try std.testing.expectEqualStrings("lint", report.failed[0]);
    try std.testing.expectEqualStrings("format", report.failed[1]);
    try std.testing.expectEqual(1, std.mem.count(u8, report.context, "[python-skills-unavailable]"));
    try std.testing.expect(std.mem.indexOf(u8, report.context, "test-data as test_data") != null);
    try std.testing.expect(std.mem.indexOf(u8, report.warning, "test-data") == null);
}
