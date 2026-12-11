const std = @import("std");
const frames = @import("../protocol/frames.zig");
const llm = @import("../llm/responses.zig");
const policy_mod = @import("../policy/policy.zig");
const journal_mod = @import("journal.zig");
const LastCommit = @import("shadow_git.zig").LastCommit;
const Runtime = @import("../runtime.zig").Runtime;
const PtcBridge = @import("../ptc/bridge.zig").PtcBridge;
const shell = @import("../ptc/shell.zig");
const harness_mod = @import("../harness/harness.zig");
const RefineProposal = harness_mod.RefineProposal;
const skills_mod = @import("../harness/skills.zig");
const hooks_mod = @import("../hooks/hooks.zig");
const reviewer = @import("../agent/reviewer.zig");

pub const CompactionTrigger = union(enum) {
    automatic: usize, // byte threshold
    manual: []const u8, // requested focus
};

pub const PendingSkill = struct {
    name: []u8,
    source: []u8,
    content: []u8,
    body: []u8,

    pub fn deinit(self: *PendingSkill, a: Allocator) void {
        a.free(self.name);
        a.free(self.source);
        a.free(self.content);
        a.free(self.body);
        self.* = undefined;
    }
};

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
    mcp_server: []u8,
    mcp_tool: []u8,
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
        allocator.free(self.mcp_server);
        allocator.free(self.mcp_tool);
        allocator.free(self.request_json);
        if (self.feedback) |f| allocator.free(f);
        self.* = undefined;
    }
};

pub const ApprovalRequest = struct {
    effect: policy_mod.Effect,
    inside: bool,
    skill_root: bool = false,
    protected: bool = false,
    kind: []const u8,
    path: []const u8 = "",
    diff: []const u8 = "",
    /// Canonical cwd for `.exec` `allowed_commands` matching.
    cwd: []const u8 = "",
    /// Shell command (`.exec`), Python code (`.cell`), or formatted MCP call (`.mcp`).
    command: []const u8 = "",
    /// Runs inside the OS sandbox.
    sandboxed: bool = false,
    /// Reaches past the OS sandbox: a command the model asked to run outside
    /// it, or a host write outside the workspace while the kernel is sandboxed.
    escalate: bool = false,
    /// The model's reason for an escalation, shown to the user and the reviewer.
    justification: []const u8 = "",
    /// MCP-specific fields.
    read_only: bool = false,
    always_allowed: bool = false,
    mcp_server: []const u8 = "",
    mcp_tool: []const u8 = "",
    mcp_description: []const u8 = "",
    /// The host call's own token: a per-call cancel (Python timeout or task
    /// cancellation) withdraws the pending approval, not only a session interrupt.
    token: ?*shell.CancelToken = null,
};

pub const Gate = union(enum) {
    allowed,
    /// Owned message describing the rejection (includes user feedback).
    rejected: []u8,
};

/// Bytes of history `republish` reads per batch while holding the file lock.
const REPUBLISH_BATCH_BYTES = 256 * 1024;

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
    factory_cli: bool,
    max_depth: std.atomic.Value(u8) = .init(2),
    created_at_ms: i64,

    /// Only the root's policy is used (see `policy()`).
    policy_storage: Policy,
    initial_mode: frames.PermissionMode,
    kernel: PtcBridge,
    cancel: llm.Cancel,
    shell_cancel: shell.CancelToken = .{},

    /// `session-artifacts/<id>`: kernel snapshots and pending.json.
    artifact_dir: []u8,
    long_tasks: @import("../agent/long_tasks.zig").Control = .{},
    /// Last shadow git commit written for this session (turn owner only).
    git_last: LastCommit = .{},
    /// Set by a root turn only when it executes Python or a shell.
    executed_code: bool = false,
    /// Write evidence for the active root checkpoint, protected by file_mutex.
    turn_writes: ?@import("shadow_git.zig").TurnWrites = null,
    /// Direct children registered by this session, including foreground gathers and skill forks.
    spawned_subagents: std.atomic.Value(u64) = .init(0),

    /// Task history owned by the scheduler, under its mutex. Archived nodes belong to the root.
    archived_nodes_json: ?[]u8 = null,
    activity_lines: std.ArrayList([]u8) = .empty,

    /// Guards the fields below.
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    /// Model items on the current path (compaction and notices applied).
    history: std.ArrayList([]u8) = .empty,
    /// Real user message texts on the current path (survive compaction for reviewer).
    user_messages: std.ArrayList([]u8) = .empty,
    history_bytes: usize = 0,
    busy: bool = false,
    steering: @import("../agent/steering.zig").Queue = .{},
    approvals: std.ArrayList(Approval) = .empty,
    proposals: std.ArrayList(RefineProposal) = .empty,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cache_read_tokens: u64 = 0,
    cache_creation_tokens: u64 = 0,
    cache_reported: bool = false,
    last_text: []u8,
    next_approval: u64 = 1,
    next_shell_exec: u64 = 1,
    title_auto: bool = true,
    first_prompt: ?[]u8 = null,
    updated_at_ms: i64,
    /// Messages for the model, appended at the next point where the history
    /// may take a message (never between a function call and its output).
    notices: std.ArrayList([]u8) = .empty,
    /// Session-scoped skill visibility overrides (root session only).
    skill_visibility: std.StringHashMapUnmanaged(skills_mod.Visibility) = .empty,
    /// Inline skill bodies queued by `skills.invoke` to be appended after all
    /// `function_call_output` items of the current model step.
    pending_skills: std.ArrayList(PendingSkill) = .empty,
    /// Config diagnostics already emitted as `system.notice` in this session.
    reported_diagnostics: std.ArrayList([]u8) = .empty,
    /// Extra note injected into system prompt for `context: fork` child sessions.
    skill_dir_note: ?[]u8 = null,
    /// Optional model override (e.g. routed subagent model).
    model_override: ?[]u8 = null,
    /// Tracks whether SessionStart hook has already fired in this process for this session.
    session_start_hook_fired: bool = false,
    /// Compaction-window frozen system prompt prefix and its dynamic section snapshots.
    frozen_instructions: ?[]u8 = null,
    frozen_mode_section: ?[]u8 = null,
    frozen_skills_index: ?[]u8 = null,
    frozen_agents_index: ?[]u8 = null,
    frozen_mcp_index: ?[]u8 = null,

    /// Serializes seq assignment, session-file writes and publishing, so every
    /// client observes events in seq order and replay+subscribe is atomic.
    file_mutex: std.Io.Mutex = .init,
    seq: u64 = 0,
    journal: Journal,
    journal_degraded: std.atomic.Value(bool) = .init(false),

    /// Incremental replay state handed to a client writer (see `beginReplayLocked`).
    pub const Replay = journal_mod.Replay;

    pub const Init = struct {
        workspace: *@import("../runtime.zig").Workspace,
        id: []const u8,
        title: []const u8,
        parent: ?*Session = null,
        mode: frames.PermissionMode = .ask,
        created_at_ms: i64,
        title_auto: bool = true,
        factory_cli: bool = false,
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
            .factory_cli = opts.factory_cli,
            .depth = if (opts.parent) |p| p.depth + 1 else 0,
            .created_at_ms = opts.created_at_ms,
            .policy_storage = Policy.init(allocator, rt.io, opts.mode),
            .initial_mode = opts.mode,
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
        self.max_depth.store(m.max_depth, .release);
        if (m.first_prompt) |f| self.first_prompt = try a.dupe(u8, f);
        if (m.mode) |mode| self.policy_storage.setMode(mode);
        {
            var sv_it = m.skill_visibility.iterator();
            while (sv_it.next()) |entry| {
                const k = try a.dupe(u8, entry.key_ptr.*);
                errdefer a.free(k);
                try self.skill_visibility.put(a, k, entry.value_ptr.*);
            }
        }
        self.input_tokens = m.input_tokens;
        self.output_tokens = m.output_tokens;
        self.cache_read_tokens = m.cache_read_tokens;
        self.cache_creation_tokens = m.cache_creation_tokens;
        self.cache_reported = m.cache_read_tokens > 0 or m.cache_creation_tokens > 0;
        self.updated_at_ms = @max(m.updated_at_ms, header.created_at_ms);
        self.seq = self.journal.max_id;

        if (parent == null) @import("rewind.zig").recoverPending(self);
        try self.rebuildContext();
        return self;
    }

    /// Frees the session. The kernel must already be stopped.
    pub fn destroy(self: *Session) void {
        const a = self.allocator;
        self.steering.clear(a);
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
        var sv_it = self.skill_visibility.keyIterator();
        while (sv_it.next()) |k| a.free(k.*);
        self.skill_visibility.deinit(a);
        for (self.pending_skills.items) |*ps| ps.deinit(a);
        self.pending_skills.deinit(a);
        for (self.reported_diagnostics.items) |d| a.free(d);
        self.reported_diagnostics.deinit(a);
        if (self.skill_dir_note) |note| a.free(note);
        if (self.model_override) |m| a.free(m);
        self.unfreezeInstructionsLocked();
        self.policy_storage.deinit();
        self.journal.deinit();
        if (self.archived_nodes_json) |json| a.free(json);
        for (self.activity_lines.items) |line| a.free(line);
        self.activity_lines.deinit(a);
        self.git_last.deinit(a);
        if (self.turn_writes) |*writes| writes.deinit(a);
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

    pub fn maxDepth(self: *Session) u8 {
        return self.root().max_depth.load(.acquire);
    }

    pub fn setMaxDepth(self: *Session, value: i64) !void {
        if (value < 0 or value > 8) return error.DepthMustBeZeroToEight;
        const r = self.root();
        const json = try std.json.Stringify.valueAlloc(r.allocator, .{ .max_depth = value }, .{});
        defer r.allocator.free(json);
        r.file_mutex.lockUncancelable(r.rt.io);
        defer r.file_mutex.unlock(r.rt.io);
        _ = try r.appendEntryLocked(.{ .kind = .session_info }, json, .leaf);
        r.max_depth.store(@intCast(value), .release);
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
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        if (self.first_prompt != null) return;
        var o = frames.JsonObject.init(self.allocator) catch return;
        defer o.deinit();
        if (self.title_auto) {
            o.str("title", title) catch return;
            o.boolean("title_auto", true) catch return;
        }
        o.str("first_prompt", first) catch return;
        const extra = o.finish() catch return;
        defer self.allocator.free(extra);
        _ = self.appendEntry(.{ .kind = .session_info }, extra, .leaf) catch |err| {
            std.log.warn("session_info append failed for {s}: {s}", .{ self.id, @errorName(err) });
            return;
        };
        self.first_prompt = self.allocator.dupe(u8, first) catch return;
        if (self.title_auto) {
            const dup = self.allocator.dupe(u8, title) catch return;
            self.allocator.free(self.title);
            self.title = dup;
        }
    }

    pub fn rename(self: *Session, title: []const u8) !void {
        const dup = try self.allocator.dupe(u8, title);
        errdefer self.allocator.free(dup);
        const extra = try std.json.Stringify.valueAlloc(self.allocator, .{ .title = title, .title_auto = false }, .{});
        defer self.allocator.free(extra);
        {
            self.mutex.lockUncancelable(self.rt.io);
            defer self.mutex.unlock(self.rt.io);
            _ = try self.appendEntry(.{ .kind = .session_info }, extra, .leaf);
            self.allocator.free(self.title);
            self.title = dup;
            self.title_auto = false;
        }
        self.updateIndex();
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
        const entry = blk: {
            self.mutex.lockUncancelable(self.rt.io);
            defer self.mutex.unlock(self.rt.io);
            self.file_mutex.lockUncancelable(self.rt.io);
            defer self.file_mutex.unlock(self.rt.io);
            if (!self.journal.exists) return;
            const title = self.allocator.dupe(u8, self.title) catch return;
            const first = self.allocator.dupe(u8, self.first_prompt orelse "") catch {
                self.allocator.free(title);
                return;
            };
            const stat = std.Io.Dir.cwd().statFile(self.rt.io, self.journal.path, .{}) catch null;
            break :blk @import("store.zig").IndexEntry{
                .id = self.id,
                .title = title,
                .workspace = @constCast(self.workspace.path),
                .first_prompt = first,
                .mode = self.policy().getMode(),
                .turn_count = self.journal.turnCount(),
                .created_at_ms = self.created_at_ms,
                .updated_at_ms = self.updated_at_ms,
                .journal_size = if (stat) |st| st.size else null,
            };
        };
        defer self.allocator.free(entry.title);
        defer self.allocator.free(entry.first_prompt);
        self.rt.store.upsertIndex(entry);
    }

    /// `kernel-state.<ext>` (latest snapshot) or `kernel/<entry>.<ext>`.
    pub fn kernelFile(self: *Session, a: Allocator, entry: ?u64, ext: []const u8) ![]u8 {
        if (entry) |id| return std.fmt.allocPrint(a, "{s}/kernel/{d}.{s}", .{ self.artifact_dir, id, ext });
        return std.fmt.allocPrint(a, "{s}/kernel-state.{s}", .{ self.artifact_dir, ext });
    }

    // ---------------------------------------------------------- session file

    /// A schedule may exist before the first conversation turn.
    pub fn ensureDurable(self: *Session) !void {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        self.file_mutex.lockUncancelable(self.rt.io);
        defer self.file_mutex.unlock(self.rt.io);
        if (self.journal.exists) return;
        const meta = try std.json.Stringify.valueAlloc(self.allocator, .{
            .title = self.title,
            .mode = self.policy().getMode().toString(),
            .title_auto = self.title_auto,
        }, .{});
        defer self.allocator.free(meta);
        _ = try self.appendEntryLocked(.{ .kind = .session_info }, meta, .leaf);
    }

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
        {
            var owned = node;
            errdefer owned.deinit(self.allocator);
            try self.ensureFileLocked();
            if (self.parent == null and self.initial_mode != .ask and self.journal.leaf() == null) {
                const meta = try std.json.Stringify.valueAlloc(self.allocator, .{ .mode = self.initial_mode.toString() }, .{});
                defer self.allocator.free(meta);
                _ = try self.writeEntryLocked(.{ .kind = .session_info }, meta, .leaf);
            }
        }
        return self.writeEntryLocked(node, extra, parent);
    }

    fn writeEntryLocked(self: *Session, node: Node, extra: []const u8, parent: ParentRef) !u64 {
        const a = self.allocator;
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
        const now = self.rt.nowMs();

        var aw: std.Io.Writer.Allocating = .init(a);
        defer aw.deinit();
        try journal_mod.writeEntry(&aw.writer, n.kind, n.id, n.parent, now, extra);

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
                        c.push(journal_mod.summaryItem(c.a, frames.getStringField(obj, "summary") orelse "") catch {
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
        for (ctx.list.items) |h| bytes += journal_mod.contextBytes(h);
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        for (self.history.items) |h| a.free(h);
        self.history.deinit(a);
        self.history = ctx.list;
        for (self.user_messages.items) |m| a.free(m);
        self.user_messages.deinit(a);
        self.user_messages = ctx.user_msgs;
        self.history_bytes = bytes;
        self.unfreezeInstructionsLocked();
    }

    /// Captures the replay boundary: the entries on the current path at this
    /// moment. Events appended afterwards publish to the live stream, so replay
    /// and live frames never overlap and leave no gap. Caller holds `file_mutex`.
    pub fn beginReplayLocked(self: *Session) !Replay {
        return Replay.init(try self.journal.pathSet(self.allocator));
    }

    /// Appends up to `budget` bytes of replay frames (oldest first) to `out` and
    /// returns true while entries remain. The file lock is held only for the
    /// bounded read; the caller writes the frames outside every session lock.
    /// Frames belong to the session allocator.
    pub fn replayBatch(self: *Session, replay: *Replay, out: *std.ArrayList([]u8), budget: usize) !bool {
        self.file_mutex.lockUncancelable(self.rt.io);
        defer self.file_mutex.unlock(self.rt.io);
        return self.replayBatchLocked(replay, out, budget);
    }

    pub fn replayBatchLocked(self: *Session, replay: *Replay, out: *std.ArrayList([]u8), budget: usize) !bool {
        const Ctx = struct {
            s: *Session,
            out: *std.ArrayList([]u8),
            failed: bool = false,
            fn each(c: *@This(), id: u64, kind: journal_mod.Kind, obj: std.json.ObjectMap) void {
                const frame = (c.s.replayFrame(id, kind, obj) catch {
                    c.failed = true;
                    return;
                }) orelse return;
                c.out.append(c.s.allocator, frame) catch {
                    c.s.allocator.free(frame);
                    c.failed = true;
                };
            }
        };
        var ctx = Ctx{ .s = self, .out = out };
        const more = try replay.readBatch(&self.journal, &ctx, Ctx.each, budget);
        if (ctx.failed) return error.OutOfMemory;
        return more;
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
        const rules = try self.copySkillVisibility(self.allocator);
        defer {
            for (rules) |*r| {
                var rr = r.*;
                rr.deinit(self.allocator);
            }
            self.allocator.free(rules);
        }
        const sc = self.workspace.harness.skillsCounts(rules);
        const mc = self.workspace.mcp.counts();
        const usage = self.usageSnapshot();
        const effective_model = try self.effectiveModelDup(self.allocator, settings.model);
        defer self.allocator.free(effective_model);
        var o = try frames.JsonObject.init(self.allocator);
        defer o.deinit();
        try o.str("session_id", self.id);
        try o.str("workspace", self.workspace.path);
        try o.boolean("long_tasks_result", true);
        try o.str("title", title);
        try o.int("max_depth", self.maxDepth());
        if (self.factory_cli) try o.boolean("factory_cli", true);
        try o.optStr("parent_id", if (self.parent) |p| p.id else null);
        try o.str("mode", self.policy().getMode().toString());
        try o.str("sandbox", self.rt.sandbox.toString());
        try o.str("model", effective_model);
        try o.str("subagent_model", settings.subagent_model);
        try o.int("skills_count", @intCast(sc.model_visible));
        try o.int("skills_model_visible", @intCast(sc.model_visible));
        try o.int("skills_total", @intCast(sc.total));
        try o.int("mcp_ready", @intCast(mc.ready));
        try o.int("mcp_enabled", @intCast(mc.enabled));
        try o.int("mcp_failed", @intCast(mc.failed));
        try o.boolean("busy", self.isBusy());
        try o.boolean("kernel_alive", self.kernel.isAlive());
        try o.int("total_tokens", @intCast(usage.input_tokens + usage.output_tokens));
        try o.int("input_tokens", @intCast(usage.input_tokens));
        try o.int("output_tokens", @intCast(usage.output_tokens));
        try o.int("cache_read_tokens", @intCast(usage.cache_read_tokens));
        try o.int("cache_creation_tokens", @intCast(usage.cache_creation_tokens));
        try o.boolean("cache_reported", usage.cache_reported);
        try o.boolean("prefix_frozen", usage.prefix_frozen);
        try o.int("history_bytes", @intCast(self.historyBytes()));
        try o.int("compact_threshold", @import("../agent/loop.zig").AUTO_COMPACT_BYTES);
        try o.int("turn_count", @intCast(self.root().turnCount()));
        try o.boolean("redo_available", self.root().redoAvailable());
        if (self.journal_degraded.load(.acquire)) try o.boolean("journal_degraded", true);
        return o.finish();
    }

    /// Re-sends the whole path to every subscribed client, as on attach
    /// (`session.attached` first, so clients start from a clean slate),
    /// followed by `session.snapshot`. History is read in bounded batches and
    /// published between locks, so a long session never queues its whole
    /// history behind the session file lock or overflows a client's queue.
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
            var replay = self.beginReplayLocked() catch |err| return self.logReplayFailure(err);
            defer replay.deinit(self.allocator);
            var frames_out: std.ArrayList([]u8) = .empty;
            defer frames_out.deinit(self.allocator);
            while (true) {
                frames_out.clearRetainingCapacity();
                const more = self.replayBatchLocked(&replay, &frames_out, REPUBLISH_BATCH_BYTES) catch |err| {
                    for (frames_out.items) |f| self.allocator.free(f);
                    return self.logReplayFailure(err);
                };
                for (frames_out.items) |f| {
                    defer self.allocator.free(f);
                    self.rt.publish(self.id, f);
                }
                if (!more) break;
            }
        }
        const snap = self.snapshotJson() catch return;
        defer self.allocator.free(snap);
        const snap_frame = frames.formatEnvelope(self.allocator, "session.snapshot", self.id, 0, snap) catch return;
        defer self.allocator.free(snap_frame);
        self.rt.publish(self.id, snap_frame);
    }

    fn logReplayFailure(self: *Session, err: anyerror) void {
        std.log.warn("republish failed for {s}: {s}", .{ self.id, @errorName(err) });
    }

    // ---------------------------------------------------------------- events

    /// Assigns the next seq, optionally records the event as an entry of the
    /// session file (its id is the seq), and publishes to subscribed clients.
    /// Child sessions also forward a one-line summary of notable events to
    /// their ancestors as `rlm.child_event`.
    pub fn emit(self: *Session, event_type: []const u8, payload_json: []const u8, persist: bool) void {
        {
            self.file_mutex.lockUncancelable(self.rt.io);
            defer self.file_mutex.unlock(self.rt.io);
            var seq: u64 = undefined;
            var write_err: ?anyerror = null;
            if (persist) {
                seq = self.appendEventLocked(event_type, payload_json) catch |err| blk: {
                    std.log.warn("event append failed for {s}: {s}", .{ self.id, @errorName(err) });
                    write_err = err;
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
            if (write_err) |err| {
                if (!self.journal_degraded.swap(true, .acq_rel)) {
                    self.publishDegradedNoticeLocked(err);
                }
            }
        }
        if (self.parent) |p| self.forwardToParent(p, event_type, payload_json);
    }

    fn publishDegradedNoticeLocked(self: *Session, err: anyerror) void {
        const msg = std.fmt.allocPrint(self.allocator, "Could not write the session file ({s}); session changes are not being saved.", .{@errorName(err)}) catch return;
        defer self.allocator.free(msg);
        var o = frames.JsonObject.init(self.allocator) catch return;
        defer o.deinit();
        o.str("message", msg) catch return;
        const payload = o.finish() catch return;
        defer self.allocator.free(payload);
        self.seq += 1;
        const err_frame = frames.formatEnvelope(self.allocator, "error", self.id, self.seq, payload) catch return;
        defer self.allocator.free(err_frame);
        self.rt.publish(self.id, err_frame);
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
        if (std.mem.eql(u8, event_type, "rlm.child_event")) {
            parent.emit(event_type, payload_json, false);
            return;
        }
        if (!isActivity(event_type)) return;
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, payload_json, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const line = (activityLine(self.allocator, event_type, parsed.value.object) catch return) orelse return;
        defer self.allocator.free(line);
        var o = frames.JsonObject.init(self.allocator) catch return;
        defer o.deinit();
        o.str("session_id", self.id) catch return;
        o.str("worker", self.title) catch return;
        o.str("line", line) catch return;
        const json = o.finish() catch return;
        defer self.allocator.free(json);
        self.rt.scheduler.publishActivity(self, parent, line, json);
    }

    fn isActivity(event: []const u8) bool {
        return std.mem.eql(u8, event, "llm.text_done") or std.mem.eql(u8, event, "ptc.exec_start") or
            std.mem.eql(u8, event, "ptc.exec_end") or std.mem.eql(u8, event, "error");
    }

    pub fn activityLine(a: Allocator, event: []const u8, obj: std.json.ObjectMap) !?[]u8 {
        if (!isActivity(event)) return null;
        const detail = frames.getStringField(obj, "text") orelse frames.getStringField(obj, "code") orelse
            frames.getStringField(obj, "message") orelse (if (frames.getBoolField(obj, "ok")) |ok| (if (ok) "ok" else "failed") else "");
        const prefix = journal_mod.utf8Prefix(detail, 240);
        return try std.fmt.allocPrint(a, "[{s}] {s}{s}", .{ event, prefix, if (detail.len > prefix.len) "…" else "" });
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
        var append_err: ?anyerror = null;
        {
            self.file_mutex.lockUncancelable(self.rt.io);
            defer self.file_mutex.unlock(self.rt.io);
            var o = try frames.JsonObject.init(a);
            defer o.deinit();
            try o.raw("item", item_json);
            const extra = try o.finish();
            defer a.free(extra);
            _ = self.appendEntryLocked(.{ .kind = .item }, extra, .leaf) catch |err| {
                std.log.warn("history append failed for {s}: {s}", .{ self.id, @errorName(err) });
                self.journal_degraded.store(true, .release);
                append_err = err;
            };
        }
        if (append_err) |err| {
            const msg = std.fmt.allocPrint(a, "Could not write the session file ({s}); this turn is not being saved.", .{@errorName(err)}) catch null;
            if (msg) |m| {
                defer a.free(m);
                self.emitMessage("error", "message", m, false);
            }
            return err;
        }
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        try self.history.ensureUnusedCapacity(a, 1);
        if (umsg != null) try self.user_messages.ensureUnusedCapacity(a, 1);
        self.history.appendAssumeCapacity(dup);
        self.history_bytes += journal_mod.contextBytes(dup);
        if (umsg) |m| self.user_messages.appendAssumeCapacity(m);
    }

    /// Records a compaction: a `compaction` entry (the file is never
    /// rewritten) and a history that starts over from the summary.
    /// Caller holds the turn.
    pub fn appendCompaction(self: *Session, summary: []const u8, trigger: CompactionTrigger, input_tokens: ?u64, output_tokens: ?u64) !void {
        const a = self.allocator;
        const item = try journal_mod.summaryItem(a, summary);
        errdefer a.free(item);
        const entry = try std.json.Stringify.valueAlloc(a, .{
            .summary = summary,
            .trigger = @tagName(trigger),
            .focus = if (trigger == .manual and trigger.manual.len > 0) trigger.manual else null,
            .before_bytes = self.historyBytes(),
            .before_items = self.historyItems().len,
            .after_bytes = item.len,
            .threshold_bytes = if (trigger == .automatic) trigger.automatic else null,
            .summary_input_tokens = input_tokens,
            .summary_output_tokens = output_tokens,
        }, .{ .emit_null_optional_fields = false });
        defer a.free(entry);
        const payload = try std.json.Stringify.valueAlloc(a, .{ .summary = summary }, .{});
        defer a.free(payload);
        {
            self.file_mutex.lockUncancelable(self.rt.io);
            defer self.file_mutex.unlock(self.rt.io);
            const id = try self.appendEntryLocked(.{ .kind = .compaction }, entry, .leaf);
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
        self.unfreezeInstructionsLocked();
    }

    pub fn messagesJson(self: *Session, role: ?[]const u8, start: i64, limit: i64) ![]u8 {
        self.file_mutex.lockUncancelable(self.rt.io);
        defer self.file_mutex.unlock(self.rt.io);
        return @import("messages.zig").read(&self.journal, role, start, limit);
    }

    pub fn searchHistoryJson(self: *Session, query: []const u8, role: ?[]const u8, limit: i64) ![]u8 {
        self.file_mutex.lockUncancelable(self.rt.io);
        defer self.file_mutex.unlock(self.rt.io);
        return @import("messages.zig").search(&self.journal, query, role, limit);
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

    pub const WindowInstructions = struct {
        instructions: []u8,
        delta_notice: ?[]u8,

        pub fn deinit(self: *WindowInstructions, a: Allocator) void {
            a.free(self.instructions);
            if (self.delta_notice) |n| a.free(n);
            self.* = undefined;
        }
    };

    fn unfreezeInstructionsLocked(self: *Session) void {
        const a = self.allocator;
        inline for (.{ "frozen_instructions", "frozen_mode_section", "frozen_skills_index", "frozen_agents_index", "frozen_mcp_index" }) |field| {
            if (@field(self, field)) |buf| {
                a.free(buf);
                @field(self, field) = null;
            }
        }
    }

    pub fn setModelOverride(self: *Session, model: []const u8) !void {
        const trimmed = std.mem.trim(u8, model, " \r\n\t");
        const dup = if (trimmed.len > 0) try self.allocator.dupe(u8, trimmed) else null;
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        if (self.model_override) |old| self.allocator.free(old);
        self.model_override = dup;
    }

    pub fn modelOverrideDup(self: *Session, a: Allocator) !?[]u8 {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        return if (self.model_override) |m| try a.dupe(u8, m) else null;
    }

    pub fn effectiveModelDup(self: *Session, a: Allocator, default_model: []const u8) ![]u8 {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        return try a.dupe(u8, self.model_override orelse default_model);
    }

    pub fn hasFrozenInstructions(self: *Session) bool {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        return self.frozen_instructions != null;
    }

    pub fn frozenInstructionsDup(self: *Session) !?[]u8 {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        return if (self.frozen_instructions) |fi| try self.allocator.dupe(u8, fi) else null;
    }

    /// Freezes the assembled instructions for the current compaction window.
    /// Any mid-window changes to dynamic sections are emitted once as a trailing
    /// developer notice instead of mutating the cached system prompt prefix.
    pub fn resolveWindowInstructions(self: *Session, current: *const harness_mod.InstructionsResult) !WindowInstructions {
        const a = self.allocator;
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);

        if (self.frozen_instructions == null) {
            errdefer self.unfreezeInstructionsLocked();
            self.frozen_instructions = try a.dupe(u8, current.text);
            self.frozen_mode_section = try a.dupe(u8, current.mode_section);
            self.frozen_skills_index = try a.dupe(u8, current.skills_index);
            self.frozen_agents_index = try a.dupe(u8, current.agents_index);
            self.frozen_mcp_index = try a.dupe(u8, current.mcp_index);
            return .{ .instructions = try a.dupe(u8, self.frozen_instructions.?), .delta_notice = null };
        }

        const sections = .{
            .{ "frozen_mode_section", current.mode_section, "Permission mode" },
            .{ "frozen_skills_index", current.skills_index, "Skills index" },
            .{ "frozen_agents_index", current.agents_index, "Subagents index" },
            .{ "frozen_mcp_index", current.mcp_index, "MCP servers index" },
        };
        var delta: std.Io.Writer.Allocating = .init(a);
        defer delta.deinit();
        inline for (sections) |sec| {
            const field = sec[0];
            const next_val = sec[1];
            const label = sec[2];
            const prev_val = @field(self, field) orelse "";
            if (!std.mem.eql(u8, prev_val, next_val)) {
                const updated = try a.dupe(u8, next_val);
                if (@field(self, field)) |old| a.free(old);
                @field(self, field) = updated;
                if (delta.written().len == 0) {
                    try delta.writer.writeAll("[Session update — system prompt prefix frozen for prompt cache]");
                }
                const body = std.mem.trim(u8, next_val, " \r\n\t");
                try delta.writer.print("\n\n### {s}\n{s}", .{ label, if (body.len > 0) body else "(none)" });
            }
        }
        return .{
            .instructions = try a.dupe(u8, self.frozen_instructions.?),
            .delta_notice = if (delta.written().len > 0) try delta.toOwnedSlice() else null,
        };
    }

    pub const UsageSnapshot = struct {
        input_tokens: u64,
        output_tokens: u64,
        cache_read_tokens: u64,
        cache_creation_tokens: u64,
        cache_reported: bool,
        prefix_frozen: bool,
    };

    pub fn usageSnapshot(self: *Session) UsageSnapshot {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        return .{
            .input_tokens = self.input_tokens,
            .output_tokens = self.output_tokens,
            .cache_read_tokens = self.cache_read_tokens,
            .cache_creation_tokens = self.cache_creation_tokens,
            .cache_reported = self.cache_reported,
            .prefix_frozen = self.frozen_instructions != null,
        };
    }

    /// Counts reported tokens and journals which counts the provider supplied for this request.
    pub fn addUsage(self: *Session, input: ?u64, output: ?u64, cache_read: ?u64, cache_creation: ?u64) void {
        {
            self.mutex.lockUncancelable(self.rt.io);
            defer self.mutex.unlock(self.rt.io);
            self.input_tokens += input orelse 0;
            self.output_tokens += output orelse 0;
            if (cache_read) |cr| {
                self.cache_read_tokens += cr;
                self.cache_reported = true;
            }
            if (cache_creation) |cc| {
                self.cache_creation_tokens += cc;
                self.cache_reported = true;
            }
        }
        const extra = std.json.Stringify.valueAlloc(self.allocator, .{
            .input_tokens = input,
            .output_tokens = output,
            .cache_read_tokens = cache_read,
            .cache_creation_tokens = cache_creation,
        }, .{ .emit_null_optional_fields = false }) catch return;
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
        return self.tryBeginPrompt(false);
    }

    pub fn tryBeginPrompt(self: *Session, accepts_steer: bool) bool {
        {
            self.mutex.lockUncancelable(self.rt.io);
            defer self.mutex.unlock(self.rt.io);
            if (self.busy) return false;
            self.busy = true;
            self.steering.accepts_steer = accepts_steer;
            self.cancel.reset();
            self.shell_cancel.reset();
        }
        self.emit("daemon.status", "{\"state\":\"running\"}", false);
        return true;
    }

    pub fn end(self: *Session) void {
        if (self.parent == null) {
            self.kernel.scheduleSnapshot();
            self.updateIndex();
        }
        @import("../agent/steering.zig").finish(self);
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
            .skill_root = req.skill_root,
            .protected = req.protected,
            .cwd = req.cwd,
            .command = req.command,
            .sandboxed = req.sandboxed,
            .escalate = req.escalate,
            .read_only = req.read_only,
            .always_allowed = req.always_allowed,
            .mcp_server = req.mcp_server,
            .mcp_tool = req.mcp_tool,
        });
        switch (verdict) {
            .allow => return .allowed,
            .deny => {
                if (req.effect == .mcp) {
                    return .{ .rejected = try self.allocator.dupe(u8, "Plan mode only allows read-only MCP tools") };
                }
                return .{ .rejected = try std.fmt.allocPrint(self.allocator, "Blocked by permission mode '{s}' ({s}{s} is not allowed)", .{ pol.getMode().toString(), req.kind, if (req.escalate) " outside the sandbox" else "" }) };
            },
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
        if (req.effect == .mcp) {
            try o.str("mcp_server", req.mcp_server);
            try o.str("mcp_tool", req.mcp_tool);
            try o.str("description", req.mcp_description);
        }
        const request_json = try o.finish();
        errdefer if (!transferred) self.allocator.free(request_json);
        const cwd = try self.allocator.dupe(u8, req.cwd);
        errdefer if (!transferred) self.allocator.free(cwd);
        const command = try self.allocator.dupe(u8, req.command);
        errdefer if (!transferred) self.allocator.free(command);
        const mcp_server = try self.allocator.dupe(u8, req.mcp_server);
        errdefer if (!transferred) self.allocator.free(mcp_server);
        const mcp_tool = try self.allocator.dupe(u8, req.mcp_tool);
        errdefer if (!transferred) self.allocator.free(mcp_tool);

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
                .mcp_server = mcp_server,
                .mcp_tool = mcp_tool,
                .request_json = request_json,
                .review_fallback = review_fallback,
            });
            transferred = true;
            r.emit("approval.request", request_json, false);
        }
        self.fireNotificationHook("approval_prompt", req.kind);
        return self.awaitDecision(r, id, req.token);
    }

    pub fn hookContext(self: *Session, token: ?*shell.CancelToken) hooks_mod.RunContext {
        return .{
            .workspace = self.workspace.path,
            .home_dir = self.rt.paths.home_dir,
            .claude_home = self.rt.claude_home,
            .session_id = self.id,
            .base_env = self.rt.environ_map,
            .token = token,
        };
    }

    pub fn emitHookRuns(self: *Session, event: hooks_mod.Event, tool_name: ?[]const u8, runs: []const hooks_mod.HookRun) void {
        for (runs) |r| {
            var o = frames.JsonObject.init(self.allocator) catch continue;
            defer o.deinit();
            o.str("event", event.toString()) catch continue;
            o.optStr("tool", tool_name) catch continue;
            o.str("command", r.command) catch continue;
            o.str("source", r.source.toString()) catch continue;
            o.optStr("plugin", r.plugin_name) catch continue;
            o.int("exit_code", r.exit_code) catch continue;
            o.boolean("timed_out", r.timed_out) catch continue;
            o.int("duration_ms", r.duration_ms) catch continue;
            o.str("decision", @tagName(r.decision)) catch continue;
            o.str("reason", r.reason) catch continue;
            const json = o.finish() catch continue;
            defer self.allocator.free(json);
            self.emit("hook.executed", json, true);
        }
    }

    const NotifyJob = struct {
        workspace: []u8,
        home_dir: []u8,
        claude_home: ?[]u8,
        session_id: []u8,
        notification_type: []u8,
        message: []u8,
        base_env: ?*const std.process.Environ.Map,

        fn deinit(self: *NotifyJob, a: Allocator) void {
            a.free(self.workspace);
            a.free(self.home_dir);
            if (self.claude_home) |ch| a.free(ch);
            a.free(self.session_id);
            a.free(self.notification_type);
            a.free(self.message);
            a.destroy(self);
        }
    };

    fn runNotificationJob(a: Allocator, io: std.Io, job: *NotifyJob) void {
        defer job.deinit(a);
        var o = frames.JsonObject.init(a) catch return;
        defer o.deinit();
        o.str("hook_event_name", "Notification") catch return;
        o.str("session_id", job.session_id) catch return;
        o.str("cwd", job.workspace) catch return;
        o.str("notification_type", job.notification_type) catch return;
        o.str("message", job.message) catch return;
        const payload = o.finish() catch return;
        defer a.free(payload);

        const aliases: []const []const u8 = if (std.mem.eql(u8, job.notification_type, "approval_prompt"))
            &.{"permission_prompt"}
        else
            &.{};
        var out = hooks_mod.runEvent(a, io, .{
            .workspace = job.workspace,
            .home_dir = job.home_dir,
            .claude_home = job.claude_home,
            .session_id = job.session_id,
            .base_env = job.base_env,
        }, .Notification, job.notification_type, aliases, payload) catch return;
        out.deinit(a);
    }

    pub fn fireNotificationHook(self: *Session, notification_type: []const u8, message: []const u8) void {
        const aliases: []const []const u8 = if (std.mem.eql(u8, notification_type, "approval_prompt"))
            &.{"permission_prompt"}
        else
            &.{};
        if (!hooks_mod.hasMatchingHooks(self.allocator, self.rt.io, self.hookContext(null), .Notification, notification_type, aliases)) return;
        const a = self.allocator;
        const job = a.create(NotifyJob) catch return;
        job.* = .{
            .workspace = a.dupe(u8, self.workspace.path) catch {
                a.destroy(job);
                return;
            },
            .home_dir = a.dupe(u8, self.rt.paths.home_dir) catch {
                a.free(job.workspace);
                a.destroy(job);
                return;
            },
            .claude_home = if (self.rt.claude_home) |ch| (a.dupe(u8, ch) catch {
                a.free(job.workspace);
                a.free(job.home_dir);
                a.destroy(job);
                return;
            }) else null,
            .session_id = a.dupe(u8, self.id) catch {
                if (job.claude_home) |ch| a.free(ch);
                a.free(job.workspace);
                a.free(job.home_dir);
                a.destroy(job);
                return;
            },
            .notification_type = a.dupe(u8, notification_type) catch {
                a.free(job.session_id);
                if (job.claude_home) |ch| a.free(ch);
                a.free(job.workspace);
                a.free(job.home_dir);
                a.destroy(job);
                return;
            },
            .message = a.dupe(u8, message) catch {
                a.free(job.notification_type);
                a.free(job.session_id);
                if (job.claude_home) |ch| a.free(ch);
                a.free(job.workspace);
                a.free(job.home_dir);
                a.destroy(job);
                return;
            },
            .base_env = self.rt.environ_map,
        };
        self.rt.tasks.spawn(runNotificationJob, .{ a, self.rt.io, job }) catch {
            job.deinit(a);
        };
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
            .description = req.mcp_description,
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
        if (std.mem.eql(u8, kind, "mcp.call")) return "an MCP tool call";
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
                    } else if (a.effect == .mcp) {
                        r.policy_storage.rememberMcp(a.mcp_server, a.mcp_tool);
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

    // -------------------------------------------------------------- skills

    pub fn setSkillVisibility(self: *Session, pattern: []const u8, vis: skills_mod.Visibility) !void {
        const r = self.root();
        {
            r.mutex.lockUncancelable(r.rt.io);
            defer r.mutex.unlock(r.rt.io);
            if (r.skill_visibility.getPtr(pattern)) |vp| {
                vp.* = vis;
            } else {
                const k = try r.allocator.dupe(u8, pattern);
                errdefer r.allocator.free(k);
                try r.skill_visibility.put(r.allocator, k, vis);
            }
        }
        var sv_obj = try frames.JsonObject.init(r.allocator);
        defer sv_obj.deinit();
        try sv_obj.str(pattern, vis.toString());
        const sv_json = try sv_obj.finish();
        defer r.allocator.free(sv_json);

        var o = try frames.JsonObject.init(r.allocator);
        defer o.deinit();
        try o.raw("skill_visibility", sv_json);
        const extra = try o.finish();
        defer r.allocator.free(extra);
        _ = r.appendEntry(.{ .kind = .session_info }, extra, .leaf) catch |err|
            std.log.warn("skill_visibility append failed for {s}: {s}", .{ r.id, @errorName(err) });
    }

    pub fn copySkillVisibility(self: *Session, a: Allocator) ![]skills_mod.VisibilityRule {
        const r = self.root();
        r.mutex.lockUncancelable(r.rt.io);
        defer r.mutex.unlock(r.rt.io);
        var out: std.ArrayList(skills_mod.VisibilityRule) = .empty;
        errdefer {
            for (out.items) |*item| item.deinit(a);
            out.deinit(a);
        }
        var it = r.skill_visibility.iterator();
        while (it.next()) |entry| {
            try out.append(a, .{
                .pattern = try a.dupe(u8, entry.key_ptr.*),
                .value = entry.value_ptr.*,
            });
        }
        return out.toOwnedSlice(a);
    }

    pub fn hasLoadedSkill(self: *Session, name: []const u8, body: []const u8) bool {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        for (self.pending_skills.items) |ps| {
            if (std.mem.eql(u8, ps.name, name) and std.mem.eql(u8, ps.body, body)) return true;
        }
        for (self.history.items) |item_json| {
            if (std.mem.indexOf(u8, item_json, "\"role\":\"user\"") == null) continue;
            var p = std.json.parseFromSlice(std.json.Value, self.allocator, item_json, .{}) catch continue;
            defer p.deinit();
            if (p.value != .object) continue;
            const c = frames.getStringField(p.value.object, "content") orelse continue;
            if (parseSkillMessage(c)) |parsed| {
                if (std.mem.eql(u8, parsed.name, name) and std.mem.eql(u8, parsed.body, body)) return true;
            }
        }
        return false;
    }

    pub fn queueSkillInjection(self: *Session, name: []const u8, source: []const u8, content: []const u8, body: []const u8) !void {
        const a = self.allocator;
        const n_dup = try a.dupe(u8, name);
        errdefer a.free(n_dup);
        const s_dup = try a.dupe(u8, source);
        errdefer a.free(s_dup);
        const c_dup = try a.dupe(u8, content);
        errdefer a.free(c_dup);
        const b_dup = try a.dupe(u8, body);
        errdefer a.free(b_dup);
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        try self.pending_skills.append(a, .{ .name = n_dup, .source = s_dup, .content = c_dup, .body = b_dup });
    }

    pub fn flushSkillInjections(self: *Session) void {
        var pending: std.ArrayList(PendingSkill) = .empty;
        {
            self.mutex.lockUncancelable(self.rt.io);
            defer self.mutex.unlock(self.rt.io);
            std.mem.swap(std.ArrayList(PendingSkill), &pending, &self.pending_skills);
        }
        defer {
            for (pending.items) |*ps| ps.deinit(self.allocator);
            pending.deinit(self.allocator);
        }
        for (pending.items) |ps| {
            const item = journal_mod.messageItem(self.allocator, "user", ps.content) catch continue;
            defer self.allocator.free(item);
            self.appendHistory(item) catch |err| {
                std.log.warn("skill append failed for {s}: {s}", .{ self.id, @errorName(err) });
                continue;
            };
            var o = frames.JsonObject.init(self.allocator) catch continue;
            defer o.deinit();
            o.str("name", ps.name) catch continue;
            o.str("source", ps.source) catch continue;
            o.str("via", "model") catch continue;
            const json = o.finish() catch continue;
            defer self.allocator.free(json);
            self.emit("skill.loaded", json, true);
        }
    }

    pub fn syncDiagnostics(self: *Session, diags: []const []const u8) void {
        const a = self.allocator;
        var to_emit: std.ArrayList([]u8) = .empty;
        defer {
            for (to_emit.items) |d| a.free(d);
            to_emit.deinit(a);
        }
        {
            self.mutex.lockUncancelable(self.rt.io);
            defer self.mutex.unlock(self.rt.io);
            if (diags.len == 0) {
                for (self.reported_diagnostics.items) |d| a.free(d);
                self.reported_diagnostics.clearRetainingCapacity();
                return;
            }
            for (diags) |d| {
                const seen = for (self.reported_diagnostics.items) |old| {
                    if (std.mem.eql(u8, old, d)) break true;
                } else false;
                if (!seen) {
                    const dup1 = a.dupe(u8, d) catch continue;
                    self.reported_diagnostics.append(a, dup1) catch {
                        a.free(dup1);
                        continue;
                    };
                    const dup2 = a.dupe(u8, d) catch continue;
                    to_emit.append(a, dup2) catch a.free(dup2);
                }
            }
        }
        for (to_emit.items) |d| {
            self.emitMessage("system.notice", "text", d, false);
        }
    }
};

pub const ParsedSkillMsg = struct {
    name: []const u8,
    body: []const u8,
    via_user: bool,
    invoke_raw: ?[]const u8,
};

pub fn parseSkillMessage(content: []const u8) ?ParsedSkillMsg {
    if (!std.mem.startsWith(u8, content, "<skill ")) return null;
    const tag_end = std.mem.indexOf(u8, content, ">\n") orelse return null;
    const header = content[0..tag_end];
    const body_start = tag_end + 2;
    const suffix = "\n</skill>";
    if (body_start > content.len or !std.mem.endsWith(u8, content[body_start..], suffix)) return null;
    const body = content[body_start .. content.len - suffix.len];
    const name = findXmlAttr(header, "name") orelse return null;
    const via = findXmlAttr(header, "via");
    const via_user = if (via) |v| std.mem.eql(u8, v, "user") else false;
    const invoke_raw = findXmlAttr(header, "invoke");
    return .{ .name = name, .body = body, .via_user = via_user, .invoke_raw = invoke_raw };
}

fn findXmlAttr(tag: []const u8, attr: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < tag.len) : (i += 1) {
        if (i > 0 and tag[i - 1] != ' ') continue;
        if (!std.mem.startsWith(u8, tag[i..], attr)) continue;
        const eq = i + attr.len;
        if (eq + 1 >= tag.len or tag[eq] != '=' or tag[eq + 1] != '"') continue;
        var j = eq + 2;
        while (j < tag.len) : (j += 1) {
            if (tag[j] == '\\' and j + 1 < tag.len) {
                j += 1;
                continue;
            }
            if (tag[j] == '"') return tag[eq + 2 .. j];
        }
        return null;
    }
    return null;
}

pub fn writeEscapedAttr(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '\\' => try w.writeAll("\\\\"),
            '"' => try w.writeAll("\\\""),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            else => try w.writeByte(c),
        }
    }
}

fn unescapeAttrAlloc(a: Allocator, s: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len) {
            i += 1;
            switch (s[i]) {
                'n' => try aw.writer.writeByte('\n'),
                'r' => try aw.writer.writeByte('\r'),
                else => |c| try aw.writer.writeByte(c),
            }
        } else {
            try aw.writer.writeByte(s[i]);
        }
    }
    return aw.toOwnedSlice();
}

/// Extracts the text of a real user message item, skipping daemon notices,
/// compaction summaries, direct `!` shell transcripts, and model-loaded skills.
/// User-invoked `/skill args` messages yield only the command line the user typed.
pub fn extractRealUserMessage(a: Allocator, item_json: []const u8) !?[]u8 {
    if (std.mem.indexOf(u8, item_json, "\"role\":\"user\"") == null) return null;
    var p = std.json.parseFromSlice(std.json.Value, a, item_json, .{}) catch return null;
    defer p.deinit();
    if (p.value != .object) return null;
    const is_user = std.mem.eql(u8, frames.getStringField(p.value.object, "role") orelse "", "user");
    if (!is_user) return null;
    const content = p.value.object.get("content") orelse return null;
    if (content == .array) {
        for (content.array.items) |part| {
            if (part == .object) if (frames.getStringField(part.object, "text")) |text| return try a.dupe(u8, text);
        }
        return try a.dupe(u8, "[Image]");
    }
    if (content != .string) return null;
    const t = content.string;
    if (std.mem.startsWith(u8, t, "[pylon]") or
        std.mem.startsWith(u8, t, "[Summary of the earlier conversation]") or
        std.mem.startsWith(u8, t, "[User ran shell command]"))
    {
        return null;
    }
    if (parseSkillMessage(t)) |sm| {
        if (!sm.via_user) return null;
        if (sm.invoke_raw) |inv| return try unescapeAttrAlloc(a, inv);
        return null;
    }
    if (std.mem.startsWith(u8, t, "<skill ")) return null;
    return try a.dupe(u8, t);
}
