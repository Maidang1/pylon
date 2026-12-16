const TrustDecision = @FieldType(@FieldType(@import("../../core/protocol/wire.zig").CommandPayload, "mcp.trust"), "decision");
const std = @import("std");
const Protocol = @import("../../core/provider_auth.zig").Protocol;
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
const factory_view = @import("factory_view.zig");
const resource_ui = @import("state/resources.zig");
const mcp_ui = @import("state/mcp_connections.zig");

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
const shell_ui = @import("shell_ui.zig");
const scopes = [_][]const u8{ "session", "project", "user" };
const visibilities = [_][]const u8{ "auto", "manual", "model", "off" };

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
    history: @import("tree_browser.zig").Browser = .{},
    scope: usize = 0,
    provider: []const u8 = "responses",
    field: usize = 0,
    draft: std.ArrayList(u8) = .empty,
    plugin_source: std.ArrayList(u8) = .empty,
    secret: std.ArrayList(u8) = .empty,
    picker: @import("model_picker.zig").Picker = .{},
    effort: @import("effort_picker.zig").Picker = .{},
    heartbeats: @import("heartbeat_view.zig").Picker = .{},
    detail_scroll: usize = 0,
    run_view: factory_view.Inspector = .{},

    pub fn init(a: Allocator) Panels {
        return .{ .alloc = a };
    }
    pub fn deinit(p: *Panels) void {
        p.history.deinit(p.alloc);
        p.picker.deinit(p.alloc);
        p.effort.deinit();
        p.heartbeats.deinit(p.alloc);
        p.browser.deinit(p.alloc);
        p.alloc.free(p.interrupt_id);
        p.draft.deinit(p.alloc);
        p.plugin_source.deinit(p.alloc);
        p.secret.deinit(p.alloc);
    }
    pub fn visible(s: *State) bool {
        return s.panels.hasDecision() or s.panel != .none;
    }

    /// The config panel's API key field takes exclusive input: a queued
    /// question/approval must not steal the paste or turn the key into an
    /// answer. Enter saves, Esc cancels.
    pub fn secretActive(p: *const Panels, s: *const State) bool {
        return s.panel == .config and s.panels.config() != .null and p.field == 1;
    }

    fn clearSecret(p: *Panels) void {
        std.crypto.secureZero(u8, p.secret.items);
        p.secret.clearRetainingCapacity();
    }

    pub fn selectRow(p: *Panels, s: *State, row: usize) void {
        const regular = !s.panels.hasDecision();
        if (regular and s.panel == .mcp and s.mcp_ui.phase == .idle) s.mcp_ui.message = "";
        if (regular and s.panel == .tree) return p.history.click(row);
        if (regular and s.panel == .heartbeats) return p.heartbeats.click(s, row);
        if (regular and s.panel == .factory_runs and p.run_view.showing()) {
            const run = p.selectedRun(s);
            p.run_view.select(run, row);
            p.expanded = false;
            p.detail_scroll = 0;
            return;
        }
        if (regular and (s.panel == .skills or s.panel == .mcp)) p.expanded = row != p.index or !p.expanded;
        if (regular and s.panel == .config) p.field = row else p.index = row;
        if (regular and s.panel == .models) p.picker.select(row);
        if (regular and s.panel == .effort) p.effort.index = row;
        if (regular and (s.panel == .shells or s.panel == .factory_runs)) p.expanded = false;
        if (regular and s.panel == .factory_runs) {
            s.factory_focus = null;
            p.run_view = .{};
            _ = p.selectedRun(s);
        }
        p.detail_scroll = 0;
    }
    pub fn scroll(p: *Panels, s: *State, a: Allocator, up: bool) !void {
        if (s.panel == .effort and !s.panels.hasDecision()) return p.effort.scroll(s, a, up);
        if (s.panel == .tree and !s.panels.hasDecision()) return p.history.scroll(s, a, up);
        if (s.panel == .sessions and !s.panels.hasDecision()) {
            if (!p.browser.editing) try p.browser.key(s, .{ .name = if (up) "up" else "down" }, a);
            return;
        }
        if (s.panel == .models and !s.panels.hasDecision()) {
            try p.picker.scroll(s, a, up, 3);
        } else {
            p.detail_scroll = if (up) p.detail_scroll -| 3 else p.detail_scroll +| 3;
        }
    }

    pub fn sync(p: *Panels, s: *State) !void {
        const id = if (s.panels.question()) |v| text(v, "call_id") else if (s.panels.approval()) |v| text(v, "call_id") else if (s.panels.trust()) |v| text(v, "server") else "";
        if (p.generation == s.attachment_generation and p.active == s.panel and eq(p.interrupt_id, id)) return;
        if (s.panel != p.active or p.generation != s.attachment_generation) p.browser.deinit(p.alloc);
        if (s.panel != p.active or p.generation != s.attachment_generation) p.history.deinit(p.alloc);
        const owned = try p.alloc.dupe(u8, id);
        p.alloc.free(p.interrupt_id);
        p.interrupt_id = owned;
        p.active = s.panel;
        p.generation = s.attachment_generation;
        p.run_view = .{};
        p.index = 0;
        if (s.panel == .import_branches) {
            for (s.panels.rows(.import_branches), 0..) |branch, i| if (j.flag(branch, "active")) {
                p.index = i;
                break;
            };
        }
        p.reject = false;
        p.expanded = false;
        p.split = false;
        p.file_restore = .recorded;
        p.picker.deinit(p.alloc);
        p.effort.deinit();
        p.heartbeats.deinit(p.alloc);
        p.detail_scroll = 0;
        p.draft.clearRetainingCapacity();
        if (s.panel == .plugins and !s.panels.hasDecision()) try p.draft.appendSlice(p.alloc, text(s.panels.get(.plugins), "search"));
        p.clearSecret();
        const cfg = s.panels.config();
        p.provider = @tagName(std.meta.stringToEnum(Protocol, text(cfg, "provider")) orelse .responses);
        p.field = if (j.flag(cfg, "has_api_key")) 0 else 1;
    }

    fn editField(p: *Panels, s: *State) ?*std.ArrayList(u8) {
        if (p.secretActive(s)) return &p.secret;
        if (s.panels.question() != null) return &p.draft;
        if (s.panels.approval() != null) return if (p.reject) &p.draft else null;
        if (s.panels.trust() != null) return null;
        if (s.panel == .plugins) {
            if (s.plugin_ui.selection != null) return null;
            if (s.plugin_ui.entering) return &p.plugin_source;
            if (s.plugin_ui.markets) return null;
        }
        if (s.panel == .config) return switch (p.field) {
            0 => &p.draft,
            1 => &p.secret,
            else => null,
        };
        if (s.panel == .plugins) return &p.draft;
        return null;
    }
    pub fn paste(p: *Panels, s: *State, bytes: []const u8) !void {
        if (s.mcp_ui.captures()) return s.mcp_ui.paste(s.allocator, bytes);
        if (s.panel == .tree and !s.panels.hasDecision()) return p.history.paste(p.alloc, bytes);
        if (s.panel == .models and !s.panels.hasDecision()) return p.picker.paste(p.alloc, bytes);
        if (s.panel == .effort and !s.panels.hasDecision()) return p.effort.paste(p.alloc, bytes);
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
        if (field.items.len != before and s.panel == .plugins and !s.panels.hasDecision() and !s.plugin_ui.entering) {
            p.index = 0;
            p.detail_scroll = 0;
            try resource_ui.plugins(s, field.items);
        }
    }

    pub fn render(p: *Panels, s: *State, a: Allocator, width: usize, ctx: *ot.Context) !?Modal {
        if (s.mcp_ui.catalog.active) return try s.mcp_ui.catalog.modal(s, a);
        if (s.mcp_ui.captures()) return try s.mcp_ui.modal(a);
        var modal = try p.renderPanel(s, a, width, ctx) orelse return null;
        if (!s.panels.hasDecision() and s.panel != .update and s.panel != .help) {
            if (modal.browser) |*browser| {
                browser.hint = try s.keybindings.hint(a, browser.hint, true);
                browser.extra = try s.keybindings.hint(a, browser.extra, true);
            } else modal.hint = try s.keybindings.hint(a, modal.hint, s.panel == .sessions);
        }
        return modal;
    }

    fn renderPanel(p: *Panels, s: *State, a: Allocator, width: usize, ctx: *ot.Context) !?Modal {
        try p.sync(s);
        const secret_active = p.secretActive(s);
        const question = if (secret_active) null else s.panels.question();
        if (question) |item| {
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
        const approval = if (secret_active) null else s.panels.approval();
        if (approval) |item| {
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
            const hint: []const u8 = if (p.reject) "Enter 发送反馈 · Esc 返回选项 · Ctrl+B 侧问" else if (patch.len > 0) "v 切换分栏 · PgUp/PgDn 滚动 · Enter 确认 · Esc 拒绝 · /btw 侧问" else if (expandable) "e 展开/收起 · PgUp/PgDn 滚动 · Enter 确认 · Esc 拒绝 · /btw 侧问" else "↑/↓ 选择 · Enter 确认 · Esc 拒绝 · /btw 侧问";
            return .{ .placement = .docked, .tone = .amber, .right_hint = right_hint, .diff_details = patch.len > 0, .split_diff = patch.len > 0 and p.split, .toggle_details = expandable and !p.reject, .scroll = &p.detail_scroll, .title = try a.print("Approval · {s} {s} [1/{d}]", .{ kind, target, s.panels.approvals.items.len }), .details = details.written(), .rows = rows, .selected = if (p.reject) rows.len - 1 else @min(p.index, rows.len - 1), .hint = hint };
        }
        const trust = if (secret_active) null else s.panels.trust();
        if (trust) |item| {
            const dir = text(item, "cwd");
            const cwd = if (dir.len > 0) try a.print("\n工作目录  {s}", .{dir}) else "";
            return .{ .placement = .docked, .tone = .amber, .right_hint = "OUTSIDE SANDBOX", .scroll = &p.detail_scroll, .title = try a.print("Trust project MCP server {s}? [1/{d}]", .{ text(item, "server"), s.panels.trust_requests.items.len }), .details = try a.print("工作区 .mcp.json 请求在 OS 沙箱外启动 {s} 服务器。\n{s}{s}", .{ text(item, "transport"), fallback(text(item, "command"), text(item, "url")), cwd }), .rows = &.{ "1. 信任并启动此服务器（保存到 ~/.pylon/config.json）", "2. 拒绝启用" }, .selected = p.index };
        }
        if (s.panel == .none) return null;
        if (s.panel == .plugins) {
            if (s.plugin_ui.selection) |target| return try target.modal(a);
            if (s.plugin_ui.entering) return .{
                .title = if (s.plugin_ui.markets) "Add marketplace" else "Install from source",
                .search = p.plugin_source.items,
                .search_label = "Source  ",
                .search_placeholder = if (s.plugin_ui.markets) "Directory, Git URL or owner/repo" else "Directory, Git URL or npm:package",
                .details = fallback(s.plugin_ui.message, "Only use sources you trust. Do not paste credentials."),
                .hint = "Enter review · Esc cancel",
            };
            if (s.plugin_ui.markets) return try resource_ui.marketModal(s, a, &p.index);
        }
        if (s.panel == .tree) return try p.history.render(s, a, ctx);
        if (s.panel == .sessions) return try p.browser.render(s, a);
        if (s.panel == .update) return .{ .placement = .centered, .tone = .amber, .title = "Update Pylon?", .details = "Install the selected npm release globally in the background.\nYour sessions, configuration and running daemon stay in place.\nRestart Pylon after installation to use the new build.", .hint = "y install · n / Esc cancel" };
        if (s.panel == .logs) return .{
            .placement = .main_pane,
            .tone = .accent,
            .scroll = &p.detail_scroll,
            .title = "Logs",
            .details = switch (s.panels.get(.logs)) {
                .string => |value| value,
                else => "Press r to load logs.",
            },
            .hint = "↑/↓ scroll · r refresh · Esc close",
        };
        if (s.panel == .help) return .{
            .placement = .centered,
            .tone = .accent,
            .scroll = &p.detail_scroll,
            .title = "快捷键 · Keyboard shortcuts",
            .details = try s.keybindings.guide(a),
            .hint = try a.print("{s} / {s} scroll · {s} / {s} close", .{
                try s.keybindings.label(a, .selectPageUp), try s.keybindings.label(a, .selectPageDown),
                try s.keybindings.label(a, .selectCancel), try s.keybindings.label(a, .hotkeys),
            }),
        };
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
        if (s.panel == .models) return try p.picker.render(s, a, width);
        if (s.panel == .effort) return try p.effort.render(s, a, ctx);
        if (s.panel == .heartbeats) return try p.heartbeats.render(s, a, &p.detail_scroll);
        if (s.panel == .rlm) return try p.subagents(s, a);
        if (s.panel == .factory_runs) {
            const run = p.selectedRun(s);
            if (p.run_view.showing() and run != .null) {
                var modal = if (p.run_view.browser.open)
                    try p.run_view.renderFiles(a, run, @import("state/factory.zig").documents(s, text(run, "run_id")), width, &p.detail_scroll)
                else
                    try p.run_view.render(a, run, width, &p.detail_scroll);
                if (p.expanded) modal.hint = stop_hint;
                return modal;
            }
        }
        const items = s.panels.rows(s.panel);
        const rows = try a.alloc([]const u8, items.len);
        for (items, 0..) |r, i| rows[i] = switch (s.panel) {
            .vars => try a.print("{s} · {s} {s}   {s}", .{ text(r, "name"), text(r, "type"), text(r, "size"), text(r, "preview") }),
            .rewind => try a.print("#{d}  {s}", .{ j.int(r, "id"), text(r, "label") }),
            .tasks => try rows_ui.task(a, r),
            .shells => try shell_ui.row(a, r),
            .traces => r.string,
            .factory_runs => try a.print("{s}  {s}  {s}  ·  attempt {d}", .{ rows_ui.glyph(text(r, "state")), text(r, "state"), try factory_view.name(a, r), j.int(r, "attempt") }),
            .factory => try a.print("{s}  [{s}]  {s}", .{ text(r, "name"), text(r, "source"), text(r, "description") }),
            .skills => try rows_ui.skill(a, r),
            .resources => try a.print("[{s}] {s} · {s}", .{ if (j.flag(r, "enabled")) "x" else " ", text(r, "id"), text(r, "source") }),
            .import_branches => blk: {
                const labels = j.items(j.get(r, "labels"));
                const label = if (labels.len > 0) text(labels[labels.len - 1], "label") else "";
                break :blk try a.print("{s}{s}  {s}{s}{s}", .{ if (j.flag(r, "active")) "* " else "  ", text(r, "id"), label, if (label.len > 0) " · " else "", text(r, "preview") });
            },
            .plugins => try resource_ui.pluginRow(a, r),
            .mcp => try rows_ui.server(a, r),
            .refine => try a.print("{s} {s} · {s}", .{ fallback(text(r, "action"), "write"), text(r, "target"), text(r, "reason") }),
            else => unreachable,
        };
        p.index = @min(p.index, items.len -| 1);
        const cur: Value = if (items.len > 0) items[p.index] else .null;
        const detail = switch (s.panel) {
            .refine => try a.print("{s}\n{s}\n{s}", .{ text(cur, "summary"), text(cur, "expectedOutcome"), text(cur, "diff") }),
            .traces => if (s.panels.get(.traces) == .null)
                "Checking local settings. Press p for a local preview."
            else
                text(s.panels.get(.traces), "summary"),
            .factory_runs => try rows_ui.runDetails(a, cur),
            .factory => try rows_ui.factoryDetails(a, s.panels.get(.factory), cur),
            .tasks => if (cur == .null) "No background tasks running." else text(cur, "summary"),
            .shells => try shell_ui.details(a, s, cur),
            .vars => text(cur, "preview"),
            .skills => try rows_ui.skillDetails(a, s.panels.get(.skills), cur, p.expanded),
            .import_branches => try a.print("{s}\n{s}", .{ text(s.panels.get(.import_branches), "path"), text(cur, "preview") }),
            .resources => text(cur, "path"),
            .plugins => try resource_ui.details(a, s, cur),
            .mcp => try rows_ui.serverDetails(a, s.panels.get(.mcp), cur, p.expanded, s.mcp_ui.message),
            else => if (cur == .null) "No entries." else "",
        };
        const title = switch (s.panel) {
            .import_branches => try a.print("Import branch ({d}) · * active", .{items.len}),
            .vars => "Python variables",
            .resources => "Resources · skills, prompts and themes",
            .plugins => try a.print("Plugins and MCP ({d}) · {s} · Ctrl+G marketplaces · Ctrl+A install", .{ items.len, @tagName(s.plugin_ui.filter) }),
            .tasks => try a.print("后台任务 ({s})", .{try s.keybindings.label(a, .focusSubagents)}),
            .shells => try a.print("Kernel Bash · {d} jobs", .{items.len}),
            .traces => if (@import("state/traces.zig").isStatus(s)) "Local trace status" else if (j.flag(s.panels.get(.traces), "payload_view")) "Upload preview (local)" else "Local trace preview",
            .factory_runs => try a.print("Factory runs · workspace ({d})", .{items.len}),
            .factory => try a.print("Factory · {d} machines · {s}", .{ items.len, if (s.factory_enabled) "on" else "off" }),
            .rewind => "Rewind",
            .skills => try a.print("Skills · {d}/{d} model · save: {s}", .{ s.skills_count, s.skills_total, scopes[p.scope] }),
            .mcp => try a.print("MCP Servers · {d}/{d} ready · {d} failed", .{ s.mcp_ready, s.mcp_enabled, s.mcp_failed }),
            .refine => "Continual Harness Proposals",
            else => unreachable,
        };
        const hint = switch (s.panel) {
            .import_branches => "↑↓ select · Enter import a copy · Esc cancel",
            .tasks => "b kernel Bash · k stop · Esc close",
            .shells => if (p.expanded) "Stop this shell? y confirm · Esc cancel" else "Enter tail · m more · PgUp/PgDn scroll · r refresh · k stop · Esc",
            .resources => "Enter toggle · r refresh · Esc close",
            .plugins => resource_ui.hint(cur),
            .traces => "p local steps · v upload preview · r refresh · Esc close",
            .factory_runs => if (p.expanded) stop_hint else if (width < 86) "g graph · e events · Enter attach · s stop · u resume · m machines · Esc" else "g graph · n node · e events · Enter attach · s stop · u resume · m machines · r refresh · Esc",
            .factory => "Enter validate · x run · b background · l runs · e on/off · r refresh · Esc close",
            .rewind => try a.print("f files: {s} · Enter rewind · Esc", .{switch (p.file_restore) {
                .recorded => "recorded agent writes",
                .off => "off",
                .all => "ALL turn changes, including your edits",
            }}),
            .skills => try a.print("Enter/v visibility · * all · s scope: {s} · d details · Esc close", .{scopes[p.scope]}),
            .mcp => mcp_ui.hint(cur),
            .refine => "Enter/y apply · n reject · PgUp/PgDn review · Esc close",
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
            .search = if (s.panel == .plugins) p.draft.items else null,
            .search_placeholder = "Search MCP connections, plugins and marketplaces",
            .max_rows = if (s.panel == .plugins) resource_ui.plugin_page_size else std.math.maxInt(usize),
            .toggle_details = items.len > 0 and (s.panel == .skills or s.panel == .mcp),
            .scroll = &p.detail_scroll,
            .title = title,
            .details = detail,
            .rows = rows,
            .selected = p.index,
            .hint = hint,
        };
    }

    const stop_hint = "Stop this run? y confirm · Esc cancel";

    // Resolve the run again before dispatching a key. A refreshed list can
    // insert a newer run between the last draw and the confirmation key.
    fn selectedRun(p: *Panels, s: *State) Value {
        const runs = s.panels.rows(.factory_runs);
        if (s.factory_focus) |id| {
            for (runs, 0..) |run, i| {
                if (eq(text(run, "run_id"), &id)) {
                    p.index = i;
                    break;
                }
            } else {
                s.factory_focus = null;
                p.expanded = false;
                p.run_view = .{};
                p.detail_scroll = 0;
            }
        }
        if (runs.len == 0) return .null;
        p.index = @min(p.index, runs.len - 1);
        const run = runs[p.index];
        const id = text(run, "run_id");
        if (id.len == 32) s.factory_focus = id[0..32].*;
        if (!eq(text(run, "state"), "running")) p.expanded = false;
        p.run_view.sync(run, s.factory_open_graph);
        s.factory_open_graph = false;
        return run;
    }

    fn runKey(p: *Panels, s: *State, k: Key, enter: bool) !void {
        const factory = @import("state/factory.zig");
        const run = p.selectedRun(s);
        const id = text(run, "run_id");
        if (p.expanded) {
            p.expanded = false;
            if (k.is("y")) try factory.manage(s, .stop, id);
            return;
        }
        if (k.is("m")) return factory.command(s, "");
        if (k.is("r") and p.run_view.browser.open) return factory.requestFiles(s, id);
        if (k.is("r")) return factory.manage(s, .runs, null);
        if (k.is("escape") and !p.run_view.showing()) {
            s.panel = .none;
            return;
        }
        if (run == .null) return;
        if (k.is("s") and eq(text(run, "state"), "running")) {
            p.expanded = true;
        } else if (k.is("u")) {
            try factory.manage(s, .@"resume", id);
        } else if ((k.is("o") and !p.run_view.browser.open) or (enter and !p.run_view.showing())) {
            const session = if (k.is("o")) p.run_view.child(run) else text(run, "session_id");
            if (session.len == 0) return;
            try s.request("session.attach", .{ .session_id = session });
            s.panel = .none;
        } else if (!p.run_view.showing() and (k.is("up") or k.is("down"))) {
            p.selectRow(s, rotate(p.index, s.panels.rows(.factory_runs).len, k.is("up")));
        } else {
            const browsing = p.run_view.browser.open;
            p.run_view.key(run, k, enter, &p.detail_scroll);
            if (!browsing and p.run_view.browser.open and factory.documents(s, id) == .null)
                try factory.requestFiles(s, id);
        }
    }

    fn subagents(p: *Panels, s: *State, a: Allocator) !Modal {
        const tree = try rows_ui.tree(a, s.panels.rows(.rlm));
        p.index = @min(p.index, tree.len -| 1);
        if (p.expanded and tree.len > 0) {
            const node = tree[p.index].row;
            const result = text(node, "result");
            const note = text(node, "progress_note");
            const task = if (note.len == 0) text(node, "task") else try a.print("{s}\nProgress: {s}", .{ text(node, "task"), note });
            const node_model = std.fs.path.basename(text(node, "model"));
            return .{ .placement = .main_pane, .tone = .purple, .title = try a.print("Subagent: {s}", .{text(node, "name")}), .details = try a.print("{s} ({s}{s}{s} · {s})\n{s}{s}{s}", .{ task, if (node_model.len > 0) node_model else "", if (node_model.len > 0) " · " else "", text(node, "duration"), text(node, "tokens"), try rows_ui.list(a, j.get(node, "logs"), "\n"), if (result.len > 0) "\nresult: " else "", result }), .scroll = &p.detail_scroll, .hint = "↑/↓ scroll · Home/End · Esc back" };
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
            const note = text(r, "progress_note");
            const summary = if (note.len == 0) text(r, "task") else note;
            const node_model = std.fs.path.basename(text(r, "model"));
            rows[i] = if (node_model.len > 0)
                try a.print("{s}{s} {s} ({s} · {s} · {s} · {s})  {s}", .{ prefix.items, rows_ui.glyph(text(r, "status")), text(r, "name"), text(r, "status"), node_model, text(r, "duration"), text(r, "tokens"), summary })
            else
                try a.print("{s}{s} {s} ({s} · {s} · {s})  {s}", .{ prefix.items, rows_ui.glyph(text(r, "status")), text(r, "name"), text(r, "status"), text(r, "duration"), text(r, "tokens"), summary });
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

    /// Exclusive input for the API key field: global shortcuts and queued
    /// questions/approvals stay parked until Enter saves or Esc cancels.
    fn secretKey(p: *Panels, s: *State, raw: Key) !void {
        if (raw.is("escape") or (raw.ctrl and !raw.meta and !raw.super and raw.is("c"))) {
            p.clearSecret();
            s.panel = .none;
            return;
        }
        if (raw.is("enter") or raw.is("return") or raw.is("kpenter")) {
            const cfg = s.panels.config();
            try s.saveConfig(.{ .provider = if (eq(p.provider, fallback(text(cfg, "provider"), "responses"))) @as(?[]const u8, null) else p.provider, .base_url = valueOrNull(p.draft.items), .api_key = valueOrNull(p.secret.items) });
            p.clearSecret();
            return;
        }
        if (raw.plain() and (raw.is("tab") or raw.is("up") or raw.is("down"))) {
            p.field = rotate(p.field, 3, raw.is("up") or (raw.is("tab") and raw.shift));
            return;
        }
        if (raw.plain() and raw.is("backspace")) {
            if (p.secret.items.len > 0) {
                var n = p.secret.items.len - 1;
                while (n > 0 and p.secret.items[n] & 0xc0 == 0x80) n -= 1;
                p.secret.shrinkRetainingCapacity(n);
            }
            return;
        }
        if (raw.plain() and raw.text.len > 0 and raw.text[0] >= ' ') try p.paste(s, raw.text);
    }

    pub fn key(p: *Panels, s: *State, raw: Key, a: Allocator) !void {
        if (s.mcp_ui.catalog.active) return s.mcp_ui.catalog.key(s, raw, &p.index, a);
        if (s.mcp_ui.captures()) return s.mcp_ui.key(s, raw);
        try p.sync(s);
        if (p.secretActive(s)) return p.secretKey(s, raw);
        if (s.panel == .tree and !s.panels.hasDecision()) return p.history.key(s, raw, a);
        if (s.panel == .models and !s.panels.hasDecision()) return p.picker.key(s, raw, a);
        if (s.panel == .effort and !s.panels.hasDecision()) return p.effort.key(s, raw, a);
        if (s.panel == .heartbeats and !s.panels.hasDecision()) return p.heartbeats.key(s, raw, &p.detail_scroll);
        if (s.panel == .plugins and !s.panels.hasDecision()) {
            if (s.plugin_ui.selection != null) return s.plugin_ui.confirmKey(s, raw);
            if (s.plugin_ui.entering) {
                if ((raw.ctrl and raw.is("c")) or raw.is("escape")) {
                    s.plugin_ui.reset();
                } else if (raw.plain()) {
                    if (raw.is("enter") or raw.is("return") or raw.is("kpenter")) {
                        try s.plugin_ui.reviewInput(s, p.plugin_source.items);
                    } else if (raw.is("backspace")) {
                        while (p.plugin_source.pop()) |byte| if (byte & 0xc0 != 0x80) break;
                    } else if (raw.text.len > 0 and raw.text[0] >= ' ') try p.paste(s, raw.text);
                }
                return;
            }
            if (raw.ctrl and !raw.meta and !raw.super and raw.is("a")) {
                if (s.plugin_ui.job == null and s.connection == .connected) {
                    p.plugin_source.clearRetainingCapacity();
                    s.plugin_ui.message = "";
                    s.plugin_ui.entering = true;
                }
                return;
            }
            if ((raw.ctrl and !raw.meta and !raw.super and raw.is("g")) or (s.plugin_ui.markets and raw.is("escape"))) {
                s.plugin_ui.markets = !s.plugin_ui.markets;
                if (s.plugin_ui.job == null) s.plugin_ui.message = "";
                p.index = 0;
                p.detail_scroll = 0;
                return;
            }
            if (s.plugin_ui.markets) {
                if (raw.ctrl and raw.is("c")) {
                    s.panel = .none;
                    return;
                }
                if (raw.ctrl and raw.is("r")) return resource_ui.refresh(s);
                const markets = resource_ui.marketRows(s);
                if (markets.len == 0) return;
                p.index = @min(p.index, markets.len - 1);
                const market = markets[p.index];
                if (raw.ctrl and raw.is("u")) return s.plugin_ui.selectMarket(s, market, false);
                const keypress = s.keybindings.panelKey(raw, false);
                if (!keypress.plain()) return;
                if (keypress.is("delete")) return s.plugin_ui.selectMarket(s, market, true);
                if (keypress.is("up") or keypress.is("down")) {
                    p.index = rotate(p.index, markets.len, keypress.is("up"));
                    if (s.plugin_ui.job == null) s.plugin_ui.message = "";
                } else if (keypress.is("enter") or keypress.is("return") or keypress.is("kpenter")) {
                    p.draft.clearRetainingCapacity();
                    try p.draft.appendSlice(p.alloc, text(market, "name"));
                    s.plugin_ui.markets = false;
                    s.plugin_ui.filter = .all;
                    p.index = 0;
                    try resource_ui.plugins(s, p.draft.items);
                }
                return;
            }
            if (raw.plain() and raw.is("tab")) {
                s.plugin_ui.filter = s.plugin_ui.filter.next(raw.shift);
                if (s.plugin_ui.job == null) s.plugin_ui.message = "";
                p.index = 0;
                p.detail_scroll = 0;
                return resource_ui.connectionsChanged(s);
            }
            if (raw.ctrl and !raw.meta and !raw.super and (raw.is("u") or raw.is("o"))) {
                const rows = s.panels.rows(.plugins);
                if (rows.len == 0) return;
                const row = rows[@min(p.index, rows.len - 1)];
                p.detail_scroll = 0;
                if (raw.is("u")) return s.plugin_ui.update(s, row);
                if (resource_ui.server(row)) {
                    for (s.panels.rows(.mcp), 0..) |server, i| {
                        if (!eq(text(server, "name"), text(row, "name"))) continue;
                        s.panel = .mcp;
                        try p.sync(s);
                        p.index = i;
                        p.expanded = true;
                        s.mcp_ui.message = "";
                        break;
                    }
                }
                return;
            }
            if (raw.ctrl and raw.is("c")) {
                s.panel = .none;
                return;
            }
            if (raw.ctrl and !raw.meta and !raw.super and raw.is("r")) {
                if (s.plugin_ui.job == null) s.plugin_ui.reset();
                return resource_ui.refresh(s);
            }
        }
        const secret_active = p.secretActive(s);
        // Approval, trust and update prompts retain their own physical keys.
        const fixed = s.panels.hasDecision() or s.panel == .update or secret_active;
        if (!fixed and s.panel == .help and s.keybindings.matches(.hotkeys, raw)) {
            s.panel = .none;
            return;
        }
        const typing = raw.plain() and raw.text.len != 0 and raw.text[0] >= ' ' and
            ((s.panel == .sessions and (p.browser.editing or p.browser.confirming or (p.browser.query.items.len > 0 and !p.browser.navigating_results))) or p.editField(s) != null);
        const k = if (fixed or typing) raw else s.keybindings.panelKey(raw, s.panel == .sessions and !p.browser.editing);
        if (s.panel == .sessions and !s.panels.hasDecision()) return p.browser.key(s, k, a);
        if (!k.plain()) {
            return;
        }
        if (s.panel == .plugins and !fixed and (k.is("up") or k.is("down") or k.is("pageup") or k.is("pagedown"))) {
            const last = s.panels.rows(.plugins).len -| 1;
            const step: usize = if (k.is("pageup") or k.is("pagedown")) resource_ui.plugin_page_size else 1;
            p.index = @min(p.index, last);
            p.index = if (k.is("up") or k.is("pageup")) p.index -| step else @min(last, p.index + step);
            if (s.plugin_ui.job == null) s.plugin_ui.message = "";
            p.detail_scroll = 0;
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
                    if (s.panel == .plugins and !s.panels.hasDecision()) {
                        p.index = 0;
                        p.detail_scroll = 0;
                        try resource_ui.plugins(s, field.items);
                    }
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
        if (s.panel == .update) {
            if (k.is("y")) {
                s.panel = .none;
                @import("state/update.zig").begin(s) catch |err| try s.noticeFmt("Could not start update ({s}).", .{@errorName(err)});
            } else if (k.is("escape") or k.is("n")) s.panel = .none;
            return;
        }
        if (s.panel == .factory_runs) return p.runKey(s, k, enter);
        if (s.panel == .mcp and s.mcp_ui.phase == .idle and (k.is("c") or k.is("/"))) {
            p.detail_scroll = 0;
            p.expanded = false;
            s.mcp_ui.message = "";
            return s.mcp_ui.catalog.open(s);
        }
        if (s.panel == .mcp and s.mcp_ui.phase == .idle and
            (k.is("up") or k.is("down") or k.is("escape") or k.is("r") or k.is("e"))) s.mcp_ui.message = "";
        if (k.is("escape")) {
            if (secret_active) p.clearSecret();
            if ((s.panel == .rlm or s.panel == .shells) and p.expanded) {
                p.expanded = false;
                p.detail_scroll = 0;
            } else s.panel = .none;
            return;
        }
        if (s.panel == .config) {
            if (k.is("tab") or k.is("up") or k.is("down")) p.field = rotate(p.field, 3, k.is("up") or (k.is("tab") and k.shift)) else if (p.field == 2 and (k.is("left") or k.is("right"))) {
                const providers = std.enums.values(Protocol);
                const index = @backingInt(std.meta.stringToEnum(Protocol, p.provider) orelse .responses);
                p.provider = @tagName(providers[rotate(index, providers.len, k.is("left"))]);
                p.secret.clearRetainingCapacity();
                p.draft.clearRetainingCapacity();
            } else if (enter) {
                try s.saveConfig(.{ .provider = if (eq(p.provider, fallback(text(s.panels.config(), "provider"), "responses"))) @as(?[]const u8, null) else p.provider, .base_url = valueOrNull(p.draft.items), .api_key = valueOrNull(p.secret.items) });
                p.clearSecret();
            }
            return;
        }
        if (s.panel == .tasks and k.is("b")) return api.openShells(s);
        if (s.panel == .shells and k.is("r")) {
            p.expanded = false;
            return api.openShells(s);
        }
        if (s.panel == .logs and k.is("r")) return s.request("session.paths", .{});
        if (s.panel == .logs or s.panel == .help or (s.panel == .rlm and p.expanded)) {
            if (k.is("up")) p.detail_scroll -|= 1 else if (k.is("down")) p.detail_scroll +|= 1 else if (k.is("end")) p.detail_scroll = std.math.maxInt(usize) else if (k.is("home")) p.detail_scroll = 0;
            return;
        }
        if (s.panel == .traces) {
            const traces = @import("state/traces.zig");
            if (k.is("r") and traces.isStatus(s)) return traces.open(s, "status");
            if (k.is("p") or k.is("v") or k.is("r")) return traces.preview(s, k.is("v") or (k.is("r") and j.flag(s.panels.get(.traces), "payload_view")));
        }
        const factory = @import("state/factory.zig");
        if (s.panel == .resources and k.is("r")) return resource_ui.open(s);
        if (s.panel == .factory and k.is("l")) return factory.manage(s, .runs, null);
        if (s.panel == .factory) {
            if (k.is("r")) {
                p.expanded = false;
                return @import("state/factory.zig").command(s, "");
            }
            if (s.panel == .factory and k.is("e")) return @import("state/factory.zig").toggle(s, !s.factory_enabled);
        }
        const rows = s.panels.rows(s.panel);
        if (k.is("up") or k.is("down")) {
            p.detail_scroll = 0;
            if (s.panel == .shells) p.expanded = false;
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
            .import_branches => if (enter) {
                try s.request("session.import", .{ .path = text(s.panels.get(.import_branches), "path"), .branch_id = text(row, "id") });
                s.panel = .none;
            },
            .resources => if (enter or k.is("space")) try resource_ui.toggle(s, row),
            .plugins => if (enter or k.is("delete")) try s.plugin_ui.choose(s, row, k.is("delete")),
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
            .factory => if (enter or k.is("x") or k.is("b")) {
                const machine = text(row, "path");
                try factory.select(s, if (machine.len == 0) name else machine, null, !enter, k.is("b"));
            },
            .shells => try shell_ui.key(p, s, row, k, enter),
            .tasks => if (k.is("k") and (eq(text(row, "status"), "running") or eq(text(row, "status"), "queued"))) try s.request("bg.kill", .{ .task_id = text(row, "id") }),
            .refine => if (k.is("y") or enter) try api.choose(s, p.index) else if (k.is("n")) try api.rejectRefinement(s, p.index),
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
                if (k.is("l") and s.mcp_ui.phase == .idle) {
                    p.detail_scroll = 0;
                    try s.mcp_ui.begin(s, row, false);
                    if (s.mcp_ui.phase == .token) s.mcp_ui.phase = .login_confirm;
                    return;
                }
                if (k.is("p") or (enter and mcp_ui.enterPastes(row)) or k.is("d") or k.is("delete")) {
                    p.detail_scroll = 0;
                    return s.mcp_ui.begin(s, row, k.is("d") or k.is("delete"));
                }
                if (k.is("e")) try s.request("mcp.set_enabled", .{ .server = name, .enabled = !j.flag(row, "enabled") }) else if (k.is("r")) try s.request("mcp.reconnect", .{ .server = name }) else if (k.is("t") or enter) p.expanded = !p.expanded else if ((k.is("a") or k.is("x")) and eq(text(row, "source"), "project")) try s.request("mcp.trust", .{ .server = name, .decision = if (k.is("a")) @as(TrustDecision, .allow) else .reject });
            },
            else => {},
        }
    }
};

test "Factory inspector pins the selected run and event while refreshes reorder the workspace" {
    const t = std.testing;
    const native = try ot.Context.init(t.allocator, t.io, .{});
    defer native.deinit() catch unreachable;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = State.init(t.allocator);
    defer s.deinit();
    var p = Panels.init(t.allocator);
    defer p.deinit();
    s.connection = .connected;
    _ = try s.applyLine(
        \\{"type":"session.attached","payload":{"session_id":"owner"}}
    );
    s.panel = .factory_runs;
    const start =
        \\{"type":"factory.activity","payload":{"action":"runs","enabled":true,"runs":[
    ;
    const newer =
        \\{"run_id":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","state":"running","path":"new-run","session_id":"other"},
    ;
    const run =
        \\{"run_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","state":"running","name":"Review","path":"/tmp/foo","session_id":"driver",
        \\ "report":{"states":{"review":{"status":"done","result":"answer: inspect parser","session_id":"child"}}},
        \\ "events":[{"seq":7,"kind":"answer_captured","node":"review","answer":"old answer","stage":"arrived"},
        \\ {"seq":8,"kind":"state_entry","node":"review","stage":"recorded"}
    ;
    const end = "]}]}}";
    const update = start ++ newer ++ run ++
        \\ ,{"seq":9,"kind":"settled","node":"review","status":"done","stage":"recorded"}
    ++ end;
    _ = try s.applyLine(start ++ run ++ end);
    const list = (try p.render(&s, a, 90, native)).?;
    try t.expect(std.mem.indexOf(u8, list.hint, "g graph") != null);
    try t.expect(std.mem.indexOf(u8, list.details, "Start → review  done") != null);
    try t.expect(std.mem.indexOf(u8, list.details, "answer: inspect parser") != null);
    // The graph reply and the automatic list refresh can share a frame.
    _ = try s.applyLine(
        \\{"type":"factory.activity","payload":{"action":"graph","enabled":true,"runs":[
    ++ run ++ end);
    _ = try s.applyLine(start ++ run ++ end);
    try t.expect(std.mem.indexOf(u8, (try p.render(&s, a, 90, native)).?.title, "graph") != null);
    try p.key(&s, .{ .name = "e" }, a);
    try p.key(&s, .{ .name = "down" }, a);
    _ = try s.applyLine(update);
    const events = (try p.render(&s, a, 70, native)).?;
    try t.expectEqual(2, events.selected);
    try t.expect(std.mem.indexOf(u8, events.details, "old answer") != null);
    try t.expect(std.mem.indexOf(u8, events.details, "arrived") != null);
    try p.key(&s, .{ .name = "home" }, a);
    try t.expectEqual(0, (try p.render(&s, a, 70, native)).?.selected);
    p.selectRow(&s, 2);
    try p.key(&s, .{ .name = "enter" }, a);
    const node = (try p.render(&s, a, 70, native)).?;
    try t.expect(std.mem.indexOf(u8, node.details, "answer: inspect parser") != null);
    try t.expect(std.mem.indexOf(u8, node.hint, "o child") != null);
    try p.key(&s, .{ .name = "pagedown" }, a);
    try t.expect(p.detail_scroll > 0);
    const before_files = p.detail_scroll;
    try p.key(&s, .{ .name = "enter" }, a);
    try t.expect(std.mem.indexOf(u8, s.outbound.items, "\"action\":\"files\",\"run_id\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"") != null);
    s.outbound.clearRetainingCapacity();
    try t.expect(std.mem.startsWith(u8, (try p.render(&s, a, 70, native)).?.details, "Loading"));
    _ = try s.applyLine(
        \\{"type":"factory.activity","payload":{"action":"files","enabled":true,"runs":[
        \\{"run_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","files":[{"path":"a.md","text":"stored prompt"}],
        \\ "state_files":[{"state":"review","paths":["a.md"]}]}]}}
    );
    _ = try s.applyLine(update);
    _ = try s.applyLine(
        \\{"type":"factory.activity","payload":{"action":"files","enabled":true,"runs":[
        \\{"run_id":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","files":[],"state_files":[]}]}}
    );
    const files = (try p.render(&s, a, 70, native)).?;
    try t.expectEqualStrings("Template  a.md", files.rows[0]);
    try t.expect(std.mem.endsWith(u8, files.details, "stored prompt"));
    try t.expectEqual(2, s.panels.rows(.factory_runs).len);
    p.selectRow(&s, 1);
    try p.key(&s, .{ .name = "enter" }, a);
    const answer = (try p.render(&s, a, 68, native)).?;
    try t.expect(std.mem.indexOf(u8, answer.title, "result.md") != null);
    try t.expect(std.mem.endsWith(u8, answer.details, "answer: inspect parser"));
    try p.key(&s, .{ .name = "escape" }, a);
    try p.key(&s, .{ .name = "escape" }, a);
    try t.expectEqual(before_files, p.detail_scroll);
    try p.key(&s, .{ .name = "f" }, a);
    try t.expectEqual(0, s.outbound.items.len);
    try p.key(&s, .{ .name = "escape" }, a);
    try p.key(&s, .{ .name = "escape" }, a);
    try t.expectEqual(0, p.detail_scroll);
    try t.expect(std.mem.indexOf(u8, (try p.render(&s, a, 70, native)).?.title, "graph") != null);
    try p.key(&s, .{ .name = "escape" }, a);
    try t.expectEqual(1, (try p.render(&s, a, 70, native)).?.selected);
    try t.expectEqual(0, s.outbound.items.len);
    try p.key(&s, .{ .name = "s" }, a);
    try p.key(&s, .{ .name = "escape" }, a);
    try t.expect(!p.expanded);
    try p.key(&s, .{ .name = "s" }, a);
    _ = try s.applyLine(start ++ run ++ end);
    try p.key(&s, .{ .name = "y" }, a);
    try t.expect(std.mem.indexOf(u8, s.outbound.items, "\"action\":\"stop\",\"run_id\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"") != null);
    s.outbound.clearRetainingCapacity();
    try p.key(&s, .{ .name = "u" }, a);
    try t.expect(std.mem.indexOf(u8, s.outbound.items, "\"action\":\"resume\"") != null);
    s.outbound.clearRetainingCapacity();
    try p.key(&s, .{ .name = "enter" }, a);
    try t.expectEqual(state_mod.Panel.none, s.panel);
    try t.expect(std.mem.indexOf(u8, s.outbound.items, "\"session_id\":\"driver\"") != null);
}

test "branch picker selects the current turn and sends distinct switch, edit and copy requests" {
    const a = std.testing.allocator;
    const native = try ot.Context.init(a, std.testing.io, .{});
    defer native.deinit() catch unreachable;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var s = State.init(a);
    defer s.deinit();
    var p = Panels.init(a);
    defer p.deinit();
    s.connection = .connected;
    _ = try s.applyLine(
        \\{"type":"session.attached","payload":{"session_id":"s"}}
    );
    const response =
        \\{"type":"session.tree_result","session_id":"s","payload":{"session_id":"s","current_turn_id":9,"turns":[
        \\{"id":2,"label":"other","active":false},{"id":9,"label":"here","active":true}]}}
    ;
    for ([_]struct { []const u8, []const u8 }{
        .{ "enter", "{\"action\":\"switch\",\"turn_id\":2}" },
        .{ "e", "{\"action\":\"edit\",\"turn_id\":2}" },
        .{ "c", "{\"turn_id\":2}" },
        .{ "s", "{\"action\":\"switch\",\"turn_id\":2,\"summarize\":true}" },
        .{ "escape", "" },
    }) |case| {
        s.outbound.clearRetainingCapacity();
        _ = try s.applyLine(response);
        const modal = (try p.render(&s, arena.allocator(), 90, native)).?;
        try std.testing.expectEqual(1, modal.selected);
        try std.testing.expect(std.mem.containsAtLeast(u8, modal.details, 1, "Python"));
        try p.key(&s, .{ .name = "up" }, a);
        try p.key(&s, .{ .name = case[0] }, a);
        if (eq(case[0], "s")) {
            try std.testing.expectEqual(state_mod.Panel.tree, s.panel);
            try std.testing.expectEqual(0, s.outbound.items.len);
            const paid = (try p.render(&s, arena.allocator(), 90, native)).?;
            try std.testing.expect(std.mem.containsAtLeast(u8, paid.details, 1, "charges"));
            try p.key(&s, .{ .name = "enter" }, a);
        }
        try std.testing.expectEqual(state_mod.Panel.none, s.panel);
        try p.sync(&s);
        if (case[1].len == 0) {
            try std.testing.expectEqual(0, s.outbound.items.len);
        } else {
            try std.testing.expectEqualStrings(try s.a().print("{{\"type\":\"session.tree\",\"payload\":{s}}}\n", .{case[1]}), s.outbound.items);
        }
    }
    _ = try s.applyLine(response);
    _ = try s.applyLine(
        \\{"type":"session.attached","payload":{"session_id":"another"}}
    );
    try std.testing.expectEqual(state_mod.Panel.none, s.panel);
    try std.testing.expectEqual(0, s.panels.rows(.tree).len);
}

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
