const std = @import("std");
const schedulerFor = @import("../engine/agent/rlm/runtime_scheduler.zig").forRuntime;
const server = @import("server.zig");
const wire = @import("../core/protocol/wire.zig");
const loop = @import("../engine/agent/loop.zig");
const long_tasks = @import("../engine/agent/long_tasks.zig");
const steering = @import("../engine/agent/steering.zig");

pub fn handle(self: *server.DaemonServer, conn: *server.ClientConn, comptime tag: wire.Command, p: @FieldType(wire.CommandPayload, @tagName(tag)), raw: std.json.ObjectMap) !void {
    const rt = self.rt;
    if (tag == .@"rlm.messages") {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const inbox = @import("../engine/agent/rlm/inbox.zig");
        const selectors = @import("../engine/session/selectors.zig");
        var result: inbox.Result = .{};
        if (p.target) |target| {
            const root = try selectors.resolve(a, rt, conn.workspace, target, true);
            result = try inbox.control(root, a, p);
        } else if (p.action == .clear) {
            const current = self.attachedSession(conn) orelse return error.NoSession;
            if (current.parent != null) return error.RootSessionRequired;
            result = try inbox.control(current, a, p);
        } else {
            const roots = try selectors.catalog(a, rt, conn.workspace, true);
            for (roots.keys(), roots.values()) |id, row| {
                if (row.archived) continue;
                // A root another worker serves applies the change there.
                const status = if (row.loaded) |root| try inbox.control(root, a, p) else blk: {
                    const link = rt.owner_link orelse continue;
                    const line = try std.json.Stringify.valueAlloc(a, .{ .type = "rlm.messages", .payload = .{ .action = @tagName(p.action), .target = try std.fmt.allocPrint(a, "session:{s}", .{id}) } }, .{});
                    const payload = try link.commandFn(link.ctx, a, line, "rlm.messages_result");
                    break :blk try std.json.parseFromValueLeaky(inbox.Result, a, payload, .{ .ignore_unknown_fields = true });
                };
                if (result.sessions == 0) result.paused = status.paused;
                result.sessions += 1;
            }
        }
        return self.replyTyped(conn, null, .{ .@"rlm.messages_result" = result });
    }
    if (tag == .@"rlm.send") {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const receipt = try @import("../engine/agent/rlm/messaging.zig").fromClient(arena.allocator(), rt, conn.workspace, conn.id, p.from, p.parent_session_id, p.target, p.message, if (p.delivery_mode == .steer) .steer else .follow_up);
        return self.replyTyped(conn, receipt.session_id, .{ .@"rlm.sent" = receipt });
    }
    const s = if (tag == .@"plan.implement") self.attachedSession(conn) orelse return error.NoSession else self.targetSession(conn) orelse return error.NoSession;
    switch (tag) {
        .@"plan.implement" => {
            const source = s;
            if (source.isBusy() or source.policy().getMode() != .plan) return error.NoCompletedPlan;
            const plan = p.plan;
            if (plan.len == 0) return error.NoCompletedPlan;
            const prompt = try self.allocator.print("Implement this approved plan:\n\n{s}", .{plan});
            errdefer self.allocator.free(prompt);
            const target = try rt.sessions.createRoot(conn.workspace, null, "Implement plan", .ask, false);
            // Apply the connection's launch options while the new root is idle,
            // then attach, then claim the turn slot. A failed attach must not
            // leave a turn running on an unattached session. When the new root
            // opens in another worker, the prompt follows the connection there.
            const submit = try std.json.Stringify.valueAlloc(self.allocator, .{ .type = "prompt.submit", .payload = .{ .text = prompt } }, .{});
            defer self.allocator.free(submit);
            conn.move_tail = submit;
            const attached = self.attach(conn, target);
            conn.move_tail = null;
            if (!attached) {
                self.allocator.free(prompt);
                return;
            }
            if (!target.tryBeginPrompt(true)) return error.SessionBusy;
            errdefer target.end();
            try rt.tasks.spawn(loop.runTurnThread, .{ target, prompt, null, true, null, false, null });
            return self.replyTyped(conn, target.id, .{ .@"turn.accepted" = .{} });
        },
        .@"rlm.board" => {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const snapshot = try @import("../engine/agent/rlm/board.zig").snapshot(arena.allocator(), s, p.topic);
            return self.replyTyped(conn, s.id, .{ .@"rlm.board_result" = snapshot });
        },
        .@"rlm.child_control" => {
            const scheduler = schedulerFor(rt);
            if (p.action == .cancel)
                return self.replyTyped(conn, s.id, .{ .@"rlm.child_controlled" = .{ .changed = scheduler.cancelChild(s, p.child_id) } });
            scheduler.deleteIdleChild(s, p.child_id) catch |err| switch (err) {
                error.UnknownFamilyMember, error.ChildStillRunning => return self.replyTyped(conn, s.id, .{ .@"rlm.child_controlled" = .{
                    .changed = false,
                    .reason = if (err == error.ChildStillRunning) "running" else null,
                } }),
                else => return err,
            };
            return self.replyTyped(conn, s.id, .{ .@"rlm.child_controlled" = .{ .changed = true } });
        },
        .@"rlm.depth" => {
            var global_error: ?[]const u8 = null;
            if (p.depth) |raw_depth| {
                const depth = std.math.cast(u32, raw_depth) orelse return error.RlmDepthOutOfRange;
                try s.setMaxDepth(depth);
                // Keep the journaled chat override even if the global config cannot be saved.
                if (p.global) rt.saveRlmMaxDepth(depth) catch |err| {
                    global_error = @errorName(err);
                };
            } else if (p.global) return error.MissingDepth;
            const status = s.maxDepthStatus();
            return self.replyTyped(conn, s.id, .{ .@"rlm.depth_result" = .{
                .depth = status.depth,
                .source = status.source,
                .global_saved = p.global and global_error == null,
                .global_error = global_error,
            } });
        },
        .@"prompt.queue_clear" => {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const removed = try steering.clearPending(s, arena.allocator(), p.interrupt);
            return self.replyTyped(conn, s.id, .{ .@"prompt.queue_cleared" = removed });
        },
        .@"prompt.queue_list", .@"prompt.queue_resume" => {
            if (tag == .@"prompt.queue_resume") try steering.resumeQueue(s);
            const json = (try steering.snapshot(s, false)).?;
            defer s.allocator.free(json);
            return self.reply(conn, s.id, "prompt.queue_state", json);
        },
        .@"prompt.queue_mutate" => {
            const applied = try steering.mutate(s, p);
            return self.replyTyped(conn, s.id, .{ .@"prompt.queue_result" = .{ .status = if (applied) "applied" else "rejected" } });
        },
        .@"prompt.queue", .@"prompt.steer" => {
            const delivery = try steering.receivePrompt(s, p, tag == .@"prompt.steer");
            return self.replyTyped(conn, s.id, .{ .@"prompt.received" = .{ .delivery = @tagName(delivery) } });
        },
        .@"prompt.abort_retry" => {
            return self.replyTyped(conn, s.id, .{ .@"prompt.retry_aborted" = .{ .aborted = s.turn.cancel.abortRetry() } });
        },
        .@"prompt.stop" => {
            const json = try std.json.Stringify.valueAlloc(self.allocator, try steering.stopWorker(s, p.preserve_schedules), .{});
            defer self.allocator.free(json);
            return self.reply(conn, s.id, "prompt.stopped", json);
        },
        .@"prompt.submit" => {
            const text = p.text;
            const trimmed = std.mem.trim(u8, text, " \r\n\t");
            if (p.custom_message) |row| {
                if (!p.literal or p.images != null)
                    return self.replyError(conn, s.id, "A custom turn needs literal input with attachments inside content", .{});
                if (@import("../core/custom_message.zig").invalid(row, "Invalid customMessage")) |reason|
                    return self.replyError(conn, s.id, "{s}", .{reason});
            }
            const direct_python = !p.literal and trimmed.len > 1 and trimmed[0] == '!' and p.images == null;
            var videos: usize = 0;
            if (p.images) |urls| {
                for (urls) |url| {
                    if (std.mem.startsWith(u8, url, "data:video/")) videos += 1;
                }
                if (videos > 0) {
                    var settings = try rt.providerSettings(s.launchOptions() orelse .{}, false);
                    defer settings.deinit(self.allocator);
                    if (settings.provider != .google)
                        return self.replyError(conn, s.id, "Native video requires Gemini. Use /attach-video --frames 6 FILE for this provider.", .{});
                }
            }
            if (p.autonomous) |options| {
                if (direct_python or s.parent != null or p.gate != null)
                    return self.replyError(conn, s.id, "Autonomous mode needs a root model prompt. Use --autonomous-gate for its checks.", .{});
                if (options.gates.len > 0 and s.policy().getMode() == .plan)
                    return self.replyError(conn, s.id, "Leave plan mode before running autonomous gates.", .{});
            }
            if (p.gate) |cmd| {
                if (direct_python or s.parent != null or s.policy().getMode() == .plan or std.mem.trim(u8, cmd, " \t\r\n").len == 0)
                    return self.replyError(conn, s.id, "Verification needs a nonempty command and a normal root prompt outside plan mode.", .{});
            }
            if (!s.tryBeginPrompt(!direct_python)) {
                // Preserve image parts as well as the caption. Options with no
                // queue representation must stay on their original request.
                if (s.parent == null and p.custom_message == null and !direct_python and videos == 0 and p.output_schema == null and p.gate == null and p.autonomous == null and !p.web_search and steering.acceptsModelInput(s)) {
                    const delivery = try steering.receivePrompt(s, .{ .text = text, .images = p.images }, false);
                    return self.replyTyped(conn, s.id, .{ .@"turn.accepted" = .{ .delivery = @tagName(delivery) } });
                }
                return self.replyError(conn, s.id, "A turn is already running in this session; wait or interrupt (Esc).", .{});
            }
            errdefer s.end();
            const images = p.images;
            const image_item = if (images != null) try loop.imageMessageItem(self.allocator, text, raw.get("images").?) else null;
            errdefer if (image_item) |item| self.allocator.free(item);
            const owned = if (images) |v|
                if (videos > 0)
                    try self.allocator.print("[Videos: {d}, Images: {d}] {s}", .{ videos, v.len - videos, text })
                else
                    try std.fmt.allocPrint(self.allocator, "[Images: {d}] {s}", .{ v.len, text })
            else
                try self.allocator.dupe(u8, text);
            errdefer self.allocator.free(owned);
            const schema = if (p.output_schema) |v| blk: {
                if (v != .object) return error.InvalidOutputSchema;
                break :blk try std.json.Stringify.valueAlloc(self.allocator, v, .{});
            } else null;
            errdefer if (schema) |bytes| self.allocator.free(bytes);
            const gate = if (p.gate) |cmd| try self.allocator.dupe(u8, cmd) else null;
            errdefer if (gate) |cmd| self.allocator.free(cmd);
            if (p.autonomous) |options| s.turn.autonomous = try options.clone(s.allocator);
            errdefer if (s.turn.autonomous) |options| {
                options.deinit(s.allocator);
                s.turn.autonomous = null;
            };
            const custom = if (p.custom_message) |row| try @import("dispatch_custom.zig").normalizedBytes(self.allocator, row, rt.nowMs()) else null;
            errdefer if (custom) |bytes| self.allocator.free(bytes);
            try rt.tasks.spawn(loop.runSubmittedThread, .{ s, owned, image_item, p.literal, schema, p.web_search, gate, custom });
            return self.replyTyped(conn, s.id, .{ .@"turn.accepted" = .{} });
        },
        .@"shell.exec" => {
            const command = p.command;
            if (!s.tryBegin()) return self.replyError(conn, s.id, "A turn is already running in this session; wait or interrupt (Esc).", .{});
            const owned = self.allocator.dupe(u8, command) catch |err| {
                s.end();
                return err;
            };
            rt.tasks.spawn(loop.runShellThread, .{ s, owned }) catch |err| {
                self.allocator.free(owned);
                s.end();
                return err;
            };
            return self.replyTyped(conn, s.id, .{ .@"turn.accepted" = .{} });
        },
        .@"stream.interrupt" => {
            return long_tasks.interrupt(s);
        },
        .@"question.resolve" => {
            if (!try @import("../engine/session/session.zig").Questions.resolve(s, p.call_id, p.answer))
                self.replyError(conn, s.id, "No pending question {s}", .{p.call_id});
            return;
        },
        .@"approval.resolve" => {
            const call_id = p.call_id;
            const dec = p.decision;
            if (!s.resolveApproval(call_id, dec, p.feedback))
                self.replyError(conn, s.id, "No pending approval {s}", .{call_id});
            return;
        },
        .@"mode.set" => {
            const mode = p.mode;
            const root = s.root();
            root.setMode(mode);
            root.emitEvent(.{ .@"mode.changed" = .{ .mode = mode.toString() } }, true);
            return;
        },
        .@"vars.request" => {
            const json = try s.kernel.inspectVars();
            defer self.allocator.free(json);
            return self.reply(conn, s.id, "vars.snapshot", json);
        },
        .@"bg.list" => {
            const json = try schedulerFor(rt).tasksJson(s.root());
            defer self.allocator.free(json);
            return self.reply(conn, s.id, "bg.task_update", json);
        },
        .@"bg.kill" => {
            const id = p.task_id;
            if (!schedulerFor(rt).killTask(s.root(), id)) self.replyError(conn, s.id, "No running task {s}", .{id});
            return;
        },
        .@"compact.run" => {
            if (!s.tryBegin()) return self.replyError(conn, s.id, "Cannot compact while a turn is running.", .{});
            errdefer s.end();
            const focus = try self.allocator.dupe(u8, p.focus);
            errdefer self.allocator.free(focus);
            try rt.tasks.spawn(@import("../engine/agent/compaction.zig").compactThread, .{ s, focus });
            return;
        },
        .@"prompt.inspect" => {
            var result = try loop.instructions(s);
            defer result.deinit(self.allocator);
            return self.replyTyped(conn, s.id, .{ .@"prompt.instructions" = .{
                .text = result.text,
                .segments = result.breakdown.segments.items,
                .cachedPrefixLen = result.breakdown.cached_prefix_len,
                .diagnostics = result.diagnostics.items,
            } });
        },
        else => @compileError("Unexpected turns command " ++ @tagName(tag)),
    }
}
