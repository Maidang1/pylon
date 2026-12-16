const std = @import("std");
const server = @import("server.zig");
const wire = @import("../core/protocol/wire.zig");
const llm = @import("../engine/llm/responses.zig");

pub fn handle(self: *server.DaemonServer, conn: *server.ClientConn, comptime tag: wire.Command, p: @FieldType(wire.CommandPayload, @tagName(tag))) !void {
    const rt = self.rt;
    switch (tag) {
        .@"rpc.flush" => {
            return self.replyTyped(conn, null, .{ .@"rpc.flushed" = .{ .request_id = p.request_id } });
        },
        .@"workspace.select" => {
            if (self.attachedSession(conn) != null) return error.AlreadyAttached;
            try select(self, conn, p, true);
            return self.replyTyped(conn, null, .{ .@"workspace.selected" = .{ .session_trace = true, .long_tasks_result = true, .review_target = true, .schedule_catalog = true } });
        },
        .@"config.models.list" => {
            const request_id = p.request_id;
            self.startModelLookup(conn.id, request_id, p) catch |err| {
                self.replyModels(conn.id, .{ .request_id = request_id, .@"error" = if (err == error.InvalidProvider) "Invalid model provider." else "Could not start model lookup." });
            };
            return;
        },
        .@"config.get" => {
            const json = try rt.providerSnapshotJson(if (conn.launch) |opts| opts.value else .{});
            defer self.allocator.free(json);
            return self.reply(conn, null, "config.snapshot", json);
        },
        .@"config.set" => {
            if (p.reasoning_effort) |effort| {
                if (std.mem.trim(u8, effort, " \r\n\t").len == 0) return error.InvalidReasoningEffort;
            }
            if (p.session_only) {
                // Keep the request-local key on its original provider. Changing
                // providers must re-resolve credentials for the new endpoint.
                if (p.base_url != null or p.api_key != null or p.subagent_model != null) return error.InvalidLaunchSetting;
                var opts = if (conn.launch) |prev| prev.value else @import("../core/protocol/launch.zig").Options{};
                if (p.provider) |id| {
                    opts.provider = id;
                    opts.api_key = null;
                    opts.model = null;
                    opts.thinking = null;
                    opts.service_tier = null;
                }
                if (p.model) |model| {
                    if (std.mem.trim(u8, model, " \r\t\n").len == 0) return error.MissingModel;
                    opts.model = model;
                }
                if (p.reasoning_effort) |level| opts.thinking = level;
                if (p.service_tier) |level| opts.service_tier = level;
                const json = try rt.providerSnapshotJson(opts);
                defer self.allocator.free(json);
                const owned = try opts.own(self.allocator);
                errdefer owned.deinit();
                if (self.attachedSession(conn)) |s| try s.applyLaunch(opts);
                if (conn.launch) |old| old.deinit();
                conn.launch = owned;
                return self.reply(conn, null, "config.snapshot", json);
            }
            try rt.updateProviderConfig(
                p.base_url,
                p.api_key,
                p.model,
                p.subagent_model,
                p.reasoning_effort,
                if (p.service_tier) |tier| std.meta.stringToEnum(llm.ServiceTier, tier) orelse return error.InvalidServiceTier else null,
                if (p.provider) |provider| std.meta.stringToEnum(llm.Provider, provider) orelse return error.InvalidProvider else null,
            );
            const json = try rt.configSnapshotJson();
            defer self.allocator.free(json);
            return self.broadcastAll("config.snapshot", json);
        },
        else => @compileError("Unexpected connection command " ++ @tagName(tag)),
    }
}

/// Applies connection settings. A supervisor handoff replays them without
/// restoring the workspace inbox again.
pub fn select(self: *server.DaemonServer, conn: *server.ClientConn, p: @FieldType(wire.CommandPayload, "workspace.select"), restore_inbox: bool) !void {
    const rt = self.rt;
    const path = p.path;
    if (!std.fs.path.isAbsolute(path)) return error.InvalidWorkspace;
    var dir = try std.Io.Dir.cwd().openDir(rt.io, path, .{});
    dir.close(rt.io);
    const ws = try rt.workspace(path);
    if (restore_inbox) try @import("../engine/agent/rlm/messaging.zig").restore(rt, ws);
    const launch = if (p.launch) |opts| try opts.own(self.allocator) else null;
    if (conn.launch) |old| old.deinit();
    conn.launch = launch;
    // publishWorkspaceHook reads `workspace` from other threads.
    self.clients_mutex.lockUncancelable(rt.io);
    conn.workspace = ws;
    conn.questions = p.questions orelse true;
    conn.refinement_notices = p.refinement_notices and conn.questions;
    conn.tool_images = p.tool_images orelse false;
    self.clients_mutex.unlock(rt.io);
}
