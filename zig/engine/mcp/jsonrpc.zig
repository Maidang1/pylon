const std = @import("std");
const frames = @import("../../core/protocol/frames.zig");
const shell = @import("../../core/process.zig");

const Allocator = std.mem.Allocator;

pub const RpcError = struct {
    code: i64,
    message: []u8,

    pub fn deinit(self: *RpcError, a: Allocator) void {
        a.free(self.message);
        self.* = undefined;
    }
};

pub const Outcome = union(enum) {
    result: []u8,
    rpc_err: RpcError,
    transport_err: []u8,

    pub fn deinit(self: *Outcome, a: Allocator) void {
        switch (self.*) {
            .result => |s| a.free(s),
            .rpc_err => |*e| e.deinit(a),
            .transport_err => |s| a.free(s),
        }
        self.* = undefined;
    }
};

pub const Incoming = union(enum) {
    response: struct {
        id: u64,
        outcome: Outcome,
    },
    request: struct {
        raw_id_json: []u8,
        method: []u8,
        params_json: []u8,
    },
    notification: struct {
        method: []u8,
        params_json: []u8,
    },

    pub fn deinit(self: *Incoming, a: Allocator) void {
        switch (self.*) {
            .response => |*r| r.outcome.deinit(a),
            .request => |*q| {
                a.free(q.raw_id_json);
                a.free(q.method);
                a.free(q.params_json);
            },
            .notification => |*n| {
                a.free(n.method);
                a.free(n.params_json);
            },
        }
        self.* = undefined;
    }
};

pub fn buildRequest(a: Allocator, id: u64, method: []const u8, params_json: ?[]const u8) ![]u8 {
    var o = try frames.JsonObject.init(a);
    defer o.deinit();
    try o.str("jsonrpc", "2.0");
    try o.int("id", @intCast(id));
    try o.str("method", method);
    if (params_json) |p| try o.raw("params", p);
    return o.finish();
}

pub fn buildNotification(a: Allocator, method: []const u8, params_json: ?[]const u8) ![]u8 {
    var o = try frames.JsonObject.init(a);
    defer o.deinit();
    try o.str("jsonrpc", "2.0");
    try o.str("method", method);
    if (params_json) |p| try o.raw("params", p);
    return o.finish();
}

pub fn buildResponse(a: Allocator, raw_id_json: []const u8, result_json: []const u8) ![]u8 {
    var o = try frames.JsonObject.init(a);
    defer o.deinit();
    try o.str("jsonrpc", "2.0");
    try o.raw("id", raw_id_json);
    try o.raw("result", result_json);
    return o.finish();
}

pub fn buildErrorResponse(a: Allocator, raw_id_json: []const u8, code: i64, message: []const u8) ![]u8 {
    var err_o = try frames.JsonObject.init(a);
    defer err_o.deinit();
    try err_o.int("code", code);
    try err_o.str("message", message);
    const err_json = try err_o.finish();
    defer a.free(err_json);

    var o = try frames.JsonObject.init(a);
    defer o.deinit();
    try o.str("jsonrpc", "2.0");
    try o.raw("id", raw_id_json);
    try o.raw("error", err_json);
    return o.finish();
}

pub fn parseMessage(a: Allocator, raw: []const u8) !?Incoming {
    var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;

    if (frames.getStringField(obj, "method")) |method| {
        const params_json = if (obj.get("params")) |pv|
            try frames.stringifyValue(a, pv)
        else
            try a.dupe(u8, "{}");
        errdefer a.free(params_json);

        if (obj.get("id")) |id_val| {
            const raw_id = try frames.stringifyValue(a, id_val);
            errdefer a.free(raw_id);
            const m_dup = try a.dupe(u8, method);
            return .{ .request = .{
                .raw_id_json = raw_id,
                .method = m_dup,
                .params_json = params_json,
            } };
        }
        const m_dup = try a.dupe(u8, method);
        return .{ .notification = .{
            .method = m_dup,
            .params_json = params_json,
        } };
    }

    const id_int = frames.getIntField(obj, "id") orelse return null;
    if (id_int < 0) return null;
    const id: u64 = @intCast(id_int);

    if (obj.get("error")) |ev| {
        const code: i64 = if (ev == .object) (frames.getIntField(ev.object, "code") orelse -32603) else -32603;
        const msg: []const u8 = if (ev == .object) (frames.getStringField(ev.object, "message") orelse "MCP RPC error") else "MCP RPC error";
        return .{ .response = .{
            .id = id,
            .outcome = .{ .rpc_err = .{
                .code = code,
                .message = try a.dupe(u8, msg),
            } },
        } };
    }

    const res_val = obj.get("result") orelse std.json.Value{ .object = .empty };
    const res_json = try frames.stringifyValue(a, res_val);
    return .{ .response = .{
        .id = id,
        .outcome = .{ .result = res_json },
    } };
}

pub const PendingTable = struct {
    allocator: Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    slots: std.ArrayList(*Slot) = .empty,

    const Slot = struct {
        id: u64,
        done: bool = false,
        abandoned: bool = false,
        outcome: ?Outcome = null,
        event: std.Io.Event = .unset,
    };

    pub fn init(allocator: Allocator, io: std.Io) PendingTable {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *PendingTable) void {
        self.mutex.lockUncancelable(self.io);
        for (self.slots.items) |slot| {
            if (slot.outcome) |*o| o.deinit(self.allocator);
            self.allocator.destroy(slot);
        }
        self.slots.deinit(self.allocator);
        self.mutex.unlock(self.io);
        self.* = undefined;
    }

    pub fn register(self: *PendingTable, id: u64) !void {
        const slot = try self.allocator.create(Slot);
        errdefer self.allocator.destroy(slot);
        slot.* = .{ .id = id };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.slots.append(self.allocator, slot);
    }

    pub fn resolve(self: *PendingTable, id: u64, outcome_in: Outcome) void {
        var outcome = outcome_in;
        self.mutex.lockUncancelable(self.io);
        for (self.slots.items) |slot| {
            if (slot.id == id and !slot.done) {
                slot.outcome = outcome;
                slot.done = true;
                slot.event.set(self.io);
                self.mutex.unlock(self.io);
                return;
            }
        }
        self.mutex.unlock(self.io);
        outcome.deinit(self.allocator);
    }

    pub fn failAll(self: *PendingTable, reason: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        for (self.slots.items) |slot| {
            if (slot.done) continue;
            const dup = self.allocator.dupe(u8, reason) catch continue;
            slot.outcome = .{ .transport_err = dup };
            slot.done = true;
            slot.event.set(self.io);
        }
        self.mutex.unlock(self.io);
    }

    pub fn remove(self: *PendingTable, id: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.slots.items, 0..) |slot, i| {
            if (slot.id == id) {
                _ = self.slots.swapRemove(i);
                if (slot.outcome) |*o| o.deinit(self.allocator);
                self.allocator.destroy(slot);
                return;
            }
        }
    }

    pub fn wait(self: *PendingTable, id: u64, timeout_ms: u64, cancel_token: ?*shell.CancelToken) !Outcome {
        const start = std.Io.Clock.awake.now(self.io);
        while (true) {
            const slot_ptr: ?*Slot = blk: {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                for (self.slots.items, 0..) |slot, i| {
                    if (slot.id != id) continue;
                    if (slot.done) {
                        _ = self.slots.swapRemove(i);
                        const out = slot.outcome.?;
                        self.allocator.destroy(slot);
                        return out;
                    }
                    break :blk slot;
                }
                return error.UnknownPendingId;
            };
            if (cancel_token) |tok| {
                if (tok.isCancelled()) {
                    self.remove(id);
                    return error.Cancelled;
                }
            }
            const elapsed: u64 = @intCast(@max(start.durationTo(std.Io.Clock.awake.now(self.io)).toMilliseconds(), 0));
            if (elapsed >= timeout_ms) {
                self.remove(id);
                return error.TimedOut;
            }
            const slice_ms: i64 = @intCast(@min(25, timeout_ms - elapsed));
            _ = slot_ptr.?.event.waitTimeout(self.io, .{ .duration = .{ .raw = .fromMilliseconds(slice_ms), .clock = .awake } }) catch {};
        }
    }
};

test "jsonrpc builds and parses requests, notifications, responses, and errors" {
    const a = std.testing.allocator;
    const req = try buildRequest(a, 7, "tools/call", "{\"name\":\"echo\"}");
    defer a.free(req);
    var in1 = (try parseMessage(a, req)).?;
    defer in1.deinit(a);
    try std.testing.expect(in1 == .request);
    try std.testing.expectEqualStrings("7", in1.request.raw_id_json);
    try std.testing.expectEqualStrings("tools/call", in1.request.method);

    const notif = try buildNotification(a, "notifications/tools/list_changed", null);
    defer a.free(notif);
    var in2 = (try parseMessage(a, notif)).?;
    defer in2.deinit(a);
    try std.testing.expect(in2 == .notification);
    try std.testing.expectEqualStrings("notifications/tools/list_changed", in2.notification.method);

    const resp = try buildResponse(a, "7", "{\"tools\":[]}");
    defer a.free(resp);
    var in3 = (try parseMessage(a, resp)).?;
    defer in3.deinit(a);
    try std.testing.expect(in3 == .response);
    try std.testing.expectEqual(@as(u64, 7), in3.response.id);
    try std.testing.expectEqualStrings("{\"tools\":[]}", in3.response.outcome.result);

    const err_resp = try buildErrorResponse(a, "7", -32601, "Method not found");
    defer a.free(err_resp);
    var in4 = (try parseMessage(a, err_resp)).?;
    defer in4.deinit(a);
    try std.testing.expect(in4 == .response);
    try std.testing.expectEqual(@as(i64, -32601), in4.response.outcome.rpc_err.code);
    try std.testing.expectEqualStrings("Method not found", in4.response.outcome.rpc_err.message);
}

test "PendingTable resolves, fails all, and cancels cleanly" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tbl = PendingTable.init(a, io);
    defer tbl.deinit();

    try tbl.register(1);
    tbl.resolve(1, .{ .result = try a.dupe(u8, "{\"ok\":true}") });
    var out1 = try tbl.wait(1, 1000, null);
    defer out1.deinit(a);
    try std.testing.expectEqualStrings("{\"ok\":true}", out1.result);

    try tbl.register(2);
    var tok: shell.CancelToken = .{};
    tok.cancel();
    try std.testing.expectError(error.Cancelled, tbl.wait(2, 1000, &tok));

    try tbl.register(3);
    tbl.failAll("server exited");
    var out3 = try tbl.wait(3, 1000, null);
    defer out3.deinit(a);
    try std.testing.expectEqualStrings("server exited", out3.transport_err);
}
