const std = @import("std");
const frames = @import("../../../core/protocol/frames.zig");
const shell = @import("../../../core/process.zig");
const loop = @import("../loop.zig");
const hooks_mod = @import("../../extensibility/hooks/hooks.zig");
const history = @import("history.zig");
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
    delegation: delegation.Delegation,
    scope_held: bool = false,
    evidence: ?verification.Evidence = null,
    // collect waits on this word across repeated runs of the same task.
    terminal: std.atomic.Value(u32) = .init(0),
    followups: std.ArrayList([]u8) = .empty,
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

    fn deinit(self: *Task, allocator: Allocator) void {
        self.delegation.arena.deinit();
        if (self.evidence) |ev| allocator.free(ev.json);
        allocator.free(self.id);
        allocator.free(self.name);
        allocator.free(self.cmd);
        allocator.free(self.result);
        for (self.followups.items) |prompt| allocator.free(prompt);
        self.followups.deinit(allocator);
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
    tasks: std.ArrayList(*Task) = .empty,
    inbox: std.ArrayList(InboxEntry) = .empty,
    next_seq: u64 = 1,
    running_subagents: usize = 0,

    const InboxEntry = struct { recipient: *Session, sender: *Session, message: []u8 };

    pub fn init(rt: *Runtime) RlmScheduler {
        return .{ .rt = rt };
    }

    pub fn deinit(self: *RlmScheduler) void {
        for (self.inbox.items) |entry| self.rt.allocator.free(entry.message);
        self.inbox.deinit(self.rt.allocator);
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
        self.lock();
        defer self.unlock();
        try self.tasks.append(self.rt.allocator, t);
        if (t.kind == .subagent) {
            _ = t.owner.spawned_subagents.fetchAdd(1, .monotonic);
            self.recordStateLocked(t);
        }
    }

    fn findLocked(self: *RlmScheduler, root: *Session, id: []const u8) ?*Task {
        for (self.tasks.items) |t| {
            if (t.owner.root() == root and std.mem.eql(u8, t.id, id)) return t;
        }
        return null;
    }

    fn directChildLocked(self: *RlmScheduler, owner: *Session, id: []const u8) !*Task {
        for (self.tasks.items) |t| {
            if (t.owner == owner and t.kind == .subagent and std.mem.eql(u8, t.id, id)) return t;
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
        const child = t.child orelse return null;
        if (t.owner == caller) return "child";
        if (caller.parent == t.owner and child != caller) return "sibling";
        return null;
    }

    pub fn agents(self: *RlmScheduler, caller: *Session) ![]u8 {
        const Row = struct { id: []const u8, session_id: []const u8, relationship: []const u8 };
        var rows: std.ArrayList(Row) = .empty;
        defer rows.deinit(self.rt.allocator);
        self.lock();
        defer self.unlock();
        if (caller.parent) |parent| {
            try rows.append(self.rt.allocator, .{ .id = "parent", .session_id = parent.id, .relationship = "parent" });
        }
        for (self.tasks.items) |t| {
            const rel = relationship(caller, t) orelse continue;
            try rows.append(self.rt.allocator, .{ .id = t.id, .session_id = t.child.?.id, .relationship = rel });
        }
        return std.json.Stringify.valueAlloc(self.rt.allocator, rows.items, .{});
    }

    fn messageTargetLocked(self: *RlmScheduler, caller: *Session, id: []const u8) !*Task {
        const parent = std.mem.eql(u8, id, "parent");
        for (self.tasks.items) |t| {
            const child = t.child orelse continue;
            if (parent) {
                if (caller.parent == child) return t;
            } else if (std.mem.eql(u8, id, t.id) and relationship(caller, t) != null) return t;
        }
        return error.UnknownTask;
    }

    pub fn send(self: *RlmScheduler, caller: *Session, id: []const u8, message: []const u8) ![]u8 {
        if (std.mem.trim(u8, message, " \r\n\t").len == 0) return error.EmptyMessage;
        const a = self.rt.allocator;
        self.lock();
        // Notify observers only after committing the queue and releasing the lock.
        var changed: ?*Session = null;
        defer {
            self.unlock();
            if (changed) |owner| self.emitUpdates(owner);
        }
        if (caller.isCancelled()) return error.Interrupted;
        if (std.mem.eql(u8, id, "parent")) {
            const parent = caller.parent orelse return error.UnknownTask;
            if (parent.parent == null) {
                const receipt = try std.json.Stringify.valueAlloc(a, .{ .delivery = "inbox", .session_id = parent.id }, .{});
                errdefer a.free(receipt);
                const copy = try a.dupe(u8, message);
                errdefer a.free(copy);
                try self.inbox.append(a, .{ .recipient = parent, .sender = caller, .message = copy });
                parent.queueNotice("A subagent sent you a message. Use await rlm.inbox() to read pending messages.");
                return receipt;
            }
        }
        const t = try self.messageTargetLocked(caller, id);
        if (t.status == .killed or t.status == .failed) return error.TaskClosed;
        const receipt = try std.json.Stringify.valueAlloc(a, .{ .delivery = "queued", .session_id = t.child.?.id }, .{});
        errdefer a.free(receipt);
        const prompt = try std.fmt.allocPrint(a, "[Agent message from {s}]\n{s}", .{ caller.id, message });
        errdefer a.free(prompt);
        if (t.status == .done) {
            try self.rt.tasks.spawn(runSubagent, .{ self, t, @as(?[]u8, prompt) });
            t.status = .queued;
            t.started_ms = self.rt.nowMs();
            t.finished_ms = null;
            t.terminal.store(0, .release);
            a.free(t.result);
            t.result = &.{};
            if (t.evidence) |ev| a.free(ev.json);
            t.evidence = null;
            self.recordStateLocked(t);
            changed = t.owner;
        } else {
            try t.followups.append(a, prompt);
        }
        return receipt;
    }

    pub fn readInbox(self: *RlmScheduler, caller: *Session) ![]u8 {
        const a = self.rt.allocator;
        self.lock();
        defer self.unlock();
        const Row = struct { sender_session_id: []const u8, message: []const u8 };
        var rows: std.ArrayList(Row) = .empty;
        defer rows.deinit(a);
        for (self.inbox.items) |entry| {
            if (entry.recipient == caller) try rows.append(a, .{ .sender_session_id = entry.sender.id, .message = entry.message });
        }
        const json = try std.json.Stringify.valueAlloc(a, rows.items, .{});
        var kept: usize = 0;
        for (self.inbox.items) |entry| {
            if (entry.recipient == caller) {
                a.free(entry.message);
            } else {
                self.inbox.items[kept] = entry;
                kept += 1;
            }
        }
        self.inbox.shrinkRetainingCapacity(kept);
        return json;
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

    pub fn collect(self: *RlmScheduler, owner: *Session, ids: ?[]const std.json.Value, timeout_ms: i64, token: *shell.CancelToken) ![]u8 {
        if (timeout_ms < 0) return error.InvalidTimeout;
        const io = self.rt.io;
        const a = self.rt.allocator;
        const deadline = std.Io.Clock.awake.now(io).addDuration(.fromMilliseconds(timeout_ms));
        var selected: std.ArrayList(*Task) = .empty;
        defer selected.deinit(a);
        self.lock();
        defer self.unlock();
        if (ids) |values| {
            for (values) |value| {
                if (value != .string) return error.InvalidTaskId;
                const t = try self.directChildLocked(owner, value.string);
                if (std.mem.indexOfScalar(*Task, selected.items, t) == null) try selected.append(a, t);
            }
        } else {
            for (self.tasks.items) |t| {
                if (t.owner == owner and t.kind == .subagent) try selected.append(a, t);
            }
        }

        while (timeout_ms > 0) {
            if (owner.isCancelled() or token.isCancelled()) return error.Interrupted;
            // A sibling can wake a previously completed child while we wait for
            // another. Test the whole selection under the snapshot lock.
            const active = for (selected.items) |t| {
                if (t.status.active()) break t;
            } else break;
            const remaining = std.Io.Clock.awake.now(io).durationTo(deadline);
            if (remaining.nanoseconds <= 0) break;
            const slice = @min(remaining.nanoseconds, 25 * std.time.ns_per_ms);
            self.unlock();
            const waited = io.futexWaitTimeout(u32, &active.terminal.raw, 0, .{ .duration = .{ .clock = .awake, .raw = .fromNanoseconds(slice) } });
            self.lock();
            waited catch return error.Interrupted;
        }

        if (owner.isCancelled() or token.isCancelled()) return error.Interrupted;
        var aw: std.Io.Writer.Allocating = .init(a);
        errdefer aw.deinit();
        try aw.writer.writeByte('[');
        for (selected.items, 0..) |t, i| {
            if (i > 0) try aw.writer.writeByte(',');
            const obj = try self.taskJsonLocked(t, true);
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
        const def = discovery.*.?.findActive(agent_name) orelse return error.UnknownSubagent;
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
        var settings = try self.rt.llmSnapshot();
        defer settings.deinit(self.rt.allocator);
        const explicit_model = if (model_opt) |m| blk: {
            const tr = std.mem.trim(u8, m, " \r\n\t");
            break :blk if (tr.len > 0) tr else null;
        } else null;
        const resolved_model: ?[]const u8 = explicit_model orelse if (settings.subagent_model.len > 0) settings.subagent_model else null;

        const t = try self.newTask(owner, .subagent, "rlm", name_opt, task_desc, background, args);
        {
            errdefer t.deinit(self.rt.allocator);
            if (factory_context) |ctx| {
                if (ctx != .object) return error.ExpectedFactoryContext;
                t.factory_context = try std.json.Stringify.valueAlloc(self.rt.allocator, ctx, .{});
            }
            t.child = try self.rt.sessions.createChild(owner, t.name);
            try self.setChildNote(t, extra_note);
            if (resolved_model) |m| try t.child.?.setModelOverride(m);
            try self.register(t);
        }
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
        return self.wait(owner, t.id);
    }

    fn runSubagent(self: *RlmScheduler, t: *Task, first_followup: ?[]u8) void {
        const child = t.child.?;
        const a = self.rt.allocator;
        var followup = first_followup;
        defer if (followup) |text| a.free(text);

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
        while (true) {
            child.setLastText("");
            const outcome: loop.TurnOutcome = if (child.isCancelled()) .interrupted else loop.runTurnBody(child, followup orelse t.cmd);
            if (followup) |text| a.free(text);
            followup = null;
            // Child transcripts are retained. As before, idle children do not
            // retain a Python process or its local variables.
            child.kernel.stop();
            self.lock();
            if (outcome == .completed and t.canFinish() and t.followups.items.len != 0) {
                followup = t.followups.orderedRemove(0);
                self.unlock();
                continue;
            }
            if (outcome == .completed and t.canFinish() and subagent_stop_blocks < 3) {
                self.unlock();
                const stop_reason = self.runSubagentStopHook(child, t.owner.id, t.name, subagent_stop_blocks > 0);
                self.lock();
                if (stop_reason) |reason| {
                    defer a.free(reason);
                    if (t.canFinish()) {
                        subagent_stop_blocks += 1;
                        followup = std.fmt.allocPrint(a, "Blocked by SubagentStop hook: {s}", .{reason}) catch null;
                        if (followup != null) {
                            self.unlock();
                            continue;
                        }
                    }
                } else if (t.canFinish() and t.followups.items.len != 0) {
                    followup = t.followups.orderedRemove(0);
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
                    if (t.canFinish() and t.followups.items.len == 0) {
                        t.evidence = evidence;
                    } else {
                        if (evidence) |ev| a.free(ev.json);
                        if (t.canFinish()) {
                            followup = t.followups.orderedRemove(0);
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
    pub fn gather(self: *RlmScheduler, owner: *Session, items: []const std.json.Value) ![]u8 {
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
                    frames.getStringField(o, "task") orelse return error.MissingTask,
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
            const res = try self.wait(owner, id);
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

    // A parent blocked in gather/wait must leave room for queued descendants.
    // Concurrent waits from the same Python kernel share one execution slot.
    fn yieldSlotLocked(self: *RlmScheduler, owner: *Session) ?*Task {
        if (owner.parent == null) return null;
        for (self.tasks.items) |t| {
            if (t.child == owner and t.status == .running) {
                self.releaseSlotLocked(t);
                return t;
            }
        }
        return null;
    }

    fn resumeSlotLocked(self: *RlmScheduler, t: *Task) void {
        while (!t.slot_held and t.status == .running and !t.child.?.isCancelled()) {
            if (self.running_subagents < MAX_PARALLEL_SUBAGENTS) {
                self.running_subagents += 1;
                t.slot_held = true;
                return;
            }
            self.cond.waitUncancelable(self.rt.io, &self.mutex);
        }
    }

    /// Blocks until a task finishes (or the caller is interrupted) and
    /// returns its result JSON.
    pub fn wait(self: *RlmScheduler, owner: *Session, id: []const u8) ![]u8 {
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
            if (owner.isCancelled()) return error.Interrupted;
            self.cond.waitUncancelable(self.rt.io, &self.mutex);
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

    fn signalTerminal(self: *RlmScheduler, t: *Task) void {
        t.terminal.store(1, .release);
        self.rt.io.futexWake(u32, &t.terminal.raw, std.math.maxInt(u32));
    }

    /// Consumes the scheduler lock, then publishes the terminal update.
    fn completeLocked(self: *RlmScheduler, t: *Task, status: TaskStatus, result: []const u8) void {
        const a = self.rt.allocator;
        const dup = a.dupe(u8, result) catch null;
        for (t.followups.items) |prompt| a.free(prompt);
        t.followups.clearRetainingCapacity();
        // A user kill wins over whatever the task reports afterwards.
        const final = if (t.status == .killed) TaskStatus.killed else status;
        t.status = final;
        t.scope_held = false;
        self.signalTerminal(t);
        t.finished_ms = self.rt.nowMs();
        if (dup) |d| {
            a.free(t.result);
            t.result = d;
        }
        t.pgid = 0;
        self.cond.broadcast(self.rt.io);
        self.recordStateLocked(t);
        const done_json = if (t.background) self.taskJsonLocked(t, false) catch null else null;
        self.unlock();

        self.emitUpdates(t.owner);
        if (done_json) |j| {
            defer a.free(j);
            t.owner.root().emitJson(.@"bg.task_done", j, false);
        }
    }

    pub fn killTask(self: *RlmScheduler, root: *Session, id: []const u8) bool {
        self.lock();
        const t = self.findLocked(root, id) orelse {
            self.unlock();
            return false;
        };
        if (!t.status.active()) {
            self.unlock();
            return false;
        }
        const was_queued = t.status == .queued;
        t.status = .killed;
        self.recordStateLocked(t);
        self.signalTerminal(t);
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

    /// Whether a task of `root`'s session tree is still queued or running.
    pub fn hasActive(self: *RlmScheduler, root: *Session) bool {
        self.lock();
        defer self.unlock();
        for (self.tasks.items) |t| {
            if (t.owner.root() == root and t.status.active()) return true;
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
            self.signalTerminal(t);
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
        try o.int("elapsed_ms", @max(end - t.started_ms, 0));
        if (t.child) |c| {
            try o.str("session_id", c.id);
            try o.int("tokens", @intCast(c.totalTokens()));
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
        } else if (full) t.result else t.result[0..@min(t.result.len, 240)];
        try o.str(if (t.kind == .subagent) "result" else "output", shown);
        try o.str("summary", t.result[0..@min(t.result.len, 240)]);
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
            if (t.owner.root() != root or !t.background) continue;
            if (!first) try aw.writer.writeByte(',');
            first = false;
            var o = try frames.JsonObject.init(a);
            defer o.deinit();
            try o.str("id", t.id);
            try o.str("kind", @tagName(t.kind));
            try o.str("name", t.name);
            try o.str("cmd", t.cmd);
            try o.str("status", t.status.toString());
            try o.int("elapsed_ms", @max((t.finished_ms orelse self.rt.nowMs()) - t.started_ms, 0));
            try o.str("summary", t.result[0..@min(t.result.len, 240)]);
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
        const tokens = child.totalTokens();
        const model_override = child.modelOverrideDup(a) catch null;
        defer if (model_override) |m| a.free(m);
        var dur_buf: [32]u8 = undefined;
        var tok_buf: [32]u8 = undefined;
        const node = history.TreeNode{
            .id = t.id,
            .session_id = child.id,
            .parent_session_id = t.owner.id,
            .name = t.name,
            .task = t.cmd,
            .status = t.status.toString(),
            .updated_at_ms = t.finished_ms orelse t.started_ms,
            .duration = try std.fmt.bufPrint(&dur_buf, "{d}.{d}s", .{ @divTrunc(elapsed, 1000), @divTrunc(@mod(elapsed, 1000), 100) }),
            .tokens = try std.fmt.bufPrint(&tok_buf, "{d}.{d}k", .{ tokens / 1000, (tokens % 1000) / 100 }),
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
        root.archived_nodes_json = try std.json.Stringify.valueAlloc(self.rt.allocator, nodes, .{ .emit_null_optional_fields = false });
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
                if (task.owner.root() != root) continue;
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
            for (try history.loadNodes(self.rt, id, arena)) |node| {
                try rows.append(arena, .{ .session_id = node.session_id, .parent_session_id = node.parent_session_id, .name = node.name, .status = node.status, .model = node.model, .updated_at_ms = node.updated_at_ms });
            }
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
            if (t.kind != .subagent or t.owner.root() != root) continue;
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
    try std.testing.expectError(error.CannotWaitOnConflictingSibling, scheduler.wait(child, sibling.id));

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
    const result = try scheduler.wait(root, task.id);
    defer a.free(result);
    var token: shell.CancelToken = .{};
    const collected = try scheduler.collect(root, &.{.{ .string = task.id }}, 0, &token);
    defer a.free(collected);
    try std.testing.expectEqualStrings(result, collected[1 .. collected.len - 1]);
    const row = (try std.json.parseFromSliceLeaky(std.json.Value, mem, result, .{})).object;
    try std.testing.expect(!row.get("ok").?.bool and !row.get("accepted").?.bool);
    try std.testing.expectEqual(7, row.get("verification").?.object.get("exit_code").?.integer);
    scheduler.complete(sibling, .done, "");
}
