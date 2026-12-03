const std = @import("std");
const frames = @import("../protocol/frames.zig");
const llm = @import("../llm/responses.zig");
const policy_mod = @import("../policy/policy.zig");
const journal_mod = @import("journal.zig");
const LastCommit = @import("shadow_git.zig").LastCommit;
const Runtime = @import("../runtime.zig").Runtime;
const PtcBridge = @import("../ptc/bridge.zig").PtcBridge;
const shell = @import("../ptc/shell.zig");
const RefineProposal = @import("../harness/harness.zig").RefineProposal;
const reviewer = @import("../agent/reviewer.zig");

const Allocator = std.mem.Allocator;
const Policy = policy_mod.Policy;
const Journal = journal_mod.Journal;
const Node = journal_mod.Node;

/// Parent of a new entry: the current leaf, or an explicit entry (undo/redo).
pub const ParentRef = union(enum) {
    leaf,
    at: ?u64,
};

pub const Approval = struct {
    id: []u8,
    origin: *Session,
    effect: policy_mod.Effect,
    inside: bool,
    protected: bool = false,
    cwd: []u8,
    command: []u8,
    /// Payload of the `approval.request` frame, re-sent to clients that attach later.
    request_json: []u8,
    /// Asked because the auto-mode reviewer gave no decision; the answer
    /// counts toward the reviewer's block streak.
    review_fallback: bool = false,
    decision: ?frames.ApprovalDecision = null,
    feedback: ?[]u8 = null,

    fn deinit(self: *Approval, allocator: Allocator) void {
        allocator.free(self.id);
        allocator.free(self.cwd);
        allocator.free(self.command);
        allocator.free(self.request_json);
        if (self.feedback) |f| allocator.free(f);
        self.* = undefined;
    }
};

pub const ApprovalRequest = struct {
    effect: policy_mod.Effect,
    inside: bool,
    protected: bool = false,
    kind: []const u8,
    path: []const u8 = "",
    diff: []const u8 = "",
    /// Canonical cwd for `.exec` `allowed_commands` matching.
    cwd: []const u8 = "",
    /// Shell command (`.exec`) or Python code (`.cell`).
    command: []const u8 = "",
    /// Runs inside the OS sandbox.
    sandboxed: bool = false,
    /// Reaches past the OS sandbox: a command the model asked to run outside
    /// it, or a host write outside the workspace while the kernel is sandboxed.
    escalate: bool = false,
    /// The model's reason for an escalation, shown to the user and the reviewer.
    justification: []const u8 = "",
    /// The host call's own token: a per-call cancel (Python timeout or task
    /// cancellation) withdraws the pending approval, not only a session interrupt.
    token: ?*shell.CancelToken = null,
};

pub const Gate = union(enum) {
    allowed,
    /// Owned message describing the rejection (includes user feedback).
    rejected: []u8,
};

/// One conversation: model history, Python kernel, permission state and the
/// ordered event stream clients subscribe to. Subagents are child sessions
/// that share their root's policy and approval queue.
///
/// Everything durable lives in one append-only session file (`journal`):
/// UI events and model items are entries of the same tree, and the model
/// history is rebuilt from the entries on the current path.
pub const Session = struct {
    rt: *Runtime,
    workspace: *@import("../runtime.zig").Workspace,
    allocator: Allocator,
    id: []u8,
    title: []u8,
    parent: ?*Session,
    depth: u8,
    created_at_ms: i64,

    /// Only the root's policy is used (see `policy()`).
    policy_storage: Policy,
    kernel: PtcBridge,
    cancel: llm.Cancel,
    shell_cancel: shell.CancelToken = .{},

    /// `session-artifacts/<id>`: kernel snapshots and pending.json.
    artifact_dir: []u8,
    /// Last shadow git commit written for this session (turn owner only).
    git_last: LastCommit = .{},
    /// Set by a root turn only when it executes Python or a shell.
    executed_code: bool = false,

    /// Guards the fields below.
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    /// Model items on the current path (compaction and notices applied).
    history: std.ArrayList([]u8) = .empty,
    /// Real user message texts on the current path (survive compaction for reviewer).
    user_messages: std.ArrayList([]u8) = .empty,
    history_bytes: usize = 0,
    busy: bool = false,
    approvals: std.ArrayList(Approval) = .empty,
    proposals: std.ArrayList(RefineProposal) = .empty,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    last_text: []u8,
    next_approval: u64 = 1,
    next_shell_exec: u64 = 1,
    title_auto: bool = true,
    first_prompt: ?[]u8 = null,
    updated_at_ms: i64,
    /// Messages for the model, appended at the next point where the history
    /// may take a message (never between a function call and its output).
    notices: std.ArrayList([]u8) = .empty,

    /// Serializes seq assignment, session-file writes and publishing, so every
    /// client observes events in seq order and replay+subscribe is atomic.
    file_mutex: std.Io.Mutex = .init,
    seq: u64 = 0,
    journal: Journal,

    pub const Init = struct {
        workspace: *@import("../runtime.zig").Workspace,
        id: []const u8,
        title: []const u8,
        parent: ?*Session = null,
        mode: frames.PermissionMode = .ask,
        created_at_ms: i64,
        title_auto: bool = true,
    };

    fn alloc(rt: *Runtime, opts: Init, path: []const u8) !*Session {
        const allocator = rt.allocator;
        const self = try allocator.create(Session);
        errdefer allocator.destroy(self);
        const id = try allocator.dupe(u8, opts.id);
        errdefer allocator.free(id);
        const title = try allocator.dupe(u8, opts.title);
        errdefer allocator.free(title);
        const artifact_dir = try rt.store.artifactDir(opts.id);
        errdefer allocator.free(artifact_dir);
        var journal = try Journal.init(allocator, rt.io, path);
        errdefer journal.deinit();
        self.* = .{
            .rt = rt,
            .workspace = opts.workspace,
            .allocator = allocator,
            .id = id,
            .title = title,
            .parent = opts.parent,
            .depth = if (opts.parent) |p| p.depth + 1 else 0,
            .created_at_ms = opts.created_at_ms,
            .policy_storage = Policy.init(allocator, rt.io, opts.mode),
            .kernel = undefined,
            .cancel = llm.Cancel.init(rt.io),
            .last_text = try allocator.dupe(u8, ""),
            .artifact_dir = artifact_dir,
            .title_auto = opts.title_auto,
            .updated_at_ms = opts.created_at_ms,
            .journal = journal,
        };
        self.kernel = PtcBridge.init(self);
        return self;
    }

    /// Creates a new session in memory; its file is written by the first entry.
    pub fn create(rt: *Runtime, opts: Init) !*Session {
        const path = if (opts.parent) |p| try rt.store.childFile(p.id, opts.id) else try rt.store.rootFile(opts.id);
        defer rt.allocator.free(path);
        return alloc(rt, opts, path);
    }

    /// Reopens a session file: rebuilds the index, folds the metadata,
    /// finishes an interrupted undo/redo and rebuilds the model history.
    pub fn open(rt: *Runtime, path: []const u8, parent: ?*Session) !*Session {
        const a = rt.allocator;
        var header = try journal_mod.readHeader(a, rt.io, path);
        defer header.deinit(a);
        const self = try alloc(rt, .{
            .workspace = try rt.workspace(header.workspace),
            .id = header.id,
            .title = "",
            .parent = parent,
            .created_at_ms = header.created_at_ms,
        }, path);
        errdefer self.destroy();

        var loaded = try self.journal.load();
        loaded.header.deinit(a);
        defer loaded.meta.deinit(a);
        const m = &loaded.meta;
        if (m.title) |t| self.setTitle(t);
        self.title_auto = m.title_auto;
        if (m.first_prompt) |f| self.first_prompt = try a.dupe(u8, f);
        if (m.mode) |mode| self.policy_storage.setMode(mode);
        self.input_tokens = m.input_tokens;
        self.output_tokens = m.output_tokens;
        self.updated_at_ms = @max(m.updated_at_ms, header.created_at_ms);
        self.seq = self.journal.max_id;

        if (parent == null) @import("rewind.zig").recoverPending(self);
        try self.rebuildContext();
        return self;
    }

    /// Frees the session. The kernel must already be stopped.
    pub fn destroy(self: *Session) void {
        const a = self.allocator;
        self.kernel.deinit();
        for (self.history.items) |h| a.free(h);
        self.history.deinit(a);
        for (self.user_messages.items) |m| a.free(m);
        self.user_messages.deinit(a);
        for (self.approvals.items) |*ap| ap.deinit(a);
        self.approvals.deinit(a);
        for (self.proposals.items) |*p| p.deinit(a);
        self.proposals.deinit(a);
        for (self.notices.items) |n| a.free(n);
        self.notices.deinit(a);
        self.policy_storage.deinit();
        self.journal.deinit();
        self.git_last.deinit(a);
        if (self.first_prompt) |f| a.free(f);
        a.free(self.artifact_dir);
        a.free(self.last_text);
        a.free(self.id);
        a.free(self.title);
        a.destroy(self);
    }

    pub fn root(self: *Session) *Session {
        var s = self;
        while (s.parent) |p| s = p;
        return s;
    }

    pub fn policy(self: *Session) *Policy {
        return &self.root().policy_storage;
    }

    // ------------------------------------------------------------- metadata

    fn setTitle(self: *Session, title: []const u8) void {
        const dup = self.allocator.dupe(u8, title) catch return;
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        self.allocator.free(self.title);
        self.title = dup;
    }

    pub fn titleDup(self: *Session) ![]u8 {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        return self.allocator.dupe(u8, self.title);
    }

    pub fn firstPromptDup(self: *Session) ![]u8 {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        return self.allocator.dupe(u8, self.first_prompt orelse "");
    }

    pub fn updatedAtMs(self: *Session) i64 {
        self.file_mutex.lockUncancelable(self.rt.io);
        defer self.file_mutex.unlock(self.rt.io);
        return self.updated_at_ms;
    }

    /// First prompt of a session whose title was never set by hand: becomes
    /// the title (first line, 60 bytes) and the searchable first prompt.
    pub fn recordFirstPrompt(self: *Session, prompt: []const u8) void {
        const trimmed = std.mem.trim(u8, prompt, " \r\n\t");
        if (trimmed.len == 0) return;
        const first_line = trimmed[0 .. std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len];
        const title = journal_mod.utf8Prefix(std.mem.trim(u8, first_line, " \r\t"), 60);
        const first = journal_mod.utf8Prefix(trimmed, 200);
        const first_dup = self.allocator.dupe(u8, first) catch return;
        {
            self.mutex.lockUncancelable(self.rt.io);
            defer self.mutex.unlock(self.rt.io);
            if (!self.title_auto or self.first_prompt != null) {
                self.allocator.free(first_dup);
                return;
            }
            self.first_prompt = first_dup;
        }
        self.setTitle(title);
        var o = frames.JsonObject.init(self.allocator) catch return;
        defer o.deinit();
        o.str("title", title) catch return;
        o.boolean("title_auto", true) catch return;
        o.str("first_prompt", first) catch return;
        const extra = o.finish() catch return;
        defer self.allocator.free(extra);
        _ = self.appendEntry(.{ .kind = .session_info }, extra, .leaf) catch |err|
            std.log.warn("session_info append failed for {s}: {s}", .{ self.id, @errorName(err) });
    }

    /// Records a permission-mode change (root sessions only).
    pub fn setMode(self: *Session, mode: frames.PermissionMode) void {
        const r = self.root();
        {
            r.mutex.lockUncancelable(r.rt.io);
            defer r.mutex.unlock(r.rt.io);
            if (r.policy_storage.getMode() == mode) return;
            r.policy_storage.setMode(mode);
            for (r.approvals.items) |*pending| {
                if (pending.decision != null) continue;
                pending.decision = .reject;
                pending.feedback = r.allocator.dupe(u8, "Permission mode changed; request approval under the new mode.") catch null;
                r.emitResolved(r, pending.id, "cancelled");
            }
            r.cond.broadcast(r.rt.io);
        }
        persistModeChange(r, mode);
    }

    fn persistModeChange(r: *Session, mode: frames.PermissionMode) void {
        var o = frames.JsonObject.init(r.allocator) catch return;
        defer o.deinit();
        o.str("mode", mode.toString()) catch return;
        const extra = o.finish() catch return;
        defer r.allocator.free(extra);
        _ = r.appendEntry(.{ .kind = .session_info }, extra, .leaf) catch |err|
            std.log.warn("session_info append failed for {s}: {s}", .{ r.id, @errorName(err) });
        r.updateIndex();
    }

    pub fn turnCount(self: *Session) u64 {
        self.file_mutex.lockUncancelable(self.rt.io);
        defer self.file_mutex.unlock(self.rt.io);
        return self.journal.turnCount();
    }

    pub fn redoAvailable(self: *Session) bool {
        self.file_mutex.lockUncancelable(self.rt.io);
        defer self.file_mutex.unlock(self.rt.io);
        return self.journal.redoTarget() != null;
    }

    /// Refreshes this root session's row in `sessions/index.json`.
    pub fn updateIndex(self: *Session) void {
        if (self.parent != null) return;
        const title = self.titleDup() catch return;
        defer self.allocator.free(title);
        const first = self.firstPromptDup() catch return;
        defer self.allocator.free(first);
        var exists: bool = undefined;
        var turns: u64 = undefined;
        var updated: i64 = undefined;
        {
            self.file_mutex.lockUncancelable(self.rt.io);
            defer self.file_mutex.unlock(self.rt.io);
            exists = self.journal.exists;
            turns = self.journal.turnCount();
            updated = self.updated_at_ms;
        }
        if (!exists) return;
        self.rt.store.upsertIndex(.{
            .id = self.id,
            .title = title,
            .workspace = @constCast(self.workspace.path),
            .first_prompt = first,
            .mode = self.policy().getMode(),
            .turn_count = turns,
            .created_at_ms = self.created_at_ms,
            .updated_at_ms = updated,
        });
    }

    /// `kernel-state.<ext>` (latest snapshot) or `kernel/<entry>.<ext>`.
    pub fn kernelFile(self: *Session, a: Allocator, entry: ?u64, ext: []const u8) ![]u8 {
        if (entry) |id| return std.fmt.allocPrint(a, "{s}/kernel/{d}.{s}", .{ self.artifact_dir, id, ext });
        return std.fmt.allocPrint(a, "{s}/kernel-state.{s}", .{ self.artifact_dir, ext });
    }

    // ---------------------------------------------------------- session file

    /// Writes the header line the first time anything is recorded.
    /// Caller holds file_mutex.
    fn ensureFileLocked(self: *Session) !void {
        if (self.journal.exists) return;
        var o = try frames.JsonObject.init(self.allocator);
        defer o.deinit();
        try o.str("type", "session");
        try o.str("id", self.id);
        try o.int("created_at_ms", self.created_at_ms);
        try o.str("workspace", self.workspace.path);
        try o.optStr("parent_id", if (self.parent) |p| p.id else null);
        try o.int("rlm_depth", self.depth);
        const line = try o.finish();
        defer self.allocator.free(line);
        try self.journal.appendLine(line);
        self.journal.exists = true;
    }

    /// Reserves the next id (= seq) for an entry written later with `.id` set.
    pub fn reserveId(self: *Session) u64 {
        self.file_mutex.lockUncancelable(self.rt.io);
        defer self.file_mutex.unlock(self.rt.io);
        self.seq += 1;
        return self.seq;
    }

    pub fn leafId(self: *Session) ?u64 {
        self.file_mutex.lockUncancelable(self.rt.io);
        defer self.file_mutex.unlock(self.rt.io);
        return self.journal.leaf();
    }

    pub fn appendEntry(self: *Session, node: Node, extra: []const u8, parent: ParentRef) !u64 {
        self.file_mutex.lockUncancelable(self.rt.io);
        defer self.file_mutex.unlock(self.rt.io);
        return self.appendEntryLocked(node, extra, parent);
    }

    /// Appends one entry: `{"type","id","parent_id","ts_ms"}` followed by the
    /// members of `extra` (a JSON object). Takes ownership of the node's
    /// strings. Uses `node.id` when set, else the next seq. Caller holds file_mutex.
    fn appendEntryLocked(self: *Session, node: Node, extra: []const u8, parent: ParentRef) !u64 {
        const a = self.allocator;
        var n = node;
        var transferred = false;
        errdefer if (!transferred) n.deinit(a);
        try self.ensureFileLocked();
        if (n.id == 0) {
            self.seq += 1;
            n.id = self.seq;
        }
        n.parent = switch (parent) {
            .leaf => self.journal.leaf(),
            .at => |p| p,
        };
        const now = self.rt.nowMs();

        var aw: std.Io.Writer.Allocating = .init(a);
        defer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("{\"type\":");
        try frames.writeJsonString(w, @tagName(n.kind));
        try w.print(",\"id\":{d},\"parent_id\":", .{n.id});
        if (n.parent) |p| try w.print("{d}", .{p}) else try w.writeAll("null");
        try w.print(",\"ts_ms\":{d}", .{now});
        const inner = std.mem.trim(u8, extra, " \t\r\n");
        if (inner.len > 2) {
            try w.writeByte(',');
            try w.writeAll(inner[1 .. inner.len - 1]);
        }
        try w.writeByte('}');
        try self.journal.appendLine(aw.written());

        const id = n.id;
        transferred = true;
        try self.journal.add(n);
        self.updated_at_ms = now;
        return id;
    }

    /// Rebuilds the model history from the entries on the current path.
    pub fn rebuildContext(self: *Session) !void {
        const a = self.allocator;
        const Ctx = struct {
            a: Allocator,
            list: std.ArrayList([]u8) = .empty,
            user_msgs: std.ArrayList([]u8) = .empty,
            failed: bool = false,

            fn push(c: *@This(), item: []u8) void {
                c.list.append(c.a, item) catch {
                    c.a.free(item);
                    c.failed = true;
                };
            }

            fn each(c: *@This(), _: u64, kind: journal_mod.Kind, obj: std.json.ObjectMap) void {
                switch (kind) {
                    .item => {
                        const v = obj.get("item") orelse return;
                        const item_str = frames.stringifyValue(c.a, v) catch {
                            c.failed = true;
                            return;
                        };
                        c.push(item_str);
                        if (extractRealUserMessage(c.a, item_str) catch {
                            c.failed = true;
                            return;
                        }) |msg| {
                            c.user_msgs.append(c.a, msg) catch {
                                c.a.free(msg);
                                c.failed = true;
                            };
                        }
                    },
                    .compaction => {
                        for (c.list.items) |h| c.a.free(h);
                        c.list.clearRetainingCapacity();
                        c.push(summaryItem(c.a, frames.getStringField(obj, "summary") orelse "") catch {
                            c.failed = true;
                            return;
                        });
                    },
                    .undo, .redo => {
                        const text = frames.getStringField(obj, "notice") orelse return;
                        c.push(journal_mod.messageItem(c.a, "developer", text) catch {
                            c.failed = true;
                            return;
                        });
                    },
                    else => {},
                }
            }
        };
        var ctx = Ctx{ .a = a };
        errdefer {
            for (ctx.list.items) |h| a.free(h);
            ctx.list.deinit(a);
            for (ctx.user_msgs.items) |m| a.free(m);
            ctx.user_msgs.deinit(a);
        }
        {
            self.file_mutex.lockUncancelable(self.rt.io);
            defer self.file_mutex.unlock(self.rt.io);
            var set = try self.journal.pathSet(a);
            defer set.deinit(a);
            try self.journal.forEachIn(&set, &ctx, Ctx.each);
        }
        if (ctx.failed) return error.OutOfMemory;
        var bytes: usize = 0;
        for (ctx.list.items) |h| bytes += h.len;
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        for (self.history.items) |h| a.free(h);
        self.history.deinit(a);
        self.history = ctx.list;
        for (self.user_messages.items) |m| a.free(m);
        self.user_messages.deinit(a);
        self.user_messages = ctx.user_msgs;
        self.history_bytes = bytes;
    }

    /// Calls `cb` with the frame of every replayable entry on the current
    /// path, in order. Caller holds file_mutex (so no event interleaves).
    pub fn replayLocked(self: *Session, ctx: anytype, comptime cb: fn (@TypeOf(ctx), []const u8) void) !void {
        var set = try self.journal.pathSet(self.allocator);
        defer set.deinit(self.allocator);
        const Inner = @TypeOf(ctx);
        const Replay = struct {
            s: *Session,
            inner: Inner,
            fn each(r: *@This(), id: u64, kind: journal_mod.Kind, obj: std.json.ObjectMap) void {
                const frame = (r.s.replayFrame(id, kind, obj) catch return) orelse return;
                defer r.s.allocator.free(frame);
                cb(r.inner, frame);
            }
        };
        var r = Replay{ .s = self, .inner = ctx };
        try self.journal.forEachIn(&set, &r, Replay.each);
    }

    fn replayFrame(self: *Session, id: u64, kind: journal_mod.Kind, obj: std.json.ObjectMap) !?[]u8 {
        const a = self.allocator;
        switch (kind) {
            .event => {
                const event_type = frames.getStringField(obj, "event") orelse return null;
                // Approvals are live state, re-sent separately.
                if (std.mem.startsWith(u8, event_type, "approval.")) return null;
                const payload = if (obj.get("payload")) |v| try frames.stringifyValue(a, v) else try a.dupe(u8, "{}");
                defer a.free(payload);
                return try frames.formatEnvelope(a, event_type, self.id, id, payload);
            },
            .compaction => {
                var o = try frames.JsonObject.init(a);
                defer o.deinit();
                try o.str("summary", frames.getStringField(obj, "summary") orelse "");
                const payload = try o.finish();
                defer a.free(payload);
                return try frames.formatEnvelope(a, "compact.summary", self.id, id, payload);
            },
            .undo, .redo => {
                var o = try frames.JsonObject.init(a);
                defer o.deinit();
                try o.str("text", frames.getStringField(obj, "notice") orelse "");
                const payload = try o.finish();
                defer a.free(payload);
                return try frames.formatEnvelope(a, "system.notice", self.id, id, payload);
            },
            else => return null,
        }
    }

    /// Current session metadata snapshot payload for `session.snapshot`.
    pub fn snapshotJson(self: *Session) ![]u8 {
        var settings = try self.rt.llmSnapshot();
        defer settings.deinit(self.allocator);
        const title = try self.titleDup();
        defer self.allocator.free(title);
        var o = try frames.JsonObject.init(self.allocator);
        defer o.deinit();
        try o.str("session_id", self.id);
        try o.str("workspace", self.workspace.path);
        try o.str("title", title);
        try o.optStr("parent_id", if (self.parent) |p| p.id else null);
        try o.str("mode", self.policy().getMode().toString());
        try o.str("sandbox", self.rt.sandbox.toString());
        try o.str("model", settings.model);
        try o.int("skills_count", @intCast(self.workspace.harness.skillsCount()));
        try o.boolean("busy", self.isBusy());
        try o.boolean("kernel_alive", self.kernel.isAlive());
        try o.int("total_tokens", @intCast(self.totalTokens()));
        try o.int("history_bytes", @intCast(self.historyBytes()));
        try o.int("compact_threshold", @import("../agent/loop.zig").AUTO_COMPACT_BYTES);
        try o.int("turn_count", @intCast(self.root().turnCount()));
        try o.boolean("redo_available", self.root().redoAvailable());
        return o.finish();
    }

    /// Re-sends the whole path to every subscribed client, as on attach
    /// (`session.attached` first, so clients start from a clean slate),
    /// followed by `session.snapshot`.
    pub fn republish(self: *Session) void {
        {
            self.file_mutex.lockUncancelable(self.rt.io);
            defer self.file_mutex.unlock(self.rt.io);
            var o = frames.JsonObject.init(self.allocator) catch return;
            defer o.deinit();
            o.str("session_id", self.id) catch return;
            const json = o.finish() catch return;
            defer self.allocator.free(json);
            const frame = frames.formatEnvelope(self.allocator, "session.attached", self.id, 0, json) catch return;
            defer self.allocator.free(frame);
            self.rt.publish(self.id, frame);
            self.replayLocked(self, publishFrame) catch |err|
                std.log.warn("republish failed for {s}: {s}", .{ self.id, @errorName(err) });
        }
        const snap = self.snapshotJson() catch return;
        defer self.allocator.free(snap);
        const snap_frame = frames.formatEnvelope(self.allocator, "session.snapshot", self.id, 0, snap) catch return;
        defer self.allocator.free(snap_frame);
        self.rt.publish(self.id, snap_frame);
    }

    fn publishFrame(self: *Session, frame: []const u8) void {
        self.rt.publish(self.id, frame);
    }

    // ---------------------------------------------------------------- events

    /// Assigns the next seq, optionally records the event as an entry of the
    /// session file (its id is the seq), and publishes to subscribed clients.
    /// Child sessions also forward a one-line summary of notable events to
    /// their parent as `rlm.child_event`.
    pub fn emit(self: *Session, event_type: []const u8, payload_json: []const u8, persist: bool) void {
        {
            self.file_mutex.lockUncancelable(self.rt.io);
            defer self.file_mutex.unlock(self.rt.io);
            var seq: u64 = undefined;
            if (persist) {
                seq = self.appendEventLocked(event_type, payload_json) catch |err| blk: {
                    std.log.warn("event append failed for {s}: {s}", .{ self.id, @errorName(err) });
                    self.seq += 1;
                    break :blk self.seq;
                };
            } else {
                self.seq += 1;
                seq = self.seq;
            }
            const frame = frames.formatEnvelope(self.allocator, event_type, self.id, seq, payload_json) catch return;
            defer self.allocator.free(frame);
            self.rt.publish(self.id, frame);
        }
        if (self.parent) |p| self.forwardToParent(p, event_type, payload_json);
    }

    fn appendEventLocked(self: *Session, event_type: []const u8, payload_json: []const u8) !u64 {
        var o = try frames.JsonObject.init(self.allocator);
        defer o.deinit();
        try o.str("event", event_type);
        try o.raw("payload", payload_json);
        const extra = try o.finish();
        defer self.allocator.free(extra);
        return self.appendEntryLocked(.{ .kind = .event, .flag = std.mem.eql(u8, event_type, "mode.changed") }, extra, .leaf);
    }

    pub fn emitMessage(self: *Session, event_type: []const u8, key: []const u8, text: []const u8, persist: bool) void {
        var o = frames.JsonObject.init(self.allocator) catch return;
        defer o.deinit();
        o.str(key, text) catch return;
        const json = o.finish() catch return;
        defer self.allocator.free(json);
        self.emit(event_type, json, persist);
    }

    pub fn emitError(self: *Session, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.allocator, fmt, args) catch return;
        defer self.allocator.free(msg);
        self.emitMessage("error", "message", msg, true);
    }

    fn forwardToParent(self: *Session, parent: *Session, event_type: []const u8, payload_json: []const u8) void {
        const notable = std.mem.eql(u8, event_type, "llm.text_done") or
            std.mem.eql(u8, event_type, "ptc.exec_start") or
            std.mem.eql(u8, event_type, "ptc.exec_end") or
            std.mem.eql(u8, event_type, "error");
        if (!notable) return;
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, payload_json, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        const detail = frames.getStringField(obj, "text") orelse
            frames.getStringField(obj, "code") orelse
            frames.getStringField(obj, "message") orelse
            (if (frames.getBoolField(obj, "ok")) |ok| (if (ok) "ok" else "failed") else "");
        const max = 240;
        const line = std.fmt.allocPrint(self.allocator, "[{s}] {s}{s}", .{
            event_type,
            detail[0..@min(detail.len, max)],
            if (detail.len > max) "…" else "",
        }) catch return;
        defer self.allocator.free(line);
        var o = frames.JsonObject.init(self.allocator) catch return;
        defer o.deinit();
        o.str("session_id", self.id) catch return;
        o.str("worker", self.title) catch return;
        o.str("line", line) catch return;
        const json = o.finish() catch return;
        defer self.allocator.free(json);
        parent.emit("rlm.child_event", json, false);
    }

    // --------------------------------------------------------------- history

    /// Appends one Responses API input item: an `item` entry plus the
    /// in-memory history.
    pub fn appendHistory(self: *Session, item_json: []const u8) !void {
        const a = self.allocator;
        const dup = try a.dupe(u8, item_json);
        errdefer a.free(dup);
        const umsg = try extractRealUserMessage(a, item_json);
        errdefer if (umsg) |m| a.free(m);
        {
            self.file_mutex.lockUncancelable(self.rt.io);
            defer self.file_mutex.unlock(self.rt.io);
            var o = try frames.JsonObject.init(a);
            defer o.deinit();
            try o.raw("item", item_json);
            const extra = try o.finish();
            defer a.free(extra);
            _ = self.appendEntryLocked(.{ .kind = .item }, extra, .leaf) catch |err|
                std.log.warn("history append failed for {s}: {s}", .{ self.id, @errorName(err) });
        }
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        try self.history.ensureUnusedCapacity(a, 1);
        if (umsg != null) try self.user_messages.ensureUnusedCapacity(a, 1);
        self.history.appendAssumeCapacity(dup);
        self.history_bytes += dup.len;
        if (umsg) |m| self.user_messages.appendAssumeCapacity(m);
    }

    /// Records a compaction: a `compaction` entry (the file is never
    /// rewritten) and a history that starts over from the summary.
    /// Caller holds the turn.
    pub fn appendCompaction(self: *Session, summary: []const u8) !void {
        const a = self.allocator;
        const item = try summaryItem(a, summary);
        errdefer a.free(item);
        {
            self.file_mutex.lockUncancelable(self.rt.io);
            defer self.file_mutex.unlock(self.rt.io);
            var o = try frames.JsonObject.init(a);
            defer o.deinit();
            try o.str("summary", summary);
            const payload = try o.finish();
            defer a.free(payload);
            const id = try self.appendEntryLocked(.{ .kind = .compaction }, payload, .leaf);
            const frame = try frames.formatEnvelope(a, "compact.summary", self.id, id, payload);
            defer a.free(frame);
            self.rt.publish(self.id, frame);
        }
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        for (self.history.items) |h| a.free(h);
        self.history.clearRetainingCapacity();
        try self.history.append(a, item);
        self.history_bytes = item.len;
    }

    /// History items for an LLM request. Valid while the caller holds the turn
    /// (only the turn owner mutates history).
    pub fn historyItems(self: *Session) []const []const u8 {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        return self.history.items;
    }

    /// Copies real user message texts under `self.mutex`, preserving order
    /// across compactions. Safe to call on a root session from a subagent thread.
    pub fn copyUserHistory(self: *Session, a: Allocator) !std.ArrayList([]u8) {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |item| a.free(item);
            out.deinit(a);
        }
        for (self.user_messages.items) |msg| {
            try out.append(a, try a.dupe(u8, msg));
        }
        return out;
    }

    pub fn historyBytes(self: *Session) usize {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        return self.history_bytes;
    }

    /// Queues a message for the model (e.g. "the kernel was revived").
    pub fn queueNotice(self: *Session, text: []const u8) void {
        const dup = self.allocator.dupe(u8, text) catch return;
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        self.notices.append(self.allocator, dup) catch self.allocator.free(dup);
    }

    /// Appends queued notices to the history. Call only where a message may
    /// follow (not between a function call and its output). Turn owner only.
    pub fn flushNotices(self: *Session) void {
        var pending: std.ArrayList([]u8) = .empty;
        {
            self.mutex.lockUncancelable(self.rt.io);
            defer self.mutex.unlock(self.rt.io);
            std.mem.swap(std.ArrayList([]u8), &pending, &self.notices);
        }
        defer {
            for (pending.items) |n| self.allocator.free(n);
            pending.deinit(self.allocator);
        }
        for (pending.items) |text| {
            const item = journal_mod.messageItem(self.allocator, "developer", text) catch continue;
            defer self.allocator.free(item);
            self.appendHistory(item) catch |err|
                std.log.warn("notice append failed for {s}: {s}", .{ self.id, @errorName(err) });
        }
    }

    pub fn setLastText(self: *Session, text: []const u8) void {
        const dup = self.allocator.dupe(u8, text) catch return;
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        self.allocator.free(self.last_text);
        self.last_text = dup;
    }

    pub fn lastTextDup(self: *Session) ![]u8 {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        return self.allocator.dupe(u8, self.last_text);
    }

    /// Adds model usage to the totals and records a `usage` entry.
    pub fn addUsage(self: *Session, input: u64, output: u64) void {
        {
            self.mutex.lockUncancelable(self.rt.io);
            defer self.mutex.unlock(self.rt.io);
            self.input_tokens += input;
            self.output_tokens += output;
        }
        if (input == 0 and output == 0) return;
        var o = frames.JsonObject.init(self.allocator) catch return;
        defer o.deinit();
        o.int("input_tokens", @intCast(input)) catch return;
        o.int("output_tokens", @intCast(output)) catch return;
        const extra = o.finish() catch return;
        defer self.allocator.free(extra);
        _ = self.appendEntry(.{ .kind = .usage }, extra, .leaf) catch |err|
            std.log.warn("usage append failed for {s}: {s}", .{ self.id, @errorName(err) });
    }

    pub fn totalTokens(self: *Session) u64 {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        return self.input_tokens + self.output_tokens;
    }

    pub fn takeShellExecId(self: *Session) u64 {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        const id = self.next_shell_exec;
        self.next_shell_exec += 1;
        return id;
    }

    // ----------------------------------------------------------- turn state

    /// Claims exclusive use of the session (one turn / compaction / refine at
    /// a time). Returns false when something is already running.
    pub fn tryBegin(self: *Session) bool {
        {
            self.mutex.lockUncancelable(self.rt.io);
            defer self.mutex.unlock(self.rt.io);
            if (self.busy) return false;
            self.busy = true;
        }
        self.cancel.reset();
        self.shell_cancel.reset();
        self.emit("daemon.status", "{\"state\":\"running\"}", false);
        return true;
    }

    pub fn end(self: *Session) void {
        {
            self.mutex.lockUncancelable(self.rt.io);
            defer self.mutex.unlock(self.rt.io);
            self.busy = false;
            self.cond.broadcast(self.rt.io);
        }
        if (self.parent == null) {
            // Asynchronous: the next turn waits for it before using the snapshot.
            self.kernel.scheduleSnapshot();
            self.updateIndex();
        }
        self.emit("daemon.status", "{\"state\":\"idle\"}", false);
    }

    pub fn isBusy(self: *Session) bool {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        return self.busy;
    }

    pub fn isCancelled(self: *Session) bool {
        return self.cancel.isSet() or self.rt.isStopping();
    }

    /// Stops the current turn: aborts the LLM stream, interrupts Python and
    /// in-flight host calls, rejects pending approvals and cascades to
    /// foreground subagents.
    pub fn interrupt(self: *Session) void {
        self.cancel.trigger();
        self.shell_cancel.cancel();
        self.kernel.interrupt();
        self.wakeApprovals();
        self.rt.sessions.interruptChildren(self);
        self.rt.scheduler.notify();
    }

    // ------------------------------------------------------------- approvals

    /// Policy gate for a side effect. Blocks while the user decides (the
    /// request is shown to clients attached to the root session).
    pub fn requestApproval(self: *Session, req: ApprovalRequest) !Gate {
        const pol = self.policy();
        const requested_mode = pol.getMode();
        const verdict = pol.check(.{
            .effect = req.effect,
            .inside = req.inside,
            .protected = req.protected,
            .cwd = req.cwd,
            .command = req.command,
            .sandboxed = req.sandboxed,
            .escalate = req.escalate,
        });
        switch (verdict) {
            .allow => return .allowed,
            .deny => return .{ .rejected = try std.fmt.allocPrint(self.allocator, "Blocked by permission mode '{s}' ({s}{s} is not allowed)", .{ pol.getMode().toString(), req.kind, if (req.escalate) " outside the sandbox" else "" }) },
            .review => if (try self.reviewAction(req)) |gate| {
                if (gate == .allowed and pol.getMode() != requested_mode) {
                    return .{ .rejected = try self.allocator.dupe(u8, "Permission mode changed during review; request approval under the new mode.") };
                }
                return gate;
            },
            .ask => {},
        }
        if (self.isCancelled() or callCancelled(req.token)) return error.Interrupted;

        const r = self.root();
        r.mutex.lockUncancelable(self.rt.io);
        const n = r.next_approval;
        r.next_approval += 1;
        r.mutex.unlock(self.rt.io);
        // Ownership moves to r.approvals once appended (`transferred`).
        var transferred = false;
        const id = try std.fmt.allocPrint(self.allocator, "{s}:ap{d}", .{ self.id, n });
        errdefer if (!transferred) self.allocator.free(id);

        var o = try frames.JsonObject.init(self.allocator);
        defer o.deinit();
        try o.str("call_id", id);
        try o.str("session_id", self.id);
        try o.str("kind", req.kind);
        try o.str("path", req.path);
        try o.str("diff", req.diff);
        try o.str("command", req.command);
        try o.boolean("outside_workspace", !req.inside);
        try o.boolean("escalate", req.escalate);
        // In auto mode the user is only asked when the reviewer did not decide.
        const review_fallback = requested_mode == .auto;
        try o.boolean("review_fallback", review_fallback);
        try o.str("justification", req.justification);
        const request_json = try o.finish();
        errdefer if (!transferred) self.allocator.free(request_json);
        const cwd = try self.allocator.dupe(u8, req.cwd);
        errdefer if (!transferred) self.allocator.free(cwd);
        const command = try self.allocator.dupe(u8, req.command);
        errdefer if (!transferred) self.allocator.free(command);

        {
            r.mutex.lockUncancelable(self.rt.io);
            defer r.mutex.unlock(self.rt.io);
            if (pol.getMode() != requested_mode) return error.PermissionModeChanged;
            try r.approvals.append(self.allocator, .{
                .id = id,
                .origin = self,
                .effect = req.effect,
                .inside = req.inside,
                .protected = req.protected,
                .cwd = cwd,
                .command = command,
                .request_json = request_json,
                .review_fallback = review_fallback,
            });
            transferred = true;
            r.emit("approval.request", request_json, false);
        }
        return self.awaitDecision(r, id, req.token);
    }

    /// Auto mode: lets the reviewer model decide in place of the user.
    /// Returns null when the reviewer is unavailable, so the user decides.
    fn reviewAction(self: *Session, req: ApprovalRequest) !?Gate {
        const pol = self.policy();
        var result = try reviewer.review(self, .{
            .kind = req.kind,
            .path = req.path,
            .diff = req.diff,
            .command = req.command,
            .justification = req.justification,
            .protected = req.protected,
        });
        defer result.deinit(self.allocator);
        switch (result) {
            .allow => {
                pol.recordReview(true);
                return .allowed;
            },
            .block => |reason| {
                pol.recordReview(false);
                const ui = try std.fmt.allocPrint(self.allocator, "Auto mode blocked {s}: {s}", .{ describe(req.kind, req.protected), reason });
                defer self.allocator.free(ui);
                self.root().emitMessage("system.notice", "text", ui, true);
                return .{ .rejected = try std.fmt.allocPrint(self.allocator, "Blocked by the auto-mode safety reviewer: {s}. Do not try to reach the same outcome through a workaround or indirect execution. Take a safer approach, or ask the user if this step is really needed.", .{reason}) };
            },
            .unavailable => |why| {
                const ui = try std.fmt.allocPrint(self.allocator, "Auto-mode reviewer unavailable ({s}); asking you instead.", .{why});
                defer self.allocator.free(ui);
                self.root().emitMessage("system.notice", "text", ui, true);
                return null;
            },
        }
    }

    /// What the user reads in a block notice.
    fn describe(kind: []const u8, protected: bool) []const u8 {
        if (protected) return "a write to protected .git";
        if (std.mem.eql(u8, kind, "ptc.exec")) return "a Python cell";
        if (std.mem.startsWith(u8, kind, "sh.")) return "a command outside the sandbox";
        return "a write outside the workspace";
    }

    fn callCancelled(token: ?*shell.CancelToken) bool {
        return if (token) |t| t.isCancelled() else false;
    }

    /// Wakes approval waiters of this session tree so they re-check cancellation.
    pub fn wakeApprovals(self: *Session) void {
        const r = self.root();
        r.mutex.lockUncancelable(self.rt.io);
        r.cond.broadcast(self.rt.io);
        r.mutex.unlock(self.rt.io);
    }

    fn awaitDecision(self: *Session, r: *Session, id: []const u8, token: ?*shell.CancelToken) !Gate {
        r.mutex.lockUncancelable(self.rt.io);
        defer r.mutex.unlock(self.rt.io);
        while (true) {
            const idx = for (r.approvals.items, 0..) |a, i| {
                if (a.origin == self and a.id.ptr == id.ptr) break i;
            } else return error.Interrupted;
            const a = &r.approvals.items[idx];
            if (a.decision) |dec| {
                var taken = r.approvals.orderedRemove(idx);
                defer taken.deinit(self.allocator);
                if (dec != .reject) return .allowed;
                const fb = taken.feedback orelse "no reason given";
                return .{ .rejected = try std.fmt.allocPrint(self.allocator, "Rejected by user: {s}", .{fb}) };
            }
            if (self.isCancelled() or callCancelled(token)) {
                var taken = r.approvals.orderedRemove(idx);
                defer taken.deinit(self.allocator);
                self.emitResolved(r, taken.id, "cancelled");
                return error.Interrupted;
            }
            r.cond.waitUncancelable(self.rt.io, &r.mutex);
        }
    }

    fn emitResolved(self: *Session, r: *Session, id: []const u8, decision: []const u8) void {
        _ = self;
        var o = frames.JsonObject.init(r.allocator) catch return;
        defer o.deinit();
        o.str("call_id", id) catch return;
        o.str("decision", decision) catch return;
        const json = o.finish() catch return;
        defer r.allocator.free(json);
        // Publishing only enqueues, so this is safe under r.mutex.
        r.emit("approval.resolved", json, false);
    }

    /// Resolves an approval of this session tree (call on the root).
    pub fn resolveApproval(self: *Session, call_id: []const u8, decision: frames.ApprovalDecision, feedback: ?[]const u8) bool {
        const r = self.root();
        var upgraded = false;
        var found = false;
        {
            r.mutex.lockUncancelable(self.rt.io);
            defer r.mutex.unlock(self.rt.io);
            for (r.approvals.items) |*a| {
                if (!std.mem.eql(u8, a.id, call_id) or a.decision != null) continue;
                found = true;
                a.decision = decision;
                if (feedback) |fb| a.feedback = self.allocator.dupe(u8, fb) catch null;
                if (decision == .always) {
                    if (a.effect == .write and a.inside and !a.protected and r.policy_storage.getMode() == .ask) {
                        r.policy_storage.setMode(.auto_edit);
                        upgraded = true;
                    } else {
                        r.policy_storage.remember(a.effect, a.inside, a.cwd, a.command);
                    }
                }
                if (a.review_fallback) r.policy_storage.recordReview(decision != .reject);
                r.cond.broadcast(self.rt.io);
                self.emitResolved(r, call_id, switch (decision) {
                    .allow => "allow",
                    .always => "always",
                    .reject => "reject",
                });
                break;
            }
        }
        if (upgraded) {
            persistModeChange(r, .auto_edit);
            r.emitMessage("mode.changed", "mode", "auto_edit", true);
        }
        return found;
    }

    /// Calls `cb` with every still-pending approval request payload.
    pub fn forEachPendingApproval(self: *Session, ctx: anytype, comptime cb: fn (@TypeOf(ctx), []const u8) void) void {
        const r = self.root();
        r.mutex.lockUncancelable(self.rt.io);
        defer r.mutex.unlock(self.rt.io);
        for (r.approvals.items) |a| {
            if (a.decision == null) cb(ctx, a.request_json);
        }
    }

    // -------------------------------------------------------------- refine

    pub fn storeProposals(self: *Session, props: std.ArrayList(RefineProposal)) void {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        for (self.proposals.items) |*p| p.deinit(self.allocator);
        self.proposals.deinit(self.allocator);
        self.proposals = props;
    }

    /// Removes and returns the proposal with `id` (caller owns it).
    pub fn takeProposal(self: *Session, id: []const u8) ?RefineProposal {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        for (self.proposals.items, 0..) |p, i| {
            if (std.mem.eql(u8, p.id, id)) return self.proposals.orderedRemove(i);
        }
        return null;
    }
};

/// Extracts the text of a real user message item, skipping daemon notices,
/// compaction summaries, and direct `!` shell transcripts.
pub fn extractRealUserMessage(a: Allocator, item_json: []const u8) !?[]u8 {
    if (std.mem.indexOf(u8, item_json, "\"role\":\"user\"") == null) return null;
    var p = std.json.parseFromSlice(std.json.Value, a, item_json, .{}) catch return null;
    defer p.deinit();
    if (p.value != .object) return null;
    const is_user = std.mem.eql(u8, frames.getStringField(p.value.object, "role") orelse "", "user");
    if (!is_user) return null;
    const t = frames.getStringField(p.value.object, "content") orelse return null;
    if (std.mem.startsWith(u8, t, "[pylon]") or
        std.mem.startsWith(u8, t, "[Summary of the earlier conversation]") or
        std.mem.startsWith(u8, t, "[User ran shell command]"))
    {
        return null;
    }
    return try a.dupe(u8, t);
}

fn summaryItem(a: Allocator, summary: []const u8) ![]u8 {
    const body = try std.fmt.allocPrint(a, "[Summary of the earlier conversation]\n{s}", .{summary});
    defer a.free(body);
    return journal_mod.messageItem(a, "user", body);
}
