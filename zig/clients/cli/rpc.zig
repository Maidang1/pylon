//! Native daemon bridge and Prime JSONL adapter. Native EOF is a flush
//! barrier. Prime owns its current turn and stops it on disconnect.
const std = @import("std");
const core = @import("../shared/client.zig");
const input = @import("rpc_io.zig");
const prime = @import("../rpc/prime.zig");
const Ctx = core.Context;
const Value = std.json.Value;
var stopping = std.atomic.Value(bool).init(false);

fn stop(_: std.posix.SIG) callconv(.c) void {
    stopping.store(true, .release);
}

const help =
    \\pylon-agent rpc [--prime [--daemon]] | pylon-agent --mode rpc [--prime|--native] [--no-session]
    \\
    \\--mode rpc detects the first JSONL type. Prime commands such as
    \\  {"id":"1","type":"get_state"}
    \\  {"id":"2","type":"prompt","message":"Summarize this repository"}
    \\receive response frames followed by streaming agent events. Dotted types
    \\select the native transport. Plain rpc defaults to native.
    \\Prime accepts --session PATH|ID, --continue, --cwd DIR and model launch
    \\options. Keep stdin open through agent_end for a plain prompt.
    \\Use --prime --daemon for persistent schedules, heartbeats, messaging and
    \\observation on the chosen Pylon socket. Conflicts with --no-session.
    \\  {"id":"3","type":"prompt_and_wait","message":"Check the current branch"}
    \\  {"id":"4","type":"wait_for_idle","timeoutMs":5000,"waitForRlmQuiescence":true}
    \\EOF drains explicit waits before stopping any remaining active turn.
    \\Daemon requests also include wait_for_headless_completion, restore_actions,
    \\list_kernel_bash, tail_kernel_bash, kill_kernel_bash and factory_activity.
    \\Start a worker with create, attach or --session ID. Use detach to release
    \\client input holds and update_snapshot to checkpoint the unsent queue.
    \\create accepts noSession for a private worker or sessionDir for a separate store.
    \\  {"id":"5","type":"attach","capabilities":["slim_attach","chunked_snapshot"]}
    \\  {"id":"6","type":"get_messages","page":{"from":"end","limit":50}}
    \\shutdown exits this worker. kill also archives the root and cancels jobs.
    \\delete_saved_session unlinks an unloaded local journal by absolute path.
    \\Use abort_retry for a provider retry or set_transport for Codex streaming.
    \\Use get_semantic_edges for request links and worker_deliver_message for
    \\inbox delivery. Custom rows use append_custom_message and restore_next_turn.
    \\Use import_jsonl with allBranches:true to copy a Prime v2/v3 tree.
    \\  {"id":"7","type":"import_jsonl","inputPath":"chat.jsonl","allBranches":true}
    \\mark_anthropic_warning_shown records an acknowledgement. Manage credentials
    \\with set_mcp_static_token, remove_mcp_connection or replace_acp_mcp_servers.
    \\Use acquire_session_input_pause and release_session_input_pause to hold
    \\queued input, cancel_prompt_admission for one supplied admissionId and
    \\retire_continuations to pause a persistent goal after interruption.
    \\
    \\Native pylond protocol over UTF-8 JSON Lines. The caller has the same access
    \\as a local daemon client. For ACP editors use pylon-agent acp.
    \\
    \\Write one command per stdin line, for example
    \\  {"type":"session.create","payload":{"title":"RPC session"}}
    \\  {"type":"prompt.submit","payload":{"text":"Summarize this repository"}}
    \\
    \\Read daemon envelopes from stdout: {type,session_id,seq,payload}. Direct replies
    \\use seq 0. Session replay, streamed updates and unsolicited events share stdout.
    \\Use native IDs such as call_id to answer approval.request via approval.resolve.
    \\For question.request send question.resolve with call_id and a string answer
    \\(null to cancel). Questions expire when the last interactive client detaches.
    \\Project MCP trust requests require an explicit mcp.trust decision. The bridge
    \\leaves these decisions to the controller. Diagnostics go to stderr.
    \\
    \\The initial workspace is the current directory. Keep stdin open until the
    \\events you need arrive (for prompts, turn.finished). EOF drains synchronous
    \\replies and detaches. Active turns and pending approvals belong to pylond.
    \\A lost daemon connection exits with status 1. Reattach by session ID to replay.
;

pub fn run(ctx: *Ctx, args: []const []const u8) !u8 {
    return options(ctx, args, .native, .rpc);
}

pub fn mode(ctx: *Ctx, args: []const []const u8) !u8 {
    return options(ctx, args, .detect, .rpc);
}

pub fn printMode(ctx: *Ctx, args: []const []const u8, json: bool) !u8 {
    return options(ctx, args, .prime, if (json) .json else .text);
}

const Transport = enum { native, detect, prime, daemon };
fn options(ctx: *Ctx, args: []const []const u8, default: Transport, output: prime.Output) !u8 {
    const rest = if (args.len > 0) args[1..] else args;
    if (rest.len == 1 and (core.eq(rest[0], "--help") or core.eq(rest[0], "-h"))) {
        try ctx.out(if (output == .rpc) help ++ "\n" else "Usage: pylon-agent --mode json|text --prime [-p] [--no-session] [--session ID|PATH] [PROMPT ...]\n");
        return 0;
    }
    var transport = default;
    var daemon = false;
    var native = false;
    var prompts: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const flag = rest[i];
        if (output != .rpc and core.eq(flag, "--")) {
            try prompts.appendSlice(ctx.allocator, rest[i + 1 ..]);
            break;
        } else if (output != .rpc and (core.eq(flag, "-p") or core.eq(flag, "--print"))) {
            continue;
        } else if (output != .rpc and (!std.mem.startsWith(u8, flag, "-") or core.eq(flag, "-"))) {
            try prompts.append(ctx.allocator, flag);
        } else if (core.eq(flag, "--prime")) {
            transport = .prime;
        } else if (output == .rpc and core.eq(flag, "--daemon")) {
            daemon = true;
        } else if (output == .rpc and core.eq(flag, "--native")) {
            native = true;
            transport = .native;
        } else if (core.eq(flag, "--session") or core.eq(flag, "--resume") or core.eq(flag, "-r")) {
            i += 1;
            if (i == rest.len) return ctx.fail("RPC resume needs a session path or ID");
            ctx.session_id = rest[i];
            transport = .prime;
        } else if (core.eq(flag, "--continue") or core.eq(flag, "-c")) {
            ctx.session_id = "latest";
            transport = .prime;
        } else if (core.eq(flag, "--cwd")) {
            i += 1;
            if (i == rest.len) return ctx.fail("Missing directory after --cwd");
            try std.process.setCurrentPath(ctx.io, try core.path(ctx, rest[i]));
            ctx.paths.workspace = try std.process.currentPathAlloc(ctx.io, ctx.allocator);
            ctx.workspace_override = true;
        } else if (core.eq(flag, "--search")) {
            try ctx.env.put("PYLON_WEB_SEARCH", "1");
        } else if (core.eq(flag, "--subagent-effort")) {
            const usage = @import("streaming.zig").effort_usage;
            i += 1;
            if (i == rest.len) return ctx.fail(usage);
            ctx.subagent_effort = std.meta.stringToEnum(core.SubagentEffort, rest[i]) orelse return ctx.fail(usage);
        } else if (core.eq(flag, "--daemon-socket")) {
            i += 1;
            if (i == rest.len) return ctx.fail("Missing --daemon-socket path");
            ctx.paths.socket = try core.path(ctx, rest[i]);
            try ctx.env.put("PYLON_SOCK", ctx.paths.socket);
        } else {
            const autonomous = @import("autonomous.zig");
            if (autonomous.isOption(flag)) {
                const count = autonomous.consume(ctx.allocator, &ctx.autonomous, rest[i..]) catch return ctx.fail(autonomous.usage);
                i += count - 1;
                continue;
            }
            const used = try @import("launch.zig").consume(ctx, rest[i..]);
            if (used == 0) return ctx.fail(if (output == .rpc) "Usage: pylon-agent rpc [--help]" else try ctx.allocator.print("Unknown Prime print option: {s}", .{flag}));
            i += used - 1;
        }
    }
    if (daemon and (native or ctx.no_session)) return ctx.fail("Prime --daemon conflicts with --native and --no-session");
    if (daemon) transport = .daemon;
    if (rest.len != 0) _ = try @import("launch.zig").prepare(ctx, &.{});
    if (output != .rpc and (prompts.items.len == 0 or (prompts.items.len == 1 and core.eq(prompts.items[0], "-")))) {
        if (try std.Io.File.stdin().isTty(ctx.io)) return ctx.fail("Provide a prompt as an argument or on stdin");
        const input_text = try core.readStdin(ctx);
        if (std.mem.trim(u8, input_text, " \t\r\n").len == 0) return ctx.fail("Provide a prompt as an argument or on stdin");
        prompts.clearRetainingCapacity();
        try prompts.append(ctx.allocator, input_text);
    }
    if (ctx.session_id != null and (ctx.no_session or transport == .native)) return ctx.fail("Session selection requires persistent Prime RPC mode");
    if (ctx.subagent_effort != null and (ctx.session_id != null or transport == .native)) return ctx.fail("--subagent-effort requires a new Prime RPC session");
    stopping.store(false, .release);
    const action: std.posix.Sigaction = .{ .handler = .{ .handler = stop }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var old_int: std.posix.Sigaction = undefined;
    var old_term: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, &action, &old_int);
    defer std.posix.sigaction(.INT, &old_int, null);
    std.posix.sigaction(.TERM, &action, &old_term);
    defer std.posix.sigaction(.TERM, &old_term, null);
    if (ctx.no_session) return @import("../shared/private_daemon.zig").run(ctx, serve, .{ transport, output, prompts.items });
    return serve(ctx, transport, output, prompts.items);
}

fn serve(ctx: *Ctx, initial: Transport, output: prime.Output, prompts: []const []const u8) !u8 {
    var transport: Transport = if (initial == .daemon) .prime else initial;
    var conn = try ctx.connectOptions(.{ .restart_stale = initial != .daemon });
    // The startup context is an arena for short CLI commands. A controller may
    // remain attached for hours, so only its initial connection uses that arena.
    const allocator = if (@import("builtin").is_test) std.testing.allocator else std.heap.smp_allocator;
    var socket_ctx = ctx.*;
    socket_ctx.allocator = allocator;
    socket_ctx.mute_errors = true;
    var buffer: std.ArrayList(u8) = .empty;
    buffer.appendSlice(allocator, conn.buffer.items) catch |err| {
        conn.deinit();
        return err;
    };
    conn.buffer.deinit(ctx.allocator);
    conn.buffer = buffer;
    conn.ctx = &socket_ctx;
    defer conn.deinit();
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var frame_ctx = ctx.*;
    frame_ctx.allocator = scratch.allocator();
    var bridge = prime.Bridge{ .ctx = &frame_ctx, .conn = &conn, .initial = ctx.session_id, .persistent = ctx.allocator, .launch = ctx.launch_options orelse .{} };
    if (initial == .daemon) bridge.daemon = .{};
    defer bridge.deinit();
    if (output != .rpc) {
        frame_ctx.mute_errors = true;
        return bridge.print(output, prompts, &scratch, &stopping) catch |err| return ctx.fail(frame_ctx.last_error orelse @errorName(err));
    }
    var stdin = input.Input.init(ctx.io);
    defer stdin.deinit();
    var lines = input.Lines.init(allocator);
    defer lines.deinit();
    try stdin.start();
    var flush_id: ?[]const u8 = null;
    defer if (flush_id) |id| allocator.free(id);
    while (true) {
        if (stopping.load(.acquire)) return 0;
        var progressed = false;
        if (try stdin.poll()) |bytes| {
            progressed = true;
            try lines.feed(bytes);
            while (lines.next(stdin.eof)) |line| {
                if (line.len == 0) continue;
                defer _ = scratch.reset(.free_all);
                if (transport == .detect) transport = if (prime.native(scratch.allocator(), line)) .native else .prime;
                if (transport == .prime) {
                    frame_ctx.mute_errors = true;
                    try bridge.line(line);
                    if (bridge.closed) return 0;
                    continue;
                }
                const frame = parse(scratch.allocator(), line) catch |err| return ctx.fail(switch (err) {
                    error.UnsupportedProtocolVersion => "Unsupported RPC protocol version",
                    error.InvalidCommand => "Invalid RPC command: expected {type, payload?: object}",
                    error.OutOfMemory => return err,
                    else => "Invalid RPC input: expected one JSON command per line",
                });
                conn.sendValue(core.text(frame, "type"), payload(frame)) catch |err| return connectionError(ctx, err);
            }
            if (stdin.eof and transport != .prime) {
                flush_id = try core.uuid(&socket_ctx);
                conn.sendCommand(.{ .@"rpc.flush" = .{ .request_id = flush_id.? } }) catch |err| return connectionError(ctx, err);
            } else try stdin.start();
        }
        // A pipe can close immediately after sending a blocking request.
        if (stdin.eof and transport == .prime and !bridge.waitingForReply()) return 0;
        // Limit each pass so a busy session never starves controller input.
        for (0..64) |_| {
            defer _ = scratch.reset(.free_all);
            const event = try next(ctx, &conn, scratch.allocator()) orelse break;
            progressed = true;
            if (transport == .prime) {
                try bridge.event(event);
                continue;
            }
            if (flush_id) |id| {
                if (core.eq(core.text(event, "type"), "rpc.flushed") and core.eq(core.text(core.field(event, "payload"), "request_id"), id)) return 0;
            }
            try frame_ctx.print("{s}\n", .{try core.stringify(scratch.allocator(), event)});
        }
        if (bridge.daemon) |*d| {
            defer _ = scratch.reset(.free_all);
            try d.poll(&bridge);
        }
        if (!progressed) try ctx.io.sleep(.fromMilliseconds(5), .awake);
    }
}

fn next(ctx: *Ctx, conn: *core.Connection, allocator: std.mem.Allocator) !?Value {
    return conn.nextAlloc(allocator, 0) catch |err| return connectionError(ctx, err);
}

fn connectionError(ctx: *Ctx, err: anyerror) anyerror {
    if (err == error.OutOfMemory or err == error.Canceled) return err;
    return ctx.fail("RPC connection to pylond was lost");
}

fn parse(a: std.mem.Allocator, line: []const u8) !Value {
    const frame = try std.json.parseFromSliceLeaky(Value, a, line, .{ .allocate = .alloc_always, .duplicate_field_behavior = .use_last });
    if (core.text(frame, "type").len == 0) return error.InvalidCommand;
    try @import("../../core/protocol/wire.zig").checkVersion(frame.object);
    if (frame.object.get("payload")) |p| if (p != .object) return error.InvalidCommand;
    return frame;
}
fn payload(frame: Value) Value {
    return frame.object.get("payload") orelse frame;
}

test "RPC accepts native top-level fields and rejects malformed commands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const frame = try parse(a, "{\"type\":\"rpc.flush\",\"request_id\":\"caller\"}");
    try std.testing.expectEqualStrings("caller", core.text(payload(frame), "request_id"));
    const wrapped = try parse(a, "{\"type\":\"session.create\",\"payload\":{\"title\":\"RPC\"}}");
    try std.testing.expectEqualStrings("RPC", core.text(payload(wrapped), "title"));
    const empty_payload = try parse(a, "{\"type\":\"session.list\",\"query\":\"ignored\",\"payload\":{}}");
    try std.testing.expectEqual(@as(usize, 0), payload(empty_payload).object.count());
    _ = try parse(a, "{\"version\":1,\"type\":\"session.list\"}");
    try std.testing.expectError(error.UnsupportedProtocolVersion, parse(a, "{\"version\":2,\"type\":\"session.create\"}"));
    try std.testing.expectError(error.UnsupportedProtocolVersion, parse(a, "{\"version\":\"1\",\"type\":\"session.create\",\"payload\":{}}"));
    const duplicate = try parse(a, "{\"type\":null,\"type\":\"session.list\",\"payload\":null,\"payload\":{}}");
    try std.testing.expectEqualStrings("session.list", core.text(duplicate, "type"));
    for ([_][]const u8{ "null", "[]", "{}", "false", "1", "\"string\"", "{\"type\":\"\"}", "{\"type\":1}", "{\"type\":false}", "{\"type\":{}}", "{\"type\":\"x\",\"payload\":null}", "{\"type\":\"x\",\"payload\":[]}", "{\"type\":\"x\",\"payload\":false}", "{\"type\":\"x\",\"payload\":1}", "{\"type\":\"x\",\"payload\":\"string\"}" }) |line| {
        try std.testing.expectError(error.InvalidCommand, parse(a, line));
    }
}

test "RPC distinguishes malformed JSON from invalid command shape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "bad JSON", "{", "{\"type\":\"x\"}{}", "{\"type\":\"x\",}" }) |line| {
        const parsed = parse(arena.allocator(), line);
        if (parsed) |_| return error.TestUnexpectedResult else |err| {
            try std.testing.expect(err != error.InvalidCommand);
        }
    }
}

test "RPC rejects unsupported arguments before connecting" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env = std.process.Environ.Map.init(arena.allocator());
    var ctx: Ctx = .{
        .allocator = arena.allocator(),
        .io = std.testing.io,
        .env = &env,
        .paths = .{ .home = "", .socket = "", .workspace = "", .binary = "", .python = "" },
        .mute_errors = true,
    };
    for ([_][]const []const u8{ &.{ "rpc", "extra" }, &.{ "rpc", "--help", "extra" }, &.{ "rpc", "--jsonl" } }) |args| {
        try std.testing.expectError(error.CommandFailed, run(&ctx, args));
        try std.testing.expectEqualStrings("Usage: pylon-agent rpc [--help]", ctx.last_error.?);
    }
}

test "RPC frames and output can be discarded without retaining socket data" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var ctx: Ctx = .{
        .allocator = a,
        .io = std.testing.io,
        .env = &env,
        .paths = .{ .home = "", .socket = "", .workspace = "", .binary = "", .python = "" },
        .mute_errors = true,
    };
    var fds: [2]std.c.fd_t = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.SocketPairFailed;
    var conn = core.Connection{ .ctx = &ctx, .stream = .{ .socket = .{ .handle = fds[0], .address = undefined } } };
    defer conn.deinit();
    var peer = core.Connection{ .ctx = &ctx, .stream = .{ .socket = .{ .handle = fds[1], .address = undefined } } };
    defer peer.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    for (0..256) |_| {
        const frame = try parse(scratch.allocator(), "{\"type\":\"prompt.submit\",\"payload\":{\"text\":\"literal\"}}");
        try conn.sendValue(core.text(frame, "type"), payload(frame));
        _ = scratch.reset(.free_all);
        const sent = (try next(&ctx, &peer, scratch.allocator())).?;
        try std.testing.expectEqualStrings("literal", core.text(core.field(sent, "payload"), "text"));
        // Two buffered events prove the socket's retained bytes are not scratch.
        try peer.write("{\"type\":\"llm.text_delta\",\"payload\":{\"delta\":\"first\"}}\n{\"type\":\"llm.text_delta\",\"payload\":{\"delta\":\"second\"}}\n");
        for ([_][]const u8{ "first", "second" }) |expected| {
            const event = (try next(&ctx, &conn, scratch.allocator())).?;
            try std.testing.expectEqualStrings(expected, core.text(core.field(event, "payload"), "delta"));
            const encoded = try core.stringify(scratch.allocator(), event);
            try std.testing.expect(std.mem.indexOf(u8, encoded, expected) != null);
            _ = scratch.reset(.free_all);
            try std.testing.expectEqual(@as(usize, 0), scratch.queryCapacity());
        }
    }
}
