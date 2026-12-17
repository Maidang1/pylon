const std = @import("std");
const wire = @import("../../core/protocol/wire.zig");
const frames = @import("../../core/protocol/frames.zig");
const policy_mod = @import("../policy/policy.zig");
const journal_mod = @import("journal.zig");
const LastCommit = @import("shadow_git.zig").LastCommit;
const Runtime = @import("../runtime.zig").Runtime;
const Kernel = @import("kernel.zig").Kernel;
const process = @import("../../core/process.zig");
const harness_mod = @import("../extensibility/harness/harness.zig");
const RefineProposal = @import("../extensibility/harness/proposal.zig").Proposal;
const skills_mod = @import("../extensibility/harness/skills.zig");
const hooks_mod = @import("../extensibility/hooks/hooks.zig");
const approval = @import("approval_gate.zig");
const context_window = @import("context_window.zig");
const events = @import("event_log.zig");

pub const EventLog = events.EventLog;
pub const ContextWindow = context_window.ContextWindow;
pub const ApprovalGate = approval.ApprovalGate;
pub const Questions = @import("questions.zig").Questions;
pub const TurnController = @import("turn_controller.zig").TurnController;

pub const ParentRef = events.ParentRef;
pub const Gate = approval.Gate;
pub const Approval = approval.Approval;
pub const ApprovalRequest = approval.ApprovalRequest;
pub const CompactionTrigger = context_window.CompactionTrigger;
pub const PendingSkill = context_window.PendingSkill;
pub const ParsedSkillMsg = context_window.ParsedSkillMsg;
pub const parseSkillMessage = context_window.parseSkillMessage;
pub const writeEscapedAttr = context_window.writeEscapedAttr;
pub const extractRealUserMessage = context_window.extractRealUserMessage;

const Allocator = std.mem.Allocator;
const pricing = @import("../llm/pricing.zig");
const llm = @import("../llm/responses.zig");
const Policy = policy_mod.Policy;
const Node = journal_mod.Node;

/// One conversation: model history, Python kernel, permission state and the
/// ordered event stream clients subscribe to. Subagents are child sessions
/// that share their root's policy and approval queue.
///
/// Everything durable lives in one append-only session file (`journal`):
/// UI events and model items are entries of the same tree, and the model
/// history is rebuilt from the entries on the current path.
const MAX_HOOK_EVENT_FIELD = 1024;

/// Hook command and reason text is usually short. Keep an explicit bound in
/// journaled audit events so huge wrapper scripts do not dominate sessions.
fn appendHookField(o: *frames.JsonObject, key: []const u8, value: []const u8, a: Allocator) !void {
    if (value.len <= MAX_HOOK_EVENT_FIELD) return o.str(key, value);
    const prefix = journal_mod.utf8Prefix(value, MAX_HOOK_EVENT_FIELD);
    const bounded = try std.fmt.allocPrint(a, "{s}...(truncated)", .{prefix});
    defer a.free(bounded);
    return o.str(key, bounded);
}

pub const Session = struct {
    rt: *Runtime,
    workspace: *@import("../runtime.zig").Workspace,
    mcp: @import("../mcp/registry.zig").McpRegistry,
    mcp_tasks: @import("../../core/tasks.zig").TaskGroup,
    allocator: Allocator,
    id: []u8,
    title: []u8,
    parent: ?*Session,
    depth: u32,
    factory_cli: bool,
    /// Set only while a managed driver owns this session. Protected by rt.factory_mutex.
    managed_factory_id: ?[32]u8 = null,
    // Session-owned immutable views let an in-flight child finish with the
    // options it observed, even if another client subsequently attaches.
    launch_arena: ?std.heap.ArenaAllocator = null,
    launch_profile: std.atomic.Value(?*Profile) = .init(null),
    /// A child may override the inherited delegation effort for its subtree.
    root_subagent_effort: ?frames.SubagentEffort = null,
    child_thinking: ?[]const u8 = null, // canonical static level
    child_provider: ?@import("../llm/responses.zig").Provider = null,
    child_profile: ?[]u8 = null,
    max_depth: std.atomic.Value(u32) = .init(2),
    max_depth_source: enum { default, env, global, inherited, chat } = .default, // event_log.mutex
    created_at_ms: i64,
    /// Manager owns one reference; snapshots/findLoadedRef add temporary ones.
    refs: std.atomic.Value(usize) = .init(1),

    event_log: EventLog,
    context: ContextWindow,
    /// Only the root constructs a gate. Descendants route through approvalGate().
    approval_gate: ?ApprovalGate,
    questions: Questions = .{},
    turn: TurnController,
    kernel: Kernel,

    /// `session-artifacts/<id>`: kernel snapshots and pending.json.
    artifact_dir: []u8,
    recovery_notice: ?[]const u8 = null,
    long_tasks: @import("task_control.zig").Control = .{},
    /// Only the root's lock is used. Independent of turn admission and scheduling.
    board_mutex: std.Io.Mutex = .init,
    retirement_mutex: std.Io.Mutex = .init,
    inbox_mutex: std.Io.Mutex = .init,
    agent_messages_paused: bool = false, // guarded by inbox_mutex
    /// Last shadow git commit written for this session (turn owner only).
    git_last: LastCommit = .{},
    /// Set by a root turn only when it executes Python or a shell.
    executed_code: bool = false,
    /// Write evidence for the active root checkpoint, protected by event_log.mutex.
    turn_writes: ?@import("shadow_git.zig").TurnWrites = null,
    /// Direct children registered by this session, including foreground gathers and skill forks.
    spawned_subagents: std.atomic.Value(u64) = .init(0),
    child_tool_uses: std.atomic.Value(u64) = .init(0),
    child_board_posts: std.atomic.Value(u64) = .init(0),

    /// Task history owned by the scheduler, under its mutex. Archived nodes belong to the root.
    archived_nodes_json: ?[]u8 = null,
    activity_lines: std.ArrayList([]u8) = .empty,

    /// Guards in-memory state, including turn admission, context, and root approvals.
    /// Acquire before event_log.mutex when both are needed.
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    proposals: std.ArrayList(RefineProposal) = .empty,
    archived: std.atomic.Value(bool) = .init(false),
    title_auto: bool = true,
    first_prompt: ?[]u8 = null,
    /// Session-scoped skill visibility overrides (root session only).
    skill_visibility: std.StringHashMapUnmanaged(skills_mod.Visibility) = .empty,
    /// Config diagnostics already emitted as `system.notice` in this session.
    reported_diagnostics: std.ArrayList([]u8) = .empty,
    /// Extra note injected into system prompt for `context: fork` child sessions.
    skill_dir_note: ?[]u8 = null,
    /// Tracks whether SessionStart hook has already fired in this process for this session.
    session_start_hook_fired: bool = false,

    /// Incremental replay state handed to a client writer (see `beginReplayLocked`).
    pub const Replay = journal_mod.Replay;

    pub const Init = struct {
        workspace: *@import("../runtime.zig").Workspace,
        id: []const u8,
        title: []const u8,
        parent: ?*Session = null,
        inherited_max_depth: ?u32 = null,
        mode: frames.PermissionMode = .ask,
        created_at_ms: i64,
        title_auto: bool = true,
        factory_cli: bool = false,
        subagent_effort: ?frames.SubagentEffort = null,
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
        self.* = .{
            .rt = rt,
            .workspace = opts.workspace,
            .mcp_tasks = .init(rt.io),
            .mcp = .session(opts.workspace.mcp, &self.mcp_tasks),
            .allocator = allocator,
            .id = id,
            .title = title,
            .parent = opts.parent,
            .factory_cli = opts.factory_cli,
            .root_subagent_effort = opts.subagent_effort,
            .depth = if (opts.parent) |p| p.depth + 1 else 0,
            .created_at_ms = opts.created_at_ms,
            .event_log = try EventLog.init(allocator, rt.io, path, opts.created_at_ms, opts.mode),
            .approval_gate = if (opts.parent == null) ApprovalGate.init(self, allocator, rt.io, opts.mode) else null,
            .turn = TurnController.init(rt.io, &self.mutex),
            .context = undefined,
            .kernel = undefined,
            .artifact_dir = artifact_dir,
            .title_auto = opts.title_auto,
        };
        if (opts.parent) |parent| {
            self.max_depth.store(opts.inherited_max_depth orelse parent.maxDepth(), .release);
            self.max_depth_source = .inherited;
        } else if (rt.globalRlmMaxDepth()) |depth| {
            self.max_depth.store(depth, .release);
            self.max_depth_source = .global;
        } else if (rt.getEnv("RLM_MAX_DEPTH")) |raw| {
            const depth = frames.parseRlmDepth(raw) orelse 0;
            if (depth > 0) {
                self.max_depth.store(depth, .release);
                self.max_depth_source = .env;
            }
        }
        errdefer self.event_log.deinit();
        errdefer if (self.approval_gate) |*gate| gate.deinit();
        errdefer self.turn.deinit(allocator);
        self.context = try ContextWindow.init(allocator, rt.io, &self.mutex);
        errdefer self.context.deinit();
        self.kernel = try rt.services.createKernel(self);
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
            .inherited_max_depth = header.inherited_max_depth,
            .subagent_effort = header.subagent_effort,
            .created_at_ms = header.created_at_ms,
        }, path);
        errdefer self.destroy();

        var loaded = try self.event_log.load();
        loaded.header.deinit(a);
        defer loaded.meta.deinit(a);
        const m = &loaded.meta;
        if (m.title) |t| self.setTitle(t);
        self.archived.store(m.archived, .release);
        self.title_auto = m.title_auto;
        if (m.max_depth) |depth| {
            self.max_depth.store(depth, .release);
            self.max_depth_source = .chat;
        }
        if (m.first_prompt) |f| self.first_prompt = try a.dupe(u8, f);
        if (self.approval_gate) |*gate| {
            if (m.mode) |mode| gate.policy.setMode(mode);
        }
        {
            var sv_it = m.skill_visibility.iterator();
            while (sv_it.next()) |entry| {
                const k = try a.dupe(u8, entry.key_ptr.*);
                errdefer a.free(k);
                try self.skill_visibility.put(a, k, entry.value_ptr.*);
            }
        }
        self.context.restoreUsage(m);

        if (parent == null) @import("rewind.zig").recoverPending(self);
        try self.rebuildContext();
        return self;
    }

    /// Frees the session. The kernel must already be stopped.
    pub fn clearAcpServers(self: *Session) !void {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        const owner = self.mcp.owner orelse return;
        try self.mcp.replaceAcp(owner, &.{});
    }

    pub fn retain(self: *Session) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *Session) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.destroy();
    }

    pub fn destroy(self: *Session) void {
        const a = self.allocator;
        if (self.launch_arena) |*arena| arena.deinit();
        self.mcp.deinit();
        self.questions.pending.deinit(a);
        self.turn.deinit(a);
        self.kernel.deinit();
        self.context.deinit();
        if (self.approval_gate) |*gate| gate.deinit();
        self.event_log.deinit();
        for (self.proposals.items) |*p| p.deinit(a);
        self.proposals.deinit(a);
        var sv_it = self.skill_visibility.keyIterator();
        while (sv_it.next()) |k| a.free(k.*);
        self.skill_visibility.deinit(a);
        for (self.reported_diagnostics.items) |d| a.free(d);
        self.reported_diagnostics.deinit(a);
        if (self.skill_dir_note) |note| a.free(note);
        if (self.archived_nodes_json) |json| a.free(json);
        for (self.activity_lines.items) |line| a.free(line);
        self.activity_lines.deinit(a);
        self.git_last.deinit(a);
        if (self.turn_writes) |*writes| writes.deinit(a);
        if (self.child_profile) |id| a.free(id);
        if (self.first_prompt) |f| a.free(f);
        a.free(self.artifact_dir);
        a.free(self.id);
        a.free(self.title);
        a.destroy(self);
    }

    const Launch = @import("../../core/protocol/launch.zig").Options;
    const Profile = struct { options: Launch, harness: harness_mod.HarnessManager };

    pub fn applyLaunch(self: *Session, options: ?Launch) !void {
        const r = self.root();
        if (options == null and r.launch_profile.load(.acquire) == null) return;
        if (r.isBusy()) {
            if (options != null) return error.SessionBusy;
            return;
        }
        r.mutex.lockUncancelable(r.rt.io);
        defer r.mutex.unlock(r.rt.io);
        var profile: ?*Profile = null;
        if (options) |opts| {
            if (r.launch_arena == null) r.launch_arena = std.heap.ArenaAllocator.init(r.allocator);
            const a = r.launch_arena.?.allocator();
            const copy = try a.create(Profile);
            const json = try std.json.Stringify.valueAlloc(r.allocator, opts, .{});
            defer r.allocator.free(json);
            copy.* = .{ .options = try std.json.parseFromSliceLeaky(Launch, a, json, .{ .allocate = .alloc_always }), .harness = r.workspace.harness };
            copy.harness.resources = copy.options.resources;
            profile = copy;
        }
        r.launch_profile.store(profile, .release);
        if (options != null and options.?.offline) r.discardAutoRefineLocked();
        r.context.unfreezeInstructionsLocked();
    }

    pub fn launchOptions(self: *Session) ?Launch {
        const profile = self.root().launch_profile.load(.acquire) orelse return null;
        return profile.options;
    }

    pub fn harness(self: *Session) *harness_mod.HarnessManager {
        return if (self.root().launch_profile.load(.acquire)) |profile| &profile.harness else &self.workspace.harness;
    }

    pub fn llmSnapshot(self: *Session) !@import("../runtime.zig").LlmSettings {
        var options = self.launchOptions() orelse Launch{};
        if (self.child_thinking) |thinking| options.thinking = thinking;
        var settings = try self.rt.launchSettings(options);
        errdefer settings.deinit(self.allocator);
        if (self.child_provider) |provider| {
            if (settings.provider != provider) return error.AgentProviderChanged;
            if (self.child_profile) |id| if (!std.mem.eql(u8, id, settings.providerId())) return error.AgentProviderChanged;
        }
        return settings;
    }

    pub fn root(self: *Session) *Session {
        var s = self;
        while (s.parent) |p| s = p;
        return s;
    }

    fn approvalGate(self: *Session) *ApprovalGate {
        return &self.root().approval_gate.?;
    }

    pub fn policy(self: *Session) *Policy {
        return &self.approvalGate().policy;
    }

    // ------------------------------------------------------------- metadata

    fn setTitle(self: *Session, title: []const u8) void {
        const dup = self.allocator.dupe(u8, title) catch return;
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        self.allocator.free(self.title);
        self.title = dup;
    }

    pub fn maxDepth(self: *Session) u32 {
        return self.max_depth.load(.acquire);
    }

    pub fn maxDepthStatus(self: *Session) struct { depth: u32, source: []const u8 } {
        self.event_log.mutex.lockUncancelable(self.rt.io);
        defer self.event_log.mutex.unlock(self.rt.io);
        return .{ .depth = self.maxDepth(), .source = @tagName(self.max_depth_source) };
    }

    pub fn subagentEffort(self: *Session) ?frames.SubagentEffort {
        if (self.root_subagent_effort) |level| return level;
        const parent = self.parent orelse return null;
        return (parent.subagentEffort() orelse return null).atDepth(1);
    }

    pub fn setMaxDepth(self: *Session, value: u32) !void {
        const json = try std.json.Stringify.valueAlloc(self.allocator, .{ .max_depth = value }, .{});
        defer self.allocator.free(json);
        self.event_log.mutex.lockUncancelable(self.rt.io);
        defer self.event_log.mutex.unlock(self.rt.io);
        _ = try self.event_log.appendEntryLocked(self, .{ .kind = .session_info }, json, .leaf);
        self.max_depth.store(value, .release);
        self.max_depth_source = .chat;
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
        return self.event_log.updatedAtMs();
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

    pub fn setArchived(self: *Session, archived: bool) !void {
        {
            self.mutex.lockUncancelable(self.rt.io);
            defer self.mutex.unlock(self.rt.io);
            if (self.archived.load(.acquire) == archived) return;
            _ = try self.appendEntry(.{ .kind = .session_info }, if (archived) "{\"archived\":true}" else "{\"archived\":false}", .leaf);
            self.archived.store(archived, .release);
            if (archived) self.discardAutoRefineLocked();
        }
        self.updateIndex();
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
        return self.approvalGate().setMode(mode);
    }

    pub fn turnCount(self: *Session) u64 {
        return self.event_log.turnCount();
    }

    pub fn redoAvailable(self: *Session) bool {
        return self.event_log.redoAvailable();
    }

    /// Refreshes this root session's row in `sessions/index.json`.
    pub fn updateIndex(self: *Session) void {
        if (self.parent != null) return;
        const entry = blk: {
            self.mutex.lockUncancelable(self.rt.io);
            defer self.mutex.unlock(self.rt.io);
            self.event_log.mutex.lockUncancelable(self.rt.io);
            defer self.event_log.mutex.unlock(self.rt.io);
            if (!self.event_log.journal.exists) return;
            const title = self.allocator.dupe(u8, self.title) catch return;
            const first = self.allocator.dupe(u8, self.first_prompt orelse "") catch {
                self.allocator.free(title);
                return;
            };
            const stat = std.Io.Dir.cwd().statFile(self.rt.io, self.event_log.journal.path, .{}) catch null;
            break :blk @import("store.zig").IndexEntry{
                .id = self.id,
                .title = title,
                .workspace = @constCast(self.workspace.path),
                .first_prompt = first,
                .mode = self.policy().getMode(),
                .turn_count = self.event_log.journal.turnCount(),
                .created_at_ms = self.created_at_ms,
                .updated_at_ms = self.event_log.updated_at_ms,
                .archived = self.archived.load(.acquire),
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
        self.event_log.mutex.lockUncancelable(self.rt.io);
        defer self.event_log.mutex.unlock(self.rt.io);
        if (self.rt.paths.temporary_state != null or self.event_log.journal.exists) return;
        const meta = try std.json.Stringify.valueAlloc(self.allocator, .{
            .title = self.title,
            .mode = self.policy().getMode().toString(),
            .title_auto = self.title_auto,
        }, .{});
        defer self.allocator.free(meta);
        _ = try self.event_log.appendEntryLocked(self, .{ .kind = .session_info }, meta, .leaf);
    }

    /// Reserves the next id (= seq) for an entry written later with `.id` set.
    pub fn reserveId(self: *Session) u64 {
        return self.event_log.reserveId();
    }

    pub fn leafId(self: *Session) ?u64 {
        return self.event_log.leafId();
    }

    pub fn appendEntry(self: *Session, node: Node, extra: []const u8, parent: ParentRef) !u64 {
        return self.event_log.appendEntry(self, node, extra, parent);
    }

    /// Rebuilds the model history from the entries on the current path.
    pub fn rebuildContext(self: *Session) !void {
        return self.context.rebuildContext(&self.event_log);
    }

    /// Captures the replay boundary: the entries on the current path at this
    /// moment. Events appended afterwards publish to the live stream, so replay
    /// and live frames never overlap and leave no gap. Caller holds `event_log.mutex`.
    pub fn beginReplayLocked(self: *Session) !Replay {
        return self.event_log.beginReplayLocked();
    }

    /// Appends up to `budget` bytes of replay frames (oldest first) to `out` and
    /// returns true while entries remain. The file lock is held only for the
    /// bounded read; the caller writes the frames outside every session lock.
    /// Frames belong to the session allocator.
    pub fn replayBatch(self: *Session, replay: *Replay, out: *std.ArrayList([]u8), budget: usize) !bool {
        return self.event_log.replayBatch(self.id, replay, out, budget);
    }

    pub fn replayBatchLocked(self: *Session, replay: *Replay, out: *std.ArrayList([]u8), budget: usize) !bool {
        return self.event_log.replayBatchLocked(self.id, replay, out, budget);
    }

    /// Current session metadata snapshot payload for `session.snapshot`.
    pub fn snapshotJson(self: *Session) ![]u8 {
        const launch = self.root().launch_profile.load(.acquire);
        var settings = try self.rt.providerSettings(if (launch) |profile| profile.options else .{}, false);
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
        const sc = self.harness().skillsCounts(rules);
        const mc = self.mcp.counts();
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const usage = try self.context.usageDetails(scratch.allocator());
        const effective_model = try self.effectiveModelDup(self.allocator, settings.model);
        defer self.allocator.free(effective_model);
        var o = try frames.JsonObject.init(self.allocator);
        defer o.deinit();
        try o.str("session_id", self.id);
        try o.str("workspace", self.workspace.path);
        try o.boolean("long_tasks_result", true);
        try o.str("title", title);
        try o.int("max_depth", self.maxDepth());
        if (self.subagentEffort()) |level| try o.str("subagent_effort", @tagName(level));
        try o.boolean("turn_options", true);
        try o.boolean("turn_gate", true);
        try o.boolean("turn_autonomous", true);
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
        try o.raw("billing", try std.json.Stringify.valueAlloc(scratch.allocator(), usage.billing, .{}));
        try o.int("input_tokens", @intCast(usage.input_tokens));
        try o.int("output_tokens", @intCast(usage.output_tokens));
        try o.int("cache_read_tokens", @intCast(usage.cache_read_tokens));
        try o.int("cache_creation_tokens", @intCast(usage.cache_creation_tokens));
        try o.boolean("cache_reported", usage.cache_reported);
        try o.boolean("prefix_frozen", usage.prefix_frozen);
        try o.int("history_bytes", @intCast(self.historyBytes()));
        try o.int("compact_threshold", context_window.AUTO_COMPACT_BYTES);
        var cfg = settings.config();
        cfg.model = effective_model;
        const limits = @import("../llm/context_limits.zig").limits(cfg, self.rt.paths.environ_map);
        try o.int("compact_threshold_tokens", @intCast(limits.threshold));
        if (usage.last_input) |n| try o.int("context_input_tokens", @intCast(n));
        if (self.context.contextBreakdown()) |breakdown| {
            try o.raw("context_breakdown", try std.json.Stringify.valueAlloc(scratch.allocator(), breakdown, .{}));
        }
        try o.int("turn_count", @intCast(self.root().turnCount()));
        try o.boolean("redo_available", self.root().redoAvailable());
        if (self.event_log.degraded.load(.acquire)) try o.boolean("journal_degraded", true);
        return o.finish();
    }

    /// Publishes the current path in order, then sends fresh session metadata.
    pub fn republish(self: *Session) void {
        self.event_log.republishPath(self) catch |err| {
            std.log.warn("republish failed for {s}: {s}", .{ self.id, @errorName(err) });
            return;
        };
        const snap = self.snapshotJson() catch return;
        defer self.allocator.free(snap);
        const snap_frame = frames.formatEnvelope(self.allocator, "session.snapshot", self.id, 0, snap) catch return;
        defer self.allocator.free(snap_frame);
        self.rt.publish(self.id, snap_frame);
    }

    // ---------------------------------------------------------------- events

    /// Assigns the next seq, optionally records the event as an entry of the
    /// session file (its id is the seq), and publishes to subscribed clients.
    /// Child sessions also forward a one-line summary of notable events to
    /// their ancestors as `rlm.child_event`.
    pub fn emitJson(self: *Session, event: wire.Event, payload_json: []const u8, persist: bool) void {
        self.emitJsonWithImages(event, payload_json, persist, &.{});
    }

    pub fn emitJsonWithImages(self: *Session, event: wire.Event, payload_json: []const u8, persist: bool, images: []const std.json.Value) void {
        self.event_log.publishEventWithImages(self, @tagName(event), payload_json, persist, images) catch return;
        if (self.parent) |p| self.forwardToParent(p, @tagName(event), payload_json);
    }

    pub fn emitEvent(self: *Session, event: wire.EventPayload, persist: bool) void {
        const json = wire.encodeEventPayload(self.allocator, event) catch return;
        defer self.allocator.free(json);
        self.emitJson(event, json, persist);
    }

    pub fn emitError(self: *Session, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.allocator, fmt, args) catch return;
        defer self.allocator.free(msg);
        self.emitEvent(.{ .@"error" = .{ .message = msg } }, true);
    }

    fn forwardToParent(self: *Session, parent: *Session, event_type: []const u8, payload_json: []const u8) void {
        if (std.mem.eql(u8, event_type, "rlm.child_event")) {
            parent.emitJson(.@"rlm.child_event", payload_json, false);
            return;
        }
        if (!isActivity(event_type)) return;
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, payload_json, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const line = (activityLine(self.allocator, event_type, parsed.value.object) catch return) orelse return;
        defer self.allocator.free(line);
        const worker = self.titleDup() catch return;
        defer self.allocator.free(worker);
        var o = frames.JsonObject.init(self.allocator) catch return;
        defer o.deinit();
        o.str("session_id", self.id) catch return;
        o.str("worker", worker) catch return;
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
        return self.context.appendHistory(self, item_json);
    }

    /// Records a compaction: a `compaction` entry (the file is never
    /// rewritten) and a history that starts over from the summary.
    /// Caller holds the turn.
    pub fn appendCompaction(self: *Session, summary: []const u8, trigger: CompactionTrigger, input_tokens: ?u64, output_tokens: ?u64) !void {
        return self.context.appendCompaction(self, summary, trigger, input_tokens, output_tokens);
    }

    pub fn messagesJson(self: *Session, role: ?[]const u8, start: i64, limit: i64) ![]u8 {
        return self.event_log.messagesJson(role, start, limit);
    }

    pub fn searchHistoryJson(self: *Session, query: []const u8, role: ?[]const u8, limit: i64) ![]u8 {
        return self.event_log.searchHistoryJson(query, role, limit);
    }

    /// History items for an LLM request. Valid while the caller holds the turn
    /// (only the turn owner mutates history).
    pub fn historyItems(self: *Session) []const []const u8 {
        return self.context.historyItems();
    }

    /// Copies real user message texts under `self.mutex`, preserving order
    /// across compactions. Safe to call on a root session from a subagent thread.
    pub fn copyUserHistory(self: *Session, a: Allocator) !std.ArrayList([]u8) {
        return self.context.copyUserHistory(a);
    }

    pub fn historyBytes(self: *Session) usize {
        return self.context.historyBytes();
    }

    /// Queues a message for the model (e.g. "the kernel was revived").
    pub fn queueNotice(self: *Session, text: []const u8) void {
        return self.context.queueNotice(text);
    }

    /// Appends queued notices to the history. Call only where a message may
    /// follow (not between a function call and its output). Turn owner only.
    pub fn flushNotices(self: *Session) void {
        return self.context.flushNotices(self);
    }

    pub fn setLastText(self: *Session, text: []const u8) void {
        return self.context.setLastText(text);
    }

    pub fn lastTextDup(self: *Session) ![]u8 {
        return self.context.lastTextDup();
    }

    pub const WindowInstructions = ContextWindow.WindowInstructions;
    pub const UsageSnapshot = ContextWindow.UsageSnapshot;

    pub fn setModelOverride(self: *Session, model: []const u8) !void {
        return self.context.setModelOverride(model);
    }

    pub fn modelOverrideDup(self: *Session, a: Allocator) !?[]u8 {
        return self.context.modelOverrideDup(a);
    }

    pub fn effectiveModelDup(self: *Session, a: Allocator, default_model: []const u8) ![]u8 {
        return self.context.effectiveModelDup(a, default_model);
    }

    pub fn hasFrozenInstructions(self: *Session) bool {
        return self.context.hasFrozenInstructions();
    }

    pub fn resolveWindowInstructions(self: *Session, current: *const harness_mod.InstructionsResult) !WindowInstructions {
        return self.context.resolveWindowInstructions(current);
    }

    pub fn usageSnapshot(self: *Session) UsageSnapshot {
        return self.context.usageSnapshot();
    }

    pub fn addUsage(self: *Session, cfg: llm.Config, meter: llm.Meter) pricing.Record {
        const row = pricing.record(self.allocator, self.rt.io, self.rt.paths.home_dir, cfg, meter);
        self.context.addUsage(self, row);
        return row;
    }

    pub fn helperUsageHooks(self: *Session) llm.Hooks {
        return .{ .ctx = self, .helper_session_id = self.id, .on_failed_usage = struct {
            fn charge(ctx: ?*anyopaque, cfg: llm.Config, meter: llm.Meter) void {
                const s: *Session = @ptrCast(@alignCast(ctx.?));
                _ = s.addUsage(cfg, meter);
            }
        }.charge };
    }

    pub fn totalTokens(self: *Session) u64 {
        return self.context.totalTokens();
    }

    pub fn takeShellExecId(self: *Session) u64 {
        return self.turn.takeShellExecId();
    }

    // ----------------------------------------------------------- turn state

    /// Claims exclusive use of the session (one turn / compaction / refine at
    /// a time). Returns false when something is already running.
    pub fn tryBegin(self: *Session) bool {
        return self.tryBeginPrompt(false);
    }

    pub fn tryBeginClose(self: *Session) bool {
        return self.turn.tryBeginClose();
    }

    pub fn beginClose(self: *Session) void {
        self.turn.beginClose();
    }

    pub fn cancelClose(self: *Session) void {
        self.turn.cancelClose();
    }

    pub fn tryBeginPrompt(self: *Session, accepts_steer: bool) bool {
        if (!self.turn.tryBeginPrompt(accepts_steer)) return false;
        if (self.rt.auto_refine_slot.load(.acquire)) |cancel| cancel.trigger();
        self.emitEvent(.{ .@"daemon.status" = .{ .state = "running" } }, false);
        return true;
    }

    /// Only clients that present cost notices and proposals count. An idle
    /// headless connection must not keep paid background work alive.
    pub fn observeAutoRefine(self: *Session, attached: bool) void {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        const c = &self.turn.auto_refine;
        if (attached) {
            c.observers += 1;
        } else {
            c.observers -= 1;
            if (c.observers == 0) self.discardAutoRefineLocked();
        }
    }

    /// Caller holds mutex. A manually requested review survives auto opt-out.
    pub fn discardAutoRefineLocked(self: *Session) void {
        self.turn.auto_refine.discard();
        var i = self.proposals.items.len;
        while (i > 0) {
            i -= 1;
            const p = self.proposals.items[i];
            if (p == .entry and p.entry.value.automatic) {
                var removed = self.proposals.orderedRemove(i);
                removed.deinit(self.allocator);
            }
        }
    }

    pub fn discardAutoRefine(self: *Session) void {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        self.discardAutoRefineLocked();
    }

    pub fn end(self: *Session) void {
        if (self.parent == null) {
            self.kernel.scheduleSnapshot();
            self.updateIndex();
        }
        self.rt.services.finishTurn(self);
    }

    pub fn isBusy(self: *Session) bool {
        return self.turn.isBusy();
    }

    pub fn isCancelled(self: *Session) bool {
        return self.turn.cancel.isSet() or self.rt.isStopping();
    }

    /// Stops the current turn: aborts the LLM stream, interrupts Python and
    /// in-flight host calls, rejects pending approvals and cascades to
    /// foreground subagents.
    pub fn interrupt(self: *Session) void {
        self.turn.interrupt();
        self.kernel.interrupt();
        self.wakeApprovals();
        self.rt.sessions.interruptChildren(self);
        self.rt.scheduler.notify();
    }

    pub fn askUser(self: *Session, token: *process.CancelToken, args: std.json.ObjectMap) ![]u8 {
        return Questions.ask(self, token, args);
    }

    // ------------------------------------------------------------- approvals

    /// Policy gate for a side effect. Blocks while the user decides (the
    /// request is shown to clients attached to the root session).
    pub fn requestApproval(self: *Session, req: ApprovalRequest) !Gate {
        return self.approvalGate().requestApproval(self, req);
    }

    pub fn hookContext(self: *Session, token: ?*process.CancelToken) hooks_mod.RunContext {
        return .{
            .workspace = self.workspace.path,
            .home_dir = self.rt.paths.home_dir,
            .claude_home = self.rt.claude_home,
            .session_id = self.id,
            .base_env = self.rt.environ_map,
            .token = token,
            .sandbox = .{
                .backend = self.rt.sandbox,
                .profile = self.rt.sandboxProfile(self.policy().getMode()),
            },
        };
    }

    pub fn emitHookRuns(self: *Session, event: hooks_mod.Event, tool_name: ?[]const u8, runs: []const hooks_mod.HookRun) void {
        for (runs) |r| {
            var o = frames.JsonObject.init(self.allocator) catch continue;
            defer o.deinit();
            o.str("event", event.toString()) catch continue;
            o.optStr("tool", tool_name) catch continue;
            appendHookField(&o, "command", r.command, self.allocator) catch continue;
            o.str("source", r.source.toString()) catch continue;
            o.optStr("plugin", r.plugin_name) catch continue;
            o.int("exit_code", r.exit_code) catch continue;
            o.boolean("timed_out", r.timed_out) catch continue;
            o.int("duration_ms", r.duration_ms) catch continue;
            o.str("decision", @tagName(r.decision)) catch continue;
            appendHookField(&o, "reason", r.reason, self.allocator) catch continue;
            const json = o.finish() catch continue;
            defer self.allocator.free(json);
            self.emitJson(.@"hook.executed", json, true);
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

    /// Wakes both approval and question waiters so they re-check cancellation.
    pub fn wakeApprovals(self: *Session) void {
        return self.approvalGate().wakeApprovals();
    }

    /// Resolves an approval of this session tree (call on the root).
    pub fn resolveApproval(self: *Session, call_id: []const u8, decision: frames.ApprovalDecision, feedback: ?[]const u8) bool {
        return self.approvalGate().resolveApproval(call_id, decision, feedback);
    }

    /// Calls `cb` with every still-pending approval request payload.
    pub fn forEachPendingApproval(self: *Session, ctx: anytype, comptime cb: fn (@TypeOf(ctx), []const u8) void) void {
        return self.approvalGate().forEachPendingApproval(ctx, cb);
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
            if (std.mem.eql(u8, p.id(), id)) return self.proposals.orderedRemove(i);
        }
        return null;
    }

    // -------------------------------------------------------------- skills

    pub fn setSkillVisibility(self: *Session, pattern: []const u8, vis: skills_mod.Visibility) !void {
        const r = self.root();
        r.mutex.lockUncancelable(r.rt.io);
        defer r.mutex.unlock(r.rt.io);
        if (r.skill_visibility.getPtr(pattern)) |vp| {
            vp.* = vis;
        } else {
            const k = try r.allocator.dupe(u8, pattern);
            errdefer r.allocator.free(k);
            try r.skill_visibility.put(r.allocator, k, vis);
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
        // Append under the lock so journal order matches the in-memory map.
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
        return self.context.hasLoadedSkill(name, body);
    }

    pub fn queueSkillInjection(self: *Session, name: []const u8, source: []const u8, content: []const u8, body: []const u8) !void {
        return self.context.queueSkillInjection(name, source, content, body);
    }

    pub fn flushSkillInjections(self: *Session) void {
        return self.context.flushSkillInjections(self);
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
            self.emitEvent(.{ .@"system.notice" = .{ .text = d } }, false);
        }
    }
};
