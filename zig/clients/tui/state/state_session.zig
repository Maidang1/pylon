const std = @import("std");
const j = @import("state_json.zig");
const V = std.json.Value;
const eq = std.mem.eql;

pub fn apply(s: anytype, event: []const u8, p: V) !bool {
    if (eq(u8, event, "session.exported")) {
        try s.noticeFmt("Exported session to {s}", .{j.text(p, "path")});
    } else if (eq(u8, event, "session.renamed")) {
        if (j.text(p, "session_id").len > 0) {
            if (eq(u8, j.text(p, "session_id"), s.session_id)) s.title = try s.str(j.text(p, "title"));
            if (s.panel == .sessions) try s.refreshSessions();
            return true;
        }
        s.title = try s.str(j.text(p, "title"));
        try s.noticeFmt("Renamed session to {s}", .{s.title});
    } else if (eq(u8, event, "session.info_result")) {
        try s.noticeFmt("{s}\nSession: {s}\nWorkspace: {s}\nModel: {s}\nMode: {s}\nTurns: {d} · Tokens: {d} · Kernel: {s}", .{ j.text(p, "title"), j.text(p, "session_id"), j.text(p, "workspace"), j.text(p, "model"), j.text(p, "mode"), j.int(p, "turn_count"), j.int(p, "total_tokens"), if (j.flag(p, "kernel_alive")) "running" else "stopped" });
    } else if (eq(u8, event, "session.tree_result")) {
        try tree(s, p);
    } else if (eq(u8, event, "session.paths_result")) {
        try s.noticeFmt("Session journal: {s}\nArtifacts: {s}", .{ j.text(p, "journal"), j.text(p, "artifacts") });
    } else if (eq(u8, event, "rlm.depth_result")) {
        const d = j.get(p, "depth");
        if (d == .integer and d.integer >= 0 and d.integer <= 8) s.max_depth = @intCast(d.integer);
        try s.noticeFmt("Maximum subagent depth: {d}", .{j.int(p, "depth")});
    } else if (eq(u8, event, "hooks.state")) {
        var out: std.Io.Writer.Allocating = .init(s.allocator);
        defer out.deinit();
        const rows = j.items(j.get(p, "hooks"));
        if (rows.len == 0) {
            try out.writer.writeAll("No hooks configured.");
        } else {
            try out.writer.print("Hooks ({d}):", .{rows.len});
            for (rows) |h| {
                const m = j.text(h, "matcher");
                const plug = j.text(h, "plugin");
                if (plug.len > 0) {
                    try out.writer.print("\n- {s} [{s}] ({s}:{s}) {s}", .{ j.text(h, "event"), if (m.len == 0) "*" else m, j.text(h, "source"), plug, j.text(h, "command") });
                } else {
                    try out.writer.print("\n- {s} [{s}] ({s}) {s}", .{ j.text(h, "event"), if (m.len == 0) "*" else m, j.text(h, "source"), j.text(h, "command") });
                }
            }
        }
        const diags = j.items(j.get(p, "diagnostics"));
        for (diags) |d| {
            if (d == .string) try out.writer.print("\n[diag] {s}", .{d.string});
        }
        try s.notice(out.written());
    } else if (eq(u8, event, "plugins.state")) {
        var out: std.Io.Writer.Allocating = .init(s.allocator);
        defer out.deinit();
        const rows = j.items(j.get(p, "plugins"));
        if (rows.len == 0) {
            try out.writer.writeAll("No plugins installed.");
        } else {
            try out.writer.print("Plugins ({d}):", .{rows.len});
            for (rows) |pl| {
                const comp = j.get(pl, "components");
                try out.writer.print("\n- {s} ({s}) [{s}] {s} · skills:{d} cmds:{d} prompts:{d} agents:{d} hooks:{d} mcp:{d}", .{
                    j.text(pl, "name"),
                    j.text(pl, "version"),
                    j.text(pl, "scope"),
                    if (j.flag(pl, "enabled")) "enabled" else "disabled",
                    j.int(comp, "skills"),
                    j.int(comp, "commands"),
                    j.int(comp, "prompts"),
                    j.int(comp, "agents"),
                    j.int(comp, "hooks"),
                    j.int(comp, "mcp_servers"),
                });
            }
        }
        const diags = j.items(j.get(p, "diagnostics"));
        for (diags) |d| {
            if (d == .string) try out.writer.print("\n[diag] {s}", .{d.string});
        }
        try s.notice(out.written());
    } else if (eq(u8, event, "workspace.reloaded")) {
        try s.notice("Reloaded skills, hooks, plugins, and MCP state.");
    } else if (eq(u8, event, "refine.revisions")) {
        var out: std.Io.Writer.Allocating = .init(s.allocator);
        defer out.deinit();
        for (j.items(j.get(p, "revisions")), 0..) |row, i| {
            if (i > 0) try out.writer.writeAll("\n\n");
            try out.writer.print("{s} · {s} · {s}\n{s}", .{ j.text(row, "id"), if (j.flag(row, "restored")) "restored" else "applied", j.text(row, "target"), j.text(row, "reason") });
        }
        try s.notice(if (out.written().len > 0) out.written() else "No refinements applied in this session.");
    } else if (eq(u8, event, "long_tasks.state")) {
        const old: V = if (s.task_state) |old| old.value else .null;
        const g = j.get(p, "goal");
        const goal_changed = g == .object and !eq(u8, j.text(g, "status"), j.text(j.get(old, "goal"), "status"));
        if (s.requested_tasks or goal_changed or scheduleFinished(old, p)) try describeTasks(s, p);
        const next = try j.snapshot(s.allocator, p);
        if (s.task_state) |old_snapshot| old_snapshot.deinit();
        s.task_state = next;
        s.requested_tasks = false;
    } else return false;
    return true;
}

fn scheduleFinished(old: V, next: V) bool {
    for (j.items(j.get(old, "schedules"))) |before| {
        if (!eq(u8, j.text(before, "status"), "running")) continue;
        for (j.items(j.get(next, "schedules"))) |after| {
            if (eq(u8, j.text(before, "id"), j.text(after, "id")) and !eq(u8, j.text(after, "status"), "running")) return true;
        }
    }
    return false;
}

fn describeTasks(s: anytype, p: V) !void {
    var out: std.Io.Writer.Allocating = .init(s.allocator);
    defer out.deinit();
    const w = &out.writer;
    const goal = j.get(p, "goal");
    if (goal == .object) {
        try w.print("Goal ({s}) {s}\n{d}/{d} turns · {d}/{d} tokens · {d}s budget", .{ j.text(goal, "status"), j.text(goal, "objective"), j.int(goal, "turns_used"), j.int(goal, "max_turns"), j.int(goal, "tokens_used"), j.int(goal, "max_tokens"), j.int(goal, "max_seconds") });
        if (j.text(goal, "reason").len > 0) try w.print(" · {s}", .{j.text(goal, "reason")});
        if (j.text(goal, "gate").len > 0) {
            try w.print("\nGate ({d}/{d}): {s}", .{ j.int(goal, "gate_attempts"), j.int(goal, "max_gate"), j.text(goal, "gate") });
            const result = j.get(goal, "last_gate");
            if (result == .object) try w.print("\n{s} · exit {f} · {s} · {s}\n{s}{s}{s}", .{ j.text(result, "status"), std.json.fmt(j.get(result, "exit_code"), .{}), j.text(result, "cwd"), j.text(result, "sandbox"), j.text(result, "stdout"), j.text(result, "stderr"), if (j.flag(result, "truncated")) "\n[truncated]" else "" });
        }
    } else try w.writeAll("No goal set.");
    const jobs = j.items(j.get(p, "schedules"));
    for (jobs) |job| {
        try w.print("\n\n{s} · {s} · ", .{ j.text(job, "id"), j.text(job, "status") });
        if (j.text(job, "cron").len > 0) try w.print("{s} UTC", .{j.text(job, "cron")}) else if (j.int(job, "every_seconds") > 0) try w.print("every {d}s", .{j.int(job, "every_seconds")}) else try w.writeAll(if (j.int(job, "loop_expires_at_ms") > 0) "self-paced" else "once");
        var date_buf: [96]u8 = undefined;
        try w.print(" · {s}", .{@import("state_commands.zig").localScheduleTime(&date_buf, j.int(job, "next_at_ms"))});
        const prompt = j.text(job, "prompt");
        try w.print("\n{s}", .{if (prompt.len > 0) prompt else "Default loop instructions"});
        if (j.text(job, "reason").len > 0) try w.print("\n{s}", .{j.text(job, "reason")});
    }
    if (jobs.len == 0) try w.writeAll("\n\nNo scheduled prompts.");
    try s.notice(out.written());
}

fn tree(s: anytype, p: V) !void {
    const turns = j.items(j.get(p, "turns"));
    if (turns.len == 0) return s.notice("This session has no recorded turns.");
    var out: std.Io.Writer.Allocating = .init(s.allocator);
    defer out.deinit();
    var scratch = std.heap.ArenaAllocator.init(s.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var children = std.AutoHashMap(i64, std.ArrayList(V)).init(a);
    for (turns) |row| {
        // Journal IDs start at one; the null parent groups top-level turns.
        const group = try children.getOrPut(j.int(row, "parent_turn_id"));
        if (!group.found_existing) group.value_ptr.* = .empty;
        try group.value_ptr.append(a, row);
    }
    const roots = children.fetchRemove(0);
    const Group = struct { rows: []const V, next: usize = 0, prefix: []const u8 };
    var stack: std.ArrayList(Group) = .empty;
    if (roots) |root| try stack.append(a, .{ .rows = root.value.items, .prefix = "" });
    const current = j.int(p, "current_turn_id");
    while (stack.items.len > 0) {
        const group = &stack.items[stack.items.len - 1];
        const row = group.rows[group.next];
        group.next += 1;
        const branching = group.rows.len > 1;
        const last = group.next == group.rows.len;
        const prefix = group.prefix;
        if (last) _ = stack.pop();
        const id = j.int(row, "id");
        const connector: []const u8 = if (!branching) "" else if (last) "└─ " else "├─ ";
        try out.writer.print("{s}{s}#{d} {s}", .{ prefix, connector, id, j.text(row, "label") });
        if (id == current) try out.writer.writeAll(" (current)") else if (!j.flag(row, "active")) try out.writer.writeAll(" (off branch)");
        try out.writer.writeByte('\n');
        if (children.fetchRemove(id)) |descendants| {
            const indent = if (branching) try std.mem.concat(a, u8, &.{ prefix, if (last) "   " else "│  " }) else prefix;
            try stack.append(a, .{ .rows = descendants.value.items, .prefix = indent });
        }
    }
    try out.writer.writeAll("Use /tree <id> to continue after a turn, or /fork --turn <id> to branch before it.");
    try s.notice(out.written());
}

test "tree display follows each branch before showing its sibling" {
    const State = @import("state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    _ = try s.applyLine(
        \\{"type":"session.tree_result","payload":{"current_turn_id":13,"turns":[
        \\{"id":2,"parent_turn_id":null,"label":"first","active":true},
        \\{"id":6,"parent_turn_id":2,"label":"discarded","active":false},
        \\{"id":13,"parent_turn_id":2,"label":"alternative","active":true},
        \\{"id":14,"parent_turn_id":6,"label":"continued","active":false}]}}
    );
    try std.testing.expectEqualStrings("#2 first\n├─ #6 discarded (off branch)\n│  #14 continued (off branch)\n└─ #13 alternative (current)\n" ++
        "Use /tree <id> to continue after a turn, or /fork --turn <id> to branch before it.", s.entries.getLast().text);
}
