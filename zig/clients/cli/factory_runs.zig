//! Workspace Factory management. Watching a run never owns its lifetime.
const std = @import("std");
const factory = @import("streaming_factory.zig");
const core = @import("../shared/client.zig");
const Ctx = core.Context;
const Value = core.Value;
const eq = core.eq;
const text = core.text;
const field = core.field;

pub fn accepts(command: []const u8) bool {
    inline for (.{ "start", "runs", "graph", "watch", "status", "resume", "stop" }) |name| {
        if (eq(command, name)) return true;
    }
    return false;
}

fn describe(ctx: *Ctx, a: std.mem.Allocator, row: Value, graph: bool) !void {
    try ctx.print("{s}  {s}  {s}  (session {s})\n", .{ text(row, "run_id"), text(row, "state"), text(row, "path"), text(row, "session_id") });
    if (text(row, "reason").len != 0) try ctx.print("  {s}\n", .{text(row, "reason")});
    const report = field(row, "report");
    const states = field(report, "states");
    if (!graph or states != .object) return;
    var it = states.object.iterator();
    while (it.next()) |entry| {
        const state = entry.value_ptr.*;
        const name = entry.key_ptr.*;
        try ctx.print("  {s}  {s}", .{ name, text(state, "status") });
        const deps = field(field(row, "dependencies"), name);
        if (deps == .array and deps.array.items.len > 0) try ctx.print("  <- {s}", .{try core.stringify(a, deps)});
        const items = field(state, "instances");
        if (items == .array) for (items.array.items, 0..) |item, i| try ctx.print("  [{d}] {s}", .{ i, text(item, "status") });
        const outputs = field(state, "outputs");
        if (outputs == .object and outputs.object.count() != 0) try ctx.print("  {s}", .{try core.stringify(a, outputs)});
        try ctx.out("\n");
    }
}

pub fn run(ctx: *Ctx, opts: factory.Options) !u8 {
    const start = eq(opts.command, "start");
    const list = eq(opts.command, "runs");
    const watch = eq(opts.command, "watch");
    var params: ?Value = null;
    if (start) {
        var checked = opts;
        checked.params = opts.params orelse "{}";
        _ = try factory.validate(ctx, try factory.request(ctx, checked));
        params = try std.json.parseFromSliceLeaky(Value, ctx.allocator, checked.params.?, .{ .parse_numbers = false, .duplicate_field_behavior = .use_last });
    }
    var conn = try ctx.connect();
    defer conn.deinit();
    var iteration = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer iteration.deinit();
    var last: i64 = -1;
    while (true) {
        _ = iteration.reset(.retain_capacity);
        const a = iteration.allocator();
        try conn.send("factory.control", .{
            .action = if (watch) "graph" else opts.command,
            .path = if (start) opts.path else null,
            .run_id = if (start or list) null else opts.path,
            .params = params,
        });
        const result = while (try conn.nextAlloc(a, 5000)) |ev| {
            if (core.integer(ev, "seq") != 0) continue;
            const payload = field(ev, "payload");
            if (eq(text(ev, "type"), "error")) return ctx.fail(try ctx.allocator.dupe(u8, text(payload, "message")));
            if (eq(text(ev, "type"), "factory.activity")) break payload;
        } else return ctx.fail("Timed out waiting for Factory");
        const runs = field(result, "runs");
        if (runs != .array or (!list and runs.array.items.len != 1)) return ctx.fail("Invalid Factory activity reply");
        if (list) {
            if (opts.json) try ctx.print("{s}\n", .{try core.stringify(a, result)}) else {
                if (runs.array.items.len == 0) try ctx.out("No Factory runs in this workspace.\n");
                for (runs.array.items) |row| try describe(ctx, a, row, false);
            }
            return 0;
        }
        const row = runs.array.items[0];
        const rev = core.integer(row, "revision");
        if (last != rev) {
            if (opts.json) try ctx.print("{s}\n", .{try core.stringify(a, row)}) else try describe(ctx, a, row, watch or eq(opts.command, "graph") or eq(opts.command, "status"));
            last = rev;
        }
        if (!watch) return 0;
        const state = text(row, "state");
        if (!eq(state, "running") and !eq(state, "stopping")) return if (eq(state, "done")) 0 else 1;
        try ctx.io.sleep(.fromMilliseconds(300), .awake);
    }
}
