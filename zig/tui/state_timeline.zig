const std = @import("std");
const j = @import("state_json.zig");
const Value = std.json.Value;

pub const Kind = enum { user, assistant, thinking, ptc, shell, compact, skill, mcp, system };
pub const Tone = enum { info, warn, success, @"error" };

pub const Entry = struct {
    kind: Kind,
    id: []const u8 = "",
    text: []const u8 = "",
    code: []const u8 = "",
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    command: []const u8 = "",
    error_text: []const u8 = "",
    server: []const u8 = "",
    tool: []const u8 = "",
    args_summary: []const u8 = "",
    source: []const u8 = "",
    via: []const u8 = "",
    tone: Tone = .info,
    ok: ?bool = null,
    exit_code: ?i64 = null,
    duration_ms: i64 = 0,
    worked_ms: i64 = 0,
    worked_steps: i64 = 0,
    spawned_subagents: ?i64 = null,
    read_only: bool = false,
    timed_out: bool = false,
    cancelled: bool = false,
    truncated: bool = false,
    private: bool = false,
    complete: bool = false,
    pending_echo: bool = false,
    // Geometric buffers live in the session arena; appending one token is amortized O(1).
    text_buffer: std.ArrayList(u8) = .empty,
    stdout_buffer: std.ArrayList(u8) = .empty,
    stderr_buffer: std.ArrayList(u8) = .empty,

    fn append(self: *Entry, a: std.mem.Allocator, comptime field: []const u8, bytes: []const u8) !void {
        const buf = &@field(self, field ++ "_buffer");
        if (buf.items.len == 0) try buf.appendSlice(a, @field(self, field));
        try buf.appendSlice(a, bytes);
        @field(self, field) = buf.items;
    }
};

const Event = enum {
    @"user.message",
    @"llm.text_delta",
    @"llm.text_done",
    @"llm.reasoning_delta",
    @"llm.reasoning_done",
    @"llm.usage",
    @"ptc.exec_start",
    @"ptc.stdout_delta",
    @"ptc.exec_end",
    @"shell.exec_start",
    @"shell.output_delta",
    @"shell.exec_end",
    @"mcp.call_start",
    @"mcp.call_end",
    @"compact.summary",
    @"skill.loaded",
    @"prompt.instructions",
    @"prompt.received",
    @"system.notice",
    @"consult.answer",
    @"consult.cancelled",
    @"consult.cleared",
    @"consult.error",
    @"ptc.kernel_started",
    @"session.restore_result",
    @"turn.outcome",
};

/// Consume one live or replayed event. The parsed payload can be freed on return.
pub fn apply(s: anytype, event: []const u8, p: Value, seq: i64) !bool {
    const ev = std.meta.stringToEnum(Event, event) orelse return false;
    switch (ev) {
        .@"user.message" => {
            if (j.get(p, "text") != .string) return false;
            const text = j.text(p, "text");
            if (@hasField(@TypeOf(s.*), "pending_echo_text")) s.pending_echo_text = null;
            for (s.entries.items) |*e| {
                if (e.kind == .user and e.pending_echo) {
                    e.id = try s.a().print("user-{d}", .{seq});
                    e.text = try s.str(text);
                    e.pending_echo = false;
                    return true;
                }
            }
            try s.entries.append(s.allocator, try textEntry(s, .user, seq, text));
        },
        .@"llm.text_delta", .@"llm.text_done" => return prose(s, .assistant, p, seq, ev == .@"llm.text_done"),
        .@"llm.reasoning_delta", .@"llm.reasoning_done" => return prose(s, .thinking, p, seq, ev == .@"llm.reasoning_done"),
        .@"llm.usage" => {
            const elapsed = j.int(p, "elapsed_ms");
            if (elapsed > 0 and j.get(p, "output_tokens") == .integer) {
                const tokens: f64 = @floatFromInt(j.int(p, "output_tokens"));
                s.latest_speed = tokens * 1000 / @as(f64, @floatFromInt(elapsed));
            }
            const limit = j.int(p, "compact_threshold");
            if (limit > 0 and j.get(p, "history_bytes") == .integer) {
                const used: i128 = @max(0, j.int(p, "history_bytes"));
                s.ctx_percent = @intCast(@min(100, @divTrunc(used * 100 + @divTrunc(limit, 2), limit)));
            }
            if (@hasField(@TypeOf(s.*), "total_input_tokens")) {
                inline for (.{
                    .{ "total_input_tokens", "total_input_tokens" },
                    .{ "total_output_tokens", "total_output_tokens" },
                    .{ "total_cache_read_tokens", "total_cache_read_tokens" },
                    .{ "total_cache_creation_tokens", "total_cache_creation_tokens" },
                }) |pair| {
                    const v = j.get(p, pair[0]);
                    if (v == .integer) @field(s, pair[1]) = @intCast(@max(0, v.integer));
                }
                if (j.get(p, "cache_reported") == .bool) s.cache_reported = j.flag(p, "cache_reported");
                if (j.get(p, "prefix_frozen") == .bool) s.prefix_frozen = j.flag(p, "prefix_frozen");
            }
        },
        .@"ptc.exec_start" => try s.entries.append(s.allocator, try callEntry(s, .ptc, p, seq)),
        .@"shell.exec_start" => try s.entries.append(s.allocator, try callEntry(s, .shell, p, seq)),
        .@"mcp.call_start" => try s.entries.append(s.allocator, try callEntry(s, .mcp, p, seq)),
        .@"ptc.stdout_delta", .@"shell.output_delta" => {
            const chunk = j.text(p, "chunk");
            if (chunk.len == 0) return false;
            const kind: Kind = if (ev == .@"ptc.stdout_delta") .ptc else .shell;
            const e = findCall(s.entries.items, kind, j.text(p, "id")) orelse return false;
            if (kind == .shell and std.mem.eql(u8, j.text(p, "stream"), "stderr")) {
                try e.append(s.a(), "stderr", chunk);
            } else try e.append(s.a(), "stdout", chunk);
        },
        .@"ptc.exec_end" => try finishCall(s, .ptc, p, seq),
        .@"shell.exec_end" => try finishCall(s, .shell, p, seq),
        .@"mcp.call_end" => try finishCall(s, .mcp, p, seq),
        .@"skill.loaded" => try s.entries.append(s.allocator, .{
            .kind = .skill,
            .id = try s.a().print("skill-{d}", .{seq}),
            .text = try s.str(j.text(p, "name")),
            .source = try s.str(j.text(p, "source")),
            .via = if (j.get(p, "via") == .string) try s.str(j.text(p, "via")) else "model",
        }),
        .@"compact.summary" => {
            const summary = if (j.get(p, "summary") == .string) j.text(p, "summary") else "Session compacted.";
            const e = try textEntry(s, .compact, seq, summary);
            try s.entries.ensureTotalCapacity(s.allocator, 1);
            s.entries.clearRetainingCapacity();
            s.entries.appendAssumeCapacity(e);
        },
        .@"prompt.instructions", .@"system.notice" => {
            const bytes = j.text(p, "text");
            if (bytes.len == 0) return false;
            try s.notice(bytes);
        },
        .@"prompt.received" => try system(s, try s.a().print("Message delivery: {s}", .{j.text(p, "delivery")}), .info),
        .@"consult.answer", .@"consult.cancelled", .@"consult.cleared", .@"consult.error" => {
            const bytes = if (ev == .@"consult.error" and j.get(p, "text") == .null) "Side question failed." else j.text(p, "text");
            if (ev == .@"consult.answer" and seq != 0) {
                try s.entries.append(s.allocator, .{ .kind = .system, .text = try s.str(bytes), .complete = true });
            } else {
                const entry: Entry = .{
                    .kind = .system,
                    .text = try s.a().print("/btw · {s}", .{bytes}),
                    .private = true,
                    .complete = ev == .@"consult.answer",
                    .tone = if (ev == .@"consult.error") .@"error" else .info,
                };
                if (ev == .@"consult.cleared") {
                    var keep: usize = 0;
                    for (s.entries.items) |e| {
                        if (e.private) continue;
                        s.entries.items[keep] = e;
                        keep += 1;
                    }
                    s.entries.shrinkRetainingCapacity(keep);
                }
                try s.entries.append(s.allocator, entry);
            }
        },
        .@"ptc.kernel_started" => return kernelStarted(s, p),
        .@"session.restore_result" => try restoreResult(s, p),
        .@"turn.outcome" => return annotateTurnOutcome(s, p),
    }
    return true;
}

fn textEntry(s: anytype, kind: Kind, seq: i64, text: []const u8) !Entry {
    return .{ .kind = kind, .id = try s.a().print("{s}-{d}", .{ @tagName(kind), seq }), .text = try s.str(text) };
}

fn prose(s: anytype, kind: Kind, p: Value, seq: i64, final: bool) !bool {
    const bytes = j.text(p, if (final) "text" else "delta");
    if (bytes.len == 0 and !final) return false;

    // Reasoning and text stream independently. The daemon publishes both final
    // texts after the stream, and a side notice may have appeared in between.
    const entries = s.entries.items;
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const row = &entries[i];
        switch (row.kind) {
            .assistant, .thinking, .system => {},
            else => break,
        }
        if (row.kind != kind) continue;
        if (row.complete and i + 1 != entries.len) break;
        if (bytes.len == 0) {
            if (row.complete) return false;
        } else if (final) {
            row.text = try s.str(bytes);
            row.text_buffer = .empty;
        } else try row.append(s.a(), "text", bytes);
        row.complete = final;
        return true;
    }
    if (bytes.len == 0) return false;
    var row = try textEntry(s, kind, seq, bytes);
    row.complete = final;
    try s.entries.append(s.allocator, row);
    return true;
}

fn callEntry(s: anytype, kind: Kind, p: Value, seq: i64) !Entry {
    const id = j.text(p, "id");
    const prefix = switch (kind) {
        .ptc => "exec",
        .shell => "sh",
        .mcp => "mcp",
        else => unreachable,
    };
    var entry: Entry = .{ .kind = kind, .id = if (id.len > 0) try s.str(id) else try s.a().print("{s}-{d}", .{ prefix, seq }) };
    switch (kind) {
        .ptc => entry.code = try s.str(j.text(p, "code")),
        .shell => entry.command = try s.str(j.text(p, "command")),
        .mcp => {
            entry.server = try s.str(j.text(p, "server"));
            entry.tool = try s.str(j.text(p, "tool"));
            entry.args_summary = try s.str(j.text(p, "args_summary"));
            entry.read_only = j.flag(p, "read_only");
        },
        else => unreachable,
    }
    return entry;
}

fn findCall(entries: []Entry, kind: Kind, id: []const u8) ?*Entry {
    // Output normally belongs to the newest call; parallel calls can interleave.
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        const e = &entries[i];
        if (e.kind == kind and std.mem.eql(u8, e.id, id)) return e;
    }
    return null;
}

fn finishCall(s: anytype, kind: Kind, p: Value, seq: i64) !void {
    const existing = findCall(s.entries.items, kind, j.text(p, "id"));
    var e = if (existing) |row| row.* else try callEntry(s, kind, p, seq);
    e.duration_ms = j.int(p, "duration_ms");
    e.complete = true;
    switch (kind) {
        .ptc => {
            const count = j.get(p, "spawned_subagents");
            e.spawned_subagents = if (count == .integer) count.integer else null;
            e.ok = j.flag(p, "ok");
            e.truncated = j.flag(p, "truncated");
            e.error_text = try s.str(j.text(p, "error"));
            if (e.stdout.len == 0) e.stdout = try std.mem.concat(s.a(), u8, &.{ j.text(p, "stdout"), j.text(p, "stderr"), j.text(p, "subprocess_output") });
        },
        .shell => {
            if (e.command.len == 0) e.command = try s.str(j.text(p, "command"));
            inline for (.{ "stdout", "stderr" }) |field| {
                if (j.get(p, field) == .string) {
                    @field(e, field) = try s.str(j.text(p, field));
                    @field(e, field ++ "_buffer") = .empty;
                }
            }
            e.exit_code = j.int(p, "exit_code");
            e.timed_out = j.flag(p, "timed_out");
            e.cancelled = j.flag(p, "cancelled");
            e.truncated = j.flag(p, "truncated");
            e.ok = e.exit_code.? == 0 and !e.cancelled and !e.timed_out;
        },
        .mcp => {
            e.ok = j.flag(p, "ok");
            e.error_text = try s.str(j.text(p, "error"));
        },
        else => unreachable,
    }
    if (existing) |row| row.* = e else try s.entries.append(s.allocator, e);
}

fn system(s: anytype, owned_text: []const u8, tone: Tone) !void {
    try s.entries.append(s.allocator, .{ .kind = .system, .text = owned_text, .tone = tone });
}

fn names(s: anytype, list: Value) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(s.allocator);
    for (j.items(list)) |item| {
        if (item == .string) try parts.append(s.allocator, item.string);
    }
    return std.mem.join(s.a(), ", ", parts.items);
}

fn kernelStarted(s: anytype, p: Value) !bool {
    if (j.flag(p, "revived")) {
        const restored = try names(s, j.get(p, "restored"));
        const skipped = try names(s, j.get(p, "skipped"));
        const msg = try s.a().print("Python kernel restored from its snapshot — restored: {s}{s}{s}", .{ if (restored.len == 0) "nothing" else restored, if (skipped.len > 0) " · not restored: " else "", skipped });
        try system(s, msg, if (skipped.len > 0) .warn else .info);
    } else if (j.flag(p, "restarted")) {
        try system(s, "Python kernel restarted with no snapshot — earlier variables are gone.", .warn);
    } else return false;
    return true;
}

fn restoreResult(s: anytype, p: Value) !void {
    const files = j.get(p, "files");
    const note = j.text(files, "note");
    var out: std.Io.Writer.Allocating = .init(s.allocator);
    defer out.deinit();
    const w = &out.writer;
    const redo = std.mem.eql(u8, j.text(p, "op"), "redo");
    try w.print("{s} done — ", .{if (redo) "Redo" else "Undo"});
    if (note.len > 0) {
        try w.writeAll(note);
    } else try w.print("{d} file(s) restored, {d} deleted", .{ j.items(j.get(files, "restored")).len, j.items(j.get(files, "deleted")).len });
    try w.writeAll(if (j.flag(j.get(p, "kernel"), "has_snapshot")) "; Python vars come back on the next run." else "; Python kernel starts empty.");
    if (j.flag(p, "redo_available")) try w.writeAll(" /redo is available.");
    const effects = j.items(j.get(p, "mcp_side_effects"));
    if (effects.len > 0) {
        try w.writeAll(" Non-read-only MCP calls were NOT rolled back: ");
        for (effects, 0..) |effect, i| {
            if (i != 0) try w.writeAll(", ");
            try w.print("{s}.{s}", .{ j.text(effect, "server"), j.text(effect, "tool") });
        }
        try w.writeByte('.');
    }
    try system(s, try s.str(out.written()), if (effects.len > 0) .warn else .success);
}

fn annotateTurnOutcome(s: anytype, p: Value) bool {
    const duration_ms = j.int(p, "duration_ms");
    const model_steps = j.int(p, "model_steps");
    if (duration_ms <= 0 and model_steps <= 0) return false;
    var i = s.entries.items.len;
    while (i > 0) {
        i -= 1;
        const e = &s.entries.items[i];
        if (e.kind == .user) break;
        if (e.kind == .assistant and !e.private) {
            e.worked_ms = duration_ms;
            e.worked_steps = model_steps;
            return true;
        }
    }
    return false;
}

const TestState = struct {
    allocator: std.mem.Allocator = std.testing.allocator,
    arena: std.heap.ArenaAllocator = .init(std.testing.allocator),
    entries: std.ArrayList(Entry) = .empty,
    latest_speed: ?f64 = null,
    ctx_percent: u8 = 0,

    fn a(s: *TestState) std.mem.Allocator {
        return s.arena.allocator();
    }

    fn str(s: *TestState, value: []const u8) ![]const u8 {
        return s.a().dupe(u8, value);
    }

    fn notice(s: *TestState, text: []const u8) !void {
        try s.entries.append(s.allocator, .{ .kind = .system, .text = try s.str(text) });
    }

    fn deinit(s: *TestState) void {
        s.entries.deinit(s.allocator);
        s.arena.deinit();
    }

    fn receive(s: *TestState, event: []const u8, seq: i64, payload: []const u8) !bool {
        const p = try std.json.parseFromSlice(Value, s.allocator, payload, .{ .allocate = .alloc_always });
        defer p.deinit();
        return apply(s, event, p.value, seq);
    }

    fn emit(s: *TestState, event: []const u8, seq: i64, payload: []const u8) !void {
        try std.testing.expect(try s.receive(event, seq, payload));
    }
};

test "assistant and reasoning rows coalesce adjacent deltas and accept replayed completions" {
    var s: TestState = .{};
    defer s.deinit();
    try s.emit("user.message", 1, "{\"text\":\"Hello\"}");
    try s.emit("llm.reasoning_delta", 2, "{\"delta\":\"A\"}");
    try s.emit("llm.reasoning_delta", 3, "{\"delta\":\"B\"}");
    try std.testing.expectEqualStrings("AB", s.entries.getLast().text);
    try s.emit("llm.reasoning_done", 4, "{\"text\":\"Reason\"}");
    try s.emit("llm.text_delta", 5, "{\"delta\":\"Hello\"}");
    try s.emit("llm.text_done", 6, "{\"text\":\"Goodbye\"}");
    try s.emit("llm.text_delta", 7, "{\"delta\":\"!\"}");
    try s.emit("user.message", 8, "{\"text\":\"Continue\"}");
    try s.emit("llm.reasoning_done", 9, "{\"text\":\"Next thought\"}");
    try s.emit("llm.text_done", 10, "{\"text\":\"Final\"}");
    try std.testing.expect(!try s.receive("llm.text_delta", 11, "{}"));
    try std.testing.expectEqual(@as(usize, 6), s.entries.items.len);
    for (s.entries.items, [_]Kind{ .user, .thinking, .assistant, .user, .thinking, .assistant }, [_][]const u8{ "Hello", "Reason", "Goodbye!", "Continue", "Next thought", "Final" }) |e, kind, text| {
        try std.testing.expectEqual(kind, e.kind);
        try std.testing.expectEqualStrings(text, e.text);
    }
}

test "interleaved PTC and shell streams reconcile with live and journal results" {
    var s: TestState = .{};
    defer s.deinit();
    try std.testing.expect(!try s.receive("ptc.stdout_delta", 0, "{\"id\":\"missing\",\"chunk\":\"late\"}"));
    try s.emit("ptc.exec_start", 1, "{\"id\":\"same\",\"code\":\"print(x)\"}");
    try s.emit("shell.exec_start", 2, "{\"id\":\"same\",\"command\":\"pwd\"}");
    try s.emit("shell.output_delta", 3, "{\"id\":\"same\",\"chunk\":\"out\"}");
    try s.emit("ptc.stdout_delta", 4, "{\"id\":\"same\",\"chunk\":\"one\"}");
    try s.emit("ptc.stdout_delta", 5, "{\"id\":\"same\",\"stream\":\"stderr\",\"chunk\":\"two\"}");
    try s.emit("shell.output_delta", 6, "{\"id\":\"same\",\"stream\":\"stderr\",\"chunk\":\"err\"}");
    try s.emit("ptc.exec_end", 7, "{\"id\":\"same\",\"ok\":true,\"stdout\":\"final\",\"spawned_subagents\":0}");
    try s.emit("shell.exec_end", 8, "{\"id\":\"same\",\"stderr\":\"\",\"exit_code\":1,\"timed_out\":true}");
    try s.emit("ptc.exec_end", 9, "{\"code\":\"raise\",\"stdout\":\"a\",\"stderr\":\"b\",\"subprocess_output\":\"c\",\"error\":\"oops\",\"truncated\":true,\"duration_ms\":153}");
    try s.emit("shell.exec_end", 10, "{\"command\":\"echo\",\"stdout\":\"final\",\"stderr\":\"other\",\"cancelled\":true}");
    try std.testing.expectEqual(@as(usize, 4), s.entries.items.len);
    const ptc = s.entries.items[0];
    try std.testing.expectEqualStrings("print(x)", ptc.code);
    try std.testing.expectEqualStrings("onetwo", ptc.stdout);
    try std.testing.expectEqual(@as(?i64, 0), ptc.spawned_subagents);
    try std.testing.expect(ptc.ok.?);
    const shell = s.entries.items[1];
    try std.testing.expectEqualStrings("pwd", shell.command);
    try std.testing.expectEqualStrings("out", shell.stdout);
    try std.testing.expectEqualStrings("", shell.stderr);
    try std.testing.expect(shell.timed_out and !shell.ok.?);
    const legacy = s.entries.items[2];
    try std.testing.expectEqualStrings("exec-9", legacy.id);
    try std.testing.expectEqualStrings("abc", legacy.stdout);
    try std.testing.expectEqualStrings("oops", legacy.error_text);
    try std.testing.expect(legacy.spawned_subagents == null and legacy.truncated and legacy.duration_ms == 153);
    const replay = s.entries.items[3];
    try std.testing.expectEqualStrings("echo", replay.command);
    try std.testing.expectEqualStrings("final", replay.stdout);
    try std.testing.expectEqualStrings("other", replay.stderr);
    try std.testing.expect(replay.cancelled and !replay.ok.?);
}

test "MCP results preserve call metadata and can reconstruct an absent start" {
    var s: TestState = .{};
    defer s.deinit();
    try s.emit("mcp.call_start", 1, "{\"id\":\"call\",\"server\":\"tools\",\"tool\":\"lookup\",\"args_summary\":\"q\",\"read_only\":true}");
    try std.testing.expect(s.entries.getLast().ok == null);
    try s.emit("mcp.call_end", 2, "{\"id\":\"call\",\"server\":\"\",\"ok\":false,\"duration_ms\":90,\"error\":\"offline\"}");
    try s.emit("mcp.call_end", 3, "{\"id\":\"replay\",\"tool\":\"write\",\"ok\":true}");
    try std.testing.expectEqual(@as(usize, 2), s.entries.items.len);
    const call = s.entries.items[0];
    try std.testing.expectEqualStrings("tools", call.server);
    try std.testing.expectEqualStrings("lookup", call.tool);
    try std.testing.expectEqualStrings("q", call.args_summary);
    try std.testing.expectEqualStrings("offline", call.error_text);
    try std.testing.expect(call.read_only and !call.ok.? and call.duration_ms == 90);
    try std.testing.expectEqualStrings("write", s.entries.items[1].tool);
    try std.testing.expect(s.entries.items[1].ok.?);
}

test "private consult clear retains public answers and compaction replaces the timeline" {
    var s: TestState = .{};
    defer s.deinit();
    try s.emit("consult.error", 0, "{}");
    try std.testing.expectEqualStrings("/btw · Side question failed.", s.entries.getLast().text);
    try std.testing.expectEqual(Tone.@"error", s.entries.getLast().tone);
    try s.emit("consult.answer", 0, "{\"text\":\"private\"}");
    try std.testing.expect(s.entries.getLast().complete and s.entries.getLast().private);
    try s.emit("consult.answer", 1, "{\"text\":\"public\"}");
    try std.testing.expect(s.entries.getLast().complete and !s.entries.getLast().private);
    try s.emit("consult.cancelled", 0, "{\"text\":\"cancelled\"}");
    try s.emit("consult.cleared", 0, "{\"text\":\"cleared\"}");
    try std.testing.expectEqual(@as(usize, 2), s.entries.items.len);
    try std.testing.expectEqualStrings("public", s.entries.items[0].text);
    try std.testing.expectEqualStrings("/btw · cleared", s.entries.items[1].text);
    try std.testing.expect(s.entries.items[1].private);
    try s.emit("skill.loaded", 2, "{\"name\":\"read\",\"source\":\"project\"}");
    const skill = s.entries.getLast();
    try std.testing.expectEqualStrings("read", skill.text);
    try std.testing.expectEqualStrings("project", skill.source);
    try std.testing.expectEqualStrings("model", skill.via);
    try s.emit("compact.summary", 3, "{\"summary\":\"recap\"}");
    try std.testing.expectEqual(@as(usize, 1), s.entries.items.len);
    try std.testing.expectEqual(Kind.compact, s.entries.getLast().kind);
    try std.testing.expectEqualStrings("recap", s.entries.getLast().text);
}

test "usage and restore notices" {
    var s: TestState = .{};
    defer s.deinit();
    try s.emit("llm.usage", 3, "{\"elapsed_ms\":400,\"output_tokens\":10,\"history_bytes\":1,\"compact_threshold\":8}");
    try std.testing.expectEqual(@as(?f64, 25), s.latest_speed);
    try std.testing.expectEqual(@as(u8, 13), s.ctx_percent);
    try s.emit("llm.usage", 4, "{\"elapsed_ms\":0,\"history_bytes\":1000,\"compact_threshold\":8}");
    try std.testing.expectEqual(@as(?f64, 25), s.latest_speed);
    try std.testing.expectEqual(@as(u8, 100), s.ctx_percent);
    try std.testing.expect(!try s.receive("ptc.kernel_started", 5, "{}"));
    try s.emit("ptc.kernel_started", 6, "{\"revived\":true,\"restored\":[\"foo\",\"bar\"],\"skipped\":[\"z\"]}");
    try std.testing.expectEqualStrings("Python kernel restored from its snapshot — restored: foo, bar · not restored: z", s.entries.getLast().text);
    try std.testing.expectEqual(Tone.warn, s.entries.getLast().tone);
    try s.emit("session.restore_result", 7, "{\"files\":{\"restored\":[\"foo\"],\"deleted\":[]},\"kernel\":{\"has_snapshot\":true},\"redo_available\":true,\"mcp_side_effects\":[{\"server\":\"s\",\"tool\":\"t\"}]}");
    try std.testing.expectEqualStrings("Undo done — 1 file(s) restored, 0 deleted; Python vars come back on the next run. /redo is available. Non-read-only MCP calls were NOT rolled back: s.t.", s.entries.getLast().text);
    try std.testing.expectEqual(Tone.warn, s.entries.getLast().tone);
    try s.emit("session.restore_result", 8, "{\"op\":\"redo\",\"files\":{\"note\":\"files skipped\"}}");
    try std.testing.expectEqualStrings("Redo done — files skipped; Python kernel starts empty.", s.entries.getLast().text);
    try std.testing.expectEqual(Tone.success, s.entries.getLast().tone);
    try std.testing.expect(!try s.receive("error", 9, "{}"));
    try std.testing.expect(!try s.receive("daemon.status", 10, "{}"));
}

test "turn.outcome annotates current turn assistant entry without crossing user boundary" {
    var s: TestState = .{};
    defer s.deinit();
    try s.emit("user.message", 1, "{\"text\":\"Turn 1\"}");
    try s.emit("llm.text_done", 2, "{\"text\":\"First reply\"}");
    try s.emit("user.message", 3, "{\"text\":\"Turn 2\"}");
    try s.emit("consult.answer", 0, "{\"text\":\"Private side reply\"}");
    try std.testing.expect(!try s.receive("turn.outcome", 4, "{\"duration_ms\":3200,\"model_steps\":2}"));
    try std.testing.expectEqual(@as(i64, 0), s.entries.items[1].worked_ms);
    try std.testing.expect(!try s.receive("turn.outcome", 5, "{\"duration_ms\":0,\"model_steps\":0}"));
    try s.emit("llm.text_done", 6, "{\"text\":\"Second reply\"}");
    try s.emit("turn.outcome", 7, "{\"duration_ms\":4200,\"model_steps\":3}");
    try std.testing.expectEqual(@as(usize, 5), s.entries.items.len);
    try std.testing.expectEqual(@as(i64, 0), s.entries.items[1].worked_ms);
    try std.testing.expectEqual(@as(i64, 4200), s.entries.items[4].worked_ms);
    try std.testing.expectEqual(@as(i64, 3), s.entries.items[4].worked_steps);
}
