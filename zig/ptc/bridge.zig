const std = @import("std");
const frames = @import("../protocol/frames.zig");
const HarnessManager = @import("../harness/harness.zig").HarnessManager;
const RlmScheduler = @import("../rlm/scheduler.zig").RlmScheduler;

const Allocator = std.mem.Allocator;

pub const BridgeEventFn = *const fn (ctx: ?*anyopaque, event_type: []const u8, payload_json: []const u8) void;

const PendingApproval = struct {
    call_id: []u8,
    decision: ?frames.ApprovalDecision = null,
    feedback: ?[]u8 = null,
};

const PendingExec = struct {
    req_id: []u8,
    done: bool = false,
    result_json: ?[]u8 = null,
};

const PendingVars = struct {
    req_id: []u8,
    done: bool = false,
    vars_json: ?[]u8 = null,
};

pub const PtcBridge = struct {
    allocator: Allocator,
    io: std.Io,
    workspace: []u8,
    python_script: []u8,
    harness: *HarnessManager,
    scheduler: *RlmScheduler,

    child: ?std.process.Child = null,
    reader_thread: ?std.Thread = null,
    ready: bool = false,
    stopped: bool = false,

    write_mutex: std.Io.Mutex = .init,
    state_mutex: std.Io.Mutex = .init,
    state_cond: std.Io.Condition = .init,

    mode: frames.PermissionMode = .ask,
    next_id: u64 = 1,

    pending_approvals: std.ArrayList(PendingApproval) = .empty,
    pending_execs: std.ArrayList(PendingExec) = .empty,
    pending_vars: std.ArrayList(PendingVars) = .empty,

    emit_ctx: ?*anyopaque = null,
    emit_fn: ?BridgeEventFn = null,

    pub fn init(
        allocator: Allocator,
        io: std.Io,
        workspace: []const u8,
        python_script: []const u8,
        harness: *HarnessManager,
        scheduler: *RlmScheduler,
    ) !PtcBridge {
        return .{
            .allocator = allocator,
            .io = io,
            .workspace = try allocator.dupe(u8, workspace),
            .python_script = try allocator.dupe(u8, python_script),
            .harness = harness,
            .scheduler = scheduler,
        };
    }

    pub fn deinit(self: *PtcBridge) void {
        self.stop();
        self.state_mutex.lockUncancelable(self.io);
        for (self.pending_approvals.items) |*a| {
            self.allocator.free(a.call_id);
            if (a.feedback) |fb| self.allocator.free(fb);
        }
        self.pending_approvals.deinit(self.allocator);
        for (self.pending_execs.items) |*e| {
            self.allocator.free(e.req_id);
            if (e.result_json) |rj| self.allocator.free(rj);
        }
        self.pending_execs.deinit(self.allocator);
        for (self.pending_vars.items) |*v| {
            self.allocator.free(v.req_id);
            if (v.vars_json) |vj| self.allocator.free(vj);
        }
        self.pending_vars.deinit(self.allocator);
        self.state_mutex.unlock(self.io);

        self.allocator.free(self.workspace);
        self.allocator.free(self.python_script);
        self.* = undefined;
    }

    pub fn setEmitter(self: *PtcBridge, ctx: ?*anyopaque, cb: BridgeEventFn) void {
        self.emit_ctx = ctx;
        self.emit_fn = cb;
    }

    fn emit(self: *PtcBridge, event_type: []const u8, payload_json: []const u8) void {
        if (self.emit_fn) |cb| cb(self.emit_ctx, event_type, payload_json);
    }

    pub fn setMode(self: *PtcBridge, mode: frames.PermissionMode) void {
        self.state_mutex.lockUncancelable(self.io);
        self.mode = mode;
        self.state_mutex.unlock(self.io);
    }

    pub fn getMode(self: *PtcBridge) frames.PermissionMode {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        return self.mode;
    }

    pub fn ensureStarted(self: *PtcBridge) !void {
        if (self.child != null) return;

        const child = try std.process.spawn(self.io, .{
            .argv = &.{ "python3", "-u", self.python_script },
            .cwd = .{ .path = self.workspace },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        self.child = child;
        self.stopped = false;
        self.reader_thread = try std.Thread.spawn(.{}, readerLoop, .{self});

        // Wait briefly for `ready` frame from Python runtime
        self.state_mutex.lockUncancelable(self.io);
        while (!self.ready and !self.stopped) {
            self.state_cond.waitUncancelable(self.io, &self.state_mutex);
        }
        self.state_mutex.unlock(self.io);
    }

    pub fn stop(self: *PtcBridge) void {
        self.state_mutex.lockUncancelable(self.io);
        self.stopped = true;
        // Unblock any pending approvals as rejected on shutdown
        for (self.pending_approvals.items) |*a| {
            if (a.decision == null) a.decision = .reject;
        }
        self.state_cond.broadcast(self.io);
        self.state_mutex.unlock(self.io);

        if (self.child != null) {
            self.sendRawLine("{\"type\":\"shutdown\",\"id\":\"shutdown\"}") catch {};
        }

        if (self.reader_thread) |th| {
            th.join();
            self.reader_thread = null;
        }

        if (self.child) |*ch| {
            _ = ch.wait(self.io) catch {};
            self.child = null;
        }
    }

    pub fn interrupt(self: *PtcBridge) void {
        self.sendRawLine("{\"type\":\"interrupt\",\"id\":\"int\"}") catch {};
    }

    pub fn resolveApproval(
        self: *PtcBridge,
        call_id: []const u8,
        decision: frames.ApprovalDecision,
        feedback: ?[]const u8,
    ) void {
        self.state_mutex.lockUncancelable(self.io);
        if (decision == .always) {
            self.mode = .auto_edit;
        }
        for (self.pending_approvals.items) |*a| {
            if (std.mem.eql(u8, a.call_id, call_id)) {
                a.decision = decision;
                if (feedback) |fb| {
                    a.feedback = self.allocator.dupe(u8, fb) catch null;
                }
                break;
            }
        }
        self.state_cond.broadcast(self.io);
        self.state_mutex.unlock(self.io);

        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        aw.writer.writeAll("{\"call_id\":") catch return;
        frames.writeJsonString(&aw.writer, call_id) catch return;
        aw.writer.writeAll(",\"decision\":") catch return;
        frames.writeJsonString(&aw.writer, switch (decision) {
            .allow => "allow",
            .always => "always",
            .reject => "reject",
        }) catch return;
        aw.writer.writeByte('}') catch return;
        self.emit("approval.resolved", aw.written());
    }

    /// Synchronously executes Python code on the persistent REPL worker and returns the JSON `exec_result` payload.
    pub fn execCode(self: *PtcBridge, code: []const u8) ![]u8 {
        try self.ensureStarted();

        self.state_mutex.lockUncancelable(self.io);
        const id_num = self.next_id;
        self.next_id += 1;
        const req_id = try std.fmt.allocPrint(self.allocator, "exec_{d}", .{id_num});
        try self.pending_execs.append(self.allocator, .{ .req_id = req_id });
        self.state_mutex.unlock(self.io);

        // Notify TUI that execution started
        {
            var start_aw: std.Io.Writer.Allocating = .init(self.allocator);
            defer start_aw.deinit();
            try start_aw.writer.writeAll("{\"id\":");
            try frames.writeJsonString(&start_aw.writer, req_id);
            try start_aw.writer.writeAll(",\"code\":");
            try frames.writeJsonString(&start_aw.writer, code);
            try start_aw.writer.writeByte('}');
            self.emit("ptc.exec_start", start_aw.written());
        }

        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        try aw.writer.writeAll("{\"type\":\"exec\",\"id\":");
        try frames.writeJsonString(&aw.writer, req_id);
        try aw.writer.writeAll(",\"code\":");
        try frames.writeJsonString(&aw.writer, code);
        try aw.writer.writeByte('}');
        try self.sendRawLine(aw.written());

        // Wait until exec_result arrives
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        while (!self.stopped) {
            for (self.pending_execs.items, 0..) |*item, idx| {
                if (std.mem.eql(u8, item.req_id, req_id) and item.done) {
                    const out_json = item.result_json orelse try self.allocator.dupe(u8, "{}");
                    self.allocator.free(item.req_id);
                    _ = self.pending_execs.orderedRemove(idx);
                    return out_json;
                }
            }
            self.state_cond.waitUncancelable(self.io, &self.state_mutex);
        }
        return error.BridgeStopped;
    }

    pub fn inspectVars(self: *PtcBridge) ![]u8 {
        try self.ensureStarted();

        self.state_mutex.lockUncancelable(self.io);
        const id_num = self.next_id;
        self.next_id += 1;
        const req_id = try std.fmt.allocPrint(self.allocator, "vars_{d}", .{id_num});
        try self.pending_vars.append(self.allocator, .{ .req_id = req_id });
        self.state_mutex.unlock(self.io);

        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        try aw.writer.writeAll("{\"type\":\"inspect_vars\",\"id\":");
        try frames.writeJsonString(&aw.writer, req_id);
        try aw.writer.writeByte('}');
        try self.sendRawLine(aw.written());

        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        while (!self.stopped) {
            for (self.pending_vars.items, 0..) |*item, idx| {
                if (std.mem.eql(u8, item.req_id, req_id) and item.done) {
                    const out_json = item.vars_json orelse try self.allocator.dupe(u8, "{\"vars\":[]}");
                    self.allocator.free(item.req_id);
                    _ = self.pending_vars.orderedRemove(idx);
                    return out_json;
                }
            }
            self.state_cond.waitUncancelable(self.io, &self.state_mutex);
        }
        return error.BridgeStopped;
    }

    fn sendRawLine(self: *PtcBridge, json_line: []const u8) !void {
        self.write_mutex.lockUncancelable(self.io);
        defer self.write_mutex.unlock(self.io);

        const ch = self.child orelse return error.NotRunning;
        const stdin_file = ch.stdin orelse return error.NoStdin;
        var write_buf: [4096]u8 = undefined;
        var fw = stdin_file.writer(self.io, &write_buf);
        try fw.interface.writeAll(json_line);
        try fw.interface.writeByte('\n');
        try fw.interface.flush();
    }

    fn readerLoop(self: *PtcBridge) void {
        const ch = self.child orelse return;
        const stdout_file = ch.stdout orelse return;
        var read_buf: [16 * 1024]u8 = undefined;
        var fr = stdout_file.reader(self.io, &read_buf);
        var line_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer line_buf.deinit();

        while (true) {
            line_buf.clearRetainingCapacity();
            const eof = blk: {
                _ = fr.interface.streamDelimiter(&line_buf.writer, '\n') catch |err| switch (err) {
                    error.EndOfStream => break :blk true,
                    else => break :blk true,
                };
                fr.interface.toss(1);
                break :blk false;
            };
            const trimmed = std.mem.trim(u8, line_buf.written(), " \r\t");
            if (trimmed.len > 0) {
                self.handlePythonLine(trimmed);
            }
            if (eof) break;
        }

        self.state_mutex.lockUncancelable(self.io);
        self.stopped = true;
        self.state_cond.broadcast(self.io);
        self.state_mutex.unlock(self.io);
    }

    fn handlePythonLine(self: *PtcBridge, line: []const u8) void {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        const msg_type = frames.getStringField(obj, "type") orelse return;

        if (std.mem.eql(u8, msg_type, "ready")) {
            self.state_mutex.lockUncancelable(self.io);
            self.ready = true;
            self.state_cond.broadcast(self.io);
            self.state_mutex.unlock(self.io);
            return;
        }

        if (std.mem.eql(u8, msg_type, "stream")) {
            self.emit("ptc.stdout_delta", line);
            return;
        }

        if (std.mem.eql(u8, msg_type, "vars_snapshot")) {
            const req_id = frames.getStringField(obj, "id") orelse "";
            const dup = self.allocator.dupe(u8, line) catch return;
            self.state_mutex.lockUncancelable(self.io);
            var matched = false;
            for (self.pending_vars.items) |*item| {
                if (std.mem.eql(u8, item.req_id, req_id) and !item.done) {
                    item.vars_json = dup;
                    item.done = true;
                    matched = true;
                    break;
                }
            }
            self.state_cond.broadcast(self.io);
            self.state_mutex.unlock(self.io);
            if (!matched) {
                self.emit("vars.snapshot", dup);
                self.allocator.free(dup);
            }
            return;
        }

        if (std.mem.eql(u8, msg_type, "exec_result")) {
            const req_id = frames.getStringField(obj, "id") orelse "";
            const dup = self.allocator.dupe(u8, line) catch return;
            self.emit("ptc.exec_end", dup);
            self.state_mutex.lockUncancelable(self.io);
            for (self.pending_execs.items) |*item| {
                if (std.mem.eql(u8, item.req_id, req_id) and !item.done) {
                    item.result_json = dup;
                    item.done = true;
                    self.state_cond.broadcast(self.io);
                    self.state_mutex.unlock(self.io);
                    return;
                }
            }
            self.state_mutex.unlock(self.io);
            self.allocator.free(dup);
            return;
        }

        if (std.mem.eql(u8, msg_type, "host_call")) {
            // Dispatch host_call on a detached thread so readerLoop keeps reading approvals/streams/interrupts!
            const raw_copy = self.allocator.dupe(u8, line) catch return;
            const Ctx = struct {
                bridge: *PtcBridge,
                json_line: []u8,
            };
            const ctx = self.allocator.create(Ctx) catch {
                self.allocator.free(raw_copy);
                return;
            };
            ctx.* = .{ .bridge = self, .json_line = raw_copy };
            const th = std.Thread.spawn(.{}, struct {
                fn run(c: *Ctx) void {
                    defer {
                        c.bridge.allocator.free(c.json_line);
                        c.bridge.allocator.destroy(c);
                    }
                    c.bridge.executeHostCallJson(c.json_line);
                }
            }.run, .{ctx}) catch {
                self.allocator.free(raw_copy);
                self.allocator.destroy(ctx);
                return;
            };
            th.detach();
        }
    }

    fn executeHostCallJson(self: *PtcBridge, raw_line: []const u8) void {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw_line, .{}) catch return;
        defer parsed.deinit();
        const obj = parsed.value.object;
        const call_id = frames.getStringField(obj, "id") orelse return;
        const tool = frames.getStringField(obj, "tool") orelse return;
        const args_val = obj.get("args") orelse return;
        if (args_val != .object) return;
        const args = args_val.object;

        const outcome = self.dispatchTool(call_id, tool, args) catch |err| {
            self.sendHostError(call_id, @errorName(err));
            return;
        };
        defer self.allocator.free(outcome);

        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        aw.writer.writeAll("{\"type\":\"host_result\",\"id\":") catch return;
        frames.writeJsonString(&aw.writer, call_id) catch return;
        aw.writer.writeAll(",\"ok\":true,\"result\":") catch return;
        aw.writer.writeAll(outcome) catch return;
        aw.writer.writeByte('}') catch return;
        self.sendRawLine(aw.written()) catch {};
    }

    fn sendHostError(self: *PtcBridge, call_id: []const u8, err_msg: []const u8) void {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        aw.writer.writeAll("{\"type\":\"host_result\",\"id\":") catch return;
        frames.writeJsonString(&aw.writer, call_id) catch return;
        aw.writer.writeAll(",\"ok\":false,\"error\":") catch return;
        frames.writeJsonString(&aw.writer, err_msg) catch return;
        aw.writer.writeByte('}') catch return;
        self.sendRawLine(aw.written()) catch {};
    }

    fn resolveWorkspacePath(self: *PtcBridge, rel: []const u8) ![]u8 {
        if (std.fs.path.isAbsolute(rel)) return self.allocator.dupe(u8, rel);
        return std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ self.workspace, rel });
    }

    fn waitForApproval(
        self: *PtcBridge,
        call_id: []const u8,
        kind: []const u8,
        target: []const u8,
        diff_text: []const u8,
        command_text: []const u8,
    ) !void {
        const cur_mode = self.getMode();
        if (cur_mode == .plan) return error.BlockedInPlanMode;
        if (cur_mode == .auto_edit and std.mem.startsWith(u8, kind, "edit")) return;

        self.state_mutex.lockUncancelable(self.io);
        try self.pending_approvals.append(self.allocator, .{
            .call_id = try self.allocator.dupe(u8, call_id),
        });
        self.state_mutex.unlock(self.io);

        // Emit approval.request to TUI
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("{\"call_id\":");
        try frames.writeJsonString(w, call_id);
        try w.writeAll(",\"kind\":");
        try frames.writeJsonString(w, kind);
        try w.writeAll(",\"path\":");
        try frames.writeJsonString(w, target);
        try w.writeAll(",\"diff\":");
        try frames.writeJsonString(w, diff_text);
        try w.writeAll(",\"command\":");
        try frames.writeJsonString(w, command_text);
        try w.writeByte('}');
        self.emit("approval.request", aw.written());

        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        while (true) {
            for (self.pending_approvals.items, 0..) |*a, idx| {
                if (std.mem.eql(u8, a.call_id, call_id) and a.decision != null) {
                    const dec = a.decision.?;
                    self.allocator.free(a.call_id);
                    if (a.feedback) |fb| self.allocator.free(fb);
                    _ = self.pending_approvals.orderedRemove(idx);
                    if (dec == .reject) return error.PermissionDeniedByUser;
                    return;
                }
            }
            if (self.stopped) return error.BridgeStopped;
            self.state_cond.waitUncancelable(self.io, &self.state_mutex);
        }
    }

    fn dispatchTool(self: *PtcBridge, call_id: []const u8, tool: []const u8, args: std.json.ObjectMap) ![]u8 {
        if (std.mem.eql(u8, tool, "fs.read")) {
            const rel = frames.getStringField(args, "path") orelse return error.MissingPath;
            const full = try self.resolveWorkspacePath(rel);
            defer self.allocator.free(full);
            const content = try std.Io.Dir.cwd().readFileAlloc(self.io, full, self.allocator, .limited(2 * 1024 * 1024));
            defer self.allocator.free(content);
            var aw: std.Io.Writer.Allocating = .init(self.allocator);
            errdefer aw.deinit();
            try frames.writeJsonString(&aw.writer, content);
            return aw.toOwnedSlice();
        }

        if (std.mem.eql(u8, tool, "fs.exists")) {
            const rel = frames.getStringField(args, "path") orelse return error.MissingPath;
            const full = try self.resolveWorkspacePath(rel);
            defer self.allocator.free(full);
            const exists = blk: {
                var f = std.Io.Dir.cwd().openFile(self.io, full, .{}) catch break :blk false;
                f.close(self.io);
                break :blk true;
            };
            return self.allocator.dupe(u8, if (exists) "true" else "false");
        }

        if (std.mem.eql(u8, tool, "fs.list")) {
            const rel = frames.getStringField(args, "path") orelse ".";
            const full = try self.resolveWorkspacePath(rel);
            defer self.allocator.free(full);
            var dir = try std.Io.Dir.cwd().openDir(self.io, full, .{ .iterate = true });
            defer dir.close(self.io);
            var aw: std.Io.Writer.Allocating = .init(self.allocator);
            errdefer aw.deinit();
            try aw.writer.writeByte('[');
            var it = dir.iterate();
            var first = true;
            while (try it.next(self.io)) |entry| {
                if (!first) try aw.writer.writeByte(',');
                first = false;
                try frames.writeJsonString(&aw.writer, entry.name);
            }
            try aw.writer.writeByte(']');
            return aw.toOwnedSlice();
        }

        if (std.mem.eql(u8, tool, "fs.write") or std.mem.eql(u8, tool, "edit.create")) {
            const rel = frames.getStringField(args, "path") orelse return error.MissingPath;
            const content = frames.getStringField(args, "content") orelse return error.MissingContent;
            const full = try self.resolveWorkspacePath(rel);
            defer self.allocator.free(full);

            const diff = try formatSingleBlockDiff(self.allocator, rel, "", content);
            defer self.allocator.free(diff);
            try self.waitForApproval(call_id, "edit.create", rel, diff, "");

            if (std.fs.path.dirname(full)) |parent| {
                try std.Io.Dir.cwd().createDirPath(self.io, parent);
            }
            var file = try std.Io.Dir.cwd().createFile(self.io, full, .{ .truncate = true });
            defer file.close(self.io);
            var buf: [4096]u8 = undefined;
            var fw = file.writer(self.io, &buf);
            try fw.interface.writeAll(content);
            try fw.interface.flush();
            return std.fmt.allocPrint(self.allocator, "{{\"ok\":true,\"bytes\":{d}}}", .{content.len});
        }

        if (std.mem.eql(u8, tool, "edit.replace")) {
            const rel = frames.getStringField(args, "path") orelse return error.MissingPath;
            const old_str = frames.getStringField(args, "old") orelse return error.MissingOld;
            const new_str = frames.getStringField(args, "new") orelse return error.MissingNew;
            const full = try self.resolveWorkspacePath(rel);
            defer self.allocator.free(full);

            const current = try std.Io.Dir.cwd().readFileAlloc(self.io, full, self.allocator, .limited(2 * 1024 * 1024));
            defer self.allocator.free(current);

            const idx = std.mem.indexOf(u8, current, old_str) orelse return error.TargetNotFound;
            const diff = try formatSingleBlockDiff(self.allocator, rel, old_str, new_str);
            defer self.allocator.free(diff);

            try self.waitForApproval(call_id, "edit.replace", rel, diff, "");

            var updated: std.Io.Writer.Allocating = .init(self.allocator);
            defer updated.deinit();
            try updated.writer.writeAll(current[0..idx]);
            try updated.writer.writeAll(new_str);
            try updated.writer.writeAll(current[idx + old_str.len ..]);

            var file = try std.Io.Dir.cwd().createFile(self.io, full, .{ .truncate = true });
            defer file.close(self.io);
            var buf: [4096]u8 = undefined;
            var fw = file.writer(self.io, &buf);
            try fw.interface.writeAll(updated.written());
            try fw.interface.flush();

            return self.allocator.dupe(u8, "{\"ok\":true,\"replaced\":1}");
        }

        if (std.mem.eql(u8, tool, "search.glob")) {
            const pattern = frames.getStringField(args, "pattern") orelse "*";
            const res = try std.process.run(self.allocator, self.io, .{
                .argv = &.{ "python3", "-c", "import glob,json,sys; print(json.dumps(sorted(glob.glob(sys.argv[1], recursive=True))[:200]))", pattern },
                .cwd = .{ .path = self.workspace },
            });
            defer {
                self.allocator.free(res.stdout);
                self.allocator.free(res.stderr);
            }
            const trimmed = std.mem.trim(u8, res.stdout, " \r\n\t");
            return self.allocator.dupe(u8, if (trimmed.len > 0) trimmed else "[]");
        }

        if (std.mem.eql(u8, tool, "search.rg")) {
            const query = frames.getStringField(args, "query") orelse "";
            const path = frames.getStringField(args, "path") orelse ".";
            const res = try std.process.run(self.allocator, self.io, .{
                .argv = &.{ "grep", "-rn", "--max-count=50", query, path },
                .cwd = .{ .path = self.workspace },
            });
            defer {
                self.allocator.free(res.stdout);
                self.allocator.free(res.stderr);
            }
            var aw: std.Io.Writer.Allocating = .init(self.allocator);
            errdefer aw.deinit();
            try aw.writer.writeByte('[');
            var it = std.mem.splitScalar(u8, res.stdout, '\n');
            var first = true;
            while (it.next()) |line| {
                const tr = std.mem.trim(u8, line, " \r\t");
                if (tr.len == 0) continue;
                if (!first) try aw.writer.writeByte(',');
                first = false;
                try aw.writer.writeAll("{\"match\":");
                try frames.writeJsonString(&aw.writer, tr);
                try aw.writer.writeByte('}');
            }
            try aw.writer.writeByte(']');
            return aw.toOwnedSlice();
        }

        if (std.mem.eql(u8, tool, "sh.run")) {
            const cmd = frames.getStringField(args, "cmd") orelse return error.MissingCmd;
            const cwd = frames.getStringField(args, "cwd");
            try self.waitForApproval(call_id, "sh.run", cwd orelse ".", "", cmd);

            const run_cwd = if (cwd) |c| try self.resolveWorkspacePath(c) else try self.allocator.dupe(u8, self.workspace);
            defer self.allocator.free(run_cwd);

            const res = try std.process.run(self.allocator, self.io, .{
                .argv = &.{ "/bin/sh", "-c", cmd },
                .cwd = .{ .path = run_cwd },
            });
            defer {
                self.allocator.free(res.stdout);
                self.allocator.free(res.stderr);
            }
            const exit_code: i64 = switch (res.term) {
                .exited => |c| @intCast(c),
                else => -1,
            };
            var aw: std.Io.Writer.Allocating = .init(self.allocator);
            errdefer aw.deinit();
            try aw.writer.print("{{\"exit_code\":{d},\"stdout\":", .{exit_code});
            try frames.writeJsonString(&aw.writer, res.stdout);
            try aw.writer.writeAll(",\"stderr\":");
            try frames.writeJsonString(&aw.writer, res.stderr);
            try aw.writer.writeByte('}');
            return aw.toOwnedSlice();
        }

        if (std.mem.eql(u8, tool, "sh.bg")) {
            const cmd = frames.getStringField(args, "cmd") orelse return error.MissingCmd;
            const name_opt = frames.getStringField(args, "name");
            return self.scheduler.spawnBackgroundShell(cmd, name_opt);
        }

        if (std.mem.eql(u8, tool, "rlm.gather")) {
            const tasks_val = args.get("tasks") orelse return error.MissingTasks;
            if (tasks_val != .array) return error.InvalidTasks;
            return self.scheduler.runGather(tasks_val.array.items);
        }

        if (std.mem.eql(u8, tool, "rlm.spawn")) {
            const task = frames.getStringField(args, "task") orelse return error.MissingTask;
            const name_opt = frames.getStringField(args, "name");
            return self.scheduler.spawnBackgroundSubagent(task, name_opt);
        }

        if (std.mem.eql(u8, tool, "harness.list_skills")) {
            var skills = try self.harness.discoverSkills();
            defer {
                for (skills.items) |*s| s.deinit(self.allocator);
                skills.deinit(self.allocator);
            }
            var aw: std.Io.Writer.Allocating = .init(self.allocator);
            errdefer aw.deinit();
            try aw.writer.writeByte('[');
            for (skills.items, 0..) |s, idx| {
                if (idx > 0) try aw.writer.writeByte(',');
                try aw.writer.writeAll("{\"name\":");
                try frames.writeJsonString(&aw.writer, s.name);
                try aw.writer.writeAll(",\"description\":");
                try frames.writeJsonString(&aw.writer, s.description);
                try aw.writer.writeByte('}');
            }
            try aw.writer.writeByte(']');
            return aw.toOwnedSlice();
        }

        if (std.mem.eql(u8, tool, "harness.read_memory")) {
            const mem = self.harness.readMemory();
            defer self.allocator.free(mem);
            var aw: std.Io.Writer.Allocating = .init(self.allocator);
            errdefer aw.deinit();
            try frames.writeJsonString(&aw.writer, mem);
            return aw.toOwnedSlice();
        }

        if (std.mem.eql(u8, tool, "harness.propose_refine")) {
            var props = try self.harness.buildRefineProposals(1);
            defer {
                for (props.items) |*p| p.deinit(self.allocator);
                props.deinit(self.allocator);
            }
            return self.harness.proposalsToJson(props.items);
        }

        return error.UnknownHostTool;
    }
};

pub fn formatSingleBlockDiff(allocator: Allocator, path: []const u8, old_text: []const u8, new_text: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.print("--- a/{s}\n+++ b/{s}\n@@ -1 +1 @@\n", .{ path, path });
    if (old_text.len > 0) {
        var old_it = std.mem.splitScalar(u8, old_text, '\n');
        while (old_it.next()) |line| {
            try w.print("-{s}\n", .{line});
        }
    }
    if (new_text.len > 0) {
        var new_it = std.mem.splitScalar(u8, new_text, '\n');
        while (new_it.next()) |line| {
            try w.print("+{s}\n", .{line});
        }
    }
    return aw.toOwnedSlice();
}

test "formatSingleBlockDiff generates unified diff" {
    const alloc = std.testing.allocator;
    const d = try formatSingleBlockDiff(alloc, "foo.txt", "hello", "world");
    defer alloc.free(d);
    try std.testing.expect(std.mem.indexOf(u8, d, "--- a/foo.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, d, "-hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, d, "+world") != null);
}
