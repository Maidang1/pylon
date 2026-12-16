const std = @import("std");
const frames = @import("../../../core/protocol/frames.zig");
const shell = @import("../../../core/process.zig");
const loop = @import("../loop.zig");
const hooks_mod = @import("../../extensibility/hooks/hooks.zig");
const history = @import("history.zig");
const utf8Prefix = @import("../../session/journal.zig").utf8Prefix;
const messaging = @import("messaging.zig");
const family = @import("family.zig");
const retirement = @import("retirement.zig");
const child_options = @import("child_options.zig");
const delegation = @import("delegation.zig");
const verification = @import("verification.zig");
const ResolvedPath = @import("../../policy/policy.zig").ResolvedPath;
const Runtime = @import("../../runtime.zig").Runtime;
const Session = @import("../../session/session.zig").Session;

const Allocator = std.mem.Allocator;
const Agents = @import("../../extensibility/harness/agents.zig").DiscoveryResult;

const MAX_PARALLEL_SUBAGENTS = 4;
const RESULT_TAIL_BYTES = 4 * 1024;
const MAX_SUBAGENT_RESULT_BYTES = 16 * 1024;
const SUBAGENT_HEAD_BYTES = 4 * 1024;
const SUBAGENT_TAIL_BYTES = 4 * 1024;

pub const TaskStatus = enum {
    queued,
    running,
    done,
    killed,
    failed,

    pub fn toString(self: TaskStatus) []const u8 {
        return @tagName(self);
    }

    fn active(self: TaskStatus) bool {
        return self == .queued or self == .running;
    }
};

pub const TaskKind = enum { subagent, shell };

pub const Task = struct {
    id: []u8,
    owner: *Session,
    kind: TaskKind,
    name: []u8,
    /// Subagent task description or shell command.
    cmd: []u8,
    background: bool,
    status: TaskStatus = .queued,
    slot_held: bool = false,
    /// Concurrent wait/collect calls blocking on this task (each yields the
    /// parent's execution slot once and must not restore it early).
    waiter_count: u32 = 0,
    /// A worker thread is still running after the logical status changed
    /// (for example a killed subagent still unwinding).
    worker_running: bool = false,
    delegation: delegation.Delegation,
    scope_held: bool = false,
    evidence: ?verification.Evidence = null,
    followups: std.ArrayList([]u8) = .empty,
    steers: std.ArrayList([]u8) = .empty,
    retired: bool = false,
    replied_since_task: bool = false,
    progress_note: ?[]u8 = null,
    progress_note_at_ms: ?i64 = null,
    factory_context: ?[]u8 = null,
    factory_outputs: ?[]u8 = null,
    started_ms: i64,
    finished_ms: ?i64 = null,
    /// Subagent final answer, or the tail of a shell command's log.
    result: []u8,
    child: ?*Session = null,
    pgid: std.posix.pid_t = 0,
    log_path: ?[]u8 = null,

    fn canFinish(self: *Task) bool {
        return self.status == .running and !self.child.?.isCancelled() and !self.owner.isCancelled();
    }

    fn pending(self: *Task) usize {
        return self.steers.items.len + self.followups.items.len;
    }

    fn nextPrompt(self: *Task) []u8 {
        self.replied_since_task = false;
        return if (self.steers.items.len > 0) self.steers.orderedRemove(0) else self.followups.orderedRemove(0);
    }

    fn deinit(self: *Task, allocator: Allocator) void {
        self.delegation.arena.deinit();
        if (self.evidence) |ev| allocator.free(ev.json);
        allocator.free(self.id);
        allocator.free(self.name);
        if (self.progress_note) |note| allocator.free(note);
        allocator.free(self.cmd);
        allocator.free(self.result);
        for (self.followups.items) |prompt| allocator.free(prompt);
        self.followups.deinit(allocator);
        for (self.steers.items) |prompt| allocator.free(prompt);
        self.steers.deinit(allocator);
        if (self.factory_context) |json| allocator.free(json);
        if (self.factory_outputs) |json| allocator.free(json);
        if (self.log_path) |p| allocator.free(p);
        allocator.destroy(self);
    }
};

/// Registry of subagents and background shell commands across all sessions.
pub const RlmScheduler = struct {
    rt: *Runtime,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    // Any selected child can settle first. Wait on transitions, then recheck
    // the selection under the lock (a follow-up may already have requeued it).
    terminal_seq: std.atomic.Value(u32) = .init(0),
    tasks: std.ArrayList(*Task) = .empty,
    mention_windows: std.AutoHashMapUnmanaged(*Session, MentionWindow) = .empty,
    message_windows: std.AutoHashMapUnmanaged(*Session, MessageWindow) = .empty,
    next_seq: u64 = 1,
    running_subagents: usize = 0,

    pub fn init(rt: *Runtime) RlmScheduler {
        return .{ .rt = rt };
    }

    pub fn deinit(self: *RlmScheduler) void {
        self.mention_windows.deinit(self.rt.allocator);
        self.message_windows.deinit(self.rt.allocator);
        for (self.tasks.items) |t| t.deinit(self.rt.allocator);
        self.tasks.deinit(self.rt.allocator);
    }

    fn lock(self: *RlmScheduler) void {
        self.mutex.lockUncancelable(self.rt.io);
    }

    fn unlock(self: *RlmScheduler) void {
        self.mutex.unlock(self.rt.io);
    }

    /// Wakes waiters so they re-check cancellation (called on interrupt).
    pub fn notify(self: *RlmScheduler) void {
        self.lock();
        self.cond.broadcast(self.rt.io);
        self.unlock();
    }

    /// The owning model loop drains only steering messages at a safe
    /// boundary. Ordinary rlm.send follow-ups retain their FIFO turn order.
    pub fn takeChildSteer(self: *RlmScheduler, child: *Session) ?[]u8 {
        self.lock();
        defer self.unlock();
        for (self.tasks.items) |t| {
            if (t.child == child and !t.retired and t.status == .running and t.steers.items.len > 0)
                return t.steers.orderedRemove(0);
        }
        return null;
    }

    const MessageWindow = struct {
        available: i64 = 3,
        last: ?i64 = null,

        fn admit(self: *MessageWindow, now: i64) bool {
            const last = self.last orelse now;
            const refill = @divTrunc(now - last, 1000);
            self.available = @min(3, self.available + refill);
            self.last = if (self.available == 3) now else last + refill * 1000;
            if (self.available == 0) return false;
            self.available -= 1;
            return true;
        }
    };

    fn newTask(self: *RlmScheduler, owner: *Session, kind: TaskKind, prefix: []const u8, name_opt: ?[]const u8, cmd: []const u8, background: bool, args: ?std.json.ObjectMap) !*Task {
        const a = self.rt.allocator;
        self.lock();
        if (kind == .subagent) {
            self.loadHistoryLocked(owner.root()) catch |err| {
                self.unlock();
                return err;
            };
        }
        const parent_scope = if (kind == .subagent) self.scopeLocked(owner) else null;
        const seq = self.next_seq;
        self.next_seq += 1;
        self.unlock();
        var grant = try delegation.Delegation.init(a, self.rt.io, owner.workspace.path, parent_scope, args);
        errdefer grant.arena.deinit();
        const t = try a.create(Task);
        errdefer a.destroy(t);
        const id = try std.fmt.allocPrint(a, "{s}-{d}", .{ prefix, seq });
        errdefer a.free(id);
        const name = if (name_opt) |n| try a.dupe(u8, n) else try std.fmt.allocPrint(a, "{s}-{d}", .{ if (kind == .shell) "sh" else "worker", seq });
        errdefer a.free(name);
        const cmd_dup = try a.dupe(u8, cmd);
        errdefer a.free(cmd_dup);
        t.* = .{
            .id = id,
            .owner = owner,
            .kind = kind,
            .name = name,
            .cmd = cmd_dup,
            .background = background,
            .delegation = grant,
            .started_ms = self.rt.nowMs(),
            .result = try a.dupe(u8, ""),
        };
        return t;
    }

    fn scopeLocked(self: *RlmScheduler, child: *Session) ?delegation.Scope {
        if (child.parent == null) return null;
        for (self.tasks.items) |t| {
            if (t.child == child) return t.delegation.scope;
        }
        return null;
    }

    pub fn allowsWrite(self: *RlmScheduler, child: *Session, path: *const ResolvedPath) bool {
        if (child.parent == null) return true;
        self.lock();
        defer self.unlock();
        const scope = self.scopeLocked(child) orelse return true;
        return scope.allows(path);
    }

    // Earlier queued siblings have priority even if their threads start later.
    // A running sibling keeps its paths while yielding a slot or verifying.
    fn blockedLocked(self: *RlmScheduler, t: *Task) bool {
        const scope = t.delegation.scope orelse return false;
        var earlier = true;
        for (self.tasks.items) |other| {
            if (other == t) {
                earlier = false;
                continue;
            }
            if (other.owner != t.owner or !(other.scope_held or (earlier and other.status == .queued))) continue;
            const sibling = other.delegation.scope orelse continue;
            if (scope.overlaps(sibling)) return true;
        }
        return false;
    }

    fn register(self: *RlmScheduler, t: *Task) !void {
        if (t.child) |child| {
            if (self.rt.paths.temporary_state == null and t.factory_context == null) {
                try child.ensureDurable();
                try saveRoute(t, child);
            }
        }
        self.lock();
        defer self.unlock();
        if (t.owner.isCancelled()) return error.Interrupted;
        if (t.owner.parent != null) for (self.tasks.items) |parent| {
            if (parent.child == t.owner and parent.retired) return error.TaskClosed;
        };
        try self.tasks.append(self.rt.allocator, t);
        if (t.kind == .subagent) {
            _ = t.owner.spawned_subagents.fetchAdd(1, .monotonic);
            self.recordStateLocked(t);
        }
    }

    fn findLocked(self: *RlmScheduler, root: *Session, id: []const u8) ?*Task {
        for (self.tasks.items) |t| {
            if (!t.retired and t.owner.root() == root and std.mem.eql(u8, t.id, id)) return t;
        }
        return null;
    }

    fn directChildLocked(self: *RlmScheduler, owner: *Session, id: []const u8) !*Task {
        for (self.tasks.items) |t| {
            if (!t.retired and t.owner == owner and t.kind == .subagent and std.mem.eql(u8, t.id, id)) return t;
        }
        return error.UnknownTask;
    }

    pub fn childSession(self: *RlmScheduler, owner: *Session, id: []const u8) !*Session {
        self.lock();
        defer self.unlock();
        return (try self.directChildLocked(owner, id)).child.?;
    }

    /// All handles are relative to the caller. A root has no peers outside
    /// its own tree, even when another root shares its workspace.
    fn relationship(caller: *Session, t: *Task) ?[]const u8 {
        if (t.retired) return null;
        const child = t.child orelse return null;
        if (t.owner == caller) return "child";
        if (caller.parent == t.owner and child != caller) return "sibling";
        return null;
    }

    /// Only these rows may be observed, addressed by role, or mentioned.
    /// The caller's arena keeps the snapshot valid across renames and wakes.
    pub fn familySnapshot(self: *RlmScheduler, a: Allocator, caller: *Session) ![]family.Member {
        const root = caller.root();
        self.lock();
        defer self.unlock();
        try self.loadHistoryLocked(root);
        var rows: std.ArrayList(family.Member) = .empty;
        for ([_]?*Session{ caller, caller.parent }) |maybe| {
            const s = maybe orelse continue;
            const title = try s.titleDup();
            defer s.allocator.free(title);
            try rows.append(a, .{
                .session_id = s.id,
                .session = s,
                .name = try a.dupe(u8, title),
                .role = if (s == caller) null else .parent,
                .parent_id = if (s.parent) |p| p.id else null,
            });
        }
        const nodes = try std.json.parseFromSliceLeaky([]history.TreeNode, a, root.archived_nodes_json.?, .{ .allocate = .alloc_always });
        for (nodes) |node| {
            if (std.mem.eql(u8, node.session_id, caller.id)) continue;
            const role: family.Role = if (std.mem.eql(u8, node.parent_session_id, caller.id)) .child else if (caller.parent != null and std.mem.eql(u8, node.parent_session_id, caller.parent.?.id)) .sibling else continue;
            try rows.append(a, .{
                .session_id = node.session_id,
                .name = node.name,
                .role = role,
                .parent_id = node.parent_session_id,
                .task_id = node.id,
                .task = node.task,
                .status = node.status,
                .answer = node.result,
                .duration_ms = node.duration_ms,
                .updated_at = node.updated_at_ms,
                .replied_since_task = node.replied_since_task,
                .progress_note = node.progress_note,
                .progress_note_at_ms = node.progress_note_at_ms,
                .saved = node,
            });
        }
        const now = self.rt.nowMs();
        for (self.tasks.items) |t| {
            const child = t.child orelse continue;
            if (t.retired) {
                if (child == caller) return error.TaskClosed;
                continue;
            }
            const row = if (child == caller) &rows.items[0] else if (child == caller.parent) &rows.items[1] else blk: {
                const rel = relationship(caller, t) orelse continue;
                const item = try rows.addOne(a);
                item.* = .{ .session_id = child.id, .session = child, .name = try a.dupe(u8, t.name), .parent_id = t.owner.id, .role = std.meta.stringToEnum(family.Role, rel).? };
                break :blk item;
            };
            row.task_id = t.id;
            row.task = t.cmd;
            row.status = t.status.toString();
            row.answer = try a.dupe(u8, history.resultPreview(t.result));
            row.duration_ms = @max(0, (t.finished_ms orelse now) - t.started_ms);
            row.queued = t.pending();
            row.replied_since_task = t.replied_since_task;
            row.updated_at = t.finished_ms orelse t.progress_note_at_ms orelse t.started_ms;
            row.progress_note = if (t.progress_note) |note| try a.dupe(u8, note) else null;
            row.progress_note_at_ms = t.progress_note_at_ms;
        }
        for (self.tasks.items) |t| {
            if (t.kind != .subagent or !t.status.active() or t.retired) continue;
            for (rows.items) |*row| {
                if (row.session == t.owner) row.delegated = true;
            }
        }
        return rows.items;
    }

    pub fn agents(self: *RlmScheduler, caller: *Session, include_external: bool, include_status: bool) ![]u8 {
        var arena = std.heap.ArenaAllocator.init(self.rt.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var rows: std.ArrayList(messaging.Agent) = .empty;
        for (try self.familySnapshot(a, caller)) |m| {
            const role = m.role orelse continue;
            if (!include_status and m.session == null) continue;
            const row = if (include_status) m.summary(caller, 0) else null;
            try rows.append(a, .{
                .id = if (role == .parent) "parent" else m.task_id.?,
                .session_id = m.session_id,
                .relationship = @tagName(role),
                .name = if (include_status) m.name else null,
                .loaded = if (include_status) m.session != null else null,
                .status = if (row) |r| r.status else null,
                .activity = if (row) |r| r.activity else null,
                .queued_count = if (row) |r| r.queuedCount else null,
                .progress_note = m.progress_note,
                .progress_note_at_ms = m.progress_note_at_ms,
            });
        }
        if (include_external) try messaging.listExternal(a, caller, &rows, include_status);
        return std.json.Stringify.valueAlloc(self.rt.allocator, rows.items, .{ .emit_null_optional_fields = false });
    }

    fn inBranch(s: *Session, id: []const u8) bool {
        var ancestor: ?*Session = s;
        while (ancestor) |parent| : (ancestor = parent.parent) {
            if (std.mem.eql(u8, parent.id, id)) return true;
        }
        return false;
    }

    pub fn deleteSubagent(self: *RlmScheduler, caller: *Session, target: []const u8) ![]u8 {
        return self.retireChild(caller, target, false);
    }

    /// Prime controllers can retire a settled child by task ID. Unlike the
    /// Python SDK they must explicitly cancel a running child first.
    pub fn deleteIdleChild(self: *RlmScheduler, caller: *Session, id: []const u8) !void {
        const receipt = try self.retireChild(caller, id, true);
        self.rt.allocator.free(receipt);
    }

    fn retireChild(self: *RlmScheduler, caller: *Session, target: []const u8, idle_only: bool) ![]u8 {
        const root = caller.root();
        var arena = std.heap.ArenaAllocator.init(self.rt.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        root.retirement_mutex.lockUncancelable(self.rt.io);
        defer root.retirement_mutex.unlock(self.rt.io);
        if (caller.isCancelled()) return error.Interrupted;
        const rows = try self.familySnapshot(a, caller);
        var entries = std.ArrayList(retirement.Entry).fromOwnedSlice(try retirement.load(a, self.rt, root.id));
        const member = family.select(rows, .child, target, false) catch |err| switch (err) {
            error.UnknownFamilyMember => if (idle_only) return err else return std.json.Stringify.valueAlloc(self.rt.allocator, .{
                .subagent = try retirement.previous(entries.items, caller, target),
                .outcome = "deleted",
            }, .{}),
            else => return err,
        };
        if (idle_only and !std.mem.eql(u8, member.task_id.?, target)) return error.UnknownFamilyMember;
        var receipt = try member.subagent(a, caller);
        if (std.mem.eql(u8, receipt.status, "running")) {
            if (idle_only) return error.ChildStillRunning;
            receipt.status = "cancelled";
        }
        receipt.activity = null;
        try entries.append(a, .{ .owner = caller.id, .subagent = receipt });
        // A failed write leaves the original worker reachable. The scheduler
        // never holds its global lock across this file transaction.
        try retirement.save(a, caller, entries.items);
        var interrupts: std.ArrayList(*Session) = .empty;
        {
            self.lock();
            defer self.unlock();
            const nodes = try std.json.parseFromSliceLeaky([]history.TreeNode, a, root.archived_nodes_json.?, .{});
            var live_branch: std.ArrayList([]const u8) = .empty;
            for (self.tasks.items) |t| {
                const child = t.child orelse continue;
                if (t.owner.root() == root and inBranch(child, member.session_id)) try live_branch.append(a, child.id);
            }
            const remaining = try retirement.visible(a, nodes, entries.items, live_branch.items);
            const json = try std.json.Stringify.valueAlloc(self.rt.allocator, remaining, .{ .emit_null_optional_fields = false });
            self.rt.allocator.free(root.archived_nodes_json.?);
            root.archived_nodes_json = json;
            for (self.tasks.items) |t| {
                if (t.owner.root() != root or !inBranch(t.child orelse t.owner, member.session_id)) continue;
                t.retired = true;
                if (!t.status.active()) continue;
                if (t.child) |child| @import("../semantic_edges.zig").childEvent(t.owner, child, .cancelled);
                if (t.status == .running) {
                    if (t.child) |child| try interrupts.append(a, child) else shell.killGroup(t.pgid);
                }
                t.status = .killed;
                t.finished_ms = self.rt.nowMs();
            }
            self.signalTerminal();
            self.cond.broadcast(self.rt.io);
        }
        for (interrupts.items) |child| child.interrupt();
        self.emitUpdates(caller);
        return std.json.Stringify.valueAlloc(self.rt.allocator, .{ .subagent = receipt, .outcome = "deleted" }, .{});
    }

    pub fn progressNote(self: *RlmScheduler, caller: *Session, message: []const u8) ![]u8 {
        const a = self.rt.allocator;
        const text = std.mem.trim(u8, message, " \r\n\t");
        if (text.len == 0 or try std.unicode.calcUtf16LeLen(text) > 512) return error.InvalidProgressNote;
        {
            self.lock();
            defer self.unlock();
            const t = for (self.tasks.items) |task| {
                if (task.child == caller and task.status == .running) break task;
            } else return error.RunningChildRequired;
            const now = self.rt.nowMs();
            if (t.progress_note_at_ms) |prev| {
                const wait_ms = prev + 10_000 - now;
                if (wait_ms > 0) return std.json.Stringify.valueAlloc(a, .{ .accepted = false, .retry_after_ms = wait_ms }, .{});
            }
            const copy = try a.dupe(u8, text);
            if (t.progress_note) |prev| a.free(prev);
            t.progress_note = copy;
            t.progress_note_at_ms = now;
            self.recordStateLocked(t);
        }
        self.emitUpdates(caller);
        return std.json.Stringify.valueAlloc(a, .{ .accepted = true }, .{});
    }

    pub fn renameSession(self: *RlmScheduler, caller: *Session, selector: ?[]const u8, raw: []const u8) ![]u8 {
        const name = try @import("../../session/actions.zig").validateTitle(raw);
        const a = self.rt.allocator;
        const target = if (selector) |id| blk: {
            if (std.mem.startsWith(u8, id, "child:") or std.mem.eql(u8, id, "parent")) return error.ExpectedChildId;
            const t = try self.familyTarget(caller, id);
            if (t.owner != caller) return error.ExpectedChildId;
            break :blk t.child.?;
        } else caller;
        const notice = try a.print("Session renamed to {s}", .{name});
        defer a.free(notice);
        if (target.parent) |owner| {
            var scratch_arena = std.heap.ArenaAllocator.init(a);
            defer scratch_arena.deinit();
            const scratch = scratch_arena.allocator();
            self.lock();
            defer self.unlock();
            try self.loadHistoryLocked(owner.root());
            var found: ?*Task = null;
            for (self.tasks.items) |t| {
                if (t.retired or t.owner != owner or t.child == null) continue;
                if (t.child == target) {
                    found = t;
                } else if (std.mem.eql(u8, name, t.name)) return error.DuplicateChildName;
            }
            const archived = try std.json.parseFromSliceLeaky([]history.TreeNode, scratch, owner.root().archived_nodes_json.?, .{});
            for (archived) |node| {
                if (!std.mem.eql(u8, node.parent_session_id, owner.id)) continue;
                if (std.mem.eql(u8, node.session_id, target.id)) continue;
                if (std.mem.eql(u8, name, node.name)) return error.DuplicateChildName;
            }
            const task = found orelse return error.UnknownTask;
            const copy = try a.dupe(u8, name);
            errdefer a.free(copy);
            try target.rename(name);
            a.free(task.name);
            task.name = copy;
            self.recordStateLocked(task);
        } else try target.rename(name);
        target.emitEvent(.{ .@"system.notice" = .{ .text = notice } }, true);
        if (target.parent != null) self.emitUpdates(target) else target.emitEvent(.{ .@"session.renamed" = .{ .session_id = target.id, .title = name } }, false);
        return std.json.Stringify.valueAlloc(a, .{ .name = name }, .{});
    }

    fn messageTargetLocked(self: *RlmScheduler, caller: *Session, id: []const u8) !*Task {
        const parent = std.mem.eql(u8, id, "parent");
        for (self.tasks.items) |t| {
            if (t.retired) continue;
            const child = t.child orelse continue;
            if (parent) {
                if (caller.parent == child) return t;
            } else if ((std.mem.eql(u8, id, t.id) or std.mem.eql(u8, id, child.id)) and relationship(caller, t) != null) return t;
        }
        return error.UnknownTask;
    }

    /// History alone is display data. Reopening also requires the original
    /// delegation, including the canonical paths it was allowed to write.
    fn saveRoute(t: *Task, child: *Session) !void {
        var arena = std.heap.ArenaAllocator.init(child.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const scope = t.delegation.scope;
        const real = if (scope) |grant| blk: {
            const paths = try a.alloc([]const u8, grant.paths.len);
            for (paths, grant.paths) |*out, path| out.* = path.real;
            break :blk paths;
        } else null;
        const data = try std.json.Stringify.valueAlloc(a, .{
            .workspace = child.workspace.canonical_path,
            .owned_paths = if (scope) |grant| grant.names else null,
            .real_paths = real,
            .verify = t.delegation.verify,
            .note = child.skill_dir_note,
            .provider = child.child_provider,
            .profile = child.child_profile,
            .thinking = child.child_thinking,
            .subagent_effort = child.subagentEffort(),
        }, .{ .emit_null_optional_fields = false });
        const path = try std.fs.path.join(a, &.{ child.artifact_dir, "agent-route.json" });
        try @import("../../../core/fs.zig").atomicWriteFile(a, child.rt.io, path, data, .fromMode(0o600));
    }

    fn familyTarget(self: *RlmScheduler, caller: *Session, selector: []const u8) !*Task {
        const a = self.rt.allocator;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const scratch = arena.allocator();
        const root = caller.root();
        const by_name = std.mem.startsWith(u8, selector, "child:");
        const id = if (by_name) selector["child:".len..] else selector;
        const saved = blk: {
            self.lock();
            defer self.unlock();
            if (!by_name) {
                if (self.messageTargetLocked(caller, id)) |found| return found else |_| {}
            }
            try self.loadHistoryLocked(root);
            var live: ?*Task = null;
            if (by_name) {
                for (self.tasks.items) |t| {
                    if (t.retired or t.child == null or t.owner != caller or !(std.mem.eql(u8, id, t.name) or std.mem.eql(u8, id, t.child.?.id))) continue;
                    if (live != null) return error.AmbiguousSession;
                    live = t;
                }
            }
            var hit: ?history.TreeNode = null;
            const nodes = try std.json.parseFromSliceLeaky([]history.TreeNode, scratch, root.archived_nodes_json.?, .{ .allocate = .alloc_always });
            for (nodes) |node| {
                if (std.mem.eql(u8, node.session_id, caller.id)) continue;
                if (!std.mem.eql(u8, caller.id, node.parent_session_id) and
                    (by_name or caller.parent == null or !std.mem.eql(u8, caller.parent.?.id, node.parent_session_id))) continue;
                if (!(std.mem.eql(u8, id, node.session_id) or std.mem.eql(u8, id, if (by_name) node.name else node.id))) continue;
                if (hit != null or live != null) return error.AmbiguousSession;
                hit = node;
            }
            if (live) |t| return t;
            break :blk hit orelse return error.UnknownTask;
        };
        if (!std.mem.eql(u8, saved.status, "done")) return error.TaskClosed;
        const owner = if (std.mem.eql(u8, saved.parent_session_id, caller.id)) caller else caller.parent.?;
        const child = self.rt.sessions.get(saved.session_id) orelse return error.SessionUnavailable;
        if (child.parent != owner or child.workspace != owner.workspace or root.archived.load(.acquire)) return error.SessionUnavailable;
        const path = try std.fs.path.join(scratch, &.{ child.artifact_dir, "agent-route.json" });
        const raw = std.Io.Dir.cwd().readFileAlloc(self.rt.io, path, scratch, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return error.MissingDelegation,
            else => return err,
        };
        const route = try std.json.parseFromSliceLeaky(std.json.Value, scratch, raw, .{});
        if (route != .object or !std.mem.eql(u8, frames.getStringField(route.object, "workspace") orelse "", owner.workspace.canonical_path)) return error.InvalidDelegation;
        const provider = try child_options.checkProvider(owner, route.object);
        const t = try self.newTask(owner, .subagent, "rlm", saved.name, saved.task, true, route.object);
        errdefer t.deinit(a);
        if (t.delegation.scope) |scope| {
            const paths = route.object.get("real_paths") orelse return error.InvalidDelegation;
            if (paths != .array or paths.array.items.len != scope.paths.len) return error.InvalidDelegation;
            for (paths.array.items, scope.paths) |p, resolved| {
                if (p != .string or !std.mem.eql(u8, p.string, resolved.real)) return error.DelegationPathChanged;
            }
        }
        const copy = try a.dupe(u8, saved.id);
        a.free(t.id);
        t.id = copy;
        const answer = try history.savedAnswer(scratch, owner, saved);
        const answer_dup = try a.dupe(u8, answer);
        a.free(t.result);
        t.result = answer_dup;
        const finished = saved.updated_at_ms orelse self.rt.nowMs();
        const duration = @max(saved.duration_ms orelse 0, 0);
        t.finished_ms = finished;
        t.started_ms = finished - duration;
        t.replied_since_task = saved.replied_since_task orelse false;
        if (t.delegation.verify) |command| {
            if (saved.ok) |passed| t.evidence = try verification.restored(a, command, passed);
        }
        if (saved.progress_note) |note| t.progress_note = try a.dupe(u8, note);
        t.progress_note_at_ms = saved.progress_note_at_ms;
        t.child = child;
        t.status = .done;
        self.lock();
        defer self.unlock();
        // A concurrent wake may have promoted the same row while we read it.
        if (self.findLocked(root, saved.id)) |live| {
            if (live.child != child) return error.UnknownTask;
            t.deinit(a);
            return live;
        }
        const nodes = try std.json.parseFromSliceLeaky([]history.TreeNode, scratch, root.archived_nodes_json.?, .{});
        var kept: usize = 0;
        for (nodes) |node| {
            if (std.mem.eql(u8, node.session_id, child.id)) continue;
            nodes[kept] = node;
            kept += 1;
        }
        if (kept == nodes.len) return error.TaskClosed;
        const rest = try std.json.Stringify.valueAlloc(a, nodes[0..kept], .{ .emit_null_optional_fields = false });
        errdefer a.free(rest);
        try self.tasks.ensureUnusedCapacity(a, 1);
        try child_options.restore(provider, child, route.object, saved.model);
        child.child_tool_uses.store(saved.tool_uses orelse 0, .monotonic);
        child.child_board_posts.store(saved.board_posts orelse 0, .monotonic);
        if (frames.getStringField(route.object, "note")) |note| child.skill_dir_note = try a.dupe(u8, note);
        a.free(root.archived_nodes_json.?);
        root.archived_nodes_json = rest;
        self.tasks.appendAssumeCapacity(t);
        return t;
    }

    fn markParentReplyLocked(self: *RlmScheduler, caller: *Session) void {
        for (self.tasks.items) |t| {
            if (t.child == caller and !t.retired) {
                t.replied_since_task = true;
                return;
            }
        }
    }

    fn markParentReply(self: *RlmScheduler, caller: *Session) void {
        self.lock();
        defer self.unlock();
        self.markParentReplyLocked(caller);
    }

    pub fn send(self: *RlmScheduler, caller: *Session, target: []const u8, body: []const u8, lane: @import("inbox.zig").Lane) ![]u8 {
        const id = try messaging.validateTarget(target);
        const message = try messaging.normalize(body);
        const a = self.rt.allocator;
        if (caller.isCancelled()) return error.Interrupted;
        // Root delivery uses its own lock. Never hold the scheduler across file I/O.
        if (std.mem.eql(u8, id, "parent")) {
            const parent = caller.parent orelse return error.UnknownTask;
            if (parent.parent == null) {
                const receipt = try std.json.Stringify.valueAlloc(a, .{ .delivery = "inbox", .session_id = parent.id }, .{});
                errdefer a.free(receipt);
                try @import("inbox.zig").deliver(parent, caller, message);
                self.markParentReply(caller);
                parent.queueNotice("A subagent sent you a message. Use await rlm.inbox() to read pending messages.");
                return receipt;
            }
        }
        const t = self.familyTarget(caller, id) catch |err| {
            if (err != error.UnknownTask or caller.parent != null or messaging.isFamilySelector(id)) return err;
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const result = try messaging.send(arena.allocator(), self.rt, caller.workspace, caller, null, id, message, lane);
            return std.json.Stringify.valueAlloc(a, result, .{ .emit_null_optional_fields = false });
        };
        const receipt = try std.json.Stringify.valueAlloc(a, .{ .delivery = "queued", .session_id = t.child.?.id, .rlm_child_id = t.id }, .{});
        errdefer a.free(receipt);
        try self.sendFollowup(caller, t, message);
        return receipt;
    }

    /// Returns true only on idle delivery. Busy children consume the new
    /// message between model steps, before their ordinary follow-up queue.
    pub fn deliverFamily(self: *RlmScheduler, caller: *Session, member: family.Member, id: []const u8, message: []const u8) !bool {
        const a = self.rt.allocator;
        if (caller.isCancelled()) return error.Interrupted;
        {
            self.lock();
            defer self.unlock();
            const entry = try self.message_windows.getOrPut(a, caller);
            if (!entry.found_existing) entry.value_ptr.* = .{};
            if (!entry.value_ptr.admit(std.Io.Clock.awake.now(self.rt.io).toMilliseconds())) return error.AgentMessageRateLimited;
        }
        if (member.role == .parent and caller.parent.?.parent == null) {
            const parent = caller.parent.?;
            const title = try caller.titleDup();
            defer a.free(title);
            try @import("inbox.zig").append(parent, caller, .{
                .id = id,
                .sender = title,
                .sender_session_id = caller.id,
                .sender_kind = "child",
                .arrived_at_ms = @intCast(self.rt.nowMs()),
                .message = message,
                .wake = .steer,
            });
            self.markParentReply(caller);
            return try @import("../steering.zig").wakeInbox(parent, .steer) == .started;
        }
        const selector = if (member.role == .parent) "parent" else member.session_id;
        const t = try self.familyTarget(caller, selector);
        const sender = try caller.titleDup();
        defer a.free(sender);
        const role: family.Role = switch (member.role.?) {
            .parent => .child,
            .sibling => .sibling,
            .child => .parent,
        };
        self.lock();
        var changed = false;
        defer {
            self.unlock();
            if (changed) self.emitUpdates(t.owner);
        }
        if (caller.isCancelled() or t.owner.isCancelled()) return error.Interrupted;
        if (t.retired or t.status == .killed or t.status == .failed) return error.TaskClosed;
        if (t.pending() >= 20) return error.AgentMessageQueueFull;
        const prompt = try a.print("[agent-message from {s}:{s}]\n\n{s}", .{ @tagName(role), if (sender.len > 0) sender else caller.id, message });
        if (t.status == .done) {
            const ready = self.running_subagents < MAX_PARALLEL_SUBAGENTS and !self.blockedLocked(t);
            changed = try self.enqueueFollowupLocked(t, prompt);
            if (member.role == .parent) self.markParentReplyLocked(caller);
            return ready;
        }
        errdefer a.free(prompt);
        try t.steers.append(a, prompt);
        if (member.role == .parent) self.markParentReplyLocked(caller);
        return false;
    }

    /// Only an explicit client reply may select a deeper owner. Rehydrate
    /// its ancestors first so each delegation inherits the original scope.
    pub fn clientReplyOwner(self: *RlmScheduler, root: *Session, id: []const u8) !*Session {
        // A session from another tree is not a reply target. Check before
        // loading, since another worker may own that tree.
        const tree = (self.rt.sessions.rootOf(self.rt.allocator, id) catch null) orelse id;
        defer if (tree.ptr != id.ptr) self.rt.allocator.free(tree);
        if (!std.mem.eql(u8, tree, root.id)) return error.UnknownTask;
        const owner = self.rt.sessions.get(id) orelse return error.UnknownTask;
        if (owner.workspace != root.workspace or owner.root() != root or root.archived.load(.acquire)) return error.UnknownTask;
        if (owner == root) return root;
        const parent = try self.clientReplyOwner(root, owner.parent.?.id);
        const selector = try self.rt.allocator.print("child:{s}", .{owner.id});
        defer self.rt.allocator.free(selector);
        const task = try self.familyTarget(parent, selector);
        if (task.child != owner) return error.UnknownTask;
        return owner;
    }

    pub fn sendFromOwner(self: *RlmScheduler, owner: *Session, id: []const u8, message: []const u8) ![]const u8 {
        const t = try self.familyTarget(owner, id);
        try self.sendFollowup(owner, t, message);
        return t.child.?.id;
    }

    fn sendFollowup(self: *RlmScheduler, caller: *Session, t: *Task, message: []const u8) !void {
        const a = self.rt.allocator;
        self.lock();
        // Notify observers only after committing the queue and releasing the lock.
        var changed: ?*Session = null;
        defer {
            self.unlock();
            if (changed) |owner| self.emitUpdates(owner);
        }
        if (caller.isCancelled()) return error.Interrupted;
        if (t.retired or t.status == .killed or t.status == .failed) return error.TaskClosed;
        const prompt = try std.fmt.allocPrint(a, "[Agent message from {s}]\n{s}", .{ caller.id, message });
        if (try self.enqueueFollowupLocked(t, prompt)) changed = t.owner;
        if (t.child == caller.parent) self.markParentReplyLocked(caller);
    }

    /// Takes ownership of prompt. A completed child reuses its conversation
    /// and goes through the same slot, path and verification gates as before.
    fn enqueueFollowupLocked(self: *RlmScheduler, t: *Task, prompt: []u8) !bool {
        const a = self.rt.allocator;
        errdefer a.free(prompt);
        if (t.status == .done) {
            try self.rt.tasks.spawn(runSubagent, .{ self, t, @as(?[]u8, prompt) });
            t.status = .queued;
            t.replied_since_task = false;
            t.started_ms = self.rt.nowMs();
            t.finished_ms = null;
            a.free(t.result);
            t.result = &.{};
            if (t.evidence) |ev| a.free(ev.json);
            t.evidence = null;
            self.recordStateLocked(t);
            return true;
        }
        try t.followups.append(a, prompt);
        return false;
    }

    // As in Prime, bound automatic wake-ups from one author, including
    // exchanges where two workers keep mentioning each other.
    const MentionWindow = struct {
        times: [32]i64 = @splat(std.math.minInt(i64)),
        next: usize = 0,

        fn canAdmit(self: MentionWindow, now: i64) bool {
            return self.times[self.next] < now - std.time.ms_per_min;
        }

        fn admit(self: *MentionWindow, now: i64) bool {
            if (!self.canAdmit(now)) return false;
            self.times[self.next] = now;
            self.next = (self.next + 1) % self.times.len;
            return true;
        }
    };

    pub const Mention = struct {
        name: []const u8,
        status: enum { woken, queued, self, duplicate, not_found, ambiguous, closed, rate_limited, failed },
        task_id: ?[]const u8 = null,
        session_id: ?[]const u8 = null,
        @"error": ?[]const u8 = null,
    };

    fn resolveMentionMember(caller: *Session, rows: []const family.Member, author: []const u8, name: []const u8) !family.Member {
        const eql = std.mem.eql;
        if (eql(u8, name, author) or eql(u8, name, caller.id)) return error.SelfMention;
        var target: ?family.Member = null;
        for (rows) |m| {
            if (m.role == .parent or !m.matches(name)) continue;
            if (m.role == null) return error.SelfMention;
            if (target != null) return error.AmbiguousMention;
            target = m;
        }
        return target orelse error.UnknownTask;
    }

    /// Called once after a post commits. Resolve the names and enqueue each
    /// recipient at most once, even when several aliases name the same child.
    pub fn boardMentions(self: *RlmScheduler, scratch: Allocator, caller: *Session, token: *shell.CancelToken, author: []const u8, names: []const []const u8, notice: []const u8, out: []Mention) void {
        const rows = self.familySnapshot(scratch, caller) catch |err| {
            for (names, out) |name, *row| row.* = .{ .name = name, .status = .failed, .@"error" = @errorName(err) };
            return;
        };
        var changed = false;
        defer if (changed) self.emitUpdates(caller);
        for (names, out, 0..) |name, *row, i| {
            row.* = .{ .name = name, .status = .failed };
            if (token.isCancelled() or caller.isCancelled()) {
                row.@"error" = "Interrupted";
                continue;
            }
            const member = resolveMentionMember(caller, rows, author, name) catch |err| {
                row.status = switch (err) {
                    error.SelfMention => .self,
                    error.AmbiguousMention => .ambiguous,
                    error.UnknownTask => .not_found,
                };
                continue;
            };
            row.task_id = member.task_id;
            row.session_id = member.session_id;
            // Check duplicate, closed, and rate limit before promoting an archived child.
            var is_dup = false;
            for (out[0..i]) |prior| {
                if (prior.session_id != null and std.mem.eql(u8, prior.session_id.?, member.session_id)) {
                    is_dup = true;
                    break;
                }
            }
            if (is_dup) {
                row.status = .duplicate;
                continue;
            }
            if (std.mem.eql(u8, member.status, "killed") or std.mem.eql(u8, member.status, "failed")) {
                row.status = .closed;
                row.@"error" = member.status;
                continue;
            }
            {
                self.lock();
                const limited = if (self.mention_windows.get(caller)) |w| !w.canAdmit(std.Io.Clock.awake.now(self.rt.io).toMilliseconds()) else false;
                self.unlock();
                if (limited) {
                    row.status = .rate_limited;
                    continue;
                }
            }
            const t = self.familyTarget(caller, member.session_id) catch |err| {
                row.status = switch (err) {
                    error.UnknownTask => .not_found,
                    error.TaskClosed => .closed,
                    else => .failed,
                };
                if (row.status == .failed or row.status == .closed) row.@"error" = @errorName(err);
                continue;
            };
            self.lock();
            defer self.unlock();
            row.task_id = t.id;
            row.session_id = t.child.?.id;
            self.deliverMentionLocked(caller, token, t, notice, out[0..i], row) catch |err| {
                row.@"error" = @errorName(err);
            };
            if (row.status == .woken) changed = true;
        }
    }

    fn deliverMentionLocked(self: *RlmScheduler, caller: *Session, token: *shell.CancelToken, t: *Task, notice: []const u8, previous: []const Mention, row: *Mention) !void {
        for (previous) |prior| {
            if (prior.task_id != null and std.mem.eql(u8, prior.task_id.?, t.id)) {
                row.status = .duplicate;
                return;
            }
        }
        if (t.retired or t.status == .killed or t.status == .failed) {
            row.status = .closed;
            row.@"error" = t.status.toString();
            return;
        }
        if (token.isCancelled() or caller.isCancelled() or t.owner.isCancelled() or t.child.?.isCancelled()) return error.Interrupted;
        const a = self.rt.allocator;
        const window = try self.mention_windows.getOrPut(a, caller);
        if (!window.found_existing) window.value_ptr.* = .{};
        if (!window.value_ptr.admit(std.Io.Clock.awake.now(self.rt.io).toMilliseconds())) {
            row.status = .rate_limited;
            return;
        }
        row.status = if (try self.enqueueFollowupLocked(t, try a.dupe(u8, notice))) .woken else .queued;
    }

    fn factoryChildLocked(self: *RlmScheduler, child: *Session) !*Task {
        for (self.tasks.items) |t| {
            if (t.child == child and t.factory_context != null) return t;
        }
        return error.NotFactoryChild;
    }

    pub fn factoryContext(self: *RlmScheduler, child: *Session) ![]u8 {
        self.lock();
        defer self.unlock();
        const t = try self.factoryChildLocked(child);
        return self.rt.allocator.dupe(u8, t.factory_context.?);
    }

    pub fn factoryEmit(self: *RlmScheduler, child: *Session, values: std.json.ObjectMap) !void {
        const a = self.rt.allocator;
        self.lock();
        defer self.unlock();
        const t = try self.factoryChildLocked(child);
        if (t.status != .running or child.isCancelled()) return error.TaskClosed;
        var parsed = try std.json.parseFromSlice(std.json.Value, a, t.factory_outputs orelse "{}", .{});
        defer parsed.deinit();
        var it = values.iterator();
        while (it.next()) |entry| try parsed.value.object.put(parsed.arena.allocator(), entry.key_ptr.*, entry.value_ptr.*);
        const json = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
        if (t.factory_outputs) |old| a.free(old);
        t.factory_outputs = json;
    }

    pub fn factoryOutputs(self: *RlmScheduler, owner: *Session, id: []const u8) ![]u8 {
        self.lock();
        defer self.unlock();
        const t = try self.directChildLocked(owner, id);
        if (t.factory_context == null) return error.NotFactoryChild;
        return self.rt.allocator.dupe(u8, t.factory_outputs orelse "{}");
    }

    const Selection = union(enum) { live: *Task, saved: []const u8 };

    /// A partial price is not the child's total. Only expose a complete
    /// figure from this session's per-request ledger.
    fn costUsd(billing: ?@import("../../../core/protocol/usage.zig").Billing) ?f64 {
        const own = (billing orelse return null).own;
        if (own.requests == 0 or own.unpriced_requests != 0) return null;
        return own.known_cost_usd.total;
    }

    fn savedResult(a: Allocator, owner: *Session, node: history.TreeNode) ![]const u8 {
        const result = try formatSubagentResult(a, node.id, try history.savedAnswer(a, owner, node));
        return std.json.Stringify.valueAlloc(a, .{
            .id = node.id,
            .kind = "subagent",
            .name = node.name,
            .session_id = node.session_id,
            .session_dir = try std.fs.path.join(a, &.{ owner.rt.store.home_dir, "session-artifacts", node.session_id }),
            .status = node.status,
            .settled = true,
            .ok = node.ok,
            .result = result,
            .summary = utf8Prefix(result, 240),
            .duration_ms = node.duration_ms,
            .elapsed_ms = node.duration_ms,
            .model = node.model,
            .input_tokens = node.input_tokens,
            .output_tokens = node.output_tokens,
            .tokens = node.input_tokens + node.output_tokens,
            .tool_uses = node.tool_uses,
            .board_posts = node.board_posts,
            .replied_since_task = node.replied_since_task,
            .cost_usd = costUsd(node.billing),
            .progress_note = node.progress_note,
            .progress_note_at_ms = node.progress_note_at_ms,
        }, .{});
    }

    pub fn collect(self: *RlmScheduler, owner: *Session, ids: ?[]const std.json.Value, timeout_ms: i64, wait_any: bool, token: *shell.CancelToken) ![]u8 {
        if (timeout_ms < 0) return error.InvalidTimeout;
        const io = self.rt.io;
        const a = self.rt.allocator;
        const deadline = std.Io.Clock.awake.now(io).addDuration(.fromMilliseconds(timeout_ms));
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const mem = arena.allocator();
        var selected: std.ArrayList(Selection) = .empty;
        var requested: std.StringArrayHashMapUnmanaged(?[]const u8) = .empty;
        if (ids) |values| {
            const roster = try self.familySnapshot(mem, owner);
            for (values) |value| {
                if (value != .string) return error.InvalidTaskId;
                const row = family.select(roster, .child, value.string, false) catch |err| switch (err) {
                    error.UnknownFamilyMember => return error.UnknownTask,
                    else => return err,
                };
                const key = row.task_id.?;
                if (requested.contains(key)) continue;
                try requested.put(mem, key, if (row.saved) |node| try savedResult(mem, owner, node) else null);
            }
        }
        self.lock();
        defer self.unlock();
        if (ids != null) {
            for (requested.keys(), requested.values()) |id, saved| {
                if (self.directChildLocked(owner, id)) |t| {
                    try selected.append(mem, .{ .live = t });
                } else |err| {
                    try selected.append(mem, .{ .saved = saved orelse return err });
                }
            }
        } else {
            for (self.tasks.items) |t| {
                if (!t.retired and t.owner == owner and t.kind == .subagent) try selected.append(mem, .{ .live = t });
            }
        }

        var parent: ?*Task = null;
        defer if (parent) |p| self.resumeSlotLocked(p);
        while (timeout_ms > 0) {
            if (owner.isCancelled() or token.isCancelled()) return error.Interrupted;
            var active: usize = 0;
            for (selected.items) |item| active += @intFromBool(item == .live and item.live.status.active());
            if (active == 0 or (wait_any and active < selected.items.len)) break;
            const remaining = std.Io.Clock.awake.now(io).durationTo(deadline);
            if (remaining.nanoseconds <= 0) break;
            if (parent == null) parent = self.yieldSlotLocked(owner);
            const seq = self.terminal_seq.load(.acquire);
            // host_cancel can interrupt just this call without ending the turn.
            const slice = @min(remaining.nanoseconds, 25 * std.time.ns_per_ms);
            self.unlock();
            const waited = io.futexWaitTimeout(u32, &self.terminal_seq.raw, seq, .{ .duration = .{ .clock = .awake, .raw = .fromNanoseconds(slice) } });
            self.lock();
            waited catch return error.Interrupted;
        }

        if (owner.isCancelled() or token.isCancelled()) return error.Interrupted;
        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try aw.writer.writeByte('[');
        for (selected.items, 0..) |item, i| {
            if (i > 0) try aw.writer.writeByte(',');
            if (item == .saved) {
                try aw.writer.writeAll(item.saved);
                continue;
            }
            const obj = try self.taskJsonLocked(item.live, true);
            defer a.free(obj);
            try aw.writer.writeAll(obj);
        }
        try aw.writer.writeByte(']');
        return aw.toOwnedSlice();
    }

    // ------------------------------------------------------------ subagents

    /// Starts a subagent as a child session running the full agent loop.
    /// Returns the owned task id.
    pub fn spawnSubagent(self: *RlmScheduler, owner: *Session, task_desc: []const u8, name_opt: ?[]const u8, background: bool) ![]u8 {
        return self.spawnWithContext(owner, task_desc, name_opt, background, null);
    }

    pub fn spawnWithContext(self: *RlmScheduler, owner: *Session, task_desc: []const u8, name_opt: ?[]const u8, background: bool, factory_context: ?std.json.Value) ![]u8 {
        return self.spawnWithAgent(owner, task_desc, name_opt, background, factory_context, null, null, null);
    }

    /// Batch callers share one discovery result. Explicit model overrides
    /// the definition, followed by the configured subagent default.
    pub fn spawnNamed(self: *RlmScheduler, owner: *Session, task: []const u8, name: ?[]const u8, background: bool, context: ?std.json.Value, agent: ?[]const u8, model: ?[]const u8, discovery: *?Agents, args: ?std.json.ObjectMap) ![]u8 {
        const agent_name = agent orelse return self.spawnWithAgent(owner, task, name, background, context, null, model, args);
        if (discovery.* == null) discovery.* = try owner.workspace.harness.discoverAgents();
        const def = discovery.*.?.findActive(agent_name) orelse {
            var arena = std.heap.ArenaAllocator.init(self.rt.allocator);
            defer arena.deinit();
            const spec = try @import("../../extensibility/harness/continual.zig").agent(arena.allocator(), owner, agent_name) orelse return error.UnknownSubagent;
            return self.spawnWithAgent(owner, task, name orelse spec.id, background, context, spec.content, model, args);
        };
        const note = try def.formatChildNote(self.rt.allocator);
        defer self.rt.allocator.free(note);
        return self.spawnWithAgent(owner, task, name orelse agent_name, background, context, note, model orelse def.model, args);
    }

    fn spawnWithAgent(
        self: *RlmScheduler,
        owner: *Session,
        task_desc: []const u8,
        name_opt: ?[]const u8,
        background: bool,
        factory_context: ?std.json.Value,
        extra_note: ?[]const u8,
        model_opt: ?[]const u8,
        args: ?std.json.ObjectMap,
    ) ![]u8 {
        var settings = try owner.llmSnapshot();
        defer settings.deinit(self.rt.allocator);
        var arena = std.heap.ArenaAllocator.init(self.rt.allocator);
        defer arena.deinit();
        const opts = try child_options.resolve(arena.allocator(), owner, settings, model_opt, args);

        const t = try self.newTask(owner, .subagent, "rlm", name_opt, task_desc, background, args);
        {
            errdefer t.deinit(self.rt.allocator);
            if (factory_context) |ctx| {
                if (ctx != .object) return error.ExpectedFactoryContext;
                t.factory_context = try std.json.Stringify.valueAlloc(self.rt.allocator, ctx, .{});
            }
            t.child = try self.rt.sessions.createChild(owner, t.name);
            try self.setChildNote(t, extra_note);
            try opts.apply(t.child.?);
            try self.register(t);
        }
        @import("../semantic_edges.zig").childEvent(owner, t.child.?, .spawn);
        self.rt.tasks.spawn(runSubagent, .{ self, t, null }) catch {
            self.complete(t, .failed, "daemon is shutting down");
        };
        self.emitUpdates(owner);
        return self.rt.allocator.dupe(u8, t.id);
    }

    fn setChildNote(self: *RlmScheduler, t: *Task, extra: ?[]const u8) !void {
        const note = extra orelse "";
        const brief = t.delegation.note orelse "";
        if (note.len == 0 and brief.len == 0) return;
        t.child.?.skill_dir_note = try std.mem.concat(self.rt.allocator, u8, &.{ note, if (note.len > 0 and brief.len > 0) "\n" else "", brief });
    }

    /// Runs a `context: fork` skill inside a foreground child session and waits for its result JSON.
    pub fn spawnSkillFork(
        self: *RlmScheduler,
        owner: *Session,
        skill_name: []const u8,
        skill_dir: []const u8,
        rendered_body: []const u8,
        token: ?*shell.CancelToken,
    ) ![]u8 {
        const t = try self.newTask(owner, .subagent, "rlm", skill_name, rendered_body, false, null);
        {
            errdefer t.deinit(self.rt.allocator);
            t.child = try self.rt.sessions.createChild(owner, t.name);
            const note = try std.fmt.allocPrint(self.rt.allocator, "Skill directory: {s}", .{skill_dir});
            defer self.rt.allocator.free(note);
            try self.setChildNote(t, note);
            try self.register(t);
        }
        self.rt.tasks.spawn(runSubagent, .{ self, t, null }) catch {
            self.complete(t, .failed, "daemon is shutting down");
        };
        self.emitUpdates(owner);
        return self.wait(owner, t.id, token);
    }

    fn runSubagent(self: *RlmScheduler, t: *Task, first_followup: ?[]u8) void {
        const child = t.child.?;
        const a = self.rt.allocator;
        var followup = first_followup;
        defer if (followup) |text| a.free(text);
        self.lock();
        t.worker_running = true;
        self.unlock();
        defer {
            self.lock();
            t.worker_running = false;
            self.signalTerminal();
            self.cond.broadcast(self.rt.io);
            self.unlock();
        }

        self.lock();
        while (t.status == .queued and !t.owner.isCancelled() and (self.running_subagents >= MAX_PARALLEL_SUBAGENTS or self.blockedLocked(t))) {
            self.cond.waitUncancelable(self.rt.io, &self.mutex);
        }
        if (t.status != .queued or t.owner.isCancelled()) {
            self.unlock();
            return self.complete(t, .killed, "cancelled before start");
        }
        self.running_subagents += 1;
        t.slot_held = true;
        t.status = .running;
        t.scope_held = t.delegation.scope != null;
        // Claim the session before publishing running so a kill cannot be lost
        // to tryBegin's cancellation reset. Keep the claim across queued turns.
        if (!child.tryBegin()) {
            self.releaseSlotLocked(t);
            return self.completeLocked(t, .failed, "child session already running");
        }
        self.unlock();
        self.emitUpdates(t.owner);

        var subagent_stop_blocks: u8 = 0;
        var hook_prompt = false;
        while (true) {
            child.setLastText("");
            const outcome: loop.TurnOutcome = if (child.isCancelled()) .interrupted else if (followup != null and !hook_prompt)
                loop.runNotification(child, followup.?)
            else
                loop.runTurnBody(child, followup orelse t.cmd);
            hook_prompt = false;
            if (followup) |text| a.free(text);
            followup = null;
            // Child transcripts are retained. As before, idle children do not
            // retain a Python process or its local variables.
            child.kernel.stop();
            self.lock();
            if (outcome == .completed and t.canFinish() and t.pending() != 0) {
                followup = t.nextPrompt();
                self.unlock();
                continue;
            }
            if (outcome == .completed and t.canFinish() and subagent_stop_blocks < 3) {
                self.unlock();
                const hook_name = child.titleDup() catch null;
                defer if (hook_name) |name| a.free(name);
                const stop_reason = self.runSubagentStopHook(child, t.owner.id, hook_name orelse child.id, subagent_stop_blocks > 0);
                self.lock();
                if (stop_reason) |reason| {
                    defer a.free(reason);
                    if (t.canFinish()) {
                        subagent_stop_blocks += 1;
                        followup = std.fmt.allocPrint(a, "Blocked by SubagentStop hook: {s}", .{reason}) catch null;
                        if (followup != null) {
                            hook_prompt = true;
                            self.unlock();
                            continue;
                        }
                    }
                } else if (t.canFinish() and t.pending() != 0) {
                    followup = t.nextPrompt();
                    self.unlock();
                    continue;
                }
            }
            if (outcome == .completed and t.canFinish()) {
                if (t.delegation.verify) |command| {
                    self.unlock();
                    const evidence = verification.run(child, command) catch null;
                    self.lock();
                    // An incoming message invalidates this observation. Verify
                    // the final turn instead of publishing a stale pass.
                    if (t.canFinish() and t.pending() == 0) {
                        t.evidence = evidence;
                    } else {
                        if (evidence) |ev| a.free(ev.json);
                        if (t.canFinish()) {
                            followup = t.nextPrompt();
                            self.unlock();
                            continue;
                        }
                    }
                }
            }
            child.end();
            self.releaseSlotLocked(t);
            const text = child.lastTextDup() catch null;
            defer if (text) |v| a.free(v);
            const status: TaskStatus = if (child.isCancelled() or t.owner.isCancelled()) .killed else switch (outcome) {
                .completed => .done,
                .interrupted => .killed,
                .failed => .failed,
            };
            self.completeLocked(t, status, text orelse "");
            return;
        }
    }

    fn runSubagentStopHook(self: *RlmScheduler, child: *Session, parent_id: []const u8, agent_name: []const u8, stop_hook_active: bool) ?[]u8 {
        const a = self.rt.allocator;
        const last_text = child.lastTextDup() catch return null;
        defer a.free(last_text);

        var aw: std.Io.Writer.Allocating = .init(a);
        defer aw.deinit();
        const w = &aw.writer;
        w.writeAll("{\"hook_event_name\":\"SubagentStop\",\"session_id\":") catch return null;
        frames.writeJsonString(w, child.id) catch return null;
        w.writeAll(",\"parent_session_id\":") catch return null;
        frames.writeJsonString(w, parent_id) catch return null;
        w.writeAll(",\"cwd\":") catch return null;
        frames.writeJsonString(w, child.workspace.path) catch return null;
        w.writeAll(",\"agent_name\":") catch return null;
        frames.writeJsonString(w, agent_name) catch return null;
        w.print(",\"stop_hook_active\":{s},\"last_assistant_message\":", .{if (stop_hook_active) "true" else "false"}) catch return null;
        hooks_mod.writeBoundedJsonString(w, last_text, hooks_mod.MAX_FIELD_STRING_BYTES) catch return null;
        w.writeByte('}') catch return null;

        var out = hooks_mod.runEvent(a, self.rt.io, child.hookContext(&child.turn.shell_cancel), .SubagentStop, agent_name, &.{}, aw.written()) catch return null;
        defer out.deinit(a);
        child.emitHookRuns(.SubagentStop, null, out.runs.items);
        if (out.additional_context.len > 0) child.queueNotice(out.additional_context);
        if (out.decision == .block) return a.dupe(u8, out.reason) catch null;
        return null;
    }

    /// Runs several subagents concurrently and waits for all of them.
    pub fn gather(self: *RlmScheduler, owner: *Session, items: []const std.json.Value, token: ?*shell.CancelToken) ![]u8 {
        const a = self.rt.allocator;
        var ids: std.ArrayList([]u8) = .empty;
        defer {
            for (ids.items) |id| a.free(id);
            ids.deinit(a);
        }
        var agents_disc: ?Agents = null;
        defer if (agents_disc) |*d| d.deinit(a);

        for (items) |item| {
            const desc, const name, const agent_opt, const model_opt = switch (item) {
                .string => |s| .{ s, @as(?[]const u8, null), @as(?[]const u8, null), @as(?[]const u8, null) },
                .object => |o| .{
                    frames.getStringField(o, "task") orelse frames.getStringField(o, "prompt") orelse return error.MissingTask,
                    frames.getStringField(o, "name"),
                    frames.getStringField(o, "agent"),
                    frames.getStringField(o, "model"),
                },
                else => return error.InvalidTask,
            };
            const id = try self.spawnNamed(owner, desc, name, false, null, agent_opt, model_opt, &agents_disc, if (item == .object) item.object else null);
            errdefer a.free(id);
            try ids.append(a, id);
        }

        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try aw.writer.writeByte('[');
        for (ids.items, 0..) |id, idx| {
            const res = try self.wait(owner, id, token);
            defer a.free(res);
            if (idx > 0) try aw.writer.writeByte(',');
            try aw.writer.writeAll(res);
        }
        try aw.writer.writeByte(']');
        return aw.toOwnedSlice();
    }

    fn releaseSlotLocked(self: *RlmScheduler, t: *Task) void {
        if (!t.slot_held) return;
        t.slot_held = false;
        self.running_subagents -= 1;
        self.cond.broadcast(self.rt.io);
    }

    // A parent blocked in gather/wait/collect must leave room for queued descendants.
    // Concurrent waits from the same Python kernel share one execution slot.
    fn yieldSlotLocked(self: *RlmScheduler, owner: *Session) ?*Task {
        if (owner.parent == null) return null;
        for (self.tasks.items) |t| {
            if (t.child == owner and t.status == .running) {
                t.waiter_count += 1;
                self.releaseSlotLocked(t);
                return t;
            }
        }
        return null;
    }

    fn resumeSlotLocked(self: *RlmScheduler, t: *Task) void {
        if (t.waiter_count > 0) t.waiter_count -= 1;
        // Another concurrent wait/collect from the same parent still blocks;
        // restoring the slot now would let it starve the children it waits on.
        if (t.waiter_count > 0) return;
        while (!t.slot_held and t.status == .running and !t.child.?.isCancelled()) {
            if (self.running_subagents < MAX_PARALLEL_SUBAGENTS) {
                self.running_subagents += 1;
                t.slot_held = true;
                return;
            }
            self.cond.waitUncancelable(self.rt.io, &self.mutex);
        }
    }

    /// Blocks until a task finishes (or the caller is interrupted, including
    /// a per-call host_cancel token) and returns its result JSON.
    pub fn wait(self: *RlmScheduler, owner: *Session, id: []const u8, token: ?*shell.CancelToken) ![]u8 {
        self.lock();
        defer self.unlock();
        const t = self.findLocked(owner.root(), id) orelse return error.UnknownTask;
        // A sibling cannot start while this caller holds the same paths.
        if (t.status == .queued and owner.parent == t.owner and t.delegation.scope != null) {
            if (self.scopeLocked(owner)) |held| {
                if (held.overlaps(t.delegation.scope.?)) return error.CannotWaitOnConflictingSibling;
            }
        }
        const parent = if (t.status.active() and t.kind == .subagent) self.yieldSlotLocked(owner) else null;
        defer if (parent) |p| self.resumeSlotLocked(p);
        while (t.status.active()) {
            if (owner.isCancelled() or (token != null and token.?.isCancelled())) return error.Interrupted;
            // Wait in short slices so a host-call cancel (without a session
            // interrupt) releases this host worker and its quota slot.
            self.cond.waitTimeout(self.rt.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(25), .clock = .awake } }) catch {};
        }
        return self.taskJsonLocked(t, true);
    }

    // ------------------------------------------------------- shell commands

    /// Starts a background shell command (already approved by the caller)
    /// writing combined output to a log file. `argv` runs `cmd` (possibly
    /// inside the sandbox). Returns the status JSON.
    pub fn spawnShell(self: *RlmScheduler, owner: *Session, cmd: []const u8, argv: []const []const u8, cwd: []const u8, name_opt: ?[]const u8) ![]u8 {
        const a = self.rt.allocator;
        const t = try self.newTask(owner, .shell, "bg", name_opt, cmd, true, null);
        errdefer t.deinit(a);
        const artifact_dir = owner.root().artifact_dir;
        try std.Io.Dir.cwd().createDirPath(self.rt.io, artifact_dir);
        const log_path = try std.fmt.allocPrint(a, "{s}/{s}.log", .{ artifact_dir, t.id });
        t.log_path = log_path;

        var log_file = try std.Io.Dir.cwd().createFile(self.rt.io, log_path, .{ .truncate = true });
        defer log_file.close(self.rt.io);
        var child = try std.process.spawn(self.rt.io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
            .stdin = .ignore,
            .stdout = .{ .file = log_file },
            .stderr = .{ .file = log_file },
            .pgid = 0,
        });
        t.pgid = child.id.?;
        t.status = .running;
        self.register(t) catch |err| {
            shell.killGroup(t.pgid);
            _ = child.wait(self.rt.io) catch {};
            return err;
        };
        self.rt.tasks.spawn(waitShell, .{ self, t, child }) catch {
            shell.killGroup(t.pgid);
            _ = child.wait(self.rt.io) catch {};
            self.complete(t, .failed, "daemon is shutting down");
        };
        self.emitUpdates(owner);
        return self.statusJson(owner, t.id);
    }

    fn waitShell(self: *RlmScheduler, t: *Task, child_in: std.process.Child) void {
        var child = child_in;
        self.lock();
        t.worker_running = true;
        self.unlock();
        defer {
            self.lock();
            t.worker_running = false;
            self.signalTerminal();
            self.cond.broadcast(self.rt.io);
            self.unlock();
        }
        const term = child.wait(self.rt.io) catch null;
        const ok = if (term) |tm| switch (tm) {
            .exited => |c| c == 0,
            else => false,
        } else false;
        const tail = self.logTail(t) catch self.rt.allocator.dupe(u8, "") catch return;
        defer self.rt.allocator.free(tail);
        self.complete(t, if (ok) .done else .failed, tail);
    }

    fn logTail(self: *RlmScheduler, t: *Task) ![]u8 {
        const path = t.log_path orelse return self.rt.allocator.dupe(u8, "");
        const data = std.Io.Dir.cwd().readFileAlloc(self.rt.io, path, self.rt.allocator, .limited(16 * 1024 * 1024)) catch return self.rt.allocator.dupe(u8, "");
        defer self.rt.allocator.free(data);
        const start = data.len -| RESULT_TAIL_BYTES;
        return self.rt.allocator.dupe(u8, data[start..]);
    }

    // ------------------------------------------------------------ lifecycle

    fn complete(self: *RlmScheduler, t: *Task, status: TaskStatus, result: []const u8) void {
        self.lock();
        self.completeLocked(t, status, result);
    }

    fn signalTerminal(self: *RlmScheduler) void {
        _ = self.terminal_seq.fetchAdd(1, .release);
        self.rt.io.futexWake(u32, &self.terminal_seq.raw, std.math.maxInt(u32));
    }

    /// Consumes the scheduler lock, then publishes the terminal update.
    fn completeLocked(self: *RlmScheduler, t: *Task, status: TaskStatus, result: []const u8) void {
        const a = self.rt.allocator;
        const dup = a.dupe(u8, result) catch null;
        for (t.followups.items) |prompt| a.free(prompt);
        t.followups.clearRetainingCapacity();
        for (t.steers.items) |prompt| a.free(prompt);
        t.steers.clearRetainingCapacity();
        // A user kill wins over whatever the task reports afterwards.
        const final = if (t.status == .killed) TaskStatus.killed else status;
        if (final == .done) {
            if (t.child) |child| @import("../semantic_edges.zig").childEvent(t.owner, child, .returned);
        }
        t.status = final;
        t.scope_held = false;
        self.signalTerminal();
        // A killed child was already observable as settled before cleanup.
        t.finished_ms = t.finished_ms orelse self.rt.nowMs();
        if (dup) |d| {
            a.free(t.result);
            t.result = d;
        }
        t.pgid = 0;
        self.cond.broadcast(self.rt.io);
        self.recordStateLocked(t);
        const done_json = if (t.background and !t.retired) self.taskJsonLocked(t, false) catch null else null;
        self.unlock();

        self.emitUpdates(t.owner);
        if (done_json) |j| {
            defer a.free(j);
            t.owner.root().emitJson(.@"bg.task_done", j, false);
        }
    }

    pub fn cancelChild(self: *RlmScheduler, owner: *Session, id: []const u8) bool {
        self.lock();
        const child = self.directChildLocked(owner, id) catch {
            self.unlock();
            return false;
        };
        return self.killAndUnlock(child);
    }

    pub fn killTask(self: *RlmScheduler, root: *Session, id: []const u8) bool {
        self.lock();
        const t = self.findLocked(root, id) orelse {
            self.unlock();
            return false;
        };
        return self.killAndUnlock(t);
    }

    fn killAndUnlock(self: *RlmScheduler, t: *Task) bool {
        if (!t.status.active()) {
            self.unlock();
            return false;
        }
        const was_queued = t.status == .queued;
        if (t.child) |child| @import("../semantic_edges.zig").childEvent(t.owner, child, .cancelled);
        t.status = .killed;
        if (t.kind == .subagent) t.finished_ms = self.rt.nowMs();
        self.recordStateLocked(t);
        self.signalTerminal();
        const pgid = t.pgid;
        const child = t.child;
        self.cond.broadcast(self.rt.io);
        self.unlock();
        shell.killGroup(pgid);
        if (child) |c| {
            if (!was_queued) c.interrupt();
        }
        self.emitUpdates(t.owner);
        return true;
    }

    pub fn hasActiveSubagent(self: *RlmScheduler, root: *Session) bool {
        self.lock();
        defer self.unlock();
        return self.hasActiveSubagentLocked(root);
    }

    fn hasActiveSubagentLocked(self: *RlmScheduler, root: *Session) bool {
        for (self.tasks.items) |task| {
            if (task.kind == .subagent and task.owner.root() == root and task.status.active()) return true;
        }
        return false;
    }

    /// Waits until every subagent in `root`'s session tree settles (including
    /// grandchildren whose parent already finished), or until the timeout,
    /// cancellation, or the deadline ends the wait.
    pub fn waitSubagentTree(self: *RlmScheduler, root: *Session, timeout_ms: i64, token: *shell.CancelToken) !void {
        if (timeout_ms < 0) return error.InvalidTimeout;
        const io = self.rt.io;
        const deadline = std.Io.Clock.awake.now(io).addDuration(.fromMilliseconds(timeout_ms));
        self.lock();
        defer self.unlock();
        var parent: ?*Task = null;
        defer if (parent) |p| self.resumeSlotLocked(p);
        while (timeout_ms > 0) {
            if (root.isCancelled() or token.isCancelled()) return error.Interrupted;
            if (!self.hasActiveSubagentLocked(root)) break;
            const remaining = std.Io.Clock.awake.now(io).durationTo(deadline);
            if (remaining.nanoseconds <= 0) break;
            if (parent == null) parent = self.yieldSlotLocked(root);
            const seq = self.terminal_seq.load(.acquire);
            const slice = @min(remaining.nanoseconds, 25 * std.time.ns_per_ms);
            self.unlock();
            const waited = io.futexWaitTimeout(u32, &self.terminal_seq.raw, seq, .{ .duration = .{ .clock = .awake, .raw = .fromNanoseconds(slice) } });
            self.lock();
            waited catch return error.Interrupted;
        }
    }

    /// Whether a task of `root`'s session tree is still queued or running.
    pub fn hasActive(self: *RlmScheduler, root: *Session) bool {
        self.lock();
        defer self.unlock();
        for (self.tasks.items) |t| {
            if (t.owner.root() == root and t.status.active()) return true;
        }
        return false;
    }

    /// Whether any worker of `root`'s tree is still unwinding, including a
    /// killed task whose child session has not finished stopping yet.
    pub fn hasLiveWorkers(self: *RlmScheduler, root: *Session) bool {
        self.lock();
        defer self.unlock();
        for (self.tasks.items) |t| {
            if (t.owner.root() == root and (t.status.active() or t.worker_running)) return true;
        }
        return false;
    }

    /// Kills every active task of `root`'s session tree.
    pub fn killTree(self: *RlmScheduler, root: *Session) void {
        var ids: std.ArrayList([]u8) = .empty;
        defer {
            for (ids.items) |id| self.rt.allocator.free(id);
            ids.deinit(self.rt.allocator);
        }
        {
            self.lock();
            defer self.unlock();
            for (self.tasks.items) |t| {
                if (t.owner.root() != root or !t.status.active()) continue;
                const id = self.rt.allocator.dupe(u8, t.id) catch continue;
                ids.append(self.rt.allocator, id) catch self.rt.allocator.free(id);
            }
        }
        for (ids.items) |id| _ = self.killTask(root, id);
    }

    pub fn killAll(self: *RlmScheduler) void {
        self.lock();
        defer self.unlock();
        for (self.tasks.items) |t| {
            if (!t.status.active()) continue;
            t.status = .killed;
            if (t.kind == .subagent) t.finished_ms = self.rt.nowMs();
            self.signalTerminal();
            shell.killGroup(t.pgid);
        }
        self.cond.broadcast(self.rt.io);
    }

    // ----------------------------------------------------------------- json

    pub fn statusJson(self: *RlmScheduler, owner: *Session, id: []const u8) ![]u8 {
        self.lock();
        defer self.unlock();
        const t = self.findLocked(owner.root(), id) orelse return error.UnknownTask;
        if (t.kind == .shell and t.status.active()) {
            const tail = try self.logTail(t);
            self.rt.allocator.free(t.result);
            t.result = tail;
        }
        return self.taskJsonLocked(t, true);
    }

    fn formatSubagentResult(a: Allocator, task_id: []const u8, result: []const u8) ![]u8 {
        if (result.len <= MAX_SUBAGENT_RESULT_BYTES) return a.dupe(u8, result);
        var head_len: usize = SUBAGENT_HEAD_BYTES;
        while (head_len > 0 and SUBAGENT_HEAD_BYTES - head_len < 3 and (result[head_len] & 0xC0) == 0x80) head_len -= 1;
        var tail_start = result.len -| SUBAGENT_TAIL_BYTES;
        const min_tail = tail_start;
        while (tail_start < result.len and tail_start - min_tail < 3 and (result[tail_start] & 0xC0) == 0x80) tail_start += 1;
        if (tail_start <= head_len) return a.dupe(u8, result);
        return std.fmt.allocPrint(a, "{s}\n...({d} bytes omitted; call await rlm.messages(task_id=\"{s}\") for full transcript)...\n{s}", .{
            result[0..head_len],
            tail_start - head_len,
            task_id,
            result[tail_start..],
        });
    }

    fn taskJsonLocked(self: *RlmScheduler, t: *Task, full: bool) ![]u8 {
        const end = t.finished_ms orelse self.rt.nowMs();
        var o = try frames.JsonObject.init(self.rt.allocator);
        defer o.deinit();
        try o.str("id", t.id);
        try o.str("name", t.name);
        if (t.progress_note) |note| try o.str("progress_note", note);
        if (t.progress_note_at_ms) |ms| try o.int("progress_note_at_ms", ms);
        try o.str("kind", @tagName(t.kind));
        try o.str("status", t.status.toString());
        const accepted = t.status == .done and (t.delegation.verify == null or (t.evidence != null and t.evidence.?.passed));
        try o.boolean("ok", accepted);
        if (t.delegation.scope) |scope| {
            const names = try std.json.Stringify.valueAlloc(self.rt.allocator, scope.names, .{});
            defer self.rt.allocator.free(names);
            try o.raw("owned_paths", names);
        }
        if (t.delegation.verify) |command| {
            try o.boolean("accepted", accepted);
            if (t.evidence) |ev| {
                try o.raw("verification", ev.json);
            } else {
                const pending = try std.json.Stringify.valueAlloc(self.rt.allocator, .{
                    .command = command,
                    .passed = if (t.status.active()) @as(?bool, null) else false,
                    .@"error" = if (t.status.active()) @as(?[]const u8, null) else if (t.status == .done) "Could not capture verification evidence" else "Child did not complete",
                }, .{});
                defer self.rt.allocator.free(pending);
                try o.raw("verification", pending);
            }
        }
        const elapsed = @max(end - t.started_ms, 0);
        try o.int("elapsed_ms", elapsed);
        if (t.child) |c| {
            try o.str("session_id", c.id);
            try o.str("session_dir", c.artifact_dir);
            if (c.child_provider) |provider| try o.str("provider", c.child_profile orelse @tagName(provider));
            if (c.child_thinking) |level| try o.str("thinking", level);
            if (c.subagentEffort()) |level| try o.str("subagent_effort", @tagName(level));
            try o.boolean("settled", !t.status.active());
            try o.boolean("replied_since_task", t.replied_since_task);
            try o.int("duration_ms", elapsed);
            try o.int("tool_uses", @intCast(c.child_tool_uses.load(.monotonic)));
            try o.int("board_posts", @intCast(c.child_board_posts.load(.monotonic)));
            const usage = c.usageSnapshot();
            if (costUsd(usage.billing)) |cost| {
                const dollars = try std.json.Stringify.valueAlloc(self.rt.allocator, cost, .{});
                defer self.rt.allocator.free(dollars);
                try o.raw("cost_usd", dollars);
            }
            try o.int("input_tokens", @intCast(usage.input_tokens));
            try o.int("output_tokens", @intCast(usage.output_tokens));
            try o.int("tokens", @intCast(usage.input_tokens + usage.output_tokens));
            const model_override = c.modelOverrideDup(self.rt.allocator) catch null;
            defer if (model_override) |m| self.rt.allocator.free(m);
            if (model_override) |m| try o.str("model", m);
        }
        if (t.log_path) |p| try o.str("log", p);
        var bounded_result: ?[]u8 = null;
        defer if (bounded_result) |br| self.rt.allocator.free(br);
        const shown = if (full and t.kind == .subagent and t.factory_context == null and t.result.len > MAX_SUBAGENT_RESULT_BYTES) blk: {
            bounded_result = try formatSubagentResult(self.rt.allocator, t.id, t.result);
            break :blk bounded_result.?;
        } else if (full) t.result else utf8Prefix(t.result, 240);
        try o.str(if (t.kind == .subagent) "result" else "output", shown);
        try o.str("summary", utf8Prefix(t.result, 240));
        return o.finish();
    }

    pub fn tasksJson(self: *RlmScheduler, root: *Session) ![]u8 {
        const a = self.rt.allocator;
        self.lock();
        defer self.unlock();
        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try aw.writer.writeAll("{\"tasks\":[");
        var first = true;
        for (self.tasks.items) |t| {
            if (t.retired or t.owner.root() != root or !t.background) continue;
            if (!first) try aw.writer.writeByte(',');
            first = false;
            var o = try frames.JsonObject.init(a);
            defer o.deinit();
            try o.str("id", t.id);
            try o.str("kind", @tagName(t.kind));
            try o.str("name", t.name);
            try o.str("cmd", t.cmd);
            if (t.progress_note) |note| try o.str("progress_note", note);
            try o.str("status", t.status.toString());
            try o.int("elapsed_ms", @max((t.finished_ms orelse self.rt.nowMs()) - t.started_ms, 0));
            try o.str("summary", utf8Prefix(t.result, 240));
            const obj = try o.finish();
            defer a.free(obj);
            try aw.writer.writeAll(obj);
        }
        try aw.writer.writeAll("]}");
        return aw.toOwnedSlice();
    }

    const NodeFormat = enum { snapshot, journal };

    fn nodeJsonLocked(self: *RlmScheduler, t: *Task, format: NodeFormat) ![]u8 {
        const child = t.child.?;
        const a = self.rt.allocator;
        const elapsed = @max((t.finished_ms orelse self.rt.nowMs()) - t.started_ms, 0);
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const usage = try child.context.usageDetails(scratch.allocator());
        const tokens = usage.input_tokens + usage.output_tokens;
        const model_override = child.modelOverrideDup(a) catch null;
        defer if (model_override) |m| a.free(m);
        var dur_buf: [32]u8 = undefined;
        var tok_buf: [32]u8 = undefined;
        const node = history.TreeNode{
            .id = t.id,
            .session_id = child.id,
            .parent_session_id = t.owner.id,
            .name = t.name,
            .progress_note = t.progress_note,
            .progress_note_at_ms = t.progress_note_at_ms,
            .task = t.cmd,
            .status = t.status.toString(),
            .updated_at_ms = t.finished_ms orelse t.started_ms,
            .duration = try std.fmt.bufPrint(&dur_buf, "{d}.{d}s", .{ @divTrunc(elapsed, 1000), @divTrunc(@mod(elapsed, 1000), 100) }),
            .duration_ms = elapsed,
            .ok = t.status == .done and (t.delegation.verify == null or (t.evidence != null and t.evidence.?.passed)),
            .tool_uses = child.child_tool_uses.load(.monotonic),
            .replied_since_task = t.replied_since_task,
            .board_posts = child.child_board_posts.load(.monotonic),
            .tokens = try std.fmt.bufPrint(&tok_buf, "{d}.{d}k", .{ tokens / 1000, (tokens % 1000) / 100 }),
            .input_tokens = usage.input_tokens,
            .output_tokens = usage.output_tokens,
            .cache_read_tokens = usage.cache_read_tokens,
            .cache_creation_tokens = usage.cache_creation_tokens,
            .billing = if (format == .snapshot) usage.billing else null,
            .model = model_override,
            .result = if (format == .snapshot) history.resultPreview(t.result) else t.result,
            .logs = if (format == .snapshot) child.activity_lines.items else null,
        };
        return std.json.Stringify.valueAlloc(a, node, .{ .emit_null_optional_fields = false });
    }

    /// Save lifecycle transitions alongside the child's original activity events.
    fn recordStateLocked(self: *RlmScheduler, t: *Task) void {
        const child = t.child orelse return;
        const json = self.nodeJsonLocked(t, .journal) catch return;
        defer self.rt.allocator.free(json);
        child.emitJson(.@"rlm.task_state", json, true);
    }

    fn loadHistoryLocked(self: *RlmScheduler, root: *Session) !void {
        if (root.archived_nodes_json != null) return;
        var arena = std.heap.ArenaAllocator.init(self.rt.allocator);
        defer arena.deinit();
        const nodes = try history.loadNodes(root.rt, root.id, arena.allocator());
        // Reserve old handles before allocating the first new task in this root.
        for (nodes) |node| {
            const id = node.id;
            if (std.mem.startsWith(u8, id, "rlm-")) {
                const seq = std.fmt.parseInt(u64, id[4..], 10) catch continue;
                self.next_seq = @max(self.next_seq, seq + 1);
            }
        }
        const kept = try retirement.visible(arena.allocator(), nodes, try retirement.load(arena.allocator(), self.rt, root.id), &.{});
        root.archived_nodes_json = try std.json.Stringify.valueAlloc(self.rt.allocator, kept, .{ .emit_null_optional_fields = false });
    }

    pub fn publishActivity(self: *RlmScheduler, child: *Session, parent: *Session, line: []const u8, json: []const u8) void {
        self.lock();
        defer self.unlock();
        const a = self.rt.allocator;
        if (child.activity_lines.items.len == history.max_activity_lines) a.free(child.activity_lines.orderedRemove(0));
        const copy = a.dupe(u8, line) catch return;
        child.activity_lines.append(a, copy) catch {
            a.free(copy);
            return;
        };
        parent.emitJson(.@"rlm.child_event", json, false);
    }

    pub const SessionRow = @import("../../../core/protocol/events.zig").SessionChild;

    /// Return only the fields needed by the workspace browser, without attaching
    /// a client or loading an inactive conversation into the session manager.
    pub fn sessionRows(self: *RlmScheduler, arena: Allocator, id: []const u8, loaded: ?*Session) ![]const SessionRow {
        var rows: std.ArrayList(SessionRow) = .empty;
        if (loaded) |root| {
            self.lock();
            defer self.unlock();
            try self.loadHistoryLocked(root);
            const archived = try std.json.parseFromSliceLeaky([]SessionRow, arena, root.archived_nodes_json.?, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
            try rows.appendSlice(arena, archived);
            for (self.tasks.items) |task| {
                const child = task.child orelse continue;
                if (task.retired or task.owner.root() != root) continue;
                try rows.append(arena, .{
                    .session_id = child.id,
                    .parent_session_id = task.owner.id,
                    .name = try arena.dupe(u8, task.name),
                    .status = task.status.toString(),
                    .model = try child.modelOverrideDup(arena),
                    .updated_at_ms = task.finished_ms orelse task.started_ms,
                });
            }
        } else {
            const nodes = try history.loadSessionRows(self.rt, id, arena);
            return retirement.visible(arena, nodes, try retirement.load(arena, self.rt, id), &.{});
        }
        return rows.items;
    }

    /// Snapshot delivery and live activity share the same ordering lock.
    pub fn sendTree(self: *RlmScheduler, root: *Session, ctx: anytype, comptime deliver: fn (@TypeOf(ctx), []const u8) void) !void {
        self.lock();
        defer self.unlock();
        try self.loadHistoryLocked(root);
        const archived = root.archived_nodes_json.?;
        var aw: std.Io.Writer.Allocating = .init(self.rt.allocator);
        defer aw.deinit();
        try aw.writer.writeAll("{\"nodes\":");
        try aw.writer.writeAll(archived[0 .. archived.len - 1]);
        var first = archived.len == 2;
        for (self.tasks.items) |t| {
            if (t.retired or t.kind != .subagent or t.owner.root() != root) continue;
            if (!first) try aw.writer.writeByte(',');
            first = false;
            const node = try self.nodeJsonLocked(t, .snapshot);
            defer self.rt.allocator.free(node);
            try aw.writer.writeAll(node);
        }
        try aw.writer.writeAll("]}");
        deliver(ctx, aw.written());
    }

    pub fn broadcastTree(self: *RlmScheduler, root: *Session) void {
        self.sendTree(root, root, struct {
            fn send(s: *Session, json: []const u8) void {
                s.emitJson(.@"rlm.tree_update", json, false);
            }
        }.send) catch |err| std.log.warn("cannot publish subagent tree: {s}", .{@errorName(err)});
    }

    fn emitUpdates(self: *RlmScheduler, owner: *Session) void {
        const r = owner.root();
        if (self.tasksJson(r)) |j| {
            defer self.rt.allocator.free(j);
            r.emitJson(.@"bg.task_update", j, false);
        } else |_| {}
        self.broadcastTree(r);
    }
};

test "rlm coordination gates real host writes and checks the workspace independently of child text" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const mem = scratch.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", mem);
    var rt: Runtime = undefined;
    try @import("../../composition.zig").init(&rt, a, io, .{ .home_dir = path, .workspace = path, .python_script = "" }, .{ .base_url = "", .api_key = "", .model = "" });
    defer rt.deinit();
    const scheduler = @import("runtime_scheduler.zig").forRuntime(&rt);
    const root = try rt.sessions.create(try rt.workspace(path), "coordination", "", .full_access);
    const args = try std.json.parseFromSliceLeaky(std.json.Value, mem,
        \\{"owned_paths":["allowed"],"verify":"test -f forbidden || exit 7"}
    , .{});
    const task = try scheduler.newTask(root, .subagent, "rlm", null, "write", false, args.object);
    const child = try rt.sessions.createChild(root, task.name);
    task.child = child;
    try scheduler.register(task);
    const sibling = try scheduler.newTask(root, .subagent, "rlm", null, "review", false, args.object);
    sibling.child = try rt.sessions.createChild(root, sibling.name);
    try scheduler.register(sibling);
    try std.testing.expect(!scheduler.blockedLocked(task));
    try std.testing.expect(scheduler.blockedLocked(sibling));
    task.status = .running;
    task.scope_held = true;
    try std.testing.expectError(error.CannotWaitOnConflictingSibling, scheduler.wait(child, sibling.id, null));

    const tools = @import("../../kernel/tools.zig");
    const Arguments = @import("../../extensibility/hooks/tool_use.zig").Invocation.Arguments;
    for ([_][]const u8{ "allowed", "forbidden" }, 0..) |file, i| {
        var input: Arguments = .{ .value = .empty };
        try input.value.put(mem, "path", .{ .string = file });
        try input.value.put(mem, "content", .{ .string = "ready" });
        var outcome = tools.dispatch(child, &child.turn.shell_cancel, "fs.write", null, mem, &input, null);
        defer outcome.deinit(a);
        try std.testing.expect(if (i == 0) outcome == .ok else outcome == .err and std.mem.indexOf(u8, outcome.err, "owned_paths") != null);
    }
    const pass = try verification.run(child, "grep -qx ready allowed");
    defer a.free(pass.json);
    try std.testing.expect(pass.passed);
    task.evidence = try verification.run(child, task.delegation.verify.?);
    scheduler.complete(task, .done, "All checks passed");
    try std.testing.expect(!scheduler.blockedLocked(sibling));
    const result = try scheduler.wait(root, task.id, null);
    defer a.free(result);
    var token: shell.CancelToken = .{};
    const collected = try scheduler.collect(root, &.{.{ .string = task.id }}, 0, false, &token);
    defer a.free(collected);
    try std.testing.expectEqualStrings(result, collected[1 .. collected.len - 1]);
    const row = (try std.json.parseFromSliceLeaky(std.json.Value, mem, result, .{})).object;
    try std.testing.expect(!row.get("ok").?.bool and !row.get("accepted").?.bool);
    try std.testing.expectEqual(7, row.get("verification").?.object.get("exit_code").?.integer);
    scheduler.complete(sibling, .done, "");
}

test "rlm fan-in treats failed and killed children as settled and honors cancellation" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const mem = scratch.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", mem);
    var rt: Runtime = undefined;
    try @import("../../composition.zig").init(&rt, a, io, .{ .home_dir = path, .workspace = path, .python_script = "" }, .{ .base_url = "", .api_key = "", .model = "" });
    defer rt.deinit();
    const scheduler = @import("runtime_scheduler.zig").forRuntime(&rt);
    const root = try rt.sessions.create(try rt.workspace(path), "fanin", "", .full_access);
    var tasks: [3]*Task = undefined;
    for (&tasks) |*slot| {
        const task = try scheduler.newTask(root, .subagent, "rlm", null, "check", true, null);
        task.child = try rt.sessions.createChild(root, task.name);
        try scheduler.register(task);
        slot.* = task;
    }
    scheduler.complete(tasks[1], .failed, "failed");
    try std.testing.expect(scheduler.killTask(root, tasks[2].id));
    try std.testing.expect(tasks[2].finished_ms != null);
    var token: shell.CancelToken = .{};
    for (tasks[1..], [_][]const u8{ "failed", "killed" }) |task, status| {
        const ids = [_]std.json.Value{ .{ .string = tasks[0].id }, .{ .string = task.id } };
        const json = try scheduler.collect(root, &ids, 1000, true, &token);
        defer a.free(json);
        const rows = (try std.json.parseFromSliceLeaky(std.json.Value, mem, json, .{})).array.items;
        try std.testing.expect(!rows[0].object.get("settled").?.bool);
        try std.testing.expect(rows[1].object.get("settled").?.bool);
        try std.testing.expect(!rows[1].object.get("ok").?.bool);
        try std.testing.expectEqualStrings(status, rows[1].object.get("status").?.string);
    }
    try std.testing.expectError(error.UnknownTask, scheduler.collect(root, &.{ .{ .string = tasks[1].id }, .{ .string = "unknown" } }, 1000, true, &token));
    token.cancel();
    try std.testing.expectError(error.Interrupted, scheduler.collect(root, null, 1000, true, &token));
    scheduler.complete(tasks[0], .done, "finished");
}

test "board mentions wake only addressable workers and keep posts when delivery fails" {
    const board = @import("board.zig");
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const mem = arena.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", mem);
    var rt: Runtime = undefined;
    try @import("../../composition.zig").init(&rt, a, io, .{ .home_dir = path, .workspace = path, .python_script = "" }, .{ .base_url = "", .api_key = "", .model = "" });
    defer rt.deinit();
    const scheduler = @import("runtime_scheduler.zig").forRuntime(&rt);
    const root = try rt.sessions.create(try rt.workspace(path), "board-root", "private title", .full_access);
    const other = try rt.sessions.create(root.workspace, "board-other", "", .full_access);
    const add = struct {
        fn worker(s: *RlmScheduler, owner: *Session, name: []const u8) !*Task {
            const t = try s.newTask(owner, .subagent, "rlm", name, "test", true, null);
            t.child = try s.rt.sessions.createChild(owner, name);
            try s.register(t);
            return t;
        }
    }.worker;
    const author = try add(scheduler, root, "writer");
    const peer = try add(scheduler, root, "peer");
    const leaf = try add(scheduler, author.child.?, "leaf");
    const foreign = try add(scheduler, other, "outside");
    const twin = try add(scheduler, root, "twin");
    _ = try add(scheduler, root, "twin");
    const closed = try add(scheduler, root, "closed");
    scheduler.complete(closed, .failed, "error");
    peer.status = .running;

    var token: shell.CancelToken = .{};
    var args: std.json.ObjectMap = .empty;
    try args.put(mem, "topic", .{ .string = "private-topic" });
    try args.put(mem, "message", .{ .string = try mem.print("secret @peer @peer @writer @twin @closed @outside @{s} @{s} @leaf @board-root", .{ peer.id, peer.child.?.id }) });
    const receipt = try board.call(author.child.?, &token, "post", args);
    defer a.free(receipt);
    const rows = (try std.json.parseFromSliceLeaky(std.json.Value, mem, receipt, .{})).object.get("mentions").?.array.items;
    const expected = [_][]const u8{ "queued", "self", "ambiguous", "closed", "not_found", "duplicate", "duplicate", "queued", "not_found" };
    try std.testing.expectEqual(expected.len, rows.len);
    for (expected, rows) |status, row| try std.testing.expectEqualStrings(status, row.object.get("status").?.string);
    for ([_]*Task{ author, twin, foreign, closed }) |task| try std.testing.expectEqual(0, task.followups.items.len);
    for ([_]*Task{ peer, leaf }) |task| {
        try std.testing.expectEqual(1, task.followups.items.len);
        const notice = task.followups.items[0];
        try std.testing.expect(std.mem.startsWith(u8, notice, "[board @mention from writer seq=1]"));
        try std.testing.expect(std.mem.indexOf(u8, notice, "secret") == null);
        try std.testing.expect(std.mem.indexOf(u8, notice, "private-topic") == null);
    }

    // Simulate full execution slots so the real wake thread must queue.
    const done = try add(scheduler, root, "finished");
    scheduler.complete(done, .done, "old answer");
    scheduler.running_subagents = MAX_PARALLEL_SUBAGENTS;
    try args.put(mem, "message", .{ .string = "@finished" });
    const woken = try board.call(root, &token, "post", args);
    defer a.free(woken);
    try std.testing.expect(std.mem.indexOf(u8, woken, "\"status\":\"woken\"") != null);
    const snapshot = try scheduler.statusJson(root, done.id);
    defer a.free(snapshot);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, "\"status\":\"queued\"") != null);
    try std.testing.expect(scheduler.killTask(root, done.id));
    rt.tasks.wait();

    const retired = try add(scheduler, root, "retired");
    scheduler.complete(retired, .done, "retained");
    rt.tasks.close();
    try args.put(mem, "message", .{ .string = "@retired" });
    const failed = try board.call(root, &token, "post", args);
    defer a.free(failed);
    try std.testing.expect(std.mem.indexOf(u8, failed, "ShuttingDown") != null);
    try std.testing.expectEqualStrings("retained", retired.result);
    try std.testing.expectEqual(3, (try board.snapshot(mem, root, null)).post_count);
    try std.testing.expectEqual(0, (try board.snapshot(mem, other, null)).post_count);
}

test "board mentions budget expires after the one-minute window" {
    var window = RlmScheduler.MentionWindow{};
    for (0..32) |_| try std.testing.expect(window.admit(500));
    try std.testing.expect(!window.admit(501));
    try std.testing.expect(window.admit(501 + std.time.ms_per_min));
}

test "familyTarget preserves saved answer, timing, verification and archived sibling rename uniqueness" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    const home = try std.fs.path.join(a, &.{ base, "home" });
    defer a.free(home);
    const ws_dir = try std.fs.path.join(a, &.{ base, "ws" });
    defer a.free(ws_dir);
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "ws");

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const mem = arena.allocator();

    // First daemon run: create two children ("alpha" with verify passed, "beta"), persist their task_state + route.
    var alpha_sid: []u8 = undefined;
    var alpha_task_id: []u8 = undefined;
    var beta_sid: []u8 = undefined;
    {
        var rt: Runtime = undefined;
        try @import("../../composition.zig").init(&rt, a, io, .{ .home_dir = home, .workspace = ws_dir, .python_script = "runtime.py" }, .{ .base_url = "", .api_key = "", .model = "" });
        defer rt.deinit();
        const ws = try rt.workspace(ws_dir);
        const root = try rt.sessions.create(ws, "root", "root", .full_access);
        try root.ensureDurable();
        const sched = @import("runtime_scheduler.zig").forRuntime(&rt);

        var verify_args: std.json.ObjectMap = .empty;
        try verify_args.put(mem, "verify", .{ .string = "true" });
        const t1 = try sched.newTask(root, .subagent, "rlm", "alpha", "check alpha", true, verify_args);
        t1.child = try rt.sessions.createChild(root, "alpha");
        t1.started_ms = 1_000;
        t1.finished_ms = 2_500;
        t1.replied_since_task = true;
        t1.evidence = try verification.restored(a, "true", true);
        try sched.register(t1);
        sched.complete(t1, .done, "saved alpha answer");
        t1.started_ms = 1_000;
        t1.finished_ms = 2_500;
        t1.replied_since_task = true;
        sched.recordStateLocked(t1);
        alpha_sid = try a.dupe(u8, t1.child.?.id);
        alpha_task_id = try a.dupe(u8, t1.id);

        const t2 = try sched.newTask(root, .subagent, "rlm", "beta", "check beta", true, null);
        t2.child = try rt.sessions.createChild(root, "beta");
        try sched.register(t2);
        sched.complete(t2, .done, "saved beta answer");
        beta_sid = try a.dupe(u8, t2.child.?.id);
    }
    defer a.free(alpha_sid);
    defer a.free(alpha_task_id);
    defer a.free(beta_sid);

    // Second daemon run (simulated restart): rename alpha, check saved answer/duration/ok survive, and reject collision with archived beta.
    {
        var rt: Runtime = undefined;
        try @import("../../composition.zig").init(&rt, a, io, .{ .home_dir = home, .workspace = ws_dir, .python_script = "runtime.py" }, .{ .base_url = "", .api_key = "", .model = "" });
        defer rt.deinit();
        const root = rt.sessions.get("root").?;
        const sched = @import("runtime_scheduler.zig").forRuntime(&rt);

        // Colliding with archived sibling "beta" must fail with DuplicateChildName.
        try std.testing.expectError(error.DuplicateChildName, sched.renameSession(root, alpha_sid, "beta"));

        // Renaming alpha promotes it via familyTarget and preserves result, duration, verification ok, and replied_since_task.
        const renamed = try sched.renameSession(root, alpha_sid, "alpha-renamed");
        defer a.free(renamed);
        const status = try sched.statusJson(root, alpha_task_id);
        defer a.free(status);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, mem, status, .{});
        try std.testing.expectEqualStrings("alpha-renamed", parsed.object.get("name").?.string);
        try std.testing.expectEqualStrings("saved alpha answer", parsed.object.get("result").?.string);
        try std.testing.expectEqual(true, parsed.object.get("ok").?.bool);
        try std.testing.expectEqual(true, parsed.object.get("replied_since_task").?.bool);
        try std.testing.expectEqual(@as(i64, 1_500), parsed.object.get("duration_ms").?.integer);
    }
}
