const std = @import("std");
const frames = @import("../protocol/frames.zig");

const Allocator = std.mem.Allocator;

pub const SkillInfo = struct {
    name: []u8,
    path: []u8,
    description: []u8,

    pub fn deinit(self: *SkillInfo, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.path);
        allocator.free(self.description);
        self.* = undefined;
    }
};

pub const RefineProposal = struct {
    id: []u8,
    kind: []u8,
    target: []u8,
    reason: []u8,
    diff: []u8,
    new_content: []u8,

    pub fn deinit(self: *RefineProposal, allocator: Allocator) void {
        allocator.free(self.id);
        allocator.free(self.kind);
        allocator.free(self.target);
        allocator.free(self.reason);
        allocator.free(self.diff);
        allocator.free(self.new_content);
        self.* = undefined;
    }
};

pub const HarnessManager = struct {
    allocator: Allocator,
    io: std.Io,
    workspace: []u8,
    home_dir: []u8,

    pub fn init(allocator: Allocator, io: std.Io, workspace: []const u8, home_dir: []const u8) !HarnessManager {
        return .{
            .allocator = allocator,
            .io = io,
            .workspace = try allocator.dupe(u8, workspace),
            .home_dir = try allocator.dupe(u8, home_dir),
        };
    }

    pub fn deinit(self: *HarnessManager) void {
        self.allocator.free(self.workspace);
        self.allocator.free(self.home_dir);
        self.* = undefined;
    }

    /// Discovers skills under `<workspace>/.zig-agent/skills/*/SKILL.md`.
    pub fn discoverSkills(self: *HarnessManager) !std.ArrayList(SkillInfo) {
        var out: std.ArrayList(SkillInfo) = .empty;
        errdefer {
            for (out.items) |*s| s.deinit(self.allocator);
            out.deinit(self.allocator);
        }

        const skills_root = try std.fmt.allocPrint(self.allocator, "{s}/.zig-agent/skills", .{self.workspace});
        defer self.allocator.free(skills_root);

        var dir = std.Io.Dir.cwd().openDir(self.io, skills_root, .{ .iterate = true }) catch return out;
        defer dir.close(self.io);

        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .directory) continue;
            const skill_path = try std.fmt.allocPrint(self.allocator, "{s}/{s}/SKILL.md", .{ skills_root, entry.name });
            errdefer self.allocator.free(skill_path);

            const content = std.Io.Dir.cwd().readFileAlloc(self.io, skill_path, self.allocator, .limited(64 * 1024)) catch {
                self.allocator.free(skill_path);
                continue;
            };
            defer self.allocator.free(content);

            const first_line = blk: {
                var line_it = std.mem.splitScalar(u8, content, '\n');
                while (line_it.next()) |line| {
                    const tr = std.mem.trim(u8, line, " \r\t#");
                    if (tr.len > 0) break :blk tr;
                }
                break :blk entry.name;
            };

            try out.append(self.allocator, .{
                .name = try self.allocator.dupe(u8, entry.name),
                .path = skill_path,
                .description = try self.allocator.dupe(u8, first_line),
            });
        }
        return out;
    }

    pub fn readAgentsMd(self: *HarnessManager) ?[]u8 {
        const path = std.fmt.allocPrint(self.allocator, "{s}/AGENTS.md", .{self.workspace}) catch return null;
        defer self.allocator.free(path);
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(128 * 1024)) catch null;
    }

    pub fn readMemory(self: *HarnessManager) []u8 {
        const path = std.fmt.allocPrint(self.allocator, "{s}/memory.md", .{self.home_dir}) catch return self.allocator.dupe(u8, "") catch unreachable;
        defer self.allocator.free(path);
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(128 * 1024)) catch
            (self.allocator.dupe(u8, "") catch unreachable);
    }

    pub fn buildRefineProposals(self: *HarnessManager, event_count: u64) !std.ArrayList(RefineProposal) {
        var list: std.ArrayList(RefineProposal) = .empty;
        errdefer {
            for (list.items) |*p| p.deinit(self.allocator);
            list.deinit(self.allocator);
        }

        const skill_target = try std.fmt.allocPrint(self.allocator, "{s}/.zig-agent/skills/ptc-session-patterns/SKILL.md", .{self.workspace});
        const skill_content = try std.fmt.allocPrint(
            self.allocator,
            "# PTC Session Patterns\n\n- Keep intermediate scans in persistent Python REPL variables instead of re-reading files.\n- Observed session events: {d}.\n",
            .{event_count},
        );
        const skill_diff = try std.fmt.allocPrint(
            self.allocator,
            " # PTC Session Patterns\n+- Keep intermediate scans in persistent Python REPL variables instead of re-reading files.\n+- Observed session events: {d}.",
            .{event_count},
        );

        try list.append(self.allocator, .{
            .id = try self.allocator.dupe(u8, "ref-ptc-patterns"),
            .kind = try self.allocator.dupe(u8, "Skill"),
            .target = skill_target,
            .reason = try self.allocator.dupe(u8, "Distill persistent PTC REPL & Zig verification practices into a reusable project Skill."),
            .diff = skill_diff,
            .new_content = skill_content,
        });

        const mem_target = try std.fmt.allocPrint(self.allocator, "{s}/memory.md", .{self.home_dir});
        const mem_content = try self.allocator.dupe(
            u8,
            "# zig-agent Memory\n\n- default_diff_view: unified\n- always_keep_stdout_tail_lines: 20\n",
        );
        try list.append(self.allocator, .{
            .id = try self.allocator.dupe(u8, "ref-memory-prefs"),
            .kind = try self.allocator.dupe(u8, "Memory"),
            .target = mem_target,
            .reason = try self.allocator.dupe(u8, "Persist user TUI diff & output truncation preferences across sessions."),
            .diff = try self.allocator.dupe(u8, " ## TUI Preferences\n+- default_diff_view: unified\n+- always_keep_stdout_tail_lines: 20"),
            .new_content = mem_content,
        });

        return list;
    }

    pub fn applyProposalContent(self: *HarnessManager, target_path: []const u8, content: []const u8) !void {
        if (std.fs.path.dirname(target_path)) |parent| {
            try std.Io.Dir.cwd().createDirPath(self.io, parent);
        }
        var file = try std.Io.Dir.cwd().createFile(self.io, target_path, .{ .truncate = true });
        defer file.close(self.io);
        var buf: [4096]u8 = undefined;
        var fw = file.writer(self.io, &buf);
        try fw.interface.writeAll(content);
        try fw.interface.flush();
    }

    pub fn proposalsToJson(self: *HarnessManager, proposals: []const RefineProposal) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("{\"proposals\":[");
        for (proposals, 0..) |p, idx| {
            if (idx > 0) try w.writeByte(',');
            try w.writeAll("{\"id\":");
            try frames.writeJsonString(w, p.id);
            try w.writeAll(",\"kind\":");
            try frames.writeJsonString(w, p.kind);
            try w.writeAll(",\"target\":");
            try frames.writeJsonString(w, p.target);
            try w.writeAll(",\"reason\":");
            try frames.writeJsonString(w, p.reason);
            try w.writeAll(",\"diff\":");
            try frames.writeJsonString(w, p.diff);
            try w.writeAll(",\"new_content\":");
            try frames.writeJsonString(w, p.new_content);
            try w.writeByte('}');
        }
        try w.writeAll("]}");
        return aw.toOwnedSlice();
    }
};

test "HarnessManager discovers applied skill" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp_ws_buf: [128]u8 = undefined;
    var tmp_hm_buf: [128]u8 = undefined;
    const ts = std.Io.Clock.real.now(io).toMilliseconds();
    const tmp_ws = try std.fmt.bufPrint(&tmp_ws_buf, "/tmp/zig_agent_ws_{d}", .{ts});
    const tmp_hm = try std.fmt.bufPrint(&tmp_hm_buf, "/tmp/zig_agent_hm_{d}", .{ts});
    defer std.Io.Dir.cwd().deleteTree(io, tmp_ws) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, tmp_hm) catch {};

    var hm = try HarnessManager.init(alloc, io, tmp_ws, tmp_hm);
    defer hm.deinit();

    var proposals = try hm.buildRefineProposals(5);
    defer {
        for (proposals.items) |*p| p.deinit(alloc);
        proposals.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 2), proposals.items.len);

    try hm.applyProposalContent(proposals.items[0].target, proposals.items[0].new_content);

    var skills = try hm.discoverSkills();
    defer {
        for (skills.items) |*s| s.deinit(alloc);
        skills.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 1), skills.items.len);
    try std.testing.expectEqualStrings("ptc-session-patterns", skills.items[0].name);
}
