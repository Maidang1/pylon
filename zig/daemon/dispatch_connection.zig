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
            const path = p.path;
            if (!std.fs.path.isAbsolute(path)) return error.InvalidWorkspace;
            var dir = try std.Io.Dir.cwd().openDir(rt.io, path, .{});
            dir.close(rt.io);
            const ws = try rt.workspace(path);
            // publishWorkspaceHook reads `workspace` from other threads.
            self.clients_mutex.lockUncancelable(rt.io);
            conn.workspace = ws;
            conn.questions = p.questions orelse true;
            self.clients_mutex.unlock(rt.io);
            return self.replyTyped(conn, null, .{ .@"workspace.selected" = .{ .session_trace = true, .long_tasks_result = true, .review_target = true } });
        },
        .@"config.models.list" => {
            const request_id = p.request_id;
            self.startModelLookup(conn.id, request_id, p) catch |err| {
                self.replyModels(conn.id, .{ .request_id = request_id, .@"error" = if (err == error.InvalidProvider) "Invalid model provider." else "Could not start model lookup." });
            };
            return;
        },
        .@"config.get" => {
            const json = try rt.configSnapshotJson();
            defer self.allocator.free(json);
            return self.reply(conn, null, "config.snapshot", json);
        },
        .@"config.set" => {
            if (p.reasoning_effort) |effort| {
                if (std.mem.trim(u8, effort, " \r\n\t").len == 0) return error.InvalidReasoningEffort;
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
