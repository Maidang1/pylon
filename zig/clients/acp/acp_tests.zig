//! Stateful ACP tests use real local socket pairs. They exercise wire dispatch
//! without a model or daemon, including permission replies while prompts run.
const std = @import("std");
const core = @import("../shared/client.zig");
const wire = @import("acp_protocol.zig");

pub fn exercise(comptime Bridge: type, comptime Session: type) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var ctx = core.Context{ .allocator = a, .io = std.testing.io, .env = &env, .mute_errors = true, .paths = .{ .workspace = "/tmp", .home = "/tmp", .socket = "/tmp/not-used", .binary = "not-used", .python = "not-used" } };
    var output: std.ArrayList(std.json.Value) = .empty;
    var bridge = Bridge{ .ctx = &ctx, .test_output = &output };
    defer bridge.deinit();
    try bridge.receive("not JSON");
    try std.testing.expectEqual(@as(i64, -32700), core.integer(core.field(output.getLast(), "error"), "code"));
    try bridge.receive("[]");
    try std.testing.expectEqual(@as(i64, -32600), core.integer(core.field(output.getLast(), "error"), "code"));
    try bridge.receive("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/close\",\"params\":{\"sessionId\":\"none\"}}");
    try std.testing.expectEqual(@as(i64, -32600), core.integer(core.field(output.getLast(), "error"), "code"));
    try bridge.receive("{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}");
    const initialized = core.field(output.getLast(), "result");
    try std.testing.expect(core.field(initialized, "authMethods") == .array);
    try std.testing.expect(core.field(core.field(core.field(initialized, "agentCapabilities"), "sessionCapabilities"), "close") == .object);
    try std.testing.expect(core.field(output.getLast(), "id") == .null);
    const count = output.items.len;
    try bridge.receive("{\"jsonrpc\":\"2.0\",\"method\":\"unknown\"}");
    try bridge.receive("{\"id\":123,\"result\":{}}");
    try std.testing.expectEqual(count, output.items.len);
    try bridge.receive("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{\"cwd\":\"/tmp\"}}");
    try std.testing.expectEqual(@as(i64, -32602), core.integer(core.field(output.getLast(), "error"), "code"));
    var first = Session{ .ctx = ctx, .operation = .new, .request_id = .{ .integer = 1 }, .id = "one", .phase = .ready };
    var second = Session{ .ctx = ctx, .operation = .new, .request_id = .{ .integer = 2 }, .id = "two", .phase = .ready };
    var one = try pair(&first.ctx);
    defer one[1].deinit();
    first.connection = one[0];
    var two = try pair(&second.ctx);
    defer two[1].deinit();
    second.connection = two[0];
    try bridge.sessions.appendSlice(bridge.allocator, &.{ &first, &second });

    try bridge.receive(try core.stringify(a, .{ .jsonrpc = "2.0", .id = "prompt-one", .method = "session/prompt", .params = .{ .sessionId = "one", .prompt = .{.{ .type = "text", .text = "!literal" }} } }));
    try std.testing.expectEqual(@as(usize, 0), bridge.scratch.queryCapacity());
    try std.testing.expectEqualStrings("prompt-one", first.prompt_id.?.string);
    const submitted = (try one[1].next(0)).?;
    try std.testing.expectEqualStrings("prompt.submit", core.text(submitted, "type"));
    try std.testing.expect(core.boolean(core.field(submitted, "payload"), "literal"));
    try bridge.event(&first, try wire.value(bridge.scratch.allocator(), .{ .type = "approval.request", .session_id = "one", .seq = 1, .payload = .{ .call_id = "edit-one", .kind = "write", .path = "/tmp/x", .diff = "+hello" } }));
    try std.testing.expectEqual(@as(usize, 1), bridge.permissions.items.len);

    // A second session progresses while the first awaits editor permission.
    try bridge.receive(try core.stringify(a, .{ .jsonrpc = "2.0", .id = 20, .method = "session/prompt", .params = .{ .sessionId = "two", .prompt = .{.{ .type = "text", .text = "other turn" }} } }));
    try std.testing.expectEqualStrings("prompt.submit", core.text((try two[1].next(0)).?, "type"));
    try std.testing.expect(first.prompt_id != null and second.prompt_id != null);
    // A duplicate prompt does not submit a second daemon command.
    try bridge.receive(try core.stringify(a, .{ .jsonrpc = "2.0", .id = 21, .method = "session/prompt", .params = .{ .sessionId = "two", .prompt = .{.{ .type = "text", .text = "duplicate" }} } }));
    try std.testing.expect(try two[1].next(0) == null);
    try bridge.receive(try core.stringify(a, .{ .jsonrpc = "2.0", .id = 0, .result = .{ .outcome = .{ .outcome = "selected", .optionId = "allow" } } }));
    const approval = (try one[1].next(0)).?;
    try std.testing.expectEqualStrings("approval.resolve", core.text(approval, "type"));
    try std.testing.expectEqualStrings("allow", core.text(core.field(approval, "payload"), "decision"));

    try bridge.event(&first, try wire.value(bridge.scratch.allocator(), .{ .type = "approval.request", .session_id = "one", .seq = 2, .payload = .{ .call_id = "late-edit", .kind = "write", .path = "/tmp/y" } }));
    try bridge.receive(try core.stringify(a, .{ .jsonrpc = "2.0", .method = "session/cancel", .params = .{ .sessionId = "one" } }));
    try std.testing.expectEqualStrings("stream.interrupt", core.text((try one[1].next(0)).?, "type"));
    try bridge.event(&first, try wire.value(bridge.scratch.allocator(), .{ .type = "turn.finished", .session_id = "one", .seq = 3, .payload = .{ .outcome = "interrupted" } }));
    try std.testing.expect(first.prompt_id != null); // Wait for the daemon to release the turn.
    try bridge.event(&first, try wire.value(bridge.scratch.allocator(), .{ .type = "daemon.status", .session_id = "one", .seq = 4, .payload = .{ .state = "idle" } }));
    try std.testing.expect(first.prompt_id == null and second.prompt_id != null);
    try std.testing.expectEqual(@as(usize, 0), first.active.queryCapacity());
    try std.testing.expectEqual(@as(usize, 0), bridge.scratch.queryCapacity());
    try std.testing.expectEqualStrings("cancelled", core.text(core.field(output.getLast(), "result"), "stopReason"));
    try std.testing.expectEqualStrings("prompt-one", core.text(output.getLast(), "id"));
    try std.testing.expectEqual(@as(usize, 0), bridge.permissions.items.len);
    try bridge.receive(try core.stringify(a, .{ .jsonrpc = "2.0", .id = 1, .result = .{ .outcome = .{ .outcome = "selected", .optionId = "allow" } } }));
    try std.testing.expect(try one[1].next(0) == null); // Never approve a finished turn.

    try bridge.receive(try core.stringify(a, .{ .jsonrpc = "2.0", .id = 30, .method = "session/close", .params = .{ .sessionId = "two" } }));
    try std.testing.expectEqualStrings("stream.interrupt", core.text((try two[1].next(0)).?, "type"));
    try std.testing.expect(second.connection == null and second.id == null and second.prompt_id == null);
    try std.testing.expect(core.field(output.getLast(), "result") == .object);

    // A queued prompt can take the slot without an intervening idle event.
    const submit = try core.stringify(a, .{ .jsonrpc = "2.0", .id = 29, .method = "session/prompt", .params = .{ .sessionId = "one", .prompt = .{.{ .type = "text", .text = "first turn" }} } });
    try bridge.receive(submit);
    _ = try one[1].next(0);
    try bridge.event(&first, try wire.value(a, .{ .type = "llm.text_done", .session_id = "one", .payload = .{ .text = "answer" } }));
    try bridge.event(&first, try wire.value(a, .{ .type = "turn.finished", .session_id = "one", .payload = .{ .outcome = "completed" } }));
    try bridge.event(&first, try wire.value(a, .{ .type = "daemon.status", .session_id = "one", .payload = .{ .state = "running" } }));
    try std.testing.expectEqual(@as(i64, 29), core.integer(output.getLast(), "id"));
    try std.testing.expectEqualStrings("end_turn", core.text(core.field(output.getLast(), "result"), "stopReason"));
    const completed_count = output.items.len;
    try bridge.event(&first, try wire.value(a, .{ .type = "llm.text_delta", .session_id = "one", .payload = .{ .delta = "queued" } }));
    try bridge.event(&first, try wire.value(a, .{ .type = "approval.request", .session_id = "one", .payload = .{ .call_id = "queued-edit", .kind = "write" } }));
    try bridge.receive(try core.stringify(a, .{ .jsonrpc = "2.0", .method = "session/cancel", .params = .{ .sessionId = "one" } }));
    try std.testing.expectEqual(completed_count, output.items.len);
    try bridge.receive(submit);
    try std.testing.expectEqual(@as(i64, -32600), core.integer(core.field(output.getLast(), "error"), "code"));
    try std.testing.expect(try one[1].next(0) == null);
    try bridge.event(&first, try wire.value(a, .{ .type = "turn.finished", .session_id = "one", .payload = .{ .outcome = "failed" } }));
    try bridge.event(&first, try wire.value(a, .{ .type = "daemon.status", .session_id = "one", .payload = .{ .state = "idle" } }));
    try std.testing.expectEqual(completed_count + 1, output.items.len);

    // An error response to a permission request is an explicit daemon reject.
    try bridge.receive(try core.stringify(a, .{ .jsonrpc = "2.0", .id = 31, .method = "session/prompt", .params = .{ .sessionId = "one", .prompt = .{.{ .type = "text", .text = "another" }} } }));
    _ = try one[1].next(0);
    try bridge.event(&first, try wire.value(bridge.scratch.allocator(), .{ .type = "approval.request", .session_id = "one", .seq = 5, .payload = .{ .call_id = "reject-edit", .kind = "write" } }));
    try bridge.receive(try core.stringify(a, .{ .jsonrpc = "2.0", .id = 2, .@"error" = .{ .code = -32601, .message = "Unsupported" } }));
    const rejected = (try one[1].next(0)).?;
    try std.testing.expectEqualStrings("reject", core.text(core.field(rejected, "payload"), "decision"));
    try bridge.event(&first, try wire.value(bridge.scratch.allocator(), .{ .type = "error", .seq = 0, .payload = .{ .message = "fixture failure" } }));
    try std.testing.expect(first.prompt_id == null);
}
pub fn incompleteReplies(comptime Bridge: type, comptime Session: type) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var ctx = core.Context{ .allocator = a, .io = std.testing.io, .env = &env, .paths = .{ .workspace = "/tmp", .home = "/tmp", .socket = "", .binary = "", .python = "" } };
    var output: std.ArrayList(std.json.Value) = .empty;
    var bridge = Bridge{ .ctx = &ctx, .test_output = &output };
    defer bridge.deinit();
    var session = Session{ .ctx = ctx, .operation = .new, .request_id = .null, .id = "s", .phase = .ready };
    try bridge.sessions.append(bridge.allocator, &session);
    const idle = try wire.value(a, .{ .type = "daemon.status", .session_id = "s", .payload = .{ .state = "idle" } });
    const limit = "Model output was truncated at the output token limit (max_output_tokens). Partial output was discarded. Ask for a shorter answer or continue in a new turn.";
    const Case = struct { outcome: []const u8, failure: ?[]const u8 = null, stop: ?[]const u8 = null };
    for ([_]Case{
        .{ .outcome = "failed", .failure = limit, .stop = "max_tokens" },
        .{ .outcome = "failed", .failure = "HTTP 400: invalid max_tokens" },
        .{ .outcome = "failed", .failure = "Model completed without a final answer or tool call after 3 empty reply retries." },
        .{ .outcome = "completed" },
        .{ .outcome = "interrupted", .failure = limit, .stop = "cancelled" },
    }) |case| {
        session.prompt_id = .{ .integer = 1 };
        if (case.failure) |message| try bridge.event(&session, try wire.value(a, .{ .type = "error", .session_id = "s", .seq = 1, .payload = .{ .message = message } }));
        try bridge.event(&session, try wire.value(a, .{ .type = "turn.finished", .session_id = "s", .payload = .{ .outcome = case.outcome } }));
        try std.testing.expect(session.prompt_id != null);
        try bridge.event(&session, idle);
        if (case.stop) |stop| {
            try std.testing.expectEqualStrings(stop, core.text(core.field(output.getLast(), "result"), "stopReason"));
        } else {
            try std.testing.expectEqual(-32603, core.integer(core.field(output.getLast(), "error"), "code"));
        }
    }
    session.prompt_id = .{ .integer = 2 };
    try bridge.event(&session, try wire.value(a, .{ .type = "llm.text_delta", .session_id = "s", .payload = .{ .delta = " " } }));
    try bridge.event(&session, try wire.value(a, .{ .type = "system.notice", .session_id = "s", .payload = .{ .reset_stream = true } }));
    try bridge.event(&session, try wire.value(a, .{ .type = "llm.text_done", .session_id = "s", .payload = .{ .text = "recovered" } }));
    try std.testing.expectEqualStrings("recovered", core.text(core.field(core.field(core.field(output.getLast(), "params"), "update"), "content"), "text"));
    try bridge.event(&session, try wire.value(a, .{ .type = "turn.finished", .session_id = "s", .payload = .{ .outcome = "completed" } }));
    try bridge.event(&session, idle);
    try std.testing.expectEqualStrings("end_turn", core.text(core.field(output.getLast(), "result"), "stopReason"));
}

pub fn opening(comptime Bridge: type, comptime Session: type) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var ctx = core.Context{ .allocator = a, .io = std.testing.io, .env = &env, .mute_errors = true, .paths = .{ .workspace = "/tmp", .home = "/tmp", .socket = "/tmp/not-used", .binary = "not-used", .python = "not-used" } };
    var output: std.ArrayList(std.json.Value) = .empty;
    var bridge = Bridge{ .ctx = &ctx, .test_output = &output, .initialized = true };
    defer bridge.deinit();
    var session = Session{ .ctx = ctx, .operation = .load, .request_id = .{ .integer = 5 }, .requested_id = "loaded", .phase = .selecting };
    var sockets = try pair(&session.ctx);
    var peer_open = true;
    defer if (peer_open) sockets[1].deinit();
    session.connection = sockets[0];
    try bridge.sessions.append(bridge.allocator, &session);
    try sockets[1].send("workspace.selected", .{ .session_trace = true });
    try std.testing.expect(try bridge.poll(&session));
    const attached = (try sockets[1].next(0)).?;
    try std.testing.expectEqualStrings("session.attach", core.text(attached, "type"));
    try std.testing.expectEqualStrings("loaded", core.text(core.field(attached, "payload"), "session_id"));
    for ([_][]const u8{ "user.message", "llm.text_delta", "llm.text_done", "llm.reasoning_done" }, 0..) |kind, seq| {
        try bridge.event(&session, try wire.value(bridge.scratch.allocator(), .{ .type = kind, .session_id = "loaded", .seq = seq + 1, .payload = .{ .text = "history", .delta = "partial" } }));
    }
    // Don't disclose replay before checking snapshot workspace and busy state.
    try std.testing.expectEqual(@as(usize, 0), output.items.len);
    try bridge.event(&session, try wire.value(bridge.scratch.allocator(), .{ .type = "session.snapshot", .seq = 0, .payload = .{ .session_id = "loaded", .workspace = "/tmp", .busy = false } }));
    try std.testing.expectEqual(@as(usize, 4), output.items.len);
    try std.testing.expectEqualStrings("user_message_chunk", core.text(core.field(core.field(output.items[0], "params"), "update"), "sessionUpdate"));
    try std.testing.expectEqualStrings("agent_message_chunk", core.text(core.field(core.field(output.items[1], "params"), "update"), "sessionUpdate"));
    try std.testing.expectEqualStrings("agent_thought_chunk", core.text(core.field(core.field(output.items[2], "params"), "update"), "sessionUpdate"));
    try std.testing.expect(core.field(output.items[3], "result") == .object);

    try std.testing.expectEqual(@as(usize, 0), session.active.queryCapacity());
    try std.testing.expectEqual(@as(usize, 0), bridge.scratch.queryCapacity());

    // Busy loads and cross-workspace loads emit errors, never replay.
    var busy = Session{ .ctx = ctx, .operation = .load, .request_id = .{ .integer = 6 }, .requested_id = "busy", .phase = .snapshot };
    var busy_sockets = try pair(&busy.ctx);
    defer busy_sockets[1].deinit();
    busy.connection = busy_sockets[0];
    try bridge.sessions.append(bridge.allocator, &busy);
    try bridge.event(&busy, try wire.value(bridge.scratch.allocator(), .{ .type = "session.snapshot", .seq = 0, .payload = .{ .session_id = "busy", .workspace = "/tmp", .busy = true } }));
    try std.testing.expect(busy.connection == null);
    try std.testing.expectEqual(@as(i64, -32600), core.integer(core.field(output.getLast(), "error"), "code"));
    var wrong = Session{ .ctx = ctx, .operation = .load, .request_id = .{ .integer = 7 }, .requested_id = "wrong", .phase = .snapshot };
    var wrong_sockets = try pair(&wrong.ctx);
    defer wrong_sockets[1].deinit();
    wrong.connection = wrong_sockets[0];
    try bridge.sessions.append(bridge.allocator, &wrong);
    try bridge.event(&wrong, try wire.value(bridge.scratch.allocator(), .{ .type = "user.message", .seq = 1, .session_id = "wrong", .payload = .{ .text = "private" } }));
    const count = output.items.len;
    try bridge.event(&wrong, try wire.value(bridge.scratch.allocator(), .{ .type = "session.snapshot", .seq = 0, .payload = .{ .session_id = "wrong", .workspace = "/", .busy = false } }));
    try std.testing.expect(wrong.connection == null);
    try std.testing.expectEqual(count + 1, output.items.len);
    try std.testing.expectEqual(@as(i64, -32602), core.integer(core.field(output.getLast(), "error"), "code"));

    // Only foreground commands fail on a lost socket; other editor sessions live.
    session.prompt_id = .{ .integer = 8 };
    sockets[1].deinit();
    peer_open = false;
    try std.testing.expect(try bridge.poll(&session));
    try std.testing.expect(session.prompt_id == null and session.connection == null);
    try std.testing.expectEqual(@as(i64, -32603), core.integer(core.field(output.getLast(), "error"), "code"));
}
/// `session/load "latest"` is an input alias: the bridge must attach to the
/// listed id and keep matching replay and the snapshot check against it.
pub fn latest(comptime Bridge: type, comptime Session: type) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var ctx = core.Context{ .allocator = a, .io = std.testing.io, .env = &env, .mute_errors = true, .paths = .{ .workspace = "/tmp", .home = "/tmp", .socket = "/tmp/not-used", .binary = "not-used", .python = "not-used" } };
    var output: std.ArrayList(std.json.Value) = .empty;
    var bridge = Bridge{ .ctx = &ctx, .test_output = &output, .initialized = true };
    defer bridge.deinit();
    var session = Session{ .ctx = ctx, .operation = .load, .request_id = .{ .integer = 5 }, .requested_id = "latest", .phase = .selecting };
    var sockets = try pair(&session.ctx);
    defer sockets[1].deinit();
    session.connection = sockets[0];
    try bridge.sessions.append(bridge.allocator, &session);
    try sockets[1].send("workspace.selected", .{ .session_trace = true });
    try std.testing.expect(try bridge.poll(&session));
    const listed = (try sockets[1].next(0)).?;
    try std.testing.expectEqualStrings("session.list", core.text(listed, "type"));
    try sockets[1].send("session.list_result", .{ .sessions = &.{.{ .id = "real-id", .workspace = "/tmp", .title = "t", .updated_at_ms = 0 }} });
    try std.testing.expect(try bridge.poll(&session));
    const attached = (try sockets[1].next(0)).?;
    try std.testing.expectEqualStrings("session.attach", core.text(attached, "type"));
    try std.testing.expectEqualStrings("real-id", core.text(core.field(attached, "payload"), "session_id"));
    // Replay is buffered for the resolved id, not for the literal "latest".
    try bridge.event(&session, try wire.value(bridge.scratch.allocator(), .{ .type = "user.message", .session_id = "real-id", .seq = 1, .payload = .{ .text = "history" } }));
    try std.testing.expectEqual(@as(usize, 1), session.replay.items.len);
    try bridge.event(&session, try wire.value(bridge.scratch.allocator(), .{ .type = "session.snapshot", .seq = 0, .payload = .{ .session_id = "real-id", .workspace = "/tmp", .busy = false } }));
    try std.testing.expectEqualStrings("real-id", session.id.?);
    try std.testing.expectEqual(@as(usize, 2), output.items.len);
    try std.testing.expectEqualStrings("user_message_chunk", core.text(core.field(core.field(output.items[0], "params"), "update"), "sessionUpdate"));
    try std.testing.expect(core.field(output.items[1], "result") == .object);

    const load_latest = try core.stringify(a, .{ .jsonrpc = "2.0", .id = "alias", .method = "session/load", .params = .{ .cwd = "/tmp", .sessionId = "latest", .mcpServers = .{} } });
    const load_actual = try core.stringify(a, .{ .jsonrpc = "2.0", .id = "actual", .method = "session/load", .params = .{ .cwd = "/tmp", .sessionId = "real-id", .mcpServers = .{} } });
    const resolved = try wire.value(a, .{ .type = "session.list_result", .seq = 0, .payload = .{ .sessions = .{.{ .id = "real-id" }} } });
    try bridge.receive(load_actual);
    try std.testing.expectEqual(@as(i64, -32600), core.integer(core.field(output.getLast(), "error"), "code"));
    // Resolving an alias must respect both ready sessions and pending explicit loads.
    for (0..2) |i| {
        if (i == 1) {
            try bridge.receive("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"session/close\",\"params\":{\"sessionId\":\"real-id\"}}");
            bridge.sweepClosed();
            try bridge.receive(load_actual);
        }
        const owner = bridge.sessions.items[0];
        try bridge.receive(load_latest);
        const alias = bridge.sessions.items[1];
        alias.phase = .latest;
        try bridge.event(alias, resolved);
        try std.testing.expectEqualStrings("alias", core.text(output.getLast(), "id"));
        try std.testing.expectEqual(@as(i64, -32600), core.integer(core.field(output.getLast(), "error"), "code"));
        bridge.sweepClosed();
        try std.testing.expectEqual(@as(usize, 1), bridge.sessions.items.len);
        try std.testing.expect(bridge.sessions.items[0] == owner);
    }
}

pub fn disconnect_and_close(comptime Bridge: type, comptime Session: type) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var ctx = core.Context{ .allocator = a, .io = std.testing.io, .env = &env, .mute_errors = true, .paths = .{ .workspace = "/tmp", .home = "/tmp", .socket = "/tmp/not-used", .binary = "not-used", .python = "not-used" } };
    var output: std.ArrayList(std.json.Value) = .empty;
    var bridge = Bridge{ .ctx = &ctx, .test_output = &output, .initialized = true, .startup_checked = true };
    defer bridge.deinit();

    // 1. Client-initiated session/close reports close reason, not "Daemon disconnected".
    var closing = Session{ .ctx = ctx, .operation = .new, .request_id = .{ .integer = 1 }, .id = "closing-id", .phase = .ready };
    var close_pair = try pair(&closing.ctx);
    defer close_pair[1].deinit();
    closing.connection = close_pair[0];
    closing.prompt_id = .{ .string = "p-close" };
    try bridge.sessions.append(bridge.allocator, &closing);
    try bridge.receive("{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"session/close\",\"params\":{\"sessionId\":\"closing-id\"}}");
    try std.testing.expectEqual(@as(usize, 2), output.items.len);
    try std.testing.expectEqualStrings("p-close", core.text(output.items[0], "id"));
    try std.testing.expectEqualStrings("Session closed by client", core.text(core.field(core.field(output.items[0], "error"), "data"), "details"));
    try std.testing.expect(core.field(output.items[1], "result") == .object);
    bridge.sweepClosed();
    try std.testing.expectEqual(@as(usize, 0), bridge.sessions.items.len);

    // 2. Unexpected daemon disconnect keeps session identity so subsequent prompt reports disconnect.
    var lost_sess = Session{ .ctx = ctx, .operation = .new, .request_id = .{ .integer = 2 }, .id = "lost-id", .phase = .ready };
    var lost_pair = try pair(&lost_sess.ctx);
    lost_sess.connection = lost_pair[0];
    try bridge.sessions.append(bridge.allocator, &lost_sess);
    lost_pair[1].deinit();
    try std.testing.expect(try bridge.poll(&lost_sess));
    bridge.sweepClosed();
    try std.testing.expectEqual(@as(usize, 1), bridge.sessions.items.len);
    try bridge.receive("{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"lost-id\",\"prompt\":[{\"type\":\"text\",\"text\":\"hi\"}]}}");
    const err_obj = core.field(output.getLast(), "error");
    try std.testing.expectEqual(@as(i64, -32603), core.integer(err_obj, "code"));
    try std.testing.expect(std.mem.indexOf(u8, core.text(core.field(err_obj, "data"), "details"), "Daemon disconnected") != null);
}

fn pair(ctx: *core.Context) ![2]core.Connection {
    var fds: [2]std.c.fd_t = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.SocketPairFailed;
    return .{ .{ .ctx = ctx, .stream = .{ .socket = .{ .handle = fds[0], .address = undefined } } }, .{ .ctx = ctx, .stream = .{ .socket = .{ .handle = fds[1], .address = undefined } } } };
}

pub fn lifetimes(comptime Bridge: type, comptime Session: type) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    // Capture output separately: assertions cannot keep frame-scratch pointers.
    var capture = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer capture.deinit();
    var ctx = core.Context{ .allocator = capture.allocator(), .io = std.testing.io, .env = &env, .mute_errors = true, .paths = .{ .workspace = "/tmp", .home = "/tmp", .socket = "/tmp/not-used", .binary = "not-used", .python = "not-used" } };
    var output: std.ArrayList(std.json.Value) = .empty;
    var bridge = Bridge{ .ctx = &ctx, .test_output = &output, .initialized = true, .startup_checked = true };
    defer bridge.deinit();
    // Open requests originate in scratch but the session keeps its own IDs/cwd.
    try bridge.receive("{\"jsonrpc\":\"2.0\",\"id\":\"opening\",\"method\":\"session/new\",\"params\":{\"cwd\":\"/tmp\",\"mcpServers\":[]}}");
    const session: *Session = bridge.sessions.items[0];
    try std.testing.expectEqualStrings("opening", session.request_id.string);
    try std.testing.expectEqualStrings("/tmp", session.ctx.paths.workspace);
    var peer_ctx = ctx;
    peer_ctx.allocator = a;
    var sockets = try pair(&peer_ctx);
    defer sockets[1].deinit();
    session.connection = sockets[0];
    session.connection.?.ctx = &session.ctx;
    session.phase = .snapshot;
    try bridge.event(session, try wire.value(bridge.scratch.allocator(), .{ .type = "session.snapshot", .seq = 0, .payload = .{ .session_id = "durable-id", .workspace = "/tmp", .busy = false } }));
    const stable_capacity = session.storage.queryCapacity();
    const delta = try a.alloc(u8, 1024);
    @memset(delta, 'x');
    const event = try core.stringify(a, .{ .type = "llm.text_delta", .session_id = "durable-id", .seq = 1, .payload = .{ .delta = delta } });
    for (0..32) |_| {
        output = .empty;
        _ = capture.reset(.free_all);
        try bridge.receive("{\"jsonrpc\":\"2.0\",\"id\":\"turn-id\",\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"durable-id\",\"prompt\":[{\"type\":\"text\",\"text\":\"hello\"}]}}");
        _ = try sockets[1].next(0);
        const active_capacity = session.active.queryCapacity();
        for (0..8) |_| {
            try sockets[1].write(event);
            try sockets[1].write("\n");
            try std.testing.expect(try bridge.poll(session));
            try std.testing.expectEqual(@as(usize, 0), bridge.scratch.queryCapacity());
            try std.testing.expectEqual(stable_capacity, session.storage.queryCapacity());
            try std.testing.expectEqual(active_capacity, session.active.queryCapacity());
            try std.testing.expectEqualStrings(delta, core.text(core.field(core.field(core.field(output.getLast(), "params"), "update"), "content"), "text"));
            output = .empty;
            _ = capture.reset(.free_all);
        }
        try bridge.event(session, try wire.value(bridge.scratch.allocator(), .{ .type = "error", .session_id = "durable-id", .seq = 2, .payload = .{ .message = "persist failure" } }));
        try bridge.event(session, try wire.value(bridge.scratch.allocator(), .{ .type = "turn.finished", .session_id = "durable-id", .seq = 3, .payload = .{ .outcome = "failed" } }));
        try bridge.event(session, try wire.value(bridge.scratch.allocator(), .{ .type = "daemon.status", .session_id = "durable-id", .seq = 4, .payload = .{ .state = "idle" } }));
        try std.testing.expectEqualStrings("turn-id", core.text(output.getLast(), "id"));
        try std.testing.expectEqualStrings("persist failure", core.text(core.field(core.field(output.getLast(), "error"), "data"), "details"));
        try std.testing.expectEqual(@as(usize, 0), session.active.queryCapacity());
    }
    try bridge.receive("{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"session/close\",\"params\":{\"sessionId\":\"durable-id\"}}");
    bridge.sweepClosed();
    try std.testing.expectEqual(@as(usize, 0), bridge.sessions.items.len);
    for (0..32) |_| {
        try bridge.receive("{\"jsonrpc\":\"2.0\",\"id\":\"list-id\",\"method\":\"session/list\",\"params\":{}}");
        const listed = bridge.sessions.items[0];
        listed.phase = .listing;
        try bridge.event(listed, try wire.value(bridge.scratch.allocator(), .{ .type = "session.list_result", .seq = 0, .payload = .{ .sessions = [_]std.json.Value{} } }));
        try std.testing.expectEqualStrings("list-id", core.text(output.getLast(), "id"));
        bridge.sweepClosed();
        try std.testing.expectEqual(@as(usize, 0), bridge.sessions.items.len);
        try std.testing.expectEqual(@as(usize, 0), bridge.scratch.queryCapacity());
    }
}

pub fn review(comptime Bridge: type, comptime Session: type) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var ctx = core.Context{ .allocator = a, .io = std.testing.io, .env = &env, .mute_errors = true, .paths = .{ .workspace = "/tmp", .home = "/tmp", .socket = "", .binary = "", .python = "" } };
    var output: std.ArrayList(std.json.Value) = .empty;
    var bridge = Bridge{ .ctx = &ctx, .test_output = &output, .initialized = true };
    defer bridge.deinit();
    var session = Session{ .ctx = ctx, .operation = .new, .request_id = .{ .integer = 1 }, .phase = .selecting };
    var sockets = try pair(&session.ctx);
    const peer = &sockets[1];
    defer peer.deinit();
    session.connection = sockets[0];
    try bridge.sessions.append(bridge.allocator, &session);
    try peer.send("workspace.selected", .{ .review_target = true });
    try std.testing.expect(try bridge.poll(&session));
    try std.testing.expectEqualStrings("session.create", core.text((try peer.next(0)).?, "type"));
    try peer.send("session.snapshot", .{ .session_id = "review-session", .workspace = "/tmp" });
    try std.testing.expect(try bridge.poll(&session));

    const submit =
        \\{"jsonrpc":"2.0","id":2,"method":"session/prompt","params":{"sessionId":"review-session","prompt":[{"type":"text","text":"/review --base main focus on retries"}]}}
    ;
    try bridge.receive(submit);
    const command = (try peer.next(0)).?;
    try std.testing.expectEqualStrings("review.run", core.text(command, "type"));
    const args = core.field(command, "payload");
    try std.testing.expectEqualStrings("base", core.text(args, "target"));
    try std.testing.expectEqualStrings("main", core.text(args, "revision"));
    try std.testing.expectEqualStrings("focus on retries", core.text(args, "focus"));
    const result =
        \\{"type":"review.result","session_id":"review-session","seq":2,"payload":{"text":"[P1] client.zig:42 Replay loses the ID.\nFix replay.","summary":"Fix replay.","findings":[{"priority":"P1","path":"client.zig","line":42,"message":"Replay loses the ID."}]}}
    ;
    try peer.write(result ++ "\n");
    try std.testing.expect(try bridge.poll(&session));
    const update = core.field(core.field(output.getLast(), "params"), "update");
    try std.testing.expectEqualStrings("agent_message_chunk", core.text(update, "sessionUpdate"));
    try std.testing.expectEqualStrings("[P1] client.zig:42 Replay loses the ID.\nFix replay.", core.text(core.field(update, "content"), "text"));
    const structured = core.field(core.field(update, "_meta"), "pylon/review");
    try std.testing.expectEqualStrings("Fix replay.", core.text(structured, "summary"));
    try std.testing.expectEqual(42, core.integer(core.field(structured, "findings").array.items[0], "line"));
    try std.testing.expect(session.prompt_id != null);
    const idle =
        \\{"type":"daemon.status","session_id":"review-session","seq":3,"payload":{"state":"idle"}}
    ;
    try peer.write(idle ++ "\n");
    try std.testing.expect(try bridge.poll(&session));
    try std.testing.expectEqualStrings("end_turn", core.text(core.field(output.getLast(), "result"), "stopReason"));
    try std.testing.expect(session.prompt_id == null);

    try bridge.receive(submit);
    _ = (try peer.next(0)).?;
    const cancel =
        \\{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"review-session"}}
    ;
    try bridge.receive(cancel);
    try bridge.receive(cancel);
    try std.testing.expectEqualStrings("stream.interrupt", core.text((try peer.next(0)).?, "type"));
    try std.testing.expect(try peer.next(0) == null);
    const before = output.items.len;
    try peer.write(result ++ "\n" ++ idle ++ "\n");
    try std.testing.expect(try bridge.poll(&session));
    try std.testing.expectEqual(before + 1, output.items.len);
    try std.testing.expectEqualStrings("cancelled", core.text(core.field(output.getLast(), "result"), "stopReason"));

    try bridge.receive(submit);
    _ = (try peer.next(0)).?;
    try peer.write(
        \\{"type":"error","session_id":"review-session","seq":4,"payload":{"message":"Missing base revision"}}
        ++ "\n" ++ idle ++ "\n",
    );
    try std.testing.expect(try bridge.poll(&session));
    try std.testing.expectEqualStrings("Missing base revision", core.text(core.field(core.field(output.getLast(), "error"), "data"), "details"));
    try std.testing.expect(session.prompt_id == null);

    session.connection.?.supports_review_target = false;
    try bridge.receive(submit);
    const failure = core.field(output.getLast(), "error");
    try std.testing.expectEqualStrings(@import("../../core/protocol/review.zig").Request.restart, core.text(core.field(failure, "data"), "details"));
    try std.testing.expect(session.prompt_id == null);
    try std.testing.expect(try peer.next(0) == null);
}
