const std = @import("std");
const frames = @import("../protocol/frames.zig");
const diff = @import("../ptc/diff.zig");
const atomicWriteFile = @import("../session/store.zig").atomicWriteFile;
const sandbox = @import("../sandbox/sandbox.zig");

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

pub const ProposalKind = enum {
    skill,
    memory,

    pub fn toString(self: ProposalKind) []const u8 {
        return switch (self) {
            .skill => "Skill",
            .memory => "Memory",
        };
    }
};

/// A harness change suggested by /refine. The target path is always derived
/// by the daemon (never taken from a client).
pub const RefineProposal = struct {
    id: []u8,
    kind: ProposalKind,
    /// Absolute path the content is written to.
    target: []u8,
    reason: []u8,
    diff: []u8,
    new_content: []u8,

    pub fn deinit(self: *RefineProposal, allocator: Allocator) void {
        allocator.free(self.id);
        allocator.free(self.target);
        allocator.free(self.reason);
        allocator.free(self.diff);
        allocator.free(self.new_content);
        self.* = undefined;
    }
};

const BASE_INSTRUCTIONS =
    \\You are pylon, a PTC-first coding agent working in the user's workspace.
    \\You act through one tool, `python_repl`: a persistent async Python 3.12 REPL.
    \\Variables persist between calls, so keep intermediate results in variables instead of re-reading files.
    \\Preloaded host SDK (all paths are relative to the workspace root):
    \\- fs.read(path, start_line=None, end_line=None) -> str; fs.list(path='.') -> list[str]; fs.exists(path) -> bool; fs.write(path, content)
    \\- edit.replace(path, old, new, replace_all=False) (old must match exactly once unless replace_all); edit.create(path, content)
    \\- search.glob(pattern) -> list[str] (supports **); search.rg(query, path='.') -> list[{'match': str}]
    \\- sh.run(cmd, cwd=None, timeout=120, escalate=False, justification=None) -> {'exit_code','stdout','stderr','timed_out'}; sh.bg(cmd, cwd=None, name=None, escalate=False, justification=None) -> {'id'}; sh.bg_status(id)
    \\- harness.list_skills(); harness.load_skill(name) -> str; harness.read_memory() -> str
    \\
;

const RLM_INSTRUCTIONS =
    \\- await rlm.gather([task, ...]) runs subagents in parallel and returns [{'name','ok','result',...}]
    \\- await rlm.spawn(task, name=None, background=True) -> {'id'}; await rlm.wait(id) -> result
    \\
;

const TAIL_INSTRUCTIONS =
    \\A rejected or blocked action raises HostCallError carrying the reason — adapt instead of retrying blindly.
    \\Print what you need to see: only stdout/stderr and the trailing expression value are returned to you.
    \\When the task is done, answer the user directly without calling the tool.
;

/// Tells the model what the permission mode and sandbox let it do, so it
/// neither fights the sandbox nor assumes protection that is not there.
fn writeModeInstructions(w: *std.Io.Writer, mode: frames.PermissionMode, profile: sandbox.Profile) !void {
    try w.print("\n## Permission mode: {s}\n", .{mode.toString()});
    switch (profile) {
        .workspace_write, .read_only => {
            try w.writeAll(
                \\Your Python code and sh.run/sh.bg commands run inside an OS sandbox: no network, the filesystem is read-only except /tmp
            );
            if (profile == .workspace_write)
                try w.writeAll(" and the workspace (its .git directory stays read-only).\n")
            else
                try w.writeAll(" (the workspace itself is read-only).\n");
        },
        .none => if (sandbox.Profile.forMode(mode) != .none and mode != .auto) try w.writeAll(
            \\No OS sandbox is available on this machine, so every python_repl cell is shown to the user for approval before it runs.
            \\
        ),
    }
    switch (mode) {
        .plan => try w.writeAll(
            \\Plan mode is read-only: investigate, then present a concrete plan and wait for the user to switch modes. File edits are blocked and running anything outside the sandbox is not possible.
            \\
        ),
        .ask, .auto_edit => {
            try w.writeAll(if (mode == .ask)
                "Make file changes with edit.replace / edit.create / fs.write so the user reviews each diff before it is applied.\n"
            else
                "Make file changes with edit.replace / edit.create / fs.write; workspace edits are applied without asking, edits outside the workspace ask the user.\n");
            if (profile != .none) try w.writeAll(
                \\When a command fails because of the sandbox (no network, read-only path such as .git or files outside the workspace), rerun that one command with sh.run(cmd, escalate=True, justification="<why, for the user>"); the user approves it and it runs outside the sandbox. Do not ask in chat first, and do not escalate commands that work inside the sandbox.
                \\
            );
        },
        .auto => try w.writeAll(if (profile != .none)
            \\Make file changes with edit.replace / edit.create / fs.write; workspace edits are applied without asking.
            \\When a command fails because of the sandbox (no network, read-only path such as .git or files outside the workspace), rerun that one command with sh.run(cmd, escalate=True, justification="<why>"). A safety reviewer approves or blocks it, and edits outside the workspace, in the user's place; a block raises the reason. Do not escalate commands that work inside the sandbox, stay within what the user asked for, and never try to get around a block.
            \\
        else
            \\Auto mode: no OS sandbox is available on this machine. A safety reviewer reads every python_repl cell before it runs and may block it; a blocked cell returns the reason. Keep cells focused, stay within what the user asked for, and never try to get around a block.
            \\
        ),
        .full_access => try w.writeAll(
            \\Full access: there is no sandbox and nothing asks for approval. Stay within the task; anything destructive or outside the workspace is your responsibility.
            \\
        ),
    }
}

pub const HarnessManager = struct {
    allocator: Allocator,
    io: std.Io,
    workspace: []u8,
    home_dir: []u8,

    pub fn init(allocator: Allocator, io: std.Io, workspace: []const u8, home_dir: []const u8) !HarnessManager {
        const ws = try allocator.dupe(u8, workspace);
        errdefer allocator.free(ws);
        return .{ .allocator = allocator, .io = io, .workspace = ws, .home_dir = try allocator.dupe(u8, home_dir) };
    }

    pub fn deinit(self: *HarnessManager) void {
        self.allocator.free(self.workspace);
        self.allocator.free(self.home_dir);
        self.* = undefined;
    }

    pub fn skillsRoot(self: *HarnessManager) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}/.pylon/skills", .{self.workspace});
    }

    pub fn skillPath(self: *HarnessManager, name: []const u8) ![]u8 {
        if (!frames.isValidSessionId(name)) return error.InvalidSkillName;
        return std.fmt.allocPrint(self.allocator, "{s}/.pylon/skills/{s}/SKILL.md", .{ self.workspace, name });
    }

    pub fn memoryPath(self: *HarnessManager) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}/memory.md", .{self.home_dir});
    }

    /// Discovers skills under `<workspace>/.pylon/skills/*/SKILL.md`.
    pub fn discoverSkills(self: *HarnessManager) !std.ArrayList(SkillInfo) {
        var out: std.ArrayList(SkillInfo) = .empty;
        errdefer {
            for (out.items) |*s| s.deinit(self.allocator);
            out.deinit(self.allocator);
        }
        const skills_root = try self.skillsRoot();
        defer self.allocator.free(skills_root);
        var dir = std.Io.Dir.cwd().openDir(self.io, skills_root, .{ .iterate = true }) catch return out;
        defer dir.close(self.io);

        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .directory or !frames.isValidSessionId(entry.name)) continue;
            const skill_path = try self.skillPath(entry.name);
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
                .description = try self.allocator.dupe(u8, first_line[0..@min(first_line.len, 200)]),
            });
        }
        std.mem.sort(SkillInfo, out.items, {}, struct {
            fn lt(_: void, a: SkillInfo, b: SkillInfo) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lt);
        return out;
    }

    pub fn skillsCount(self: *HarnessManager) usize {
        var skills = self.discoverSkills() catch return 0;
        defer {
            for (skills.items) |*s| s.deinit(self.allocator);
            skills.deinit(self.allocator);
        }
        return skills.items.len;
    }

    pub fn loadSkill(self: *HarnessManager, name: []const u8) ![]u8 {
        const path = try self.skillPath(name);
        defer self.allocator.free(path);
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(256 * 1024)) catch |err| switch (err) {
            error.FileNotFound => error.SkillNotFound,
            else => err,
        };
    }

    pub fn readAgentsMd(self: *HarnessManager) ?[]u8 {
        const path = std.fmt.allocPrint(self.allocator, "{s}/AGENTS.md", .{self.workspace}) catch return null;
        defer self.allocator.free(path);
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(128 * 1024)) catch null;
    }

    pub fn readMemory(self: *HarnessManager) ![]u8 {
        const path = try self.memoryPath();
        defer self.allocator.free(path);
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(128 * 1024)) catch |err| switch (err) {
            error.FileNotFound => self.allocator.dupe(u8, ""),
            else => err,
        };
    }

    /// System prompt for one model call: base SDK guide + AGENTS.md + memory +
    /// the skill index (skill bodies are loaded on demand).
    /// `profile` is the sandbox the mode actually gets (`.none` when no
    /// sandbox backend is available).
    pub fn buildInstructions(self: *HarnessManager, allow_rlm: bool, mode: frames.PermissionMode, profile: sandbox.Profile) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();
        const w = &aw.writer;
        try w.writeAll(BASE_INSTRUCTIONS);
        if (allow_rlm) try w.writeAll(RLM_INSTRUCTIONS) else try w.writeAll("- rlm is unavailable at this subagent depth.\n");
        try w.writeAll(TAIL_INSTRUCTIONS);
        try writeModeInstructions(w, mode, profile);
        try w.print("\nWorkspace root: {s}\n", .{self.workspace});

        if (self.readAgentsMd()) |agents| {
            defer self.allocator.free(agents);
            try w.print("\n## Project instructions (AGENTS.md)\n{s}\n", .{agents});
        }
        const memory = self.readMemory() catch try self.allocator.dupe(u8, "");
        defer self.allocator.free(memory);
        if (std.mem.trim(u8, memory, " \r\n\t").len > 0) {
            try w.print("\n## User memory\n{s}\n", .{memory});
        }
        var skills = self.discoverSkills() catch std.ArrayList(SkillInfo).empty;
        defer {
            for (skills.items) |*s| s.deinit(self.allocator);
            skills.deinit(self.allocator);
        }
        if (skills.items.len > 0) {
            try w.writeAll("\n## Skills (load with harness.load_skill(name) when relevant)\n");
            for (skills.items) |s| try w.print("- {s}: {s}\n", .{ s.name, s.description });
        }
        return aw.toOwnedSlice();
    }

    /// Turns a model-suggested change into a proposal with a daemon-chosen
    /// target path and a diff against the current file.
    pub fn makeProposal(self: *HarnessManager, id: []const u8, kind: ProposalKind, name: []const u8, reason: []const u8, content: []const u8) !RefineProposal {
        const target = switch (kind) {
            .skill => try self.skillPath(name),
            .memory => try self.memoryPath(),
        };
        errdefer self.allocator.free(target);
        const current = std.Io.Dir.cwd().readFileAlloc(self.io, target, self.allocator, .limited(256 * 1024)) catch try self.allocator.dupe(u8, "");
        defer self.allocator.free(current);
        const display = if (std.mem.startsWith(u8, target, self.workspace)) std.mem.trimStart(u8, target[self.workspace.len..], "/") else target;
        const d = try diff.unifiedDiff(self.allocator, display, current, content);
        errdefer self.allocator.free(d);
        const id_dup = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_dup);
        const reason_dup = try self.allocator.dupe(u8, reason);
        errdefer self.allocator.free(reason_dup);
        return .{
            .id = id_dup,
            .kind = kind,
            .target = target,
            .reason = reason_dup,
            .diff = d,
            .new_content = try self.allocator.dupe(u8, content),
        };
    }

    pub fn applyProposal(self: *HarnessManager, p: *const RefineProposal) !void {
        try atomicWriteFile(self.allocator, self.io, p.target, p.new_content, .default_file);
    }

    pub fn proposalsToJson(self: *HarnessManager, proposals: []const RefineProposal) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();
        try aw.writer.writeAll("{\"proposals\":[");
        for (proposals, 0..) |p, idx| {
            if (idx > 0) try aw.writer.writeByte(',');
            var o = try frames.JsonObject.init(self.allocator);
            defer o.deinit();
            try o.str("id", p.id);
            try o.str("kind", p.kind.toString());
            try o.str("target", p.target);
            try o.str("reason", p.reason);
            try o.str("diff", p.diff);
            try o.str("new_content", p.new_content);
            const obj = try o.finish();
            defer self.allocator.free(obj);
            try aw.writer.writeAll(obj);
        }
        try aw.writer.writeAll("]}");
        return aw.toOwnedSlice();
    }
};

test "HarnessManager applies a skill proposal and injects it into instructions" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var ws_buf: [128]u8 = undefined;
    var hm_buf: [128]u8 = undefined;
    const ts = std.Io.Clock.real.now(io).toNanoseconds();
    const tmp_ws = try std.fmt.bufPrint(&ws_buf, "/tmp/pylon_ws_{d}", .{ts});
    const tmp_hm = try std.fmt.bufPrint(&hm_buf, "/tmp/pylon_hm_{d}", .{ts});
    defer std.Io.Dir.cwd().deleteTree(io, tmp_ws) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, tmp_hm) catch {};

    var hm = try HarnessManager.init(alloc, io, tmp_ws, tmp_hm);
    defer hm.deinit();

    var p = try hm.makeProposal("ref-1", .skill, "zig-tips", "observed", "# Zig tips\nUse zig build test.\n");
    defer p.deinit(alloc);
    try std.testing.expect(std.mem.indexOf(u8, p.diff, "+# Zig tips") != null);
    try hm.applyProposal(&p);
    try std.testing.expectEqual(@as(usize, 1), hm.skillsCount());

    const skill = try hm.loadSkill("zig-tips");
    defer alloc.free(skill);
    try std.testing.expect(std.mem.startsWith(u8, skill, "# Zig tips"));
    try std.testing.expectError(error.InvalidSkillName, hm.loadSkill("../x"));

    const instr = try hm.buildInstructions(true, .ask, .workspace_write);
    defer alloc.free(instr);
    try std.testing.expect(std.mem.indexOf(u8, instr, "- zig-tips: Zig tips") != null);
}
