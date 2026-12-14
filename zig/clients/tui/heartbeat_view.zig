const std = @import("std");
const j = @import("state/state_json.zig");
const A = std.mem.Allocator;
const S = []const u8;
const V = j.Value;
const text = j.text;
const trim = @import("../../core/text.zig").trim;

fn eq(a: S, b: S) bool {
    return std.mem.eql(u8, a, b);
}

fn number(s: S) ?u32 {
    return std.fmt.parseUnsigned(u32, s, 10) catch null;
}

fn human(a: A, expr: S) !S {
    var it = std.mem.tokenizeAny(u8, expr, " \r\n\t");
    var f: [5]S = undefined;
    for (&f) |*v| v.* = it.next() orelse return expr;
    if (it.next() != null or !eq(f[3], "*")) return expr;
    const daily = eq(f[2], "*") and eq(f[4], "*");
    if (daily and eq(f[1], "*")) {
        if (eq(f[0], "*") or eq(f[0], "*/1")) return "every minute";
        if (std.mem.startsWith(u8, f[0], "*/")) return a.print("every {d} minutes", .{number(f[0][2..]) orelse return expr});
        const minute = number(f[0]) orelse return expr;
        if (minute == 0) return "hourly";
        return a.print("hourly at :{d:0>2}", .{minute});
    }
    const minute = number(f[0]) orelse return expr;
    if (daily and minute == 0 and std.mem.startsWith(u8, f[1], "*/")) {
        const step = number(f[1][2..]) orelse return expr;
        if (step == 1) return "hourly";
        return a.print("every {d} hours", .{step});
    }
    const hour = number(f[1]) orelse return expr;
    const day: S = if (daily) "daily" else if (eq(f[2], "1") and eq(f[4], "*")) "monthly" else blk: {
        if (!eq(f[2], "*")) return expr;
        const weekday = number(f[4]) orelse return expr;
        if (weekday > 7) return expr;
        const names = [_]S{ "Sundays", "Mondays", "Tuesdays", "Wednesdays", "Thursdays", "Fridays", "Saturdays" };
        break :blk names[weekday % 7];
    };
    return a.print("{s} {d:0>2}:{d:0>2}", .{ day, hour, minute });
}

pub fn schedule(a: A, row: V, detail: bool) !S {
    const expr = trim(text(row, "cron"));
    if (expr.len > 0) {
        const label = try human(a, expr);
        if (detail and !eq(label, expr)) return a.print("{s} UTC ({s})", .{ label, expr });
        return a.print("{s} UTC", .{label});
    }
    const seconds = j.int(row, "every_seconds");
    if (seconds <= 0) return "—";
    for ([_]i64{ 86400, 3600, 60, 1 }, "dhms") |size, unit| {
        if (@mod(seconds, size) == 0) return a.print("every {d}{c}", .{ @divExact(seconds, size), unit });
    }
    unreachable;
}

pub fn status(s: anytype, state: V) !void {
    var current: V = .null;
    var multiple = false;
    for (j.items(j.get(state, "schedules"))) |job| {
        if (j.flag(job, "agent_owned") or text(job, "delivery_mode").len == 0 or eq(text(job, "status"), "cancelled")) continue;
        if (j.flag(job, "current_heartbeat")) {
            current = job;
            multiple = false;
            break;
        }
        multiple = current != .null;
        current = job;
    }
    if (multiple) return s.notice("Multiple user heartbeats. Use /heartbeat list and specify a job ID.");
    if (current == .null) return s.notice("No user heartbeat. Use /heartbeat 5m <prompt> to add one.");
    var buf: [96]u8 = undefined;
    const next = @import("state/state_commands.zig").localScheduleTime(&buf, j.int(current, "next_at_ms"));
    try s.noticeFmt("Heartbeat · {s} · {s} · {s}\nJob {s} · next {s} · runs {d}\n{s}{s}{s}", .{
        text(current, "status"), try schedule(s.a(), current, true),                 delivery(current),
        text(current, "id"),     next,                                               j.int(current, "run_count"),
        text(current, "prompt"), if (text(current, "reason").len == 0) "" else "\n", text(current, "reason"),
    });
}

fn delivery(row: V) S {
    return if (eq(text(row, "delivery_mode"), "steer")) "steer" else "follow-up";
}

fn resumeJob(row: V) bool {
    return eq(text(row, "status"), "paused") or eq(text(row, "status"), "failed");
}

pub const Picker = struct {
    // Retain both IDs across catalog reorders. A different session may own
    // another job with the same ID.
    owner: S = "",
    id: S = "",
    action: ?usize = null,
    confirming: bool = false,

    pub fn deinit(p: *Picker, a: A) void {
        a.free(p.owner);
        a.free(p.id);
        p.* = .{};
    }

    fn focus(p: *Picker, a: A, row: V) !void {
        const owner = try a.dupe(u8, text(row, "session_id"));
        errdefer a.free(owner);
        const id = try a.dupe(u8, text(row, "id"));
        p.deinit(a);
        p.owner = owner;
        p.id = id;
    }

    fn selected(p: *Picker, s: anytype) !usize {
        const rows = s.panels.rows(.heartbeats);
        for (rows, 0..) |row, i| {
            if (eq(text(row, "id"), p.id) and eq(text(row, "session_id"), p.owner)) return i;
        }
        if (rows.len > 0) try p.focus(s.allocator, rows[0]) else p.deinit(s.allocator);
        return 0;
    }

    pub fn click(p: *Picker, s: anytype, row: usize) void {
        if (p.action != null) {
            p.action = @min(row, 1);
            p.confirming = false;
            return;
        }
        const rows = s.panels.rows(.heartbeats);
        if (row < rows.len) p.focus(s.allocator, rows[row]) catch return;
    }

    pub fn render(p: *Picker, s: anytype, a: A, scroll: *usize) !@import("view.zig").Modal {
        const rows = s.panels.rows(.heartbeats);
        const index = try p.selected(s);
        const cur = if (rows.len > 0) rows[index] else V.null;
        const labels = try a.alloc(S, if (p.action != null) 2 else rows.len);
        if (p.action != null) {
            labels[0] = if (resumeJob(cur)) "Resume heartbeat" else "Pause heartbeat";
            labels[1] = "Stop heartbeat";
        } else for (rows, 0..) |row, i| {
            labels[i] = try a.print("{s} · {s} · {s} · {s} · {s}", .{ text(row, "status"), try schedule(a, row, false), delivery(row), text(row, "title"), text(row, "prompt") });
        }
        return .{
            .placement = .main_pane,
            .title = if (p.action != null) "Heartbeat details" else try a.print("Heartbeats · all sessions ({d})", .{rows.len}),
            .details = try @import("panel_rows.zig").heartbeatDetails(a, cur),
            .rows = labels,
            .rows_first = p.action == null,
            .selected = p.action orelse index,
            .scroll = scroll,
            .hint = if (p.confirming) "Stop this heartbeat? y confirm · Esc cancel" else if (p.action != null) "↑/↓ action · Enter apply · ← back · Esc close" else "Enter/→ details · p pause/resume · s stop · r refresh · Esc close",
        };
    }

    pub fn key(p: *Picker, s: anytype, k: @import("keybindings.zig").Key, scroll: *usize) !void {
        const kb = &s.keybindings;
        const index = try p.selected(s);
        const rows = s.panels.rows(.heartbeats);
        if (kb.matches(.selectCancel, k) or (k.ctrl and k.is("c"))) {
            if (p.confirming) p.confirming = false else s.panel = .none;
            return;
        }
        if (kb.matches(.modalBack, k)) {
            if (p.action == null) s.panel = .none;
            p.action = null;
            p.confirming = false;
            scroll.* = 0;
            return;
        }
        if (k.plain() and k.is("r")) {
            p.confirming = false;
            return s.request("heartbeat.list", .{});
        }
        if (rows.len == 0) return;
        const up = kb.matches(.selectUp, k);
        if (up or kb.matches(.selectDown, k)) {
            p.confirming = false;
            scroll.* = 0;
            if (p.action != null) p.action = @intFromBool(!up) else try p.focus(s.allocator, rows[if (up) index -| 1 else @min(index + 1, rows.len - 1)]);
            return;
        }
        const enter = kb.matches(.selectConfirm, k);
        if (!p.confirming and p.action == null and (enter or kb.matches(.modalOpen, k))) {
            p.action = 0;
            scroll.* = 0;
            return;
        }
        if ((k.plain() and k.is("s")) or (enter and p.action == 1)) {
            p.confirming = true;
            return;
        }
        const Action = @import("../../core/protocol/commands.zig").HeartbeatAction;
        const action: Action = if (p.confirming and k.plain() and k.is("y")) .stop else if (!p.confirming and ((k.plain() and k.is("p")) or (enter and p.action == 0)))
            (if (resumeJob(rows[index])) .@"resume" else .pause)
        else
            return;
        try s.request("heartbeat.manage", .{ .session_id = p.owner, .id = p.id, .action = action });
        p.action = null;
        p.confirming = false;
        scroll.* = 0;
    }
};
