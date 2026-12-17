const std = @import("std");
const schedulerFor = @import("../engine/agent/rlm/runtime_scheduler.zig").forRuntime;
const server = @import("server.zig");
const wire = @import("../core/protocol/wire.zig");
const session_actions = @import("../engine/session/actions.zig");
const SessionManager = @import("../engine/session/manager.zig").SessionManager;
const rewind = @import("../engine/session/rewind.zig");
const frames = @import("../core/protocol/frames.zig");
const MAX_QUEUE_BYTES = server.MAX_QUEUE_BYTES;
const eql = std.mem.eql;

pub fn handle(self: *server.DaemonServer, conn: *server.ClientConn, comptime tag: wire.Command, p: @FieldType(wire.CommandPayload, @tagName(tag)), raw: std.json.ObjectMap) !void {
    const rt = self.rt;
    switch (tag) {
        .@"heartbeat.list", .@"heartbeat.manage" => {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const rows = try @import("../engine/agent/long_tasks.zig").heartbeats(rt, a, if (tag == .@"heartbeat.manage") p else null);
            // Only rows have a session ID. Keep next_at_ms explicitly null for
            // paused and running jobs even though typed replies omit nulls.
            const result: @FieldType(wire.EventPayload, "heartbeat.list_result") = .{ .heartbeats = rows };
            return conn.enqueue(try std.json.Stringify.valueAlloc(a, .{
                .type = "heartbeat.list_result",
                .version = wire.version,
                .seq = 0,
                .payload = result,
            }, .{}));
        },
        .@"session.create" => {
            const mode = p.mode orelse if (self.attachedSession(conn)) |cur| cur.policy().getMode() else .ask;
            // A worker serves one client root; a new chat starts in a new
            // worker and keeps the mode it would have inherited here.
            if (self.link) |link| if (link.hasPrimary()) {
                var copy = try raw.clone(self.allocator);
                defer copy.deinit(self.allocator);
                try copy.put(self.allocator, "mode", .{ .string = mode.toString() });
                const line = try std.json.Stringify.valueAlloc(self.allocator, .{ .type = "session.create", .payload = std.json.Value{ .object = copy } }, .{});
                conn.setRedirectLine(line);
                return @import("../engine/session/ownership.zig").noteFresh();
            };
            const title = p.title;
            const s = rt.sessions.createRootWithOptions(conn.workspace, p.session_id, title, mode, .{
                .factory_cli = p.factory_cli,
                .subagent_effort = p.subagent_effort,
            }) catch |err| switch (err) {
                error.InvalidSessionId => return self.replyError(conn, null, "Invalid session id (use letters, digits, '-' or '_')", .{}),
                error.SessionExists => return self.replyError(conn, null, "Session already exists", .{}),
                else => return err,
            };
            _ = self.attach(conn, s);
            return;
        },
        .@"session.attach" => {
            const req = p.session_id;
            const s = if (eql(u8, req, "latest")) try rt.sessions.latest(conn.workspace) else rt.sessions.bySelector(conn.workspace, req) catch |err| switch (err) {
                error.UnknownSession => return self.replyError(conn, null, "Unknown session: {s}", .{req}),
                error.AmbiguousSession => return self.replyError(conn, null, "Ambiguous session: {s}. Use a full session ID.", .{req}),
                else => return err,
            };
            _ = self.attach(conn, s);
            return;
        },
        .@"session.trace" => {
            const id = p.session_id;
            const too_large = "Session trace exceeds the 64 MiB reply limit.";
            const json = rt.sessions.traceJson(conn.workspace, id, MAX_QUEUE_BYTES) catch |err| switch (err) {
                error.TraceTooLarge => return self.replyError(conn, id, too_large, .{}),
                error.UnknownSession => return self.replyError(conn, null, "Unknown session: {s}", .{id}),
                else => return err,
            };
            defer self.allocator.free(json);
            const frame = try frames.formatEnvelope(self.allocator, "session.trace_result", id, 0, json);
            defer self.allocator.free(frame);
            if (frame.len > MAX_QUEUE_BYTES) return self.replyError(conn, id, too_large, .{});
            return conn.enqueue(frame);
        },
        .@"session.list" => {
            const archived = p.archived;
            const scope: SessionManager.ListScope = if (eql(u8, p.scope, "all")) .all else .workspace;
            const json = if (eql(u8, p.view orelse "", "manager"))
                try rt.sessions.managementJson(conn.workspace, archived)
            else if (eql(u8, p.view orelse "", "active") or eql(u8, p.view orelse "", "catalog"))
                try rt.sessions.agentListJson(conn.workspace, scope, archived, eql(u8, p.view.?, "active"))
            else
                try rt.sessions.listJson(conn.workspace, self.attachedSession(conn), p.query, scope, archived);
            defer self.allocator.free(json);
            return self.reply(conn, null, "session.list_result", json);
        },
        .@"session.archive", .@"session.unarchive" => {
            const id = p.session_id;
            const target = rt.sessions.get(id) orelse return error.UnknownSession;
            if (target.parent != null or target.workspace != conn.workspace) return error.UnknownSession;
            const archived = tag == .@"session.archive";
            try target.setArchived(archived);
            return self.replyTyped(conn, null, .{ .@"session.archive_changed" = .{ .session_id = id, .archived = archived } });
        },
        .@"session.info", .@"session.fork", .@"session.tree", .@"session.rename", .@"session.export", .@"session.import", .@"session.copy", .@"session.transcript" => {
            if (tag == .@"session.rename" and p.session_id != null) {
                const target = try rt.sessions.bySelector(conn.workspace, p.session_id.?);
                if (target.parent != null or target.workspace != conn.workspace) return error.UnknownSession;
                const title = try @import("../engine/session/actions.zig").rename(target, raw);
                self.emitSnapshot(target);
                self.replyTyped(conn, null, .{ .@"session.renamed" = .{ .session_id = target.id, .title = title } });
                return;
            }
            // Imports and cross-session forks copy into this workspace. Avoid
            // replaying or applying launch options to an unrelated latest chat.
            const external = tag == .@"session.import" or (tag == .@"session.fork" and p.source_session_id != null);
            // A supervised worker that serves a fork's source uses it here; the
            // copy still lands in the connection's workspace.
            var fork_source_ref: ?@import("../engine/session/manager.zig").SessionManager.LoadedRef = if (tag == .@"session.fork" and self.link != null)
                (if (p.source_session_id) |id| rt.sessions.findLoadedRef(id) else null)
            else
                null;
            defer if (fork_source_ref) |*ref| ref.deinit();
            const fork_source: ?*@import("../engine/session/session.zig").Session = if (fork_source_ref) |ref| ref.session else null;
            const s = if (external)
                self.attachedSession(conn) orelse self.servedRoot(conn.workspace) orelse fork_source orelse try rt.sessions.latest(conn.workspace)
            else
                self.targetSession(conn) orelse return error.NoSession;
            const action = comptime @field(session_actions.Command, @tagName(tag)["session.".len..]);
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            if (tag == .@"session.tree" and p.set_label != null) {
                if (p.action != null or p.turn_id != null or p.title != null or p.summarize or p.custom_instructions != null or p.replace_instructions)
                    return error.LabelCannotNavigate;
                if (s.parent != null or rt.paths.temporary_state != null) return error.PersistentRootSessionRequired;
                const json = try @import("../engine/session/tree.zig").listWithLabel(arena.allocator(), s, p.set_label);
                return self.reply(conn, s.id, "session.tree_result", json);
            }
            if (tag == .@"session.tree" or tag == .@"session.fork") {
                if (p.summarize) {
                    if (tag == .@"session.fork" and p.source_session_id != null and !eql(u8, p.source_session_id.?, s.id)) return error.AttachSourceBeforeSummarizing;
                    if (s.parent != null or rt.paths.temporary_state != null) return error.PersistentRootSessionRequired;
                    if (schedulerFor(rt).hasActive(s)) return error.StopBackgroundTasksFirst;
                    const n = p.turn_id orelse return error.ExpectedTurnId;
                    if (n <= 0) return error.ExpectedTurnId;
                    const move = if (tag == .@"session.tree") p.action else null;
                    if (move != null and p.title != null) return error.TitleOnlyForCopy;
                    const before = tag == .@"session.fork" or move == .edit;
                    return @import("branch_summary.zig").start(conn, s, @intCast(n), before, move != null, p.title, p.custom_instructions, p.replace_instructions);
                }
                if (p.custom_instructions != null or p.replace_instructions) return error.SummarizeFlagRequired;
            }
            if (tag == .@"session.tree" and raw.contains("action")) {
                const tree = @import("../engine/session/tree.zig");
                const move = p.action orelse return error.ExpectedTreeAction;
                const n = p.turn_id orelse return error.ExpectedTurnId;
                if (n <= 0) return error.ExpectedTurnId;
                if (p.title != null) return error.TitleOnlyForCopy;
                if (s.parent != null) return error.RootSessionRequired;
                if (schedulerFor(rt).hasActive(s))
                    return self.replyError(conn, s.id, "Stop background tasks before switching branches.", .{});
                if (!s.tryBegin())
                    return self.replyError(conn, s.id, "Wait for the current turn or interrupt it before switching branches.", .{});
                defer s.end();
                s.discardAutoRefine();
                const result = try tree.navigate(arena.allocator(), s, switch (move) {
                    .@"switch" => .{ .after = @intCast(n) },
                    .edit => .{ .before = @intCast(n) },
                });
                if (result.changed) {
                    try s.event_log.republishPath(s);
                    self.emitSnapshot(s);
                    rt.scheduler.broadcastTree(s);
                    s.emitEvent(.{ .@"system.notice" = .{ .text = "Switched conversation branch. Python state and workspace files were kept." } }, false);
                }
                // Only the client that requested editing should receive the draft.
                return self.replyTyped(conn, s.id, .{ .@"session.tree_switched" = result });
            }
            switch (try session_actions.run(arena.allocator(), s, action, raw, if (external) conn.workspace.path else null)) {
                .attach => |copy| {
                    const resumed = tag == .@"session.import" and p.@"resume";
                    const note = try std.fmt.allocPrint(arena.allocator(), "Opened an independent session with a fresh Python kernel in the same workspace. Return with /resume {s}.", .{s.id});
                    // When the copy opens in another worker, the notice follows the connection.
                    conn.move_tail = if (resumed) null else try server.noticeLine(arena.allocator(), copy.id, note);
                    const attached = self.attach(conn, copy);
                    conn.move_tail = null;
                    if (!attached or resumed) return;
                    self.replyTyped(conn, copy.id, .{ .@"system.notice" = .{ .text = note } });
                },
                .reply => |r| {
                    if (action == .rename) self.emitSnapshot(s);
                    self.reply(conn, s.id, r.event, r.payload);
                },
            }
            return;
        },
        .@"session.paths" => {
            const s = self.targetSession(conn) orelse return error.NoSession;
            if (p.durable) try s.ensureDurable();
            return self.replyTyped(conn, s.id, .{ .@"session.paths_result" = .{ .journal = s.event_log.journal.path, .artifacts = s.artifact_dir } });
        },
        .@"session.inspect" => {
            const s = self.targetSession(conn) orelse return error.NoSession;
            // A running child can accrue usage between task state changes.
            // Refresh this connection's tree before /context reads the snapshot.
            if (s.parent == null) self.sendSessionTree(conn, s);
            return self.sendSnapshot(conn, s);
        },
        .@"turn.list" => {
            const s = self.targetSession(conn) orelse return error.NoSession;
            const json = try rewind.turnsJson(s.root());
            defer self.allocator.free(json);
            return self.reply(conn, s.id, "turn.list_result", json);
        },
        .@"session.undo", .@"session.redo" => {
            const s = self.targetSession(conn) orelse return error.NoSession;
            const root = s.root();
            const turn_id: ?u64 = if (tag == .@"session.undo" and p.turn_id != null) target_id: {
                const id = p.turn_id.?;
                if (id <= 0) return self.replyError(conn, s.id, "turn_id must be a positive integer", .{});
                const target: u64 = @intCast(id);
                root.event_log.mutex.lockUncancelable(rt.io);
                const found = root.event_log.journal.turnOnPath(target) != null;
                root.event_log.mutex.unlock(rt.io);
                if (!found) return self.replyError(conn, s.id, "Turn {d} is not on the active path", .{target});
                break :target_id target;
            } else null;
            if (schedulerFor(rt).hasActive(root)) {
                if (!p.kill_bg)
                    return self.replyError(conn, s.id, "Background tasks are still running; stop them first (or retry with kill_bg).", .{});
                schedulerFor(rt).killTree(root);
            }
            if (!root.tryBegin()) return self.replyError(conn, s.id, "Cannot undo or redo while a turn is running; interrupt first.", .{});
            root.discardAutoRefine();
            if (tag == .@"session.redo") {
                rt.tasks.spawn(rewind.redoThread, .{root}) catch |err| {
                    root.end();
                    return err;
                };
                return;
            }
            const restore_files = p.restore_files;
            const include_unattributed = p.include_unattributed;
            rt.tasks.spawn(rewind.undoThread, .{ root, turn_id, restore_files, include_unattributed }) catch |err| {
                root.end();
                return err;
            };
            return;
        },
        else => @compileError("Unexpected sessions command " ++ @tagName(tag)),
    }
}
