const std = @import("std");
const daemon = @import("server.zig");
const wire = @import("../core/protocol/wire.zig");
const skills_mod = @import("../engine/extensibility/harness/skills.zig");
const plugins_mod = @import("../engine/extensibility/plugins/store.zig");
const hooks_mod = @import("../engine/extensibility/hooks/hooks.zig");
const loop = @import("../engine/agent/loop.zig");
const Runtime = @import("../engine/runtime.zig").Runtime;
const SkillConfigScope = Runtime.SkillConfigScope;
const McpConfigSource = Runtime.McpConfigSource;
const eql = std.mem.eql;

pub fn handle(self: *daemon.DaemonServer, conn: *daemon.ClientConn, comptime tag: wire.Command, p: @FieldType(wire.CommandPayload, @tagName(tag))) !void {
    const rt = self.rt;
    const s = self.targetSession(conn) orelse return error.NoSession;
    if (comptime tag != .@"refine.auto" and std.mem.startsWith(u8, @tagName(tag), "refine.")) {
        var check = std.heap.ArenaAllocator.init(self.allocator);
        defer check.deinit();
        if (!try @import("../engine/extensibility/harness/continual.zig").enabled(check.allocator(), rt.io, rt.paths.home_dir))
            return self.replyError(conn, s.id, "Harness refinements are disabled in user settings.", .{});
    }
    switch (tag) {
        .@"refine.auto" => {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            if (p.enabled == true and (s.parent != null or s.policy().getMode() == .plan))
                return self.replyError(conn, s.id, "Enable automatic refinement from a writable root session.", .{});
            const text = try @import("../engine/agent/auto_refine.zig").configure(s, arena.allocator(), p.enabled);
            return self.replyTyped(conn, s.id, .{ .@"system.notice" = .{ .text = text } });
        },
        .@"refine.run" => {
            if (!s.tryBegin()) return self.replyError(conn, s.id, "Cannot refine while a turn is running.", .{});
            errdefer s.end();
            const instructions = try s.allocator.dupe(u8, std.mem.trim(u8, p.instructions, " \r\n\t"));
            errdefer s.allocator.free(instructions);
            try rt.tasks.spawn(loop.refineThread, .{ s, p.global, instructions });
            return;
        },
        .@"refine.history", .@"refine.rollback" => {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const revisions = @import("../engine/extensibility/harness/revisions.zig");
            if (tag == .@"refine.rollback") {
                if (p.preview) {
                    if (!std.mem.startsWith(u8, p.id, "refine_")) return self.replyError(conn, s.id, "File revisions do not support rollback previews.", .{});
                    return self.reply(conn, s.id, "harness.refine_proposal", try revisions.preview(a, s, p.id));
                }
                const target = try revisions.rollback(a, s, p.id);
                const state = try self.buildSkillsStateJson(s, target);
                defer self.allocator.free(state);
                if (std.mem.startsWith(u8, p.id, "refine_")) {
                    self.reply(conn, s.id, "skills.state", state);
                } else rt.publishWorkspace(s.workspace.path, "skills.state", state);
                self.emitSnapshot(s);
            }
            return self.reply(conn, s.id, "refine.revisions", try revisions.list(a, s));
        },
        .@"refine.apply", .@"refine.reject" => {
            const id = p.id;
            var prop = s.takeProposal(id) orelse return self.replyError(conn, s.id, "Unknown or already applied proposal {s}", .{id});
            defer prop.deinit(self.allocator);
            if (tag == .@"refine.reject") return self.replyTyped(conn, s.id, .{ .@"system.notice" = .{ .text = "Refinement proposal rejected." } });
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const target = try @import("../engine/extensibility/harness/revisions.zig").apply(arena.allocator(), s, prop);
            const json = try self.buildSkillsStateJson(s, target);
            defer self.allocator.free(json);
            if (prop == .entry) {
                self.reply(conn, s.id, "skills.state", json);
            } else rt.publishWorkspace(s.workspace.path, "skills.state", json);
            self.emitSnapshot(s);
            return;
        },
        .@"skills.list" => {
            const json = try self.buildSkillsStateJson(s, null);
            defer self.allocator.free(json);
            return self.reply(conn, s.id, "skills.state", json);
        },
        .@"skills.set_visibility" => {
            const name = p.name;
            if (name.len == 0) return error.InvalidSkillName;
            const vis_str = p.visibility;
            const vis = skills_mod.Visibility.fromString(vis_str) orelse return error.InvalidVisibility;
            const scope_str = p.scope;
            if (eql(u8, scope_str, "session")) {
                try s.setSkillVisibility(name, vis);
                const json = try self.buildSkillsStateJson(s, null);
                defer self.allocator.free(json);
                s.emitJson(.@"skills.state", json, false);
                self.emitSnapshot(s);
                return;
            }
            const cfg_scope: SkillConfigScope = if (eql(u8, scope_str, "project"))
                .project
            else if (eql(u8, scope_str, "user"))
                .user
            else
                return error.InvalidScope;
            try rt.setSkillVisibilityConfig(cfg_scope, s.workspace.path, name, vis.toString());
            const json = try self.buildSkillsStateJson(s, null);
            defer self.allocator.free(json);
            rt.publishWorkspace(s.workspace.path, "skills.state", json);
            self.emitSnapshot(s);
            return;
        },
        .@"skill.invoke" => {
            const name = p.name;
            if (name.len == 0) return error.InvalidSkillName;
            const args = p.args;
            if (!s.tryBegin()) return self.replyError(conn, s.id, "A turn is already running in this session; wait or interrupt (Esc).", .{});
            const payload = self.allocator.create(loop.SkillInvokePayload) catch |err| {
                s.end();
                return err;
            };
            const name_dup = self.allocator.dupe(u8, name) catch |err| {
                self.allocator.destroy(payload);
                s.end();
                return err;
            };
            const args_dup = self.allocator.dupe(u8, args) catch |err| {
                self.allocator.free(name_dup);
                self.allocator.destroy(payload);
                s.end();
                return err;
            };
            payload.* = .{ .name = name_dup, .args = args_dup };
            rt.tasks.spawn(loop.runSkillThread, .{ s, payload }) catch |err| {
                payload.deinit(self.allocator);
                self.allocator.destroy(payload);
                s.end();
                return err;
            };
            return self.replyTyped(conn, s.id, .{ .@"turn.accepted" = .{} });
        },
        .@"mcp.list" => {
            const json = try s.mcp.stateJson(self.allocator);
            defer self.allocator.free(json);
            return self.reply(conn, s.id, "mcp.state", json);
        },
        .@"mcp.set_enabled" => {
            const server = p.server;
            const enabled = p.enabled;
            const src = try s.workspace.mcp.setEnabled(server, enabled);
            const cfg_src: McpConfigSource = if (src == .user) .user else .project;
            try rt.setMcpServerEnabledConfig(cfg_src, s.workspace.path, server, enabled);
            self.emitSnapshot(s);
            return;
        },
        .@"mcp.reconnect" => {
            const server = p.server;
            try s.mcp.forServer(server).reconnect(server);
            return;
        },
        .@"mcp.trust" => {
            const server = p.server;
            const dec = p.decision;
            const allow = dec == .allow;
            if (try s.workspace.mcp.resolveTrust(server, allow)) |*details| {
                var d = details.*;
                defer d.deinit(self.allocator);
                try rt.saveMcpTrust(s.workspace.path, server, d.command, d.args, d.env, d.cwd, d.url, d.headers);
                s.workspace.mcp.connectTrusted(server);
            }
            self.emitSnapshot(s);
            return;
        },
        .@"hooks.list" => {
            const json = try hooks_mod.stateJson(self.allocator, rt.io, s.workspace.path, rt.paths.home_dir, rt.claude_home);
            defer self.allocator.free(json);
            return self.reply(conn, s.id, "hooks.state", json);
        },
        .@"plugins.list" => {
            const json = try plugins_mod.stateJson(self.allocator, rt.io, s.workspace.path, rt.paths.home_dir);
            defer self.allocator.free(json);
            if (p.search) |query| {
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                const catalog = @import("../engine/extensibility/plugins/catalog.zig");
                return self.reply(conn, s.id, "plugins.state", try catalog.state(arena.allocator(), rt.io, rt.paths.home_dir, query, json));
            }
            return self.reply(conn, s.id, "plugins.state", json);
        },
        .@"plugins.set_enabled" => {
            const name = p.name;
            if (name.len == 0) return error.InvalidPluginName;
            const enabled = p.enabled;
            const scope_opt: ?plugins_mod.Scope = if (p.scope) |sc|
                (plugins_mod.Scope.fromString(sc) orelse return error.InvalidScope)
            else
                null;
            _ = plugins_mod.setEnabled(self.allocator, rt.io, s.workspace.path, rt.paths.home_dir, name, scope_opt, enabled) catch |err| switch (err) {
                error.PluginNotFound => return self.replyError(conn, s.id, "Plugin '{s}' is not installed.", .{name}),
                else => return err,
            };
            try s.workspace.mcp.reload();
            const sk_json = try self.buildSkillsStateJson(s, null);
            defer self.allocator.free(sk_json);
            rt.publishWorkspace(s.workspace.path, "skills.state", sk_json);
            self.emitSnapshot(s);
            const plug_json = try plugins_mod.stateJson(self.allocator, rt.io, s.workspace.path, rt.paths.home_dir);
            defer self.allocator.free(plug_json);
            return self.reply(conn, s.id, "plugins.state", plug_json);
        },
        .@"workspace.reload" => {
            try s.workspace.mcp.reload();
            const sk_json = try self.buildSkillsStateJson(s, null);
            defer self.allocator.free(sk_json);
            rt.publishWorkspace(s.workspace.path, "skills.state", sk_json);
            self.emitSnapshot(s);
            return self.replyTyped(conn, s.id, .{ .@"workspace.reloaded" = .{ .ok = true } });
        },
        else => @compileError("Unexpected extensions command " ++ @tagName(tag)),
    }
}
