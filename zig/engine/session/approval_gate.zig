const std = @import("std");
const frames = @import("../../core/protocol/frames.zig");
const policy_mod = @import("../policy/policy.zig");
const approval_wire = @import("../../core/protocol/approval.zig");
const journal_mod = @import("journal.zig");
const Allocator = std.mem.Allocator;
const Session = @import("session.zig").Session;
const process = @import("../../core/process.zig");

pub const Approval = struct {
    kind: []u8,
    id: []u8,
    origin: *Session,
    effect: policy_mod.Effect,
    inside: bool,
    protected: bool = false,
    cwd: []u8,
    path: []u8,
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
        allocator.free(self.path);
        allocator.free(self.command);
        allocator.free(self.mcp_server);
        allocator.free(self.mcp_tool);
        allocator.free(self.request_json);
        allocator.free(self.kind);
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
    token: ?*process.CancelToken = null,
};

pub const Gate = union(enum) {
    allowed,
    /// Owned message describing the rejection (includes user feedback).
    rejected: []u8,
};

pub const ApprovalGate = struct {
    root_session: *Session,
    policy: policy_mod.Policy,
    pending: std.ArrayList(Approval) = .empty,
    next_approval: u64 = 1,

    pub fn init(root_session: *Session, a: Allocator, io: std.Io, mode: frames.PermissionMode) ApprovalGate {
        return .{ .root_session = root_session, .policy = policy_mod.Policy.init(a, io, mode) };
    }

    pub fn deinit(self: *ApprovalGate) void {
        const a = self.root_session.allocator;
        for (self.pending.items) |*approval| approval.deinit(a);
        self.pending.deinit(a);
        self.policy.deinit();
    }

    /// Records a permission-mode change (root sessions only).
    pub fn setMode(self: *ApprovalGate, mode: frames.PermissionMode) void {
        const r = self.root_session;
        {
            r.mutex.lockUncancelable(r.rt.io);
            defer r.mutex.unlock(r.rt.io);
            if (self.policy.getMode() == mode) return;
            r.discardAutoRefineLocked();
            self.policy.setMode(mode);
            for (self.pending.items) |*pending| {
                if (pending.decision != null) continue;
                pending.decision = .reject;
                pending.feedback = r.allocator.dupe(u8, "Permission mode changed; request approval under the new mode.") catch null;
                recordDecision(r, .{ .session_id = pending.origin.id, .call_id = pending.id, .kind = pending.kind, .command = pending.command, .path = pending.path, .decision = "cancelled", .source = .cancelled });
            }
            r.cond.broadcast(r.rt.io);
            // Append under the same lock that serialized the in-memory mode
            // change: concurrent connections must not persist in reverse order.
            persistModeChangeLocked(r, mode);
        }
        r.updateIndex();
    }

    /// Caller holds `r.mutex` (or the session is single-connection startup).
    fn persistModeChangeLocked(r: *Session, mode: frames.PermissionMode) void {
        var o = frames.JsonObject.init(r.allocator) catch return;
        defer o.deinit();
        o.str("mode", mode.toString()) catch return;
        const extra = o.finish() catch return;
        defer r.allocator.free(extra);
        _ = r.appendEntry(.{ .kind = .session_info }, extra, .leaf) catch |err|
            std.log.warn("session_info append failed for {s}: {s}", .{ r.id, @errorName(err) });
    }

    /// Policy gate for a side effect. Blocks while the user decides (the
    /// request is shown to clients attached to the root session).
    pub fn requestApproval(self: *ApprovalGate, origin: *Session, req: ApprovalRequest) !Gate {
        const pol = &self.policy;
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
                    return .{ .rejected = try origin.allocator.dupe(u8, "Plan mode only allows read-only MCP tools") };
                }
                return .{ .rejected = try std.fmt.allocPrint(origin.allocator, "Blocked by permission mode '{s}' ({s}{s} is not allowed)", .{ pol.getMode().toString(), req.kind, if (req.escalate) " outside the sandbox" else "" }) };
            },
            .review => if (try self.reviewAction(origin, req)) |gate| {
                if (gate == .allowed and pol.getMode() != requested_mode) {
                    return .{ .rejected = try origin.allocator.dupe(u8, "Permission mode changed during review; request approval under the new mode.") };
                }
                recordDecision(self.root_session, .{ .session_id = origin.id, .call_id = null, .kind = req.kind, .command = req.command, .path = req.path, .decision = if (gate == .allowed) "allow" else "reject", .source = .reviewer });
                return gate;
            },
            .ask => {},
        }
        if (origin.isCancelled() or callCancelled(req.token)) return error.Interrupted;

        const r = self.root_session;
        r.mutex.lockUncancelable(origin.rt.io);
        const n = self.next_approval;
        self.next_approval += 1;
        r.mutex.unlock(origin.rt.io);
        // Ownership moves to self.pending once appended (`transferred`).
        var transferred = false;
        const id = try std.fmt.allocPrint(origin.allocator, "{s}:ap{d}", .{ origin.id, n });
        errdefer if (!transferred) origin.allocator.free(id);

        const review_fallback = requested_mode == .auto;
        const payload = approval_wire.Request{
            .call_id = id,
            .session_id = origin.id,
            .kind = req.kind,
            .path = req.path,
            .diff = req.diff,
            .command = req.command,
            .outside_workspace = !req.inside,
            .escalate = req.escalate,
            .review_fallback = review_fallback,
            .justification = req.justification,
            .mcp_server = if (req.effect == .mcp) req.mcp_server else null,
            .mcp_tool = if (req.effect == .mcp) req.mcp_tool else null,
            .description = if (req.effect == .mcp) req.mcp_description else null,
        };
        const request_json = try frames.encodePayload(origin.allocator, payload);
        errdefer if (!transferred) origin.allocator.free(request_json);
        const kind = try origin.allocator.dupe(u8, req.kind);
        errdefer if (!transferred) origin.allocator.free(kind);
        const cwd = try origin.allocator.dupe(u8, req.cwd);
        errdefer if (!transferred) origin.allocator.free(cwd);
        const path = try origin.allocator.dupe(u8, req.path);
        errdefer if (!transferred) origin.allocator.free(path);
        const command = try origin.allocator.dupe(u8, req.command);
        errdefer if (!transferred) origin.allocator.free(command);
        const mcp_server = try origin.allocator.dupe(u8, req.mcp_server);
        errdefer if (!transferred) origin.allocator.free(mcp_server);
        const mcp_tool = try origin.allocator.dupe(u8, req.mcp_tool);
        errdefer if (!transferred) origin.allocator.free(mcp_tool);

        {
            r.mutex.lockUncancelable(origin.rt.io);
            defer r.mutex.unlock(origin.rt.io);
            if (pol.getMode() != requested_mode) return error.PermissionModeChanged;
            try self.pending.append(origin.allocator, .{
                .id = id,
                .origin = origin,
                .kind = kind,
                .effect = req.effect,
                .inside = req.inside,
                .protected = req.protected,
                .cwd = cwd,
                .path = path,
                .command = command,
                .mcp_server = mcp_server,
                .mcp_tool = mcp_tool,
                .request_json = request_json,
                .review_fallback = review_fallback,
            });
            transferred = true;
            r.emitJson(.@"approval.request", request_json, false);
        }
        origin.fireNotificationHook("approval_prompt", req.kind);
        return self.awaitDecision(origin, id, req.token);
    }

    /// Auto mode: lets the reviewer model decide in place of the user.
    /// Returns null when the reviewer is unavailable, so the user decides.
    fn reviewAction(self: *ApprovalGate, origin: *Session, req: ApprovalRequest) !?Gate {
        const pol = &self.policy;
        var result = try origin.rt.services.reviewAction(origin, .{
            .kind = req.kind,
            .path = req.path,
            .diff = req.diff,
            .command = req.command,
            .justification = req.justification,
            .description = req.mcp_description,
            .protected = req.protected,
        });
        defer result.deinit(origin.allocator);
        switch (result) {
            .allow => {
                pol.recordReview(true);
                return .allowed;
            },
            .block => |reason| {
                pol.recordReview(false);
                const ui = try std.fmt.allocPrint(origin.allocator, "Auto mode blocked {s}: {s}", .{ describe(req.kind, req.protected), reason });
                defer origin.allocator.free(ui);
                self.root_session.emitEvent(.{ .@"system.notice" = .{ .text = ui } }, true);
                return .{ .rejected = try std.fmt.allocPrint(origin.allocator, "Blocked by the auto-mode safety reviewer: {s}. Do not try to reach the same outcome through a workaround or indirect execution. Take a safer approach, or ask the user if this step is really needed.", .{reason}) };
            },
            .unavailable => |why| {
                const ui = try std.fmt.allocPrint(origin.allocator, "Auto-mode reviewer unavailable ({s}); asking you instead.", .{why});
                defer origin.allocator.free(ui);
                self.root_session.emitEvent(.{ .@"system.notice" = .{ .text = ui } }, true);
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

    fn callCancelled(token: ?*process.CancelToken) bool {
        return if (token) |t| t.isCancelled() else false;
    }

    /// Wakes approval waiters of this session tree so they re-check cancellation.
    pub fn wakeApprovals(self: *ApprovalGate) void {
        const r = self.root_session;
        r.mutex.lockUncancelable(r.rt.io);
        r.cond.broadcast(r.rt.io);
        r.mutex.unlock(r.rt.io);
    }

    fn awaitDecision(self: *ApprovalGate, origin: *Session, id: []const u8, token: ?*process.CancelToken) !Gate {
        const r = self.root_session;
        r.mutex.lockUncancelable(origin.rt.io);
        defer r.mutex.unlock(origin.rt.io);
        while (true) {
            const idx = for (self.pending.items, 0..) |a, i| {
                if (a.origin == origin and a.id.ptr == id.ptr) break i;
            } else return error.Interrupted;
            const a = &self.pending.items[idx];
            if (a.decision) |dec| {
                var taken = self.pending.orderedRemove(idx);
                defer taken.deinit(origin.allocator);
                if (dec != .reject) return .allowed;
                const fb = taken.feedback orelse "no reason given";
                return .{ .rejected = try std.fmt.allocPrint(origin.allocator, "Rejected by user: {s}", .{fb}) };
            }
            if (origin.isCancelled() or callCancelled(token)) {
                var taken = self.pending.orderedRemove(idx);
                defer taken.deinit(origin.allocator);
                recordDecision(r, .{ .session_id = origin.id, .call_id = taken.id, .kind = taken.kind, .command = taken.command, .path = taken.path, .decision = "cancelled", .source = .cancelled });
                return error.Interrupted;
            }
            r.cond.waitUncancelable(origin.rt.io, &r.mutex);
        }
    }

    fn recordDecision(r: *Session, info: approval_wire.Decision) void {
        var payload = info;
        payload.command = journal_mod.utf8Prefix(payload.command, 1024);
        if (payload.path) |path| {
            if (path.len == 0) payload.path = null;
        }
        const json = frames.encodePayload(r.allocator, payload) catch return;
        defer r.allocator.free(json);
        r.emitJson(.@"approval.resolved", json, true);
    }

    /// Resolves an approval of this session tree (call on the root).
    pub fn resolveApproval(self: *ApprovalGate, call_id: []const u8, decision: frames.ApprovalDecision, feedback: ?[]const u8) bool {
        const r = self.root_session;
        var upgraded = false;
        var found = false;
        {
            r.mutex.lockUncancelable(r.rt.io);
            defer r.mutex.unlock(r.rt.io);
            for (self.pending.items) |*a| {
                if (!std.mem.eql(u8, a.id, call_id) or a.decision != null) continue;
                found = true;
                a.decision = decision;
                if (feedback) |fb| a.feedback = r.allocator.dupe(u8, fb) catch null;
                if (decision == .always) {
                    if (a.effect == .write and a.inside and !a.protected and self.policy.getMode() == .ask) {
                        self.policy.setMode(.auto_edit);
                        upgraded = true;
                    } else if (a.effect == .mcp) {
                        self.policy.rememberMcp(a.mcp_server, a.mcp_tool);
                    } else {
                        self.policy.remember(a.effect, a.inside, a.cwd, a.command);
                    }
                }
                if (a.review_fallback) self.policy.recordReview(decision != .reject);
                r.cond.broadcast(r.rt.io);
                recordDecision(r, .{ .session_id = a.origin.id, .call_id = call_id, .kind = a.kind, .command = a.command, .path = a.path, .decision = @tagName(decision), .source = .user });
                break;
            }
            if (upgraded) persistModeChangeLocked(r, .auto_edit);
        }
        if (upgraded) {
            r.emitEvent(.{ .@"mode.changed" = .{ .mode = "auto_edit" } }, true);
            r.updateIndex();
        }
        return found;
    }

    /// Calls `cb` with every still-pending approval request payload.
    pub fn forEachPendingApproval(self: *ApprovalGate, ctx: anytype, comptime cb: fn (@TypeOf(ctx), []const u8) void) void {
        const r = self.root_session;
        r.mutex.lockUncancelable(r.rt.io);
        defer r.mutex.unlock(r.rt.io);
        for (self.pending.items) |a| {
            if (a.decision == null) cb(ctx, a.request_json);
        }
    }
};
