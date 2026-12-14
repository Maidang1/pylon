//! Read-only Prime daemon projections for the already selected session.
const std = @import("std");
const core = @import("../shared/client.zig");
const transcript = @import("transcript.zig");
const messages = @import("messages.zig");
const usage = @import("../../core/protocol/usage.zig");
const isoDate = @import("../acp/acp_protocol.zig").isoDate;
const globMatch = @import("../../core/path_glob.zig").globMatch;
const V = std.json.Value;
const A = std.mem.Allocator;
const S = []const u8;
const eq = core.eq;
const field = core.field;
const text = core.text;
const num = core.integer;

pub const Method = enum {
    get_context_tree,
    get_session_context,
    get_session_header,
    get_connection_state,
    get_session_messages,
};

pub fn handle(b: anytype, p: std.json.Value, method: Method) !void {
    const s = b.session.?;
    switch (method) {
        .get_context_tree => try contextTree(b),
        .get_session_header => try header(b),
        .get_session_messages => try sessionMessages(b, p),
        .get_connection_state => try b.send(try connectionState(b)),
        .get_session_context => try b.send(.{ .context = .{
            .messages = s.history.rows.items,
            .thinkingLevel = s.thinking,
            .serviceTier = s.tier,
            .model = .{ .provider = s.model.provider, .modelId = s.model.id },
        } }),
    }
}

fn header(b: anytype) !void {
    const s = b.session.?;
    try b.conn.sendCommand(.{ .@"session.list" = .{ .view = "active" } });
    const sessions = field(try b.wait("session.list_result"), "sessions");
    if (sessions == .array) for (sessions.array.items) |row| {
        if (!eq(text(row, "id"), s.id)) continue;
        const created = num(row, "created_at_ms");
        if (created <= 0) break;
        return b.send(.{
            .header = .{
                .type = "session",
                .version = 3,
                .id = s.id,
                .timestamp = try isoDate(b.ctx.allocator, created),
                .cwd = text(row, "workspace"),
                .rlmDepth = 0, // session.list only enumerates roots.
            },
        });
    };
    return b.fail("Session creation metadata is unavailable");
}

// A native compaction threshold is not the model's context window. Only
// supply a percentage when a window has explicitly been configured.
const ContextUsage = struct { tokens: V, contextWindow: i64, percent: V };

fn contextUsage(b: anytype, tokens: ?i64) !?ContextUsage {
    const ctx = b.ctx;
    const model = b.session.?.model;
    const a = ctx.allocator;
    var window: i64 = 0;
    if (ctx.env.get("PYLON_CONTEXT_WINDOW")) |raw| window = std.fmt.parseInt(u32, raw, 10) catch 0;
    if (window == 0) {
        const path = try std.fs.path.join(a, &.{ ctx.paths.home, "models.json" });
        const raw = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, a, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        const metadata = try std.json.parseFromSliceLeaky(V, a, raw, .{});
        const models = field(field(field(metadata, "providers"), model.provider), "models");
        if (models == .array) for (models.array.items) |row| {
            if (eq(text(row, "id"), model.id)) {
                window = num(row, "contextWindow");
                break;
            }
        };
    }
    if (window <= 0) return null;
    return .{
        .tokens = if (tokens) |n| .{ .integer = n } else .null,
        .contextWindow = window,
        .percent = if (tokens) |n| .{ .float = @as(f64, @floatFromInt(n)) * 100 / @as(f64, @floatFromInt(window)) } else .null,
    };
}

pub fn connectionState(b: anytype) !V {
    const s = b.session.?;
    const a = b.ctx.allocator;
    const transport = try @import("transport.zig").current(b);
    const leaf = try transcript.leafId(b, .null);
    const actions = try s.queue.actions(a, s.active, s.parked);
    const goal = if (s.goal == .object) try messages.value(a, .{
        .active = eq(text(s.goal, "status"), "active"),
        .objective = text(s.goal, "objective"),
        .status = text(s.goal, "status"),
    }) else try messages.value(a, .{ .active = false });
    var compactions: usize = 0;
    for (try s.history.transcript(a)) |row| {
        if (eq(text(row, "role"), "compactionSummary")) compactions += 1;
    }
    return messages.value(a, .{
        .anthropicWarningShown = s.anthropic_warning_shown,
        .activeSessionId = s.id,
        .sessionId = s.id,
        .sessionName = s.name,
        .sessionFile = s.path,
        .sessionDir = if (s.path) |path| std.fs.path.dirname(path) else null,
        .cwd = b.ctx.paths.workspace,
        .leafId = leaf,
        .model = s.model,
        .thinkingLevel = s.thinking,
        .serviceTier = s.tier,
        .transport = transport,
        .availableThinkingLevels = &[_]S{ "off", "minimal", "low", "medium", "high", "xhigh", "max" },
        .isStreaming = s.active,
        .isCompacting = s.maintenance.compacting(),
        .isBashRunning = s.bash.busy(),
        .retryAttempt = s.retry_attempt,
        .steeringMode = b.steering_mode,
        .followUpMode = b.follow_mode,
        .autoCompactionEnabled = b.launch.auto_compaction,
        .messageCount = s.history.displayCount(),
        .queuedInputSuspended = actions.queuedInputSuspended,
        .sessionActions = actions,
        .compactionCount = compactions,
        .goal = goal,
        .activeToolNames = if (s.active and s.history.active_tool) @as([]const S, &.{"python_repl"}) else &.{},
        .heartbeat = @as(V, .null),
        .contextUsage = try contextUsage(b, s.history.context_tokens),
    });
}

const Usage = struct {
    input: u64,
    output: u64,
    cacheRead: u64,
    cacheWrite: u64,
    totalTokens: u64,
    cost: struct { input: f64, output: f64, cacheRead: f64, cacheWrite: f64, total: f64 },
    requests: u64,
    unpricedRequests: u64,

    fn from(t: usage.Totals) Usage {
        const cost = t.known_cost_usd;
        return .{
            .input = t.uncached(),
            .output = t.output_tokens,
            .cacheRead = t.cache_read_tokens,
            .cacheWrite = t.cache_creation_tokens,
            .totalTokens = t.input_tokens + t.output_tokens,
            .cost = .{ .input = cost.input, .output = cost.output, .cacheRead = cost.cache_read, .cacheWrite = cost.cache_write, .total = cost.total },
            .requests = t.requests,
            .unpricedRequests = t.unpriced_requests,
        };
    }
};

const Model = struct { provider: S, id: S };
const Bucket = struct { provider: S, id: S, ownUsage: Usage };
const Node = struct {
    id: S,
    label: S,
    status: S,
    model: ?Model = null,
    ownUsage: Usage,
    totalUsage: Usage,
    ownUsageByModel: ?[]const Bucket = null,
    contextUsage: ?ContextUsage = null,
    children: []const Node,
    subtaskCount: usize,
};

// Each native billing.own covers exactly one session. Fold descendants
// once, grouping by session IDs (task handles are display IDs).
fn buildNode(a: A, row: V, rows: []const V, parent: ?*usage.Totals) !Node {
    const root = parent == null;
    const billing = try std.json.parseFromValueLeaky(usage.Billing, a, field(row, "billing"), .{ .ignore_unknown_fields = true });
    const buckets = try a.alloc(Bucket, billing.by_model.len);
    var attributed = buckets.len > 0;
    for (billing.by_model, buckets) |m, *bucket| {
        if (eq(m.provider, "unknown") or eq(m.model, "unknown")) attributed = false;
        bucket.* = .{ .provider = m.provider, .id = m.model, .ownUsage = Usage.from(m.usage) };
    }
    var total = billing.own;
    var children: std.ArrayList(Node) = .empty;
    var count: usize = 0;
    for (rows) |child| {
        if (!eq(text(child, "parent_session_id"), text(row, "session_id"))) continue;
        const node = try buildNode(a, child, rows, &total);
        count += 1 + node.subtaskCount;
        try children.append(a, node);
    }
    if (parent) |sum| sum.add(total);
    const name = text(row, "name");
    var node: Node = .{
        .id = if (root) "root" else text(row, "id"),
        .label = if (root) "main agent" else if (name.len != 0) name else text(row, "task"),
        .status = if (root) "active" else text(row, "status"),
        .ownUsage = Usage.from(billing.own),
        .totalUsage = Usage.from(total),
        .ownUsageByModel = if (attributed) buckets else null,
        .children = children.items,
        .subtaskCount = count,
    };
    if (attributed and buckets.len == 1) node.model = .{ .provider = buckets[0].provider, .id = buckets[0].id };
    return node;
}

fn contextTree(b: anytype) !void {
    // session.inspect emits a fresh rlm.tree_update before its snapshot.
    try b.conn.sendCommand(.{ .@"session.inspect" = .{} });
    const snapshot = try b.wait("session.snapshot");
    const s = b.session.?;
    if (s.children != .array) return b.fail("Daemon did not return a session tree");
    var tree = try buildNode(b.ctx.allocator, snapshot, s.children.array.items, null);
    tree.label = s.name orelse "main agent";
    tree.model = .{ .provider = s.model.provider, .id = s.model.id };
    const tokens = field(snapshot, "context_input_tokens");
    tree.contextUsage = try contextUsage(b, if (tokens == .integer) tokens.integer else null);
    try b.send(tree);
}

fn sessionMessages(b: anytype, p: V) !void {
    const s = b.session.?;
    const a = b.ctx.allocator;
    if (field(p, "sessionFile") != .null and (s.path == null or !eq(text(p, "sessionFile"), s.path.?)))
        return b.fail("Only the selected session's history is available");
    const roles = field(p, "roles");
    if (roles != .null and roles != .array) return b.fail("Expected roles to be an array of role globs");
    if (roles == .array) for (roles.array.items) |pattern| {
        if (pattern != .string or std.mem.indexOfAny(u8, pattern.string, "[]{}\\") != null)
            return b.fail("Expected role names or simple * and ? globs");
    };
    const start = field(p, "start");
    const limit = field(p, "limit");
    if (start != .null and start != .integer) return b.fail("Expected an integer start");
    if (limit != .null and (limit != .integer or limit.integer < 0)) return b.fail("Expected a non-negative integer limit");

    const rows = try s.history.transcript(a);
    var matches: std.ArrayList(usize) = .empty;
    for (rows, 0..) |row, i| {
        if (roles == .array) {
            for (roles.array.items) |pattern| {
                if (globMatch(pattern.string, text(row, "role"))) break;
            } else continue;
        }
        try matches.append(a, i);
    }
    const total = matches.items.len;
    const offset = num(p, "start");
    const begin = if (offset < 0) total -| @abs(offset) else @min(total, @as(usize, @intCast(offset)));
    const size: usize = if (limit == .integer) @intCast(limit.integer) else total;
    const Row = struct { index: usize, id: S, message: V };
    const result = try a.alloc(Row, @min(size, total - begin));
    for (result, begin..) |*out, index| {
        const i = matches.items[index];
        out.* = .{ .index = index, .id = try transcript.rowId(a, s.id, i), .message = rows[i] };
    }
    try b.send(.{ .messages = result, .total = total });
}
