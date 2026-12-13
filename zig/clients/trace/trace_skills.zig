//! Derive inert project skills from matching, verified turns. The install
//! selector identifies the exact rendered text, never a user-supplied path.
const std = @import("std");
const analysis = @import("trace_improvements.zig");
const Allocator = std.mem.Allocator;
const S = []const u8;
const Dir = std.Io.Dir;

pub const feedback = "In Evals (evals/run.ts), add a regression case and compare verifier pass, false completion, repeated calls and token usage before and after adopting this workflow.";

fn digest(a: Allocator, bytes: S) !S {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return a.print("{x}", .{hash[0..12]});
}

pub fn sessionRef(a: Allocator, id: S) !S {
    return (try digest(a, id))[0..12];
}

pub const Evidence = struct {
    sessionRef: S,
    workflow: analysis.Workflow,

    fn less(_: void, l: Evidence, r: Evidence) bool {
        const order = std.mem.order(u8, l.sessionRef, r.sessionRef);
        return if (order == .eq) l.workflow.turn < r.workflow.turn else order == .lt;
    }
};
pub const Skill = struct {
    name: S,
    reviewId: S,
    markdown: S,
    examples: usize,
};

pub fn extract(a: Allocator, examples: []const Evidence) ![]const Skill {
    var groups: std.StringArrayHashMapUnmanaged(std.ArrayList(Evidence)) = .empty;
    for (examples) |example| {
        const f = example.workflow;
        const name = try a.print("trace-{s}{s}{s}{s}-{s}", .{
            f.surface, if (f.inspect != null) "-inspect" else "", if (f.edit != null) "-edit" else "", if (f.collected != null) "-collect" else "", f.runner,
        });
        const slot = try groups.getOrPut(a, name);
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.append(a, example);
    }
    var skills: std.ArrayList(Skill) = .empty;
    for (groups.keys(), groups.values()) |name, group| {
        if (group.items.len < 2) continue;
        std.mem.sort(Evidence, group.items, {}, Evidence.less);
        // Forks can carry the same original journal turns into a second root.
        var seen = std.AutoHashMap(struct { i64, i64, i64 }, void).init(a);
        var count: usize = 0;
        for (group.items) |example| {
            const flow = example.workflow;
            if (flow.started != 0 and (try seen.getOrPut(.{ flow.started, flow.turn, flow.check })).found_existing) continue;
            group.items[count] = example;
            count += 1;
        }
        if (count < 2) continue;
        const f = group.items[0].workflow;
        var buffer = std.Io.Writer.Allocating.init(a);
        const w = &buffer.writer;
        try w.print(
            \\---
            \\name: {s}
            \\description: Use when {s} {s} files in this workspace and validating the result with {s}.
            \\---
            \\
            \\Confirm the requested behavior, affected files and acceptance criteria. Check the current project instructions and preserve unrelated edits.
            \\
        , .{ name, if (f.edit != null) "changing" else if (f.collected != null) "integrating delegated work on" else "investigating", f.surface, f.runner });
        if (f.inspect != null) try w.writeAll("\n- Read the relevant definition and its callers. Keep the useful ranges in the Python session to avoid printing the same output twice.");
        if (f.edit != null) try w.writeAll("\n- Make a scoped change against the current file. Inspect the diff for unintended changes and rerun checks after the final edit.");
        if (f.collected != null) try w.writeAll("\n- Collect delegated results. Check child acceptance and ownership boundaries, then verify the combined changes in the parent workspace.");
        try w.print(
            \\
            \\- Locate the project's {s} invocation and select a target covering the requested behavior. Verify the target actually ran and inspect its exit code. On failure, isolate the cause before retrying.
            \\- Report the checked scope, result and any remaining gaps. Historical successes do not verify the current task.
            \\
            \\## Local trace evidence
            \\
            \\{d} completed turns with a passing check. Match each session reference and step in the trace viewer.
            \\
        , .{ f.runner, count });
        for (group.items[0..@min(count, 5)]) |example| {
            const flow = example.workflow;
            try w.print("\n- Session {s}, turn #{d}", .{ example.sessionRef, flow.turn });
            if (flow.inspect) |id| try w.print(", read #{d}", .{id});
            if (flow.edit) |id| try w.print(", edit #{d}", .{id});
            if (flow.collected) |id| try w.print(", child result call #{d}", .{id});
            try w.print(", {s} #{d}", .{ flow.runner, flow.check });
            if (flow.checkCall != 0) try w.print(" (host call #{d})", .{flow.checkCall});
        }
        try w.print("\n\n{s}\n", .{feedback});
        try skills.append(a, .{ .name = name, .reviewId = try digest(a, buffer.written()), .markdown = buffer.written(), .examples = count });
    }
    return skills.items;
}

fn directory(io: std.Io, parent: Dir, name: S) !Dir {
    parent.createDir(io, name, .fromMode(0o700)) catch |err| if (err != error.PathAlreadyExists) return err;
    return parent.openDir(io, name, .{ .follow_symlinks = false });
}

pub fn install(io: std.Io, workspace: Dir, skills: []const Skill, review_id: S) !S {
    const skill = for (skills) |sk| {
        if (std.mem.eql(u8, review_id, sk.reviewId)) break sk;
    } else return error.UnknownReviewId;
    const pylon = try directory(io, workspace, ".pylon");
    defer pylon.close(io);
    const root = try directory(io, pylon, "skills");
    defer root.close(io);
    // Reject an existing directory even if it only contains a script.
    try root.createDir(io, skill.name, .fromMode(0o700));
    errdefer root.deleteDir(io, skill.name) catch {};
    const target = try root.openDir(io, skill.name, .{ .follow_symlinks = false });
    defer target.close(io);
    const file = try target.createFile(io, "SKILL.md", .{ .exclusive = true, .permissions = .fromMode(0o600) });
    errdefer target.deleteFile(io, "SKILL.md") catch {};
    defer file.close(io);
    try file.writeStreamingAll(io, skill.markdown);
    return skill.name;
}

test "trace improvement requires two completed workflows, fresh review and exclusive install" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const example: Evidence = .{ .sessionRef = try sessionRef(a, "private"), .workflow = .{ .turn = 11, .started = 100, .inspect = 12, .edit = 14, .runner = "zig-test", .check = 15, .checkCall = 16 } };
    var other = example;
    other.sessionRef = try sessionRef(a, "fork");
    try std.testing.expectEqual(0, (try extract(a, &.{ example, other })).len);
    other.workflow.turn = 2;
    try std.testing.expectEqual(0, (try extract(a, &.{example})).len);
    const skills = try extract(a, &.{ example, other });
    try std.testing.expectEqual(1, skills.len);
    const sk = skills[0];
    try std.testing.expectEqualStrings(sk.reviewId, (try extract(a, &.{ other, example }))[0].reviewId);
    try std.testing.expect(std.mem.find(u8, sk.markdown, "private") == null);
    try std.testing.expectError(error.UnknownReviewId, install(io, tmp.dir, skills, "../escape"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".pylon", .{}));
    try tmp.dir.createDir(io, "outside", .default_dir);
    try tmp.dir.symLink(io, "outside", ".pylon", .{ .is_directory = true });
    if (install(io, tmp.dir, skills, sk.reviewId)) |_| return error.FollowedSymlink else |_| {}
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "outside/skills", .{}));
    try tmp.dir.deleteFile(io, ".pylon");
    try std.testing.expectEqualStrings(sk.name, try install(io, tmp.dir, skills, sk.reviewId));
    try std.testing.expectError(error.PathAlreadyExists, install(io, tmp.dir, skills, sk.reviewId));
    const path = try a.print(".pylon/skills/{s}/SKILL.md", .{sk.name});
    try std.testing.expectEqualStrings(sk.markdown, try tmp.dir.readFileAlloc(io, path, a, .limited(65536)));
}
