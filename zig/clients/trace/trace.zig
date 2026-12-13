//! Native trace scan and loopback HTTP viewer. Viewer assets are embedded at
//! build time; installed trace commands need neither Bun nor a source checkout.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("../shared/client.zig");
const sessionSummary = @import("../shared/session_row.zig").sessionSummary;
const wire = @import("../../core/protocol/wire.zig");
const history = @import("trace_history.zig");
const http = @import("trace_http.zig");
const improvements = @import("trace_improvements.zig");
const skills = @import("trace_skills.zig");
const Value = std.json.Value;

const viewer_usage = "Usage: pylon-agent trace [--no-open]\nBrowse this workspace’s execution history. --no-open prints the local URL without launching a browser.\nSee also trace scan [--json] and trace improve [--json] [--install <review-id>].\n";
const scan_usage = "Usage: pylon-agent trace scan [--json]\nList possible agent problems on the current branch of each session in this workspace.\n";
const improve_usage = "Usage: pylon-agent trace improve [--json] [--install <review-id>]\nReview hints, recorded checks and skill drafts from current workspace branches. Only --install writes a reviewed draft to .pylon/skills/ without overwriting.\n";
const Options = struct { scan: bool = false, improve: bool = false, install: ?[]const u8 = null, help: bool = false, json: bool = false, no_open: bool = false };

fn parseArgs(args: []const []const u8) !Options {
    var options: Options = .{};
    var i: usize = 1; // Includes `trace`, like the other command adapters.
    if (args.len > i and core.eq(args[i], "scan")) {
        options.scan = true;
        i += 1;
    } else if (args.len > i and core.eq(args[i], "improve")) {
        options.improve = true;
        i += 1;
    }
    var flags = true;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (flags and core.eq(arg, "--")) {
            flags = false;
        } else if (flags and (core.eq(arg, "--help") or core.eq(arg, "-h"))) {
            options.help = true;
        } else if (flags and (options.scan or options.improve) and core.eq(arg, "--json")) {
            options.json = true;
        } else if (flags and options.improve and core.eq(arg, "--install")) {
            i += 1;
            if (options.install != null or i >= args.len or args[i].len == 0 or args[i][0] == '-') return error.InvalidInstall;
            options.install = args[i];
        } else if (flags and !options.scan and !options.improve and core.eq(arg, "--no-open")) {
            options.no_open = true;
        } else if (flags and std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownOption;
        } else return error.UnexpectedArgument;
    }
    return options;
}

pub fn run(ctx: *core.Context, args: []const []const u8) !u8 {
    const options = parseArgs(args) catch |err| {
        if (err == error.InvalidInstall) return ctx.fail("Expected one --install <review-id> from pylon-agent trace improve.");
        return ctx.fail(if (err == error.UnknownOption) "Unknown trace option. Run pylon-agent trace --help." else "Unexpected trace argument. Run pylon-agent trace --help.");
    };
    if (options.help) {
        try ctx.out(if (options.scan) scan_usage else if (options.improve) improve_usage else viewer_usage);
        return 0;
    }
    if (options.scan) return scan(ctx, options.json);
    if (options.improve) return improve(ctx, options);
    return viewer(ctx, options.no_open);
}

const QueryResult = union(enum) {
    data: Value,
    failure: struct { message: []const u8, status: std.http.Status = .bad_gateway },
};

/// Every query uses a separate, unattached daemon connection. It cannot consume
/// a simultaneous HTTP request's reply or change an active session's selection.
fn query(base: *core.Context, command: wire.CommandPayload, reply: wire.Event) !QueryResult {
    var ctx = base.*;
    ctx.last_error = null;
    ctx.mute_errors = true;
    var conn = ctx.connectOptions(.{ .restart_stale = false }) catch |err| {
        return queryFailure(&ctx, err);
    };
    defer conn.deinit();
    if (!conn.supports_session_trace) return .{ .failure = .{
        .message = "This daemon predates trace viewing. After active work finishes, run pylon-agent daemon restart.",
        .status = .service_unavailable,
    } };
    conn.sendCommand(command) catch |err| return queryFailure(&ctx, err);
    while (conn.next(30_000) catch |err| return queryFailure(&ctx, err)) |event| {
        if (core.integer(event, "seq") != 0) continue;
        if (core.eq(core.text(event, "type"), "error")) {
            const message = core.text(core.field(event, "payload"), "message");
            return .{ .failure = .{
                .message = message,
                .status = if (std.mem.find(u8, message, "Unknown session") != null) .not_found else .bad_gateway,
            } };
        }
        if (core.eq(core.text(event, "type"), @tagName(reply))) return .{ .data = core.field(event, "payload") };
    }
    return .{ .failure = .{ .message = try std.fmt.allocPrint(ctx.allocator, "Timed out waiting for daemon event {s}", .{@tagName(reply)}) } };
}

fn queryFailure(ctx: *const core.Context, err: anyerror) QueryResult {
    const message = if (err == error.CommandFailed) ctx.last_error orelse @errorName(err) else @errorName(err);
    return .{ .failure = .{ .message = message } };
}

fn build(ctx: *core.Context, payload: Value, leaf: ?i64) !Value {
    const entries = core.field(payload, "entries");
    if (entries != .array) return error.InvalidTraceReply;
    return history.buildTrace(ctx.allocator, entries.array.items, leaf);
}

fn historyError(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidLeaf => "This branch is no longer a leaf. Reload the current trace.",
        error.IncompleteAncestry => "Incomplete journal ancestry",
        error.InvalidTraceReply => "Invalid session.trace reply from daemon",
        else => @errorName(err),
    };
}

const ScanResult = struct {
    id: []const u8,
    title: []const u8,
    problems: ?Value = null,
    @"error": ?[]const u8 = null,
};
fn scan(ctx: *core.Context, as_json: bool) !u8 {
    const listed = try query(ctx, .{ .@"session.list" = .{ .scope = "workspace" } }, .@"session.list_result");
    if (listed == .failure) return ctx.fail(listed.failure.message);
    const sessions = core.field(listed.data, "sessions");
    if (sessions != .array) return ctx.fail("Invalid session.list reply from daemon");
    var results: std.ArrayList(ScanResult) = .empty;
    for (sessions.array.items) |row| {
        const session = try sessionSummary(ctx.allocator, row);
        const id = session.id;
        const title = if (session.title.len > 0) session.title else id;
        const result = try query(ctx, .{ .@"session.trace" = .{ .session_id = id } }, .@"session.trace_result");
        if (result == .failure) {
            try results.append(ctx.allocator, .{ .id = id, .title = title, .@"error" = result.failure.message });
            continue;
        }
        const trace = build(ctx, result.data, null) catch |err| {
            try results.append(ctx.allocator, .{ .id = id, .title = title, .@"error" = historyError(err) });
            continue;
        };
        const problems = core.field(trace, "problems");
        if (problems == .array and problems.array.items.len > 0) {
            const first_prompt = session.first_prompt;
            try results.append(ctx.allocator, .{
                .id = id,
                .title = if (session.title.len == 0 and first_prompt.len > 0) first_prompt else title,
                .problems = problems,
            });
        }
    }
    if (as_json) {
        const bytes = try std.json.Stringify.valueAlloc(ctx.allocator, results.items, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
        try ctx.print("{s}\n", .{bytes});
    } else if (results.items.len == 0) {
        try ctx.print("No problems found in {d} session{s}.\n", .{ sessions.array.items.len, if (sessions.array.items.len == 1) "" else "s" });
    } else for (results.items) |result| {
        try ctx.print("{s}  {s}\n", .{ result.id, result.title });
        if (result.@"error") |message| {
            try ctx.print("  could not read trace: {s}\n", .{message});
            continue;
        }
        for (result.problems.?.array.items) |problem| {
            const detail = core.text(problem, "detail");
            var lines = std.mem.splitScalar(u8, detail, '\n');
            const first_line = lines.next().?;
            try ctx.print("  [{s}] #{d} {s}", .{ core.text(problem, "severity"), core.integer(problem, "stepId"), core.text(problem, "title") });
            if (first_line.len > 0) try ctx.print(" — {s}", .{first_line});
            try ctx.out("\n");
        }
    }
    return 0;
}

const Findings = struct {
    sessionRef: []const u8,
    hints: []const improvements.Hint = &.{},
    checks: []const improvements.Check = &.{},
    delegations: []const improvements.Delegation = &.{},
    children: struct { total: usize = 0, done: usize = 0, failed: usize = 0 } = .{},
    @"error": ?[]const u8 = null,
};

fn improve(ctx: *core.Context, options: Options) !u8 {
    const a = ctx.allocator;
    const listed = try query(ctx, .{ .@"session.list" = .{ .scope = "workspace" } }, .@"session.list_result");
    if (listed == .failure) return ctx.fail("Could not list workspace sessions. Check the daemon with pylon-agent daemon status.");
    const sessions = core.field(listed.data, "sessions");
    if (sessions != .array) return ctx.fail("Invalid session.list reply from daemon");
    var reports: std.ArrayList(Findings) = .empty;
    var evidence: std.ArrayList(skills.Evidence) = .empty;
    for (sessions.array.items) |row| {
        // Drop raw history before fetching another session. All findings use
        // numbers or fixed vocabulary. Only the session reference is dynamic.
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        var local = ctx.*;
        local.allocator = arena.allocator();
        const session = try sessionSummary(local.allocator, row);
        const report = try reports.addOne(a);
        report.* = .{ .sessionRef = try skills.sessionRef(a, session.id) };
        for (session.children) |child| {
            report.children.total += 1;
            if (core.eq(child.status, "done")) report.children.done += 1;
            if (core.eq(child.status, "failed") or core.eq(child.status, "killed")) report.children.failed += 1;
        }
        const result = try query(&local, .{ .@"session.trace" = .{ .session_id = session.id } }, .@"session.trace_result");
        if (result == .failure) {
            report.@"error" = "Could not read trace. Inspect this session in the viewer.";
            continue;
        }
        const trace = build(&local, result.data, null) catch |err| {
            report.@"error" = historyError(err);
            continue;
        };
        const analysis = try improvements.analyze(local.allocator, trace);
        report.hints = try a.dupe(improvements.Hint, analysis.hints.items);
        report.checks = try a.dupe(improvements.Check, analysis.checks.items);
        report.delegations = try a.dupe(improvements.Delegation, analysis.delegations.items);
        for (analysis.workflows.items) |flow| try evidence.append(a, .{ .sessionRef = report.sessionRef, .workflow = flow });
    }
    const drafts = try skills.extract(a, evidence.items);
    var installed: ?[]const u8 = null;
    if (options.install) |review| {
        const root = try std.Io.Dir.openDirAbsolute(ctx.io, ctx.paths.workspace, .{});
        defer root.close(ctx.io);
        installed = skills.install(ctx.io, root, drafts, review) catch |err| switch (err) {
            error.UnknownReviewId => return ctx.fail("Unknown or stale review ID. Review pylon-agent trace improve again."),
            error.PathAlreadyExists => return ctx.fail("Skill directory already exists. Refusing to overwrite it."),
            else => return ctx.fail(try a.print("Cannot install project skill ({s}). Check permissions and symlinks.", .{@errorName(err)})),
        };
    }
    if (options.json) {
        try ctx.print("{f}\n", .{std.json.fmt(.{ .sessions = reports.items, .skills = drafts, .installed = installed, .feedback = skills.feedback }, .{ .whitespace = .indent_2, .emit_null_optional_fields = false })});
        return 0;
    }
    try ctx.print("{d} current workspace branches. Match session references in pylon-agent trace.\n", .{reports.items.len});
    for (reports.items) |r| {
        if (r.@"error" == null and r.hints.len + r.checks.len + r.delegations.len + r.children.total == 0) continue;
        try ctx.print("\nSession {s}\n", .{r.sessionRef});
        if (r.@"error") |msg| try ctx.print("  {s}\n", .{msg});
        for (r.hints) |h| {
            try ctx.print("  [{s}] #{d}", .{ h.rule, h.stepId });
            if (h.relatedStepId) |id| try ctx.print(" (prior #{d})", .{id});
            if (h.compactionId) |id| try ctx.print(" (compaction #{d})", .{id});
            if (h.outputBytes) |bytes| try ctx.print(" ({d} bytes)", .{bytes});
            try ctx.print("  {s}\n", .{h.action});
        }
        for (r.checks) |check| {
            try ctx.print("  #{d} {s} {s} {s}", .{ check.stepId, @tagName(check.source), check.runner, @tagName(check.result) });
            if (check.exitCode) |code| try ctx.print(" (exit {d})", .{code});
            if (check.attempts) |attempts| try ctx.print(" (attempts {d})", .{attempts});
            try ctx.out("\n");
        }
        for (r.delegations) |d| try ctx.print("  #{d} {s} call {s}\n", .{ d.stepId, d.operation, if (d.ok) "returned" else "failed" });
        if (r.children.total > 0) try ctx.print("  Subagents in session: {d} total, {d} done, {d} failed or killed. Verify their results separately.\n", .{ r.children.total, r.children.done, r.children.failed });
    }
    if (installed) |name| {
        try ctx.print("\nInstalled .pylon/skills/{s}/SKILL.md\n", .{name});
    } else if (drafts.len == 0) {
        try ctx.out("\nNo matching pair of completed, verified workflows. No skills written.\n");
    } else for (drafts) |draft| {
        try ctx.print("\nReview .pylon/skills/{s}/SKILL.md\n{s}\nInstall only after review with pylon-agent trace improve --install {s}\n", .{ draft.name, draft.markdown, draft.reviewId });
    }
    try ctx.print("\n{s}\n", .{skills.feedback});
    return 0;
}

fn response(ctx: *core.Context, selected: http.Route) !http.Response {
    const a = ctx.allocator;
    switch (selected) {
        .response => |ready| return ready,
        .sessions => {
            const result = try query(ctx, .{ .@"session.list" = .{ .scope = "workspace" } }, .@"session.list_result");
            return switch (result) {
                .failure => |failure| http.failure(a, failure.message, failure.status),
                .data => |payload| blk: {
                    const sessions = core.field(payload, "sessions");
                    if (sessions != .array) break :blk http.failure(a, "Invalid session.list reply from daemon", .bad_gateway);
                    for (sessions.array.items) |*row| if (row.* == .object) {
                        try row.object.put(a, "sessionRef", .{ .string = try skills.sessionRef(a, core.text(row.*, "id")) });
                    };
                    break :blk http.json(a, sessions, .ok);
                },
            };
        },
        .session => |session| {
            const result = try query(ctx, .{ .@"session.trace" = .{ .session_id = session.id } }, .@"session.trace_result");
            if (result == .failure) return http.failure(a, result.failure.message, result.failure.status);
            var trace = build(ctx, result.data, session.leaf) catch |err| {
                return http.failure(a, historyError(err), if (err == error.InvalidLeaf) .bad_request else .bad_gateway);
            };
            const analysis = try improvements.analyze(a, trace);
            const findings = .{ .sessionRef = try skills.sessionRef(a, session.id), .hints = analysis.hints.items, .checks = analysis.checks.items, .delegations = analysis.delegations.items };
            const bytes = try std.json.Stringify.valueAlloc(a, findings, .{ .emit_null_optional_fields = false });
            try trace.object.put(a, "improvements", try std.json.parseFromSliceLeaky(Value, a, bytes, .{}));
            return http.json(a, trace, .ok);
        },
    }
}

fn handleConnection(base: *core.Context, host: []const u8, stream: std.Io.net.Stream) void {
    defer stream.close(base.io);
    // Connections are concurrent, so they must not share the startup arena.
    // Releasing each request also keeps repeated refreshes from retaining traces.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var ctx = base.*;
    ctx.allocator = arena.allocator();
    var read_buffer: [64 * 1024]u8 = undefined;
    var write_buffer: [16 * 1024]u8 = undefined;
    var reader = stream.reader(ctx.io, &read_buffer);
    var writer = stream.writer(ctx.io, &write_buffer);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = server.receiveHead() catch |err| {
        std.log.warn("trace viewer request error: {s}", .{@errorName(err)});
        if (err == error.HttpHeadersOversize) {
            writer.interface.writeAll("HTTP/1.1 431 Request Header Fields Too Large\r\nContent-Type: application/json; charset=utf-8\r\nConnection: close\r\n\r\n{\"error\":\"Request headers too large\"}") catch {};
            writer.interface.flush() catch {};
        }
        return;
    };
    var host_header: []const u8 = "";
    var headers = request.iterateHeaders();
    while (headers.next()) |header| if (std.ascii.eqlIgnoreCase(header.name, "host")) {
        host_header = header.value;
        break;
    };
    const selected = http.route(ctx.allocator, request.head.method, host_header, host, request.head.target) catch |err| {
        std.log.warn("trace viewer route error: {s}", .{@errorName(err)});
        const bad = http.failure(ctx.allocator, "Invalid request", .bad_request) catch return;
        request.respond(bad.body, .{
            .status = bad.status,
            .keep_alive = false,
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = bad.content_type },
                .{ .name = "Cache-Control", .value = "no-store" },
            },
        }) catch {};
        return;
    };
    const result = response(&ctx, selected) catch |err| blk: {
        const msg = if (err == error.CommandFailed) (ctx.last_error orelse @errorName(err)) else @errorName(err);
        break :blk http.failure(ctx.allocator, msg, .bad_gateway) catch return;
    };
    request.respond(result.body, .{
        .status = result.status,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "Content-Type", .value = result.content_type },
            .{ .name = "Cache-Control", .value = "no-store" },
        },
    }) catch {};
}

fn openBrowser(io: std.Io, url: []const u8) void {
    const opener = if (builtin.os.tag == .macos) "open" else "xdg-open";
    var child = std.process.spawn(io, .{ .argv = &.{ opener, url }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return;
    _ = child.wait(io) catch {};
}

fn viewer(ctx: *core.Context, no_open: bool) !u8 {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(ctx.io, .{});
    defer server.deinit(ctx.io);
    const host = try std.fmt.allocPrint(ctx.allocator, "127.0.0.1:{d}", .{server.socket.address.getPort()});
    const url = try std.fmt.allocPrint(ctx.allocator, "http://{s}/", .{host});
    try ctx.print("Pylon trace viewer {s}  (Ctrl+C to stop)\n", .{url});
    var requests: std.Io.Group = .init;
    defer requests.cancel(ctx.io);
    if (!no_open) try requests.concurrent(ctx.io, openBrowser, .{ ctx.io, url });
    while (true) {
        const stream = try server.accept(ctx.io);
        requests.concurrent(ctx.io, handleConnection, .{ ctx, host, stream }) catch |err| {
            stream.close(ctx.io);
            return err;
        };
    }
}

test "trace command flags are scoped to viewer and scan" {
    try std.testing.expect((try parseArgs(&.{ "trace", "improve", "--json" })).improve);
    try std.testing.expectError(error.InvalidInstall, parseArgs(&.{ "trace", "improve", "--install" }));
    try std.testing.expectError(error.UnknownOption, parseArgs(&.{ "trace", "scan", "--install", "id" }));
    try std.testing.expect((try parseArgs(&.{ "trace", "--no-open" })).no_open);
    try std.testing.expect((try parseArgs(&.{ "trace", "scan", "--json" })).json);
    try std.testing.expect((try parseArgs(&.{ "trace", "scan", "-h" })).help);
    try std.testing.expect((try parseArgs(&.{ "trace", "--help" })).help);
    try std.testing.expectError(error.UnknownOption, parseArgs(&.{ "trace", "--json" }));
    try std.testing.expectError(error.UnknownOption, parseArgs(&.{ "trace", "scan", "--no-open" }));
    try std.testing.expectError(error.UnexpectedArgument, parseArgs(&.{ "trace", "other" }));
    try std.testing.expectError(error.UnexpectedArgument, parseArgs(&.{ "trace", "--", "--no-open" }));
}

test {
    _ = improvements;
    _ = skills;
    _ = http;
    _ = history;
}

test "trace improvement replay links acceptance and child evidence on only the selected branch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = try std.json.parseFromSliceLeaky(Value, a,
        \\[
        \\{"type":"turn","id":1,"parent_id":null,"label":"private-label"},
        \\{"type":"event","id":2,"parent_id":1,"event":"ptc.exec_start","payload":{"id":"a","code":"private-code"}},
        \\{"type":"event","id":3,"parent_id":2,"event":"host.call","payload":{"exec_id":"a","tool":"rlm.gather","summary":"private-worker","ok":true}},
        \\{"type":"event","id":4,"parent_id":3,"event":"ptc.exec_end","payload":{"id":"a","spawned_subagents":2,"ok":true}},
        \\{"type":"event","id":5,"parent_id":4,"event":"turn.outcome","payload":{"outcome":"completed","verification":"failed","verification_attempts":3}},
        \\{"type":"event","id":6,"parent_id":4,"event":"turn.outcome","payload":{"outcome":"completed","verification":"passed","verification_attempts":2}}
        \\]
    , .{});
    const current = try history.buildTrace(a, entries.array.items, null);
    const result = try improvements.analyze(a, current);
    try std.testing.expectEqual(1, result.workflows.items.len);
    try std.testing.expectEqualStrings("acceptance", result.workflows.items[0].runner);
    try std.testing.expectEqual(2, result.workflows.items[0].collected.?);
    try std.testing.expectEqual(3, result.delegations.items[0].callId);
    try std.testing.expectEqual(2, result.checks.items[0].attempts.?);
    try std.testing.expectEqualStrings("verification_retries", result.hints.items[0].rule);
    try std.testing.expectEqual(2, core.integer(core.field(current, "steps").array.items[1], "spawnedSubagents"));
    const prior = try improvements.analyze(a, try history.buildTrace(a, entries.array.items, 5));
    try std.testing.expectEqual(0, prior.workflows.items.len);
    try std.testing.expectEqual(.failed, prior.checks.items[0].result);
}
