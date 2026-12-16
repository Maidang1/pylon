const std = @import("std");
const ot = @import("opentui");
const state = @import("../state/state.zig");
const view = @import("../view.zig");
const Surface = @import("../renderer/surface.zig").Surface;
const Allocator = std.mem.Allocator;

const text_utils = @import("../renderer/text.zig");

const Activity = struct { verb: []const u8, detail: []const u8 = "", amber: bool = false };

fn activeActivity(a: Allocator, s: *const state.State) !Activity {
    if (s.panels.question() != null) return .{ .verb = "Waiting for answer" };
    if (s.panels.approval() != null or s.panels.trust() != null) {
        return .{ .verb = "Waiting for approval", .amber = true };
    }
    var i = s.entries.items.len;
    while (i > 0) {
        i -= 1;
        const e = s.entries.items[i];
        switch (e.kind) {
            .user => break,
            .ptc => if (e.ok == null) {
                const step = try @import("../step_summary.zig").step(a, e.code);
                return .{ .verb = "Running Python", .detail = step };
            },
            .shell => if (e.exit_code == null) {
                const cmd = text_utils.firstNonEmptyLine(e.command);
                return if (cmd.len > 0)
                    .{ .verb = "Running", .detail = try a.print("! {s}", .{cmd}) }
                else
                    .{ .verb = "Running shell" };
            },
            .mcp => if (e.ok == null) {
                return .{ .verb = "Calling", .detail = try a.print("mcp.{s}.{s}", .{ e.server, e.tool }) };
            },
            .thinking => if (!e.complete) {
                return .{ .verb = "Thinking" };
            },
            .assistant => if (!e.complete) {
                return .{ .verb = "Responding" };
            },
            else => {},
        }
    }
    return .{ .verb = "Working" };
}

pub fn working(t: Surface, f: view.Frame, a: Allocator, box_x: u32, box_w: u32, working_y: u32) !void {
    const act = try activeActivity(a, f.state);
    const spin = text_utils.spinnerGlyph(f.spinner_frame);
    const suffix = if (f.state.panels.question() != null) " (esc to cancel question)" else if (f.busy_elapsed_s) |sec| blk: {
        const dur = try text_utils.formatDurationSec(a, sec);
        break :blk if (box_w >= 44)
            try a.print(" ({s} · esc to interrupt)", .{dur})
        else
            try a.print(" ({s} · esc)", .{dur});
    } else if (box_w >= 44) " (esc to interrupt)" else " (esc)";

    const wx = box_x;
    const max_w = t.width -| wx -| 1;
    if (max_w > 0) {
        const spin_cells = try text_utils.countLineCells(spin);
        try t.fitted(wx, working_y, max_w, spin, if (act.amber) t.colors.amber else t.colors.cyan, true);
        const label_x = wx + spin_cells + 1;
        if (label_x < wx + max_w) {
            const rem = (wx + max_w) - label_x;
            const suffix_cells = try text_utils.countLineCells(suffix);
            const show_suffix = rem > suffix_cells + 3;
            const text_max = if (show_suffix) rem - suffix_cells else rem;
            const verb_cells = try text_utils.countLineCells(act.verb);
            const verb_color = if (act.amber) t.colors.amber else t.colors.fg_bright;
            try t.fitted(label_x, working_y, text_max, act.verb, verb_color, true);
            var cursor_x = label_x + @min(verb_cells, text_max);
            if (act.detail.len > 0 and cursor_x + 4 < label_x + text_max) {
                try t.fitted(cursor_x, working_y, 3, " · ", t.colors.dim, false);
                cursor_x += 3;
                const detail_max = (label_x + text_max) - cursor_x;
                const detail_cells = try text_utils.countLineCells(act.detail);
                try t.fitted(cursor_x, working_y, detail_max, act.detail, t.colors.muted, false);
                cursor_x += @min(detail_cells, detail_max);
            }
            if (show_suffix) {
                try t.fitted(cursor_x, working_y, suffix_cells, suffix, t.colors.dim, false);
            }
        }
    }
}

pub fn footer(t: Surface, f: view.Frame, a: Allocator, show_working: bool) !void {
    const s = f.state;
    const compact = t.width < 90;
    const spin = text_utils.spinnerGlyph(f.spinner_frame);
    const Token = struct { text: []const u8, hint: []const u8 = "", color: ot.RGBA, bold: bool = false };
    const Mode = enum { plan, ask, auto_edit, auto, full_access };
    const parsed_mode = std.meta.stringToEnum(Mode, s.mode);
    const mode: Token = if (parsed_mode) |known| switch (known) {
        .plan => .{ .text = "Plan", .color = t.colors.purple },
        .ask => .{ .text = "Ask", .color = t.colors.amber },
        .auto_edit => .{ .text = "Auto-Edit", .color = t.colors.accent },
        .auto => .{ .text = "Auto", .color = t.colors.green },
        .full_access => .{ .text = "Full Access", .color = t.colors.red, .bold = true },
    } else .{ .text = s.mode, .color = t.colors.fg };
    const missing = std.mem.eql(u8, s.sandbox, "unavailable") and !std.mem.eql(u8, s.mode, "full_access");
    const row = t.height - 1;

    var running: usize = 0;
    for (s.panels.rows(.tasks)) |v| {
        if (std.mem.eql(u8, @import("../state/state_json.zig").text(v, "status"), "running")) running += 1;
    }
    const right_tokens = [_]Token{
        .{ .text = if (compact) "?" else "? 帮助", .color = t.colors.dim },
        .{ .text = if (running > 0) try a.print("{s} {d} bg", .{ spin, running }) else "", .color = t.colors.cyan },
    };
    var right_edge = t.width -| 1;
    for (right_tokens) |tok| {
        if (tok.text.len == 0) continue;
        const cells = try text_utils.countLineCells(tok.text);
        if (right_edge < 1 + cells) continue;
        const x = right_edge - cells;
        try t.label(x, row, tok.text, tok.color, tok.bold);
        right_edge = x -| 2;
    }

    const model_name = std.fs.path.basename(s.model);
    const effort_raw = @import("../state/state_json.zig").text(s.panels.config(), "reasoning_effort");
    const models = @import("../state/model_catalog.zig");
    const caps = @import("../../shared/model_capabilities.zig");
    const level = @import("../../../core/protocol/launch.zig").thinkingLevel(effort_raw) orelse "default";
    const effort = if (std.mem.eql(u8, level, "default")) "" else blk: {
        const levels = try models.declaredLevels(s, a, try models.currentRow(s, a));
        break :blk try a.print(" {s}{s}", .{ level, if (levels != null and caps.contains(levels.?, level)) "" else "?" });
    };
    const tier = @import("../state/state_json.zig").text(s.panels.config(), "service_tier");
    const badge = if (!caps.contains(models.activeTarget(s).tiers(), tier)) "" else if (std.mem.eql(u8, tier, "priority")) " fast" else if (std.mem.eql(u8, tier, "flex")) " flex" else "";
    const model_str = if (model_name.len > 0) try a.print("{s}{s}{s}", .{ model_name, effort, badge }) else "";
    const display_path = if (s.workspace.len > 0) try t.displayWorkspace(a, s.workspace) else "";
    const base_name = if (display_path.len > 0) std.fs.path.basename(display_path) else "";
    const base_path = if (base_name.len > 0) base_name else display_path;
    const ctx_left: u8 = 100 -| s.ctx_percent;
    const ctx_color = if (ctx_left <= 15) t.colors.red else if (ctx_left <= 30) t.colors.amber else t.colors.dim;
    const ctx_bold = ctx_left <= 15;
    const ctx_text = if (t.width < 40)
        try a.print("{d}% left", .{ctx_left})
    else if (compact)
        try a.print("{d}% left", .{ctx_left})
    else
        try a.print("Context {d}% left", .{ctx_left});
    const mode_text = if (compact) mode.text else try a.print("{s} ⇧Tab", .{mode.text});
    const sbx_tok: Token = if (missing)
        .{ .text = if (compact) "!sbx" else "无沙箱", .color = t.colors.red, .bold = true }
    else if (!compact)
        .{ .text = "Standard", .color = t.colors.dim }
    else
        .{ .text = "", .color = t.colors.dim };
    const conn_tok: Token = if (s.busy or s.pending_turn)
        if (show_working)
            .{ .text = try a.print("{s} working", .{spin}), .color = t.colors.cyan }
        else
            .{ .text = "", .color = t.colors.dim }
    else switch (s.connection) {
        .connected => .{ .text = "", .color = t.colors.green },
        .disconnected => .{ .text = "○ 已断开", .color = t.colors.red },
        .selecting => .{ .text = "连接中", .color = t.colors.amber },
    };

    const speed = if (!s.show_speed) "" else if (s.latest_speed) |latest|
        try a.print("{d:.1} tok/s · avg {d:.1}", .{ latest, s.averageSpeed() })
    else
        "— tok/s";
    const speed_w = if (speed.len > 0) (try text_utils.countLineCells(speed)) + 3 else 0;
    const full_path_w = if (display_path.len > 0) try text_utils.countLineCells(display_path) else 0;
    const base_path_w = if (base_path.len > 0) try text_utils.countLineCells(base_path) else 0;
    const model_w = if (model_str.len > 0) try text_utils.countLineCells(model_str) else 0;
    const mode_w = try text_utils.countLineCells(mode_text);
    const ctx_w = try text_utils.countLineCells(ctx_text);
    const sbx_w = if (sbx_tok.text.len > 0) (try text_utils.countLineCells(sbx_tok.text)) + 3 else 0;
    const conn_w = if (conn_tok.text.len > 0) (try text_utils.countLineCells(conn_tok.text)) + 3 else 0;
    const essential_w = 1 + mode_w + 3 + ctx_w + sbx_w + conn_w;
    const show_model = model_w > 0 and (conn_tok.text.len == 0 or essential_w + model_w + 3 <= right_edge);
    const used_before_path = essential_w + (if (show_model) model_w + 3 else 0);
    const path_text = if (display_path.len > 0) blk: {
        const avail = right_edge -| used_before_path -| speed_w -| 3;
        if (full_path_w <= avail) break :blk display_path;
        if (base_path_w <= avail) break :blk base_path;
        break :blk "";
    } else "";

    const core_tokens = [_]Token{
        .{ .text = if (show_model) model_str else "", .color = t.colors.fg, .bold = true },
        .{ .text = path_text, .color = t.colors.muted },
        .{ .text = mode.text, .hint = if (compact) "" else " ⇧Tab", .color = mode.color, .bold = mode.bold },
        .{ .text = ctx_text, .color = ctx_color, .bold = ctx_bold },
        sbx_tok,
        conn_tok,
    };
    const cache_pct = s.cacheHitPercent();
    const cache_tok: Token = if (cache_pct) |pct| .{
        .text = try a.print("Cache {d}%", .{pct}),
        .color = if (pct >= 30) t.colors.dim else t.colors.amber,
    } else .{ .text = "", .color = t.colors.dim };
    const sub_name = std.fs.path.basename(s.subagent_model);
    const sub_tok: Token = if (!compact and sub_name.len > 0)
        .{ .text = try a.print("sub:{s}", .{sub_name}), .color = t.colors.muted }
    else
        .{ .text = "", .color = t.colors.muted };
    const vars_len = s.panels.rows(.vars).len;

    const opt_tokens = [_]Token{
        .{ .text = speed, .color = t.colors.green },
        cache_tok,
        sub_tok,
        .{ .text = if (s.mcp_enabled > 0 or s.mcp_failed > 0) try a.print("{d}/{d} MCP", .{ s.mcp_ready, s.mcp_enabled }) else "", .color = if (s.mcp_failed > 0) t.colors.red else t.colors.muted },
        .{ .text = if (!compact and vars_len > 0) try a.print("py {d}v", .{vars_len}) else "", .color = t.colors.muted },
        .{ .text = if (!compact and (s.skills_total > 0 or s.skills_count > 0)) try a.print("{d}/{d} skills", .{ s.skills_count, s.skills_total }) else "", .color = t.colors.dim },
    };

    var left_x: u32 = 1;
    var emitted = false;
    const drawToken = struct {
        fn call(term: Surface, r: u32, lx: *u32, re: u32, first_done: *bool, tok: Token) !void {
            if (tok.text.len == 0) return;
            const sep_w: u32 = if (first_done.*) 3 else 0;
            const text_cells = try text_utils.countLineCells(tok.text);
            const hint_cells = if (tok.hint.len > 0) try text_utils.countLineCells(tok.hint) else 0;
            const cells = text_cells + hint_cells;
            if (lx.* + sep_w + cells > re) return;
            if (first_done.*) {
                try term.fitted(lx.*, r, 3, " · ", term.colors.dim, false);
                lx.* += 3;
            }
            try term.fitted(lx.*, r, text_cells, tok.text, tok.color, tok.bold);
            lx.* += text_cells;
            if (hint_cells > 0) {
                try term.fitted(lx.*, r, hint_cells, tok.hint, term.colors.dim, false);
                lx.* += hint_cells;
            }
            first_done.* = true;
        }
    }.call;

    for (core_tokens) |tok| try drawToken(t, row, &left_x, right_edge, &emitted, tok);
    for (opt_tokens) |tok| try drawToken(t, row, &left_x, right_edge, &emitted, tok);
}
