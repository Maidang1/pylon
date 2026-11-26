const std = @import("std");
const frames = @import("../protocol/frames.zig");
const llm = @import("../llm/responses.zig");
const policy_mod = @import("../policy/policy.zig");
const store_mod = @import("store.zig");
const Runtime = @import("../runtime.zig").Runtime;
const PtcBridge = @import("../ptc/bridge.zig").PtcBridge;
const shell = @import("../ptc/shell.zig");
const RefineProposal = @import("../harness/harness.zig").RefineProposal;

const Allocator = std.mem.Allocator;
const Policy = policy_mod.Policy;

pub const Approval = struct {
    id: []u8,
    origin: *Session,
    effect: policy_mod.Effect,
    inside: bool,
    command: []u8,
    /// Payload of the `approval.request` frame, re-sent to clients that attach later.
    request_json: []u8,
    decision: ?frames.ApprovalDecision = null,
    feedback: ?[]u8 = null,

    fn deinit(self: *Approval, allocator: Allocator) void {
        allocator.free(self.id);
        allocator.free(self.command);
        allocator.free(self.request_json);
        if (self.feedback) |f| allocator.free(f);
        self.* = undefined;
    }
};

pub const ApprovalRequest = struct {
    effect: policy_mod.Effect,
    inside: bool,
    kind: []const u8,
    path: []const u8 = "",
    diff: []const u8 = "",
    command: []const u8 = "",
};

pub const Gate = union(enum) {
    allowed,
    /// Owned message describing the rejection (includes user feedback).
    rejected: []u8,
};

/// One conversation: model history, Python kernel, permission state and the
/// ordered event stream clients subscribe to. Subagents are child sessions
/// that share their root's policy and approval queue.
pub const Session = struct {
    rt: *Runtime,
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

    /// Guards the fields below.
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    history: std.ArrayList([]u8) = .empty,
    history_bytes: usize = 0,
    busy: bool = false,
    approvals: std.ArrayList(Approval) = .empty,
    proposals: std.ArrayList(RefineProposal) = .empty,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    last_text: []u8,
    next_approval: u64 = 1,
    next_shell_exec: u64 = 1,

    /// Serializes seq assignment, log writes and publishing, so every client
    /// observes events in seq order and replay+subscribe can be made atomic.
    file_mutex: std.Io.Mutex = .init,
    seq: u64 = 0,
    event_count: u64 = 0,

    pub const Init = struct {
        id: []const u8,
        title: []const u8,
        parent: ?*Session = null,
        mode: frames.PermissionMode = .ask,
        created_at_ms: i64,
    };

    fn alloc(rt: *Runtime, opts: Init) !*Session {
        const allocator = rt.allocator;
        const self = try allocator.create(Session);
        errdefer allocator.destroy(self);
        const id = try allocator.dupe(u8, opts.id);
        errdefer allocator.free(id);
        const title = try allocator.dupe(u8, opts.title);
        errdefer allocator.free(title);
        self.* = .{
            .rt = rt,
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
        };
        self.kernel = PtcBridge.init(self);
        return self;
    }

    /// Creates a brand-new session on disk.
    pub fn create(rt: *Runtime, opts: Init) !*Session {
        const self = try alloc(rt, opts);
        errdefer self.destroy();
        var meta = self.metaView(opts.created_at_ms);
        try rt.store.createSession(&meta);
        return self;
    }

    /// Reopens a persisted session: restores history and the seq counter.
    pub fn load(rt: *Runtime, meta: *const store_mod.SessionMeta, parent: ?*Session) !*Session {
        const self = try alloc(rt, .{
            .id = meta.id,
            .title = meta.title,
            .parent = parent,
            .mode = meta.mode,
            .created_at_ms = meta.created_at_ms,
        });
        errdefer self.destroy();
        self.history = try rt.store.loadLines(meta.id, .history);
        for (self.history.items) |h| self.history_bytes += h.len;
        self.seq = rt.store.lastSeq(meta.id);
        self.event_count = meta.event_count;
        return self;
    }

    /// Frees the session. The kernel must already be stopped.
    pub fn destroy(self: *Session) void {
        const a = self.allocator;
        self.kernel.deinit();
        for (self.history.items) |h| a.free(h);
        self.history.deinit(a);
        for (self.approvals.items) |*ap| ap.deinit(a);
        self.approvals.deinit(a);
        for (self.proposals.items) |*p| p.deinit(a);
        self.proposals.deinit(a);
        self.policy_storage.deinit();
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

    fn metaView(self: *Session, updated_at_ms: i64) store_mod.SessionMeta {
        return .{
            .id = self.id,
            .title = self.title,
            .workspace = @constCast(self.rt.paths.workspace),
            .parent_id = if (self.parent) |p| p.id else null,
            .mode = self.policy().getMode(),
            .event_count = self.event_count,
            .created_at_ms = self.created_at_ms,
            .updated_at_ms = updated_at_ms,
        };
    }

    pub fn saveMeta(self: *Session) void {
        self.file_mutex.lockUncancelable(self.rt.io);
        defer self.file_mutex.unlock(self.rt.io);
        var meta = self.metaView(self.rt.nowMs());
        self.rt.store.writeMeta(&meta) catch |err| std.log.warn("meta write failed for {s}: {s}", .{ self.id, @errorName(err) });
    }

    // ---------------------------------------------------------------- events

    /// Assigns the next seq, optionally appends to events.jsonl, and publishes
    /// to subscribed clients. Child sessions also forward a one-line summary
    /// of notable events to their parent as `rlm.child_event`.
    pub fn emit(self: *Session, event_type: []const u8, payload_json: []const u8, persist: bool) void {
        {
            self.file_mutex.lockUncancelable(self.rt.io);
            defer self.file_mutex.unlock(self.rt.io);
            self.seq += 1;
            const frame = frames.formatEnvelope(self.allocator, event_type, self.id, self.seq, payload_json) catch return;
            defer self.allocator.free(frame);
            if (persist) {
                if (self.rt.store.append(self.id, .events, frame)) {
                    self.event_count += 1;
                } else |err| std.log.warn("event append failed for {s}: {s}", .{ self.id, @errorName(err) });
            }
            self.rt.publish(self.id, frame);
        }
        if (self.parent) |p| self.forwardToParent(p, event_type, payload_json);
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

    /// Appends one Responses API input item (owned copy) and persists it.
    pub fn appendHistory(self: *Session, item_json: []const u8) !void {
        const dup = try self.allocator.dupe(u8, item_json);
        errdefer self.allocator.free(dup);
        {
            self.mutex.lockUncancelable(self.rt.io);
            defer self.mutex.unlock(self.rt.io);
            try self.history.append(self.allocator, dup);
            self.history_bytes += dup.len;
        }
        self.file_mutex.lockUncancelable(self.rt.io);
        defer self.file_mutex.unlock(self.rt.io);
        self.rt.store.append(self.id, .history, dup) catch |err|
            std.log.warn("history append failed for {s}: {s}", .{ self.id, @errorName(err) });
    }

    /// Replaces the whole history (compaction / clear). Caller holds the turn.
    pub fn replaceHistory(self: *Session, items: []const []const u8) !void {
        var fresh: std.ArrayList([]u8) = .empty;
        errdefer {
            for (fresh.items) |h| self.allocator.free(h);
            fresh.deinit(self.allocator);
        }
        var bytes: usize = 0;
        for (items) |it| {
            try fresh.append(self.allocator, try self.allocator.dupe(u8, it));
            bytes += it.len;
        }
        {
            self.file_mutex.lockUncancelable(self.rt.io);
            defer self.file_mutex.unlock(self.rt.io);
            try self.rt.store.rewrite(self.id, .history, items);
        }
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        for (self.history.items) |h| self.allocator.free(h);
        self.history.deinit(self.allocator);
        self.history = fresh;
        self.history_bytes = bytes;
    }

    /// History items for an LLM request. Valid while the caller holds the turn
    /// (only the turn owner mutates history).
    pub fn historyItems(self: *Session) []const []const u8 {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        return self.history.items;
    }

    pub fn historyBytes(self: *Session) usize {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        return self.history_bytes;
    }

    /// Truncates the UI log and the model history. Python variables survive.
    pub fn clear(self: *Session) !void {
        try self.replaceHistory(&.{});
        self.file_mutex.lockUncancelable(self.rt.io);
        defer self.file_mutex.unlock(self.rt.io);
        try self.rt.store.rewrite(self.id, .events, &.{});
        self.event_count = 0;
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

    pub fn addUsage(self: *Session, input: u64, output: u64) void {
        self.mutex.lockUncancelable(self.rt.io);
        defer self.mutex.unlock(self.rt.io);
        self.input_tokens += input;
        self.output_tokens += output;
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
        self.saveMeta();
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
        const r = self.root();
        r.mutex.lockUncancelable(self.rt.io);
        r.cond.broadcast(self.rt.io);
        r.mutex.unlock(self.rt.io);
        self.rt.sessions.interruptChildren(self);
        self.rt.scheduler.notify();
    }

    // ------------------------------------------------------------- approvals

    /// Policy gate for a side effect. Blocks while the user decides (the
    /// request is shown to clients attached to the root session).
    pub fn requestApproval(self: *Session, req: ApprovalRequest) !Gate {
        const pol = self.policy();
        switch (pol.check(req.effect, req.inside, req.command)) {
            .allow => return .allowed,
            .deny => return .{ .rejected = try std.fmt.allocPrint(self.allocator, "Blocked by permission mode '{s}' ({s} is not allowed)", .{ pol.getMode().toString(), req.kind }) },
            .ask => {},
        }
        if (self.isCancelled()) return error.Interrupted;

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
        const request_json = try o.finish();
        errdefer if (!transferred) self.allocator.free(request_json);
        const command = try self.allocator.dupe(u8, req.command);
        errdefer if (!transferred) self.allocator.free(command);

        {
            r.mutex.lockUncancelable(self.rt.io);
            defer r.mutex.unlock(self.rt.io);
            try r.approvals.append(self.allocator, .{
                .id = id,
                .origin = self,
                .effect = req.effect,
                .inside = req.inside,
                .command = command,
                .request_json = request_json,
            });
            transferred = true;
        }
        return self.awaitDecision(r, id, request_json);
    }

    fn awaitDecision(self: *Session, r: *Session, id: []const u8, request_json: []const u8) !Gate {
        r.emit("approval.request", request_json, false);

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
            if (self.isCancelled()) {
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
        r.mutex.lockUncancelable(self.rt.io);
        defer r.mutex.unlock(self.rt.io);
        for (r.approvals.items) |*a| {
            if (!std.mem.eql(u8, a.id, call_id) or a.decision != null) continue;
            a.decision = decision;
            if (feedback) |fb| a.feedback = self.allocator.dupe(u8, fb) catch null;
            if (decision == .always) r.policy_storage.remember(a.effect, a.inside, a.command);
            r.cond.broadcast(self.rt.io);
            self.emitResolved(r, call_id, switch (decision) {
                .allow => "allow",
                .always => "always",
                .reject => "reject",
            });
            return true;
        }
        return false;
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
