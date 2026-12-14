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
    } else if (eq(u8, event, "session.import_branches")) {
        if (j.items(j.get(p, "branches")).len == 0) {
            try s.notice("The file has no branches to import.");
        } else {
            try s.panels.set(.import_branches, p);
            s.panel = .import_branches;
        }
    } else if (eq(u8, event, "session.tree_result")) {
        try tree(s, p);
    } else if (eq(u8, event, "session.tree_switched")) {
        if (j.flag(p, "cancelled")) {
            try s.notice("Branch summary cancelled. Kept the current conversation.");
            return true;
        }
        const draft = j.text(p, "editor_text");
        if (draft.len > 0) s.tree_draft = try s.str(draft);
        if (!j.flag(p, "changed")) try s.notice("Already on this branch.");
    } else if (eq(u8, event, "telemetry.result")) {
        try @import("traces.zig").result(s, p);
    } else if (eq(u8, event, "session.trace_result")) {
        try @import("traces.zig").apply(s, p);
    } else if (eq(u8, event, "session.paths_result")) {
        var arena = std.heap.ArenaAllocator.init(s.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const journal = j.text(p, "journal");
        const artifacts = j.text(p, "artifacts");
        const details = if (s.paths != null and s.io != null)
            @import("../../shared/logs.zig").inventory(a, s.io.?, s.paths.?.*, journal, artifacts) catch |err|
                try a.print("Could not list logs ({s})\nSession journal: {s}\nArtifacts: {s}", .{ @errorName(err), journal, artifacts })
        else
            try a.print("Session journal: {s}\nArtifacts: {s}", .{ journal, artifacts });
        try s.panels.set(.logs, .{ .string = details });
        s.panel = .logs;
    } else if (eq(u8, event, "rlm.board_result")) {
        var arena = std.heap.ArenaAllocator.init(s.allocator);
        defer arena.deinit();
        try s.notice(try @import("../../shared/board.zig").format(arena.allocator(), p));
    } else if (eq(u8, event, "rlm.depth_result")) {
        const d = j.get(p, "depth");
        if (d == .integer) s.max_depth = std.math.cast(u32, d.integer) orelse s.max_depth;
        const err = j.text(p, "global_error");
        if (err.len > 0) {
            try s.noticeFmt("Maximum subagent depth: {d} in this session. Could not save the global default ({s}).", .{ j.int(p, "depth"), err });
            s.entries.items[s.entries.items.len - 1].tone = .@"error";
            return true;
        }
        const source = j.text(p, "source");
        const suffix = if (j.flag(p, "global_saved")) " · saved as global default" else if (source.len > 0) try s.a().print(" · {s}", .{source}) else "";
        try s.noticeFmt("Maximum subagent depth: {d}{s}", .{ j.int(p, "depth"), suffix });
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
        if (s.panel == .plugins) {
            try @import("resources.zig").update(s, p);
            return true;
        }
        if (j.get(p, "search") == .string) return true;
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
        if (j.flag(p, "ok")) {
            s.reload_terminal = true;
        } else if (s.panel == .plugins) {
            s.plugin_ui.message = "Workspace reload failed. Run /reload to retry.";
        } else try s.notice("Workspace reload failed. Kept the current terminal settings.");
    } else if (eq(u8, event, "refine.revisions")) {
        var out: std.Io.Writer.Allocating = .init(s.allocator);
        defer out.deinit();
        for (j.items(j.get(p, "revisions")), 0..) |row, i| {
            if (i > 0) try out.writer.writeAll("\n\n");
            if (j.flag(row, "automatic")) try out.writer.writeAll("[auto · compact] ");
            try out.writer.print("{s} · {s} · {s}\n{s}", .{ j.text(row, "id"), if (j.flag(row, "restored")) "restored" else "applied", j.text(row, "target"), j.text(row, "reason") });
        }
        try s.notice(if (out.written().len > 0) out.written() else "No refinements applied in this session.");
    } else if (eq(u8, event, "factory.report")) {
        try @import("factory.zig").report(s, p);
    } else if (eq(u8, event, "long_tasks.state")) {
        const old: V = if (s.task_state) |old| old.value else .null;
        const g = j.get(p, "goal");
        const goal_changed = g == .object and !eq(u8, j.text(g, "status"), j.text(j.get(old, "goal"), "status"));
        if (s.requested_tasks and s.requested_heartbeat) {
            try @import("../heartbeat_view.zig").status(s, p);
        } else if (s.requested_tasks or goal_changed or scheduleFinished(old, p)) try describeTasks(s, p);
        const next = try j.snapshot(s.allocator, p);
        if (s.task_state) |old_snapshot| old_snapshot.deinit();
        s.task_state = next;
        s.requested_tasks = false;
        s.requested_heartbeat = false;
    } else return false;
    return true;
}

pub fn describeChildren(s: anytype, arena: std.mem.Allocator, snapshot: V) ![]const u8 {
    // A child attachment receives the whole root's tree panel, including its siblings.
    const children = if (j.get(snapshot, "parent_id") == .string) &.{} else s.panels.rows(.rlm);
    return @import("usage_costs.zig").describe(arena, snapshot, s.session_id, children);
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
        if (j.text(job, "cron").len > 0 or j.text(job, "delivery_mode").len > 0) {
            try w.writeAll(try @import("../heartbeat_view.zig").schedule(s.a(), job, true));
        } else if (j.int(job, "every_seconds") > 0) try w.print("every {d}s", .{j.int(job, "every_seconds")}) else try w.writeAll(if (j.int(job, "loop_expires_at_ms") > 0) "self-paced" else "once");
        var date_buf: [96]u8 = undefined;
        if (j.get(job, "agent_owned") == .bool and j.get(job, "agent_owned").bool) try w.writeAll(" · RLM");
        const mode = j.text(job, "delivery_mode");
        if (mode.len > 0) try w.writeAll(if (eq(u8, mode, "steer")) " · steer" else " · follow-up");
        try w.print(" · {s}", .{@import("state_commands.zig").localScheduleTime(&date_buf, j.int(job, "next_at_ms"))});
        const prompt = j.text(job, "prompt");
        try w.print("\n{s}", .{if (prompt.len > 0) prompt else "Default loop instructions"});
        if (j.text(job, "reason").len > 0) try w.print("\n{s}", .{j.text(job, "reason")});
    }
    if (jobs.len == 0) try w.writeAll("\n\nNo scheduled prompts.");
    try s.notice(out.written());
}

/// The daemon sends the original text only to the requesting client. A draft
/// typed while waiting for the switch, including attachments, takes precedence.
pub fn restoreTreeDraft(s: anytype, prompt: anytype) !void {
    const draft = s.tree_draft orelse return;
    s.tree_draft = null;
    if (prompt.shell or prompt.pending != null or prompt.chips.items.len > 0 or std.mem.trim(u8, prompt.text(), " \r\n\t").len > 0)
        return s.notice("Kept your draft. The selected message was not inserted.");
    try prompt.setText(draft);
}

fn tree(s: anytype, p: V) !void {
    const values = @import("../../trace/trace_values.zig");
    if (s.panel != .none and s.panel != .tree) return;
    if (j.int(p, "label_entry_id") != 0 and s.panel != .tree) return;
    if (j.items(j.get(p, "entries")).len != 0) {
        try s.panels.set(.tree, p);
        s.panel = .tree;
        return;
    }
    const turns = j.items(j.get(p, "turns"));
    if (turns.len == 0) return s.notice("This session has no recorded turns.");
    var scratch = std.heap.ArenaAllocator.init(s.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var rows = values.array(a);
    var selected: i64 = 0;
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
        if (id == current) selected = @intCast(rows.array.items.len);
        const status: []const u8 = if (id == current) " (current)" else if (!j.flag(row, "active")) " (off branch)" else "";
        const label = try a.print("{s}{s}#{d}{s}  {s}", .{ prefix, connector, id, status, j.text(row, "label") });
        try rows.array.append(try values.object(a, .{ .id = values.n(id), .label = values.s(label) }));
        if (children.fetchRemove(id)) |descendants| {
            const indent = if (branching) try std.mem.concat(a, u8, &.{ prefix, if (last) "   " else "│  " }) else prefix;
            try stack.append(a, .{ .rows = descendants.value.items, .prefix = indent });
        }
    }
    try s.panels.set(.tree, try values.object(a, .{ .rows = rows, .selected = values.n(selected) }));
    s.panel = .tree;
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
    const rows = s.panels.rows(.tree);
    try std.testing.expectEqual(4, rows.len);
    try std.testing.expectEqualStrings("#2  first", j.text(rows[0], "label"));
    try std.testing.expectEqualStrings("├─ #6 (off branch)  discarded", j.text(rows[1], "label"));
    try std.testing.expectEqualStrings("│  #14 (off branch)  continued", j.text(rows[2], "label"));
    try std.testing.expectEqualStrings("└─ #13 (current)  alternative", j.text(rows[3], "label"));
    try std.testing.expectEqual(3, j.int(s.panels.get(.tree), "selected"));
}

test "branch edit restores multiline text once and keeps newer input" {
    const a = std.testing.allocator;
    const native = try @import("opentui").Context.init(a, std.testing.io, .{});
    defer native.deinit() catch unreachable;
    var prompt = try @import("../prompt.zig").Prompt.init(a, native);
    defer prompt.deinit();
    var s = @import("state.zig").State.init(a);
    defer s.deinit();
    const result =
        \\{"type":"session.tree_switched","payload":{"turn_id":12,"changed":true,"editor_text":"first\n继续"}}
    ;
    _ = try s.applyLine(result);
    try restoreTreeDraft(&s, &prompt);
    try std.testing.expectEqualStrings("first\n继续", prompt.text());
    try std.testing.expect(s.tree_draft == null);
    _ = try s.applyLine(result);
    try prompt.setText("new input");
    try restoreTreeDraft(&s, &prompt);
    try std.testing.expectEqualStrings("new input", prompt.text());
    try std.testing.expectEqual(0, s.outbound.items.len);
}

test "board result renders in the conversation without starting a turn" {
    const State = @import("state.zig").State;
    var s = State.init(std.testing.allocator);
    defer s.deinit();
    _ = try s.applyLine(
        \\{"type":"rlm.board_result","payload":{"topic":"review","latest_seq":5,"post_count":2,
        \\"posts":[{"seq":4,"topic":"review","message":"ready\nnow","author":"one","author_session_id":"a","created_at_ms":5}],
        \\"claims":[{"key":"src","owner":"one","owner_session_id":"a","note":"fix","acquired_at_ms":1,"expires_at_ms":1000}],
        \\"proposals":[{"proposal_id":"merge","total_voters":2,"tied":true}]}}
    );
    try std.testing.expectEqualStrings("Agent board · review · Posts 1/2 · Active claims 1 · Proposals 1\n#4 [review] one · ready now\nClaim · src · one · fix\nVote · merge · Voters 2 · Tied", s.entries.getLast().text);
    try std.testing.expect(!s.pending_turn and s.outbound.items.len == 0);
}
