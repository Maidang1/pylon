const std = @import("std");
const ot = @import("opentui");
const state = @import("../state/state.zig");
const view = @import("../view.zig");
const Surface = @import("../renderer/surface.zig").Surface;
const Allocator = std.mem.Allocator;

const text_utils = @import("../renderer/text.zig");

fn activeActivity(a: Allocator, s: *const state.State) !struct { label: []const u8, amber: bool } {
    if (s.panels.question() != null) return .{ .label = "Waiting for answer", .amber = false };
    if (s.panels.approval() != null or s.panels.trust() != null) {
        return .{ .label = "Waiting for approval", .amber = true };
    }
    var i = s.entries.items.len;
    while (i > 0) {
        i -= 1;
        const e = s.entries.items[i];
        switch (e.kind) {
            .user => break,
            .ptc => if (e.ok == null) {
                const step = try @import("../step_summary.zig").step(a, e.code);
                return .{
                    .label = if (step.len > 0) try a.print("Running Python · {s}", .{step}) else "Running Python",
                    .amber = false,
                };
            },
            .shell => if (e.exit_code == null) {
                const cmd = text_utils.firstNonEmptyLine(e.command);
                return .{
                    .label = if (cmd.len > 0) try a.print("Running ! {s}", .{cmd}) else "Running shell",
                    .amber = false,
                };
            },
            .mcp => if (e.ok == null) {
                return .{
                    .label = try a.print("Calling mcp.{s}.{s}", .{ e.server, e.tool }),
                    .amber = false,
                };
            },
            .thinking => if (!e.complete) {
                return .{ .label = "Thinking", .amber = false };
            },
            .assistant => if (!e.complete) {
                return .{ .label = "Responding", .amber = false };
            },
            else => {},
        }
    }
    return .{ .label = "Working", .amber = false };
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

    const wx = box_x + 1;
    const max_w = t.width -| wx -| 1;
    if (max_w > 0) {
        const spin_cells = try text_utils.countLineCells(spin);
        try t.fitted(wx, working_y, max_w, spin, if (act.amber) t.colors.amber else t.colors.cyan, true);
        const label_x = wx + spin_cells + 1;
        if (label_x < wx + max_w) {
            const rem = (wx + max_w) - label_x;
            const suffix_cells = try text_utils.countLineCells(suffix);
            const label_cells = try text_utils.countLineCells(act.label);
            if (rem > suffix_cells + 3) {
                const label_max = rem - suffix_cells;
                try t.fitted(label_x, working_y, label_max, act.label, t.colors.fg_bright, true);
                const drawn_label = @min(label_cells, label_max);
                try t.fitted(label_x + drawn_label, working_y, suffix_cells, suffix, t.colors.dim, false);
            } else {
                try t.fitted(label_x, working_y, rem, act.label, t.colors.fg_bright, true);
            }
        }
    }
}

pub fn footer(t: Surface, f: view.Frame, a: Allocator, show_working: bool) !void {
    const s = f.state;
    const compact = t.width < 90;
    const spin = text_utils.spinnerGlyph(f.spinner_frame);
    const Token = struct { text: []const u8, color: ot.RGBA, bold: bool = false };
    const Mode = enum { plan, ask, auto_edit, auto, full_access };
    const mode: Token = if (std.meta.stringToEnum(Mode, s.mode)) |known| switch (known) {
        .plan => .{ .text = "Plan", .color = t.colors.purple },
        .ask => .{ .text = "Ask", .color = t.colors.amber },
        .auto_edit => .{ .text = "Auto-Edit", .color = t.colors.accent },
        .auto => .{ .text = "Auto", .color = t.colors.green },
        .full_access => .{ .text = "Full Access", .color = t.colors.red },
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
    const ctx_color = if (ctx_left <= 15) t.colors.red else t.colors.amber;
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
        .{ .text = "Standard", .color = t.colors.purple }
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
        .{ .text = if (show_model) model_str else "", .color = t.colors.fg },
        .{ .text = path_text, .color = t.colors.muted },
        .{ .text = mode_text, .color = mode.color },
        .{ .text = ctx_text, .color = ctx_color },
        sbx_tok,
        conn_tok,
    };
    const cache_pct = s.cacheHitPercent();
    const cache_tok: Token = if (cache_pct) |pct| .{
        .text = try a.print("Cache {d}%", .{pct}),
        .color = if (pct >= 70) t.colors.green else if (pct >= 30) t.colors.amber else t.colors.muted,
    } else .{ .text = "", .color = t.colors.muted };
    const sub_name = std.fs.path.basename(s.subagent_model);
    const sub_tok: Token = if (!compact and sub_name.len > 0)
        .{ .text = try a.print("sub:{s}", .{sub_name}), .color = t.colors.purple }
    else
        .{ .text = "", .color = t.colors.muted };

    const opt_tokens = [_]Token{
        .{ .text = speed, .color = t.colors.green },
        cache_tok,
        sub_tok,
        .{ .text = if (s.mcp_enabled > 0 or s.mcp_failed > 0) try a.print("{d}/{d} MCP", .{ s.mcp_ready, s.mcp_enabled }) else "", .color = if (s.mcp_failed > 0) t.colors.red else t.colors.muted },
        .{ .text = if (!compact) try a.print("py {d}v", .{s.panels.rows(.vars).len}) else "", .color = t.colors.muted },
        .{ .text = if (!compact and (s.skills_total > 0 or s.skills_count > 0)) try a.print("{d}/{d} skills", .{ s.skills_count, s.skills_total }) else "", .color = t.colors.muted },
    };

    var left_x: u32 = 1;
    var emitted = false;
    const drawToken = struct {
        fn call(term: Surface, r: u32, lx: *u32, re: u32, first_done: *bool, tok: Token) !void {
            if (tok.text.len == 0) return;
            const sep_w: u32 = if (first_done.*) 3 else 0;
            const cells = try text_utils.countLineCells(tok.text);
            if (lx.* + sep_w + cells > re) return;
            if (first_done.*) {
                try term.fitted(lx.*, r, 3, " · ", term.colors.dim, false);
                lx.* += 3;
            }
            try term.fitted(lx.*, r, cells, tok.text, tok.color, tok.bold);
            lx.* += cells;
            first_done.* = true;
        }
    }.call;

    for (core_tokens) |tok| try drawToken(t, row, &left_x, right_edge, &emitted, tok);
    for (opt_tokens) |tok| try drawToken(t, row, &left_x, right_edge, &emitted, tok);
}
