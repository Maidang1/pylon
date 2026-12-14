const std = @import("std");
const core = @import("../shared/client.zig");
const wire = @import("protocol.zig");
const tasks = @import("tasks.zig");
const daemon = @import("daemon.zig");
const S = []const u8;
const eq = core.eq;

pub const Server = struct {
    ctx: *core.Context,
    table: tasks.Table,
    workers: std.Io.Group = .init,

    pub fn shutdown(self: *Server) void {
        const table = &self.table;
        table.lock();
        table.closing = true;
        // Settling a queued task can evict an older task from the table.
        for (table.contexts.items) |context| {
            while (table.next(context)) |task| task.settle(.TASK_STATE_CANCELED, null);
        }
        for (table.tasks.items) |task| {
            if (!task.terminal()) task.cancel_requested.store(true, .release);
        }
        table.unlock();
        self.workers.await(table.io) catch {};
    }

    pub fn dispatch(self: *Server, client: S, r: wire.Request, stream: *?*tasks.Stream) !S {
        if (eq(r.method, "SendMessage") or eq(r.method, "SendStreamingMessage"))
            return self.send(client, r, stream);
        if (eq(r.method, "ListTasks")) {
            const params = r.decode(wire.List) catch |err| return r.invalid("params", @errorName(err));
            self.table.lock();
            defer self.table.unlock();
            return self.table.list(client, r, params);
        }
        for ([_]S{ "CreateTaskPushNotificationConfig", "GetTaskPushNotificationConfig", "ListTaskPushNotificationConfigs", "DeleteTaskPushNotificationConfig" }) |method| {
            if (eq(method, r.method)) return r.problem(.PUSH_NOTIFICATION_NOT_SUPPORTED, null);
        }
        if (eq(r.method, "GetExtendedAgentCard")) return r.problem(.UNSUPPORTED_OPERATION, null);
        if (!eq(r.method, "GetTask") and !eq(r.method, "SubscribeToTask") and !eq(r.method, "CancelTask"))
            return r.err(-32601, "Method not found");

        const query = r.decode(wire.Query) catch |err| return r.invalid("params", @errorName(err));
        self.table.lock();
        defer self.table.unlock();
        const task = self.table.owned(client, query.id) orelse return r.problem(.TASK_NOT_FOUND, .{ .taskId = query.id });
        if (eq(r.method, "GetTask")) return r.result(try task.snapshot(r.a, query.historyLength, true));
        if (eq(r.method, "SubscribeToTask")) {
            if (task.terminal()) return r.problem(.UNSUPPORTED_OPERATION, .{ .taskId = task.id, .reason = "the task is terminal" });
            stream.* = try task.subscribe(r, query.historyLength);
            return stream.*.?.first;
        }
        if (task.terminal()) return r.problem(.TASK_NOT_CANCELABLE, .{ .taskId = task.id });
        if (task.state == .TASK_STATE_SUBMITTED) {
            task.settle(.TASK_STATE_CANCELED, null);
        } else {
            task.cancel_requested.store(true, .release);
        }
        return task.wait(r, null, false);
    }

    fn send(self: *Server, client: S, r: wire.Request, stream: *?*tasks.Stream) !S {
        const params = r.decode(wire.Send) catch |err| return r.invalid("params", @errorName(err));
        const m = params.message;
        const config = params.configuration orelse wire.Configuration{};
        if (!eq(m.role, "ROLE_USER")) return r.invalid("message.role", "a client message has the user role");
        const prompt = m.prompt(r.a) catch |err| switch (err) {
            error.EmptyParts => return r.invalid("message.parts", "message.parts must not be empty"),
            error.InvalidPart => return r.invalid("message.parts", "each part must contain exactly one of text, raw, url, data"),
            error.EmptyText => return r.invalid("message.parts", "the message carries no text"),
            error.NonText => return r.problem(.CONTENT_TYPE_NOT_SUPPORTED, .{ .supported = wire.input }),
            else => return err,
        };
        if (!config.accepts()) return r.problem(.CONTENT_TYPE_NOT_SUPPORTED, .{ .supported = wire.output });
        if (config.taskPushNotificationConfig != null) return r.problem(.PUSH_NOTIFICATION_NOT_SUPPORTED, null);

        const table = &self.table;
        table.lock();
        defer table.unlock();
        const referenced = m.taskId orelse "";
        if (referenced.len > 0) {
            const t = table.owned(client, referenced) orelse return r.problem(.TASK_NOT_FOUND, .{ .taskId = referenced });
            const requested: S = m.contextId orelse "";
            if (requested.len > 0 and !eq(t.context.id, requested))
                return r.invalid("message.contextId", "the contextId does not match the task's context");
            return r.problem(.UNSUPPORTED_OPERATION, .{
                .taskId = t.id,
                .contextId = t.context.id,
                .reason = if (t.terminal()) "the task is terminal; send a new message on its context" else "the task is running and takes no more input; send a new message on its context",
            });
        }
        const task = table.admit(client, m, prompt) catch |err| switch (err) {
            error.TaskLimit => return r.problem(.TASK_LIMIT_REACHED, null),
            error.ContextLimit => return r.problem(.CONTEXT_LIMIT_REACHED, null),
            error.ShuttingDown => return r.problem(.SHUTTING_DOWN, null),
            else => return err,
        };
        if (!task.context.worker) {
            task.context.worker = true;
            self.workers.concurrent(table.io, daemon.drain, .{ self.ctx, table, task.context }) catch |err| {
                task.context.worker = false;
                task.settle(.TASK_STATE_FAILED, @errorName(err));
            };
        }
        if (eq(r.method, "SendStreamingMessage") and !task.terminal()) {
            stream.* = try task.subscribe(r, config.historyLength);
            return stream.*.?.first;
        }
        if (config.returnImmediately) return r.result(.{ .task = try task.snapshot(r.a, config.historyLength, true) });
        return task.wait(r, config.historyLength, true);
    }
};
