//! Keep both previews local. The upload view uses the daemon's closed schema.
const std = @import("std");
const api = @import("../../../core/protocol/reporting.zig");
const sharing = @import("../../../core/reporting/trace.zig");
const history = @import("../../trace/trace_history.zig");
const j = @import("../../trace/trace_values.zig");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

pub fn open(s: anytype, args: []const u8) !void {
    if (j.same(args, "preview")) return preview(s, false);
    try control(s, .traces, args);
}

pub fn control(s: anytype, channel: api.Channel, args: []const u8) !void {
    const action = api.parse(channel, args) orelse return s.notice(if (channel == .telemetry)
        "Usage: /telemetry [status|on|off]"
    else
        "Usage: /traces [status|on|off|preview|upload|upload-current|upload-all|login]");
    if (channel == .traces and action == .status) {
        try s.panels.set(.traces, .null);
        s.panel = .traces;
    }
    try s.request("telemetry.control", .{ .channel = channel, .action = action });
    if (action == .upload or action == .upload_all) try s.notice("Checking trace sharing settings. Use /traces off to stop further uploads.");
}

pub fn isStatus(s: anytype) bool {
    const page = s.panels.get(.traces);
    return page == .null or j.yes(j.get(page, "status"));
}

pub fn result(s: anytype, payload: Value) !void {
    const message = j.str(payload, "message");
    if (j.is(payload, "channel", "traces") and j.is(payload, "action", "status")) {
        if (s.panel != .traces or !isStatus(s)) return;
        var arena = std.heap.ArenaAllocator.init(s.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const page = try j.object(a, .{ .rows = j.array(a), .status = j.b(true), .summary = j.s(message) });
        return s.panels.set(.traces, page);
    }
    try s.notice(message);
    if (!j.yes(j.get(payload, "ok"))) s.entries.items[s.entries.items.len - 1].tone = .@"error";
}

pub fn preview(s: anytype, payload_view: bool) !void {
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try s.panels.set(.traces, try j.object(a, .{ .rows = j.array(a), .payload_view = j.b(payload_view), .summary = j.s("Reading local journal…") }));
    s.panel = .traces;
    try s.request("session.trace", .{ .session_id = s.session_id });
}

pub fn apply(s: anytype, payload: Value) !void {
    if (s.panel != .traces or isStatus(s)) return;
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const entries = j.items(j.get(payload, "entries"));
    const page = (if (j.yes(j.get(s.panels.get(.traces), "payload_view")))
        uploadPage(arena.allocator(), entries)
    else
        project(arena.allocator(), entries)) catch |err| {
        s.panel = .none;
        return s.noticeFmt("Could not reconstruct the local trace ({s}).", .{@errorName(err)});
    };
    try s.panels.set(.traces, page);
}

fn uploadPage(a: Allocator, entries: []const Value) !Value {
    var rows = j.array(a);
    const trace = sharing.project(a, entries, null) catch |err| {
        if (err != error.NoTrace) return err;
        return j.object(a, .{ .rows = rows, .payload_view = j.b(true), .summary = j.s("No eligible model steps. Nothing will be uploaded.") });
    };
    const json = try std.json.Stringify.valueAlloc(a, trace, .{ .emit_null_optional_fields = false });
    const summary = try a.print("Current branch · {d} steps · {d} bytes · Local preview only", .{ trace.steps.len, json.len });
    // Wrap long usage rows at field boundaries for narrow terminals.
    var fields = std.mem.splitScalar(u8, json, ',');
    while (fields.next()) |field| try rows.array.append(j.s(if (fields.peek() != null) try a.print("{s},", .{field}) else field));
    return j.object(a, .{ .rows = rows, .payload_view = j.b(true), .summary = j.s(summary) });
}

fn project(a: Allocator, entries: []const Value) !Value {
    const trace = try history.buildTrace(a, entries, null);
    const steps = j.items(j.get(trace, "steps"));
    const problems = j.items(j.get(trace, "problems"));
    const branches = j.items(j.get(trace, "branches"));
    var rows = j.array(a);
    // Diagnostic titles and step kinds use the viewer's fixed vocabulary.
    // Never copy the raw prompt, code, tool arguments or provider response.
    for (problems) |issue| {
        const label = try a.print("#{d}  [{s}] {s}", .{ j.int(j.get(issue, "stepId")), j.str(issue, "severity"), j.str(issue, "title") });
        try rows.array.append(j.s(label));
    }
    var i = steps.len;
    while (i > 0) {
        i -= 1;
        const step = steps[i];
        const status = j.str(step, "status");
        const duration = j.get(step, "durationMs");
        const elapsed = if (duration == .integer) try a.print(" · {d} ms", .{duration.integer}) else "";
        const label = try a.print("#{d}  {s}{s}{s}{s}", .{ j.int(j.get(step, "id")), j.str(step, "kind"), if (status.len > 0) " · " else "", status, elapsed });
        try rows.array.append(j.s(label));
    }
    const summary = if (steps.len == 0) "No recorded steps in this session." else try a.print("Active branch · {d} steps · {d} findings · {d} branch tips\nFindings first, then newest steps. Open pylon-agent trace for details.", .{ steps.len, problems.len, branches.len });
    return j.object(a, .{ .rows = rows, .summary = j.s(summary) });
}

test "trace preview follows the current branch without copying prompt or tool text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = try std.json.parseFromSliceLeaky(Value, a,
        \\[{"type":"turn","id":1,"parent_id":null,"label":"secret task"},
        \\ {"type":"event","id":2,"parent_id":1,"event":"error","payload":{"message":"secret discarded"}},
        \\ {"type":"event","id":3,"parent_id":1,"event":"user.message","payload":{"text":"secret prompt"}},
        \\ {"type":"event","id":4,"parent_id":3,"event":"llm.text_done","payload":{"text":"secret reply"}}]
    , .{});
    const page = try project(a, j.items(source));
    const rows = j.items(j.get(page, "rows"));
    try std.testing.expectEqualStrings("#4  assistant", rows[0].string);
    try std.testing.expectEqualStrings("#3  user", rows[1].string);
    try std.testing.expectEqual(3, rows.len);
    const json = try std.json.Stringify.valueAlloc(a, page, .{});
    try std.testing.expect(std.mem.indexOf(u8, json, "secret") == null);
}

test "sharing slash commands stay local controls even while a model turn is running" {
    const state = @import("state.zig");
    var s = state.State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    s.busy = true;
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "/telemetry", "telemetry", "status" },
        .{ "/telemetry on", "telemetry", "on" },
        .{ "/telemetry off", "telemetry", "off" },
        .{ "/traces", "traces", "status" },
        .{ "/traces on", "traces", "on" },
        .{ "/traces off", "traces", "off" },
        .{ "/traces upload-current", "traces", "upload" },
        .{ "/traces upload", "traces", "upload" },
        .{ "/traces upload-all", "traces", "upload_all" },
        .{ "/traces login", "traces", "login" },
    };
    for (cases) |case| {
        try state.commands.submit(&s, case[0]);
        const frame = try std.json.parseFromSlice(Value, std.testing.allocator, s.outbound.items, .{});
        defer frame.deinit();
        try std.testing.expect(j.is(frame.value, "type", "telemetry.control"));
        const p = j.get(frame.value, "payload");
        try std.testing.expect(j.is(p, "channel", case[1]));
        try std.testing.expect(j.is(p, "action", case[2]));
        s.outbound.clearRetainingCapacity();
    }
    try state.commands.submit(&s, "/traces login secret");
    try state.commands.submit(&s, "/telemetry upload");
    try std.testing.expectEqual(0, s.outbound.items.len);
    try std.testing.expect(s.busy);
}

test "upload preview reconstructs exactly the metadata body and ignores late status replies" {
    const state = @import("state.zig");
    var s = state.State.init(std.testing.allocator);
    defer s.deinit();
    s.connection = .connected;
    try state.commands.submit(&s, "/traces");
    try std.testing.expect(isStatus(&s));
    try std.testing.expect(try s.applyLine(
        \\{"type":"telemetry.result","payload":{"channel":"traces","action":"status","ok":true,"message":"Sharing off"}}
    ));
    try std.testing.expect(j.is(s.panels.get(.traces), "summary", "Sharing off"));
    s.outbound.clearRetainingCapacity();
    try preview(&s, true);
    try std.testing.expect(std.mem.indexOf(u8, s.outbound.items, "session.trace") != null);
    try std.testing.expect(std.mem.indexOf(u8, s.outbound.items, "telemetry.control") == null);
    _ = try s.applyLine(
        \\{"type":"telemetry.result","payload":{"channel":"traces","action":"status","ok":true,"message":"Stale"}}
    );
    _ = try s.applyLine(
        \\{"type":"session.trace_result","payload":{"entries":[{"id":1,"type":"usage","parent_id":null,"input_tokens":7,"model":"secret"},{"id":2,"parent_id":1,"type":"event","event":"llm.text_done","payload":{"text":"secret"}}]}}
    );
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(std.testing.allocator);
    for (s.panels.rows(.traces)) |row| try data.appendSlice(std.testing.allocator, row.string);
    try std.testing.expectEqualStrings(
        \\{"schema":1,"kind":"trace","scope":"branch","steps":[{"kind":"usage","input_tokens":7},{"kind":"assistant"}]}
    , data.items);
    _ = try s.applyLine(
        \\{"type":"telemetry.result","payload":{"channel":"traces","action":"upload","ok":false,"message":"HTTP 403"}}
    );
    try std.testing.expectEqualStrings("HTTP 403", s.entries.items[s.entries.items.len - 1].text);
    try std.testing.expect(s.entries.items[s.entries.items.len - 1].tone == .@"error");
}
