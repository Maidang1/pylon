const std = @import("std");
const wire = @import("../../../core/protocol/wire.zig");
const events = @import("../../../core/protocol/events.zig");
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
    prior_text: ?[]const u8 = null,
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

/// Consume one live or replayed event. The parsed payload can be freed on return.
pub fn apply(s: anytype, event: []const u8, payload: Value, seq: i64) !bool {
    const tag = std.meta.stringToEnum(wire.Event, event) orelse return false;
    // Decode only events the timeline switch consumes. High-volume audit and
    // trace events still arrive during replay; allocating their strings only
    // to discard them costs more than the rest of this function on long runs.
    switch (tag) {
        .@"session.custom_message",
        .@"user.message",
        .@"llm.text_delta",
        .@"llm.text_done",
        .@"llm.reasoning_delta",
        .@"llm.reasoning_done",
        .@"llm.usage",
        .@"ptc.exec_start",
        .@"shell.exec_start",
        .@"mcp.call_start",
        .@"ptc.stdout_delta",
        .@"shell.output_delta",
        .@"ptc.exec_end",
        .@"shell.exec_end",
        .@"mcp.call_end",
        .@"skill.loaded",
        .@"compact.summary",
        .@"prompt.instructions",
        .@"search.activity",
        .@"system.notice",
        .@"prompt.received",
        .@"review.result",
        .@"consult.answer",
        .@"consult.cancelled",
        .@"consult.cleared",
        .@"consult.error",
        .@"ptc.kernel_started",
        .@"session.restore_result",
        .@"turn.outcome",
        => {},
        else => return false,
    }
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const ev = wire.decodeEvent(arena.allocator(), tag, payload) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return false,
    };
    switch (ev) {
        .@"session.custom_message" => |p| {
            const v = @import("../../../core/values.zig");
            const display = v.field(p.message, "display");
            if (display == .bool and !display.bool) return false;
            var out: std.Io.Writer.Allocating = .init(arena.allocator());
            const body = try @import("../../../core/custom_message.zig").text(p.message, &out);
            const label = v.text(p.message, "customType");
            const line = if (label.len == 0) body else try arena.allocator().print("[{s}] {s}", .{ label, body });
            const entry = try textEntry(s, .system, seq, line);
            // turn.accepted may already have drawn the optimistic user row.
            for (s.entries.items, 0..) |e, i| {
                if (e.pending_echo) {
                    try s.entries.insert(s.allocator, i, entry);
                    return true;
                }
            }
            try s.entries.append(s.allocator, entry);
        },
        .@"user.message" => |p| {
            const text = try @import("../../shared/factory.zig").displayPrompt(arena.allocator(), p.text orelse return false);
            if (@hasField(@TypeOf(s.*), "pending_echo_text")) s.pending_echo_text = null;
            for (s.entries.items) |*e| {
                if (e.kind == .user and e.pending_echo) {
                    e.id = try s.ea().print("user-{d}", .{seq});
                    e.text = try s.estr(text);
                    e.pending_echo = false;
                    return true;
                }
            }
            try s.entries.append(s.allocator, try textEntry(s, .user, seq, text));
        },
        .@"llm.text_delta" => |p| return prose(s, .assistant, p.delta, seq, false),
        .@"llm.text_done" => |p| return prose(s, .assistant, p.text orelse "", seq, true),
        .@"llm.reasoning_delta" => |p| return prose(s, .thinking, p.delta, seq, false),
        .@"llm.reasoning_done" => |p| return prose(s, .thinking, p.text orelse "", seq, true),
        .@"llm.usage" => |p| {
            const elapsed = p.elapsed_ms;
            if (elapsed > 0 and p.output_tokens != null) {
                const tokens: f64 = @floatFromInt(p.output_tokens.?);
                s.measured_ms += @intCast(elapsed);
                s.measured_tokens += @intCast(@max(0, p.output_tokens.?));
                s.latest_speed = tokens * 1000 / @as(f64, @floatFromInt(elapsed));
            }
            const token_budget = p.compact_threshold_tokens != null;
            const limit = p.compact_threshold_tokens orelse p.compact_threshold;
            const current = if (token_budget) p.context_input_tokens else p.history_bytes;
            if (limit > 0 and current != null) {
                const used: i128 = @max(0, current.?);
                s.ctx_percent = @intCast(@min(100, @divTrunc(used * 100 + @divTrunc(limit, 2), limit)));
            }
            if (@hasDecl(@TypeOf(s.*), "recordContext")) {
                if (token_budget and limit > 0 and p.context_input_tokens != null) s.recordContext(p.context_input_tokens.?, limit);
                if (p.context_breakdown) |b| s.context_breakdown = .{
                    .system_tokens = @intCast(@max(0, b.system_tokens)),
                    .tools_tokens = @intCast(@max(0, b.tools_tokens)),
                    .messages_tokens = @intCast(@max(0, b.messages_tokens)),
                };
                if (p.billing) |billing| {
                    if (billing.own.requests > 0) s.session_cost_usd = billing.own.known_cost_usd.total;
                } else if (p.cost_usd) |cost| {
                    s.session_cost_usd = (s.session_cost_usd orelse 0) + cost.total;
                }
            }
            if (@hasField(@TypeOf(s.*), "total_input_tokens")) {
                inline for (.{ "total_input_tokens", "total_output_tokens", "total_cache_read_tokens", "total_cache_creation_tokens" }) |name| {
                    if (@field(p, name)) |n| @field(s, name) = @intCast(@max(0, n));
                }
                if (p.cache_reported) |reported| s.cache_reported = reported;
                if (p.prefix_frozen) |frozen| s.prefix_frozen = frozen;
            }
        },
        .@"ptc.exec_start" => |p| try s.entries.append(s.allocator, try callEntry(s, .ptc, p, seq)),
        .@"shell.exec_start" => |p| try s.entries.append(s.allocator, try callEntry(s, .shell, p, seq)),
        .@"mcp.call_start" => |p| try s.entries.append(s.allocator, try callEntry(s, .mcp, p, seq)),
        .@"ptc.stdout_delta", .@"shell.output_delta" => |p| {
            const chunk = p.chunk;
            if (chunk.len == 0) return false;
            const kind: Kind = if (tag == .@"ptc.stdout_delta") .ptc else .shell;
            const e = findCall(s.entries.items, kind, p.id) orelse return false;
            if (kind == .shell and std.mem.eql(u8, p.stream, "stderr")) {
                try e.append(s.ea(), "stderr", chunk);
            } else try e.append(s.ea(), "stdout", chunk);
        },
        .@"ptc.exec_end" => |p| try finishCall(s, .ptc, p, seq),
        .@"shell.exec_end" => |p| try finishCall(s, .shell, p, seq),
        .@"mcp.call_end" => |p| try finishCall(s, .mcp, p, seq),
        .@"skill.loaded" => |p| try s.entries.append(s.allocator, .{
            .kind = .skill,
            .id = try s.ea().print("skill-{d}", .{seq}),
            .text = try s.estr(p.name),
            .source = try s.estr(p.source),
            .via = try s.estr(p.via orelse "model"),
        }),
        .@"compact.summary" => |p| {
            const summary = p.summary orelse "Session compacted.";
            // The replaced rows are gone from the screen; reclaim their text
            // and output buffers before allocating the summary row.
            s.entries.clearRetainingCapacity();
            s.resetTimeline();
            const e = try textEntry(s, .compact, seq, summary);
            try s.entries.ensureTotalCapacity(s.allocator, 1);
            s.entries.appendAssumeCapacity(e);
        },
        .@"prompt.instructions" => |p| try s.notice(p.text),
        .@"search.activity", .@"system.notice" => |p| {
            if (p.reset_stream orelse false) {
                var i = s.entries.items.len;
                while (i > 0) {
                    i -= 1;
                    const entry = s.entries.items[i];
                    if (entry.kind == .system) continue;
                    if (entry.complete or (entry.kind != .assistant and entry.kind != .thinking)) break;
                    if (entry.prior_text) |prior| {
                        const row = &s.entries.items[i];
                        row.text = prior;
                        row.text_buffer = .empty;
                        row.prior_text = null;
                        row.complete = true;
                    } else _ = s.entries.orderedRemove(i);
                }
            }
            const bytes = p.text orelse return false;
            if (bytes.len == 0) return false;
            const kind = p.custom_type orelse "";
            if (std.mem.eql(u8, kind, "python_skills_unavailable")) {
                const names = if (p.details) |d| try std.mem.join(s.ea(), ", ", d.skills) else "";
                const label = if (names.len > 62 and std.unicode.utf8ValidateSlice(names[0..59])) try s.ea().print("{s}...", .{names[0..59]}) else names;
                const body = std.mem.trimStart(u8, std.mem.cutPrefix(u8, bytes, "[python-skills-unavailable]") orelse bytes, "\n");
                try system(s, try s.ea().print("Python skills unavailable{s}{s}\n{s}", .{ if (label.len > 0) " · " else "", label, body }), .warn);
            } else if (std.mem.eql(u8, kind, "skill_problems")) {
                try system(s, try s.estr(bytes), .warn);
            } else try s.notice(bytes);
        },
        .@"prompt.received" => |p| try system(s, try s.ea().print("Message delivery: {s}", .{p.delivery}), .info),
        .@"review.result" => |p| try s.entries.append(s.allocator, .{ .kind = .system, .text = try s.estr(p.text), .complete = true }),
        .@"consult.answer", .@"consult.cancelled", .@"consult.cleared", .@"consult.error" => |p| {
            const bytes = p.text orelse if (tag == .@"consult.error") "Side question failed." else "";
            if (tag == .@"consult.answer" and seq != 0) {
                try s.entries.append(s.allocator, .{ .kind = .system, .text = try s.estr(bytes), .complete = true });
            } else {
                const entry: Entry = .{
                    .kind = .system,
                    .text = try s.ea().print("/btw · {s}", .{bytes}),
                    .private = true,
                    .complete = tag == .@"consult.answer",
                    .tone = if (tag == .@"consult.error") .@"error" else .info,
                };
                if (tag == .@"consult.cleared") {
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
        .@"ptc.kernel_started" => |p| return kernelStarted(s, p),
        .@"session.restore_result" => |p| try restoreResult(s, p),
        .@"turn.outcome" => |p| return annotateTurnOutcome(s, p),
        else => return false,
    }
    return true;
}

fn textEntry(s: anytype, kind: Kind, seq: i64, text: []const u8) !Entry {
    return .{ .kind = kind, .id = try s.ea().print("{s}-{d}", .{ @tagName(kind), seq }), .text = try s.estr(text) };
}

fn prose(s: anytype, kind: Kind, bytes: []const u8, seq: i64, final: bool) !bool {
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
            row.text = try s.estr(bytes);
            row.text_buffer = .empty;
        } else {
            // Adjacent deltas can reopen a completed row. A retry must only
            // discard the new stream, preserving its completed prefix.
            if (row.complete) row.prior_text = row.text;
            try row.append(s.ea(), "text", bytes);
        }
        if (final) row.prior_text = null;
        row.complete = final;
        return true;
    }
    if (bytes.len == 0) return false;
    var row = try textEntry(s, kind, seq, bytes);
    row.complete = final;
    try s.entries.append(s.allocator, row);
    return true;
}

fn callEntry(s: anytype, comptime kind: Kind, p: anytype, seq: i64) !Entry {
    const id = p.id;
    const prefix = switch (kind) {
        .ptc => "exec",
        .shell => "sh",
        .mcp => "mcp",
        else => unreachable,
    };
    var entry: Entry = .{ .kind = kind, .id = if (id.len > 0) try s.estr(id) else try s.ea().print("{s}-{d}", .{ prefix, seq }) };
    switch (kind) {
        .ptc => entry.code = try s.estr(p.code),
        .shell => entry.command = try s.estr(p.command),
        .mcp => {
            entry.server = try s.estr(p.server);
            entry.tool = try s.estr(p.tool);
            entry.args_summary = try s.estr(p.args_summary);
            entry.read_only = p.read_only;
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

fn finishCall(s: anytype, comptime kind: Kind, p: anytype, seq: i64) !void {
    const existing = findCall(s.entries.items, kind, p.id);
    var e = if (existing) |row| row.* else try callEntry(s, kind, p, seq);
    e.duration_ms = p.duration_ms orelse 0;
    e.complete = true;
    switch (kind) {
        .ptc => {
            e.spawned_subagents = p.spawned_subagents;
            e.ok = p.ok orelse false;
            e.truncated = p.truncated;
            e.error_text = try s.estr(p.@"error" orelse "");
            if (e.stdout.len == 0) e.stdout = try std.mem.concat(s.ea(), u8, &.{ p.stdout, p.stderr, p.subprocess_output });
        },
        .shell => {
            if (e.command.len == 0) e.command = try s.estr(p.command);
            inline for (.{ "stdout", "stderr" }) |field| {
                if (@field(p, field)) |bytes| {
                    @field(e, field) = try s.estr(bytes);
                    @field(e, field ++ "_buffer") = .empty;
                }
            }
            e.exit_code = p.exit_code orelse 0;
            e.timed_out = p.timed_out;
            e.cancelled = p.cancelled;
            e.truncated = p.truncated;
            e.ok = e.exit_code.? == 0 and !e.cancelled and !e.timed_out;
        },
        .mcp => {
            e.ok = p.ok orelse false;
            e.error_text = try s.estr(p.@"error" orelse "");
        },
        else => unreachable,
    }
    if (existing) |row| row.* = e else try s.entries.append(s.allocator, e);
}

fn system(s: anytype, owned_text: []const u8, tone: Tone) !void {
    try s.entries.append(s.allocator, .{ .kind = .system, .text = owned_text, .tone = tone });
}

fn kernelStarted(s: anytype, p: events.Kernel) !bool {
    if (p.revived) {
        const restored = try std.mem.join(s.ea(), ", ", p.restored);
        const skipped = try std.mem.join(s.ea(), ", ", p.skipped);
        const msg = try s.ea().print("Python kernel restored from its snapshot — restored: {s}{s}{s}", .{ if (restored.len == 0) "nothing" else restored, if (skipped.len > 0) " · not restored: " else "", skipped });
        try system(s, msg, if (skipped.len > 0) .warn else .info);
    } else if (p.restarted) {
        try system(s, "Python kernel restarted with no snapshot — earlier variables are gone.", .warn);
    } else return false;
    return true;
}

fn restoreResult(s: anytype, p: events.Restore) !void {
    const note = p.files.note;
    var out: std.Io.Writer.Allocating = .init(s.allocator);
    defer out.deinit();
    const w = &out.writer;
    const redo = std.mem.eql(u8, p.op, "redo");
    try w.print("{s} done — ", .{if (redo) "Redo" else "Undo"});
    if (note.len > 0) {
        try w.writeAll(note);
    } else try w.print("{d} file(s) restored, {d} deleted", .{ p.files.restored.len, p.files.deleted.len });
    try w.writeAll(if (p.kernel.has_snapshot) "; Python vars come back on the next run." else "; Python kernel starts empty.");
    if (p.redo_available) try w.writeAll(" /redo is available.");
    const effects = p.mcp_side_effects;
    if (effects.len > 0) {
        try w.writeAll(" Non-read-only MCP calls were NOT rolled back: ");
        for (effects, 0..) |effect, i| {
            if (i != 0) try w.writeAll(", ");
            try w.print("{s}.{s}", .{ effect.server, effect.tool });
        }
        try w.writeByte('.');
    }
    try system(s, try s.estr(out.written()), if (effects.len > 0) .warn else .success);
}

fn annotateTurnOutcome(s: anytype, p: events.Outcome) bool {
    const duration_ms = p.duration_ms orelse 0;
    const model_steps = p.model_steps orelse 0;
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
    timeline_arena: std.heap.ArenaAllocator = .init(std.testing.allocator),
    entries: std.ArrayList(Entry) = .empty,
    latest_speed: ?f64 = null,
    measured_ms: u64 = 0,
    measured_tokens: u64 = 0,
    ctx_percent: u8 = 0,

    fn a(s: *TestState) std.mem.Allocator {
        return s.arena.allocator();
    }

    fn str(s: *TestState, value: []const u8) ![]const u8 {
        return s.ea().dupe(u8, value);
    }

    fn ea(s: *TestState) std.mem.Allocator {
        return s.timeline_arena.allocator();
    }

    fn estr(s: *TestState, value: []const u8) ![]const u8 {
        return s.ea().dupe(u8, value);
    }

    fn resetTimeline(s: *TestState) void {
        _ = s.timeline_arena.reset(.free_all);
    }

    fn notice(s: *TestState, text: []const u8) !void {
        try s.entries.append(s.allocator, .{ .kind = .system, .text = try s.estr(text) });
    }

    fn deinit(s: *TestState) void {
        s.entries.deinit(s.allocator);
        s.timeline_arena.deinit();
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

test "custom timeline respects display and keeps restored blocks before optimistic prompt" {
    var s: TestState = .{};
    defer s.deinit();
    try s.entries.append(s.allocator, .{ .kind = .user, .pending_echo = true });
    try std.testing.expect(!try s.receive("session.custom_message", 1,
        \\{"message":{"customType":"note","display":false,"content":"hidden"}}
    ));
    try s.emit("session.custom_message", 2,
        \\{"restored":true,"message":{"customType":"note","content":[{"type":"text","text":"Hello"},{"type":"image","data":"secret"}]}}
    );
    try s.emit("user.message", 3,
        \\{"text":"Go"}
    );
    try std.testing.expectEqual(2, s.entries.items.len);
    try std.testing.expectEqualStrings("[note] Hello\n[image]", s.entries.items[0].text);
    try std.testing.expectEqualStrings("Go", s.entries.items[1].text);
}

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

test "typed skill notices warn without treating ordinary quoted markers as diagnostics" {
    var s: TestState = .{};
    defer s.deinit();
    try s.emit("system.notice", 1,
        \\{"text":"Some skills did not load","custom_type":"skill_problems"}
    );
    try std.testing.expectEqual(Tone.warn, s.entries.getLast().tone);
    try s.emit("system.notice", 2,
        \\{"custom_type":"python_skills_unavailable","text":"[python-skills-unavailable]\n\nmissing package","details":{"skills":["one","two"]}}
    );
    try std.testing.expectEqual(Tone.warn, s.entries.getLast().tone);
    try std.testing.expectEqualStrings("Python skills unavailable · one, two\nmissing package", s.entries.getLast().text);
    try s.emit("system.notice", 3,
        \\{"text":"[python-skills-unavailable]"}
    );
    try std.testing.expectEqual(Tone.info, s.entries.getLast().tone);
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

test "retry drops unfinished text and token budget takes precedence over bytes" {
    var s: TestState = .{};
    defer s.deinit();
    try s.emit("llm.text_done", 1, "{\"text\":\"Prior\"}");
    try s.emit("llm.text_delta", 2, "{\"delta\":\"Partial\"}");
    try s.emit("llm.reasoning_delta", 2, "{\"delta\":\"Aborted thought\"}");
    try s.emit("system.notice", 3, "{\"text\":\"Retrying\",\"reset_stream\":true}");
    try std.testing.expectEqual(2, s.entries.items.len);
    try std.testing.expectEqualStrings("Prior", s.entries.items[0].text);
    try std.testing.expectEqualStrings("Retrying", s.entries.items[1].text);
    try s.emit("llm.usage", 4, "{\"elapsed_ms\":0,\"context_input_tokens\":500,\"compact_threshold_tokens\":2000,\"history_bytes\":9999,\"compact_threshold\":8}");
    try std.testing.expectEqual(@as(u8, 25), s.ctx_percent);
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
