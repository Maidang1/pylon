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

/// Index the links and display metadata without repairing a torn journal tail.
/// Journal.pathSet and forEachIn then replay just the active branch.
pub fn readIndex(j: *journal.Journal) !journal.Loaded {
    const a = j.allocator;
    var header = journal.readHeader(a, j.io, j.path) catch |err| switch (err) {
        error.UnexpectedEndOfInput => return error.MissingHeader,
        else => return err,
    };
    errdefer header.deinit(a);
    var meta: journal.Meta = .{};
    errdefer meta.deinit(a);
    var file = try std.Io.Dir.cwd().openFile(j.io, j.path, .{});
    defer file.close(j.io);
    var buf: [16 * 1024]u8 = undefined;
    var fr = file.reader(j.io, &buf);
    var line: std.Io.Writer.Allocating = .init(a);
    defer line.deinit();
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
        const parsed = std.json.parseFromSlice(std.json.Value, a, line.written(), .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const obj = parsed.value.object;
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
