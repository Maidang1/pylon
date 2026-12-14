//! One binding table drives both native key handling and the hotkeys guide.
//! The UI owns the loaded strings independently of the current session.
const std = @import("std");
const S = []const u8;
const Allocator = std.mem.Allocator;
const eq = std.ascii.eqlIgnoreCase;

pub const Key = struct {
    name: S = "",
    text: S = "",
    ctrl: bool = false,
    shift: bool = false,
    meta: bool = false,
    super: bool = false,

    pub fn is(self: Key, name: S) bool {
        return std.mem.eql(u8, self.name, name);
    }
    pub fn plain(self: Key) bool {
        return !self.ctrl and !self.meta and !self.super;
    }

    fn normalized(self: Key) Key {
        var k = self;
        if (k.name.len == 0) k.name = k.text;
        if (eq(k.name, "linefeed")) {
            k.name = "j";
            k.ctrl = true;
        } else if (eq(k.name, "esc")) k.name = "escape" else if (eq(k.name, "return") or eq(k.name, "kpenter")) k.name = "enter" else if (eq(k.name, " ")) k.name = "space";
        return k;
    }

    fn parse(raw: S) ?Key {
        var k: Key = .{};
        var parts = std.mem.splitScalar(u8, raw, '+');
        while (parts.next()) |piece| {
            const part = std.mem.trim(u8, piece, " \t");
            if (part.len == 0) return null;
            if (parts.peek() == null) {
                k.name = part;
                return k.normalized();
            }
            if (eq(part, "ctrl")) k.ctrl = true else if (eq(part, "shift")) k.shift = true else if (eq(part, "alt")) k.meta = true else if (eq(part, "super")) k.super = true else return null;
        }
        return null;
    }

    fn same(k: Key, other: Key) bool {
        return k.ctrl == other.ctrl and k.shift == other.shift and k.meta == other.meta and k.super == other.super and eq(k.name, other.name);
    }

    fn display(k: Key, w: *std.Io.Writer) !void {
        if (k.ctrl) try w.writeAll("Ctrl+");
        if (k.meta) try w.writeAll("Alt+");
        if (k.super) try w.writeAll("Super+");
        if (k.shift) try w.writeAll("Shift+");
        for ([_][2]S{ .{ "escape", "Esc" }, .{ "left", "←" }, .{ "right", "→" }, .{ "up", "↑" }, .{ "down", "↓" }, .{ "pageup", "PgUp" }, .{ "pagedown", "PgDn" } }) |pair| {
            if (eq(k.name, pair[0])) return w.writeAll(pair[1]);
        }
        try w.writeByte(std.ascii.toUpper(k.name[0]));
        for (k.name[1..]) |c| try w.writeByte(std.ascii.toLower(c));
    }
};

const Scope = enum { prompt, select, modal, tree, browser, login, side };
const Definition = struct { scope: Scope, id: S, defaults: S, label: S };
fn def(scope: Scope, id: S, defaults: S, label: S) Definition {
    return .{ .scope = scope, .id = id, .defaults = defaults, .label = label };
}

// The field names double as the legacy, unqualified configuration keys.
const specs = .{
    .@"resume" = def(.prompt, "app.session.resume", "left", "打开会话管理 · empty prompt"),
    .newLine = def(.prompt, "tui.input.newLine", "shift+enter ctrl+j", "输入换行"),
    .externalEditor = def(.prompt, "app.editor.external", "ctrl+g", "用外部编辑器编辑草稿"),
    .promptStash = def(.prompt, "app.prompt.stash", "ctrl+s", "暂存或恢复当前会话草稿"),
    .followUp = def(.prompt, "app.message.followUp", "alt+enter", "追加到当前任务之后"),
    .navigateOlder = def(.prompt, "app.message.navigateOlder", "alt+up", "编辑上一条排队消息"),
    .navigateNewer = def(.prompt, "app.message.navigateNewer", "alt+down", "编辑下一条或恢复草稿"),
    .moveEarlier = def(.prompt, "app.message.moveEarlier", "ctrl+alt+up", "将消息向前移动"),
    .moveLater = def(.prompt, "app.message.moveLater", "ctrl+alt+down", "将消息向后移动"),
    .submit = def(.prompt, "tui.input.submit", "enter", "发送消息"),
    .tab = def(.prompt, "tui.input.tab", "tab", "自动补全"),
    .interrupt = def(.prompt, "app.interrupt", "escape", "关闭补全或中断生成"),
    .expandTools = def(.prompt, "app.tools.expand", "ctrl+o", "切换 Python 步骤视图"),
    .toggleThinking = def(.prompt, "app.thinking.toggle", "ctrl+t", "展开思考过程"),
    .focusSubagents = def(.prompt, "app.subagents.focus", "ctrl+b", "后台任务"),
    .cycleMode = def(.prompt, "app.mode.cycle", "shift+tab", "切换权限模式"),
    .pasteImage = def(.prompt, "app.clipboard.pasteImage", "ctrl+v", "粘贴图片"),
    .hotkeys = def(.prompt, "app.hotkeys", "?", "快捷键"),
    .shell = def(.prompt, "app.shell", "!", "Shell 模式"),
    .exit = def(.prompt, "app.exit", "ctrl+c", "断开终端连接"),
    .@"suspend" = def(.prompt, "app.suspend", "ctrl+z", "挂起终端"),
    .pageUp = def(.prompt, "tui.viewport.pageUp", "pageup", "向上滚动时间线"),
    .pageDown = def(.prompt, "tui.viewport.pageDown", "pagedown", "向下滚动时间线"),
    .top = def(.prompt, "tui.viewport.top", "", "历史开头"),
    .follow = def(.prompt, "tui.viewport.follow", "", "跟随输出"),
    .older = def(.prompt, "app.history.older", "ctrl+p", "上一条输入"),
    .newer = def(.prompt, "app.history.newer", "ctrl+n", "下一条输入"),
    .newSession = def(.prompt, "app.session.new", "", "新会话"),
    .tree = def(.prompt, "app.session.tree", "", "会话树"),
    .fork = def(.prompt, "app.session.fork", "", "复制会话"),
    .selectModel = def(.prompt, "app.model.select", "ctrl+l", "选择模型"),
    .cycleModelForward = def(.prompt, "app.model.cycleForward", "alt+m", "下一个可用模型"),
    .cycleModelBackward = def(.prompt, "app.model.cycleBackward", "shift+alt+m", "上一个可用模型"),
    .clearInput = def(.prompt, "app.input.clear", "", "中断生成或清空输入"),
    .reload = def(.prompt, "app.reload", "", "重新加载配置"),
    .cursorUp = def(.prompt, "tui.editor.cursorUp", "up", "上移或浏览历史"),
    .cursorDown = def(.prompt, "tui.editor.cursorDown", "down", "下移或浏览历史"),
    .cursorLeft = def(.prompt, "tui.editor.cursorLeft", "left", "向左移动"),
    .cursorRight = def(.prompt, "tui.editor.cursorRight", "right ctrl+f", "向右移动"),
    .cursorWordLeft = def(.prompt, "tui.editor.cursorWordLeft", "ctrl+left alt+left alt+b", "上一个词"),
    .cursorWordRight = def(.prompt, "tui.editor.cursorWordRight", "ctrl+right alt+right alt+f", "下一个词"),
    .cursorLineStart = def(.prompt, "tui.editor.cursorLineStart", "ctrl+a", "行首"),
    .cursorLineEnd = def(.prompt, "tui.editor.cursorLineEnd", "ctrl+e", "行尾"),
    .visualStart = def(.prompt, "tui.editor.visualStart", "super+left alt+a", "屏幕行首"),
    .visualEnd = def(.prompt, "tui.editor.visualEnd", "super+right alt+e", "屏幕行尾"),
    .cursorDocStart = def(.prompt, "tui.editor.cursorDocStart", "home super+up", "输入开头"),
    .cursorDocEnd = def(.prompt, "tui.editor.cursorDocEnd", "end super+down", "输入末尾"),
    .selectAll = def(.prompt, "tui.editor.selectAll", "super+a", "全选"),
    .selectLeft = def(.prompt, "tui.editor.selectLeft", "shift+left", "向左选择"),
    .selectRight = def(.prompt, "tui.editor.selectRight", "shift+right shift+ctrl+f", "向右选择"),
    .selectAbove = def(.prompt, "tui.editor.selectUp", "shift+up", "向上选择"),
    .selectBelow = def(.prompt, "tui.editor.selectDown", "shift+down", "向下选择"),
    .selectWordLeft = def(.prompt, "tui.editor.selectWordLeft", "shift+ctrl+left shift+alt+left shift+alt+b", "向左选词"),
    .selectWordRight = def(.prompt, "tui.editor.selectWordRight", "shift+ctrl+right shift+alt+right shift+alt+f", "向右选词"),
    .selectLineStart = def(.prompt, "tui.editor.selectLineStart", "shift+ctrl+a", "选择到行首"),
    .selectLineEnd = def(.prompt, "tui.editor.selectLineEnd", "shift+ctrl+e", "选择到行尾"),
    .selectVisualStart = def(.prompt, "tui.editor.selectVisualStart", "shift+super+left shift+alt+a", "选择到屏幕行首"),
    .selectVisualEnd = def(.prompt, "tui.editor.selectVisualEnd", "shift+super+right shift+alt+e", "选择到屏幕行尾"),
    .selectDocStart = def(.prompt, "tui.editor.selectDocStart", "shift+home shift+super+up", "选择到开头"),
    .selectDocEnd = def(.prompt, "tui.editor.selectDocEnd", "shift+end shift+super+down", "选择到末尾"),
    .deleteCharBackward = def(.prompt, "tui.editor.deleteCharBackward", "backspace", "删除前一个字符"),
    .deleteCharForward = def(.prompt, "tui.editor.deleteCharForward", "delete ctrl+d", "删除后一个字符"),
    .deleteWordBackward = def(.prompt, "tui.editor.deleteWordBackward", "ctrl+w ctrl+backspace alt+backspace", "删除前一个词"),
    .deleteWordForward = def(.prompt, "tui.editor.deleteWordForward", "alt+d ctrl+delete alt+delete", "删除后一个词"),
    .deleteToLineStart = def(.prompt, "tui.editor.deleteToLineStart", "ctrl+u super+backspace", "删除到行首"),
    .deleteToLineEnd = def(.prompt, "tui.editor.deleteToLineEnd", "ctrl+k", "删除到行尾"),
    .deleteLine = def(.prompt, "tui.editor.deleteLine", "ctrl+shift+d", "删除整行"),
    .undo = def(.prompt, "tui.editor.undo", "ctrl+- super+z", "撤销编辑"),
    .redo = def(.prompt, "tui.editor.redo", "ctrl+. shift+ctrl+- shift+super+z", "恢复编辑"),
    .selectUp = def(.select, "tui.select.up", "up", "上一项"),
    .selectDown = def(.select, "tui.select.down", "down", "下一项"),
    .selectPageUp = def(.select, "tui.select.pageUp", "pageup", "向上滚动"),
    .selectPageDown = def(.select, "tui.select.pageDown", "pagedown", "向下滚动"),
    .selectTop = def(.select, "tui.select.top", "home", "第一项"),
    .selectBottom = def(.select, "tui.select.bottom", "end", "最后一项"),
    .selectConfirm = def(.select, "tui.select.confirm", "enter", "确认"),
    .selectCancel = def(.select, "tui.select.cancel", "escape", "返回"),
    .modalOpen = def(.modal, "app.modal.open", "right", "打开心跳详情"),
    .modalBack = def(.modal, "app.modal.back", "left", "返回心跳列表或关闭"),
    .treeFold = def(.tree, "app.tree.foldOrUp", "ctrl+left alt+left", "折叠分支或上移到分支起点"),
    .treeUnfold = def(.tree, "app.tree.unfoldOrDown", "ctrl+right alt+right", "展开分支或下移到下一分支"),
    .treeLabel = def(.tree, "app.tree.editLabel", "shift+l", "编辑历史标签"),
    .treeTime = def(.tree, "app.tree.toggleLabelTimestamp", "shift+t", "显示或隐藏标签时间"),
    .treeDefault = def(.tree, "app.tree.filter.default", "ctrl+d", "默认视图"),
    .treeNoTools = def(.tree, "app.tree.filter.noTools", "ctrl+t", "隐藏工具结果"),
    .treeUser = def(.tree, "app.tree.filter.userOnly", "ctrl+u", "只看用户输入"),
    .treeLabeled = def(.tree, "app.tree.filter.labeledOnly", "ctrl+l", "只看有标签的条目"),
    .treeAll = def(.tree, "app.tree.filter.all", "ctrl+a", "显示所有条目"),
    .treeNext = def(.tree, "app.tree.filter.cycleForward", "ctrl+o", "下一个过滤模式"),
    .treePrev = def(.tree, "app.tree.filter.cycleBackward", "shift+ctrl+o", "上一个过滤模式"),
    .agentsBack = def(.browser, "app.agents.back", "left", "返回上级"),
    .agentsOpen = def(.browser, "app.agents.open", "right", "展开或打开"),
    .agentsReply = def(.browser, "app.agents.reply", "space", "回复选中的会话或子任务"),
    .agentsWatch = def(.browser, "app.agents.watch", "ctrl+w", "只读旁观会话"),
    .agentsDelete = def(.browser, "app.agents.delete", "ctrl+x", "确认后归档根会话"),
    .agentsProgram = def(.browser, "app.agents.program", "ctrl+o", "查看发起子任务的代码"),
    .agentsFactory = def(.browser, "app.agents.factory", "ctrl+f", "筛选 Factory 运行"),
    .agentsSearchContent = def(.browser, "app.agents.searchContent", "ctrl+g", "切换消息全文搜索"),
    .agentsExpand = def(.browser, "app.agents.expand", "alt+right", "展开或折叠子任务"),
    .agentsRename = def(.browser, "app.agents.rename", "ctrl+r", "重命名"),
    .agentsNew = def(.browser, "app.agents.new", "ctrl+n", "新建"),
    .agentsArchive = def(.browser, "app.agents.archive", "ctrl+a", "归档或还原"),
    .agentsArchived = def(.browser, "app.agents.archived", "ctrl+l", "查看归档"),
    .copyLoginUrl = def(.login, "app.clipboard.copyLoginUrl", "c alt+c", "复制当前登录链接"),
    .sideClear = def(.side, "app.clear", "ctrl+c", "取消侧问或清空侧问草稿"),
};

pub const Action = std.meta.FieldEnum(@TypeOf(specs));
const names = std.meta.fieldNames(@TypeOf(specs));
const definitions = blk: {
    @setEvalBranchQuota(100000);
    var result: [names.len]Definition = undefined;
    for (names, 0..) |name, i| result[i] = @field(specs, name);
    break :blk result;
};

fn parseDefaults(comptime raw: S) []const Key {
    comptime {
        var result: []const Key = &.{};
        var tokens = std.mem.tokenizeScalar(u8, raw, ' ');
        while (tokens.next()) |token| result = result ++ [_]Key{Key.parse(token).?};
        return result;
    }
}
const initial = blk: {
    @setEvalBranchQuota(300000);
    var result: [names.len][]const Key = undefined;
    for (definitions, 0..) |d, i| result[i] = parseDefaults(d.defaults);
    break :blk result;
};

fn contains(keys: []const Key, k: Key) bool {
    for (keys) |other| if (other.same(k)) return true;
    return false;
}

pub const Bindings = struct {
    keys: [names.len][]const Key = initial,
    diagnostic: S = "",

    pub fn matches(b: *const Bindings, action: Action, event: Key) bool {
        return contains(b.keys[@backingInt(action)], event.normalized());
    }

    pub fn find(b: *const Bindings, scope: Scope, event: Key) ?Action {
        const k = event.normalized();
        for (definitions, 0..) |d, i| {
            // Left is a browser shortcut only at an empty prompt. The app
            // handles this before the editor gets a chance to move left.
            if (i == @backingInt(Action.@"resume")) continue;
            if (d.scope == scope and contains(b.keys[i], k)) return @fromBackingInt(@intCast(i));
        }
        return null;
    }

    pub fn label(b: *const Bindings, a: Allocator, action: Action) !S {
        var out = std.Io.Writer.Allocating.init(a);
        for (b.keys[@backingInt(action)], 0..) |k, i| {
            if (i != 0) try out.writer.writeAll(" / ");
            try k.display(&out.writer);
        }
        return if (out.written().len == 0) "—" else out.written();
    }

    /// Modal handlers use the native navigation vocabulary. Keep printable
    /// input and panel-specific controls intact, and retire displaced keys.
    pub fn panelKey(b: *const Bindings, k: Key, browser: bool) Key {
        if (browser) {
            if (b.find(.browser, k)) |action| return initial[@backingInt(action)][0];
        }
        if (b.find(.select, k)) |action| return initial[@backingInt(action)][0];
        if (standard.find(.select, k) != null or (browser and standard.find(.browser, k) != null)) return .{};
        return k;
    }

    /// Resolve the key labels in the compact, panel-specific footer. Read
    /// the original only once so swapping two bindings does not swap twice.
    pub fn hint(b: *const Bindings, a: Allocator, source: S, browser: bool) !S {
        const tokens = [_]struct { S, Action }{
            .{ "↑", .selectUp },
            .{ "↓", .selectDown },
            .{ "Enter", .selectConfirm },
            .{ "Esc", .selectCancel },
            .{ "Home", .selectTop },
            .{ "End", .selectBottom },
            .{ "Ctrl+B", .focusSubagents },
            .{ "Alt+→", .agentsExpand },
            .{ "←", .agentsBack },
            .{ "→", .agentsOpen },
            .{ "Space", .agentsReply },
            .{ "Ctrl+W", .agentsWatch },
            .{ "Ctrl+X", .agentsDelete },
            .{ "Ctrl+O", .agentsProgram },
            .{ "Ctrl+F", .agentsFactory },
            .{ "Ctrl+G", .agentsSearchContent },
            .{ "Ctrl+R", .agentsRename },
            .{ "Ctrl+N", .agentsNew },
            .{ "Ctrl+A", .agentsArchive },
            .{ "Ctrl+L", .agentsArchived },
        };
        var out = std.Io.Writer.Allocating.init(a);
        var rest = source;
        next: while (rest.len > 0) {
            for (tokens) |pair| {
                if (!browser and definitions[@backingInt(pair[1])].scope == .browser) continue;
                if (std.mem.startsWith(u8, rest, pair[0])) {
                    try out.writer.writeAll(try b.label(a, pair[1]));
                    rest = rest[pair[0].len..];
                    continue :next;
                }
            }
            try out.writer.writeByte(rest[0]);
            rest = rest[1..];
        }
        return out.written();
    }

    pub fn guide(b: *const Bindings, a: Allocator) !S {
        var out = std.Io.Writer.Allocating.init(a);
        if (b.diagnostic.len > 0) try out.writer.print("{s}\n", .{b.diagnostic});
        var section: ?Scope = null;
        for (definitions, 0..) |d, i| {
            if (b.keys[i].len == 0) continue;
            if (section != d.scope) {
                section = d.scope;
                try out.writer.writeAll(switch (d.scope) {
                    .prompt => "Prompt · /reload refreshes keybindings.json\n",
                    .select => "\nPanels\n",
                    .modal => "\nHeartbeats\n",
                    .tree => "\nConversation tree\n",
                    .browser => "\nSession browser\n",
                    .login => "\nProvider login\n",
                    .side => "\nPrivate side questions · /btw or /side\n",
                });
            }
            try out.writer.print("{s}   {s}  ·  {s}\n", .{ try b.label(a, @fromBackingInt(@intCast(i))), d.label, d.id });
        }
        try out.writer.writeAll("\n1–3 / v / Esc   审批、切换分栏、拒绝");
        return out.written();
    }
};

pub const standard: Bindings = .{};

const Overrides = struct {
    keys: [names.len]?[]const Key = @splat(null),
    diagnostic: S = "",

    fn apply(o: *Overrides, a: Allocator, raw: S) !void {
        const root = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
        if (root != .object) return error.ExpectedKeybindingObject;
        for (definitions, 0..) |d, i| {
            const alias = switch (@as(Action, @fromBackingInt(@intCast(i)))) {
                .sideClear => root.object.get("clear"),
                .pageUp => root.object.get("tui.editor.pageUp"),
                .pageDown => root.object.get("tui.editor.pageDown"),
                else => null,
            };
            const v = root.object.get(d.id) orelse root.object.get(names[i]) orelse alias orelse continue;
            const values: []const std.json.Value = if (v == .array) v.array.items else &.{v};
            var keys: std.ArrayList(Key) = .empty;
            for (values) |value| {
                const k = if (value == .string) Key.parse(value.string) else null;
                if (k == null) {
                    o.diagnostic = try a.print("Ignored invalid keybinding for {s}", .{d.id});
                    break;
                }
                if (!contains(keys.items, k.?)) try keys.append(a, k.?);
            } else o.keys[i] = keys.items;
        }
    }

    fn file(o: *Overrides, a: Allocator, io: std.Io, path: S) !void {
        const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        try o.apply(a, raw);
    }

    fn resolve(o: *const Overrides, a: Allocator) !Bindings {
        var b: Bindings = .{ .diagnostic = o.diagnostic };
        for (definitions, 0..) |d, i| {
            const keys = o.keys[i] orelse initial[i];
            var resolved: std.ArrayList(Key) = .empty;
            key: for (keys) |k| {
                for (o.keys, 0..) |maybe_claim, j| {
                    const claim = maybe_claim orelse continue;
                    if (i == j or d.scope != definitions[j].scope or !contains(claim, k)) continue;
                    if (o.keys[i] != null) {
                        if (j > i) continue;
                        b.diagnostic = try a.print("Key conflict: {s} takes precedence over {s}", .{ definitions[j].id, d.id });
                    } else if (contains(initial[j], k)) continue;
                    continue :key;
                }
                try resolved.append(a, k);
            }
            b.keys[i] = resolved.items;
        }
        return b;
    }
};

pub fn load(a: Allocator, io: std.Io, home: S, workspace: S) !Bindings {
    var o: Overrides = .{};
    try o.file(a, io, try std.fs.path.join(a, &.{ home, "keybindings.json" }));
    try o.file(a, io, try std.fs.path.join(a, &.{ workspace, ".pylon/keybindings.json" }));
    return o.resolve(a);
}

test "keybindings replace defaults, merge scopes, migrate aliases and feed the guide" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var overrides: Overrides = .{};
    try overrides.apply(a,
        \\{"newLine":"ctrl+y","app.tools.expand":["CTRL+SHIFT+J","shift+ctrl+j"],"expandTools":"ctrl+u","app.session.resume":"alt+s","selectCancel":"esc","tui.input.tab":[]}
    );
    try overrides.apply(a,
        \\{"newLine":"ctrl+o","tui.select.up":"ctrl+o","bad":false,"app.exit":[1]}
    );
    const b = try overrides.resolve(a);
    try std.testing.expectEqual(Action.expandTools, b.find(.prompt, .{ .ctrl = true, .shift = true, .name = "j" }).?);
    try std.testing.expectEqual(Action.newLine, b.find(.prompt, .{ .ctrl = true, .name = "o" }).?);
    try std.testing.expectEqual(Action.selectUp, b.find(.select, .{ .ctrl = true, .name = "o" }).?);
    try std.testing.expectEqual(Action.selectCancel, b.find(.select, .{ .name = "escape" }).?);
    try std.testing.expectEqual(Action.exit, b.find(.prompt, .{ .ctrl = true, .name = "c" }).?);
    try std.testing.expect(b.find(.prompt, .{ .name = "tab" }) == null);
    try std.testing.expect(b.find(.prompt, .{ .name = "linefeed" }) == null);
    try std.testing.expect(b.matches(.@"resume", .{ .name = "s", .meta = true }));
    try std.testing.expect(!b.matches(.@"resume", .{ .name = "left" }));
    try std.testing.expectEqualStrings("Ctrl+Shift+J", try b.label(a, .expandTools));
    const guide = try b.guide(a);
    try std.testing.expect(std.mem.find(u8, guide, "Ctrl+Shift+J") != null);
    try std.testing.expect(std.mem.find(u8, guide, "tui.input.tab") == null);
    try std.testing.expect(std.mem.find(u8, guide, "Ignored invalid keybinding") != null);
}

test "stash and external editor bindings are remappable without replacing queue navigation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Ctrl+S", try standard.label(a, .promptStash));
    try std.testing.expectEqualStrings("Ctrl+G", try standard.label(a, .externalEditor));
    var overrides: Overrides = .{};
    try overrides.apply(a,
        \\{"externalEditor":"ctrl+y","app.prompt.stash":"alt+s","app.session.resume":"ctrl+g"}
    );
    const b = try overrides.resolve(a);
    try std.testing.expectEqual(Action.externalEditor, b.find(.prompt, .{ .name = "y", .ctrl = true }).?);
    try std.testing.expectEqual(Action.promptStash, b.find(.prompt, .{ .name = "s", .meta = true }).?);
    try std.testing.expectEqual(Action.navigateOlder, b.find(.prompt, .{ .name = "up", .meta = true }).?);
    try std.testing.expect(!b.matches(.externalEditor, .{ .name = "g", .ctrl = true }));
    try std.testing.expect(std.mem.find(u8, try b.guide(a), "app.prompt.stash") != null);
}

test "keybindings remove displaced defaults and report explicit conflicts in the same scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var overrides: Overrides = .{};
    try overrides.apply(a,
        \\{"app.tools.expand":"ctrl+b","app.thinking.toggle":"ctrl+b"}
    );
    const b = try overrides.resolve(a);
    try std.testing.expectEqual(Action.expandTools, b.find(.prompt, .{ .ctrl = true, .name = "b" }).?);
    try std.testing.expect(!b.matches(.focusSubagents, .{ .ctrl = true, .name = "b" }));
    try std.testing.expect(!b.matches(.toggleThinking, .{ .ctrl = true, .name = "b" }));
    try std.testing.expect(std.mem.find(u8, b.diagnostic, "conflict") != null);
}
