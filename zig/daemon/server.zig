const std = @import("std");
const frames = @import("../protocol/frames.zig");
const SessionStore = @import("../session/store.zig").SessionStore;
const HarnessManager = @import("../harness/harness.zig").HarnessManager;
const RlmScheduler = @import("../rlm/scheduler.zig").RlmScheduler;
const PtcBridge = @import("../ptc/bridge.zig").PtcBridge;
const LlmClient = @import("../llm/responses.zig").Client;

const Allocator = std.mem.Allocator;

const ClientConn = struct {
    id: u64,
    stream: std.Io.net.Stream,
    io: std.Io,
    write_mutex: std.Io.Mutex = .init,
    attached_session: ?[]u8 = null,
    closed: bool = false,

    fn sendLine(self: *ClientConn, line: []const u8) bool {
        self.write_mutex.lockUncancelable(self.io);
        defer self.write_mutex.unlock(self.io);
        if (self.closed) return false;

        var write_buf: [8192]u8 = undefined;
        var sw = self.stream.writer(self.io, &write_buf);
        sw.interface.writeAll(line) catch {
            self.closed = true;
            return false;
        };
        if (line.len == 0 or line[line.len - 1] != '\n') {
            sw.interface.writeByte('\n') catch {
                self.closed = true;
                return false;
            };
        }
        sw.interface.flush() catch {
            self.closed = true;
            return false;
        };
        return true;
    }
};

pub const DaemonConfig = struct {
    socket_path: []const u8,
    home_dir: []const u8,
    workspace: []const u8,
    python_script: []const u8,
    base_url: []const u8,
    api_key: []const u8,
    model: []const u8,
};

pub const DaemonServer = struct {
    allocator: Allocator,
    io: std.Io,
    config: DaemonConfig,

    store: SessionStore,
    harness: HarnessManager,
    scheduler: RlmScheduler,
    ptc: PtcBridge,
    http_client: std.http.Client,

    clients_mutex: std.Io.Mutex = .init,
    clients: std.ArrayList(*ClientConn) = .empty,
    next_client_id: u64 = 1,

    seq_mutex: std.Io.Mutex = .init,
    next_seq: u64 = 1,
    active_session_id: []u8,

    config_mutex: std.Io.Mutex = .init,
    llm_base_url: []u8,
    llm_api_key: []u8,
    llm_model: []u8,

    server: ?std.Io.net.Server = null,
    stopping: std.atomic.Value(bool) = .init(false),

    pub fn init(allocator: Allocator, io: std.Io, config: DaemonConfig) !*DaemonServer {
        const self = try allocator.create(DaemonServer);
        errdefer allocator.destroy(self);

        var store = try SessionStore.init(allocator, io, config.home_dir);
        errdefer store.deinit();

        var harness = try HarnessManager.init(allocator, io, config.workspace, config.home_dir);
        errdefer harness.deinit();

        var scheduler = try RlmScheduler.init(allocator, io, config.workspace);
        errdefer scheduler.deinit();

        const default_sid = try allocator.dupe(u8, "sess-default");
        errdefer allocator.free(default_sid);

        const base_url_owned = try allocator.dupe(u8, config.base_url);
        errdefer allocator.free(base_url_owned);
        const api_key_owned = try allocator.dupe(u8, config.api_key);
        errdefer allocator.free(api_key_owned);
        const model_owned = try allocator.dupe(u8, config.model);
        errdefer allocator.free(model_owned);

        // Ensure default session exists
        const existing = store.readMeta(default_sid) catch null;
        if (existing) |*ex| {
            var m = ex.*;
            m.deinit(allocator);
        } else {
            var meta = try store.createSession(default_sid, "Default PTC Session", config.workspace, .ask);
            meta.deinit(allocator);
        }

        self.* = .{
            .allocator = allocator,
            .io = io,
            .config = config,
            .store = store,
            .harness = harness,
            .scheduler = scheduler,
            .ptc = undefined,
            .http_client = .{ .allocator = allocator, .io = io },
            .active_session_id = default_sid,
            .llm_base_url = base_url_owned,
            .llm_api_key = api_key_owned,
            .llm_model = model_owned,
        };

        self.loadPersistedConfig();

        self.ptc = try PtcBridge.init(
            allocator,
            io,
            config.workspace,
            config.python_script,
            &self.harness,
            &self.scheduler,
        );
        self.ptc.setEmitter(self, onSubsystemEvent);
        self.scheduler.setEmitter(self, onSubsystemEvent);

        return self;
    }

    pub fn deinit(self: *DaemonServer) void {
        self.stopping.store(true, .release);
        if (self.server) |*srv| {
            srv.deinit(self.io);
            self.server = null;
        }
        self.ptc.deinit();
        self.scheduler.deinit();
        self.harness.deinit();
        self.store.deinit();
        self.http_client.deinit();

        self.clients_mutex.lockUncancelable(self.io);
        for (self.clients.items) |c| {
            c.stream.close(self.io);
            if (c.attached_session) |s| self.allocator.free(s);
            self.allocator.destroy(c);
        }
        self.clients.deinit(self.allocator);
        self.clients_mutex.unlock(self.io);

        self.allocator.free(self.active_session_id);
        self.allocator.free(self.llm_base_url);
        self.allocator.free(self.llm_api_key);
        self.allocator.free(self.llm_model);
        self.allocator.destroy(self);
    }

    fn onSubsystemEvent(ctx: ?*anyopaque, event_type: []const u8, payload_json: []const u8) void {
        const self: *DaemonServer = @ptrCast(@alignCast(ctx.?));
        self.emitSessionEvent(self.currentSessionId(), event_type, payload_json, true);
    }

    fn currentSessionId(self: *DaemonServer) []const u8 {
        self.seq_mutex.lockUncancelable(self.io);
        defer self.seq_mutex.unlock(self.io);
        return self.active_session_id;
    }

    fn takeSeq(self: *DaemonServer) u64 {
        self.seq_mutex.lockUncancelable(self.io);
        defer self.seq_mutex.unlock(self.io);
        const s = self.next_seq;
        self.next_seq += 1;
        return s;
    }

    fn emitSessionEvent(
        self: *DaemonServer,
        session_id: []const u8,
        event_type: []const u8,
        payload_json: []const u8,
        persist: bool,
    ) void {
        const seq = self.takeSeq();
        const frame = frames.formatEnvelope(self.allocator, event_type, session_id, seq, payload_json) catch return;
        defer self.allocator.free(frame);

        if (persist) {
            self.store.appendEventLine(session_id, frame) catch {};
        }
        self.broadcastLine(frame);
    }

    fn broadcastLine(self: *DaemonServer, line: []const u8) void {
        self.clients_mutex.lockUncancelable(self.io);
        defer self.clients_mutex.unlock(self.io);
        for (self.clients.items) |c| {
            if (!c.closed) {
                _ = c.sendLine(line);
            }
        }
    }

    pub fn listenAndServe(self: *DaemonServer) !void {
        if (std.fs.path.dirname(self.config.socket_path)) |parent| {
            try std.Io.Dir.cwd().createDirPath(self.io, parent);
        }
        // Remove stale socket file if present
        std.Io.Dir.cwd().deleteFile(self.io, self.config.socket_path) catch {};

        const addr = try std.Io.net.UnixAddress.init(self.config.socket_path);
        self.server = try addr.listen(self.io, .{});

        // Write PID lock next to socket
        const pid_path = try std.fmt.allocPrint(self.allocator, "{s}.pid", .{self.config.socket_path});
        defer self.allocator.free(pid_path);
        var pid_file = std.Io.Dir.cwd().createFile(self.io, pid_path, .{ .truncate = true }) catch null;
        if (pid_file) |*pf| {
            defer pf.close(self.io);
            var pbuf: [64]u8 = undefined;
            const pid_str = std.fmt.bufPrint(&pbuf, "{d}\n", .{std.c.getpid()}) catch "";
            var wbuf: [128]u8 = undefined;
            var pw = pf.writer(self.io, &wbuf);
            pw.interface.writeAll(pid_str) catch {};
            pw.interface.flush() catch {};
        }

        while (!self.stopping.load(.acquire)) {
            const stream = self.server.?.accept(self.io) catch |err| {
                if (self.stopping.load(.acquire)) break;
                std.log.err("accept error: {s}", .{@errorName(err)});
                continue;
            };
            const conn = try self.allocator.create(ClientConn);
            self.clients_mutex.lockUncancelable(self.io);
            const cid = self.next_client_id;
            self.next_client_id += 1;
            conn.* = .{
                .id = cid,
                .stream = stream,
                .io = self.io,
            };
            try self.clients.append(self.allocator, conn);
            self.clients_mutex.unlock(self.io);

            const th = std.Thread.spawn(.{}, clientLoop, .{ self, conn }) catch {
                self.removeClient(conn);
                continue;
            };
            th.detach();
        }
    }

    fn removeClient(self: *DaemonServer, conn: *ClientConn) void {
        conn.closed = true;
        conn.stream.close(self.io);
        self.clients_mutex.lockUncancelable(self.io);
        for (self.clients.items, 0..) |c, idx| {
            if (c.id == conn.id) {
                _ = self.clients.orderedRemove(idx);
                break;
            }
        }
        self.clients_mutex.unlock(self.io);
        if (conn.attached_session) |s| self.allocator.free(s);
        self.allocator.destroy(conn);
    }

    fn clientLoop(self: *DaemonServer, conn: *ClientConn) void {
        defer self.removeClient(conn);

        var read_buf: [16 * 1024]u8 = undefined;
        var sr = conn.stream.reader(self.io, &read_buf);
        var line_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer line_buf.deinit();

        while (!self.stopping.load(.acquire)) {
            line_buf.clearRetainingCapacity();
            const eof = blk: {
                _ = sr.interface.streamDelimiter(&line_buf.writer, '\n') catch break :blk true;
                sr.interface.toss(1);
                break :blk false;
            };
            const trimmed = std.mem.trim(u8, line_buf.written(), " \r\t");
            if (trimmed.len > 0) {
                self.handleClientFrame(conn, trimmed);
            }
            if (eof) break;
        }
    }

    fn sendToClient(self: *DaemonServer, conn: *ClientConn, session_id: ?[]const u8, msg_type: []const u8, payload_json: []const u8) void {
        const frame = frames.formatEnvelope(self.allocator, msg_type, session_id, self.takeSeq(), payload_json) catch return;
        defer self.allocator.free(frame);
        _ = conn.sendLine(frame);
    }

    fn handleClientFrame(self: *DaemonServer, conn: *ClientConn, raw_json: []const u8) void {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw_json, .{}) catch {
            self.sendToClient(conn, null, "error", "{\"message\":\"Invalid JSON command\"}");
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        const cmd_type = frames.getStringField(obj, "type") orelse return;
        const payload = if (obj.get("payload")) |p| (if (p == .object) p.object else obj) else obj;

        if (std.mem.eql(u8, cmd_type, "session.create")) {
            const title = frames.getStringField(payload, "title") orelse "New PTC Session";
            const ts = std.Io.Clock.real.now(self.io).toMilliseconds();
            const sid = if (frames.getStringField(payload, "session_id")) |explicit_id|
                self.allocator.dupe(u8, explicit_id) catch return
            else
                std.fmt.allocPrint(self.allocator, "sess-{x}", .{@as(u64, @intCast(@max(ts, 1)))}) catch return;
            defer self.allocator.free(sid);

            var meta = self.store.createSession(sid, title, self.config.workspace, self.ptc.getMode()) catch return;
            defer meta.deinit(self.allocator);

            self.setActiveSession(sid);
            self.attachClientToSession(conn, sid);
            self.sendSnapshotToClient(conn, sid);
            return;
        }

        if (std.mem.eql(u8, cmd_type, "session.attach")) {
            const req_sid = frames.getStringField(payload, "session_id") orelse self.currentSessionId();
            const sid = if (std.mem.eql(u8, req_sid, "latest")) self.currentSessionId() else req_sid;
            self.setActiveSession(sid);
            self.attachClientToSession(conn, sid);
            self.replaySessionToClient(conn, sid);
            self.sendSnapshotToClient(conn, sid);
            return;
        }

        if (std.mem.eql(u8, cmd_type, "session.list")) {
            var list = self.store.listSessions() catch return;
            defer {
                for (list.items) |*m| m.deinit(self.allocator);
                list.deinit(self.allocator);
            }
            var aw: std.Io.Writer.Allocating = .init(self.allocator);
            defer aw.deinit();
            const w = &aw.writer;
            w.writeAll("{\"sessions\":[") catch return;
            for (list.items, 0..) |m, idx| {
                if (idx > 0) w.writeByte(',') catch return;
                w.writeAll("{\"id\":") catch return;
                frames.writeJsonString(w, m.id) catch return;
                w.writeAll(",\"title\":") catch return;
                frames.writeJsonString(w, m.title) catch return;
                w.writeAll(",\"mode\":") catch return;
                frames.writeJsonString(w, m.mode.toString()) catch return;
                w.print(",\"event_count\":{d},\"attached\":{s}}}", .{
                    m.event_count,
                    if (std.mem.eql(u8, m.id, self.currentSessionId())) "true" else "false",
                }) catch return;
            }
            w.writeAll("]}") catch return;
            self.sendToClient(conn, self.currentSessionId(), "session.list_result", aw.written());
            return;
        }

        if (std.mem.eql(u8, cmd_type, "session.clear")) {
            const req_sid = frames.getStringField(payload, "session_id") orelse self.currentSessionId();
            const sid = self.allocator.dupe(u8, req_sid) catch return;
            defer self.allocator.free(sid);

            self.store.clearEvents(sid) catch |err| {
                var err_aw: std.Io.Writer.Allocating = .init(self.allocator);
                defer err_aw.deinit();
                err_aw.writer.print("{{\"message\":\"Failed to clear session: {s}\"}}", .{@errorName(err)}) catch return;
                self.sendToClient(conn, sid, "error", err_aw.written());
                return;
            };
            self.emitSessionEvent(sid, "session.cleared", "{}", false);
            return;
        }

        if (std.mem.eql(u8, cmd_type, "mode.set")) {
            const m_str = frames.getStringField(payload, "mode") orelse return;
            const mode = frames.PermissionMode.fromString(m_str) orelse return;
            self.ptc.setMode(mode);
            var aw: std.Io.Writer.Allocating = .init(self.allocator);
            defer aw.deinit();
            aw.writer.writeAll("{\"mode\":") catch return;
            frames.writeJsonString(&aw.writer, mode.toString()) catch return;
            aw.writer.writeByte('}') catch return;
            self.emitSessionEvent(self.currentSessionId(), "mode.changed", aw.written(), true);
            return;
        }

        if (std.mem.eql(u8, cmd_type, "approval.resolve")) {
            const call_id = frames.getStringField(payload, "call_id") orelse return;
            const dec_s = frames.getStringField(payload, "decision") orelse return;
            const dec = frames.ApprovalDecision.fromString(dec_s) orelse return;
            const fb = frames.getStringField(payload, "feedback");
            self.ptc.resolveApproval(call_id, dec, fb);
            return;
        }

        if (std.mem.eql(u8, cmd_type, "stream.interrupt")) {
            self.ptc.interrupt();
            self.emitSessionEvent(self.currentSessionId(), "daemon.status", "{\"state\":\"idle\"}", false);
            return;
        }

        if (std.mem.eql(u8, cmd_type, "vars.request")) {
            const vars_json = self.ptc.inspectVars() catch "{\"vars\":[]}";
            defer self.allocator.free(vars_json);
            self.sendToClient(conn, self.currentSessionId(), "vars.snapshot", vars_json);
            return;
        }

        if (std.mem.eql(u8, cmd_type, "bg.list")) {
            const json = self.scheduler.tasksJson() catch "{\"tasks\":[]}";
            defer self.allocator.free(json);
            self.sendToClient(conn, self.currentSessionId(), "bg.task_update", json);
            return;
        }

        if (std.mem.eql(u8, cmd_type, "bg.kill")) {
            const task_id = frames.getStringField(payload, "task_id") orelse return;
            _ = self.scheduler.killTask(task_id);
            return;
        }

        if (std.mem.eql(u8, cmd_type, "compact.run")) {
            self.emitSessionEvent(
                self.currentSessionId(),
                "compact.summary",
                "{\"summary\":\"Earlier turns compacted; persistent Python variables preserved.\"}",
                true,
            );
            return;
        }

        if (std.mem.eql(u8, cmd_type, "refine.run")) {
            var ev_lines = self.store.loadEventLines(self.currentSessionId()) catch return;
            defer {
                for (ev_lines.items) |l| self.allocator.free(l);
                ev_lines.deinit(self.allocator);
            }
            var props = self.harness.buildRefineProposals(ev_lines.items.len) catch return;
            defer {
                for (props.items) |*p| p.deinit(self.allocator);
                props.deinit(self.allocator);
            }
            const json = self.harness.proposalsToJson(props.items) catch return;
            defer self.allocator.free(json);
            self.sendToClient(conn, self.currentSessionId(), "harness.refine_proposal", json);
            return;
        }

        if (std.mem.eql(u8, cmd_type, "refine.apply")) {
            const target = frames.getStringField(payload, "target") orelse return;
            const content = frames.getStringField(payload, "content") orelse return;
            self.harness.applyProposalContent(target, content) catch return;
            self.sendSkillsUpdate();
            return;
        }

        if (std.mem.eql(u8, cmd_type, "config.get")) {
            const cfg_json = self.configSnapshotJson() catch return;
            defer self.allocator.free(cfg_json);
            self.sendToClient(conn, self.currentSessionId(), "config.snapshot", cfg_json);
            return;
        }

        if (std.mem.eql(u8, cmd_type, "config.set")) {
            self.updateLlmConfig(
                frames.getStringField(payload, "base_url"),
                frames.getStringField(payload, "api_key"),
                frames.getStringField(payload, "model"),
            );
            const cfg_json = self.configSnapshotJson() catch return;
            defer self.allocator.free(cfg_json);
            self.emitSessionEvent(self.currentSessionId(), "config.snapshot", cfg_json, false);
            self.sendSnapshotToClient(conn, self.currentSessionId());
            return;
        }

        if (std.mem.eql(u8, cmd_type, "prompt.submit")) {
            const text = frames.getStringField(payload, "text") orelse return;
            const sid = self.allocator.dupe(u8, self.currentSessionId()) catch return;
            const text_dup = self.allocator.dupe(u8, text) catch {
                self.allocator.free(sid);
                return;
            };

            const Ctx = struct {
                srv: *DaemonServer,
                sid: []u8,
                prompt: []u8,
            };
            const ctx = self.allocator.create(Ctx) catch {
                self.allocator.free(sid);
                self.allocator.free(text_dup);
                return;
            };
            ctx.* = .{ .srv = self, .sid = sid, .prompt = text_dup };

            const th = std.Thread.spawn(.{}, struct {
                fn run(c: *Ctx) void {
                    defer {
                        c.srv.allocator.free(c.sid);
                        c.srv.allocator.free(c.prompt);
                        c.srv.allocator.destroy(c);
                    }
                    c.srv.processPromptTurn(c.sid, c.prompt);
                }
            }.run, .{ctx}) catch {
                self.allocator.free(sid);
                self.allocator.free(text_dup);
                self.allocator.destroy(ctx);
                return;
            };
            th.detach();
            return;
        }
    }

    fn processPromptTurn(self: *DaemonServer, sid: []const u8, prompt: []const u8) void {
        // Persist & broadcast user message
        {
            var aw: std.Io.Writer.Allocating = .init(self.allocator);
            defer aw.deinit();
            aw.writer.writeAll("{\"text\":") catch return;
            frames.writeJsonString(&aw.writer, prompt) catch return;
            aw.writer.writeByte('}') catch return;
            self.emitSessionEvent(sid, "user.message", aw.written(), true);
        }

        self.emitSessionEvent(sid, "daemon.status", "{\"state\":\"running\"}", false);
        defer self.emitSessionEvent(sid, "daemon.status", "{\"state\":\"idle\"}", false);

        const trimmed = std.mem.trim(u8, prompt, " \r\n\t");
        if (trimmed.len > 1 and trimmed[0] == '!') {
            // Direct PTC Python execution shortcut: `!<python code>`
            const code = trimmed[1..];
            const res_json = self.ptc.execCode(code) catch |err| {
                var err_aw: std.Io.Writer.Allocating = .init(self.allocator);
                defer err_aw.deinit();
                err_aw.writer.print("{{\"message\":\"PTC exec failed: {s}\"}}", .{@errorName(err)}) catch return;
                self.emitSessionEvent(sid, "error", err_aw.written(), true);
                return;
            };
            defer self.allocator.free(res_json);
            return;
        }

        // Snapshot current LLM config under mutex and invoke Responses API client
        self.config_mutex.lockUncancelable(self.io);
        const cur_base = self.allocator.dupe(u8, self.llm_base_url) catch {
            self.config_mutex.unlock(self.io);
            return;
        };
        const cur_key = self.allocator.dupe(u8, self.llm_api_key) catch {
            self.allocator.free(cur_base);
            self.config_mutex.unlock(self.io);
            return;
        };
        const cur_model = self.allocator.dupe(u8, self.llm_model) catch {
            self.allocator.free(cur_base);
            self.allocator.free(cur_key);
            self.config_mutex.unlock(self.io);
            return;
        };
        self.config_mutex.unlock(self.io);
        defer {
            self.allocator.free(cur_base);
            self.allocator.free(cur_key);
            self.allocator.free(cur_model);
        }

        var client = LlmClient.init(
            self.allocator,
            &self.http_client,
            cur_base,
            cur_key,
            cur_model,
        );
        var resp_id: ?[]u8 = null;
        defer if (resp_id) |rid| self.allocator.free(rid);

        const HookCtx = struct { srv: *DaemonServer, sid: []const u8 };
        var hook_ctx = HookCtx{ .srv = self, .sid = sid };

        var action = client.runTurn(
            prompt,
            "You are zig-agent, a persistent Python PTC-first coding assistant. Prefer using python_repl with preloaded fs, edit, search, sh, rlm, harness.",
            null,
            &resp_id,
            .{
                .ctx = &hook_ctx,
                .on_reasoning = struct {
                    fn cb(c: ?*anyopaque, delta: []const u8) void {
                        const hc: *HookCtx = @ptrCast(@alignCast(c.?));
                        var aw: std.Io.Writer.Allocating = .init(hc.srv.allocator);
                        defer aw.deinit();
                        aw.writer.writeAll("{\"delta\":") catch return;
                        frames.writeJsonString(&aw.writer, delta) catch return;
                        aw.writer.writeByte('}') catch return;
                        hc.srv.emitSessionEvent(hc.sid, "llm.reasoning_delta", aw.written(), false);
                    }
                }.cb,
                .on_text = struct {
                    fn cb(c: ?*anyopaque, delta: []const u8) void {
                        const hc: *HookCtx = @ptrCast(@alignCast(c.?));
                        var aw: std.Io.Writer.Allocating = .init(hc.srv.allocator);
                        defer aw.deinit();
                        aw.writer.writeAll("{\"delta\":") catch return;
                        frames.writeJsonString(&aw.writer, delta) catch return;
                        aw.writer.writeByte('}') catch return;
                        hc.srv.emitSessionEvent(hc.sid, "llm.text_delta", aw.written(), false);
                    }
                }.cb,
            },
        ) catch |err| {
            var err_aw: std.Io.Writer.Allocating = .init(self.allocator);
            defer err_aw.deinit();
            err_aw.writer.print("{{\"message\":\"LLM request failed: {s}\"}}", .{@errorName(err)}) catch return;
            self.emitSessionEvent(sid, "error", err_aw.written(), true);
            return;
        };
        defer action.deinit(self.allocator);

        switch (action) {
            .ptc_code => |code| {
                const res = self.ptc.execCode(code) catch return;
                self.allocator.free(res);
            },
            .text_reply => |txt| {
                var aw: std.Io.Writer.Allocating = .init(self.allocator);
                defer aw.deinit();
                aw.writer.writeAll("{\"text\":") catch return;
                frames.writeJsonString(&aw.writer, txt) catch return;
                aw.writer.writeByte('}') catch return;
                self.emitSessionEvent(sid, "llm.text_done", aw.written(), true);
            },
            .error_msg => |em| {
                var aw: std.Io.Writer.Allocating = .init(self.allocator);
                defer aw.deinit();
                aw.writer.writeAll("{\"message\":") catch return;
                frames.writeJsonString(&aw.writer, em) catch return;
                aw.writer.writeByte('}') catch return;
                self.emitSessionEvent(sid, "error", aw.written(), true);
            },
        }
    }

    fn setActiveSession(self: *DaemonServer, sid: []const u8) void {
        self.seq_mutex.lockUncancelable(self.io);
        defer self.seq_mutex.unlock(self.io);
        if (std.mem.eql(u8, self.active_session_id, sid)) return;
        const dup = self.allocator.dupe(u8, sid) catch return;
        self.allocator.free(self.active_session_id);
        self.active_session_id = dup;
    }

    fn attachClientToSession(self: *DaemonServer, conn: *ClientConn, sid: []const u8) void {
        if (conn.attached_session) |old| self.allocator.free(old);
        conn.attached_session = self.allocator.dupe(u8, sid) catch null;
    }

    fn replaySessionToClient(self: *DaemonServer, conn: *ClientConn, sid: []const u8) void {
        var lines = self.store.loadEventLines(sid) catch return;
        defer {
            for (lines.items) |l| self.allocator.free(l);
            lines.deinit(self.allocator);
        }
        for (lines.items) |l| {
            _ = conn.sendLine(l);
        }
    }

    fn sendSnapshotToClient(self: *DaemonServer, conn: *ClientConn, sid: []const u8) void {
        var skills = self.harness.discoverSkills() catch return;
        defer {
            for (skills.items) |*s| s.deinit(self.allocator);
            skills.deinit(self.allocator);
        }
        self.config_mutex.lockUncancelable(self.io);
        const cur_model = self.allocator.dupe(u8, self.llm_model) catch {
            self.config_mutex.unlock(self.io);
            return;
        };
        self.config_mutex.unlock(self.io);
        defer self.allocator.free(cur_model);

        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        aw.writer.writeAll("{\"session_id\":") catch return;
        frames.writeJsonString(&aw.writer, sid) catch return;
        aw.writer.writeAll(",\"mode\":") catch return;
        frames.writeJsonString(&aw.writer, self.ptc.getMode().toString()) catch return;
        aw.writer.writeAll(",\"model\":") catch return;
        frames.writeJsonString(&aw.writer, cur_model) catch return;
        aw.writer.print(",\"skills_count\":{d}}}", .{skills.items.len}) catch return;
        self.sendToClient(conn, sid, "session.snapshot", aw.written());
    }

    fn configFilePath(self: *DaemonServer) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}/config.json", .{self.config.home_dir});
    }

    fn loadPersistedConfig(self: *DaemonServer) void {
        const path = self.configFilePath() catch return;
        defer self.allocator.free(path);
        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(64 * 1024)) catch return;
        defer self.allocator.free(raw);
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        self.updateLlmConfigMemoryOnly(
            frames.getStringField(obj, "base_url"),
            frames.getStringField(obj, "api_key"),
            frames.getStringField(obj, "model"),
        );
    }

    fn updateLlmConfigMemoryOnly(
        self: *DaemonServer,
        base_url: ?[]const u8,
        api_key: ?[]const u8,
        model: ?[]const u8,
    ) void {
        self.config_mutex.lockUncancelable(self.io);
        defer self.config_mutex.unlock(self.io);

        if (base_url) |v| {
            const tr = std.mem.trim(u8, v, " \r\n\t");
            if (tr.len > 0) {
                const dup = self.allocator.dupe(u8, tr) catch return;
                self.allocator.free(self.llm_base_url);
                self.llm_base_url = dup;
            }
        }
        if (api_key) |v| {
            const tr = std.mem.trim(u8, v, " \r\n\t");
            if (tr.len > 0) {
                const dup = self.allocator.dupe(u8, tr) catch return;
                self.allocator.free(self.llm_api_key);
                self.llm_api_key = dup;
            }
        }
        if (model) |v| {
            const tr = std.mem.trim(u8, v, " \r\n\t");
            if (tr.len > 0) {
                const dup = self.allocator.dupe(u8, tr) catch return;
                self.allocator.free(self.llm_model);
                self.llm_model = dup;
            }
        }
    }

    fn updateLlmConfig(
        self: *DaemonServer,
        base_url: ?[]const u8,
        api_key: ?[]const u8,
        model: ?[]const u8,
    ) void {
        self.updateLlmConfigMemoryOnly(base_url, api_key, model);
        self.savePersistedConfig();
    }

    fn savePersistedConfig(self: *DaemonServer) void {
        const path = self.configFilePath() catch return;
        defer self.allocator.free(path);

        self.config_mutex.lockUncancelable(self.io);
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        aw.writer.writeAll("{\"base_url\":") catch {
            self.config_mutex.unlock(self.io);
            aw.deinit();
            return;
        };
        frames.writeJsonString(&aw.writer, self.llm_base_url) catch {
            self.config_mutex.unlock(self.io);
            aw.deinit();
            return;
        };
        aw.writer.writeAll(",\"api_key\":") catch {
            self.config_mutex.unlock(self.io);
            aw.deinit();
            return;
        };
        frames.writeJsonString(&aw.writer, self.llm_api_key) catch {
            self.config_mutex.unlock(self.io);
            aw.deinit();
            return;
        };
        aw.writer.writeAll(",\"model\":") catch {
            self.config_mutex.unlock(self.io);
            aw.deinit();
            return;
        };
        frames.writeJsonString(&aw.writer, self.llm_model) catch {
            self.config_mutex.unlock(self.io);
            aw.deinit();
            return;
        };
        aw.writer.writeAll("}\n") catch {
            self.config_mutex.unlock(self.io);
            aw.deinit();
            return;
        };
        self.config_mutex.unlock(self.io);
        defer aw.deinit();

        var file = std.Io.Dir.cwd().createFile(self.io, path, .{ .truncate = true }) catch return;
        defer file.close(self.io);
        var buf: [4096]u8 = undefined;
        var fw = file.writer(self.io, &buf);
        fw.interface.writeAll(aw.written()) catch return;
        fw.interface.flush() catch return;
    }

    fn configSnapshotJson(self: *DaemonServer) ![]u8 {
        self.config_mutex.lockUncancelable(self.io);
        defer self.config_mutex.unlock(self.io);

        var masked_buf: [32]u8 = undefined;
        const masked: []const u8 = if (self.llm_api_key.len == 0)
            ""
        else if (self.llm_api_key.len <= 8)
            "****"
        else
            std.fmt.bufPrint(&masked_buf, "{s}...{s}", .{
                self.llm_api_key[0..3],
                self.llm_api_key[self.llm_api_key.len - 4 ..],
            }) catch "****";

        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("{\"base_url\":");
        try frames.writeJsonString(w, self.llm_base_url);
        try w.writeAll(",\"model\":");
        try frames.writeJsonString(w, self.llm_model);
        try w.print(",\"has_api_key\":{s},\"api_key_masked\":", .{if (self.llm_api_key.len > 0) "true" else "false"});
        try frames.writeJsonString(w, masked);
        try w.writeByte('}');
        return aw.toOwnedSlice();
    }

    fn sendSkillsUpdate(self: *DaemonServer) void {
        var skills = self.harness.discoverSkills() catch return;
        defer {
            for (skills.items) |*s| s.deinit(self.allocator);
            skills.deinit(self.allocator);
        }
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        aw.writer.print("{{\"skills_count\":{d}}}", .{skills.items.len}) catch return;
        self.emitSessionEvent(self.currentSessionId(), "harness.skills_update", aw.written(), false);
    }
};
