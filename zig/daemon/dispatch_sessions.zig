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
        .@"session.create" => {
            const title = p.title;
            const mode = if (self.attachedSession(conn)) |cur| cur.policy().getMode() else .ask;
            const s = rt.sessions.createRoot(conn.workspace, p.session_id, title, mode, p.factory_cli) catch |err| switch (err) {
                error.InvalidSessionId => return self.replyError(conn, null, "Invalid session id (use letters, digits, '-' or '_')", .{}),
                error.SessionExists => return self.replyError(conn, null, "Session already exists", .{}),
                else => return err,
            };
            return self.attach(conn, s);
        },
        .@"session.attach" => {
            const req = p.session_id;
            const s = if (eql(u8, req, "latest")) try rt.sessions.latest(conn.workspace) else rt.sessions.get(req) orelse
                return self.replyError(conn, null, "Unknown session: {s}", .{req});
            return self.attach(conn, s);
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
                const id = p.session_id.?;
                const target = rt.sessions.get(id) orelse return error.UnknownSession;
                if (target.parent != null or target.workspace != conn.workspace) return error.UnknownSession;
                const title = try @import("../engine/session/actions.zig").rename(target, raw);
                self.emitSnapshot(target);
                self.replyTyped(conn, null, .{ .@"session.renamed" = .{ .session_id = id, .title = title } });
                return;
            }
            const s = self.targetSession(conn) orelse return error.NoSession;
            const action = comptime @field(session_actions.Command, @tagName(tag)["session.".len..]);
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            switch (try session_actions.run(arena.allocator(), s, action, raw)) {
                .attach => |copy| {
                    self.attach(conn, copy);
                    const note = try std.fmt.allocPrint(arena.allocator(), "Opened an independent session with a fresh Python kernel in the same workspace. Return with /resume {s}.", .{s.id});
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
            return self.replyTyped(conn, s.id, .{ .@"session.paths_result" = .{ .journal = s.event_log.journal.path, .artifacts = s.artifact_dir } });
        },
        .@"session.inspect" => {
            const s = self.targetSession(conn) orelse return error.NoSession;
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
