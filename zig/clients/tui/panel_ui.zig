const TrustDecision = @FieldType(@FieldType(@import("../../core/protocol/wire.zig").CommandPayload, "mcp.trust"), "decision");
const std = @import("std");
const state_mod = @import("state/state.zig");
const State = state_mod.State;
const api = state_mod.panels_api;
const j = @import("state/state_json.zig");
const Key = @import("prompt.zig").Key;
const Modal = @import("view.zig").Modal;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const text = j.text;
const rows_ui = @import("panel_rows.zig");

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn fallback(a: []const u8, b: []const u8) []const u8 {
    return if (a.len > 0) a else b;
}
fn rotate(current: usize, n: usize, backward: bool) usize {
    return if (n == 0) 0 else (current + if (backward) n - 1 else @as(usize, 1)) % n;
}
fn valueOrNull(value: []const u8) ?[]const u8 {
    return if (value.len == 0) null else value;
}
fn limitLines(bytes: []const u8, limit: usize) []const u8 {
    var lines: usize = 0;
    for (bytes, 0..) |c, i| if (c == '\n') {
        lines += 1;
        if (lines == limit) return bytes[0..i];
    };
    return bytes;
}
const scopes = [_][]const u8{ "session", "project", "user" };
const model_row_limit = 10;
const visibilities = [_][]const u8{ "auto", "manual", "model", "off" };
const shortcuts = "←                     空输入框打开会话管理\nShift+Enter / Ctrl+J   输入换行\n↑/↓ 或 Ctrl+P/N       输入历史\nCtrl+V                粘贴图片\n!                     Shell 模式\nShift+Tab             切换权限模式\nEsc                   关闭面板或中断生成\nCtrl+O                切换 Python 步骤视图\nCtrl+T                展开思考过程\nCtrl+B                后台任务\nPgUp / PgDn           滚动时间线\n1–3 / v / Esc         审批、切换分栏、拒绝";

fn approvalChoices(item: Value) []const []const u8 {
    const kind = text(item, "kind");
    if (j.flag(item, "review_fallback")) return &.{ "1. 允许本次并恢复自动审查", "2. 拒绝并填写反馈" };
    if (eq(kind, "mcp.call")) return &.{ "1. 允许本次调用", "2. 本会话始终允许此 MCP 工具", "3. 拒绝并填写反馈" };
    if (eq(kind, "ptc.exec")) return &.{ "1. 运行此 Python 单元", "2. 本会话不再询问 Python 单元", "3. 拒绝并填写反馈" };
    if (eq(kind, "sh.run") or eq(kind, "sh.bg")) return if (j.flag(item, "escalate"))
        &.{ "1. 允许在沙箱外运行一次", "2. 始终允许此精确命令", "3. 拒绝并填写反馈" }
    else
        &.{ "1. 允许运行一次", "2. 始终允许此精确命令", "3. 拒绝并填写反馈" };
    if (text(item, "diff").len == 0) return &.{ "1. 允许本次读取", "2. 拒绝并填写反馈" };
    if (j.flag(item, "outside_workspace") or j.flag(item, "escalate")) return &.{ "1. 允许本次修改", "2. 拒绝并填写反馈" };
    return &.{ "1. 允许本次修改", "2. 本会话自动允许编辑工作区文件", "3. 拒绝并填写反馈" };
}

const ot = @import("opentui");
fn diffColumn(a: Allocator, ctx: *ot.Context, handle: ot.context.Handle, line: []const u8, columns: u32) ![]const []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    try ctx.textBufferSetText(handle, line);
    const buf = (try ctx.raw().getTextBuffer(handle)).buffer;
    var byte: usize = 0;
    var cell: u32 = 0;
    while (byte < line.len) {
        const next = buf.byteAtCell(cell + columns, true);
        const end = if (next > byte) next else line.len;
        const part = line[byte..end];
        try parts.append(a, part);
        cell += buf.measureText(part);
        byte = end;
    }
    return parts.items;
}
fn splitDiff(a: Allocator, ctx: *ot.Context, patch: []const u8, width: usize) ![]const u8 {
    const inner = width -| (if (width > 20) @as(usize, 6) else 2);
    if (inner < 15) return patch;
    const columns: u32 = @intCast((inner - 3) / 2);
    const buffer = try ctx.createTextBuffer(.unicode);
    defer ctx.destroy(buffer) catch unreachable;
    var out: std.Io.Writer.Allocating = .init(a);
    var lines = std.mem.splitScalar(u8, patch, '\n');
    var removed: std.ArrayList([]const u8) = .empty;
    var added: std.ArrayList([]const u8) = .empty;
    while (true) {
        const current = if (lines.next()) |line| std.mem.trimEnd(u8, line, "\r") else null;
        if (current) |line| {
            if (std.mem.startsWith(u8, line, "-") and !std.mem.startsWith(u8, line, "--- ")) {
                try removed.append(a, line);
                continue;
            }
            if (std.mem.startsWith(u8, line, "+") and !std.mem.startsWith(u8, line, "+++ ")) {
                try added.append(a, line);
                continue;
            }
        }
        for (0..@max(removed.items.len, added.items.len)) |i| {
            const left = try diffColumn(a, ctx, buffer, if (i < removed.items.len) removed.items[i] else "", columns);
            const right = try diffColumn(a, ctx, buffer, if (i < added.items.len) added.items[i] else "", columns);
            const buf = (try ctx.raw().getTextBuffer(buffer)).buffer;
            for (0..@max(left.len, right.len)) |row| {
                const before = if (row < left.len) left[row] else "";
                try out.writer.writeAll(before);
                try out.writer.splatByteAll(' ', columns -| buf.measureText(before));
                try out.writer.print(" │ {s}\n", .{if (row < right.len) right[row] else ""});
            }
        }
        removed.clearRetainingCapacity();
        added.clearRetainingCapacity();
        if (current) |line| try out.writer.print("{s}\n", .{line}) else break;
    }
    return out.written();
}

pub const Panels = struct {
    browser: @import("session_browser.zig").Browser = .{},
    alloc: Allocator,
    active: state_mod.Panel = .none,
    generation: usize = 0,
    interrupt_id: []const u8 = "",
    index: usize = 0,
    expanded: bool = false,
    split: bool = false,
    reject: bool = false,
    file_restore: enum { recorded, off, all } = .recorded,
    scope: usize = 0,
    provider: []const u8 = "responses",
    field: usize = 0,
    draft: std.ArrayList(u8) = .empty,
    secret: std.ArrayList(u8) = .empty,
    effort: ?usize = null,
    detail_scroll: usize = 0,

    pub fn init(a: Allocator) Panels {
        return .{ .alloc = a };
    }
    pub fn deinit(p: *Panels) void {
        p.browser.deinit(p.alloc);
        p.alloc.free(p.interrupt_id);
        p.draft.deinit(p.alloc);
        p.secret.deinit(p.alloc);
    }
    pub fn visible(s: *State) bool {
        return s.panels.hasDecision() or s.panel != .none;
    }

    pub fn selectRow(p: *Panels, s: *State, row: usize) void {
        const regular = !s.panels.hasDecision();
        if (regular and (s.panel == .skills or s.panel == .mcp)) p.expanded = row != p.index or !p.expanded;
        if (regular and s.panel == .config) p.field = row else p.index = row;
        if (regular and s.panel == .models) p.effort = null;
        p.detail_scroll = 0;
    }
    pub fn scroll(p: *Panels, s: *State, a: Allocator, up: bool) !void {
        if (s.panel == .sessions and !s.panels.hasDecision()) {
            if (!p.browser.editing) try p.browser.key(s, .{ .name = if (up) "up" else "down" }, a);
            return;
        }
        if (s.panel == .models and !s.panels.hasDecision()) {
            const choices = try p.modelChoices(s, a);
            const last = choices.ids.items.len -| 1;
            const index = @min(p.index, last);
            const next = if (up) index -| 3 else @min(index + 3, last);
            if (next != index) p.selectRow(s, next);
        } else {
            p.detail_scroll = if (up) p.detail_scroll -| 3 else p.detail_scroll +| 3;
        }
    }

    pub fn sync(p: *Panels, s: *State) !void {
        const id = if (s.panels.question()) |v| text(v, "call_id") else if (s.panels.approval()) |v| text(v, "call_id") else if (s.panels.trust()) |v| text(v, "server") else "";
        if (p.generation == s.attachment_generation and p.active == s.panel and eq(p.interrupt_id, id)) return;
        if (s.panel != p.active or p.generation != s.attachment_generation) p.browser.deinit(p.alloc);
        const owned = try p.alloc.dupe(u8, id);
        p.alloc.free(p.interrupt_id);
        p.interrupt_id = owned;
        p.active = s.panel;
        p.generation = s.attachment_generation;
        p.index = 0;
        p.reject = false;
        p.expanded = false;
        p.split = false;
        p.file_restore = .recorded;
        p.effort = null;
        p.detail_scroll = 0;
        p.draft.clearRetainingCapacity();
        p.secret.clearRetainingCapacity();
        const cfg = s.panels.config();
        p.provider = if (eq(text(cfg, "provider"), "anthropic")) "anthropic" else "responses";
        p.field = if (j.flag(cfg, "has_api_key")) 0 else 1;
    }

    fn editField(p: *Panels, s: *State) ?*std.ArrayList(u8) {
        if (s.panels.question() != null) return &p.draft;
        if (s.panels.approval() != null) return if (p.reject) &p.draft else null;
        if (s.panels.trust() != null) return null;
        if (s.panel == .config) return switch (p.field) {
            0 => &p.draft,
            1 => &p.secret,
            else => null,
        };
        if (s.panel == .models) return &p.draft;
        return null;
    }
    pub fn paste(p: *Panels, s: *State, bytes: []const u8) !void {
        if (s.panel == .sessions and !s.panels.hasDecision()) return p.browser.paste(p.alloc, bytes);
        if (s.panels.question()) |item| {
            try p.sync(s);
            p.index = j.items(j.get(item, "options")).len;
        }
        const field = p.editField(s) orelse return;
        const before = field.items.len;
        for (bytes) |c| {
            if (c >= ' ' and c != 127) try field.append(p.alloc, c);
        }
        if (field.items.len != before and s.panel == .models and !s.panels.hasDecision()) p.selectRow(s, 0);
    }

    const ModelChoices = struct {
        ids: std.ArrayList([]const u8) = .empty,
        total: usize = 0,
        custom: bool = false,
    };

    fn modelChoices(p: *const Panels, s: *State, a: Allocator) !ModelChoices {
        const query = std.mem.trim(u8, p.draft.items, " ");
        var choices: ModelChoices = .{};
        // Keep row zero stable when the catalog arrives or is refreshed.
        if (s.model.len > 0) {
            choices.total += 1;
            if (std.ascii.findIgnoreCase(s.model, query) != null) try choices.ids.append(a, s.model);
        }
        for (s.panels.rows(.models)) |row| {
            if (row != .string or row.string.len == 0) continue;
            if (eq(row.string, s.model)) continue;
            choices.total += 1;
            if (std.ascii.findIgnoreCase(row.string, query) != null) try choices.ids.append(a, row.string);
        }
        choices.custom = query.len != 0 and for (choices.ids.items) |id| {
            if (eq(id, query)) break false;
        } else true;
        if (choices.custom) try choices.ids.append(a, query);
        return choices;
    }

    fn levels(p: *Panels, s: *State, a: Allocator, model: []const u8) ![]const []const u8 {
        var opts: std.ArrayList([]const u8) = .empty;
        try opts.append(a, "default");
        const reported = j.get(s.panels.reasoningLevels(), model);
        if (reported == .array) {
            for (reported.array.items) |item| if (item == .string and item.string.len != 0 and !eq(item.string, "default")) {
                try opts.append(a, item.string);
            };
        } else {
            try opts.appendSlice(a, if (eq(p.provider, "anthropic")) &.{ "none", "low", "medium", "high", "xhigh", "max" } else &.{ "none", "minimal", "low", "medium", "high", "xhigh" });
        }
        return opts.items;
    }
    fn effortIndex(p: *Panels, s: *State, opts: []const []const u8) usize {
        if (p.effort) |i| return @min(i, opts.len - 1);
        const saved = text(s.panels.config(), "reasoning_effort");
        for (opts, 0..) |v, i| if (eq(v, saved)) return i;
        return 0;
    }

    pub fn render(p: *Panels, s: *State, a: Allocator, width: usize, ctx: *ot.Context) !?Modal {
        try p.sync(s);
        if (s.panels.question()) |item| {
            const options = j.items(j.get(item, "options"));
            const rows = try a.alloc([]const u8, options.len + 1);
            for (options, 0..) |opt, i| rows[i] = opt.string;
            rows[options.len] = if (p.draft.items.len == 0 and p.index != options.len)
                "自定义回答…"
            else
                try a.print("回答  {s}▏", .{p.draft.items});
            return .{
                .tone = .purple,
                .title = try a.print("Question [1/{d}]", .{s.panels.questions.items.len}),
                .details = text(item, "question"),
                .scroll = &p.detail_scroll,
                .rows = rows,
                .selected = @min(p.index, options.len),
                .hint = if (s.panels.question_sent) "等待确认…" else if (options.len == 0) "输入回答 · Enter 发送 · Esc 取消" else "↑/↓ 选择或直接输入 · Enter 发送 · Esc 取消",
            };
        }
        if (s.panels.approval()) |item| {
            const patch = text(item, "diff");
            const kind = text(item, "kind");
            const command = text(item, "command");
            const mcp = eq(kind, "mcp.call");
            const cell = eq(kind, "ptc.exec");
            const shell = eq(kind, "sh.run") or eq(kind, "sh.bg");
            const expandable = (mcp and (command.len > 16 * 1024 or limitLines(command, 14).len < command.len)) or (cell and limitLines(command, 12).len < command.len);
            const preview = if (patch.len > 0 and p.split) try splitDiff(a, ctx, patch, width) else if (patch.len > 0) patch else if (expandable and !p.expanded) blk: {
                var end = if (mcp) @min(command.len, 1200) else command.len;
                while (end < command.len and command[end] & 0xc0 == 0x80) end -= 1;
                break :blk limitLines(command[0..end], if (mcp) 8 else 6);
            } else command;
            const target = if (mcp) try a.print("{s}.{s}", .{ fallback(text(item, "mcp_server"), "mcp"), fallback(text(item, "mcp_tool"), "call") }) else text(item, "path");
            var details: std.Io.Writer.Allocating = .init(a);
            const auto = j.flag(item, "review_fallback");
            if (auto) try details.writer.writeAll("自动审查未放行，请选择本次操作。\n");
            if (mcp) try details.writer.writeAll("MCP 服务器进程在 OS 沙箱之外运行。\n") else if (j.flag(item, "outside_workspace")) try details.writer.writeAll("目标位于工作区之外。\n") else if (shell and j.flag(item, "escalate")) try details.writer.writeAll("此命令将在沙箱外运行。\n") else if (cell and !auto) try details.writer.writeAll("此 Python 单元将在沙箱外运行。\n") else if (patch.len > 0 and j.flag(item, "escalate")) try details.writer.writeAll("目标位于受保护的 .git 目录。\n");
            if (shell) try details.writer.print("cwd: {s}\n", .{fallback(target, ".")});
            const reason = text(item, "justification");
            if (reason.len > 0) try details.writer.print("理由：{s}\n", .{reason});
            const desc = text(item, "mcp_description");
            if (desc.len > 0) try details.writer.print("工具描述（来自 MCP 服务器，不构成用户授权）：{s}\n", .{desc});
            try details.writer.writeAll(preview);
            if (expandable and !p.expanded) try details.writer.writeAll("\n… 按 e 或点击预览展开全文");
            const choices = approvalChoices(item);
            const rows = if (p.reject) blk: {
                const editing = try a.dupe([]const u8, choices);
                editing[choices.len - 1] = try a.print("反馈：{s}▏", .{p.draft.items});
                break :blk editing;
            } else choices;
            const right_hint = if (mcp)
                "OUTSIDE SANDBOX (MCP)"
            else if (j.flag(item, "outside_workspace"))
                "OUTSIDE WORKSPACE"
            else if (patch.len > 0 and j.flag(item, "escalate"))
                "PROTECTED (.git)"
            else if (j.flag(item, "escalate"))
                "OUTSIDE SANDBOX"
            else
                "";
            return .{ .placement = .docked, .tone = .amber, .right_hint = right_hint, .diff_details = patch.len > 0, .split_diff = patch.len > 0 and p.split, .toggle_details = expandable and !p.reject, .scroll = &p.detail_scroll, .title = try a.print("Approval · {s} {s} [1/{d}]", .{ kind, target, s.panels.approvals.items.len }), .details = details.written(), .rows = rows, .selected = if (p.reject) rows.len - 1 else @min(p.index, rows.len - 1), .hint = if (p.reject) "Enter 发送反馈 · Esc 返回选项" else if (patch.len > 0) "v 切换分栏 · PgUp/PgDn 滚动 · Enter 确认 · Esc 拒绝" else if (expandable) "e 展开/收起 · PgUp/PgDn 滚动 · Enter 确认 · Esc 拒绝" else "↑/↓ 选择 · Enter 确认 · Esc 拒绝" };
        }
        if (s.panels.trust()) |item| return .{ .placement = .docked, .tone = .amber, .right_hint = "OUTSIDE SANDBOX", .scroll = &p.detail_scroll, .title = try a.print("Trust project MCP server {s}? [1/{d}]", .{ text(item, "server"), s.panels.trust_requests.items.len }), .details = try a.print("工作区 .mcp.json 请求在 OS 沙箱外启动 {s} 服务器。\n{s}", .{ text(item, "transport"), fallback(text(item, "command"), text(item, "url")) }), .rows = &.{ "1. 信任并启动此服务器（保存到 ~/.pylon/config.json）", "2. 拒绝启用" }, .selected = p.index };
        if (s.panel == .none) return null;
        if (s.panel == .sessions) return .{ .title = "Sessions", .browser = try p.browser.page(s, a) };
        if (s.panel == .help) return .{ .placement = .centered, .tone = .accent, .scroll = &p.detail_scroll, .title = "快捷键 · Keyboard shortcuts", .details = shortcuts, .hint = "Esc / ? close" };
        if (s.panel == .config) {
            const cfg = s.panels.config();
            const same = eq(p.provider, fallback(text(cfg, "provider"), "responses"));
            const saved_url = text(cfg, "base_url");
            const matching_endpoint = same and (p.draft.items.len == 0 or eq(std.mem.trimEnd(u8, p.draft.items, "/"), std.mem.trimEnd(u8, saved_url, "/")));
            const masked = if (p.secret.items.len != 0) "••••••••" else if (matching_endpoint) text(cfg, "api_key_masked") else "";
            const rows = try a.alloc([]const u8, 3);
            rows[0] = try a.print("Base URL   {s}", .{fallback(p.draft.items, if (same) saved_url else "Provider default")});
            rows[1] = try a.print("API key    {s}", .{fallback(masked, "Enter API key")});
            rows[2] = try a.print("Provider   {s}", .{p.provider});
            return .{ .placement = .docked, .tone = .accent, .title = "API Config (/config)", .rows = rows, .selected = p.field, .hint = "Tab fields · ←/→ provider · Enter save · Esc close" };
        }
        if (s.panel == .models) {
            const choices = try p.modelChoices(s, a);
            const rows = choices.ids.items;
            const matches = rows.len - @intFromBool(choices.custom);
            if (p.index >= rows.len) p.selectRow(s, rows.len -| 1);
            const model = if (rows.len > 0) rows[p.index] else "";
            const opts = try p.levels(s, a, model);
            if (choices.custom) rows[matches] = try a.print("Use model ID: {s}", .{rows[matches]});
            const query = std.mem.trim(u8, p.draft.items, " ");
            const status = fallback(s.panels.modelStatus(), if (query.len != 0 and matches == 0) "No matching models" else "");
            const summary = try a.print("{s} · Effort: {s}", .{ p.provider, opts[p.effortIndex(s, opts)] });
            return .{
                .placement = .docked,
                .title = "Select model",
                .right_hint = if (query.len > 0) try a.print("{d}/{d} models", .{ matches, choices.total }) else try a.print("{d} models", .{choices.total}),
                .search = p.draft.items,
                .details = if (status.len > 0) try a.print("{s}\n{s}", .{ summary, status }) else summary,
                .rows = rows,
                .max_rows = model_row_limit,
                .selected = p.index,
                .hint = if (width >= 80) "↑/↓ browse · ←/→ effort · Ctrl+R retry · Enter save · Esc close" else if (width >= 40) "↑↓ browse · ←→ effort · Enter · Esc" else "↑↓ Enter Esc",
            };
        }
        if (s.panel == .rlm) return try p.subagents(s, a);
        const items = s.panels.rows(s.panel);
        const rows = try a.alloc([]const u8, items.len);
        for (items, 0..) |r, i| rows[i] = switch (s.panel) {
            .vars => try a.print("{s} · {s} {s}   {s}", .{ text(r, "name"), text(r, "type"), text(r, "size"), text(r, "preview") }),
            .rewind => try a.print("#{d}  {s}", .{ j.int(r, "id"), text(r, "label") }),
            .tasks => try rows_ui.task(a, r),
            .skills => try rows_ui.skill(a, r),
            .mcp => try rows_ui.server(a, r),
            .refine => try a.print("{s}   {s}", .{ text(r, "target"), text(r, "reason") }),
            else => unreachable,
        };
        p.index = @min(p.index, items.len -| 1);
        const cur: Value = if (items.len > 0) items[p.index] else .null;
        const detail = switch (s.panel) {
            .refine => text(cur, "diff"),
            .tasks => if (cur == .null) "No background tasks running." else text(cur, "summary"),
            .vars => text(cur, "preview"),
            .skills => try rows_ui.skillDetails(a, s.panels.get(.skills), cur, p.expanded),
            .mcp => try rows_ui.serverDetails(a, s.panels.get(.mcp), cur, p.expanded),
            else => if (cur == .null) "No entries." else "",
        };
        const title = switch (s.panel) {
            .vars => "Python variables",
            .tasks => "后台任务 (Ctrl+B)",
            .rewind => "Rewind",
            .skills => try a.print("Skills · {d}/{d} model · save: {s}", .{ s.skills_count, s.skills_total, scopes[p.scope] }),
            .mcp => try a.print("MCP Servers · {d}/{d} ready · {d} failed", .{ s.mcp_ready, s.mcp_enabled, s.mcp_failed }),
            .refine => "Continual Harness Proposals",
            else => unreachable,
        };
        const hint = switch (s.panel) {
            .tasks => "k stop · Esc close",
            .rewind => try a.print("f files: {s} · Enter rewind · Esc", .{switch (p.file_restore) {
                .recorded => "recorded agent writes",
                .off => "off",
                .all => "ALL turn changes, including your edits",
            }}),
            .skills => try a.print("Enter/v visibility · * all · s scope: {s} · d details · Esc close", .{scopes[p.scope]}),
            .mcp => "t tools · e enable · r reconnect · a/x trust/reject · Esc close",
            .refine => "y apply · Esc close",
            else => "Esc close",
        };
        return .{
            .placement = if (s.panel == .tasks) .docked else .centered,
            .tone = switch (s.panel) {
                .rewind => .amber,
                .skills, .refine, .vars => .purple,
                else => .accent,
            },
            .diff_details = s.panel == .refine,
            .rows_first = true,
            .toggle_details = items.len > 0 and (s.panel == .skills or s.panel == .mcp),
            .scroll = &p.detail_scroll,
            .title = title,
            .details = detail,
            .rows = rows,
            .selected = p.index,
            .hint = hint,
        };
    }

    fn subagents(p: *Panels, s: *State, a: Allocator) !Modal {
        const tree = try rows_ui.tree(a, s.panels.rows(.rlm));
        p.index = @min(p.index, tree.len -| 1);
        if (p.expanded and tree.len > 0) {
            const node = tree[p.index].row;
            const result = text(node, "result");
            const node_model = std.fs.path.basename(text(node, "model"));
            return .{ .placement = .main_pane, .tone = .purple, .title = try a.print("Subagent: {s}", .{text(node, "name")}), .details = try a.print("{s} ({s}{s}{s} · {s})\n{s}{s}{s}", .{ text(node, "task"), if (node_model.len > 0) node_model else "", if (node_model.len > 0) " · " else "", text(node, "duration"), text(node, "tokens"), try rows_ui.list(a, j.get(node, "logs"), "\n"), if (result.len > 0) "\nresult: " else "", result }), .scroll = &p.detail_scroll, .hint = "↑/↓ scroll · Home/End · Esc back" };
        }
        const rows = try a.alloc([]const u8, tree.len);
        for (tree, 0..) |node, i| {
            var prefix: std.ArrayList(u8) = .empty;
            if (node.depth == 0) {
                try prefix.appendSlice(a, "├─ ");
            } else {
                for (0..node.depth - 1) |_| try prefix.appendSlice(a, "│  ");
                try prefix.appendSlice(a, "└─ ");
            }
            const r = node.row;
            const node_model = std.fs.path.basename(text(r, "model"));
            rows[i] = if (node_model.len > 0)
                try a.print("{s}{s} {s} ({s} · {s} · {s} · {s})  {s}", .{ prefix.items, rows_ui.glyph(text(r, "status")), text(r, "name"), text(r, "status"), node_model, text(r, "duration"), text(r, "tokens"), text(r, "task") })
            else
                try a.print("{s}{s} {s} ({s} · {s} · {s})  {s}", .{ prefix.items, rows_ui.glyph(text(r, "status")), text(r, "name"), text(r, "status"), text(r, "duration"), text(r, "tokens"), text(r, "task") });
        }
        var details: std.Io.Writer.Allocating = .init(a);
        const tasks = s.panels.rows(.tasks);
        if (tree.len == 0) try details.writer.writeAll("No subagents yet.\n");
        try details.writer.writeAll("Background tasks (rlm.spawn / sh.bg)");
        if (tasks.len == 0) try details.writer.writeAll(": none");
        for (tasks) |r| try details.writer.print("\n{s}", .{try rows_ui.task(a, r)});
        return .{ .placement = .main_pane, .tone = .purple, .rows_first = true, .title = "RLM Subagents & Background Tasks", .rows = rows, .selected = p.index, .details = details.written(), .scroll = &p.detail_scroll, .hint = "↑/↓ select · Enter details · Ctrl+B tasks · Esc close" };
    }

    fn decide(p: *Panels, s: *State, i: usize) !void {
        const item = s.panels.approval() orelse return;
        const n = approvalChoices(item).len;
        if (i >= n) return;
        p.index = i;
        if (i == n - 1) {
            p.reject = true;
            return;
        }
        try api.resolveApproval(s, if (i == 0) .allow else .always, "");
    }

    pub fn key(p: *Panels, s: *State, k: Key, a: Allocator) !void {
        try p.sync(s);
        if (s.panel == .sessions and !s.panels.hasDecision()) return p.browser.key(s, k, a);
        if (!k.plain()) {
            if (k.ctrl and !k.meta and !k.super and k.is("r") and s.panel == .models and !s.panels.hasDecision()) try api.refreshModels(s);
            return;
        }
        if (k.is("pageup") or k.is("pagedown")) {
            try p.scroll(s, a, k.is("pageup"));
            return;
        }
        const enter = k.is("enter") or k.is("return") or k.is("kpenter");
        if (p.editField(s)) |field| {
            if (k.is("backspace")) {
                if (field.items.len > 0) {
                    var n = field.items.len - 1;
                    while (n > 0 and field.items[n] & 0xc0 == 0x80) n -= 1;
                    field.shrinkRetainingCapacity(n);
                    if (s.panel == .models and !s.panels.hasDecision()) p.selectRow(s, 0);
                }
                return;
            }
            if (k.text.len > 0 and k.plain() and !enter and !k.is("escape") and !k.is("tab") and k.text[0] >= ' ') {
                try p.paste(s, k.text);
                return;
            }
        }
        if (s.panels.question()) |item| {
            const options = j.items(j.get(item, "options"));
            if (k.is("escape")) {
                try api.resolveQuestion(s, null);
            } else if (k.is("up") or k.is("down") or k.is("tab")) {
                p.selectRow(s, rotate(p.index, options.len + 1, k.is("up") or k.shift));
            } else if (enter) {
                try api.resolveQuestion(s, if (p.index < options.len) options[p.index].string else p.draft.items);
            }
            return;
        }
        if (s.panels.approval()) |item| {
            if (p.reject) {
                if (enter) try api.resolveApproval(s, .reject, p.draft.items) else if (k.is("escape")) {
                    p.reject = false;
                    p.draft.clearRetainingCapacity();
                }
                return;
            }
            const kind = text(item, "kind");
            const shell = eq(kind, "sh.run") or eq(kind, "sh.bg");
            const has_diff = text(item, "diff").len > 0;
            const mcp = eq(kind, "mcp.call");
            const n = approvalChoices(item).len;
            if (k.is("escape") or k.is("n")) {
                p.reject = true;
                return;
            }
            if (k.is("up") or k.is("down")) p.index = rotate(p.index, n, k.is("up")) else if (enter) try p.decide(s, p.index) else if (k.text.len == 1 and k.text[0] >= '1' and k.text[0] <= '3') try p.decide(s, k.text[0] - '1') else if ((shell and k.is("r")) or (!shell and k.is("y"))) try p.decide(s, 0) else if (k.is("a") and n == 3 and (shell or has_diff or mcp)) try p.decide(s, 1) else if (k.is("v") and has_diff) p.split = !p.split else if (k.is("e") and (eq(kind, "ptc.exec") or mcp)) p.expanded = !p.expanded else if (k.is("x") and shell) try api.resolveApproval(s, .reject, "Skipped shell command");
            return;
        }
        if (s.panels.trust() != null) {
            if (k.is("up") or k.is("down")) p.index = 1 - p.index else if (enter or k.is("1") or k.is("2") or k.is("escape")) try api.resolveTrust(s, k.is("1") or (enter and p.index == 0));
            return;
        }
        if (k.is("escape") or (s.panel == .help and eq(k.text, "?"))) {
            if (s.panel == .rlm and p.expanded) {
                p.expanded = false;
                p.detail_scroll = 0;
            } else s.panel = .none;
            return;
        }
        if (s.panel == .config) {
            if (k.is("tab") or k.is("up") or k.is("down")) p.field = rotate(p.field, 3, k.is("up") or (k.is("tab") and k.shift)) else if (p.field == 2 and (k.is("left") or k.is("right"))) {
                p.provider = if (eq(p.provider, "responses")) "anthropic" else "responses";
                p.secret.clearRetainingCapacity();
                p.draft.clearRetainingCapacity();
            } else if (enter) {
                try s.saveConfig(.{ .provider = if (eq(p.provider, fallback(text(s.panels.config(), "provider"), "responses"))) @as(?[]const u8, null) else p.provider, .base_url = valueOrNull(p.draft.items), .api_key = valueOrNull(p.secret.items) });
            }
            return;
        }
        if (s.panel == .models) {
            const ids = (try p.modelChoices(s, a)).ids.items;
            if (ids.len == 0) return;
            const index = @min(p.index, ids.len - 1);
            if (k.is("up") or k.is("down")) {
                p.selectRow(s, rotate(index, ids.len, k.is("up")));
            } else if (k.is("left") or k.is("right")) {
                const opts = try p.levels(s, a, ids[index]);
                p.effort = rotate(p.effortIndex(s, opts), opts.len, k.is("left"));
            } else if (enter) {
                const model = ids[index];
                const opts = try p.levels(s, a, model);
                try s.saveConfig(.{ .model = model, .reasoning_effort = opts[p.effortIndex(s, opts)] });
            }
            return;
        }
        if (s.panel == .rlm and p.expanded) {
            if (k.is("up")) p.detail_scroll -|= 1 else if (k.is("down")) p.detail_scroll +|= 1 else if (k.is("end")) p.detail_scroll = std.math.maxInt(usize) else if (k.is("home")) p.detail_scroll = 0;
            return;
        }
        const rows = s.panels.rows(s.panel);
        if (k.is("up") or k.is("down")) {
            p.detail_scroll = 0;
            p.index = rotate(p.index, rows.len, k.is("up"));
            return;
        }
        if (s.panel == .rewind and k.is("f")) {
            p.file_restore = switch (p.file_restore) {
                .recorded => .off,
                .off => .all,
                .all => .recorded,
            };
            return;
        }
        if (rows.len == 0) return;
        p.index = @min(p.index, rows.len - 1);
        const row = rows[p.index];
        const name = text(row, "name");
        switch (s.panel) {
            .rewind => if (enter) {
                if (p.file_restore == .all) {
                    try s.request("session.undo", .{ .turn_id = j.int(row, "id"), .restore_files = true, .include_unattributed = true });
                } else {
                    try s.request("session.undo", .{ .turn_id = j.int(row, "id"), .restore_files = p.file_restore == .recorded });
                }
                s.panel = .none;
            },
            .rlm => if (enter) {
                p.expanded = !p.expanded;
            },
            .tasks => if (k.is("k") and (eq(text(row, "status"), "running") or eq(text(row, "status"), "queued"))) try s.request("bg.kill", .{ .task_id = text(row, "id") }),
            .refine => if (k.is("y") or enter) try api.choose(s, p.index),
            .skills => {
                if (k.is("s")) p.scope = rotate(p.scope, scopes.len, false) else if (k.is("d")) p.expanded = !p.expanded else if (enter or k.is("v")) {
                    var idx: usize = 0;
                    for (visibilities, 0..) |v, i| if (eq(text(row, "visibility"), v)) {
                        idx = i;
                        break;
                    };
                    try s.request("skills.set_visibility", .{ .name = name, .visibility = visibilities[rotate(idx, visibilities.len, false)], .scope = scopes[p.scope] });
                } else if (eq(k.text, "*")) {
                    const manual = for (rows) |r| {
                        const v = text(r, "visibility");
                        if (!eq(v, "manual") and !eq(v, "off")) break false;
                    } else true;
                    try s.request("skills.set_visibility", .{ .name = "*", .visibility = if (manual) @as([]const u8, "auto") else "manual", .scope = scopes[p.scope] });
                }
            },
            .mcp => {
                if (k.is("e")) try s.request("mcp.set_enabled", .{ .server = name, .enabled = !j.flag(row, "enabled") }) else if (k.is("r")) try s.request("mcp.reconnect", .{ .server = name }) else if (k.is("t") or enter) p.expanded = !p.expanded else if ((k.is("a") or k.is("x")) and eq(text(row, "source"), "project")) try s.request("mcp.trust", .{ .server = name, .decision = if (k.is("a")) @as(TrustDecision, .allow) else .reject });
            },
            else => {},
        }
    }
};

test "questions select an option, edit free text and cancel without resolving approvals" {
    const a = std.testing.allocator;
    var s = State.init(a);
    defer s.deinit();
    var p = Panels.init(a);
    defer p.deinit();
    s.connection = .connected;
    _ = try s.applyLine(
        \\{"type":"session.attached","payload":{"session_id":"s"}}
    );
    const first =
        \\{"type":"question.request","session_id":"s","payload":{"call_id":"q1","question":"Color?","options":["red","blue"]}}
    ;
    _ = try s.applyLine(first);
    _ = try s.applyLine(first);
    _ = try s.applyLine(
        \\{"type":"question.request","session_id":"s","payload":{"call_id":"q2","question":"Name?","options":["default"]}}
    );
    try std.testing.expectEqual(2, s.panels.questions.items.len);
    try p.key(&s, .{ .name = "down" }, a);
    try p.key(&s, .{ .name = "enter" }, a);
    try p.key(&s, .{ .name = "enter" }, a);
    try std.testing.expectEqual(1, std.mem.count(u8, s.outbound.items, "question.resolve"));
    try std.testing.expect(std.mem.indexOf(u8, s.outbound.items, "\"answer\":\"blue\"") != null);
    _ = try s.applyLine(
        \\{"type":"question.resolved","session_id":"s","payload":{"call_id":"q1"}}
    );
    _ = try s.applyLine(
        \\{"type":"approval.request","session_id":"s","payload":{"call_id":"a"}}
    );
    try p.key(&s, .{ .name = "y", .text = "y" }, a);
    try p.paste(&s, "文一");
    try p.key(&s, .{ .name = "backspace" }, a);
    try p.key(&s, .{ .name = "enter" }, a);
    try std.testing.expect(std.mem.indexOf(u8, s.outbound.items, "\"answer\":\"y文\"") != null);
    _ = try s.applyLine(
        \\{"type":"question.resolved","session_id":"s","payload":{"call_id":"q2"}}
    );
    _ = try s.applyLine(
        \\{"type":"question.request","session_id":"s","payload":{"call_id":"q3","question":"Anything?","options":[]}}
    );
    try p.key(&s, .{ .name = "enter" }, a);
    try std.testing.expectEqual(2, std.mem.count(u8, s.outbound.items, "question.resolve"));
    try p.key(&s, .{ .name = "escape" }, a);
    try std.testing.expectEqual(3, std.mem.count(u8, s.outbound.items, "question.resolve"));
    try std.testing.expectEqual(2, std.mem.count(u8, s.outbound.items, "\"answer\""));
    try std.testing.expectEqual(0, std.mem.count(u8, s.outbound.items, "approval.resolve"));
    s.disconnected();
    try std.testing.expect(!s.panels.hasDecision());
}
