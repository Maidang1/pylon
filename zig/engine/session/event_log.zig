const std = @import("std");
const frames = @import("../../core/protocol/frames.zig");
const journal_mod = @import("journal.zig");
const spans = @import("../../core/protocol/spans.zig");
const Session = @import("session.zig").Session;
const Allocator = std.mem.Allocator;
const Journal = journal_mod.Journal;
const Node = journal_mod.Node;

/// Parent of a new entry: the current leaf, or an explicit entry (undo/redo).
pub const ParentRef = union(enum) {
    leaf,
    at: ?u64,
};

/// Bytes of history `republish` reads per batch while holding the file lock.
const REPUBLISH_BATCH_BYTES = 256 * 1024;

pub const EventLog = struct {
    /// Acquired after Session.mutex when an operation needs both. Attach captures
    /// the replay cursor and installs the live subscription under this same lock.
    mutex: std.Io.Mutex = .init,
    journal: Journal,
    seq: u64 = 0,
    degraded: std.atomic.Value(bool) = .init(false),
    semantic_disabled: std.atomic.Value(bool) = .init(false),
    updated_at_ms: i64,
    initial_mode: frames.PermissionMode,

    pub fn init(a: Allocator, io: std.Io, path: []const u8, created_at_ms: i64, mode: frames.PermissionMode) !EventLog {
        return .{ .journal = try Journal.init(a, io, path), .updated_at_ms = created_at_ms, .initial_mode = mode };
    }

    pub fn deinit(self: *EventLog) void {
        self.journal.deinit();
    }

    pub fn load(self: *EventLog) !journal_mod.Loaded {
        const loaded = try self.journal.load();
        // Older copies compacted journal IDs while retaining span ancestry.
        self.seq = @max(self.journal.max_id, loaded.meta.max_span_id);
        self.updated_at_ms = @max(loaded.meta.updated_at_ms, loaded.header.created_at_ms);
        return loaded;
    }

    /// Incremental replay state handed to a client writer (see `beginReplayLocked`).
    pub const Replay = journal_mod.Replay;

    pub fn updatedAtMs(self: *EventLog) i64 {
        self.mutex.lockUncancelable(self.journal.io);
        defer self.mutex.unlock(self.journal.io);
        return self.updated_at_ms;
    }

    pub fn turnCount(self: *EventLog) u64 {
        self.mutex.lockUncancelable(self.journal.io);
        defer self.mutex.unlock(self.journal.io);
        return self.journal.turnCount();
    }

    pub fn redoAvailable(self: *EventLog) bool {
        self.mutex.lockUncancelable(self.journal.io);
        defer self.mutex.unlock(self.journal.io);
        return self.journal.redoTarget() != null;
    }

    /// Reserves the next id (= seq) for an entry written later with `.id` set.
    pub fn reserveId(self: *EventLog) u64 {
        self.mutex.lockUncancelable(self.journal.io);
        defer self.mutex.unlock(self.journal.io);
        self.seq += 1;
        return self.seq;
    }

    pub fn leafId(self: *EventLog) ?u64 {
        self.mutex.lockUncancelable(self.journal.io);
        defer self.mutex.unlock(self.journal.io);
        return self.journal.leaf();
    }

    pub fn messagesJson(self: *EventLog, role: ?[]const u8, start: i64, limit: i64) ![]u8 {
        self.mutex.lockUncancelable(self.journal.io);
        defer self.mutex.unlock(self.journal.io);
        return @import("messages.zig").read(&self.journal, role, start, limit);
    }

    pub fn searchHistoryJson(self: *EventLog, query: []const u8, role: ?[]const u8, limit: i64) ![]u8 {
        self.mutex.lockUncancelable(self.journal.io);
        defer self.mutex.unlock(self.journal.io);
        return @import("messages.zig").search(&self.journal, query, role, limit);
    }

    /// Writes the header line the first time anything is recorded.
    /// Caller holds the log mutex.
    fn ensureFileLocked(self: *EventLog, s: *Session) !void {
        if (s.rt.paths.temporary_state != null or self.journal.exists) return;
        var o = try frames.JsonObject.init(self.journal.allocator);
        defer o.deinit();
        try o.str("type", "session");
        try o.str("id", s.id);
        try o.int("created_at_ms", s.created_at_ms);
        try o.str("workspace", s.workspace.path);
        try o.optStr("parent_id", if (s.parent) |p| p.id else null);
        try o.int("rlm_depth", s.depth);
        if (s.parent != null) try o.int("inherited_max_depth", s.maxDepth());
        if (s.root_subagent_effort) |level| try o.str("subagent_effort", @tagName(level));
        const line = try o.finish();
        defer self.journal.allocator.free(line);
        try self.journal.appendLine(line);
        self.journal.exists = true;
    }

    pub fn appendEntry(self: *EventLog, s: *Session, node: Node, extra: []const u8, parent: ParentRef) !u64 {
        self.mutex.lockUncancelable(self.journal.io);
        defer self.mutex.unlock(self.journal.io);
        return self.appendEntryLocked(s, node, extra, parent);
    }

    /// Appends one entry: `{"type","id","parent_id","ts_ms"}` followed by the
    /// members of `extra` (a JSON object). Takes ownership of the node's
    /// strings. Uses `node.id` when set, else the next seq. Caller holds the log mutex.
    pub fn appendEntryLocked(self: *EventLog, s: *Session, node: Node, extra: []const u8, parent: ParentRef) !u64 {
        {
            var owned = node;
            errdefer owned.deinit(self.journal.allocator);
            try self.ensureFileLocked(s);
            if (s.parent == null and self.initial_mode != .ask and self.journal.leaf() == null) {
                const meta = try std.json.Stringify.valueAlloc(self.journal.allocator, .{ .mode = self.initial_mode.toString() }, .{});
                defer self.journal.allocator.free(meta);
                _ = try self.writeEntryLocked(s, .{ .kind = .session_info }, meta, .leaf);
            }
        }
        return self.writeEntryLocked(s, node, extra, parent);
    }

    fn writeEntryLocked(self: *EventLog, s: *Session, node: Node, extra: []const u8, parent: ParentRef) !u64 {
        const a = self.journal.allocator;
        var n = node;
        var transferred = false;
        errdefer if (!transferred) n.deinit(a);
        if (n.id == 0) {
            self.seq += 1;
            n.id = self.seq;
        }
        n.parent = switch (parent) {
            .leaf => self.journal.leaf(),
            .at => |p| p,
        };
        const now = s.rt.nowMs();

        var aw: std.Io.Writer.Allocating = .init(a);
        defer aw.deinit();
        try journal_mod.writeEntry(&aw.writer, n.kind, n.id, n.parent, now, extra);

        if (s.rt.paths.temporary_state == null) try self.journal.appendLine(aw.written());

        const id = n.id;
        transferred = true;
        try self.journal.add(n);
        self.updated_at_ms = now;
        return id;
    }

    /// Captures the replay boundary: the entries on the current path at this
    /// moment. Events appended afterwards publish to the live stream, so replay
    /// and live frames never overlap and leave no gap. Caller holds the log mutex.
    pub fn beginReplayLocked(self: *EventLog) !Replay {
        return Replay.init(try self.journal.pathSet(self.journal.allocator));
    }

    /// Appends up to `budget` bytes of replay frames (oldest first) to `out` and
    /// returns true while entries remain. The file lock is held only for the
    /// bounded read; the caller writes the frames outside every session lock.
    /// Frames belong to the session allocator.
    pub fn replayBatch(self: *EventLog, session_id: []const u8, replay: *Replay, out: *std.ArrayList([]u8), budget: usize) !bool {
        self.mutex.lockUncancelable(self.journal.io);
        defer self.mutex.unlock(self.journal.io);
        return self.replayBatchLocked(session_id, replay, out, budget);
    }

    pub fn replayBatchLocked(self: *EventLog, session_id: []const u8, replay: *Replay, out: *std.ArrayList([]u8), budget: usize) !bool {
        const Ctx = struct {
            allocator: Allocator,
            session_id: []const u8,
            out: *std.ArrayList([]u8),
            failed: bool = false,
            fn push(c: *@This(), frame: []u8) void {
                c.out.append(c.allocator, frame) catch {
                    c.allocator.free(frame);
                    c.failed = true;
                };
            }
            fn each(c: *@This(), id: u64, line: []const u8) void {
                if (journal_mod.compactReplayEvent(line)) |compact| {
                    // Pending requests are re-sent from live state after replay.
                    if (std.mem.eql(u8, compact.event, "approval.request")) return;
                    const frame = frames.formatEnvelope(c.allocator, compact.event, c.session_id, id, compact.payload) catch {
                        c.failed = true;
                        return;
                    };
                    c.push(frame);
                    return;
                }
                var parsed = std.json.parseFromSlice(std.json.Value, c.allocator, line, .{}) catch return;
                defer parsed.deinit();
                if (parsed.value != .object) return;
                const kind = journal_mod.Kind.parse(frames.getStringField(parsed.value.object, "type") orelse "") orelse return;
                const frame = (replayFrame(c.allocator, c.session_id, id, kind, parsed.value.object) catch {
                    c.failed = true;
                    return;
                }) orelse return;
                c.push(frame);
            }
        };
        var ctx = Ctx{ .allocator = self.journal.allocator, .session_id = session_id, .out = out };
        const more = try replay.readBatchRaw(&self.journal, &ctx, Ctx.each, replayableLine, budget);
        if (ctx.failed) return error.OutOfMemory;
        return more;
    }

    fn replayableLine(line: []const u8) bool {
        const head = "{\"type\":\"";
        if (!std.mem.startsWith(u8, line, head)) return true;
        const rest = line[head.len..];
        const quote = std.mem.indexOfScalar(u8, rest, '"') orelse return true;
        const kind = rest[0..quote];
        if (quote + 1 >= rest.len or rest[quote + 1] != ',') return true;
        return std.mem.eql(u8, kind, "event") or std.mem.eql(u8, kind, "compaction") or
            std.mem.eql(u8, kind, "undo") or std.mem.eql(u8, kind, "redo") or
            std.mem.eql(u8, kind, "branch_summary");
    }

    fn replayFrame(a: Allocator, session_id: []const u8, id: u64, kind: journal_mod.Kind, obj: std.json.ObjectMap) !?[]u8 {
        switch (kind) {
            .event => {
                const event_type = frames.getStringField(obj, "event") orelse return null;
                // Pending requests are re-sent from live state after replay.
                if (std.mem.eql(u8, event_type, "approval.request")) return null;
                const payload = if (obj.get("payload")) |v| try frames.stringifyValue(a, v) else try a.dupe(u8, "{}");
                defer a.free(payload);
                return try frames.formatEnvelope(a, event_type, session_id, id, payload);
            },
            .compaction => {
                var o = try frames.JsonObject.init(a);
                defer o.deinit();
                try o.str("summary", frames.getStringField(obj, "summary") orelse "");
                const payload = try o.finish();
                defer a.free(payload);
                return try frames.formatEnvelope(a, "compact.summary", session_id, id, payload);
            },
            .undo, .redo, .branch_summary => {
                var o = try frames.JsonObject.init(a);
                defer o.deinit();
                try o.str("text", frames.getStringField(obj, if (kind == .branch_summary) "summary" else "notice") orelse "");
                const payload = try o.finish();
                defer a.free(payload);
                return try frames.formatEnvelope(a, "system.notice", session_id, id, payload);
            },
            else => return null,
        }
    }

    /// Allocate and publish under the same lock so sibling operations observe
    /// the same start order in both the live stream and the journal.
    pub fn beginSpan(self: *EventLog, s: *Session, start: spans.Start) spans.Id {
        self.mutex.lockUncancelable(self.journal.io);
        defer self.mutex.unlock(self.journal.io);
        self.seq += 1;
        var event = start;
        event.span_id = self.seq;
        const a = self.journal.allocator;
        const json = frames.encodePayload(a, event) catch |err| {
            std.log.warn("unable to encode span {d}: {s}", .{ event.span_id, @errorName(err) });
            return event.span_id;
        };
        defer a.free(json);
        self.publishEventLocked(s, "trace.span_start", json, true, &.{}) catch |err|
            std.log.warn("unable to publish span {d}: {s}", .{ event.span_id, @errorName(err) });
        return event.span_id;
    }

    /// Assigns the next seq, optionally records the event as an entry of the
    /// session file (its id is the seq), and publishes to subscribed clients.
    pub fn publishEvent(self: *EventLog, s: *Session, event_type: []const u8, payload_json: []const u8, persist: bool) !void {
        return self.publishEventWithImages(s, event_type, payload_json, persist, &.{});
    }

    pub fn publishEventWithImages(self: *EventLog, s: *Session, event_type: []const u8, payload_json: []const u8, persist: bool, images: []const std.json.Value) !void {
        self.mutex.lockUncancelable(self.journal.io);
        defer self.mutex.unlock(self.journal.io);
        return self.publishEventLocked(s, event_type, payload_json, persist, images);
    }

    fn publishEventLocked(self: *EventLog, s: *Session, event_type: []const u8, payload_json: []const u8, persist: bool, images: []const std.json.Value) !void {
        var seq: u64 = undefined;
        var write_err: ?anyerror = null;
        if (persist) {
            seq = self.appendEventLocked(s, event_type, payload_json) catch |err| blk: {
                std.log.warn("event append failed for {s}: {s}", .{ s.id, @errorName(err) });
                write_err = err;
                self.seq += 1;
                break :blk self.seq;
            };
            // Attach captures the path under this lock. An image belongs to
            // this exact journal entry, even across branches and replay batches.
            if (images.len != 0 and write_err == null and s.rt.paths.temporary_state == null) {
                @import("image_replay.zig").save(s, seq, images) catch |err|
                    std.log.warn("Could not save images for event {d}: {s}", .{ seq, @errorName(err) });
            }
        } else {
            self.seq += 1;
            seq = self.seq;
        }
        const frame = try frames.formatEnvelope(self.journal.allocator, event_type, s.id, seq, payload_json);
        defer self.journal.allocator.free(frame);
        s.rt.publish(s.id, frame);
        if (write_err) |err| {
            if (!self.degraded.swap(true, .acq_rel)) {
                self.publishDegradedNoticeLocked(s, err);
            }
        }
    }

    fn publishDegradedNoticeLocked(self: *EventLog, s: *Session, err: anyerror) void {
        const msg = std.fmt.allocPrint(self.journal.allocator, "Could not write the session file ({s}); session changes are not being saved.", .{@errorName(err)}) catch return;
        defer self.journal.allocator.free(msg);
        var o = frames.JsonObject.init(self.journal.allocator) catch return;
        defer o.deinit();
        o.str("message", msg) catch return;
        const payload = o.finish() catch return;
        defer self.journal.allocator.free(payload);
        self.seq += 1;
        const err_frame = frames.formatEnvelope(self.journal.allocator, "error", s.id, self.seq, payload) catch return;
        defer self.journal.allocator.free(err_frame);
        s.rt.publish(s.id, err_frame);
    }

    /// Session mutations acknowledge the write itself. Do not publish an
    /// uncommitted row on a journal error as the best-effort stream does.
    pub fn commitEvent(self: *EventLog, s: *Session, name: []const u8, payload: []const u8) !void {
        self.mutex.lockUncancelable(self.journal.io);
        defer self.mutex.unlock(self.journal.io);
        const seq = try self.appendEventLocked(s, name, payload);
        const frame = try frames.formatEnvelope(self.journal.allocator, name, s.id, seq, payload);
        defer self.journal.allocator.free(frame);
        s.rt.publish(s.id, frame);
    }

    fn appendEventLocked(self: *EventLog, s: *Session, event_type: []const u8, payload_json: []const u8) !u64 {
        var o = try frames.JsonObject.init(self.journal.allocator);
        defer o.deinit();
        try o.str("event", event_type);
        try o.raw("payload", payload_json);
        const extra = try o.finish();
        defer self.journal.allocator.free(extra);
        return self.appendEntryLocked(s, .{ .kind = .event, .flag = journal_mod.preservesRedo(event_type) }, extra, .leaf);
    }

    pub fn appendHistoryItem(self: *EventLog, s: *Session, item_json: []const u8) !void {
        const a = self.journal.allocator;
        var o = try frames.JsonObject.init(a);
        defer o.deinit();
        try o.raw("item", item_json);
        const extra = try o.finish();
        defer a.free(extra);

        const failure = write: {
            self.mutex.lockUncancelable(self.journal.io);
            defer self.mutex.unlock(self.journal.io);
            _ = self.appendEntryLocked(s, .{ .kind = .item }, extra, .leaf) catch |err| {
                self.degraded.store(true, .release);
                break :write err;
            };
            return;
        };
        std.log.warn("history append failed for {s}: {s}", .{ s.id, @errorName(failure) });
        if (std.fmt.allocPrint(a, "Could not write the session file ({s}); this turn is not being saved.", .{@errorName(failure)}) catch null) |msg| {
            defer a.free(msg);
            s.emitEvent(.{ .@"error" = .{ .message = msg } }, false);
        }
        return failure;
    }

    pub fn appendCompaction(self: *EventLog, s: *Session, entry: []const u8, payload: []const u8) !void {
        self.mutex.lockUncancelable(self.journal.io);
        defer self.mutex.unlock(self.journal.io);
        const id = try self.appendEntryLocked(s, .{ .kind = .compaction }, entry, .leaf);
        const frame = try frames.formatEnvelope(s.allocator, "compact.summary", s.id, id, payload);
        defer s.allocator.free(frame);
        s.rt.publish(s.id, frame);
    }

    /// Publish the attached marker and the entire captured path under the log
    /// lock. A concurrent live frame must follow the last replayed frame.
    pub fn republishPath(self: *EventLog, s: *Session) !void {
        self.mutex.lockUncancelable(self.journal.io);
        defer self.mutex.unlock(self.journal.io);
        var o = try frames.JsonObject.init(self.journal.allocator);
        defer o.deinit();
        try o.str("session_id", s.id);
        const json = try o.finish();
        defer self.journal.allocator.free(json);
        const frame = try frames.formatEnvelope(self.journal.allocator, "session.attached", s.id, 0, json);
        defer self.journal.allocator.free(frame);
        s.rt.publish(s.id, frame);
        var replay = try self.beginReplayLocked();
        defer replay.deinit(self.journal.allocator);
        var frames_out: std.ArrayList([]u8) = .empty;
        defer frames_out.deinit(self.journal.allocator);
        while (true) {
            frames_out.clearRetainingCapacity();
            const more = self.replayBatchLocked(s.id, &replay, &frames_out, REPUBLISH_BATCH_BYTES) catch |err| {
                for (frames_out.items) |f| self.journal.allocator.free(f);
                return err;
            };
            for (frames_out.items) |f| {
                defer self.journal.allocator.free(f);
                s.rt.publish(s.id, f);
            }
            if (!more) break;
        }
    }
};
