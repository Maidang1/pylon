//! Turns, undo and redo (docs/persistence-design.md §7). A turn entry marks
//! the state before each user turn (shadow git commit + kernel snapshot);
//! undo and redo only append an entry that moves the leaf, then restore
//! files and the kernel snapshot to match.
const std = @import("std");
const frames = @import("../../core/protocol/frames.zig");
const journal_mod = @import("journal.zig");
const fs = @import("../../core/fs.zig");
const Session = @import("session.zig").Session;

const Allocator = std.mem.Allocator;

extern "c" fn link(old: [*:0]const u8, new: [*:0]const u8) c_int;

/// Kernel snapshots kept for this many turns on the current path.
const KEEP_KERNEL_TURNS = 20;
/// Shadow git refs kept for this many turns on the current path.
const KEEP_FILE_TURNS = 50;

// ----------------------------------------------------------------- turns

/// Records the state before a user turn: shadow git commit, a hard link of
/// the latest kernel snapshot, and a `turn` entry. Root sessions only.
pub fn beginTurn(s: *Session, op: []const u8, text: []const u8) ?u64 {
    if (s.parent != null or s.rt.paths.temporary_state != null) return null;
    const a = s.allocator;
    s.executed_code = false;
    s.kernel.waitSnapshot();
    s.recordFirstPrompt(text);

    const trimmed = std.mem.trim(u8, text, " \r\n\t");
    const first_line = trimmed[0 .. std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len];
    const label = journal_mod.utf8Prefix(first_line, 80);

    const id = s.reserveId();
    const sha = s.workspace.shadow.snapshot(s.id, id, &s.git_last) catch |err| blk: {
        std.log.warn("file snapshot failed for {s}: {s}", .{ s.id, @errorName(err) });
        break :blk null;
    };
    if (sha == null) {
        if (s.workspace.shadow.takeDisabledNotice()) |why| s.emitEvent(.{ .@"system.notice" = .{ .text = why } }, false);
    }
    const has_kernel = linkKernelState(s, id);

    var node: journal_mod.Node = .{ .id = id, .kind = .turn, .sha = sha, .flag = has_kernel };
    var o = frames.JsonObject.init(a) catch {
        node.deinit(a);
        return null;
    };
    defer o.deinit();
    const extra = blk: {
        o.str("op", op) catch break :blk null;
        o.str("label", label) catch break :blk null;
        o.optStr("files", sha) catch break :blk null;
        o.boolean("kernel", has_kernel) catch break :blk null;
        break :blk o.finish() catch null;
    } orelse {
        node.deinit(a);
        return null;
    };
    defer a.free(extra);
    node.label = a.dupe(u8, label) catch null;
    _ = s.appendEntry(node, extra, .leaf) catch |err| {
        s.emitError("Turn checkpoint failed: {s}", .{@errorName(err)});
        return null;
    };
    pruneSnapshots(s);
    if (sha == null) return null;
    s.event_log.mutex.lockUncancelable(s.rt.io);
    defer s.event_log.mutex.unlock(s.rt.io);
    s.turn_writes = .{};
    return id;
}

pub fn endTurn(s: *Session, turn: ?u64) void {
    const id = turn orelse return;
    recordEnd(s, id) catch |err| s.emitError("File checkpoint at turn end failed: {s}", .{@errorName(err)});
}

fn recordEnd(s: *Session, id: u64) !void {
    const a = s.allocator;
    var before: []const u8 = undefined;
    var writes = blk: {
        s.event_log.mutex.lockUncancelable(s.rt.io);
        defer s.event_log.mutex.unlock(s.rt.io);
        const owned = s.turn_writes orelse @import("shadow_git.zig").TurnWrites{};
        before = s.event_log.journal.get(id).?.sha.?;
        s.turn_writes = null;
        break :blk owned;
    };
    defer writes.deinit(a);
    if (!s.executed_code and writes.paths.count() == 0) {
        a.free(try s.workspace.shadow.saveTransition(s.id, id, before, before));
        return;
    }
    try s.workspace.shadow.saveTurnWrites(s.id, id, before, &writes);
}

pub fn recordWrite(s: *Session, path: []const u8, before: @import("shadow_git.zig").BlobId, after: @import("shadow_git.zig").BlobId) void {
    const root = s.root();
    root.event_log.mutex.lockUncancelable(root.rt.io);
    defer root.event_log.mutex.unlock(root.rt.io);
    if (root.turn_writes) |*writes| writes.record(root.allocator, path, before, after) catch {
        // A gap would break the chain of evidence. Keep the full endpoint only.
        writes.deinit(root.allocator);
        root.turn_writes = null;
    };
}

/// `{"leaf":…,"redo_available":…,"items":[…]}`: turns on the current path,
/// newest first (for `/rewind`).
pub fn turnsJson(s: *Session) ![]u8 {
    const a = s.allocator;
    var refs = s.workspace.shadow.refIds(s.id, true) catch journal_mod.IdSet.empty;
    defer refs.deinit(a);
    s.event_log.mutex.lockUncancelable(s.rt.io);
    defer s.event_log.mutex.unlock(s.rt.io);
    const turns = try s.event_log.journal.pathTurns(a);
    defer a.free(turns);

    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("{\"leaf\":");
    if (s.event_log.journal.leaf()) |l| try w.print("{d}", .{l}) else try w.writeAll("null");
    try w.print(",\"redo_available\":{s},\"items\":[", .{if (s.event_log.journal.redoTarget() != null) "true" else "false"});
    for (turns, 0..) |id, i| {
        const n = s.event_log.journal.get(id) orelse continue;
        if (i > 0) try w.writeByte(',');
        var o = try frames.JsonObject.init(a);
        defer o.deinit();
        try o.int("id", @intCast(id));
        try o.str("label", n.label orelse "");
        try o.boolean("has_files", n.sha != null and refs.contains(id));
        try o.boolean("has_kernel", n.flag and hasKernelSnapshot(s, id));
        const obj = try o.finish();
        defer a.free(obj);
        try w.writeAll(obj);
    }
    try w.writeAll("]}");
    return aw.toOwnedSlice();
}

// ------------------------------------------------------------ undo / redo

/// Thread entry for `session.undo`; the caller holds `s.tryBegin()`.
/// `turn_id` null undoes the newest turn on the path.
pub fn undoThread(s: *Session, turn_id: ?u64, restore_files: bool, include_unattributed: bool) void {
    defer s.end();
    undo(s, turn_id, restore_files, include_unattributed) catch |err| switch (err) {
        error.WorkspaceEditConflict => s.emitError("Undo stopped: a file changed after the agent turn. Keep your edit and use /rewind with file restore off, or resolve the change first.", .{}),
        else => s.emitError("Undo failed: {s}", .{@errorName(err)}),
    };
}

/// Thread entry for `session.redo`; the caller holds `s.tryBegin()`.
pub fn redoThread(s: *Session) void {
    defer s.end();
    redo(s) catch |err| switch (err) {
        error.WorkspaceEditConflict => s.emitEvent(.{ .@"error" = .{ .message = journal_mod.redo_conflict_message } }, false),
        else => s.emitError("Redo failed: {s}", .{@errorName(err)}),
    };
}

const TurnInfo = struct {
    id: u64,
    parent: ?u64,
    has_kernel: bool,
    label: []u8,

    fn deinit(self: *TurnInfo, a: Allocator) void {
        a.free(self.label);
    }
};

fn turnInfo(a: Allocator, n: *const journal_mod.Node) !TurnInfo {
    return .{ .id = n.id, .parent = n.parent, .has_kernel = n.flag, .label = try a.dupe(u8, n.label orelse "") };
}

fn undo(s: *Session, turn_id: ?u64, restore_files: bool, include_unattributed: bool) !void {
    const a = s.allocator;
    var target: TurnInfo = undefined;
    var from_leaf: ?u64 = undefined;
    const found = blk: {
        s.event_log.mutex.lockUncancelable(s.rt.io);
        defer s.event_log.mutex.unlock(s.rt.io);
        const n = s.event_log.journal.turnOnPath(turn_id) orelse break :blk false;
        target = try turnInfo(a, n);
        from_leaf = s.event_log.journal.leaf();
        break :blk true;
    };
    if (!found) return s.emitEvent(.{ .@"system.notice" = .{ .text = "Nothing to undo." } }, false);
    defer target.deinit(a);
    // 1. Save the current state so the undo can be redone.
    s.kernel.waitSnapshot();
    var kernel_saved = true;
    if (s.kernel.isDirty()) s.kernel.snapshotNow() catch |err| {
        std.log.warn("kernel snapshot before undo failed for {s}: {s}", .{ s.id, @errorName(err) });
        kernel_saved = false;
    };
    const u = s.reserveId();
    const files_from = s.workspace.shadow.snapshot(s.id, u, &s.git_last) catch |err| blk: {
        std.log.warn("file snapshot before undo failed for {s}: {s}", .{ s.id, @errorName(err) });
        break :blk null;
    };
    defer if (files_from) |f| a.free(f);
    var files_to: ?[]u8 = null;
    defer if (files_to) |f| a.free(f);
    if (restore_files and files_from != null) {
        const turns = blk: {
            s.event_log.mutex.lockUncancelable(s.rt.io);
            defer s.event_log.mutex.unlock(s.rt.io);
            break :blk try s.event_log.journal.pathTurns(a);
        };
        defer a.free(turns);
        var current = try a.dupe(u8, files_from.?);
        defer a.free(current);
        for (turns) |id| {
            const tree = try s.workspace.shadow.reverseTurn(s.id, id, current, include_unattributed) orelse break;
            a.free(current);
            current = tree;
            if (id == target.id) {
                files_to = try s.workspace.shadow.saveTransition(s.id, u, files_from.?, current);
                break;
            }
        }
    }
    if (files_to) |to| try s.workspace.shadow.checkRestore(s.id, to, files_from.?);
    if (kernel_saved) _ = linkKernelState(s, u);

    // 2. Intent, then the entry that commits the undo.
    try writePending(s.allocator, s.rt.io, s.artifact_dir, u, "undo", .{});
    const target_has_kernel = target.has_kernel and hasKernelSnapshot(s, target.id);
    const kernel_note = if (target_has_kernel)
        "The Python kernel restarts on the next run with the variables it had when that turn started."
    else
        "No Python kernel snapshot was available for that turn, so the Python kernel starts empty on the next run.";
    const redo_kernel_note = if (kernel_saved)
        ""
    else
        " The current Python kernel state could not be saved for redo.";
    var mcp_effects: std.ArrayList(McpSideEffect) = .empty;
    defer {
        for (mcp_effects.items) |*se| se.deinit(a);
        mcp_effects.deinit(a);
    }
    try collectUndoneMcpSideEffects(s, from_leaf, target.parent, &mcp_effects);
    const mcp_note = try formatMcpSideEffectsNote(a, mcp_effects.items);
    defer a.free(mcp_note);
    const files_notice = if (!restore_files) "Workspace files were left as they are." else if (files_to == null) "Workspace files could not be restored." else if (include_unattributed) "File undo included the complete selected turn snapshots." else "File undo was limited to recorded agent writes. Unattributed changes were kept.";
    const notice = try std.fmt.allocPrint(a, "[pylon] The user undid the conversation back to before turn #{d} (\"{s}\"). {s} {s}{s} External side effects (network requests, writes outside the workspace) were not undone.{s}", .{ target.id, target.label, files_notice, kernel_note, redo_kernel_note, mcp_note });
    defer a.free(notice);
    {
        var o = try frames.JsonObject.init(a);
        defer o.deinit();
        try o.int("target", @intCast(target.id));
        if (from_leaf) |l| try o.int("from_leaf", @intCast(l)) else try o.raw("from_leaf", "null");
        try o.optStr("files_from", files_from);
        try o.optStr("files_to", files_to);
        try o.boolean("restore_files", restore_files and files_to != null);
        try o.str("notice", notice);
        const extra = try o.finish();
        defer a.free(extra);
        const sha_dup: ?[]u8 = if (files_from) |f| try a.dupe(u8, f) else null;
        _ = try s.appendEntry(.{
            .id = u,
            .kind = .undo,
            .target = target.id,
            .from_leaf = from_leaf,
            .sha = sha_dup,
            .files_to = if (files_to) |f| try a.dupe(u8, f) else null,
            .flag = restore_files and files_to != null,
        }, extra, .{ .at = target.parent });
    }

    // 3. Make files and the kernel match the new leaf.
    var res = apply(s, files_to, files_from, restore_files, if (target_has_kernel) target.id else null);
    res.mcp_side_effects = mcp_effects.items;
    defer res.deinit(a);
    // Keep the intent when the restore did not fully apply so restart can
    // finish it instead of leaving files and conversation permanently split.
    if (!res.files_failed and !(target_has_kernel and !res.has_kernel)) deletePending(s);
    finish(s, "undo", u, target.id, &res);
}

fn redo(s: *Session) !void {
    const a = s.allocator;
    var undo_id: u64 = undefined;
    var turn_id: u64 = undefined;
    var from_leaf: ?u64 = undefined;
    var undo_files: ?[]u8 = null;
    var turn_files: ?[]u8 = null;
    var restore_files: bool = undefined;
    defer if (undo_files) |f| a.free(f);
    defer if (turn_files) |f| a.free(f);
    const found = blk: {
        s.event_log.mutex.lockUncancelable(s.rt.io);
        defer s.event_log.mutex.unlock(s.rt.io);
        const u = s.event_log.journal.redoTarget() orelse break :blk false;
        const t = s.event_log.journal.get(u.target) orelse return error.CorruptSessionFile;
        undo_id = u.id;
        turn_id = t.id;
        from_leaf = u.from_leaf;
        restore_files = u.flag;
        if (u.sha) |f| undo_files = try a.dupe(u8, f);
        if (u.files_to orelse t.sha) |f| turn_files = try a.dupe(u8, f);
        break :blk true;
    };
    if (!found) return s.emitEvent(.{ .@"system.notice" = .{ .text = "Nothing to redo." } }, false);
    const back_to = from_leaf orelse return error.CorruptSessionFile;

    const r = s.reserveId();
    // The mirror image of undo: `turn_files` is the state the undo left behind,
    // `undo_files` is where the redo has to go, and the live tree carries edits
    // made after the undo. Only the merged tree keeps those edits, so it (not
    // `undo_files`) is what gets restored.
    var files_to: ?[]u8 = null;
    defer if (files_to) |f| a.free(f);
    var files_from: ?[]u8 = null;
    defer if (files_from) |f| a.free(f);
    if (restore_files and turn_files != null and undo_files != null) {
        if (try s.workspace.shadow.captureTree(s.id)) |current| {
            files_from = current;
            files_to = try s.workspace.shadow.mergeTransition(s.id, turn_files.?, current, undo_files.?);
        }
    }
    if (files_to) |to| try s.workspace.shadow.checkRestore(s.id, to, files_from.?);
    try writePending(s.allocator, s.rt.io, s.artifact_dir, r, "redo", .{ .from = files_from, .to = files_to });
    const undo_has_kernel = hasKernelSnapshot(s, undo_id);
    const kernel_note = if (undo_has_kernel)
        "The Python kernel restarts on the next run with the variables it had at the undo."
    else
        "No Python kernel snapshot was available at the undo, so the Python kernel starts empty on the next run.";
    const notice = try std.fmt.allocPrint(a, "[pylon] The user redid the undone turn #{d}: the conversation is back where it was before the undo. Workspace files {s}. {s}", .{ turn_id, if (!restore_files) "were left as they are" else if (files_to != null) "were restored for the redone turn, preserving edits made after the undo" else "could not be restored", kernel_note });
    defer a.free(notice);
    {
        var o = try frames.JsonObject.init(a);
        defer o.deinit();
        try o.int("undo", @intCast(undo_id));
        try o.str("notice", notice);
        const extra = try o.finish();
        defer a.free(extra);
        _ = try s.appendEntry(.{ .id = r, .kind = .redo, .target = undo_id }, extra, .{ .at = back_to });
    }

    var res = apply(s, files_to, files_from, restore_files, if (undo_has_kernel) undo_id else null);
    defer res.deinit(a);
    if (!res.files_failed and !(undo_has_kernel and !res.has_kernel)) deletePending(s);
    finish(s, "redo", r, turn_id, &res);
}

const McpSideEffect = struct {
    server: []const u8,
    tool: []const u8,
    ts_ms: i64,

    fn deinit(self: *const McpSideEffect, a: Allocator) void {
        a.free(self.server);
        a.free(self.tool);
    }
};

const Applied = struct {
    files: ?@import("shadow_git.zig").Restored = null,
    files_note: ?[]const u8 = null,
    files_failed: bool = false,
    has_kernel: bool = false,
    mcp_side_effects: []const McpSideEffect = &.{},

    fn deinit(self: *Applied, a: Allocator) void {
        if (self.files) |*f| f.deinit(a);
    }
};

fn collectUndoneMcpSideEffects(
    s: *Session,
    from_leaf: ?u64,
    stop_at: ?u64,
    out: *std.ArrayList(McpSideEffect),
) !void {
    const a = s.allocator;
    var undone: journal_mod.IdSet = .empty;
    defer undone.deinit(a);
    s.event_log.mutex.lockUncancelable(s.rt.io);
    defer s.event_log.mutex.unlock(s.rt.io);
    var cur = from_leaf;
    var guard: usize = 0;
    while (cur) |id| : (guard += 1) {
        if (stop_at != null and id == stop_at.?) break;
        if (guard > s.event_log.journal.nodes.items.len) break;
        try undone.put(a, id, {});
        const n = s.event_log.journal.get(id) orelse break;
        cur = n.parent;
    }
    if (undone.count() == 0) return;
    const Ctx = struct {
        a: Allocator,
        out: *std.ArrayList(McpSideEffect),
        fn onEntry(ctx: *@This(), _: u64, kind: journal_mod.Kind, obj: std.json.ObjectMap) void {
            if (kind != .event) return;
            const ev = frames.getStringField(obj, "event") orelse return;
            if (!std.mem.eql(u8, ev, "mcp.call_end")) return;
            const payload = frames.getObjectField(obj, "payload") orelse return;
            const read_only = frames.getBoolField(payload, "read_only") orelse true;
            if (read_only) return;
            const server = frames.getStringField(payload, "server") orelse return;
            const tool = frames.getStringField(payload, "tool") orelse return;
            const ts_ms = frames.getIntField(payload, "ts_ms") orelse frames.getIntField(obj, "ts_ms") orelse 0;
            const s_dup = ctx.a.dupe(u8, server) catch return;
            const t_dup = ctx.a.dupe(u8, tool) catch {
                ctx.a.free(s_dup);
                return;
            };
            ctx.out.append(ctx.a, .{ .server = s_dup, .tool = t_dup, .ts_ms = ts_ms }) catch {
                ctx.a.free(s_dup);
                ctx.a.free(t_dup);
            };
        }
    };
    var ctx: Ctx = .{ .a = a, .out = out };
    try s.event_log.journal.forEachIn(&undone, &ctx, Ctx.onEntry);
}

fn formatMcpSideEffectsNote(a: Allocator, items: []const McpSideEffect) ![]u8 {
    if (items.len == 0) return try a.dupe(u8, "");
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll(" Non-read-only MCP calls executed during the undone turns were NOT rolled back: ");
    for (items, 0..) |se, i| {
        if (i > 0) try w.writeAll(", ");
        try w.print("{s}.{s} (ts_ms={d})", .{ se.server, se.tool, se.ts_ms });
    }
    try w.writeByte('.');
    return aw.toOwnedSlice();
}

/// Restores files (`files_from` → `files_to`) and the kernel snapshot of
/// entry `kernel_src`. Idempotent: crash recovery runs it again.
fn apply(s: *Session, files_to: ?[]const u8, files_from: ?[]const u8, restore_files: bool, kernel_src: ?u64) Applied {
    var res: Applied = .{};
    if (!restore_files) {
        res.files_note = "files were left as they are";
    } else if (files_to != null and files_from != null) {
        res.files = s.workspace.shadow.restore(s.id, files_to.?, files_from.?) catch |err| blk: {
            std.log.warn("file restore failed for {s}: {s}", .{ s.id, @errorName(err) });
            res.files_note = "file restore failed";
            res.files_failed = true;
            break :blk null;
        };
    } else {
        res.files_note = s.workspace.shadow.unavailableReason() orelse "workspace files kept: a required turn snapshot is missing";
    }
    s.kernel.stopDiscard();
    res.has_kernel = setKernelState(s, kernel_src);
    return res;
}

fn finish(s: *Session, op: []const u8, entry_id: u64, turn_id: u64, res: *const Applied) void {
    s.rebuildContext() catch |err| std.log.warn("context rebuild failed for {s}: {s}", .{ s.id, @errorName(err) });
    if (res.files_failed) {
        if (journal_mod.messageItem(
            s.allocator,
            "developer",
            "[pylon] Note: restoring workspace files failed during the last undo/redo; files on disk may not match the reverted turn.",
        )) |item| {
            defer s.allocator.free(item);
            s.appendHistory(item) catch {};
        } else |_| {}
    }
    s.republish();
    s.rt.scheduler.broadcastTree(s);
    const json = restoreResultJson(s, op, entry_id, turn_id, res) catch return;
    defer s.allocator.free(json);
    s.emitJson(.@"session.restore_result", json, false);
}

fn restoreResultJson(s: *Session, op: []const u8, entry_id: u64, turn_id: u64, res: *const Applied) ![]u8 {
    const a = s.allocator;
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("{\"op\":");
    try frames.writeJsonString(w, op);
    try w.print(",\"entry_id\":{d},\"turn_id\":{d},\"redo_available\":{s},\"files\":{{\"restored\":[", .{ entry_id, turn_id, if (s.redoAvailable()) "true" else "false" });
    if (res.files) |f| {
        for (f.restored.items, 0..) |p, i| {
            if (i > 0) try w.writeByte(',');
            try frames.writeJsonString(w, p);
        }
    }
    try w.writeAll("],\"deleted\":[");
    if (res.files) |f| {
        for (f.deleted.items, 0..) |p, i| {
            if (i > 0) try w.writeByte(',');
            try frames.writeJsonString(w, p);
        }
    }
    try w.writeAll("]");
    if (res.files_note) |note| {
        try w.writeAll(",\"note\":");
        try frames.writeJsonString(w, note);
    }
    try w.print("}},\"kernel\":{{\"reset\":true,\"has_snapshot\":{s}}},\"mcp_side_effects\":[", .{if (res.has_kernel) "true" else "false"});
    for (res.mcp_side_effects, 0..) |se, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"server\":");
        try frames.writeJsonString(w, se.server);
        try w.writeAll(",\"tool\":");
        try frames.writeJsonString(w, se.tool);
        try w.print(",\"ts_ms\":{d}}}", .{se.ts_ms});
    }
    try w.writeAll("]}");
    return aw.toOwnedSlice();
}

// ----------------------------------------------------------- crash safety

fn pendingPath(a: Allocator, artifact_dir: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}/pending.json", .{artifact_dir});
}

/// Git trees an interrupted redo moves between. The journal entry only records
/// the pre-merge transition, and that transition would drop edits made after
/// the undo; persisting the merge here lets `recoverPending` finish with it.
const PendingFiles = struct { from: ?[]const u8 = null, to: ?[]const u8 = null };

fn writePending(a: Allocator, io: std.Io, artifact_dir: []const u8, entry: u64, op: []const u8, files: PendingFiles) !void {
    const path = try pendingPath(a, artifact_dir);
    defer a.free(path);
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.print("{{\"entry\":{d},\"op\":\"{s}\"", .{ entry, op });
    if (files.from) |from| {
        try w.writeAll(",\"files_from\":");
        try frames.writeJsonString(w, from);
    }
    if (files.to) |to| {
        try w.writeAll(",\"files_to\":");
        try frames.writeJsonString(w, to);
    }
    try w.writeByte('}');
    const json = try aw.toOwnedSlice();
    defer a.free(json);
    try fs.atomicWriteFile(a, io, path, json, .fromMode(0o600));
}

fn pendingFiles(obj: std.json.ObjectMap) PendingFiles {
    return .{
        .from = frames.getStringField(obj, "files_from"),
        .to = frames.getStringField(obj, "files_to"),
    };
}

fn deletePending(s: *Session) void {
    const path = pendingPath(s.allocator, s.artifact_dir) catch return;
    defer s.allocator.free(path);
    std.Io.Dir.cwd().deleteFile(s.rt.io, path) catch {};
}

/// Finishes an undo/redo that was committed (its entry is the leaf) but not
/// fully applied when the daemon died; otherwise just drops the intent (§7.4).
pub fn recoverPending(s: *Session) void {
    const a = s.allocator;
    const path = pendingPath(s.allocator, s.artifact_dir) catch return;
    defer a.free(path);
    const raw = std.Io.Dir.cwd().readFileAlloc(s.rt.io, path, a, .limited(4096)) catch return;
    defer a.free(raw);
    var keep_pending = false;
    defer if (!keep_pending) deletePending(s);
    var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const entry = frames.getIntField(parsed.value.object, "entry") orelse return;
    if (entry < 0) return;
    const entry_id: u64 = @intCast(entry);
    // Committed means the entry was written and is still on the active path.
    // Requiring it to be the leaf dropped the intent whenever a later
    // session_info entry (rename, mode change, ...) was appended.
    var active_path = s.event_log.journal.pathSet(a) catch return;
    defer active_path.deinit(a);
    if (!active_path.contains(entry_id)) return; // never committed (or superseded)
    const n = s.event_log.journal.get(entry_id) orelse return;
    const pending = pendingFiles(parsed.value.object);
    std.log.info("finishing interrupted {s} of {s}", .{ @tagName(n.kind), s.id });
    const undo_entry = switch (n.kind) {
        .undo => n,
        .redo => s.event_log.journal.get(n.target) orelse return,
        else => return,
    };
    const turn = s.event_log.journal.get(undo_entry.target) orelse return;
    const before = undo_entry.files_to orelse turn.sha;
    const files: PendingFiles = if (n.kind == .undo)
        .{ .from = n.sha, .to = before }
    else if (pending.to != null and pending.from != null)
        pending
    else
        .{ .from = before, .to = undo_entry.sha };

    if (undo_entry.flag) recoverFiles(s, files) catch |err| {
        keep_pending = true;
        std.log.warn("interrupted restore for {s}: {s}", .{ s.id, @errorName(err) });
        const notice = if (err == error.WorkspaceEditConflict)
            "File recovery stopped because the workspace changed. Your edits were kept. Resolve the conflict and reopen the session after restarting the daemon to retry before another turn."
        else
            "File recovery failed. Workspace files may not match the conversation. The pending restore was kept for retry.";
        s.recovery_notice = notice;
        s.queueNotice(notice);
    };
    _ = setKernelState(s, if (n.kind == .redo) undo_entry.id else if (turn.flag) turn.id else null);
}

fn recoverFiles(s: *Session, files: PendingFiles) !void {
    const shadow = &s.workspace.shadow;
    const from = files.from orelse return error.MissingSnapshot;
    const to = files.to orelse return error.MissingSnapshot;
    const live = (try shadow.captureTree(s.id)) orelse return error.SnapshotsDisabled;
    defer s.allocator.free(live);
    // Already-applied changes merge cleanly. Divergent edits made while
    // the daemon was down must never be overwritten by replay.
    const merged = try shadow.mergeTransition(s.id, from, live, to);
    defer s.allocator.free(merged);
    var result = try shadow.restore(s.id, merged, live);
    result.deinit(s.allocator);
}

// --------------------------------------------------------- kernel files

fn hasKernelSnapshot(s: *Session, entry_id: u64) bool {
    const path = s.kernelFile(s.allocator, entry_id, "dill") catch return false;
    defer s.allocator.free(path);
    return fs.fileExists(s.rt.io, path);
}

fn linkZ(a: Allocator, old: []const u8, new: []const u8) bool {
    const oz = a.dupeSentinel(u8, old, 0) catch return false;
    defer a.free(oz);
    const nz = a.dupeSentinel(u8, new, 0) catch return false;
    defer a.free(nz);
    return link(oz, nz) == 0;
}

/// Hard-links `kernel-state.*` to `kernel/<id>.*` (no data is copied; the
/// worker replaces kernel-state with a new file, so the link keeps the old
/// snapshot). Returns whether a snapshot was kept.
fn linkKernelState(s: *Session, id: u64) bool {
    const a = s.allocator;
    const dir = std.fmt.allocPrint(a, "{s}/kernel", .{s.artifact_dir}) catch return false;
    defer a.free(dir);
    std.Io.Dir.cwd().createDirPath(s.rt.io, dir) catch return false;
    var kept = false;
    inline for (.{ "dill", "json" }) |ext| {
        const src = s.kernelFile(a, null, ext) catch return kept;
        defer a.free(src);
        const dst = s.kernelFile(a, id, ext) catch return kept;
        defer a.free(dst);
        std.Io.Dir.cwd().deleteFile(s.rt.io, dst) catch {};
        if (linkZ(a, src, dst) and std.mem.eql(u8, ext, "dill")) kept = true;
    }
    return kept;
}

/// Points `kernel-state.*` at the snapshot kept for entry `src` (link to a
/// temp name, then rename over it), or removes it when there is none.
/// Returns whether a snapshot is now in place.
fn setKernelState(s: *Session, src: ?u64) bool {
    const a = s.allocator;
    const io = s.rt.io;
    var has = false;
    inline for (.{ "dill", "json" }) |ext| blk: {
        const dst = s.kernelFile(a, null, ext) catch break :blk;
        defer a.free(dst);
        const id = src orelse {
            std.Io.Dir.cwd().deleteFile(io, dst) catch {};
            break :blk;
        };
        const from = s.kernelFile(a, id, ext) catch break :blk;
        defer a.free(from);
        const tmp = std.fmt.allocPrint(a, "{s}.link-tmp", .{dst}) catch break :blk;
        defer a.free(tmp);
        std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
        if (linkZ(a, from, tmp)) {
            std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), dst, io) catch {
                std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
                break :blk;
            };
            if (std.mem.eql(u8, ext, "dill")) has = true;
        } else {
            std.Io.Dir.cwd().deleteFile(io, dst) catch {};
        }
    }
    return has;
}

/// Keep the active path's undo window and the same window of recent turns
/// across the tree. Leaving a branch for one turn must not immediately prune
/// its undo checkpoints. A redo also needs the undone turn's file ref.
fn pruneSnapshots(s: *Session) void {
    const a = s.allocator;
    var keep_kernel: journal_mod.IdSet = .empty;
    defer keep_kernel.deinit(a);
    var keep_files: journal_mod.IdSet = .empty;
    defer keep_files.deinit(a);
    var has_unkept_files = false;
    {
        s.event_log.mutex.lockUncancelable(s.rt.io);
        defer s.event_log.mutex.unlock(s.rt.io);
        const turns = s.event_log.journal.pathTurns(a) catch return;
        defer a.free(turns);
        for (turns[0..@min(turns.len, KEEP_KERNEL_TURNS)]) |id| keep_kernel.put(a, id, {}) catch return;
        for (turns[0..@min(turns.len, KEEP_FILE_TURNS)]) |id| keep_files.put(a, id, {}) catch return;
        var recent: usize = 0;
        var nodes = std.mem.reverseIterator(s.event_log.journal.nodes.items);
        while (nodes.next()) |node| {
            if (node.kind != .turn) continue;
            if (recent < KEEP_KERNEL_TURNS) keep_kernel.put(a, node.id, {}) catch return;
            if (recent < KEEP_FILE_TURNS) keep_files.put(a, node.id, {}) catch return;
            recent += 1;
            if (recent == @max(KEEP_KERNEL_TURNS, KEEP_FILE_TURNS)) break;
        }
        var chain = s.event_log.journal.redoChain(a) catch return;
        defer chain.deinit(a);
        var it = chain.keyIterator();
        while (it.next()) |id| {
            keep_kernel.put(a, id.*, {}) catch return;
            keep_files.put(a, id.*, {}) catch return;
            if (s.event_log.journal.get(id.*)) |u| keep_files.put(a, u.target, {}) catch return;
        }
        for (s.event_log.journal.nodes.items) |n| {
            if ((n.kind == .turn or n.kind == .undo) and n.sha != null and !keep_files.contains(n.id)) {
                has_unkept_files = true;
                break;
            }
        }
    }
    pruneKernelSnapshots(s, &keep_kernel);
    if (has_unkept_files) s.workspace.shadow.pruneRefs(s.id, &keep_files);
}

fn pruneKernelSnapshots(s: *Session, keep: *const journal_mod.IdSet) void {
    const a = s.allocator;
    const dir_path = std.fmt.allocPrint(a, "{s}/kernel", .{s.artifact_dir}) catch return;
    defer a.free(dir_path);
    var dir = std.Io.Dir.cwd().openDir(s.rt.io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(s.rt.io);
    var doomed: std.ArrayList([]u8) = .empty;
    defer {
        for (doomed.items) |d| a.free(d);
        doomed.deinit(a);
    }
    var it = dir.iterate();
    while (it.next(s.rt.io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const dot = std.mem.indexOfScalar(u8, entry.name, '.') orelse continue;
        const id = std.fmt.parseInt(u64, entry.name[0..dot], 10) catch continue;
        if (keep.contains(id)) continue;
        const full = std.fmt.allocPrint(a, "{s}/{s}", .{ dir_path, entry.name }) catch continue;
        doomed.append(a, full) catch a.free(full);
    }
    for (doomed.items) |p| std.Io.Dir.cwd().deleteFile(s.rt.io, p) catch {};
}

test "pending intent persists the redo merge for crash recovery" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = try pendingPath(a, dir);

    const from = "1111111111111111111111111111111111111111";
    const to = "2222222222222222222222222222222222222222";
    try writePending(a, io, dir, 7, "redo", .{ .from = from, .to = to });
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4096));
    var parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
    const files = pendingFiles(parsed.value.object);
    try std.testing.expectEqualStrings(from, files.from.?);
    try std.testing.expectEqualStrings(to, files.to.?);

    // An undo intent keeps the exact shape recovery already reads.
    try writePending(a, io, dir, 8, "undo", .{});
    const undo_raw = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4096));
    try std.testing.expectEqualStrings("{\"entry\":8,\"op\":\"undo\"}", undo_raw);
}
