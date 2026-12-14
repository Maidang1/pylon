const std = @import("std");
const frames = @import("../../core/protocol/frames.zig");
const process = @import("../../core/process.zig");
const TaskGroup = @import("../../core/tasks.zig").TaskGroup;
const jsonrpc = @import("jsonrpc.zig");
const stdio_mod = @import("stdio.zig");
const http_mod = @import("http.zig");

const Allocator = std.mem.Allocator;

pub const MAX_RESULT_BYTES = 8 * 1024 * 1024;
pub const HANDSHAKE_TIMEOUT_MS = 30_000;
pub const CANCEL_NOTIFY_TIMEOUT_MS = 2_000;

pub const ToolInfo = struct {
    name: []u8,
    description: []u8,
    input_schema_json: []u8,
    output_schema_json: ?[]u8 = null,
    read_only: bool = false,

    pub fn deinit(self: *ToolInfo, a: Allocator) void {
        a.free(self.name);
        a.free(self.description);
        a.free(self.input_schema_json);
        if (self.output_schema_json) |o| a.free(o);
        self.* = undefined;
    }

    pub fn dupe(self: *const ToolInfo, a: Allocator) !ToolInfo {
        const name = try a.dupe(u8, self.name);
        errdefer a.free(name);
        const desc = try a.dupe(u8, self.description);
        errdefer a.free(desc);
        const in_schema = try a.dupe(u8, self.input_schema_json);
        errdefer a.free(in_schema);
        const out_schema = if (self.output_schema_json) |o| try a.dupe(u8, o) else null;
        return .{
            .name = name,
            .description = desc,
            .input_schema_json = in_schema,
            .output_schema_json = out_schema,
            .read_only = self.read_only,
        };
    }
};

pub const TransportConfig = union(enum) {
    stdio: struct {
        argv: []const []const u8,
        cwd: []const u8,
        base_env: ?*const std.process.Environ.Map = null,
        env: []const stdio_mod.EnvPair = &.{},
    },
    http: struct {
        url: []const u8,
        headers: []const http_mod.Header = &.{},
        oauth_path: ?[]const u8 = null,
        oauth_required: bool = false,
    },
};

pub const Callbacks = struct {
    pub const Context = struct { entry: *anyopaque, generation: u64 };
    ctx: Context,
    on_tools_changed: *const fn (ctx: Context) void,
    on_log: *const fn (ctx: Context, line: []const u8) void,
    on_transport_exit: *const fn (ctx: Context, exit_code: i64, stderr_tail: []const u8) void,
};

pub const ConnectResult = union(enum) {
    ok: std.ArrayList(ToolInfo),
    err: []u8,
};

pub const CallOutcome = union(enum) {
    ok: []u8,
    err: []u8,

    pub fn deinit(self: *CallOutcome, a: Allocator) void {
        switch (self.*) {
            .ok, .err => |m| a.free(m),
        }
        self.* = undefined;
    }
};

pub const McpClient = struct {
    allocator: Allocator,
    io: std.Io,
    tasks: *TaskGroup,
    workspace_uri: []u8,
    callbacks: Callbacks,

    next_id: std.atomic.Value(u64) = .init(1),
    pending: jsonrpc.PendingTable,
    stdio: ?*stdio_mod.StdioTransport = null,
    http: ?*http_mod.HttpTransport = null,
    closed: std.atomic.Value(bool) = .init(false),
    refreshing_grant: std.atomic.Value(bool) = .init(false),

    // Guarded by the registry mutex. Includes the handshake and catalog refreshes.
    active_calls: usize = 0,

    pub fn create(
        allocator: Allocator,
        io: std.Io,
        tasks: *TaskGroup,
        workspace_path: []const u8,
        callbacks: Callbacks,
    ) !*McpClient {
        const self = try allocator.create(McpClient);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .tasks = tasks,
            .workspace_uri = try std.fmt.allocPrint(allocator, "file://{s}", .{workspace_path}),
            .callbacks = callbacks,
            .pending = jsonrpc.PendingTable.init(allocator, io),
        };
        return self;
    }

    pub fn connect(self: *McpClient, cfg: TransportConfig) !ConnectResult {
        const allocator = self.allocator;
        const io = self.io;
        const tasks = self.tasks;
        if (self.closed.load(.acquire)) return error.ClientClosed;
        switch (cfg) {
            .stdio => |s| {
                self.stdio = stdio_mod.StdioTransport.spawn(
                    allocator,
                    io,
                    tasks,
                    s.argv,
                    s.cwd,
                    s.base_env,
                    s.env,
                    .{
                        .ctx = self,
                        .on_line = onStdioLine,
                        .on_exit = onStdioExit,
                    },
                ) catch |err| {
                    const dir = std.Io.Dir.cwd().statFile(io, s.cwd, .{}) catch |dir_err| {
                        return .{ .err = try allocator.print("Cannot use MCP cwd `{s}`: {s}", .{ s.cwd, @errorName(dir_err) }) };
                    };
                    if (dir.kind != .directory) return .{ .err = try allocator.print("MCP cwd `{s}` is not a directory", .{s.cwd}) };
                    const msg = if (err == error.FileNotFound)
                        try std.fmt.allocPrint(allocator, "command `{s}` not found", .{s.argv[0]})
                    else
                        try std.fmt.allocPrint(allocator, "failed to spawn `{s}`: {s}", .{ s.argv[0], @errorName(err) });
                    return .{ .err = msg };
                };
            },
            .http => |h| {
                self.http = http_mod.HttpTransport.init(allocator, io, tasks, h.url, h.headers, h.oauth_path, h.oauth_required, &self.closed) catch |err| {
                    return .{ .err = try std.fmt.allocPrint(allocator, "HTTP init failed: {s}", .{@errorName(err)}) };
                };
                if (self.http.?.oauth_cache) |*cache| cache.refreshing = &self.refreshing_grant;
            },
        }

        // Handshake: initialize -> notifications/initialized -> tools/list
        const init_params =
            \\{"protocolVersion":"2025-03-26","capabilities":{"roots":{"listChanged":false}},"clientInfo":{"name":"pylon","version":"0.1.0"}}
        ;
        var init_res = self.sendRpc("initialize", init_params, HANDSHAKE_TIMEOUT_MS, null) catch |err| {
            const msg = self.formatTransportError("initialize", err) catch try allocator.dupe(u8, @errorName(err));
            return .{ .err = msg };
        };
        defer init_res.deinit(allocator);
        switch (init_res) {
            .result => |res_json| {
                if (self.http) |http| {
                    if (std.json.parseFromSlice(std.json.Value, allocator, res_json, .{})) |parsed| {
                        defer parsed.deinit();
                        if (parsed.value == .object) {
                            if (frames.getStringField(parsed.value.object, "protocolVersion")) |ver| {
                                http.setProtocolVersion(ver);
                            }
                        }
                    } else |_| {}
                }
            },
            .rpc_err => |e| {
                const msg = try std.fmt.allocPrint(allocator, "initialize failed ({d}): {s}", .{ e.code, e.message });
                return .{ .err = msg };
            },
            .transport_err => |m| {
                const msg = try allocator.dupe(u8, m);
                return .{ .err = msg };
            },
        }

        self.sendNotification("notifications/initialized", "{}") catch |err| {
            const msg = self.formatTransportError("notifications/initialized", err) catch try allocator.dupe(u8, @errorName(err));
            return .{ .err = msg };
        };

        var diagnostic: ?[]u8 = null;
        const tools_list = self.listTools(&diagnostic) catch |err| {
            const msg = diagnostic orelse (self.formatTransportError("tools/list", err) catch try allocator.dupe(u8, @errorName(err)));
            return .{ .err = msg };
        };
        return .{ .ok = tools_list };
    }

    fn formatTransportError(self: *McpClient, stage: []const u8, err: anyerror) ![]u8 {
        if (self.stdio) |st| {
            const tail = st.stderrTailDup() catch try self.allocator.dupe(u8, "");
            defer self.allocator.free(tail);
            const tr = std.mem.trim(u8, tail, " \r\n\t");
            if (tr.len > 0) {
                return std.fmt.allocPrint(self.allocator, "{s} failed ({s}): {s}", .{ stage, @errorName(err), tr });
            }
        }
        if (self.http) |h| {
            if (h.lastErrorDup()) |detail| {
                defer self.allocator.free(detail);
                return std.fmt.allocPrint(self.allocator, "{s} failed ({s})", .{ stage, detail });
            }
        }
        return std.fmt.allocPrint(self.allocator, "{s} failed: {s}", .{ stage, @errorName(err) });
    }

    fn destroyTransport(self: *McpClient) void {
        if (self.stdio) |st| {
            st.closeAndDestroy();
            self.stdio = null;
        }
        if (self.http) |h| {
            self.http = null;
            h.closeSession();
            h.deinit();
        }
    }

    pub fn interrupt(self: *McpClient, reason: []const u8) void {
        self.closed.store(true, .release);
        self.pending.failAll(reason);
    }

    pub fn closeAndDestroy(self: *McpClient) void {
        self.interrupt("MCP client closed");
        self.destroyTransport();
        self.pending.deinit();
        self.allocator.free(self.workspace_uri);
        self.allocator.destroy(self);
    }

    pub fn stderrTailDup(self: *McpClient) ![]u8 {
        if (self.stdio) |st| return st.stderrTailDup();
        return self.allocator.dupe(u8, "");
    }

    pub fn listTools(self: *McpClient, diagnostic: ?*?[]u8) !std.ArrayList(ToolInfo) {
        const a = self.allocator;
        var out: std.ArrayList(ToolInfo) = .empty;
        errdefer {
            for (out.items) |*t| t.deinit(a);
            out.deinit(a);
        }
        var cursors: std.ArrayList([]u8) = .empty;
        defer {
            for (cursors.items) |cursor| a.free(cursor);
            cursors.deinit(a);
        }
        while (true) {
            const params = if (cursors.getLastOrNull()) |c| blk: {
                var o = try frames.JsonObject.init(a);
                defer o.deinit();
                try o.str("cursor", c);
                break :blk try o.finish();
            } else try a.dupe(u8, "{}");
            defer a.free(params);

            var res = try self.sendRpc("tools/list", params, HANDSHAKE_TIMEOUT_MS, null);
            defer res.deinit(a);
            const res_json = switch (res) {
                .result => |s| s,
                .rpc_err => |e| {
                    std.log.warn("MCP tools/list RPC error {d}: {s}", .{ e.code, e.message });
                    if (diagnostic) |out_msg| out_msg.* = std.fmt.allocPrint(a, "tools/list failed ({d}): {s}", .{ e.code, e.message }) catch null;
                    return error.RpcError;
                },
                .transport_err => |m| {
                    if (diagnostic) |out_msg| out_msg.* = std.fmt.allocPrint(a, "tools/list failed: {s}", .{m}) catch null;
                    return error.TransportFailed;
                },
            };

            var parsed = try std.json.parseFromSlice(std.json.Value, a, res_json, .{});
            defer parsed.deinit();
            if (parsed.value != .object) return error.InvalidToolsResponse;
            const obj = parsed.value.object;
            if (obj.get("tools")) |tv| {
                if (tv == .array) {
                    for (tv.array.items) |item| {
                        if (item != .object) continue;
                        const to = item.object;
                        const name = frames.getStringField(to, "name") orelse continue;
                        const desc = frames.getStringField(to, "description") orelse "";
                        const in_schema = if (to.get("inputSchema")) |sv|
                            try frames.stringifyValue(a, sv)
                        else
                            try a.dupe(u8, "{\"type\":\"object\",\"properties\":{}}");
                        errdefer a.free(in_schema);

                        const out_schema: ?[]u8 = if (to.get("outputSchema")) |ov|
                            try frames.stringifyValue(a, ov)
                        else
                            null;
                        errdefer if (out_schema) |os| a.free(os);

                        var read_only = false;
                        if (frames.getObjectField(to, "annotations")) |ann| {
                            read_only = frames.getBoolField(ann, "readOnlyHint") orelse false;
                        }

                        const name_dup = try a.dupe(u8, name);
                        errdefer a.free(name_dup);
                        const desc_dup = try a.dupe(u8, desc);
                        try out.append(a, .{
                            .name = name_dup,
                            .description = desc_dup,
                            .input_schema_json = in_schema,
                            .output_schema_json = out_schema,
                            .read_only = read_only,
                        });
                    }
                }
            }

            const next = obj.get("nextCursor") orelse break;
            if (next == .null) break;
            if (next != .string or next.string.len == 0) return error.InvalidToolsCursor;
            for (cursors.items) |seen| if (std.mem.eql(u8, seen, next.string)) return error.RepeatedToolsCursor;
            if (cursors.items.len + 1 >= 25) return error.TooManyToolPages;
            try cursors.ensureUnusedCapacity(a, 1);
            cursors.appendAssumeCapacity(try a.dupe(u8, next.string));
        }
        return out;
    }

    pub fn callTool(
        self: *McpClient,
        tool_name: []const u8,
        args_json: []const u8,
        timeout_ms: u64,
        cancel_token: ?*process.CancelToken,
    ) !CallOutcome {
        const a = self.allocator;
        var o = try frames.JsonObject.init(a);
        defer o.deinit();
        try o.str("name", tool_name);
        try o.raw("arguments", if (args_json.len > 0) args_json else "{}");
        const params = try o.finish();
        defer a.free(params);

        var res = self.sendRpc("tools/call", params, timeout_ms, cancel_token) catch |err| switch (err) {
            error.OAuthRefreshCancelled => return .{ .err = try a.dupe(u8, "Interrupted by user during MCP OAuth refresh") },
            error.OAuthRefreshTimedOut => return .{ .err = try a.dupe(u8, "MCP OAuth refresh timed out") },
            error.Cancelled => return .{ .err = try a.dupe(u8, "Interrupted by user") },
            error.TimedOut => {
                const secs = @max(timeout_ms / 1000, 1);
                return .{ .err = try std.fmt.allocPrint(a, "timed out after {d}s", .{secs}) };
            },
            error.InvalidSession => return error.InvalidSession,
            error.ClientClosed => return .{ .err = try a.dupe(u8, "MCP connection closed") },
            else => {
                if (self.http) |h| {
                    if (h.lastErrorDup()) |detail| return .{ .err = detail };
                }
                return .{ .err = try std.fmt.allocPrint(a, "MCP call failed: {s}", .{@errorName(err)}) };
            },
        };
        defer res.deinit(a);

        switch (res) {
            .result => |raw| {
                if (raw.len > MAX_RESULT_BYTES) {
                    return .{ .err = try std.fmt.allocPrint(a, "MCP tool result exceeds 8MB limit ({d} bytes)", .{raw.len}) };
                }
                return .{ .ok = try a.dupe(u8, raw) };
            },
            .rpc_err => |e| return .{ .err = try std.fmt.allocPrint(a, "MCP error ({d}): {s}", .{ e.code, e.message }) },
            .transport_err => |m| return .{ .err = try a.dupe(u8, m) },
        }
    }

    fn budget(self: *McpClient, ms: u64, token: ?*process.CancelToken) @import("budget.zig").Budget {
        return .init(self.io, ms, token, &self.closed);
    }

    fn sendRpc(
        self: *McpClient,
        method: []const u8,
        params_json: ?[]const u8,
        timeout_ms: u64,
        cancel_token: ?*process.CancelToken,
    ) !jsonrpc.Outcome {
        const a = self.allocator;
        const id = self.next_id.fetchAdd(1, .monotonic);
        const req = try jsonrpc.buildRequest(a, id, method, params_json);
        defer a.free(req);

        try self.pending.register(id);
        errdefer self.pending.remove(id);
        if (self.closed.load(.acquire)) return error.ClientClosed;

        if (self.stdio) |st| {
            const limit = self.budget(timeout_ms, cancel_token);
            try st.sendLine(req, limit);
            // A cancellation can arrive after the newline is written, before
            // the budget check at the start of the response wait.
            const outcome = if (limit.remaining(self.io)) |ms|
                self.pending.wait(id, ms, cancel_token)
            else |err|
                err;
            return outcome catch |err| {
                if (err == error.Cancelled or err == error.TimedOut) {
                    self.sendCancelledNotification(id, if (err == error.Cancelled) "user interrupted" else "timed out");
                }
                return err;
            };
        }

        if (self.http) |http| {
            const started = std.Io.Clock.awake.now(self.io);
            var sent = false;
            const outcome = http.post(req, timeout_ms, cancel_token, .{ .ctx = self, .on_message = onHttpMessage }, &sent) catch |err| {
                if (sent and (err == error.Cancelled or err == error.TimedOut)) {
                    self.sendCancelledNotification(id, if (err == error.Cancelled) "user interrupted" else "timed out");
                }
                return err;
            };
            const elapsed: u64 = @intCast(@max(started.durationTo(std.Io.Clock.awake.now(self.io)).toMilliseconds(), 0));
            const remaining = timeout_ms -| elapsed;
            if (outcome == .accepted_empty) {
                return self.pending.wait(id, @min(50, remaining), cancel_token) catch |err| switch (err) {
                    error.TimedOut => .{ .transport_err = try a.dupe(u8, "MCP HTTP server returned 202/204 without an inline response (GET SSE channel is not supported)") },
                    else => err,
                };
            }
            return self.pending.wait(id, remaining, cancel_token);
        }

        return error.NotConnected;
    }

    fn sendNotification(self: *McpClient, method: []const u8, params_json: ?[]const u8) !void {
        const msg = try jsonrpc.buildNotification(self.allocator, method, params_json);
        defer self.allocator.free(msg);
        if (self.stdio) |st| return st.sendLine(msg, self.budget(HANDSHAKE_TIMEOUT_MS, null));
        if (self.http) |http| {
            _ = try http.post(msg, HANDSHAKE_TIMEOUT_MS, null, .{ .ctx = self, .on_message = onHttpMessage }, null);
        }
    }

    fn sendCancelledNotification(self: *McpClient, id: u64, reason: []const u8) void {
        var o = frames.JsonObject.init(self.allocator) catch return;
        defer o.deinit();
        o.int("requestId", @intCast(id)) catch return;
        o.str("reason", reason) catch return;
        const params = o.finish() catch return;
        defer self.allocator.free(params);
        const msg = jsonrpc.buildNotification(self.allocator, "notifications/cancelled", params) catch return;
        defer self.allocator.free(msg);
        if (self.stdio) |st| {
            // The caller has already timed out or cancelled. Bound this best-effort write.
            st.sendLine(msg, self.budget(25, null)) catch {};
        } else if (self.http) |http| {
            http.postBestEffort(msg, CANCEL_NOTIFY_TIMEOUT_MS, .{ .ctx = self, .on_message = onHttpMessage });
        }
    }

    fn onStdioLine(ctx: ?*anyopaque, line: []const u8) void {
        const self: *McpClient = @ptrCast(@alignCast(ctx.?));
        self.handleMessage(line);
    }

    fn onHttpMessage(ctx: ?*anyopaque, line: []const u8) void {
        const self: *McpClient = @ptrCast(@alignCast(ctx.?));
        self.handleMessage(line);
    }

    fn onStdioExit(ctx: ?*anyopaque, exit_code: i64, stderr_tail: []const u8) void {
        const self: *McpClient = @ptrCast(@alignCast(ctx.?));
        const tr = std.mem.trim(u8, stderr_tail, " \r\n\t");
        const reason = if (tr.len > 0)
            std.fmt.allocPrint(self.allocator, "server exited (code {d}): {s}", .{ exit_code, tr }) catch null
        else
            std.fmt.allocPrint(self.allocator, "server exited (code {d})", .{exit_code}) catch null;
        defer if (reason) |r| self.allocator.free(r);
        const closing = self.closed.swap(true, .acq_rel);
        self.pending.failAll(reason orelse "server exited");
        if (!closing) {
            self.callbacks.on_transport_exit(self.callbacks.ctx, exit_code, stderr_tail);
        }
    }

    fn handleMessage(self: *McpClient, line: []const u8) void {
        const a = self.allocator;
        var inc = (jsonrpc.parseMessage(a, line) catch return) orelse return;
        switch (inc) {
            .response => |*r| {
                const id = r.id;
                const outcome = r.outcome;
                // Transfer ownership of outcome to pending table.
                r.outcome = .{ .result = &.{} };
                self.pending.resolve(id, outcome);
            },
            .notification => |*n| {
                defer inc.deinit(a);
                if (std.mem.eql(u8, n.method, "notifications/tools/list_changed")) {
                    if (!self.closed.load(.acquire)) {
                        self.callbacks.on_tools_changed(self.callbacks.ctx);
                    }
                } else if (std.mem.eql(u8, n.method, "notifications/message")) {
                    const log_line = formatLogNotification(a, n.params_json) catch return;
                    defer a.free(log_line);
                    self.callbacks.on_log(self.callbacks.ctx, log_line);
                }
            },
            .request => |*q| {
                defer inc.deinit(a);
                self.handleServerRequest(q.raw_id_json, q.method);
            },
        }
    }

    fn handleServerRequest(self: *McpClient, raw_id_json: []const u8, method: []const u8) void {
        const a = self.allocator;
        const reply = if (std.mem.eql(u8, method, "ping"))
            jsonrpc.buildResponse(a, raw_id_json, "{}")
        else if (std.mem.eql(u8, method, "roots/list")) blk: {
            var root_o = frames.JsonObject.init(a) catch return;
            defer root_o.deinit();
            root_o.str("uri", self.workspace_uri) catch return;
            root_o.str("name", "workspace") catch return;
            const root_json = root_o.finish() catch return;
            defer a.free(root_json);
            const params = std.fmt.allocPrint(a, "{{\"roots\":[{s}]}}", .{root_json}) catch return;
            defer a.free(params);
            break :blk jsonrpc.buildResponse(a, raw_id_json, params);
        } else jsonrpc.buildErrorResponse(a, raw_id_json, -32601, "Method not supported by client");

        const line = reply catch return;
        defer a.free(line);
        if (self.stdio) |st| {
            st.sendLine(line, self.budget(CANCEL_NOTIFY_TIMEOUT_MS, null)) catch {};
        } else if (self.http) |http| {
            http.postBestEffort(line, CANCEL_NOTIFY_TIMEOUT_MS, .{ .ctx = self, .on_message = onHttpMessage });
        }
    }
};

fn formatLogNotification(a: Allocator, params_json: []const u8) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, a, params_json, .{}) catch return a.dupe(u8, params_json);
    defer parsed.deinit();
    if (parsed.value != .object) return a.dupe(u8, params_json);
    const obj = parsed.value.object;
    const level = frames.getStringField(obj, "level") orelse "info";
    const logger = frames.getStringField(obj, "logger") orelse "";
    const data_str = if (obj.get("data")) |dv| switch (dv) {
        .string => |s| try a.dupe(u8, s),
        else => try frames.stringifyValue(a, dv),
    } else try a.dupe(u8, "");
    defer a.free(data_str);
    if (logger.len > 0) {
        return std.fmt.allocPrint(a, "[{s}] {s}: {s}\n", .{ level, logger, data_str });
    }
    return std.fmt.allocPrint(a, "[{s}] {s}\n", .{ level, data_str });
}
