//! Reconstruct the task inspector from each descendant's own journal. Archived
//! rows are display data. The scheduler never starts workers for these rows.
const std = @import("std");
const journal = @import("../../session/journal.zig");
const Runtime = @import("../../runtime.zig").Runtime;
const Session = @import("../../session/session.zig").Session;
const frames = @import("../../../core/protocol/frames.zig");
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

pub const max_activity_lines = 200;

pub fn resultPreview(text: []const u8) []const u8 {
    return journal.utf8Prefix(text, 2000);
}

/// Shared schema for live tree updates and journal lifecycle records.
pub const TreeNode = struct {
    id: []const u8,
    session_id: []const u8,
    parent_session_id: []const u8,
    name: []const u8,
    task: []const u8,
    status: []const u8,
    result: []const u8,
    duration: []const u8,
    duration_ms: ?i64 = null,
    ok: ?bool = null,
    tool_uses: ?u64 = null,
    board_posts: ?u64 = null,
    replied_since_task: ?bool = null,
    tokens: []const u8,
    progress_note: ?[]const u8 = null,
    progress_note_at_ms: ?i64 = null,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cache_read_tokens: u64 = 0,
    cache_creation_tokens: u64 = 0,
    billing: ?@import("../../../core/protocol/usage.zig").Billing = null,
    model: ?[]const u8 = null,
    updated_at_ms: ?i64 = null,
    logs: ?[]const []const u8 = null,
};

const Scan = struct {
    a: Allocator,
    tool_uses: u64 = 0,
    task: ?[]const u8 = null,
    result: []const u8 = "",
    status: []const u8 = "unknown",
    state: ?std.json.Parsed(TreeNode) = null,
    logs: std.ArrayList([]const u8) = .empty,
    err: ?anyerror = null,

    fn deinit(s: *Scan) void {
        if (s.task) |task| s.a.free(task);
        s.a.free(s.result);
        if (s.state) |state| state.deinit();
        for (s.logs.items) |line| s.a.free(line);
        s.logs.deinit(s.a);
    }

    fn visit(s: *Scan, _: u64, kind: journal.Kind, obj: std.json.ObjectMap) void {
        if (s.err == null) s.fold(kind, obj) catch |err| {
            s.err = err;
        };
    }

    fn fold(s: *Scan, kind: journal.Kind, obj: std.json.ObjectMap) !void {
        // A legacy response may include both text and a tool call. A task
        // still waiting on a tool at shutdown has no final answer yet.
        if (kind == .item) {
            const item = frames.getObjectField(obj, "item") orelse return;
            if (eq(u8, frames.getStringField(item, "type") orelse "", "function_call")) {
                s.tool_uses += 1;
                s.status = "unknown";
                s.a.free(s.result);
                s.result = "";
            }
            return;
        }
        if (kind != .event) return;
        const event = frames.getStringField(obj, "event") orelse return;
        const payload = frames.getObjectField(obj, "payload") orelse return;
        const text = frames.getStringField(payload, "text") orelse "";
        if (eq(u8, event, "rlm.task_state")) {
            const state = try std.json.parseFromValue(TreeNode, s.a, .{ .object = payload }, .{ .ignore_unknown_fields = true });
            if (s.state) |old| old.deinit();
            s.state = state;
        } else if (s.state == null and eq(u8, event, "user.message")) {
            if (s.task == null) s.task = try s.a.dupe(u8, text);
            s.status = "unknown";
            s.a.free(s.result);
            s.result = "";
        } else if (s.state == null and eq(u8, event, "llm.text_done")) {
            const answer = try s.a.dupe(u8, resultPreview(text));
            s.status = "done";
            s.a.free(s.result);
            s.result = answer;
        } else if (eq(u8, event, "error")) {
            s.status = "failed";
        } else if (eq(u8, event, "system.notice") and eq(u8, text, "Interrupted by user.")) {
            s.status = "killed";
        }
        if (try Session.activityLine(s.a, event, payload)) |line| {
            errdefer s.a.free(line);
            if (s.logs.items.len == max_activity_lines) s.a.free(s.logs.orderedRemove(0));
            try s.logs.append(s.a, line);
        }
    }
};

const Row = struct {
    created: i64,
    node: TreeNode,

    fn less(_: void, left: Row, right: Row) bool {
        if (left.created != right.created) return left.created < right.created;
        return std.mem.lessThan(u8, left.node.id, right.node.id);
    }
};

pub const SessionRow = @import("../../../core/protocol/events.zig").SessionChild;

const Envelope = struct {
    kind: journal.Kind,
    id: u64,
    parent: ?u64,
    ts_ms: i64,
    rest: []const u8,
};

fn scanUint(s: []const u8, pos: *usize) ?u64 {
    const start = pos.*;
    while (pos.* < s.len and std.ascii.isDigit(s[pos.*])) : (pos.* += 1) {}
    if (pos.* == start) return null;
    return std.fmt.parseInt(u64, s[start..pos.*], 10) catch null;
}

fn scanInt(s: []const u8, pos: *usize) ?i64 {
    const start = pos.*;
    if (pos.* < s.len and s[pos.*] == '-') pos.* += 1;
    const digits_start = pos.*;
    while (pos.* < s.len and std.ascii.isDigit(s[pos.*])) : (pos.* += 1) {}
    if (pos.* == digits_start) return null;
    return std.fmt.parseInt(i64, s[start..pos.*], 10) catch null;
}

fn quickEnvelope(line: []const u8) ?Envelope {
    if (line.len == 0 or line[line.len - 1] != '}') return null;
    const type_prefix = "{\"type\":\"";
    if (!std.mem.startsWith(u8, line, type_prefix)) return null;
    var pos: usize = type_prefix.len;
    const kind_start = pos;
    while (pos < line.len and line[pos] != '"') : (pos += 1) {
        if (line[pos] == '\\') return null;
    }
    if (pos >= line.len) return null;
    const kind = journal.Kind.parse(line[kind_start..pos]) orelse return null;
    const id_prefix = "\",\"id\":";
    if (!std.mem.startsWith(u8, line[pos..], id_prefix)) return null;
    pos += id_prefix.len;
    const id = scanUint(line, &pos) orelse return null;
    const parent_prefix = ",\"parent_id\":";
    if (!std.mem.startsWith(u8, line[pos..], parent_prefix)) return null;
    pos += parent_prefix.len;
    const parent: ?u64 = if (std.mem.startsWith(u8, line[pos..], "null")) blk: {
        pos += 4;
        break :blk null;
    } else scanUint(line, &pos) orelse return null;
    const ts_prefix = ",\"ts_ms\":";
    if (!std.mem.startsWith(u8, line[pos..], ts_prefix)) return null;
    pos += ts_prefix.len;
    const ts_ms = scanInt(line, &pos) orelse return null;
    if (pos >= line.len or (line[pos] != ',' and line[pos] != '}')) return null;
    return .{ .kind = kind, .id = id, .parent = parent, .ts_ms = ts_ms, .rest = line[pos..] };
}

fn quickEventName(rest: []const u8) ?[]const u8 {
    const prefix = ",\"event\":\"";
    if (!std.mem.startsWith(u8, rest, prefix)) return null;
    var pos: usize = prefix.len;
    const start = pos;
    while (pos < rest.len and rest[pos] != '"') : (pos += 1) {
        if (rest[pos] == '\\') return null;
    }
    if (pos >= rest.len) return null;
    return rest[start..pos];
}

/// Index the links and display metadata without repairing a torn journal tail.
/// Journal.pathSet and forEachIn then replay just the active branch.
pub fn readIndex(j: *journal.Journal) !journal.Loaded {
    const a = j.allocator;
    var file = try std.Io.Dir.cwd().openFile(j.io, j.path, .{});
    defer file.close(j.io);
    var buf: [64 * 1024]u8 = undefined;
    var fr = file.reader(j.io, &buf);
    var header = journal.readHeaderFrom(a, &fr.interface) catch |err| switch (err) {
        error.UnexpectedEndOfInput => return error.MissingHeader,
        else => return err,
    };
    errdefer header.deinit(a);
    var meta: journal.Meta = .{};
    errdefer meta.deinit(a);
    var line: std.Io.Writer.Allocating = .init(a);
    defer line.deinit();
    var line_arena = std.heap.ArenaAllocator.init(a);
    defer line_arena.deinit();
    var eof = false;
    while (!eof) {
        line.clearRetainingCapacity();
        eof = blk: {
            _ = fr.interface.streamDelimiter(&line.writer, '\n') catch |err| switch (err) {
                error.EndOfStream => break :blk true,
                else => return err,
            };
            fr.interface.toss(1);
            break :blk false;
        };
        const trimmed = std.mem.trim(u8, line.written(), " \r\t");
        if (trimmed.len == 0) continue;
        if (quickEnvelope(trimmed)) |env| {
            if (j.get(env.id) != null) continue;
            if (env.kind == .session_info or env.kind == .usage) {
                defer _ = line_arena.reset(.retain_capacity);
                const val = std.json.parseFromSliceLeaky(std.json.Value, line_arena.allocator(), trimmed, .{}) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => continue,
                };
                if (val != .object) continue;
                const obj = val.object;
                try j.add(.{ .kind = env.kind, .id = env.id, .parent = env.parent });
                meta.updated_at_ms = @max(meta.updated_at_ms, env.ts_ms);
                if (env.kind == .session_info) {
                    if (frames.getStringField(obj, "title")) |title| {
                        const copy = try a.dupe(u8, title);
                        if (meta.title) |old| a.free(old);
                        meta.title = copy;
                    }
                } else {
                    try meta.usage.replay(a, obj);
                }
            } else {
                try j.add(.{ .kind = env.kind, .id = env.id, .parent = env.parent });
                meta.updated_at_ms = @max(meta.updated_at_ms, env.ts_ms);
            }
            continue;
        }
        defer _ = line_arena.reset(.retain_capacity);
        const val = std.json.parseFromSliceLeaky(std.json.Value, line_arena.allocator(), trimmed, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        if (val != .object) continue;
        const obj = val.object;
        const kind = journal.Kind.parse(frames.getStringField(obj, "type") orelse "") orelse continue;
        const id = frames.getIntField(obj, "id") orelse continue;
        if (id < 0 or j.get(@intCast(id)) != null) continue;
        const parent = frames.getIntField(obj, "parent_id") orelse -1;
        try j.add(.{ .kind = kind, .id = @intCast(id), .parent = if (parent >= 0) @intCast(parent) else null });
        meta.updated_at_ms = @max(meta.updated_at_ms, frames.getIntField(obj, "ts_ms") orelse 0);
        if (kind == .session_info) {
            if (frames.getStringField(obj, "title")) |title| {
                const copy = try a.dupe(u8, title);
                if (meta.title) |old| a.free(old);
                meta.title = copy;
            }
        } else if (kind == .usage) {
            try meta.usage.replay(a, obj);
        }
    }
    j.exists = true;
    return .{ .header = header, .meta = meta };
}

const Selection = enum { all, legacy };

/// The tree stores only a short answer. Re-read the recorded terminal answer
/// on explicit collection without changing the child's residency.
pub fn savedAnswer(a: Allocator, owner: *Session, node: TreeNode) ![]const u8 {
    if (node.result.len < 1997 or !eq(u8, node.status, "done")) return node.result;
    const path = try owner.rt.store.childFile(owner.id, node.session_id);
    defer owner.allocator.free(path);
    var j = try journal.Journal.init(owner.allocator, owner.rt.io, path);
    defer j.deinit();
    var loaded = try readIndex(&j);
    defer loaded.header.deinit(owner.allocator);
    defer loaded.meta.deinit(owner.allocator);
    if (!eq(u8, loaded.header.id, node.session_id) or !eq(u8, loaded.header.parent_id orelse "", owner.id)) return error.InvalidChildJournal;
    var set = try j.pathSet(a);
    var scan = Scan{ .a = owner.allocator };
    defer scan.deinit();
    try j.forEachIn(&set, &scan, Scan.visit);
    if (scan.err) |err| return err;
    if (scan.state) |state| return a.dupe(u8, state.value.result);
    return node.result;
}

fn descendants(rt: *Runtime, a: Allocator, parent: []const u8, selection: Selection, rows: *std.ArrayList(Row)) !void {
    const io = rt.io;
    const path = try std.fmt.allocPrint(a, "{s}/session-artifacts/{s}/rlm", .{ rt.store.home_dir, parent });
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
        const id = entry.name[0 .. entry.name.len - ".jsonl".len];
        if (!frames.isValidSessionId(id)) continue;
        const file = try rt.store.childFile(parent, id);
        defer rt.allocator.free(file);
        var j = try journal.Journal.init(rt.allocator, io, file);
        defer j.deinit();
        var loaded = readIndex(&j) catch |err| switch (err) {
            error.MissingHeader => {
                std.log.warn("skipping child journal without a session header: {s}", .{file});
                continue;
            },
            else => return err,
        };
        defer loaded.header.deinit(rt.allocator);
        defer loaded.meta.deinit(rt.allocator);
        if (!eq(u8, loaded.header.id, id) or !eq(u8, loaded.header.parent_id orelse "", parent)) {
            std.log.warn("skipping child journal with mismatched header: {s}", .{file});
            continue;
        }
        var set = try j.pathSet(rt.allocator);
        defer set.deinit(rt.allocator);
        var scan = Scan{ .a = rt.allocator };
        defer scan.deinit();
        try j.forEachIn(&set, &scan, Scan.visit);
        if (scan.err) |err| return err;
        try descendants(rt, a, id, selection, rows);
        if (selection == .legacy and scan.state != null) continue;
        const usage = try loaded.meta.usage.snapshot(a);
        const tokens = usage.own.input_tokens + usage.own.output_tokens;
        const ms = @max(0, loaded.meta.updated_at_ms - loaded.header.created_at_ms);
        var duration: [32]u8 = undefined;
        var token_count: [32]u8 = undefined;
        var node = if (scan.state) |state| state.value else TreeNode{
            .id = id,
            .session_id = id,
            .parent_session_id = parent,
            .name = loaded.meta.title orelse id,
            .task = scan.task orelse "",
            .status = scan.status,
            .result = scan.result,
            .duration = try std.fmt.bufPrint(&duration, "{d}.{d}s", .{ @divTrunc(ms, 1000), @divTrunc(@mod(ms, 1000), 100) }),
            .tokens = "",
        };
        // Rebuild exact counts from usage entries even for journals whose
        // task rows only carried a rounded display label.
        node.tokens = try std.fmt.bufPrint(&token_count, "{d}.{d}k", .{ tokens / 1000, (tokens % 1000) / 100 });
        node.input_tokens = usage.own.input_tokens;
        node.output_tokens = usage.own.output_tokens;
        node.cache_read_tokens = usage.own.cache_read_tokens;
        node.cache_creation_tokens = usage.own.cache_creation_tokens;
        node.billing = usage;
        if (eq(u8, node.status, "queued") or eq(u8, node.status, "running")) {
            node.status = "killed";
            node.result = "Daemon stopped before the task finished.";
        }
        if (node.model) |model| node.model = try a.dupe(u8, model);
        if (node.tool_uses == null) node.tool_uses = scan.tool_uses;
        if (node.progress_note) |note| node.progress_note = try a.dupe(u8, note);
        if (node.updated_at_ms == null) node.updated_at_ms = @max(loaded.header.created_at_ms, loaded.meta.updated_at_ms);
        node.result = resultPreview(node.result);
        // Retain only the final row in the caller's arena. Discard intermediate
        // answers, lifecycle records and older log lines as the scan advances.
        inline for (@typeInfo(TreeNode).@"struct".field_names) |name| {
            if (@FieldType(TreeNode, name) == []const u8) @field(node, name) = try a.dupe(u8, @field(node, name));
        }
        const logs = try a.alloc([]const u8, scan.logs.items.len);
        for (logs, scan.logs.items) |*out, line| out.* = try a.dupe(u8, line);
        node.logs = logs;
        try rows.append(a, .{ .created = loaded.header.created_at_ms, .node = node });
    }
}

/// The caller owns the arena for this reconstruction.
pub fn loadNodes(rt: *Runtime, root_id: []const u8, arena: Allocator) ![]TreeNode {
    var rows: std.ArrayList(Row) = .empty;
    try descendants(rt, arena, root_id, .all, &rows);
    std.mem.sort(Row, rows.items, {}, Row.less);
    const nodes = try arena.alloc(TreeNode, rows.items.len);
    for (rows.items, nodes) |row, *out| out.* = row.node;
    return nodes;
}

const TaskSummary = struct {
    id: []const u8,
    session_id: []const u8,
    parent_session_id: []const u8,
    name: []const u8,
    status: []const u8,
    model: ?[]const u8 = null,
    updated_at_ms: ?i64 = null,
};

const SummaryRow = struct {
    created: i64,
    sort_id: []const u8,
    row: SessionRow,

    fn less(_: void, left: SummaryRow, right: SummaryRow) bool {
        if (left.created != right.created) return left.created < right.created;
        return std.mem.lessThan(u8, left.sort_id, right.sort_id);
    }
};

const SummaryScratch = struct {
    line_buf: std.Io.Writer.Allocating,
    line_arena: std.heap.ArenaAllocator,
    file_arena: std.heap.ArenaAllocator,

    fn init(a: Allocator) SummaryScratch {
        return .{
            .line_buf = .init(a),
            .line_arena = std.heap.ArenaAllocator.init(a),
            .file_arena = std.heap.ArenaAllocator.init(a),
        };
    }

    fn deinit(self: *SummaryScratch) void {
        self.line_buf.deinit();
        self.line_arena.deinit();
        self.file_arena.deinit();
    }
};

fn normalizeSummaryStatus(status: []const u8) []const u8 {
    return if (eq(u8, status, "queued") or eq(u8, status, "running")) "killed" else status;
}

fn loadSummaryFallback(rt: *Runtime, arena: Allocator, parent: []const u8, id: []const u8, file: []const u8) !SummaryRow {
    var j = try journal.Journal.init(rt.allocator, rt.io, file);
    defer j.deinit();
    var loaded = try readIndex(&j);
    defer loaded.header.deinit(rt.allocator);
    defer loaded.meta.deinit(rt.allocator);
    var set = try j.pathSet(rt.allocator);
    defer set.deinit(rt.allocator);
    var scan = Scan{ .a = rt.allocator };
    defer scan.deinit();
    try j.forEachIn(&set, &scan, Scan.visit);
    if (scan.err) |err| return err;
    const status_raw = if (scan.state) |st| st.value.status else scan.status;
    const status = normalizeSummaryStatus(status_raw);
    const name = if (scan.state) |st| st.value.name else (loaded.meta.title orelse id);
    const model = if (scan.state) |st| st.value.model else null;
    const sess_id = if (scan.state) |st| st.value.session_id else id;
    const parent_id = if (scan.state) |st| st.value.parent_session_id else parent;
    const sort_id = if (scan.state) |st| st.value.id else id;
    const updated_at_ms = (if (scan.state) |st| st.value.updated_at_ms else null) orelse @max(loaded.header.created_at_ms, loaded.meta.updated_at_ms);
    return .{
        .created = loaded.header.created_at_ms,
        .sort_id = try arena.dupe(u8, sort_id),
        .row = .{
            .session_id = try arena.dupe(u8, sess_id),
            .parent_session_id = try arena.dupe(u8, parent_id),
            .name = try arena.dupe(u8, name),
            .status = try arena.dupe(u8, status),
            .model = if (model) |m| try arena.dupe(u8, m) else null,
            .updated_at_ms = updated_at_ms,
        },
    };
}

fn descendantSummaries(rt: *Runtime, arena: Allocator, parent: []const u8, rows: *std.ArrayList(SummaryRow), scratch: *SummaryScratch) !void {
    const io = rt.io;
    const path = try std.fmt.allocPrint(arena, "{s}/session-artifacts/{s}/rlm", .{ rt.store.home_dir, parent });
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
        const id = entry.name[0 .. entry.name.len - ".jsonl".len];
        if (!frames.isValidSessionId(id)) continue;
        const file_path = try rt.store.childFile(parent, id);
        defer rt.allocator.free(file_path);

        var skip_file = false;
        var summary: SummaryRow = undefined;
        {
            defer _ = scratch.line_arena.reset(.retain_capacity);
            defer _ = scratch.file_arena.reset(.retain_capacity);
            var file = try std.Io.Dir.cwd().openFile(io, file_path, .{});
            defer file.close(io);
            var read_buf: [64 * 1024]u8 = undefined;
            var fr = file.reader(io, &read_buf);
            const header = journal.readHeaderFrom(scratch.line_arena.allocator(), &fr.interface) catch |err| switch (err) {
                error.UnexpectedEndOfInput => {
                    std.log.warn("skipping child journal without a session header: {s}", .{file_path});
                    continue;
                },
                else => return err,
            };
            if (!eq(u8, header.id, id) or !eq(u8, header.parent_id orelse "", parent)) {
                std.log.warn("skipping child journal with mismatched header: {s}", .{file_path});
                skip_file = true;
            }
            const created = header.created_at_ms;
            _ = scratch.line_arena.reset(.retain_capacity);
            if (skip_file) continue;

            var state: ?TaskSummary = null;
            var title: ?[]const u8 = null;
            var legacy_status: []const u8 = "unknown";
            var max_ts: i64 = 0;
            var last_id: ?u64 = null;
            var fallback = false;
            var eof = false;
            const fa = scratch.file_arena.allocator();

            while (!eof) {
                scratch.line_buf.clearRetainingCapacity();
                eof = blk: {
                    _ = fr.interface.streamDelimiter(&scratch.line_buf.writer, '\n') catch |err| switch (err) {
                        error.EndOfStream => break :blk true,
                        else => return err,
                    };
                    fr.interface.toss(1);
                    break :blk false;
                };
                const trimmed = std.mem.trim(u8, scratch.line_buf.written(), " \r\t");
                if (trimmed.len == 0) continue;
                if (quickEnvelope(trimmed)) |env| {
                    if (env.parent != last_id or (last_id != null and env.id <= last_id.?)) {
                        fallback = true;
                        break;
                    }
                    last_id = env.id;
                    max_ts = @max(max_ts, env.ts_ms);
                    switch (env.kind) {
                        .session_info => {
                            defer _ = scratch.line_arena.reset(.retain_capacity);
                            const parsed = std.json.parseFromSliceLeaky(struct { title: ?[]const u8 = null }, scratch.line_arena.allocator(), trimmed, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
                                error.OutOfMemory => return err,
                                else => continue,
                            };
                            if (parsed.title) |t| title = try fa.dupe(u8, t);
                        },
                        .event => {
                            const ev = quickEventName(env.rest) orelse {
                                fallback = true;
                                break;
                            };
                            if (eq(u8, ev, "rlm.task_state")) {
                                defer _ = scratch.line_arena.reset(.retain_capacity);
                                const parsed = std.json.parseFromSliceLeaky(struct { payload: TaskSummary }, scratch.line_arena.allocator(), trimmed, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
                                    error.OutOfMemory => return err,
                                    else => continue,
                                };
                                const p = parsed.payload;
                                state = .{
                                    .id = try fa.dupe(u8, p.id),
                                    .session_id = try fa.dupe(u8, p.session_id),
                                    .parent_session_id = try fa.dupe(u8, p.parent_session_id),
                                    .name = try fa.dupe(u8, p.name),
                                    .status = try fa.dupe(u8, p.status),
                                    .model = if (p.model) |m| try fa.dupe(u8, m) else null,
                                    .updated_at_ms = p.updated_at_ms,
                                };
                            } else if (state == null) {
                                if (eq(u8, ev, "user.message")) {
                                    legacy_status = "unknown";
                                } else if (eq(u8, ev, "llm.text_done")) {
                                    legacy_status = "done";
                                } else if (eq(u8, ev, "error")) {
                                    legacy_status = "failed";
                                } else if (eq(u8, ev, "system.notice") and std.mem.indexOf(u8, env.rest, "Interrupted by user.") != null) {
                                    defer _ = scratch.line_arena.reset(.retain_capacity);
                                    const parsed = std.json.parseFromSliceLeaky(struct {
                                        payload: ?struct { text: ?[]const u8 = null } = null,
                                    }, scratch.line_arena.allocator(), trimmed, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
                                        error.OutOfMemory => return err,
                                        else => continue,
                                    };
                                    if (parsed.payload) |pl| {
                                        if (pl.text) |t| if (eq(u8, t, "Interrupted by user.")) {
                                            legacy_status = "killed";
                                        };
                                    }
                                }
                            }
                        },
                        .item => if (state == null and std.mem.indexOf(u8, env.rest[0..@min(env.rest.len, 160)], "\"function_call\"") != null) {
                            defer _ = scratch.line_arena.reset(.retain_capacity);
                            const parsed = std.json.parseFromSliceLeaky(struct {
                                item: ?struct { type: ?[]const u8 = null } = null,
                            }, scratch.line_arena.allocator(), trimmed, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
                                error.OutOfMemory => return err,
                                else => continue,
                            };
                            if (parsed.item) |item| {
                                if (item.type) |t| if (eq(u8, t, "function_call")) {
                                    legacy_status = "unknown";
                                };
                            }
                        },
                        else => {},
                    }
                } else {
                    defer _ = scratch.line_arena.reset(.retain_capacity);
                    const val = std.json.parseFromSliceLeaky(std.json.Value, scratch.line_arena.allocator(), trimmed, .{}) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => continue,
                    };
                    if (val == .object) {
                        const obj = val.object;
                        if (journal.Kind.parse(frames.getStringField(obj, "type") orelse "") != null) {
                            if (frames.getIntField(obj, "id")) |raw_id| {
                                if (raw_id >= 0) {
                                    fallback = true;
                                    break;
                                }
                            }
                        }
                    }
                }
            }

            if (fallback) {
                summary = try loadSummaryFallback(rt, arena, parent, id, file_path);
            } else {
                const status_raw = if (state) |st| st.status else legacy_status;
                const status = normalizeSummaryStatus(status_raw);
                const name = if (state) |st| st.name else (title orelse id);
                const model = if (state) |st| st.model else null;
                const sess_id = if (state) |st| st.session_id else id;
                const parent_id = if (state) |st| st.parent_session_id else parent;
                const sort_id = if (state) |st| st.id else id;
                const updated_at_ms = (if (state) |st| st.updated_at_ms else null) orelse @max(created, max_ts);
                summary = .{
                    .created = created,
                    .sort_id = try arena.dupe(u8, sort_id),
                    .row = .{
                        .session_id = try arena.dupe(u8, sess_id),
                        .parent_session_id = try arena.dupe(u8, parent_id),
                        .name = try arena.dupe(u8, name),
                        .status = try arena.dupe(u8, status),
                        .model = if (model) |m| try arena.dupe(u8, m) else null,
                        .updated_at_ms = updated_at_ms,
                    },
                };
            }
        }
        try descendantSummaries(rt, arena, id, rows, scratch);
        try rows.append(arena, summary);
    }
}

/// Fast single-pass summary loader for the workspace session browser.
pub fn loadSessionRows(rt: *Runtime, root_id: []const u8, arena: Allocator) ![]SessionRow {
    var rows: std.ArrayList(SummaryRow) = .empty;
    var scratch = SummaryScratch.init(rt.allocator);
    defer scratch.deinit();
    try descendantSummaries(rt, arena, root_id, &rows, &scratch);
    std.mem.sort(SummaryRow, rows.items, {}, SummaryRow.less);
    const out = try arena.alloc(SessionRow, rows.items.len);
    for (rows.items, out) |entry, *dst| dst.* = entry.row;
    return out;
}

/// Old child journals have no persisted task handle. Their session ID identifies
/// the inspector row. All returned JSON, including activity lines, belongs to allocator.
pub fn legacyNodes(root: *Session, allocator: std.mem.Allocator) ![]std.json.Value {
    var rows: std.ArrayList(Row) = .empty;
    try descendants(root.rt, allocator, root.id, .legacy, &rows);
    std.mem.sort(Row, rows.items, {}, Row.less);
    const nodes = try allocator.alloc(std.json.Value, rows.items.len);
    for (rows.items, nodes) |row, *node| {
        const bytes = try std.json.Stringify.valueAlloc(allocator, row.node, .{ .emit_null_optional_fields = false });
        node.* = try std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{});
    }
    return nodes;
}

fn writeChildFile(io: std.Io, home: []const u8, parent: []const u8, id: []const u8, body: []const u8) !void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = try std.fmt.bufPrint(&path_buf, "{s}/session-artifacts/{s}/rlm", .{ home, parent });
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const file_path = try std.fmt.bufPrint(&file_buf, "{s}/{s}.jsonl", .{ dir_path, id });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = body });
}

test "loadSessionRows matches loadNodes across task_state, legacy, nested, empty, mismatched and fallback journals" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    var rt: Runtime = undefined;
    try @import("../../composition.zig").init(&rt, t.allocator, io, .{ .home_dir = home, .workspace = home, .python_script = "" }, .{ .base_url = "", .api_key = "", .model = "" });
    defer rt.deinit();

    const root = "root-sess";
    const c_state = "child-state";
    const c_done = "child-done";
    const c_tool = "child-tool";
    const c_killed = "child-killed";
    const c_failed = "child-failed";
    const c_branch = "child-branch";
    const c_grand = "child-grand";

    const big: [1024]u8 = @splat('x');
    // 1. Canonical rlm.task_state child with large unrelated lines and running -> killed coercion.
    try writeChildFile(io, home, root, c_state, try std.fmt.allocPrint(a,
        \\{{"type":"session","id":"{s}","created_at_ms":100,"workspace":"{s}","parent_id":"{s}","rlm_depth":1}}
        \\{{"type":"event","id":1,"parent_id":null,"ts_ms":101,"event":"user.message","payload":{{"text":"do work"}}}}
        \\{{"type":"event","id":2,"parent_id":1,"ts_ms":102,"event":"ptc.exec_end","payload":{{"stdout":"{s}"}}}}
        \\{{"type":"item","id":3,"parent_id":2,"ts_ms":103,"item":{{"type":"function_call_output","output":"{s}"}}}}
        \\{{"type":"event","id":4,"parent_id":3,"ts_ms":104,"event":"rlm.task_state","payload":{{"id":"rlm-1","session_id":"{s}","parent_session_id":"{s}","name":"worker","task":"do work","status":"running","result":"","duration":"1.0s","tokens":"0.1k","model":"gpt-x","updated_at_ms":999}}}}
        \\
    , .{ c_state, home, root, big, big, c_state, root }));

    // 2. Legacy done with session_info title.
    try writeChildFile(io, home, root, c_done, try std.fmt.allocPrint(a,
        \\{{"type":"session","id":"{s}","created_at_ms":200,"workspace":"{s}","parent_id":"{s}","rlm_depth":1}}
        \\{{"type":"session_info","id":1,"parent_id":null,"ts_ms":201,"title":"legacy-title"}}
        \\{{"type":"event","id":2,"parent_id":1,"ts_ms":205,"event":"llm.text_done","payload":{{"text":"done"}}}}
        \\
    , .{ c_done, home, root }));

    // 3. Legacy trailing function_call -> unknown.
    try writeChildFile(io, home, root, c_tool, try std.fmt.allocPrint(a,
        \\{{"type":"session","id":"{s}","created_at_ms":300,"workspace":"{s}","parent_id":"{s}","rlm_depth":1}}
        \\{{"type":"event","id":1,"parent_id":null,"ts_ms":301,"event":"llm.text_done","payload":{{"text":"ok"}}}}
        \\{{"type":"item","id":2,"parent_id":1,"ts_ms":302,"item":{{"type":"function_call","name":"python_repl"}}}}
        \\
    , .{ c_tool, home, root }));

    // 4. Legacy interrupted -> killed.
    try writeChildFile(io, home, root, c_killed, try std.fmt.allocPrint(a,
        \\{{"type":"session","id":"{s}","created_at_ms":400,"workspace":"{s}","parent_id":"{s}","rlm_depth":1}}
        \\{{"type":"event","id":1,"parent_id":null,"ts_ms":405,"event":"system.notice","payload":{{"text":"Interrupted by user."}}}}
        \\
    , .{ c_killed, home, root }));

    // 5. Legacy error -> failed.
    try writeChildFile(io, home, root, c_failed, try std.fmt.allocPrint(a,
        \\{{"type":"session","id":"{s}","created_at_ms":500,"workspace":"{s}","parent_id":"{s}","rlm_depth":1}}
        \\{{"type":"event","id":1,"parent_id":null,"ts_ms":505,"event":"error","payload":{{"message":"boom"}}}}
        \\
    , .{ c_failed, home, root }));

    // 6. Branched + non-canonical formatted journal triggering fallback.
    try writeChildFile(io, home, root, c_branch, try std.fmt.allocPrint(a,
        \\{{"type":"session","id":"{s}","created_at_ms":600,"workspace":"{s}","parent_id":"{s}","rlm_depth":1}}
        \\{{"ts_ms":601,"type":"event","id":1,"parent_id":null,"event":"error","payload":{{"message":"dead branch"}}}}
        \\{{"type":"event","id":2,"parent_id":null,"ts_ms":602,"event":"llm.text_done","payload":{{"text":"active branch"}}}}
        \\
    , .{ c_branch, home, root }));

    // 7. Nested descendant under c_state.
    try writeChildFile(io, home, c_state, c_grand, try std.fmt.allocPrint(a,
        \\{{"type":"session","id":"{s}","created_at_ms":150,"workspace":"{s}","parent_id":"{s}","rlm_depth":2}}
        \\{{"type":"event","id":1,"parent_id":null,"ts_ms":155,"event":"llm.text_done","payload":{{"text":"nested"}}}}
        \\
    , .{ c_grand, home, c_state }));

    // 8. Empty file and mismatched header should both be skipped cleanly.
    try writeChildFile(io, home, root, "never-started", "");
    try writeChildFile(io, home, root, "wrong-parent", try std.fmt.allocPrint(a,
        \\{{"type":"session","id":"wrong-parent","created_at_ms":700,"workspace":"{s}","parent_id":"other-root","rlm_depth":1}}
        \\
    , .{home}));

    const full = try loadNodes(&rt, root, a);
    const fast = try loadSessionRows(&rt, root, a);
    try t.expectEqual(full.len, fast.len);
    try t.expectEqual(@as(usize, 7), fast.len);
    for (full, fast) |expected, actual| {
        try t.expectEqualStrings(expected.session_id, actual.session_id);
        try t.expectEqualStrings(expected.parent_session_id, actual.parent_session_id);
        try t.expectEqualStrings(expected.name, actual.name);
        try t.expectEqualStrings(expected.status, actual.status);
        try t.expectEqualStrings(expected.model orelse "", actual.model orelse "");
        try t.expectEqual(expected.updated_at_ms, actual.updated_at_ms);
    }
    try t.expectEqualStrings("killed", fast[0].status);
    try t.expectEqualStrings("gpt-x", fast[0].model.?);
    try t.expectEqual(@as(?i64, 999), fast[0].updated_at_ms);
    try t.expectEqualStrings("legacy-title", fast[2].name);
    try t.expectEqualStrings("done", fast[2].status);
    try t.expectEqualStrings("unknown", fast[3].status);
    try t.expectEqualStrings("killed", fast[4].status);
    try t.expectEqualStrings("failed", fast[5].status);
    try t.expectEqualStrings("done", fast[6].status);
}
