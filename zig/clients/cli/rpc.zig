//! Transparent local daemon JSONL bridge. Stdin and socket progress together;
//! EOF is a protocol barrier, not a cancellation of daemon-owned work.
const std = @import("std");
const core = @import("../shared/client.zig");
const input = @import("rpc_io.zig");
const Ctx = core.Context;
const Value = std.json.Value;

const help =
    \\pylon-agent rpc | pylon-agent --mode rpc
    \\
    \\Local pylond protocol over UTF-8 JSON Lines. The caller has the same access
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
    const rest = if (args.len > 0) args[1..] else args;
    if (rest.len == 1 and (core.eq(rest[0], "--help") or core.eq(rest[0], "-h"))) {
        try ctx.out(help ++ "\n");
        return 0;
    }
    if (rest.len != 0) return ctx.fail("Usage: pylon-agent rpc [--help]");
    var conn = try ctx.connect();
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
    var stdin = input.Input.init(ctx.io);
    defer stdin.deinit();
    var lines = input.Lines.init(allocator);
    defer lines.deinit();
    try stdin.start();
    var flush_id: ?[]const u8 = null;
    defer if (flush_id) |id| allocator.free(id);
    while (true) {
        var progressed = false;
        if (try stdin.poll()) |bytes| {
            progressed = true;
            try lines.feed(bytes);
            while (lines.next(stdin.eof)) |line| {
                if (line.len == 0) continue;
                defer _ = scratch.reset(.free_all);
                const frame = parse(scratch.allocator(), line) catch |err| return ctx.fail(switch (err) {
                    error.UnsupportedProtocolVersion => "Unsupported RPC protocol version",
                    error.InvalidCommand => "Invalid RPC command: expected {type, payload?: object}",
                    error.OutOfMemory => return err,
                    else => "Invalid RPC input: expected one JSON command per line",
                });
                conn.sendValue(core.text(frame, "type"), payload(frame)) catch |err| return connectionError(ctx, err);
            }
            if (stdin.eof) {
                flush_id = try core.uuid(&socket_ctx);
                conn.sendCommand(.{ .@"rpc.flush" = .{ .request_id = flush_id.? } }) catch |err| return connectionError(ctx, err);
            } else try stdin.start();
        }
        // Limit each pass so a busy session never starves controller input.
        for (0..64) |_| {
            defer _ = scratch.reset(.free_all);
            const event = try next(ctx, &conn, scratch.allocator()) orelse break;
            progressed = true;
            if (flush_id) |id| {
                if (core.eq(core.text(event, "type"), "rpc.flushed") and core.eq(core.text(core.field(event, "payload"), "request_id"), id)) return 0;
            }
            try frame_ctx.print("{s}\n", .{try core.stringify(scratch.allocator(), event)});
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
