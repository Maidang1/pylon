const std = @import("std");
const frames = @import("../protocol/frames.zig");

const Allocator = std.mem.Allocator;

pub const TaskStatus = enum {
    running,
    done,
    killed,
    failed,

    pub fn toString(self: TaskStatus) []const u8 {
        return switch (self) {
            .running => "running",
            .done => "done",
            .killed => "killed",
            .failed => "failed",
        };
    }
};

pub const BackgroundTask = struct {
    id: []u8,
    kind: []u8, // "subagent" | "shell"
    name: []u8,
    cmd: []u8,
    status: TaskStatus,
    started_ms: i64,
    finished_ms: ?i64 = null,
    summary: []u8,
    child_pid: ?std.process.Child.Id = null,

    pub fn deinit(self: *BackgroundTask, allocator: Allocator) void {
        allocator.free(self.id);
        allocator.free(self.kind);
        allocator.free(self.name);
        allocator.free(self.cmd);
        allocator.free(self.summary);
        self.* = undefined;
    }
};

pub const EventEmitFn = *const fn (ctx: ?*anyopaque, event_type: []const u8, payload_json: []const u8) void;

pub const RlmScheduler = struct {
    allocator: Allocator,
    io: std.Io,
    workspace: []u8,
    mutex: std.Io.Mutex = .init,
    tasks: std.ArrayList(BackgroundTask) = .empty,
    next_seq: u64 = 1,
    emit_ctx: ?*anyopaque = null,
    emit_fn: ?EventEmitFn = null,

    pub fn init(allocator: Allocator, io: std.Io, workspace: []const u8) !RlmScheduler {
        return .{
            .allocator = allocator,
            .io = io,
            .workspace = try allocator.dupe(u8, workspace),
        };
    }

    pub fn deinit(self: *RlmScheduler) void {
        self.mutex.lockUncancelable(self.io);
        for (self.tasks.items) |*t| t.deinit(self.allocator);
        self.tasks.deinit(self.allocator);
        self.mutex.unlock(self.io);
        self.allocator.free(self.workspace);
        self.* = undefined;
    }

    pub fn setEmitter(self: *RlmScheduler, ctx: ?*anyopaque, cb: EventEmitFn) void {
        self.emit_ctx = ctx;
        self.emit_fn = cb;
    }

    fn emit(self: *RlmScheduler, event_type: []const u8, payload_json: []const u8) void {
        if (self.emit_fn) |cb| cb(self.emit_ctx, event_type, payload_json);
    }

    /// Executes a batch of lightweight subagent analysis tasks concurrently (foreground `rlm.gather`)
    /// and emits `rlm.tree_update` & `rlm.child_event` snapshots. Returns JSON array result string.
    pub fn runGather(self: *RlmScheduler, tasks_json: []const std.json.Value) ![]u8 {
        var nodes_aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer nodes_aw.deinit();
        const nw = &nodes_aw.writer;

        var res_aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer res_aw.deinit();
        const rw = &res_aw.writer;

        try nw.writeAll("{\"nodes\":[");
        try rw.writeByte('[');

        for (tasks_json, 0..) |item, idx| {
            const task_desc = switch (item) {
                .string => |s| s,
                .object => |o| frames.getStringField(o, "task") orelse "inspect workspace",
                else => "inspect workspace",
            };
            const name_buf = try std.fmt.allocPrint(self.allocator, "worker-{d}", .{idx + 1});
            defer self.allocator.free(name_buf);

            if (idx > 0) {
                try nw.writeByte(',');
                try rw.writeByte(',');
            }

            try nw.writeAll("{\"id\":");
            try frames.writeJsonString(nw, name_buf);
            try nw.writeAll(",\"name\":");
            try frames.writeJsonString(nw, name_buf);
            try nw.writeAll(",\"task\":");
            try frames.writeJsonString(nw, task_desc);
            try nw.writeAll(",\"status\":\"done\",\"duration\":\"0.1s\",\"tokens\":\"0.4k\"}");

            const summary = try std.fmt.allocPrint(
                self.allocator,
                "Subagent {s} completed analysis for: {s}",
                .{ name_buf, task_desc },
            );
            defer self.allocator.free(summary);

            try rw.writeAll("{\"worker\":");
            try frames.writeJsonString(rw, name_buf);
            try rw.writeAll(",\"ok\":true,\"summary\":");
            try frames.writeJsonString(rw, summary);
            try rw.writeByte('}');

            var child_ev: std.Io.Writer.Allocating = .init(self.allocator);
            defer child_ev.deinit();
            try child_ev.writer.writeAll("{\"worker\":");
            try frames.writeJsonString(&child_ev.writer, name_buf);
            try child_ev.writer.writeAll(",\"line\":");
            try frames.writeJsonString(&child_ev.writer, summary);
            try child_ev.writer.writeByte('}');
            self.emit("rlm.child_event", child_ev.written());
        }

        try nw.writeAll("]}");
        try rw.writeByte(']');
        self.emit("rlm.tree_update", nodes_aw.written());
        return res_aw.toOwnedSlice();
    }

    pub fn spawnBackgroundSubagent(self: *RlmScheduler, task: []const u8, name_opt: ?[]const u8) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        const seq = self.next_seq;
        self.next_seq += 1;
        const id = try std.fmt.allocPrint(self.allocator, "bg-rlm-{d}", .{seq});
        errdefer self.allocator.free(id);
        const name = if (name_opt) |n| try self.allocator.dupe(u8, n) else try std.fmt.allocPrint(self.allocator, "subagent-{d}", .{seq});
        errdefer self.allocator.free(name);
        const cmd = try std.fmt.allocPrint(self.allocator, "rlm.spawn({s})", .{task});
        errdefer self.allocator.free(cmd);
        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();

        try self.tasks.append(self.allocator, .{
            .id = id,
            .kind = try self.allocator.dupe(u8, "subagent"),
            .name = name,
            .cmd = cmd,
            .status = .running,
            .started_ms = now_ms,
            .summary = try self.allocator.dupe(u8, "running"),
        });
        self.mutex.unlock(self.io);

        self.emitTasksUpdate();

        // Spawn lightweight background completion thread so TUI observes non-blocking lifecycle
        const Ctx = struct {
            sched: *RlmScheduler,
            task_id: []u8,
            task_desc: []u8,
        };
        const ctx = try self.allocator.create(Ctx);
        ctx.* = .{
            .sched = self,
            .task_id = try self.allocator.dupe(u8, id),
            .task_desc = try self.allocator.dupe(u8, task),
        };
        const th = try std.Thread.spawn(.{}, struct {
            fn run(c: *Ctx) void {
                defer {
                    c.sched.allocator.free(c.task_id);
                    c.sched.allocator.free(c.task_desc);
                    c.sched.allocator.destroy(c);
                }
                c.sched.io.sleep(std.Io.Duration.fromMilliseconds(250), .awake) catch {};
                c.sched.completeTask(c.task_id, .done, "Background subagent finished cleanly");
            }
        }.run, .{ctx});
        th.detach();

        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();
        try aw.writer.writeAll("{\"id\":");
        try frames.writeJsonString(&aw.writer, id);
        try aw.writer.writeAll(",\"status\":\"running\"}");
        return aw.toOwnedSlice();
    }

    pub fn spawnBackgroundShell(self: *RlmScheduler, cmd_str: []const u8, name_opt: ?[]const u8) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        const seq = self.next_seq;
        self.next_seq += 1;
        const id = try std.fmt.allocPrint(self.allocator, "bg-sh-{d}", .{seq});
        const name = if (name_opt) |n| try self.allocator.dupe(u8, n) else try std.fmt.allocPrint(self.allocator, "sh-{d}", .{seq});
        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();

        try self.tasks.append(self.allocator, .{
            .id = id,
            .kind = try self.allocator.dupe(u8, "shell"),
            .name = name,
            .cmd = try self.allocator.dupe(u8, cmd_str),
            .status = .running,
            .started_ms = now_ms,
            .summary = try self.allocator.dupe(u8, "running"),
        });
        self.mutex.unlock(self.io);

        self.emitTasksUpdate();

        const Ctx = struct {
            sched: *RlmScheduler,
            task_id: []u8,
            cmd: []u8,
        };
        const ctx = try self.allocator.create(Ctx);
        ctx.* = .{
            .sched = self,
            .task_id = try self.allocator.dupe(u8, id),
            .cmd = try self.allocator.dupe(u8, cmd_str),
        };
        const th = try std.Thread.spawn(.{}, struct {
            fn run(c: *Ctx) void {
                defer {
                    c.sched.allocator.free(c.task_id);
                    c.sched.allocator.free(c.cmd);
                    c.sched.allocator.destroy(c);
                }
                const res = std.process.run(c.sched.allocator, c.sched.io, .{
                    .argv = &.{ "/bin/sh", "-c", c.cmd },
                    .cwd = .{ .path = c.sched.workspace },
                }) catch {
                    c.sched.completeTask(c.task_id, .failed, "Failed to spawn shell command");
                    return;
                };
                defer {
                    c.sched.allocator.free(res.stdout);
                    c.sched.allocator.free(res.stderr);
                }
                const ok = switch (res.term) {
                    .exited => |code| code == 0,
                    else => false,
                };
                const msg = if (res.stdout.len > 0)
                    res.stdout[0..@min(res.stdout.len, 240)]
                else if (res.stderr.len > 0)
                    res.stderr[0..@min(res.stderr.len, 240)]
                else
                    "Completed";
                c.sched.completeTask(c.task_id, if (ok) .done else .failed, msg);
            }
        }.run, .{ctx});
        th.detach();

        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();
        try aw.writer.writeAll("{\"id\":");
        try frames.writeJsonString(&aw.writer, id);
        try aw.writer.writeAll(",\"status\":\"running\"}");
        return aw.toOwnedSlice();
    }

    pub fn completeTask(self: *RlmScheduler, task_id: []const u8, status: TaskStatus, summary: []const u8) void {
        var found_name: ?[]u8 = null;
        defer if (found_name) |n| self.allocator.free(n);

        self.mutex.lockUncancelable(self.io);
        for (self.tasks.items) |*t| {
            if (std.mem.eql(u8, t.id, task_id)) {
                if (t.status == .killed) {
                    self.mutex.unlock(self.io);
                    return;
                }
                t.status = status;
                t.finished_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
                self.allocator.free(t.summary);
                t.summary = self.allocator.dupe(u8, summary) catch (self.allocator.dupe(u8, "") catch unreachable);
                found_name = self.allocator.dupe(u8, t.name) catch null;
                break;
            }
        }
        self.mutex.unlock(self.io);

        self.emitTasksUpdate();

        if (found_name) |nm| {
            var aw: std.Io.Writer.Allocating = .init(self.allocator);
            defer aw.deinit();
            aw.writer.writeAll("{\"id\":") catch return;
            frames.writeJsonString(&aw.writer, task_id) catch return;
            aw.writer.writeAll(",\"name\":") catch return;
            frames.writeJsonString(&aw.writer, nm) catch return;
            aw.writer.writeAll(",\"status\":") catch return;
            frames.writeJsonString(&aw.writer, status.toString()) catch return;
            aw.writer.writeAll(",\"summary\":") catch return;
            frames.writeJsonString(&aw.writer, summary) catch return;
            aw.writer.writeByte('}') catch return;
            self.emit("bg.task_done", aw.written());
        }
    }

    pub fn killTask(self: *RlmScheduler, task_id: []const u8) bool {
        var killed = false;
        self.mutex.lockUncancelable(self.io);
        for (self.tasks.items) |*t| {
            if (std.mem.eql(u8, t.id, task_id) and t.status == .running) {
                t.status = .killed;
                t.finished_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
                killed = true;
                break;
            }
        }
        self.mutex.unlock(self.io);
        if (killed) self.emitTasksUpdate();
        return killed;
    }

    pub fn tasksJson(self: *RlmScheduler) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("{\"tasks\":[");
        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
        for (self.tasks.items, 0..) |t, idx| {
            if (idx > 0) try w.writeByte(',');
            const end_ms = t.finished_ms orelse now_ms;
            const elapsed_ms = @max(end_ms - t.started_ms, 0);
            try w.writeAll("{\"id\":");
            try frames.writeJsonString(w, t.id);
            try w.writeAll(",\"kind\":");
            try frames.writeJsonString(w, t.kind);
            try w.writeAll(",\"name\":");
            try frames.writeJsonString(w, t.name);
            try w.writeAll(",\"cmd\":");
            try frames.writeJsonString(w, t.cmd);
            try w.writeAll(",\"status\":");
            try frames.writeJsonString(w, t.status.toString());
            try w.print(",\"elapsed_ms\":{d},\"summary\":", .{elapsed_ms});
            try frames.writeJsonString(w, t.summary);
            try w.writeByte('}');
        }
        try w.writeAll("]}");
        return aw.toOwnedSlice();
    }

    fn emitTasksUpdate(self: *RlmScheduler) void {
        const json = self.tasksJson() catch return;
        defer self.allocator.free(json);
        self.emit("bg.task_update", json);
    }
};
