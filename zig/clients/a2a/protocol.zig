//! A2A 1.0 JSON-RPC binding. Only SendMessage wraps its task in a result.task.
const std = @import("std");
const core = @import("../shared/client.zig");
const S = []const u8;
const V = core.Value;
const eq = core.eq;
const A = std.mem.Allocator;

pub const input = "text/plain";
pub const output = "text/markdown";

pub fn mediaType(value: S, expected: S) bool {
    var it = std.mem.splitScalar(u8, value, ';');
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, it.first(), " \t"), expected);
}

pub fn card(a: A, url: S, version: S) !S {
    return core.stringify(a, .{
        .name = "Pylon",
        .description = "A coding and research agent driven over A2A.",
        .supportedInterfaces = .{.{ .url = url, .protocolBinding = "JSONRPC", .protocolVersion = "1.0" }},
        .version = version,
        .capabilities = .{ .streaming = true, .pushNotifications = false, .extendedAgentCard = false },
        .securitySchemes = .{ .bearer = .{ .httpAuthSecurityScheme = .{ .scheme = "Bearer" } } },
        .securityRequirements = .{.{ .schemes = .{ .bearer = .{ .list = .{} } } }},
        .defaultInputModes = .{input},
        .defaultOutputModes = .{output},
        .skills = .{.{ .id = "pylon", .name = "Pylon", .description = "Conversation, tool use, and multi-step coding and research tasks.", .tags = .{ "agent", "coding" } }},
    });
}

pub const Problem = enum {
    TASK_NOT_FOUND,
    TASK_NOT_CANCELABLE,
    PUSH_NOTIFICATION_NOT_SUPPORTED,
    UNSUPPORTED_OPERATION,
    CONTENT_TYPE_NOT_SUPPORTED,
    VERSION_NOT_SUPPORTED,
    CONTEXT_LIMIT_REACHED,
    TASK_LIMIT_REACHED,
    SHUTTING_DOWN,

    fn detail(p: Problem) struct { i32, S } {
        return switch (p) {
            .TASK_NOT_FOUND => .{ -32001, "Task not found" },
            .TASK_NOT_CANCELABLE => .{ -32002, "Task not cancelable" },
            .PUSH_NOTIFICATION_NOT_SUPPORTED => .{ -32003, "Push notification is not supported" },
            .UNSUPPORTED_OPERATION => .{ -32004, "Operation is not supported" },
            .CONTENT_TYPE_NOT_SUPPORTED => .{ -32005, "Content type is not supported" },
            .VERSION_NOT_SUPPORTED => .{ -32009, "A2A version is not supported" },
            .CONTEXT_LIMIT_REACHED => .{ -32603, "Live context limit reached. Retry later or use an existing contextId" },
            .TASK_LIMIT_REACHED => .{ -32603, "Task limit reached. Wait for work to settle and retry" },
            .SHUTTING_DOWN => .{ -32603, "The server is shutting down" },
        };
    }
};

pub const Metadata = struct {
    supported: ?S = null,
    taskId: ?S = null,
    contextId: ?S = null,
    reason: ?S = null,
};

pub const Request = struct {
    a: A,
    id: V = .null,
    method: S = "",
    params: V = .{ .object = .empty },

    pub fn parse(a: A, body: V) ?Request {
        if (!eq(core.text(body, "jsonrpc"), "2.0") or core.field(body, "method") != .string) return null;
        const id = body.object.get("id") orelse return null;
        switch (id) {
            .integer, .float, .number_string, .string, .null => {},
            else => return null,
        }
        return .{ .a = a, .id = id, .method = core.text(body, "method"), .params = body.object.get("params") orelse .{ .object = .empty } };
    }

    pub fn result(r: Request, item: anytype) !S {
        return core.stringify(r.a, .{ .jsonrpc = "2.0", .id = r.id, .result = item });
    }

    pub fn err(r: Request, code: i32, message: S) !S {
        return core.stringify(r.a, .{ .jsonrpc = "2.0", .id = r.id, .@"error" = .{ .code = code, .message = message } });
    }

    pub fn problem(r: Request, p: Problem, metadata: ?Metadata) !S {
        const code, const message = p.detail();
        const info = .{
            .@"@type" = "type.googleapis.com/google.rpc.ErrorInfo",
            .reason = @tagName(p),
            .domain = if (code == -32603) @as(S, "pylon") else "a2a-protocol.org",
            .metadata = metadata,
        };
        return core.stringify(r.a, .{ .jsonrpc = "2.0", .id = r.id, .@"error" = .{ .code = code, .message = message, .data = .{info} } });
    }

    pub fn invalid(r: Request, field: S, description: S) !S {
        const info = .{ .@"@type" = "type.googleapis.com/google.rpc.BadRequest", .fieldViolations = .{.{ .field = field, .description = description }} };
        return core.stringify(r.a, .{ .jsonrpc = "2.0", .id = r.id, .@"error" = .{ .code = -32602, .message = "Invalid parameters", .data = .{info} } });
    }

    pub fn decode(r: Request, comptime T: type) !T {
        // []u8 can also decode from a numeric array in Zig. Protocol strings
        // must be JSON strings, including every text part sent to the model.
        if (T == Send) {
            const msg = core.field(r.params, "message");
            try strings(msg, &.{ "messageId", "contextId", "taskId", "role" });
            const parts = core.field(msg, "parts");
            if (parts == .array) for (parts.array.items) |part| try strings(part, &.{ "text", "raw", "url", "filename", "mediaType" });
            const modes = core.field(core.field(r.params, "configuration"), "acceptedOutputModes");
            if (modes == .array) for (modes.array.items) |mode| {
                if (mode != .string) return error.InvalidMode;
            };
        } else if (T == List) {
            try strings(r.params, &.{ "contextId", "status", "pageToken", "statusTimestampAfter" });
        } else try strings(r.params, &.{"id"});
        // Zig JSON accepts quoted integers. The fields here are ProtoJSON uint32s.
        const v = if (T == Send) core.field(r.params, "configuration") else r.params;
        inline for (.{ "historyLength", "pageSize" }) |name| {
            if (@hasField(if (T == Send) Configuration else T, name)) switch (core.field(v, name)) {
                .integer, .null => {},
                else => return error.InvalidInteger,
            };
        }
        return std.json.parseFromValueLeaky(T, r.a, r.params, .{ .ignore_unknown_fields = true });
    }

    fn strings(obj: V, fields: []const S) !void {
        for (fields) |name| switch (core.field(obj, name)) {
            .null, .string => {},
            else => return error.ExpectedString,
        };
    }
};

pub const Part = struct {
    text: ?S = null,
    raw: ?S = null,
    url: ?S = null,
    data: ?V = null,
    filename: ?S = null,
    mediaType: ?S = null,
    metadata: ?std.json.ArrayHashMap(V) = null,
};

pub const Message = struct {
    messageId: S,
    contextId: ?S = null,
    taskId: ?S = null,
    role: S,
    parts: []const Part,
    metadata: ?std.json.ArrayHashMap(V) = null,

    pub fn prompt(m: Message, a: A) !S {
        if (m.parts.len == 0) return error.EmptyParts;
        var texts: std.ArrayList(S) = .empty;
        for (m.parts) |part| {
            var count: usize = 0;
            inline for (.{ "text", "raw", "url", "data" }) |field| {
                if (@field(part, field) != null) count += 1;
            }
            if (count != 1) return error.InvalidPart;
            if (part.text) |t| try texts.append(a, t);
        }
        if (texts.items.len != m.parts.len) return error.NonText;
        const joined = try std.mem.join(a, "\n", texts.items);
        if (@import("../../core/text.zig").trim(joined).len == 0) return error.EmptyText;
        return joined;
    }
};

pub const Configuration = struct {
    acceptedOutputModes: []const S = &.{},
    taskPushNotificationConfig: ?V = null,
    historyLength: ?u32 = null,
    returnImmediately: bool = false,

    pub fn accepts(self: Configuration) bool {
        for (self.acceptedOutputModes) |mode| if (mediaType(mode, output)) return true;
        return self.acceptedOutputModes.len == 0;
    }
};

pub const Send = struct { message: Message, configuration: ?Configuration = null };
pub const Query = struct { id: S, historyLength: ?u32 = null };
pub const List = struct {
    contextId: ?S = null,
    status: ?S = null,
    pageSize: ?u32 = null,
    pageToken: ?S = null,
    historyLength: ?u32 = null,
    statusTimestampAfter: ?S = null,
    includeArtifacts: bool = false,
};

pub const State = enum {
    TASK_STATE_SUBMITTED,
    TASK_STATE_WORKING,
    TASK_STATE_COMPLETED,
    TASK_STATE_FAILED,
    TASK_STATE_CANCELED,
    TASK_STATE_REJECTED,
    TASK_STATE_INPUT_REQUIRED,
    TASK_STATE_AUTH_REQUIRED,

    pub fn terminal(s: State) bool {
        return switch (s) {
            .TASK_STATE_COMPLETED, .TASK_STATE_FAILED, .TASK_STATE_CANCELED, .TASK_STATE_REJECTED => true,
            else => false,
        };
    }
};
pub const Status = struct { state: State, timestamp: S, message: ?Message = null };
pub const Artifact = struct { artifactId: S, name: S = "response", parts: []const Part };
pub const Snapshot = struct { id: S, contextId: S, status: Status, artifacts: ?[]const Artifact, history: ?[]const Message };

pub const timestamp = @import("../shared/utc.zig").timestamp;

test "A2A accepts null ids, rejects notifications and parses inclusive timestamp filters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const frame = try std.json.parseFromSliceLeaky(V, a,
        \\{"jsonrpc":"2.0","id":null,"method":"ListTasks"}
    , .{});
    try std.testing.expect(Request.parse(a, frame) != null);
    try std.testing.expect(Request.parse(a, .null) == null);
    try std.testing.expectEqual(@as(?i64, 1709164800123), timestamp("2024-02-29T08:00:00.123+08:00"));
    try std.testing.expect(timestamp("2026-02-29T00:00:00Z") == null);
}
