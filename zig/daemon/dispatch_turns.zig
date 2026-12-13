const std = @import("std");
const schedulerFor = @import("../engine/agent/rlm/runtime_scheduler.zig").forRuntime;
const server = @import("server.zig");
const wire = @import("../core/protocol/wire.zig");
const loop = @import("../engine/agent/loop.zig");
const long_tasks = @import("../engine/agent/long_tasks.zig");
const steering = @import("../engine/agent/steering.zig");

pub fn handle(self: *server.DaemonServer, conn: *server.ClientConn, comptime tag: wire.Command, p: @FieldType(wire.CommandPayload, @tagName(tag)), raw: std.json.ObjectMap) !void {
    const rt = self.rt;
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
            if (!target.tryBeginPrompt(true)) return error.SessionBusy;
            errdefer target.end();
            self.attach(conn, target);
            try rt.tasks.spawn(loop.runTurnThread, .{ target, prompt, null, true, null, false, null });
            return self.replyTyped(conn, target.id, .{ .@"turn.accepted" = .{} });
        },
        .@"rlm.depth" => {
            if (p.depth) |depth| {
                try s.setMaxDepth(depth);
            }
            return self.replyTyped(conn, s.id, .{ .@"rlm.depth_result" = .{ .depth = s.maxDepth() } });
        },
        .@"prompt.queue", .@"prompt.steer" => {
            const text = p.text;
            const delivery = try steering.receive(s, text, tag == .@"prompt.steer");
            return self.replyTyped(conn, s.id, .{ .@"prompt.received" = .{ .delivery = @tagName(delivery) } });
        },
        .@"prompt.stop" => {
            const json = try std.json.Stringify.valueAlloc(self.allocator, try steering.stop(s), .{});
            defer self.allocator.free(json);
            return self.reply(conn, s.id, "prompt.stopped", json);
        },
        .@"prompt.submit" => {
            const text = p.text;
            const trimmed = std.mem.trim(u8, text, " \r\n\t");
            const direct_python = !p.literal and trimmed.len > 1 and trimmed[0] == '!' and p.images == null;
            if (p.gate) |cmd| {
                if (direct_python or s.parent != null or s.policy().getMode() == .plan or std.mem.trim(u8, cmd, " \t\r\n").len == 0)
                    return self.replyError(conn, s.id, "Verification needs a nonempty command and a normal root prompt outside plan mode.", .{});
            }
            if (!s.tryBeginPrompt(!direct_python)) return self.replyError(conn, s.id, "A turn is already running in this session; wait or interrupt (Esc).", .{});
            errdefer s.end();
            const images = p.images;
            const image_item = if (images != null) try loop.imageMessageItem(self.allocator, text, raw.get("images").?) else null;
            errdefer if (image_item) |item| self.allocator.free(item);
            const owned = if (images) |v|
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
            try rt.tasks.spawn(loop.runTurnThread, .{ s, owned, image_item, p.literal, schema, p.web_search, gate });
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
            if (try s.frozenInstructionsDup()) |frozen| {
                defer self.allocator.free(frozen);
                return self.replyTyped(conn, s.id, .{ .@"prompt.instructions" = .{ .text = frozen } });
            }
            var result = try loop.instructions(s);
            defer result.deinit(self.allocator);
            return self.replyTyped(conn, s.id, .{ .@"prompt.instructions" = .{ .text = result.text } });
        },
        else => @compileError("Unexpected turns command " ++ @tagName(tag)),
    }
}
