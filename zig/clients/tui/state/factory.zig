//! Local machine picker. Validation runs in the isolated offline interpreter.
//! Execution uses the same fresh driver session and approvals as the CLI.
const std = @import("std");
const j = @import("state_json.zig");
const Action = @FieldType(@import("../../../core/protocol/commands.zig").FactoryControl, "action");
const api = @import("../../shared/factory.zig");
const launch = @import("new_session.zig");
const words = @import("state_commands.zig").words;
const trim = @import("../../../core/text.zig").trim;
const S = []const u8;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;
const usage = "Usage: /factory [on|off|status|runs|validate NAME|run|start NAME [--params JSON]|graph|watch|stop|resume ID]";

fn flagPath(a: Allocator, home: S) !S {
    return std.fs.path.join(a, &.{ home, "factory-tui.enabled" });
}

pub fn toggle(s: anytype, enabled: bool) !void {
    const action: Action = if (enabled) .enable else .disable;
    try s.request("factory.control", .{ .action = action });
}

pub fn activity(s: anytype, payload: j.Value) !void {
    s.factory_enabled = j.flag(payload, "enabled");
    const action = j.text(payload, "action");
    if (eq(u8, action, "enable") or eq(u8, action, "disable")) {
        if (s.panel != .factory) try status(s);
        return;
    }
    if (s.panel != .factory_runs) return;
    const runs = j.items(j.get(payload, "runs"));
    if (eq(u8, action, "files")) {
        // An on-demand template reply must never replace the live run list.
        const id = s.factory_focus orelse return;
        if (runs.len != 1 or !eq(u8, j.text(runs[0], "run_id"), &id)) return;
        const doc = try j.snapshot(s.allocator, runs[0]);
        s.clearFactoryDocuments();
        s.factory_documents = doc;
        return;
    }
    if (!eq(u8, action, "runs") and runs.len == 1) {
        const id = j.text(runs[0], "run_id");
        if (id.len == 32) s.factory_focus = id[0..32].*;
        // A periodic list reply can replace this snapshot before the next draw.
        s.factory_open_graph = eq(u8, action, "graph");
    }
    try s.panels.set(.factory_runs, payload);
}

pub fn documents(s: anytype, id: S) j.Value {
    const doc = s.factory_documents orelse return .null;
    return if (eq(u8, j.text(doc.value, "run_id"), id)) doc.value else .null;
}

pub fn requestFiles(s: anytype, id: S) !void {
    try s.request("factory.control", .{ .action = .files, .run_id = id });
}

pub fn manage(s: anytype, action: Action, id: ?S) !void {
    if (action == .@"resume" and !s.factory_enabled) {
        s.panel = .none;
        return status(s);
    }
    if (s.panel != .factory_runs) {
        s.factory_focus = null;
        s.factory_open_graph = false;
    }
    s.panel = .factory_runs;
    try s.request("factory.control", .{ .action = action, .run_id = id });
}

fn status(s: anytype) !void {
    try s.notice(if (s.factory_enabled) "Factory runs in this TUI are enabled. Open /factory to choose a machine." else "Factory runs in this TUI are off. Use /factory on to enable them.");
}

fn offline(s: anytype, a: Allocator, request: S) !?j.Value {
    const script = try std.fs.path.join(a, &.{ std.fs.path.dirname(s.paths.?.python) orelse ".", "factory_validate.py" });
    const result = api.validatorProcess(a, s.io.?, &.{ "python3", "-I", "-S", script }, request) catch |err| {
        try s.noticeFmt("Cannot start Factory validator ({s}).", .{@errorName(err)});
        return null;
    };
    if (!result.term.success()) {
        try s.noticeFmt("Factory validation failed. {s}", .{trim(result.stderr)});
        return null;
    }
    return std.json.parseFromSliceLeaky(j.Value, a, result.stdout, .{}) catch {
        try s.notice("Invalid response from Factory validator.");
        return null;
    };
}

pub fn command(s: anytype, args: S) !void {
    const paths = s.paths orelse return s.notice("Missing runtime paths.");
    const io = s.io orelse return s.notice("No terminal connection.");
    if (eq(u8, args, "on") or eq(u8, args, "off")) return toggle(s, eq(u8, args, "on"));
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file = try flagPath(a, paths.home);
    const setting = std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(64)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return s.noticeFmt("Cannot read Factory setting ({s}).", .{@errorName(err)}),
    };
    s.factory_enabled = eq(u8, trim(setting), "on");
    if (eq(u8, args, "status")) return status(s);
    const op = words(args);
    if (eq(u8, args, "runs")) return manage(s, .runs, null);
    inline for (.{ "status", "watch", "graph", "stop", "resume" }) |action| {
        if (eq(u8, op.first, action)) {
            if (op.rest.len == 0) return s.notice(usage);
            return manage(s, if (comptime eq(u8, action, "watch")) .graph else @field(Action, action), op.rest);
        }
    }
    const background = eq(u8, op.first, "start");
    const run = background or eq(u8, op.first, "run");
    const browse = args.len == 0 or eq(u8, args, "list");
    if (!browse and ((!run and !eq(u8, op.first, "validate")) or op.rest.len == 0)) return s.notice(usage);
    s.panel = .none;
    if (browse) {
        const library = (try offline(s, a, try api.listRequest(a, s.workspace, paths.home))) orelse return;
        try s.panels.set(.factory, library);
        s.panel = .factory;
        return;
    }
    const target = words(op.rest);
    const option = words(target.rest);
    if (target.rest.len != 0 and (!eq(u8, option.first, "--params") or option.rest.len == 0)) return s.notice(usage);
    const params = if (option.rest.len == 0) null else option.rest;
    return select(s, target.first, params, run, background);
}

pub fn select(s: anytype, path: S, params: ?S, run: bool, background: bool) !void {
    s.panel = .none;
    if (s.paths == null or s.io == null or s.connection != .connected) return s.notice("Connect to pylond first.");
    if (run and !s.factory_enabled) return status(s);
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const request = api.machineRequest(a, path, params, s.workspace, s.paths.?.home) catch return s.notice("Factory --params expects a JSON object.");
    const plan = (try offline(s, a, request)) orelse return;
    const name = j.text(plan, "name");
    const required = j.items(j.get(plan, "required_params"));
    if (!run or (params == null and required.len > 0)) {
        return s.notice(try formatPlan(a, plan));
    }
    if (background) {
        const bindings = if (params) |raw| try std.json.parseFromSliceLeaky(j.Value, a, raw, .{ .parse_numbers = false, .duplicate_field_behavior = .use_last }) else null;
        s.factory_focus = null;
        s.panel = .factory_runs;
        try s.request("factory.control", .{ .action = .start, .path = path, .params = bindings });
        return;
    }
    try launch.begin(s, .{ .name = try a.print("Factory · {s}", .{name}), .prompt = try api.prompt(a, request), .factory = true });
}

fn formatPlan(a: Allocator, plan: j.Value) !S {
    const rows = @import("../panel_rows.zig");
    const name = j.text(plan, "name");
    const inputs = try rows.list(a, j.get(plan, "required_params"), ", ");
    const limits = j.get(plan, "limits");
    const deps = j.get(plan, "dependencies");
    const groups = j.get(plan, "foreach");
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.print("Valid machine · {s}\nRequired parameters · {s}", .{ name, if (inputs.len == 0) "none" else inputs });
    try w.print("\nLimits · {d} parallel · {d} children · {d} transitions", .{ j.int(limits, "max_parallel"), j.int(limits, "max_children"), j.int(limits, "max_transitions") });
    const seconds = j.int(limits, "budget_seconds");
    if (seconds > 0) try w.print(" · {d}s", .{seconds});
    for (j.items(j.get(plan, "states"))) |item| {
        const id = item.string;
        const parents = try rows.list(a, j.get(deps, id), " + ");
        try w.print("\n{s} → {s}", .{ if (parents.len == 0) "Start" else parents, id });
        const group = j.get(groups, id);
        if (group == .object) try w.print(" · foreach {s} · max {d}", .{ j.text(group, "over"), j.int(group, "max") });
    }
    try w.print("\nRun with /factory run {s}{s}", .{ name, if (inputs.len == 0) "" else " --params {...}" });
    return out.written();
}

pub fn report(s: anytype, p: j.Value) !void {
    var out: std.Io.Writer.Allocating = .init(s.allocator);
    defer out.deinit();
    const w = &out.writer;
    const children = j.int(p, "children");
    try w.print("Factory · {s} · {s} · {d} {s}", .{ j.text(p, "name"), j.text(p, "status"), children, if (children == 1) "child" else "children" });
    const reason = j.text(p, "reason");
    if (reason.len > 0) try w.print("\n{s}", .{reason});
    const states = j.get(p, "states");
    if (states == .object) {
        var it = states.object.iterator();
        while (it.next()) |entry| {
            const row = entry.value_ptr.*;
            try w.print("\n{s} · {s}", .{ entry.key_ptr.*, j.text(row, "status") });
            const group = j.get(row, "foreach");
            if (group == .object) try w.print(" · {d}/{d} selected · {d} skipped", .{ j.items(j.get(row, "instances")).len, j.int(group, "total"), j.int(group, "truncated") });
            const outputs = j.get(row, "outputs");
            if (outputs == .object and outputs.object.count() > 0) {
                try w.writeAll("\nOutputs · ");
                try std.json.Stringify.value(outputs, .{}, w);
            }
            const result = j.text(row, "result");
            if (result.len > 0) try w.print("\n{s}", .{result});
        }
    }
    try s.notice(out.written());
    s.entries.items[s.entries.items.len - 1].tone = if (eq(u8, j.text(p, "status"), "done")) .success else .@"error";
}

test "Factory preview displays joins, expansion and run limits without starting a driver" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plan = try std.json.parseFromSliceLeaky(j.Value, a,
        \\{"name":"audit","states":["pick","review","check","report"],"required_params":["topic"],
        \\ "dependencies":{"pick":[],"review":["pick"],"check":["pick"],"report":["check","review"]},
        \\ "foreach":{"review":{"over":"file","max":8}},
        \\ "limits":{"max_parallel":3,"max_children":10,"max_transitions":4,"budget_seconds":120}}
    , .{});
    const text = try formatPlan(a, plan);
    for ([_]S{ "3 parallel · 10 children · 4 transitions · 120s", "Start → pick", "pick → review · foreach file · max 8", "check + review → report", "/factory run audit --params" }) |expected| {
        try std.testing.expect(std.mem.indexOf(u8, text, expected) != null);
    }
}
