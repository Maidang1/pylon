//! Turns, undo and redo (docs/persistence-design.md §7). A turn entry marks
//! the state before each user turn (shadow git commit + kernel snapshot);
//! undo and redo only append an entry that moves the leaf, then restore
//! files and the kernel snapshot to match.
const std = @import("std");
const frames = @import("../protocol/frames.zig");
const journal_mod = @import("journal.zig");
const store_mod = @import("store.zig");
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
pub fn beginTurn(s: *Session, op: []const u8, text: []const u8) void {
    if (s.parent != null) return;
    const a = s.allocator;
    s.kernel.waitSnapshot();
    s.recordFirstPrompt(text);

    const trimmed = std.mem.trim(u8, text, " \r\n\t");
    const first_line = trimmed[0 .. std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len];
    const label = journal_mod.utf8Prefix(first_line, 80);

    const id = s.reserveId();
    const sha = s.rt.shadow.snapshot(s.id, id, &s.git_last) catch |err| blk: {
        std.log.warn("file snapshot failed for {s}: {s}", .{ s.id, @errorName(err) });
        break :blk null;
    };
    if (sha == null) {
        if (s.rt.shadow.takeDisabledNotice()) |why| s.emitMessage("system.notice", "text", why, false);
    }
    const has_kernel = linkKernelState(s, id);

    var node: journal_mod.Node = .{ .id = id, .kind = .turn, .sha = sha, .flag = has_kernel };
    var o = frames.JsonObject.init(a) catch return node.deinit(a);
    defer o.deinit();
    const extra = blk: {
        o.str("op", op) catch break :blk null;
        o.str("label", label) catch break :blk null;
        o.optStr("files", sha) catch break :blk null;
        o.boolean("kernel", has_kernel) catch break :blk null;
        break :blk o.finish() catch null;
    } orelse return node.deinit(a);
    defer a.free(extra);
    node.label = a.dupe(u8, label) catch null;
    _ = s.appendEntry(node, extra, .leaf) catch |err|
        std.log.warn("turn entry failed for {s}: {s}", .{ s.id, @errorName(err) });
    pruneSnapshots(s);
}

/// `{"leaf":…,"redo_available":…,"items":[…]}`: turns on the current path,
/// newest first (for `/rewind`).
pub fn turnsJson(s: *Session) ![]u8 {
    const a = s.allocator;
    var refs = s.rt.shadow.refIds(s.id) catch journal_mod.IdSet.empty;
    defer refs.deinit(a);
    s.file_mutex.lockUncancelable(s.rt.io);
    defer s.file_mutex.unlock(s.rt.io);
    const turns = try s.journal.pathTurns(a);
    defer a.free(turns);

    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("{\"leaf\":");
    if (s.journal.leaf()) |l| try w.print("{d}", .{l}) else try w.writeAll("null");
    try w.print(",\"redo_available\":{s},\"items\":[", .{if (s.journal.redoTarget() != null) "true" else "false"});
    for (turns, 0..) |id, i| {
        const n = s.journal.get(id) orelse continue;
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
pub fn undoThread(s: *Session, turn_id: ?u64, restore_files: bool) void {
    defer s.end();
    undo(s, turn_id, restore_files) catch |err| s.emitError("Undo failed: {s}", .{@errorName(err)});
}

/// Thread entry for `session.redo`; the caller holds `s.tryBegin()`.
pub fn redoThread(s: *Session) void {
    defer s.end();
    redo(s) catch |err| s.emitError("Redo failed: {s}", .{@errorName(err)});
}

const TurnInfo = struct {
    id: u64,
    parent: ?u64,
    files: ?[]u8,
    has_kernel: bool,
    label: []u8,

    fn deinit(self: *TurnInfo, a: Allocator) void {
        if (self.files) |f| a.free(f);
        a.free(self.label);
    }
};

fn turnInfo(a: Allocator, n: *const journal_mod.Node) !TurnInfo {
    const files: ?[]u8 = if (n.sha) |f| try a.dupe(u8, f) else null;
    errdefer if (files) |f| a.free(f);
    return .{ .id = n.id, .parent = n.parent, .files = files, .has_kernel = n.flag, .label = try a.dupe(u8, n.label orelse "") };
}

fn undo(s: *Session, turn_id: ?u64, restore_files: bool) !void {
    const a = s.allocator;
    var target: TurnInfo = undefined;
    var from_leaf: ?u64 = undefined;
    const found = blk: {
        s.file_mutex.lockUncancelable(s.rt.io);
        defer s.file_mutex.unlock(s.rt.io);
        const n = s.journal.turnOnPath(turn_id) orelse break :blk false;
        target = try turnInfo(a, n);
        from_leaf = s.journal.leaf();
        break :blk true;
    };
    if (!found) return s.emitMessage("system.notice", "text", "Nothing to undo.", false);
    defer target.deinit(a);
    if (target.files) |f| {
        // Turns past the retention window lost their ref; gc may already have
        // removed the commit, so do not try to restore from it.
        var refs = s.rt.shadow.refIds(s.id) catch journal_mod.IdSet.empty;
        defer refs.deinit(a);
        if (!refs.contains(target.id)) {
            a.free(f);
            target.files = null;
        }
    }

    // 1. Save the current state so the undo can be redone.
    s.kernel.waitSnapshot();
    if (s.kernel.isDirty()) s.kernel.snapshotNow() catch |err|
        std.log.warn("kernel snapshot before undo failed for {s}: {s}", .{ s.id, @errorName(err) });
    const u = s.reserveId();
    const files_from = s.rt.shadow.snapshot(s.id, u, &s.git_last) catch |err| blk: {
        std.log.warn("file snapshot before undo failed for {s}: {s}", .{ s.id, @errorName(err) });
        break :blk null;
    };
    defer if (files_from) |f| a.free(f);
    _ = linkKernelState(s, u);

    // 2. Intent, then the entry that commits the undo.
    try writePending(s, u, "undo");
    const target_has_kernel = target.has_kernel and hasKernelSnapshot(s, target.id);
    const kernel_note = if (target_has_kernel)
        "The Python kernel restarts on the next run with the variables it had when that turn started."
    else
        "No Python kernel snapshot was available for that turn, so the Python kernel starts empty on the next run.";
    const notice = try std.fmt.allocPrint(a,
        "[pylon] The user undid the conversation back to before turn #{d} (\"{s}\"). Workspace files {s}. {s} External side effects (network requests, writes outside the workspace) were not undone.",
        .{ target.id, target.label, if (!restore_files) "were left as they are" else if (target.files != null and files_from != null) "were restored to that point" else "could not be restored", kernel_note });
    defer a.free(notice);
    {
        var o = try frames.JsonObject.init(a);
        defer o.deinit();
        try o.int("target", @intCast(target.id));
        if (from_leaf) |l| try o.int("from_leaf", @intCast(l)) else try o.raw("from_leaf", "null");
        try o.optStr("files_from", files_from);
        try o.boolean("restore_files", restore_files);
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
            .flag = restore_files,
        }, extra, .{ .at = target.parent });
    }

    // 3. Make files and the kernel match the new leaf.
    var res = apply(s, target.files, files_from, restore_files, if (target_has_kernel) target.id else null);
    defer res.deinit(a);
    deletePending(s);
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
        s.file_mutex.lockUncancelable(s.rt.io);
        defer s.file_mutex.unlock(s.rt.io);
        const u = s.journal.redoTarget() orelse break :blk false;
        const t = s.journal.get(u.target) orelse return error.CorruptSessionFile;
        undo_id = u.id;
        turn_id = t.id;
        from_leaf = u.from_leaf;
        restore_files = u.flag;
        if (u.sha) |f| undo_files = try a.dupe(u8, f);
        if (t.sha) |f| turn_files = try a.dupe(u8, f);
        break :blk true;
    };
    if (!found) return s.emitMessage("system.notice", "text", "Nothing to redo.", false);
    const back_to = from_leaf orelse return error.CorruptSessionFile;

    const r = s.reserveId();
    try writePending(s, r, "redo");
    const undo_has_kernel = hasKernelSnapshot(s, undo_id);
    const kernel_note = if (undo_has_kernel)
        "The Python kernel restarts on the next run with the variables it had at the undo."
    else
        "No Python kernel snapshot was available at the undo, so the Python kernel starts empty on the next run.";
    const notice = try std.fmt.allocPrint(a,
        "[pylon] The user redid the undone turn #{d}: the conversation is back where it was before the undo. Workspace files {s}. {s}",
        .{ turn_id, if (!restore_files) "were left as they are" else if (undo_files != null and turn_files != null) "were restored too" else "could not be restored", kernel_note });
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

    var res = apply(s, undo_files, turn_files, restore_files, if (undo_has_kernel) undo_id else null);
    defer res.deinit(a);
    deletePending(s);
    finish(s, "redo", r, turn_id, &res);
}

const Applied = struct {
    files: ?@import("shadow_git.zig").Restored = null,
    files_note: ?[]const u8 = null,
    files_failed: bool = false,
    has_kernel: bool = false,

    fn deinit(self: *Applied, a: Allocator) void {
        if (self.files) |*f| f.deinit(a);
    }
};

/// Restores files (`files_from` → `files_to`) and the kernel snapshot of
/// entry `kernel_src`. Idempotent: crash recovery runs it again.
fn apply(s: *Session, files_to: ?[]const u8, files_from: ?[]const u8, restore_files: bool, kernel_src: ?u64) Applied {
    var res: Applied = .{};
    if (!restore_files) {
        res.files_note = "files were left as they are";
    } else if (files_to != null and files_from != null) {
        res.files = s.rt.shadow.restore(s.id, files_to.?, files_from.?) catch |err| blk: {
            std.log.warn("file restore failed for {s}: {s}", .{ s.id, @errorName(err) });
            res.files_note = "file restore failed";
            res.files_failed = true;
            break :blk null;
        };
    } else {
        res.files_note = s.rt.shadow.unavailableReason() orelse "no file snapshot for this point";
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
    if (s.rt.scheduler.treeJson(s)) |j| {
        defer s.allocator.free(j);
        s.emit("rlm.tree_update", j, false);
    } else |_| {}
    const json = restoreResultJson(s, op, entry_id, turn_id, res) catch return;
    defer s.allocator.free(json);
    s.emit("session.restore_result", json, false);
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
    try w.print("}},\"kernel\":{{\"reset\":true,\"has_snapshot\":{s}}}}}", .{if (res.has_kernel) "true" else "false"});
    return aw.toOwnedSlice();
}

// ----------------------------------------------------------- crash safety

fn pendingPath(s: *Session) ![]u8 {
    return std.fmt.allocPrint(s.allocator, "{s}/pending.json", .{s.artifact_dir});
}

fn writePending(s: *Session, entry: u64, op: []const u8) !void {
    const path = try pendingPath(s);
    defer s.allocator.free(path);
    const json = try std.fmt.allocPrint(s.allocator, "{{\"entry\":{d},\"op\":\"{s}\"}}", .{ entry, op });
    defer s.allocator.free(json);
    try store_mod.atomicWriteFile(s.allocator, s.rt.io, path, json, .fromMode(0o600));
}

fn deletePending(s: *Session) void {
    const path = pendingPath(s) catch return;
    defer s.allocator.free(path);
    std.Io.Dir.cwd().deleteFile(s.rt.io, path) catch {};
}

/// Finishes an undo/redo that was committed (its entry is the leaf) but not
/// fully applied when the daemon died; otherwise just drops the intent (§7.4).
pub fn recoverPending(s: *Session) void {
    const a = s.allocator;
    const path = pendingPath(s) catch return;
    defer a.free(path);
    const raw = std.Io.Dir.cwd().readFileAlloc(s.rt.io, path, a, .limited(4096)) catch return;
    defer a.free(raw);
    defer deletePending(s);
    var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const entry = frames.getIntField(parsed.value.object, "entry") orelse return;
    const leaf = s.journal.leaf() orelse return;
    if (entry < 0 or leaf != @as(u64, @intCast(entry))) return; // never committed
    const n = s.journal.get(leaf) orelse return;
    std.log.info("finishing interrupted {s} of {s}", .{ @tagName(n.kind), s.id });
    var res: Applied = switch (n.kind) {
        .undo => blk: {
            const t = s.journal.get(n.target) orelse return;
            break :blk apply(s, t.sha, n.sha, n.flag, if (t.flag) t.id else null);
        },
        .redo => blk: {
            const u = s.journal.get(n.target) orelse return;
            const t = s.journal.get(u.target) orelse return;
            break :blk apply(s, u.sha, t.sha, u.flag, u.id);
        },
        else => return,
    };
    res.deinit(a);
}

// --------------------------------------------------------- kernel files

fn hasKernelSnapshot(s: *Session, entry_id: u64) bool {
    const path = s.kernelFile(s.allocator, entry_id, "dill") catch return false;
    defer s.allocator.free(path);
    return store_mod.fileExists(s.rt.io, path);
}

fn linkZ(a: Allocator, old: []const u8, new: []const u8) bool {
    const oz = a.dupeZ(u8, old) catch return false;
    defer a.free(oz);
    const nz = a.dupeZ(u8, new) catch return false;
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

/// Keeps the snapshots of the newest turns on the path and of undo entries a
/// redo can still reach; deletes the rest (§7.5). A redo also restores files
/// from the undone turn, so that turn's ref is kept too.
fn pruneSnapshots(s: *Session) void {
    const a = s.allocator;
    var keep_kernel: journal_mod.IdSet = .empty;
    defer keep_kernel.deinit(a);
    var keep_files: journal_mod.IdSet = .empty;
    defer keep_files.deinit(a);
    {
        s.file_mutex.lockUncancelable(s.rt.io);
        defer s.file_mutex.unlock(s.rt.io);
        const turns = s.journal.pathTurns(a) catch return;
        defer a.free(turns);
        for (turns[0..@min(turns.len, KEEP_KERNEL_TURNS)]) |id| keep_kernel.put(a, id, {}) catch return;
        for (turns[0..@min(turns.len, KEEP_FILE_TURNS)]) |id| keep_files.put(a, id, {}) catch return;
        var chain = s.journal.redoChain(a) catch return;
        defer chain.deinit(a);
        var it = chain.keyIterator();
        while (it.next()) |id| {
            keep_kernel.put(a, id.*, {}) catch return;
            keep_files.put(a, id.*, {}) catch return;
            if (s.journal.get(id.*)) |u| keep_files.put(a, u.target, {}) catch return;
        }
    }
    pruneKernelSnapshots(s, &keep_kernel);
    s.rt.shadow.pruneRefs(s.id, &keep_files);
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
