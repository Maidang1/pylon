//! Prime adapter for Pylon's workspace Factory control.
const std = @import("std");
const core = @import("../shared/client.zig");
const factory = @import("../shared/factory.zig");
const Control = @import("../../core/protocol/commands.zig").FactoryControl;
const Request = @import("operations.zig").Request;
const A = std.mem.Allocator;
const S = []const u8;
const V = core.Value;
const eq = core.eq;
const text = core.text;
const field = core.field;
const disabled = "the factory is disabled; run /factory on to enable it";
const Action = enum { library, list, runs, graph, peek, status, inspect, watch, node, overview, run, stop, @"resume" };

pub fn handle(b: anytype, p: V) !bool {
    if (!eq(b.command, "factory_activity")) return false;
    const name = text(p, "action");
    if (name.len == 0) return b.fail("action is required");
    const action = std.meta.stringToEnum(Action, name) orelse
        return b.fail(try b.ctx.allocator.print("Unsupported factory_activity action '{s}'", .{name}));
    const run = try selector(b, p, "runId");
    const spec = try selector(b, p, "specId");
    const timeout = field(p, "timeoutMs");
    if (timeout != .null and (timeout != .integer or timeout.integer < 0 or timeout.integer > 60000))
        return b.fail("timeoutMs must be an integer between 0 and 60000");
    if (action != .node and run != null and spec != null) return b.fail("Use either runId or specId");
    switch (action) {
        .overview => {
            try requireEnabled(b);
            if (run != null or spec != null) return b.fail("factory activity overview takes no runId or specId");
            const result = try control(b, .{ .action = .overview });
            try b.send(.{ .runs = field(result, "runs"), .warnings = field(result, "warnings") });
        },
        .run, .stop, .@"resume" => {
            try requireEnabled(b);
            for ([_]S{ "path", "params", "spec", "machine", "dag" }) |key| {
                if (p.object.contains(key)) return b.fail("factory_activity does not accept paths, inline specs or parameters");
            }
            if (action == .run) {
                const id = spec orelse return b.fail("factory activity run requires specId");
                const args = try registration(b, id);
                const graph = try projected(b, .{ .spec = id, .arguments = args });
                const result = try control(b, .{ .action = .run, .spec_id = id, .spec_digest = try Control.specDigest(b.ctx.allocator, args) });
                const rows = array(field(result, "runs"));
                if (rows.len != 1 or text(rows[0], "run_id").len == 0 or !eq(text(rows[0], "spec_id"), id)) return b.fail("Unexpected Factory run reply");
                try b.daemon.?.factory.start(b, rows[0], 5000, .run, field(graph, "machine"));
            } else {
                const id = run orelse return b.fail("factory activity stop or resume requires runId");
                // Probe the scope echo before sending verbs older daemons
                // might otherwise accept as workspace-wide controls.
                const before = try one(b, .{ .action = .graph, .run_id = id });
                const row = try one(b, .{ .action = if (action == .stop) .stop else .@"resume", .run_id = id });
                if (action == .stop and !eq(text(row, "state"), "stopping")) {
                    try b.send(try stopResult(b.ctx.allocator, row, !eq(text(before, "state"), "stopped")));
                } else try b.daemon.?.factory.start(b, row, 5000, action, .null);
            }
        },
        .library => {
            if (run != null) return b.fail("library accepts only specId");
            try requireEnabled(b);
            try project(b, .{ .library = spec });
        },
        .list, .runs => {
            if (run != null or spec != null) return b.fail("list takes no runId or specId");
            try list(b, action);
        },
        .peek => {
            if (run != null or spec != null) return b.fail("factory activity peek takes no runId or specId");
            try list(b, action);
        },
        .graph => {
            if (run) |id| {
                try single(b, id, action);
            } else if (spec) |id| {
                try requireEnabled(b);
                try project(b, .{ .spec = id, .arguments = try registration(b, id) });
            } else try list(b, action);
        },
        .node => {
            const id = run orelse return b.fail("factory activity node requires runId");
            const state = spec orelse return b.fail("factory activity node requires specId");
            const target = try selection(b, p);
            try requireEnabled(b);
            const row = try one(b, .{ .action = .node, .run_id = id, .spec_id = state });
            try nodeReport(b, row, state, target);
        },
        .watch => {
            const id = run orelse return b.fail("factory activity watch requires runId");
            const row = try one(b, .{ .action = .graph, .run_id = id });
            const ms = core.integer(p, "timeoutMs");
            if (ms == 0) {
                try b.send(try watchResult(b, row, false));
            } else try b.daemon.?.factory.start(b, row, ms, .watch, .null);
        },
        .status, .inspect => try single(b, run orelse return b.fail("factory activity requires runId"), action),
    }
    return true;
}

fn registration(b: anytype, id: S) !V {
    for (try specs(b)) |entry| {
        if (eq(text(entry, "id"), id)) return field(entry, "arguments");
    }
    return b.fail("Unknown factory spec in this session");
}

fn selector(b: anytype, p: V, key: S) !?S {
    if (!p.object.contains(key)) return null;
    const id = text(p, key);
    if (std.mem.trim(u8, id, " \t\r\n").len == 0)
        return b.fail(try b.ctx.allocator.print("{s} must be a non-empty string", .{key}));
    return id;
}

// Like the TUI, offline machine reads use the same opt-in as factory.control.
// Do not query every workspace run just to browse the machine library.
fn requireEnabled(b: anytype) !void {
    const ctx = b.ctx;
    const path = try std.fs.path.join(ctx.allocator, &.{ ctx.paths.home, "factory-tui.enabled" });
    const setting = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.allocator, .limited(64)) catch |err| switch (err) {
        error.FileNotFound => return b.fail(disabled),
        else => return err,
    };
    if (!eq(std.mem.trim(u8, setting, " \t\r\n"), "on")) return b.fail(disabled);
}

fn specs(b: anytype) ![]const V {
    const ctx = b.ctx;
    try b.conn.sendCommand(.{ .@"session.paths" = .{} });
    const dir = text(try b.wait("session.paths_result"), "artifacts");
    if (dir.len == 0) return b.fail("Missing Factory session artifact directory");
    const path = try std.fs.path.join(ctx.allocator, &.{ dir, "factory-specs.json" });
    const raw = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.allocator, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    return std.json.parseFromSliceLeaky([]V, ctx.allocator, raw, .{}) catch return b.fail("Invalid session factory-specs.json");
}

fn control(b: anytype, request: Control) !V {
    var scoped = request;
    scoped.owner_session_id = b.session.?.id;
    try b.conn.sendCommand(.{ .@"factory.control" = scoped });
    const result = try b.wait("factory.activity");
    // An older daemon may silently ignore the scope and list the workspace.
    if (!eq(text(result, "owner_session_id"), scoped.owner_session_id.?))
        return b.fail("Factory session scope unavailable. Restart pylond.");
    if (!eq(text(result, "action"), @tagName(request.action)) or field(result, "runs") != .array or field(result, "enabled") != .bool)
        return b.fail("Invalid Factory activity reply");
    return result;
}

fn list(b: anytype, action: Action) !void {
    const result = try control(b, .{ .action = if (action == .peek) .peek else .runs });
    const graph = action == .graph or action == .peek;
    var rows: std.ArrayList(V) = .empty;
    var terminal: usize = 0;
    for (field(result, "runs").array.items) |row| {
        const state = text(row, "state");
        if (graph and !eq(state, "running") and !eq(state, "stopping") and !eq(state, "paused")) {
            terminal += 1;
            if (terminal > 20) continue;
        }
        try rows.append(b.ctx.allocator, row);
    }
    // Prime allows an empty overview before a kernel has started.
    if (!core.boolean(result, "enabled") and (!graph or rows.items.len != 0)) return b.fail(disabled);
    const count: ?usize = if (action == .graph) (try specs(b)).len else null;
    if (rows.items.len == 0) return b.send(.{ .runs = rows.items, .factorySpecs = count });
    if (graph) std.mem.reverse(V, rows.items);
    try project(b, .{ .runs = rows.items, .factorySpecs = count });
}

fn one(b: anytype, request: Control) !V {
    const result = try control(b, request);
    if (!core.boolean(result, "enabled")) return b.fail(disabled);
    const rows = field(result, "runs").array.items;
    if (rows.len != 1 or !eq(text(rows[0], "run_id"), request.run_id.?)) return b.fail("Unexpected Factory run reply");
    return rows[0];
}

fn single(b: anytype, id: S, action: Action) !void {
    const full = action == .status or action == .inspect;
    const row = try one(b, .{ .action = if (full) .status else .graph, .run_id = id });
    const docs = if (action == .inspect) try one(b, .{ .action = .files, .run_id = id }) else null;
    try project(b, .{ .row = row, .compact = !full, .watch = false, .documents = docs });
}

fn array(v: V) []const V {
    return if (v == .array) v.array.items else &.{};
}

const Selection = struct { entry: u64, instance: u64 };

fn selection(b: anytype, p: V) !?Selection {
    const entry = p.object.contains("entry");
    const instance = p.object.contains("instance");
    if (entry != instance) return b.fail("factory activity node entry and instance selectors must be provided together");
    if (!entry) return null;
    var result: Selection = undefined;
    inline for (.{ "entry", "instance" }) |key| {
        const value = field(p, key);
        const message = "factory activity node " ++ key ++ " must be a non-negative integer";
        @field(result, key) = switch (value) {
            .integer => |n| if (n >= 0) @intCast(n) else return b.fail(message),
            .number_string => |raw| std.fmt.parseInt(u64, raw, 10) catch return b.fail(message),
            else => return b.fail(message),
        };
    }
    return result;
}

fn nodeStatus(item: V) S {
    const status = text(item, "status");
    if (eq(status, "active")) return "running";
    if (eq(status, "failed")) return "error";
    if (status.len == 0) return "pending";
    return status;
}

const Preview = struct {
    value: V = .null,
    truncated: bool = false,

    fn string(value: V, limit: usize) Preview {
        if (value != .string) return .{};
        const raw = value.string;
        var end = @min(limit, raw.len);
        while (end > 0 and end < raw.len and raw[end] & 0xc0 == 0x80) end -= 1;
        return .{ .value = .{ .string = raw[0..end] }, .truncated = end < raw.len };
    }

    fn json(a: A, value: V) !Preview {
        if (value == .null) return .{};
        const raw = try std.json.Stringify.valueAlloc(a, value, .{ .whitespace = .indent_2, .escape_unicode = true });
        return string(.{ .string = raw }, 16_384);
    }
};

const asValue = @import("messages.zig").value;

fn instanceDetail(a: A, summary: V, item: V, admission: V) !V {
    const prompt = Preview.string(field(admission, "prompt"), 65_536);
    const inputs = try Preview.json(a, field(admission, "inputs"));
    const answer = Preview.string(field(item, "result"), 65_536);
    var detail = try asValue(a, .{
        .childName = field(admission, "child_name"),
        .sessionDir = field(admission, "session_dir"),
        .prompt = prompt.value,
        .promptTruncated = prompt.truncated,
        .inputs = inputs.value,
        .inputsTruncated = inputs.truncated,
        .answer = answer.value,
        .answerTruncated = answer.truncated,
        .provisional = core.boolean(item, "may_still_be_running"),
        .captureFailed = core.boolean(item, "capture_failed"),
    });
    var it = summary.object.iterator();
    while (it.next()) |kv| try detail.object.put(a, kv.key_ptr.*, kv.value_ptr.*);
    return detail;
}

fn nodeReport(b: anytype, row: V, id: S, target: ?Selection) !void {
    const a = b.ctx.allocator;
    const state = field(row, "state");
    const def = field(row, "definition");
    if (state == .null and def == .null) return b.fail(try a.print("unknown state '{s}' in run '{s}'", .{ id, text(row, "run_id") }));
    const history = array(field(state, "history"));
    const used = core.integer(state, "entries_used");
    var entries: std.ArrayList(V) = .empty;
    var instances: std.ArrayList(V) = .empty;
    var entry: V = .null;
    var instance: V = .null;
    var attempts: i64 = 0;
    var running: usize = 0;
    var queued: usize = 0;
    // Pylon stores older entries in history and resets foreach indexes per
    // entry. Prime numbers instances continuously within the whole state.
    const count = history.len + @as(usize, @intFromBool(used > 0));
    for (0..count) |i| {
        const current = if (i < history.len) history[i] else state;
        const index: u64 = @intCast(@max(1, core.integer(current, "entries_used")) - 1);
        const selected = if (target) |pick| pick.entry == index else i + 1 == count;
        const status = nodeStatus(current);
        const err = field(current, "error");
        try entries.append(a, try asValue(a, .{ .index = index, .status = status, .@"error" = err }));
        if (selected) {
            const outputs = try Preview.json(a, field(current, "outputs"));
            entry = try asValue(a, .{
                .index = index,
                .status = status,
                .@"error" = err,
                .outputs = outputs.value,
                .outputsTruncated = outputs.truncated,
                .outputErrors = field(current, "output_errors"),
                .outputErrorsTruncated = false,
            });
        }
        const expanded = field(current, "instances");
        const items: []const V = if (expanded == .array) expanded.array.items else if (err != .null and field(current, "attempt") == .null) &.{} else &.{current};
        for (items, 0..) |item, j| {
            const number = instances.items.len;
            const key = try a.print("{d}:{d}", .{ index, j });
            const saved = field(field(row, "admissions"), key);
            const admission = if (eq(text(saved, "session_id"), text(item, "session_id"))) saved else V.null;
            const phase = nodeStatus(item);
            const attempt = core.integer(item, "attempt");
            attempts += attempt;
            if (eq(phase, "running")) running += 1;
            if (eq(phase, "pending")) queued += 1;
            const summary = try asValue(a, .{
                .index = number,
                .entry = index,
                .status = phase,
                .attempt = attempt,
                .child = field(item, "id"),
                .durationMs = field(admission, "duration_ms"),
                .@"error" = field(item, "error"),
            });
            try instances.append(a, summary);
            const chosen = if (target) |pick| pick.instance == number else j + 1 == items.len;
            if (selected and chosen) instance = try instanceDetail(a, summary, item, admission);
        }
    }
    if (target) |pick| {
        if (entry == .null) return b.fail(try a.print("unknown entry {d} for state '{s}'", .{ pick.entry, id }));
        if (instance == .null) return b.fail(try a.print("unknown instance {d} for state '{s}'", .{ pick.instance, id }));
    }
    var summary = try asValue(a, .{
        .id = id,
        .status = nodeStatus(state),
        .lifecycle = field(def, "lifecycle"),
        .attempts = attempts,
        .entriesUsed = used,
        .maxEntries = field(def, "max_entries"),
        .entries = entries.items,
        .instances = instances.items,
        .running = running,
        .queued = queued,
    });
    if (field(state, "error") != .null) try summary.object.put(a, "error", field(state, "error"));
    try b.send(.{
        .runId = field(row, "run_id"),
        .specId = field(row, "spec_id"),
        .name = field(row, "name"),
        .state = summary,
        .entry = entry,
        .instance = instance,
    });
}

fn entryShape(w: *std.Io.Writer, row: V) !void {
    try w.print(":{d}={s}", .{ core.integer(row, "entries_used"), text(row, "status") });
    for (array(field(row, "instances"))) |item| try w.print(",{s}", .{text(item, "status")});
}

// Prime's watch signature excludes timestamps, attempts, answers and ledger
// events. In particular a delivered notice must not finish a pending watch.
fn signature(a: A, row: V) !S {
    const report = field(row, "report");
    var buf = std.Io.Writer.Allocating.init(a);
    const w = &buf.writer;
    const state = text(row, "state");
    const reason = if (eq(state, "paused")) text(row, "reason") else "";
    try w.print("{s}:{d}:{s}:{d}", .{ state, reason.len, reason, core.integer(report, "transitions") });
    const states = field(report, "states");
    if (states == .object) {
        var it = states.object.iterator();
        while (it.next()) |kv| {
            try w.print("|{s}", .{kv.key_ptr.*});
            for (array(field(kv.value_ptr.*, "history"))) |past| try entryShape(w, past);
            try entryShape(w, kv.value_ptr.*);
        }
    }
    return buf.written();
}

fn watchResult(b: anytype, row: V, changed: bool) !V {
    var result = try projected(b, .{ .row = row, .compact = true, .watch = true });
    try result.object.put(b.ctx.allocator, "changed", .{ .bool = changed });
    return result;
}

test "Factory watch follows state changes without waking on ledger-only revisions" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var row = try std.json.parseFromSliceLeaky(V, a,
        \\{"state":"running","revision":1,"report":{"transitions":0,"states":{"check":{"entries_used":1,"status":"active","instances":[{"status":"active"},{"status":"pending"}]}}}}
    , .{});
    const baseline = try signature(a, row);
    try row.object.put(a, "revision", .{ .integer = 2 });
    try row.object.put(a, "elapsed_ms", .{ .integer = 1000 });
    try row.object.put(a, "events", try asValue(a, .{.{ .kind = "milestone" }}));
    try t.expectEqualStrings(baseline, try signature(a, row));
    const report = row.object.getPtr("report").?;
    const state = field(field(report.*, "states"), "check");
    const item = &field(state, "instances").array.items[1];
    try item.object.put(a, "status", .{ .string = "active" });
    try t.expect(!eq(baseline, try signature(a, row)));
    const active = try signature(a, row);
    try report.object.put(a, "transitions", .{ .integer = 1 });
    try t.expect(!eq(active, try signature(a, row)));
}

fn now(b: anytype) i64 {
    return std.Io.Timestamp.now(b.ctx.io, .awake).toMilliseconds();
}

fn stopResult(a: A, row: V, first: bool) !V {
    var cancelled: std.ArrayList(S) = .empty;
    const states = field(field(row, "report"), "states");
    if (first and eq(text(row, "state"), "stopped") and states == .object) {
        var it = states.object.iterator();
        while (it.next()) |kv| {
            const status = nodeStatus(kv.value_ptr.*);
            if (eq(status, "running") or eq(status, "pending") or eq(status, "resident") or eq(status, "interrupted"))
                try cancelled.append(a, kv.key_ptr.*);
        }
    }
    return asValue(a, .{ .runId = field(row, "run_id"), .state = field(row, "state"), .cancelled = cancelled.items });
}

const Watch = struct {
    request: Request = .{},
    owner: S,
    id: S,
    baseline: S,
    deadline: i64,
    next: i64,
    action: Action,
    attempt: i64,
    order: V,
    limit: i64,

    fn receipt(self: *Watch, a: A, row: V, expired: bool) !?V {
        if (self.action == .stop) {
            if (!expired and eq(text(row, "state"), "stopping")) return null;
            return try stopResult(a, row, true);
        }
        var started: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (array(field(row, "events"))) |event| {
            const kind = text(event, "kind");
            if (eq(kind, "started") or eq(kind, "resumed")) started.clearRetainingCapacity();
            if (eq(kind, "spawned") or eq(kind, "python_started")) try started.put(a, text(event, "node"), {});
        }
        if (!expired and started.count() == 0 and eq(text(row, "state"), "running")) return null;
        var pending: std.ArrayList(S) = .empty;
        const states = field(field(row, "report"), "states");
        const order = if (self.action == .run) self.order else field(field(row, "machine"), "order");
        for (array(order)) |key| {
            if (key == .string and eq(nodeStatus(field(states, key.string)), "pending")) try pending.append(a, key.string);
        }
        if (self.action == .run) return try asValue(a, .{
            .runId = self.id,
            .specId = field(row, "spec_id"),
            .name = field(row, "name"),
            .nodes = array(order).len,
            .maxParallel = self.limit,
            .started = started.keys(),
            .pending = pending.items,
        });
        return try asValue(a, .{ .runId = self.id, .state = field(row, "state"), .started = started.keys(), .pending = pending.items });
    }

    fn check(self: *Watch, b: anytype) !?V {
        if (b.session == null or !eq(self.owner, b.session.?.id)) return b.fail("Factory watch session changed");
        const row = try one(b, .{ .action = .graph, .run_id = self.id });
        const current = now(b);
        self.next = @min(current + 100, self.deadline);
        if (self.action != .watch) {
            if (core.integer(row, "attempt") != self.attempt) return b.fail("Factory attempt changed before acknowledgement");
            return self.receipt(b.ctx.allocator, row, current >= self.deadline);
        }
        const changed = !eq(self.baseline, try signature(b.ctx.allocator, row));
        if (changed or current >= self.deadline) return try watchResult(b, row, changed);
        return null;
    }
};

// Stay on the existing daemon event loop so stdin, approvals and interrupts
// keep flowing. Only the final snapshot needs the offline SDK projection.
pub const Watches = struct {
    const heap = std.heap.smp_allocator;
    pending: std.ArrayList(Watch) = .empty,

    pub fn busy(self: *const Watches) bool {
        return self.pending.items.len != 0;
    }

    pub fn deinit(self: *Watches) void {
        for (self.pending.items) |*watch| watch.request.arena.deinit();
        self.pending.deinit(heap);
    }

    fn start(self: *Watches, b: anytype, row: V, ms: i64, action: Action, machine: V) !void {
        var request: Request = .{};
        errdefer request.arena.deinit();
        try request.capture(b);
        const a = request.arena.allocator();
        const current = now(b);
        const owner = try a.dupe(u8, b.session.?.id);
        const id = try a.dupe(u8, text(row, "run_id"));
        const baseline = if (action == .watch) try signature(a, row) else "";
        try self.pending.append(heap, .{
            .action = action,
            .attempt = core.integer(row, "attempt"),
            .order = try asValue(a, field(machine, "order")),
            .limit = core.integer(field(machine, "run"), "maxParallel"),
            .request = request,
            .owner = owner,
            .id = id,
            .baseline = baseline,
            .deadline = current + ms,
            .next = current + @min(ms, 100),
        });
    }

    pub fn poll(self: *Watches, b: anytype) !void {
        if (!self.busy()) return;
        const current = now(b);
        var i: usize = 0;
        while (i < self.pending.items.len) {
            const watch = &self.pending.items[i];
            if (current < watch.next) {
                i += 1;
                continue;
            }
            b.ctx.last_error = null;
            const result = watch.check(b) catch |err| switch (err) {
                error.Disconnected, error.WriteFailed, error.Canceled, error.OutOfMemory => return err,
                else => {
                    try watch.request.failure(b.ctx, b.ctx.last_error orelse @errorName(err));
                    self.remove(i);
                    continue;
                },
            } orelse {
                i += 1;
                continue;
            };
            try watch.request.success(b.ctx, result);
            self.remove(i);
        }
    }

    fn remove(self: *Watches, i: usize) void {
        var done = self.pending.orderedRemove(i);
        done.request.arena.deinit();
    }
};

// Share the SDK's graph projection, template loader and answer redaction.
// Only fixed code runs in the isolated interpreter. All request data is JSON.
const projection =
    \\import json, re, sys
    \\from pathlib import Path
    \\sys.path.insert(0, str(Path(sys.argv[1]).resolve().parents[1]))
    \\from ptc_worker.sdk.factory_library import MachineLibrary
    \\from ptc_worker.sdk.factory_markdown import MachineMd
    \\from ptc_worker.sdk.factory_legacy import load_markdown
    \\from ptc_worker.sdk.factory_runs import template_documents
    \\from ptc_worker.sdk.factory_runtime import runtime_machine, snapshot, static_graph, structure
    \\
    \\def wire(v):
    \\    if isinstance(v, list):
    \\        return [wire(x) for x in v]
    \\    if not isinstance(v, dict) or 'output' in v and 'op' in v:
    \\        return v
    \\    return {re.sub(r'_([a-z])', lambda m: m[1].upper(), k):
    \\            x if k in ('outputs', 'inputs', 'params', 'dependencies') else wire(x)
    \\            for k, x in v.items()}
    \\
    \\def view(row, compact):
    \\    data = snapshot(row, compact=compact)
    \\    if compact:
    \\        data.pop('report', None)
    \\    return wire(data)
    \\
    \\def project(p):
    \\    if 'runs' in p:
    \\        return {**p, 'runs': [view(row, True) for row in p['runs']]}
    \\    if 'row' in p:
    \\        data = view(p['row'], p['compact'])
    \\        if p['watch']:
    \\            data['changed'] = False
    \\        return {**data, **wire(p.get('documents', {}))}
    \\    library = MachineLibrary(sys.argv[2], sys.argv[3])
    \\    if 'spec' in p:
    \\        args = p['arguments']
    \\        machine = runtime_machine(p['spec'], args.get('machine', args.get('dag')), library.workspace)
    \\        return wire(static_graph(p['spec'], structure(machine)))
    \\    if 'library' not in p:
    \\        return wire(library.list())
    \\    machine = library._resolve(p['library'], name_only=True)
    \\    spec = None
    \\    if isinstance(machine, MachineMd):
    \\        spec = machine.spec
    \\        machine = load_markdown(machine, library.workspace)
    \\    graph = static_graph(machine.name, structure(machine))
    \\    graph.update(template_documents(machine, spec), description=machine.description,
    \\                 version=str(machine.version), author=machine.author,
    \\                 params=[dict(name=k, **v) for k, v in machine.params.items()])
    \\    return wire(graph)
    \\
    \\try:
    \\    print(json.dumps(project(json.load(sys.stdin)), allow_nan=False))
    \\except (ValueError, OSError) as error:
    \\    sys.exit(str(error))
;

fn project(b: anytype, data: anytype) !void {
    try b.send(try projected(b, data));
}

fn projected(b: anytype, data: anytype) !V {
    const ctx = b.ctx;
    const paths = ctx.paths;
    const result = try factory.validatorProcess(ctx.allocator, ctx.io, &.{
        "python3", "-I", "-S", "-B", "-c", projection, paths.python, paths.workspace, paths.home,
    }, try core.stringify(ctx.allocator, data));
    if (!result.term.success()) {
        const detail = std.mem.trim(u8, result.stderr, " \t\r\n");
        return b.fail(if (detail.len != 0) detail else "Factory inspection failed");
    }
    return std.json.parseFromSliceLeaky(V, ctx.allocator, result.stdout, .{}) catch return b.fail("Invalid Factory inspection reply");
}
