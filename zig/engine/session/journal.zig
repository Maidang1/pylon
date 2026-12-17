const std = @import("std");
const frames = @import("../../core/protocol/frames.zig");
const skills_mod = @import("../extensibility/harness/skills.zig");

const Allocator = std.mem.Allocator;

extern "c" fn truncate(path: [*:0]const u8, length: std.c.off_t) c_int;

/// Minimal cursor over the compact top-level JSON prefix that `writeEntry` emits.
const QuickCursor = struct {
    s: []const u8,
    i: usize = 0,

    fn take(self: *QuickCursor, lit: []const u8) bool {
        if (!std.mem.startsWith(u8, self.s[self.i..], lit)) return false;
        self.i += lit.len;
        return true;
    }

    fn readU64(self: *QuickCursor) ?u64 {
        const start = self.i;
        while (self.i < self.s.len and std.ascii.isDigit(self.s[self.i])) : (self.i += 1) {}
        if (self.i == start) return null;
        return std.fmt.parseInt(u64, self.s[start..self.i], 10) catch null;
    }

    fn readI64(self: *QuickCursor) ?i64 {
        const start = self.i;
        if (self.i < self.s.len and self.s[self.i] == '-') self.i += 1;
        const digits = self.i;
        while (self.i < self.s.len and std.ascii.isDigit(self.s[self.i])) : (self.i += 1) {}
        if (self.i == digits) return null;
        return std.fmt.parseInt(i64, self.s[start..self.i], 10) catch null;
    }

    fn readOptU64(self: *QuickCursor, out: *?u64) bool {
        if (self.take("null")) {
            out.* = null;
            return true;
        }
        const v = self.readU64() orelse return false;
        out.* = v;
        return true;
    }
};

pub const CompactEvent = struct {
    event: []const u8,
    payload: []const u8,
};

/// Extracts the event name and raw payload of a compact writer-produced event
/// line without building a JSON value tree. Returns null for other layouts.
pub fn compactReplayEvent(line: []const u8) ?CompactEvent {
    if (line.len < 32 or line[line.len - 1] != '}') return null;
    var q: QuickCursor = .{ .s = line };
    if (!q.take("{\"type\":\"event\",")) return null;
    if (!q.take("\"id\":")) return null;
    _ = q.readU64() orelse return null;
    if (!q.take(",\"parent_id\":")) return null;
    var parent: ?u64 = null;
    if (!q.readOptU64(&parent)) return null;
    if (!q.take(",\"ts_ms\":")) return null;
    _ = q.readI64() orelse return null;
    if (!q.take(",\"event\":\"")) return null;
    const name_start = q.i;
    while (q.i < line.len and line[q.i] != '"') : (q.i += 1) {
        if (line[q.i] == '\\') return null;
    }
    if (q.i == name_start or q.i >= line.len) return null;
    const event = line[name_start..q.i];
    q.i += 1;
    if (!q.take(",\"payload\":")) return null;
    if (q.i + 1 >= line.len) return null;
    const payload = line[q.i .. line.len - 1];
    if (payload.len < 2 or payload[0] != '{' or payload[payload.len - 1] != '}') return null;
    return .{ .event = event, .payload = payload };
}

/// Entry types of a session file (see docs/persistence-design.md §5.2).
pub const Kind = enum {
    item,
    event,
    turn,
    compaction,
    branch_summary,
    undo,
    redo,
    session_info,
    semantic,
    usage,

    pub fn parse(s: []const u8) ?Kind {
        return std.meta.stringToEnum(Kind, s);
    }
};

/// Carried across a branch move as additional context. Unlike compaction, it
/// does not replace the prefix shared with the destination branch.
pub const BranchSummary = struct {
    summary: []const u8,
    source_session_id: []const u8,
    from_id: u64,
    common_ancestor_id: ?u64,
    details: struct {
        readFiles: []const []const u8,
        modifiedFiles: []const []const u8,
    },
    provider: []const u8,
    model: []const u8,
    summary_input_tokens: ?u64 = null,
    summary_output_tokens: ?u64 = null,
};

/// In-memory index entry for one line of the session file. Kind-specific
/// fields: `turn` uses `sha` (files), `flag` (kernel) and `label`; `undo`
/// uses `target`, `from_leaf`, `sha` (files_from) and `flag`
/// (restore_files); `redo` uses `target` (the undo entry it redoes).
pub const Node = struct {
    id: u64 = 0,
    parent: ?u64 = null,
    kind: Kind,
    target: u64 = 0,
    from_leaf: ?u64 = null,
    sha: ?[]u8 = null,
    files_to: ?[]u8 = null, // effective workspace after an undo, including later user edits
    flag: bool = false,
    label: ?[]u8 = null,
    /// Private request provenance, also retained for memory-only sessions.
    semantic: ?[]u8 = null,

    fn transparentToRedo(self: Node) bool {
        return switch (self.kind) {
            .redo, .session_info, .usage, .semantic => true,
            .event => self.flag,
            else => false,
        };
    }

    pub fn deinit(self: *Node, a: Allocator) void {
        if (self.sha) |s| a.free(s);
        if (self.files_to) |f| a.free(f);
        if (self.label) |l| a.free(l);
        if (self.semantic) |data| a.free(data);
        self.semantic = null;
        self.sha = null;
        self.label = null;
    }
};

/// Entries keep the id directly after the type so replay can scan ids before
/// parsing payloads. Both live appends and imported histories use this layout.
pub fn writeEntry(w: *std.Io.Writer, kind: Kind, id: u64, parent: ?u64, ts_ms: i64, extra: []const u8) !void {
    try w.print("{{\"type\":\"{s}\",\"id\":{d},\"parent_id\":", .{ @tagName(kind), id });
    if (parent) |p| try w.print("{d}", .{p}) else try w.writeAll("null");
    try w.print(",\"ts_ms\":{d}", .{ts_ms});
    const inner = std.mem.trim(u8, extra, " \t\r\n");
    if (inner.len > 2) {
        try w.writeByte(',');
        try w.writeAll(inner[1 .. inner.len - 1]);
    }
    try w.writeByte('}');
}

/// First line of a session file.
pub const Header = struct {
    id: []u8,
    created_at_ms: i64,
    workspace: []u8,
    parent_id: ?[]u8,
    rlm_depth: i64,
    inherited_max_depth: ?u32 = null,
    subagent_effort: ?frames.SubagentEffort = null,

    pub fn deinit(self: *Header, a: Allocator) void {
        a.free(self.id);
        a.free(self.workspace);
        if (self.parent_id) |p| a.free(p);
        self.* = undefined;
    }
};

/// Values folded over the whole file in write order; undo does not change them.
pub const Meta = struct {
    max_span_id: u64 = 0,
    // Absent in older journals and in sessions without an explicit override.
    max_depth: ?u32 = null,
    title: ?[]u8 = null,
    archived: bool = false,
    title_auto: bool = true,
    first_prompt: ?[]u8 = null,
    mode: ?frames.PermissionMode = null,
    skill_visibility: std.StringHashMapUnmanaged(skills_mod.Visibility) = .empty,
    usage: @import("usage.zig").Ledger = .{},
    updated_at_ms: i64 = 0,

    pub fn deinit(self: *Meta, a: Allocator) void {
        self.usage.deinit(a);
        if (self.title) |t| a.free(t);
        if (self.first_prompt) |f| a.free(f);
        var it = self.skill_visibility.keyIterator();
        while (it.next()) |k| a.free(k.*);
        self.skill_visibility.deinit(a);
        self.* = undefined;
    }
};

pub const IdSet = std.AutoHashMapUnmanaged(u64, void);

/// One session file: header line, then one entry per line, each pointing at
/// its parent. The last entry is the leaf; the entries from the leaf back to
/// the first one form the current path.
pub const Journal = struct {
    allocator: Allocator,
    io: std.Io,
    path: []u8,
    /// False until the header has been written (files are created lazily).
    exists: bool = false,
    nodes: std.ArrayList(Node) = .empty,
    by_id: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    /// Highest id in the file (ids are seq numbers, never reused).
    max_id: u64 = 0,

    pub fn init(allocator: Allocator, io: std.Io, path: []const u8) !Journal {
        return .{ .allocator = allocator, .io = io, .path = try allocator.dupe(u8, path) };
    }

    pub fn deinit(self: *Journal) void {
        for (self.nodes.items) |*n| n.deinit(self.allocator);
        self.nodes.deinit(self.allocator);
        self.by_id.deinit(self.allocator);
        self.allocator.free(self.path);
        self.* = undefined;
    }

    pub fn leaf(self: *const Journal) ?u64 {
        const items = self.nodes.items;
        if (items.len == 0) return null;
        return items[items.len - 1].id;
    }

    pub fn get(self: *const Journal, id: u64) ?*const Node {
        const idx = self.by_id.get(id) orelse return null;
        return &self.nodes.items[idx];
    }

    /// Records an entry already written to the file. Takes ownership of the
    /// node's strings (freed on failure too).
    pub fn add(self: *Journal, node: Node) !void {
        var n = node;
        errdefer n.deinit(self.allocator);
        try self.nodes.append(self.allocator, n);
        errdefer _ = self.nodes.pop();
        try self.by_id.put(self.allocator, n.id, self.nodes.items.len - 1);
        self.max_id = @max(self.max_id, n.id);
    }

    /// Ids on the current path (leaf back to the first entry).
    pub fn pathSet(self: *const Journal, a: Allocator) !IdSet {
        return self.pathSetFrom(a, self.leaf());
    }

    pub fn pathSetFrom(self: *const Journal, a: Allocator, leaf_id: ?u64) !IdSet {
        var set: IdSet = .empty;
        errdefer set.deinit(a);
        var cur = leaf_id;
        var guard: usize = 0;
        while (cur) |id| : (guard += 1) {
            if (guard > self.nodes.items.len) break; // corrupt cycle
            try set.put(a, id, {});
            const n = self.get(id) orelse break;
            cur = n.parent;
        }
        return set;
    }

    /// Turn entries on the current path, newest first.
    pub fn pathTurns(self: *const Journal, a: Allocator) ![]u64 {
        var out: std.ArrayList(u64) = .empty;
        errdefer out.deinit(a);
        var cur = self.leaf();
        var guard: usize = 0;
        while (cur) |id| : (guard += 1) {
            if (guard > self.nodes.items.len) break;
            const n = self.get(id) orelse break;
            if (n.kind == .turn) try out.append(a, id);
            cur = n.parent;
        }
        return out.toOwnedSlice(a);
    }

    pub fn turnCount(self: *const Journal) u64 {
        var count: u64 = 0;
        var cur = self.leaf();
        var guard: usize = 0;
        while (cur) |id| : (guard += 1) {
            if (guard > self.nodes.items.len) break;
            const n = self.get(id) orelse break;
            if (n.kind == .turn) count += 1;
            cur = n.parent;
        }
        return count;
    }

    /// The turn `id` if it is on the current path; the newest one when null.
    pub fn turnOnPath(self: *const Journal, id: ?u64) ?*const Node {
        var cur = self.leaf();
        var guard: usize = 0;
        while (cur) |c| : (guard += 1) {
            if (guard > self.nodes.items.len) break;
            const n = self.get(c) orelse break;
            if (n.kind == .turn and (id == null or id.? == c)) return n;
            cur = n.parent;
        }
        return null;
    }

    /// The undo entry a redo would revert: walking up from the leaf past redo
    /// entries, the first entry must be an undo (§7.3).
    pub fn redoTarget(self: *const Journal) ?*const Node {
        var cur = self.leaf();
        var guard: usize = 0;
        while (cur) |c| : (guard += 1) {
            if (guard > self.nodes.items.len) break;
            const n = self.get(c) orelse return null;
            if (n.transparentToRedo()) {
                cur = n.parent;
                continue;
            }
            return if (n.kind == .undo) n else null;
        }
        return null;
    }

    /// Undo entries a redo chain can still reach, so their snapshots are kept.
    pub fn redoChain(self: *const Journal, a: Allocator) !IdSet {
        var set: IdSet = .empty;
        errdefer set.deinit(a);
        var cur = self.leaf();
        var guard: usize = 0;
        while (cur) |c| : (guard += 1) {
            if (guard > self.nodes.items.len) break;
            const n = self.get(c) orelse break;
            if (n.transparentToRedo()) {
                cur = n.parent;
                continue;
            }
            if (n.kind != .undo) break;
            try set.put(a, n.id, {});
            cur = n.from_leaf;
        }
        return set;
    }

    // ---------------------------------------------------------------- write

    /// Appends one line (a newline is added) to the file, creating it.
    pub fn appendLine(self: *Journal, line: []const u8) !void {
        if (std.fs.path.dirname(self.path)) |dir| try std.Io.Dir.cwd().createDirPath(self.io, dir);
        var file = try std.Io.Dir.cwd().createFile(self.io, self.path, .{ .truncate = false, .permissions = .fromMode(0o600) });
        defer file.close(self.io);
        const end_pos = try file.length(self.io);
        var write_buf: [4096]u8 = undefined;
        var fw = file.writer(self.io, &write_buf);
        try fw.seekTo(end_pos);
        try fw.interface.writeAll(line);
        try fw.interface.writeByte('\n');
        try fw.interface.flush();
    }

    // ----------------------------------------------------------------- read

    /// Reads the whole file into the index (pass 1). Repairs a torn last line
    /// left by a crash; invalid lines in the middle are skipped.
    pub fn load(self: *Journal) !Loaded {
        const a = self.allocator;
        var file = try std.Io.Dir.cwd().openFile(self.io, self.path, .{});
        defer file.close(self.io);
        var read_buf: [16 * 1024]u8 = undefined;
        var fr = file.reader(self.io, &read_buf);
        var line_buf: std.Io.Writer.Allocating = .init(a);
        defer line_buf.deinit();

        var header: ?Header = null;
        errdefer if (header) |*h| h.deinit(a);
        var meta: Meta = .{};
        errdefer meta.deinit(a);

        var offset: u64 = 0;
        var good_end: u64 = 0;
        var torn = false;
        var missing_newline = false;
        while (true) {
            const eof = !try readLine(&fr.interface, &line_buf);
            const raw = line_buf.written();
            const line_len: u64 = raw.len + @as(u64, if (eof) 0 else 1);
            defer offset += line_len;
            const trimmed = std.mem.trim(u8, raw, " \r\t");
            if (trimmed.len == 0) {
                if (eof) break;
                good_end = offset + line_len;
                continue;
            }
            const ok = self.ingest(trimmed, &header, &meta) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => false,
            };
            if (ok) {
                good_end = offset + line_len;
                if (eof) missing_newline = true;
            } else if (eof) {
                torn = true;
            } else {
                std.log.warn("{s}: skipping invalid line at byte {d}", .{ self.path, offset });
                good_end = offset + line_len;
            }
            if (eof) break;
        }
        const h = header orelse return error.MissingHeader;
        self.exists = true;
        if (torn) {
            std.log.warn("{s}: truncating torn last line at byte {d}", .{ self.path, good_end });
            const z = try a.dupeSentinel(u8, self.path, 0);
            defer a.free(z);
            if (truncate(z, @intCast(good_end)) != 0) return error.TruncateFailed;
        } else if (missing_newline) {
            self.appendRawNewline() catch {};
        }
        return .{ .header = h, .meta = meta };
    }

    fn appendRawNewline(self: *Journal) !void {
        var file = try std.Io.Dir.cwd().createFile(self.io, self.path, .{ .truncate = false });
        defer file.close(self.io);
        const end_pos = try file.length(self.io);
        var buf: [16]u8 = undefined;
        var fw = file.writer(self.io, &buf);
        try fw.seekTo(end_pos);
        try fw.interface.writeByte('\n');
        try fw.interface.flush();
    }

    /// Parses one line into the header, the index and the folded meta.
    fn ingest(self: *Journal, line: []const u8, header: *?Header, meta: *Meta) !bool {
        if (header.* != null) {
            if (try self.ingestCompact(line, meta)) |handled| return handled;
        }
        const a = self.allocator;
        var parsed = std.json.parseFromSlice(std.json.Value, a, line, .{}) catch return false;
        defer parsed.deinit();
        if (parsed.value != .object) return false;
        const obj = parsed.value.object;
        const type_name = frames.getStringField(obj, "type") orelse return false;

        if (std.mem.eql(u8, type_name, "session")) {
            if (header.* != null) return true;
            header.* = try parseHeader(a, obj);
            return true;
        }
        if (header.* == null) return false;
        const kind = Kind.parse(type_name) orelse return true; // unknown entry types are kept but not indexed
        var node = try parseNode(a, obj, kind);
        errdefer node.deinit(a);
        if (self.by_id.contains(node.id)) {
            node.deinit(a);
            return true;
        }

        const ts = frames.getIntField(obj, "ts_ms") orelse 0;
        meta.updated_at_ms = @max(meta.updated_at_ms, ts);
        switch (kind) {
            .event => {
                const name = frames.getStringField(obj, "event") orelse "";
                meta.max_span_id = @max(meta.max_span_id, spanHighWater(name, frames.getObjectField(obj, "payload")));
            },
            .session_info => {
                if (frames.getIntField(obj, "max_depth")) |n| {
                    if (std.math.cast(u32, n)) |depth| meta.max_depth = depth;
                }
                if (frames.getStringField(obj, "title")) |t| {
                    if (meta.title) |old| a.free(old);
                    meta.title = try a.dupe(u8, t);
                }
                if (frames.getBoolField(obj, "archived")) |b| meta.archived = b;
                if (frames.getBoolField(obj, "title_auto")) |b| meta.title_auto = b;
                if (frames.getStringField(obj, "first_prompt")) |f| {
                    if (meta.first_prompt) |old| a.free(old);
                    meta.first_prompt = try a.dupe(u8, f);
                }
                if (frames.getStringField(obj, "mode")) |m| {
                    if (frames.PermissionMode.fromString(m)) |mode| meta.mode = mode;
                }
                if (frames.getObjectField(obj, "skill_visibility")) |sv| {
                    var sit = sv.iterator();
                    while (sit.next()) |entry| {
                        if (entry.value_ptr.* != .string) continue;
                        const vis = skills_mod.Visibility.fromString(entry.value_ptr.string) orelse continue;
                        if (meta.skill_visibility.getPtr(entry.key_ptr.*)) |vp| {
                            vp.* = vis;
                        } else {
                            const k = try a.dupe(u8, entry.key_ptr.*);
                            errdefer a.free(k);
                            try meta.skill_visibility.put(a, k, vis);
                        }
                    }
                }
            },
            .usage => try meta.usage.replay(a, obj),
            else => {},
        }
        try self.add(node);
        return true;
    }

    /// Fast path for the compact `writeEntry` layout. Items and most events do
    /// not need their nested payload parsed just to index the line: their ids,
    /// parents, timestamps and kind are in the fixed top-level prefix.
    /// Returns null for anything else so the full JSON parser decides.
    fn ingestCompact(self: *Journal, line: []const u8, meta: *Meta) !?bool {
        if (line.len < 32 or line[line.len - 1] != '}') return null;
        var q: QuickCursor = .{ .s = line };
        if (q.take("{\"type\":\"item\",")) {
            if (!q.take("\"id\":")) return null;
            const id = q.readU64() orelse return null;
            if (!q.take(",\"parent_id\":")) return null;
            var parent: ?u64 = null;
            if (!q.readOptU64(&parent)) return null;
            if (!q.take(",\"ts_ms\":")) return null;
            const ts = q.readI64() orelse return null;
            if (!q.take(",\"item\":")) return null;
            if (self.by_id.contains(id)) return true;
            meta.updated_at_ms = @max(meta.updated_at_ms, ts);
            try self.add(.{ .id = id, .parent = parent, .kind = .item });
            return true;
        }
        if (q.take("{\"type\":\"event\",")) {
            if (!q.take("\"id\":")) return null;
            const id = q.readU64() orelse return null;
            if (!q.take(",\"parent_id\":")) return null;
            var parent: ?u64 = null;
            if (!q.readOptU64(&parent)) return null;
            if (!q.take(",\"ts_ms\":")) return null;
            const ts = q.readI64() orelse return null;
            if (!q.take(",\"event\":\"")) return null;
            const name_start = q.i;
            while (q.i < line.len and line[q.i] != '"') : (q.i += 1) {
                if (line[q.i] == '\\') return null;
            }
            if (q.i == name_start or q.i >= line.len) return null;
            const event = line[name_start..q.i];
            q.i += 1;
            if (q.i >= line.len or (line[q.i] != ',' and line[q.i] != '}')) return null;
            // Span events and error transparency depend on payload fields.
            if (isSpanEvent(event) or std.mem.eql(u8, event, "error")) return null;
            if (self.by_id.contains(id)) return true;
            meta.updated_at_ms = @max(meta.updated_at_ms, ts);
            try self.add(.{ .id = id, .parent = parent, .kind = .event, .flag = preservesRedo(event) });
            return true;
        }
        return null;
    }

    /// Streams the entries whose id is in `set`, in file order (pass 2).
    pub fn forEachIn(
        self: *Journal,
        set: *const IdSet,
        ctx: anytype,
        comptime cb: fn (@TypeOf(ctx), u64, Kind, std.json.ObjectMap) void,
    ) !void {
        return self.forEachInFiltered(set, ctx, cb, null);
    }

    /// Like `forEachIn`, but lets callers reject lines before JSON parsing.
    /// A filter must only reject lines that cannot match the callback.
    pub fn forEachInFiltered(
        self: *Journal,
        set: *const IdSet,
        ctx: anytype,
        comptime cb: fn (@TypeOf(ctx), u64, Kind, std.json.ObjectMap) void,
        filter: ?*const fn ([]const u8) bool,
    ) !void {
        if (!self.exists) return;
        const a = self.allocator;
        var file = std.Io.Dir.cwd().openFile(self.io, self.path, .{}) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer file.close(self.io);
        var read_buf: [64 * 1024]u8 = undefined;
        var fr = file.reader(self.io, &read_buf);
        var line_buf: std.Io.Writer.Allocating = .init(a);
        defer line_buf.deinit();
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        while (true) {
            const eof = !try readLine(&fr.interface, &line_buf);
            const line = std.mem.trim(u8, line_buf.written(), " \r\t");
            if (line.len > 0) {
                if (quickId(line)) |id| {
                    if (set.contains(id) and (filter == null or filter.?(line))) {
                        if (std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), line, .{})) |val| {
                            if (val == .object) {
                                const obj = val.object;
                                if (Kind.parse(frames.getStringField(obj, "type") orelse "")) |kind| cb(ctx, id, kind, obj);
                            }
                        } else |_| {}
                        _ = scratch.reset(.retain_capacity);
                    }
                }
            }
            if (eof) break;
        }
    }
};

/// Resumable replay of the entries on one captured path. The id set is taken
/// under the session file lock (`pathSet`), so entries appended later belong to
/// the live stream and are never replayed twice. Reading is chunked by a byte
/// budget: a writer can stream an arbitrarily long history without queueing it.
pub const Replay = struct {
    /// Entry ids on the path when the replay started.
    set: IdSet,
    /// Byte offset of the next unread line in the session file.
    offset: u64 = 0,
    done: bool = false,

    pub fn init(set: IdSet) Replay {
        return .{ .set = set };
    }

    pub fn deinit(self: *Replay, a: Allocator) void {
        self.set.deinit(a);
        self.* = undefined;
    }

    /// Calls `cb` for the replayable entries from `offset` in file order,
    /// stopping once `budget` bytes were handed out. Always returns at least one
    /// entry when entries remain, so a single large entry still makes progress.
    /// Returns true while entries remain.
    pub fn readBatch(
        self: *Replay,
        j: *const Journal,
        ctx: anytype,
        comptime cb: fn (@TypeOf(ctx), u64, Kind, std.json.ObjectMap) void,
        budget: usize,
    ) !bool {
        if (self.done or !j.exists) return false;
        const a = j.allocator;
        var file = std.Io.Dir.cwd().openFile(j.io, j.path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                self.done = true;
                return false;
            },
            else => return err,
        };
        defer file.close(j.io);
        var read_buf: [16 * 1024]u8 = undefined;
        var fr = file.reader(j.io, &read_buf);
        fr.seekTo(self.offset) catch |err| switch (err) {
            error.Unseekable => {
                // A file that cannot resume is replayed as a whole next time.
                self.done = true;
                return false;
            },
            else => return err,
        };

        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        var line_buf: std.Io.Writer.Allocating = .init(a);
        defer line_buf.deinit();

        var handed_out: usize = 0;
        while (true) {
            const more = try readLine(&fr.interface, &line_buf);
            const raw = line_buf.written();
            self.offset += raw.len + @as(u64, @intFromBool(more));
            const line = std.mem.trim(u8, raw, " \r\t");
            if (line.len > 0) {
                if (quickId(line)) |id| if (self.set.contains(id)) {
                    if (std.json.parseFromSlice(std.json.Value, scratch.allocator(), line, .{ .allocate = .alloc_always })) |parsed| {
                        if (parsed.value == .object) {
                            if (Kind.parse(frames.getStringField(parsed.value.object, "type") orelse "")) |kind| {
                                cb(ctx, id, kind, parsed.value.object);
                                handed_out += raw.len;
                            }
                        }
                    } else |_| {}
                    // Keep only the largest line seen so far.
                    _ = scratch.reset(.retain_capacity);
                };
            }
            if (!more) {
                self.done = true;
                break;
            }
            if (handed_out >= budget) break;
        }
        return !self.done;
    }

    /// Like `readBatch`, but hands raw entry lines to `cb` after filtering.
    /// This lets replay skip parsing non-replayable entries and avoids building
    /// a JSON tree only to serialize the same payload again.
    pub fn readBatchRaw(
        self: *Replay,
        j: *const Journal,
        ctx: anytype,
        comptime cb: fn (@TypeOf(ctx), u64, []const u8) void,
        filter: ?*const fn ([]const u8) bool,
        budget: usize,
    ) !bool {
        if (self.done or !j.exists) return false;
        const a = j.allocator;
        var file = std.Io.Dir.cwd().openFile(j.io, j.path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                self.done = true;
                return false;
            },
            else => return err,
        };
        defer file.close(j.io);
        var read_buf: [16 * 1024]u8 = undefined;
        var fr = file.reader(j.io, &read_buf);
        fr.seekTo(self.offset) catch |err| switch (err) {
            error.Unseekable => {
                self.done = true;
                return false;
            },
            else => return err,
        };

        var line_buf: std.Io.Writer.Allocating = .init(a);
        defer line_buf.deinit();

        var scanned: usize = 0;
        while (true) {
            const more = try readLine(&fr.interface, &line_buf);
            const raw = line_buf.written();
            self.offset += raw.len + @as(u64, @intFromBool(more));
            scanned += raw.len;
            const line = std.mem.trim(u8, raw, " \r\t");
            if (line.len > 0) {
                if (quickId(line)) |id| {
                    if (self.set.contains(id) and (filter == null or filter.?(line))) {
                        cb(ctx, id, line);
                    }
                }
            }
            if (!more) {
                self.done = true;
                break;
            }
            if (scanned >= budget) break;
        }
        return !self.done;
    }
};

pub const Loaded = struct {
    header: Header,
    meta: Meta,
};

/// Entry lines start with `{"type":"…","id":N,`; reads N without a full parse.
fn quickId(line: []const u8) ?u64 {
    const key = ",\"id\":";
    const head = line[0..@min(line.len, 96)];
    const at = std.mem.indexOf(u8, head, key) orelse return null;
    var end = at + key.len;
    while (end < line.len and std.ascii.isDigit(line[end])) end += 1;
    if (end == at + key.len) return null;
    return std.fmt.parseInt(u64, line[at + key.len .. end], 10) catch null;
}

fn parseHeader(a: Allocator, obj: std.json.ObjectMap) !Header {
    const id = try a.dupe(u8, frames.getStringField(obj, "id") orelse return error.InvalidHeader);
    errdefer a.free(id);
    const ws = try a.dupe(u8, frames.getStringField(obj, "workspace") orelse ".");
    errdefer a.free(ws);
    const parent: ?[]u8 = if (frames.getStringField(obj, "parent_id")) |p| try a.dupe(u8, p) else null;
    return .{
        .id = id,
        .created_at_ms = frames.getIntField(obj, "created_at_ms") orelse 0,
        .workspace = ws,
        .parent_id = parent,
        .rlm_depth = frames.getIntField(obj, "rlm_depth") orelse 0,
        .inherited_max_depth = std.math.cast(u32, frames.getIntField(obj, "inherited_max_depth") orelse -1),
        .subagent_effort = if (frames.getStringField(obj, "subagent_effort")) |level| std.meta.stringToEnum(frames.SubagentEffort, level) else null,
    };
}

fn optId(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = frames.getIntField(obj, key) orelse return null;
    return if (v >= 0) @intCast(v) else null;
}

pub const redo_conflict_message = "Redo stopped: a file changed after the undo. Resolve the change before retrying.";

pub fn isSpanEvent(event: []const u8) bool {
    return std.mem.eql(u8, event, "trace.span_start") or std.mem.eql(u8, event, "trace.span_end");
}

/// A branch can retain a finish or a parent reference without its start.
pub fn spanHighWater(event: []const u8, payload: ?std.json.ObjectMap) u64 {
    if (!isSpanEvent(event)) return 0;
    const p = payload orelse return 0;
    return @max(optId(p, "span_id") orelse 0, optId(p, "parent_span_id") orelse 0);
}

/// Trace metadata and out-of-band decisions leave the redo target available.
pub fn preservesRedo(event: []const u8) bool {
    return isSpanEvent(event) or std.mem.eql(u8, event, "host.call") or std.mem.eql(u8, event, "mcp.call_end") or
        std.mem.eql(u8, event, "mode.changed") or std.mem.eql(u8, event, "approval.resolved") or std.mem.eql(u8, event, "review.result");
}

fn isTransparentEvent(obj: std.json.ObjectMap) bool {
    const event = frames.getStringField(obj, "event") orelse return false;
    if (preservesRedo(event)) return true;
    // Older daemons persisted a retryable redo conflict as the new leaf.
    if (!std.mem.eql(u8, event, "error")) return false;
    const payload = frames.getObjectField(obj, "payload") orelse return false;
    return std.mem.eql(u8, frames.getStringField(payload, "message") orelse "", redo_conflict_message);
}

fn parseNode(a: Allocator, obj: std.json.ObjectMap, kind: Kind) !Node {
    var node: Node = .{
        .id = optId(obj, "id") orelse return error.MissingId,
        .parent = optId(obj, "parent_id"),
        .kind = kind,
    };
    errdefer node.deinit(a);
    switch (kind) {
        .semantic => if (obj.get("record")) |record| {
            node.semantic = try frames.stringifyValue(a, record);
        },
        .event => node.flag = isTransparentEvent(obj),
        .turn => {
            if (frames.getStringField(obj, "files")) |s| node.sha = try a.dupe(u8, s);
            if (frames.getStringField(obj, "label")) |l| node.label = try a.dupe(u8, l);
            node.flag = frames.getBoolField(obj, "kernel") orelse false;
        },
        .undo => {
            node.target = optId(obj, "target") orelse return error.MissingTarget;
            node.from_leaf = optId(obj, "from_leaf");
            if (frames.getStringField(obj, "files_to")) |s| node.files_to = try a.dupe(u8, s);
            if (frames.getStringField(obj, "files_from")) |s| node.sha = try a.dupe(u8, s);
            node.flag = frames.getBoolField(obj, "restore_files") orelse true;
        },
        .redo => node.target = optId(obj, "undo") orelse return error.MissingTarget,
        else => {},
    }
    return node;
}

/// Reads only the header line of a session file.
pub fn readHeader(a: Allocator, io: std.Io, path: []const u8) !Header {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var read_buf: [4096]u8 = undefined;
    var fr = file.reader(io, &read_buf);
    return readHeaderFrom(a, &fr.interface);
}

/// Fills `line` and consumes its delimiter. At EOF, `line` holds any final unterminated bytes.
fn readLine(reader: *std.Io.Reader, line: *std.Io.Writer.Allocating) !bool {
    line.clearRetainingCapacity();
    _ = reader.streamDelimiter(&line.writer, '\n') catch |err| switch (err) {
        error.EndOfStream => return false,
        else => return err,
    };
    reader.toss(1);
    return true;
}

pub fn readHeaderFrom(a: Allocator, reader: *std.Io.Reader) !Header {
    var line_buf: std.Io.Writer.Allocating = .init(a);
    defer line_buf.deinit();
    _ = try readLine(reader, &line_buf);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, line_buf.written(), .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidHeader;
    const obj = parsed.value.object;
    if (!std.mem.eql(u8, frames.getStringField(obj, "type") orelse "", "session")) return error.InvalidHeader;
    return parseHeader(a, obj);
}

pub const canonicalWorkspace = @import("../../core/fs.zig").canonicalWorkspace;
pub const sameWorkspace = @import("../../core/fs.zig").sameWorkspace;

/// Reads a root journal in append order, including entries off the active branch.
pub fn traceJson(a: Allocator, io: std.Io, reader: *std.Io.Reader, id: []const u8, workspace: []const u8, max_bytes: usize) ![]u8 {
    var header = try readHeaderFrom(a, reader);
    defer header.deinit(a);
    if (header.parent_id != null or !std.mem.eql(u8, header.id, id) or !sameWorkspace(a, io, header.workspace, workspace))
        return error.UnknownSession;

    var buffer: std.Io.Writer.Allocating = .init(a);
    errdefer buffer.deinit();
    var out: std.json.Stringify = .{ .writer = &buffer.writer };
    try out.beginObject();
    try out.objectField("entries");
    try out.beginArray();
    var line: std.Io.Writer.Allocating = .init(a);
    defer line.deinit();
    var more = true;
    while (more) {
        if (buffer.written().len > max_bytes) return error.TraceTooLarge;
        more = try readLine(reader, &line);
        const bytes = line.written();
        if (bytes.len == 0) continue;
        var parsed = std.json.parseFromSlice(std.json.Value, a, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue, // Ignore invalid rows, including a torn crash tail.
        };
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const obj = parsed.value.object;
        const type_name = frames.getStringField(obj, "type") orelse continue;
        const entry_id = optId(obj, "id") orelse continue;
        if (std.mem.eql(u8, type_name, "event") and std.mem.eql(u8, frames.getStringField(obj, "event") orelse "", "ptc.exec_end")) {
            if (obj.getPtr("payload")) |payload| {
                if (payload.* == .object and payload.object.orderedRemove("vars")) {
                    try out.write(parsed.value);
                    continue;
                }
            }
        }
        const kind = Kind.parse(type_name);
        if (kind) |k| switch (k) {
            .compaction, .undo, .redo, .branch_summary => {
                // Capture fields before mutating the map: adding keys may
                // reallocate the ObjectMap backing storage held by `obj`.
                const after_bytes = frames.getIntField(obj, "after_bytes");
                const summary_text = frames.getStringField(obj, "summary");
                const notice_text = frames.getStringField(obj, "notice");
                // Keep the native state and retained tools on disk for resume.
                // Neither their opaque tokens nor inline images belong in trace exports.
                if (k == .compaction) {
                    // Export only sizes/counts for the post-compaction window so
                    // trace math can distinguish summary, retained and native rows.
                    const arena_a = parsed.arena.allocator();
                    const sum_item = try summaryItem(a, summary_text orelse "");
                    defer a.free(sum_item);
                    const sum_bytes = contextBytes(sum_item);
                    var retained_items: i64 = 0;
                    var retained_bytes: i64 = 0;
                    if (obj.get("retained")) |rv| if (rv == .array) for (rv.array.items) |item| {
                        const ser = frames.stringifyValue(a, item) catch continue;
                        defer a.free(ser);
                        retained_items += 1;
                        retained_bytes += @intCast(contextBytes(ser));
                    };
                    var native_bytes: i64 = 0;
                    if (obj.get("native")) |nv| {
                        const ser = frames.stringifyValue(a, nv) catch "";
                        if (ser.len > 0) {
                            defer a.free(ser);
                            native_bytes = @intCast(contextBytes(ser));
                        }
                    }
                    try parsed.value.object.put(arena_a, "after_items", .{ .integer = 1 + retained_items + @as(i64, @intFromBool(native_bytes > 0)) });
                    try parsed.value.object.put(arena_a, "summary_bytes", .{ .integer = @intCast(sum_bytes) });
                    try parsed.value.object.put(arena_a, "retained_items", .{ .integer = retained_items });
                    try parsed.value.object.put(arena_a, "retained_bytes", .{ .integer = retained_bytes });
                    try parsed.value.object.put(arena_a, "native_bytes", .{ .integer = native_bytes });
                    _ = parsed.value.object.orderedRemove("native");
                    _ = parsed.value.object.orderedRemove("retained");
                }
                // Reconstruct the replacement summary or developer notice exactly as on attach.
                const text_item = switch (k) {
                    .compaction => if (after_bytes == null) try summaryItem(a, summary_text orelse "") else null,
                    .branch_summary => if (summary_text) |summary| try messageItem(a, "user", summary) else null,
                    else => if (notice_text) |text| try messageItem(a, "developer", text) else null,
                };
                if (text_item) |item| {
                    defer a.free(item);
                    try parsed.value.object.put(parsed.arena.allocator(), "context_bytes", .{ .integer = @intCast(contextBytes(item)) });
                }
                try out.write(parsed.value);
                continue;
            },
            .event => {
                const event_name = frames.getStringField(obj, "event") orelse "";
                var custom_item: ?[]u8 = null;
                defer if (custom_item) |item| a.free(item);
                if (std.mem.eql(u8, event_name, "session.custom_message")) {
                    if (obj.get("payload")) |payload| if (payload == .object) {
                        if (payload.object.get("message")) |msg| {
                            custom_item = customMessageItem(a, msg) catch null;
                        }
                    };
                }
                if (custom_item) |item| {
                    try parsed.value.object.put(parsed.arena.allocator(), "context_bytes", .{ .integer = @intCast(contextBytes(item)) });
                    try out.write(parsed.value);
                } else try out.print("{s}", .{bytes});
                continue;
            },
            .turn => {
                try out.print("{s}", .{bytes});
                continue;
            },
            else => {},
        };
        try out.beginObject();
        try out.objectField("id");
        try out.write(entry_id);
        try out.objectField("parent_id");
        try out.write(optId(obj, "parent_id"));
        try out.objectField("type");
        try out.write(type_name);
        try out.objectField("ts_ms");
        try out.write(frames.getIntField(obj, "ts_ms"));
        if (kind == .item) {
            if (obj.get("item")) |item| {
                const serialized = try frames.stringifyValue(a, item);
                defer a.free(serialized);
                try out.objectField("context_bytes");
                try out.write(contextBytes(serialized));
                try out.objectField("context_kind");
                const item_kind = if (item == .object) frames.getStringField(item.object, "type") orelse frames.getStringField(item.object, "role") else null;
                try out.write(item_kind orelse "other");
            }
        } else if (kind == .usage) {
            inline for (.{ "input_tokens", "output_tokens" }) |key| {
                if (frames.getIntField(obj, key)) |tokens| {
                    try out.objectField(key);
                    try out.write(tokens);
                }
            }
        }
        try out.endObject();
    }
    try out.endArray();
    try out.endObject();
    if (buffer.written().len > max_bytes) return error.TraceTooLarge;
    return buffer.toOwnedSlice();
}

test "trace size limit counts the projected payload including its closing delimiters" {
    const journal =
        \\{"type":"session","id":"test","workspace":"/ws"}
        \\{"type":"item","id":1,"parent_id":null,"ts_ms":12,"item":{"content":"private model history is excluded from the size"}}
    ;
    const expected =
        \\{"entries":[{"id":1,"parent_id":null,"type":"item","ts_ms":12,"context_bytes":61,"context_kind":"other"}]}
    ;
    const a = std.testing.allocator;
    var reader: std.Io.Reader = .fixed(journal);
    const result = try traceJson(a, std.testing.io, &reader, "test", "/ws", expected.len);
    defer a.free(result);
    try std.testing.expectEqualStrings(expected, result);
    reader = .fixed(journal);
    try std.testing.expectError(error.TraceTooLarge, traceJson(a, std.testing.io, &reader, "test", "/ws", expected.len - 1));
}

/// `{"role":…,"content":…}` — a Responses API message input item.
pub fn messageItem(a: Allocator, role: []const u8, text: []const u8) ![]u8 {
    var o = try frames.JsonObject.init(a);
    defer o.deinit();
    try o.str("role", role);
    try o.str("content", text);
    return o.finish();
}

/// Model item for a `session.custom_message` row. Never promote a
/// caller-supplied role or arbitrary tool blocks to instructions: custom
/// content is user-level input, even when display=false.
pub fn customMessageItem(a: Allocator, row: std.json.Value) ![]u8 {
    const values = @import("../../core/values.zig");
    const content = values.field(row, "content");
    if (content != .array) return messageItem(a, "user", values.text(row, "content"));
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"role\":\"user\",\"content\":[");
    var first = true;
    for (content.array.items) |block| {
        const kind = values.text(block, "type");
        if (values.eq(kind, "image")) {
            const url = try a.print("data:{s};base64,{s}", .{ values.text(block, "mimeType"), values.text(block, "data") });
            defer a.free(url);
            _ = @import("../../core/image_url.zig").Image.parse(url) catch continue;
            if (!first) try w.writeByte(',');
            try std.json.Stringify.value(.{ .type = "input_image", .image_url = url }, .{}, w);
        } else {
            const text = if (block == .string) block.string else if (values.eq(kind, "text") or values.eq(kind, "input_text")) values.text(block, "text") else continue;
            if (!first) try w.writeByte(',');
            try std.json.Stringify.value(.{ .type = "input_text", .text = text }, .{}, w);
        }
        first = false;
    }
    if (first) return messageItem(a, "user", "");
    try w.writeAll("]}");
    return out.toOwnedSlice();
}

// Base64 is transport encoding. Count image metadata toward the text compaction budget.
pub fn contextBytes(item: []const u8) usize {
    const prefix = "\"image_url\":\"data:image/";
    var rest = item;
    var size = item.len;
    while (std.mem.indexOf(u8, rest, prefix)) |start| {
        rest = rest[start + prefix.len ..];
        const end = std.mem.indexOfScalar(u8, rest, '"') orelse break;
        size -= end;
        rest = rest[end + 1 ..];
    }
    return size;
}

pub fn summaryItem(a: Allocator, summary: []const u8) ![]u8 {
    const body = try std.fmt.allocPrint(a, "[Summary of the earlier conversation]\n{s}", .{summary});
    defer a.free(body);
    return messageItem(a, "user", body);
}

/// Prefix of `s` at most `max` bytes long that does not split a UTF-8 sequence.
pub fn utf8Prefix(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return s[0..n];
}

test "quickId reads the id of an entry line" {
    try std.testing.expectEqual(@as(?u64, 42), quickId("{\"type\":\"item\",\"id\":42,\"parent_id\":41}"));
    try std.testing.expectEqual(@as(?u64, null), quickId("{\"type\":\"session\",\"id\":\"sess-a\"}"));
}

test "Journal.load folds metadata, sums usage, and truncates torn last line" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp_buf: [128]u8 = undefined;
    const tmp_dir = try std.fmt.bufPrint(&tmp_buf, "/tmp/pylon_journal_{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    const path = try std.fmt.allocPrint(a, "{s}/sess-1.jsonl", .{tmp_dir});
    defer a.free(path);

    {
        var j = try Journal.init(a, io, path);
        defer j.deinit();
        try j.appendLine("{\"type\":\"session\",\"id\":\"sess-1\",\"created_at_ms\":1000,\"workspace\":\"/ws\",\"parent_id\":null,\"rlm_depth\":0}");
        try j.appendLine("{\"type\":\"session_info\",\"id\":1,\"parent_id\":null,\"ts_ms\":1001,\"title\":\"first\",\"title_auto\":true,\"first_prompt\":\"hello\"}");
        try j.appendLine("{\"type\":\"usage\",\"id\":2,\"parent_id\":1,\"ts_ms\":1002,\"input_tokens\":10,\"output_tokens\":5}");
        try j.appendLine("{\"type\":\"usage\",\"id\":3,\"parent_id\":2,\"ts_ms\":1003,\"input_tokens\":20,\"output_tokens\":15}");

        var file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
        defer file.close(io);
        const end_pos = try file.length(io);
        var buf: [64]u8 = undefined;
        var fw = file.writer(io, &buf);
        try fw.seekTo(end_pos);
        try fw.interface.writeAll("{\"type\":\"item\",\"id\":4,"); // torn crash tail without newline
        try fw.interface.flush();
    }

    var j2 = try Journal.init(a, io, path);
    defer j2.deinit();
    var loaded = try j2.load();
    defer loaded.header.deinit(a);
    defer loaded.meta.deinit(a);

    try std.testing.expectEqualStrings("sess-1", loaded.header.id);
    try std.testing.expectEqualStrings("first", loaded.meta.title.?);
    try std.testing.expectEqualStrings("hello", loaded.meta.first_prompt.?);
    try std.testing.expectEqual(@as(u64, 30), loaded.meta.usage.own.input_tokens);
    try std.testing.expectEqual(@as(u64, 20), loaded.meta.usage.own.output_tokens);
    try std.testing.expectEqual(2, loaded.meta.usage.own.unpriced_requests);
    try std.testing.expectEqualStrings("unknown", loaded.meta.usage.models.items[0].model);
    try std.testing.expectEqual(@as(?u64, 3), j2.leaf());

    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024));
    defer a.free(raw);
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"id\":4") == null);
    try std.testing.expect(std.mem.endsWith(u8, raw, "\n"));
}

test "Journal tree tracks undo/redo chain and clears redo on new turn" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var j = try Journal.init(a, io, "/tmp/unused.jsonl");
    defer j.deinit();

    try j.add(.{ .id = 1, .parent = null, .kind = .turn });
    try j.add(.{ .id = 2, .parent = 1, .kind = .item });
    try j.add(.{ .id = 3, .parent = 2, .kind = .turn });
    try j.add(.{ .id = 4, .parent = 3, .kind = .item });
    try std.testing.expectEqual(@as(u64, 2), j.turnCount());
    try std.testing.expect(j.redoTarget() == null);

    // Undo turn #3 (parent 2) from leaf 4.
    try j.add(.{ .id = 5, .parent = 2, .kind = .undo, .target = 3, .from_leaf = 4 });
    try std.testing.expectEqual(@as(u64, 1), j.turnCount());
    try std.testing.expectEqual(@as(u64, 5), j.redoTarget().?.id);

    // Undo turn #1 (parent null) from leaf 5.
    try j.add(.{ .id = 6, .parent = null, .kind = .undo, .target = 1, .from_leaf = 5 });
    try std.testing.expectEqual(@as(u64, 0), j.turnCount());
    try std.testing.expectEqual(@as(u64, 6), j.redoTarget().?.id);

    var chain = try j.redoChain(a);
    defer chain.deinit(a);
    try std.testing.expect(chain.contains(6));
    try std.testing.expect(chain.contains(5));

    // Redo undo #6 -> back to 5.
    try j.add(.{ .id = 7, .parent = 5, .kind = .redo, .target = 6 });
    try std.testing.expectEqual(@as(u64, 1), j.turnCount());
    try std.testing.expectEqual(@as(u64, 5), j.redoTarget().?.id);

    // New turn under 7 invalidates redo.
    try j.add(.{ .id = 8, .parent = 7, .kind = .turn });
    try std.testing.expectEqual(@as(u64, 2), j.turnCount());
    try std.testing.expect(j.redoTarget() == null);
}

test "replay streams the captured path in bounded batches without gaps or duplicates" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp_buf: [160]u8 = undefined;
    const tmp_dir = try std.fmt.bufPrint(&tmp_buf, "/tmp/pylon_replay_{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    const path = try std.fmt.allocPrint(a, "{s}/sess-replay.jsonl", .{tmp_dir});
    defer a.free(path);

    var j = try Journal.init(a, io, path);
    defer j.deinit();
    try j.appendLine("{\"type\":\"session\",\"id\":\"sess-replay\",\"created_at_ms\":1000,\"workspace\":\"/ws\",\"parent_id\":null,\"rlm_depth\":0}");
    var id: u64 = 1;
    while (id <= 60) : (id += 1) {
        var parent_buf: [24]u8 = undefined;
        const parent = if (id == 1) "null" else try std.fmt.bufPrint(&parent_buf, "{d}", .{id - 1});
        const line = if (id % 3 == 0)
            try std.fmt.allocPrint(a, "{{\"type\":\"event\",\"id\":{d},\"parent_id\":{s},\"ts_ms\":{d},\"event\":\"llm.text_delta\",\"payload\":{{\"delta\":\"chunk {d}\"}}}}", .{ id, parent, 1000 + id, id })
        else
            try std.fmt.allocPrint(a, "{{\"type\":\"item\",\"id\":{d},\"parent_id\":{s},\"ts_ms\":{d},\"item\":{{\"role\":\"assistant\",\"content\":\"hello {d}\"}}}}", .{ id, parent, 1000 + id, id });
        defer a.free(line);
        try j.appendLine(line);
    }
    // Branch off entry 20: 21..60 leave the active path, so replay must skip them.
    try j.appendLine("{\"type\":\"item\",\"id\":61,\"parent_id\":20,\"ts_ms\":2000,\"item\":{\"role\":\"assistant\",\"content\":\"branch\"}}");

    var loaded = try j.load();
    defer loaded.header.deinit(a);
    defer loaded.meta.deinit(a);
    try std.testing.expectEqual(@as(?u64, 61), j.leaf());

    var expected: std.ArrayList(u64) = .empty;
    defer expected.deinit(a);
    var e: u64 = 1;
    while (e <= 20) : (e += 1) try expected.append(a, e);
    try expected.append(a, 61);

    const Collector = struct {
        seen: *std.ArrayList(u64),
        fn each(c: *@This(), entry_id: u64, _: Kind, _: std.json.ObjectMap) void {
            c.seen.append(std.testing.allocator, entry_id) catch unreachable;
        }
    };

    // A budget smaller than any entry yields one entry per batch and resumes
    // at the exact next line: the writer can pace a long replay.
    {
        var replay = Replay.init(try j.pathSet(a));
        defer replay.deinit(a);
        var seen: std.ArrayList(u64) = .empty;
        defer seen.deinit(a);
        var ctx = Collector{ .seen = &seen };
        var batches: usize = 0;
        var largest: usize = 0;
        while (true) {
            const before = seen.items.len;
            const more = try replay.readBatch(&j, &ctx, Collector.each, 1);
            batches += 1;
            largest = @max(largest, seen.items.len - before);
            if (!more) break;
        }
        // One entry per batch. The batch that hands out the last entry cannot
        // see EOF yet, so the writer performs at most one more (empty) read.
        try std.testing.expect(batches == expected.items.len or batches == expected.items.len + 1);
        try std.testing.expectEqual(@as(usize, 1), largest);
        try std.testing.expectEqualSlices(u64, expected.items, seen.items);
    }

    // One generous batch replays everything in file order.
    {
        var replay = Replay.init(try j.pathSet(a));
        defer replay.deinit(a);
        var seen: std.ArrayList(u64) = .empty;
        defer seen.deinit(a);
        var ctx = Collector{ .seen = &seen };
        try std.testing.expect(!try replay.readBatch(&j, &ctx, Collector.each, 1 << 20));
        try std.testing.expectEqualSlices(u64, expected.items, seen.items);
    }

    // Entries appended after the boundary belong to the live stream: replaying
    // must neither lose nor duplicate them.
    {
        var replay = Replay.init(try j.pathSet(a));
        defer replay.deinit(a);
        var seen: std.ArrayList(u64) = .empty;
        defer seen.deinit(a);
        var ctx = Collector{ .seen = &seen };
        _ = try replay.readBatch(&j, &ctx, Collector.each, 1);
        try j.appendLine("{\"type\":\"item\",\"id\":62,\"parent_id\":61,\"ts_ms\":2001,\"item\":{\"role\":\"assistant\",\"content\":\"live\"}}");
        while (try replay.readBatch(&j, &ctx, Collector.each, 1 << 20)) {}
        try std.testing.expectEqualSlices(u64, expected.items, seen.items);
    }
}

test "an older journal with a persisted redo conflict can be retried" {
    const a = std.testing.allocator;
    var journal = try Journal.init(a, std.testing.io, "/tmp/unused.jsonl");
    defer journal.deinit();
    try journal.add(.{ .kind = .undo, .id = 1 });
    var old = try std.json.parseFromSlice(std.json.Value, a,
        \\{"id":2,"parent_id":1,"event":"error","payload":{"message":"Redo stopped: a file changed after the undo. Resolve the change before retrying."}}
    , .{});
    defer old.deinit();
    try journal.add(try parseNode(a, old.value.object, .event));
    try std.testing.expectEqual(@as(u64, 1), journal.redoTarget().?.id);
    var retained = try journal.redoChain(a);
    defer retained.deinit(a);
    try std.testing.expect(retained.contains(1));
}

test "a late approval decision preserves the undo target and its snapshots" {
    const a = std.testing.allocator;
    var j = try Journal.init(a, std.testing.io, "/tmp/unused.jsonl");
    defer j.deinit();
    try j.add(.{ .id = 1, .kind = .undo });
    var row = try std.json.parseFromSlice(std.json.Value, a,
        \\{"id":2,"parent_id":1,"event":"approval.resolved","payload":{"decision":"cancelled"}}
    , .{});
    defer row.deinit();
    try j.add(try parseNode(a, row.value.object, .event));
    try std.testing.expectEqual(1, j.redoTarget().?.id);
    var chain = try j.redoChain(a);
    defer chain.deinit(a);
    try std.testing.expect(chain.contains(1));
}

test "Journal.load fast path keeps compact event and item index fields" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp_buf: [160]u8 = undefined;
    const tmp_dir = try std.fmt.bufPrint(&tmp_buf, "/tmp/pylon_fast_{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    const path = try std.fmt.allocPrint(a, "{s}/sess.jsonl", .{tmp_dir});
    defer a.free(path);

    var j = try Journal.init(a, io, path);
    defer j.deinit();
    try j.appendLine("{\"type\":\"session\",\"id\":\"sess-fast\",\"created_at_ms\":10,\"workspace\":\"/ws\",\"parent_id\":null,\"rlm_depth\":0}");
    try j.appendLine("{\"type\":\"event\",\"id\":1,\"parent_id\":null,\"ts_ms\":1000,\"event\":\"hook.executed\",\"payload\":{\"command\":\"echo \\\"}\\\" && {x}\",\"nested\":{\"a\":[1,2]}}}");
    try j.appendLine("{\"type\":\"event\",\"id\":2,\"parent_id\":1,\"ts_ms\":1002,\"event\":\"host.call\",\"payload\":{\"tool\":\"fs.read\"}}");
    try j.appendLine("{\"type\":\"item\",\"id\":3,\"parent_id\":2,\"ts_ms\":1003,\"item\":{\"role\":\"user\",\"content\":\"hi\"}}");
    try j.appendLine("{\"type\":\"event\",\"id\":4,\"parent_id\":3,\"ts_ms\":1004,\"event\":\"trace.span_end\",\"payload\":{\"span_id\":77}}");

    var loaded = try j.load();
    defer loaded.header.deinit(a);
    defer loaded.meta.deinit(a);
    try std.testing.expectEqual(@as(?u64, 4), j.leaf());
    try std.testing.expectEqual(Kind.event, j.get(1).?.kind);
    try std.testing.expect(!j.get(1).?.flag);
    try std.testing.expect(j.get(2).?.flag); // host.call preserves redo
    try std.testing.expectEqual(Kind.item, j.get(3).?.kind);
    try std.testing.expectEqual(@as(?u64, 2), j.get(3).?.parent);
    try std.testing.expectEqual(@as(u64, 77), loaded.meta.max_span_id);
    try std.testing.expectEqual(@as(i64, 1004), loaded.meta.updated_at_ms);
}

test "compactReplayEvent extracts an event name and raw payload without parsing" {
    const line = "{\"type\":\"event\",\"id\":7,\"parent_id\":6,\"ts_ms\":123,\"event\":\"hook.executed\",\"payload\":{\"command\":\"echo \\\"}\\\"\",\"nested\":{\"x\":1}}}";
    const ev = compactReplayEvent(line).?;
    try std.testing.expectEqualStrings("hook.executed", ev.event);
    try std.testing.expectEqualStrings("{\"command\":\"echo \\\"}\\\"\",\"nested\":{\"x\":1}}", ev.payload);
    try std.testing.expect(compactReplayEvent("{\"type\":\"item\",\"id\":1,\"parent_id\":null,\"ts_ms\":1,\"item\":{}}") == null);
    try std.testing.expect(compactReplayEvent("{\"type\":\"event\",\"id\":7,\"parent_id\":6,\"ts_ms\":123,\"event\":\"hook.executed\",\"payload\":{\"x\":1}") == null);
}
