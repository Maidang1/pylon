//! Normalize diagnostic messages and Pylon's persisted operational events.
//! Conversation text, tool arguments and model output are not timeline inputs.
const std = @import("std");
const core = @import("../shared/client.zig");
const A = std.mem.Allocator;
const S = []const u8;
const V = core.Value;
const eq = core.eq;
const text = core.text;
const fmt = std.fmt.allocPrint;

pub const Category = enum { supervisor, anomaly, recovery };
pub const Level = enum { info, warn, @"error", critical };
pub const Event = struct {
    at: i64,
    subject: S,
    summary: S,
    section: Category = .supervisor,
    level: Level = .info,
    timeout: bool = false,
    forwarded: bool = false,

    pub fn earlier(_: void, lhs: Event, rhs: Event) bool {
        return lhs.at < rhs.at;
    }
};

pub fn has(s: S, needle: S) bool {
    return std.ascii.findIgnoreCase(s, needle) != null;
}

pub fn matches(token: S, query: S) bool {
    return token.len != 0 and (std.mem.startsWith(u8, token, query) or std.mem.startsWith(u8, query, token));
}

fn after(s: S, prefix: S) S {
    const i = std.mem.indexOf(u8, s, prefix) orelse return "";
    return s[i + prefix.len ..];
}

fn word(s: S, prefix: S) S {
    var parts = std.mem.tokenizeAny(u8, after(s, prefix), " \t,;:()\"");
    return parts.next() orelse "";
}

fn quoted(msg: S, prefix: S) S {
    var it = std.mem.splitScalar(u8, after(msg, prefix), '"');
    return it.first();
}

pub fn workerId(socket: S, msg: S, row: V) S {
    if (text(row, "workerId").len != 0) return text(row, "workerId");
    if (text(row, "worker_id").len != 0) return text(row, "worker_id");
    const filename = std.fs.path.basename(socket);
    if (std.mem.indexOf(u8, filename, "worker-") != null) {
        const pos = std.mem.lastIndexOfScalar(u8, filename, '-').?;
        const name = filename[pos + 1 ..];
        return if (std.mem.endsWith(u8, name, ".sock")) name[0 .. name.len - 5] else name;
    }
    for ([_]S{ "Session worker ", "Recovered worker ", "recover worker ", "adopt worker ", "stopped worker ", "Evicted idle worker ", "empty session worker ", "Worker " }) |prefix| {
        if (word(msg, prefix).len > 0) return word(msg, prefix);
    }
    return "";
}

pub fn sessionId(row: V, msg: S) S {
    for ([_]S{ "sessionId", "session_id", "activeSessionId" }) |key| {
        if (text(row, key).len != 0) return text(row, key);
    }
    if (has(msg, "catch up")) return word(msg, " for ");
    for ([_]S{ "sessionId=", "session_id=", "Unknown active session: ", "for session " }) |prefix| {
        if (word(msg, prefix).len > 0) return word(msg, prefix);
    }
    return "";
}

pub fn selected(query: S, id: S, worker: S, row: V, msg: S) bool {
    return query.len == 0 or matches(id, query) or matches(worker, query) or matches(text(row, "sessionName"), query) or
        matches(quoted(msg, "name=\""), query) or matches(quoted(msg, "name \""), query) or matches(word(msg, "root="), query);
}

fn firstLine(value: S) S {
    const s = std.mem.trim(u8, value[0 .. std.mem.indexOfAny(u8, value, "\r\n") orelse value.len], " \t");
    if (has(s, "authorization:") or has(s, "bearer ") or has(s, "api_key") or has(s, "api key") or has(s, "sk-") or has(s, "token="))
        return "[credential-bearing diagnostic omitted]";
    var end = @min(s.len, 240);
    while (end < s.len and end > 0 and s[end] & 0xc0 == 0x80) end -= 1;
    return s[0..end];
}

fn recovered(a: A, worker: S, msg: S) !S {
    const operations = after(msg, "without replaying uncertain operations: ");
    if (operations.len == 0) return fmt(a, "worker {s} recovered", .{worker});
    var counts: std.array_hash_map.String(usize) = .empty;
    var list = std.mem.tokenizeAny(u8, operations, ", ");
    var n: usize = 0;
    while (list.next()) |op| {
        const entry = try counts.getOrPut(a, op);
        if (!entry.found_existing) entry.value_ptr.* = 0;
        entry.value_ptr.* += 1;
        n += 1;
    }
    var parts: std.ArrayList(S) = .empty;
    for (counts.keys(), counts.values(), 0..) |op, count, i| {
        if (i >= 3) break;
        try parts.append(a, try fmt(a, "{s} x{d}", .{ firstLine(op), count }));
    }
    if (counts.count() > 3) try parts.append(a, try fmt(a, "+{d} more", .{counts.count() - 3}));
    return fmt(a, "worker {s} recovered; {d} uncertain operation{s} not replayed ({s})", .{ worker, n, if (n == 1) "" else "s", try std.mem.join(a, ", ", parts.items) });
}

pub fn classify(a: A, at: i64, row: V, raw: S, id: S, worker: S) !?Event {
    const socket = text(row, "socketPath");
    const pid = core.integer(row, "pid");
    const subject = if (id.len != 0) try fmt(a, "session {s}", .{id}) else if (worker.len != 0) try fmt(a, "worker {s}", .{worker}) else if (socket.len != 0) socket else if (pid > 0) try fmt(a, "pid {d}", .{pid}) else "daemon";
    const forwarded = std.mem.startsWith(u8, raw, "Session worker ") and has(raw, " stderr:");
    const msg = firstLine(if (forwarded) after(raw, " stderr:") else raw);
    if (msg.len == 0 or std.mem.startsWith(u8, msg, "at ")) return null;
    const level = text(row, "level");
    var ev = Event{ .at = at, .subject = subject, .summary = msg, .forwarded = forwarded };
    ev.timeout = has(msg, "timed out") or has(msg, "timeout");
    if (ev.timeout or eq(level, "error") or has(msg, "failed") or has(msg, "error:")) ev.level = .@"error" else if (eq(level, "warn") or has(msg, "warning")) ev.level = .warn;
    if (has(msg, "daemon supervisor") and has(msg, "listening")) {
        ev.summary = "daemon supervisor listening";
    } else if (has(msg, "listening on")) {
        ev.summary = try fmt(a, "{s} started", .{subject});
    } else if (has(msg, "uncaught exception") or has(msg, "unhandled rejection") or has(msg, "panic:")) {
        ev.level = .critical;
        ev.summary = try fmt(a, "{s} crashed: {s}", .{ subject, msg });
    } else if (has(msg, "provider stream failure")) {
        ev.level = .@"error";
        const status = core.integer(row, "status");
        const code = if (status != 0) try fmt(a, " {d}", .{status}) else "";
        const kind = text(row, "kind");
        ev.summary = try fmt(a, "provider stream failure ({s}{s}) for {s}", .{ if (kind.len == 0) "unknown" else kind, code, subject });
    } else if (has(msg, "catch up client") or has(msg, "catch up snapshot client")) {
        const detail = after(msg, ": ");
        ev.summary = try fmt(a, "client catch-up failed for {s}: {s}", .{ subject, detail });
    } else if (has(msg, "command ") and has(msg, " failed: ")) {
        const command = word(msg, "command ");
        const detail = after(msg, " failed: ");
        const reason = if (ev.timeout) "timed out waiting for worker response" else if (has(detail, "authentication failed")) "worker authentication failed" else std.mem.trimStart(u8, detail, " ");
        ev.summary = try fmt(a, "command {s} failed: {s}", .{ command, reason });
    } else if (std.mem.startsWith(u8, msg, "Recovered worker ")) {
        ev.section = .recovery;
        ev.summary = try recovered(a, worker, raw);
        if (has(msg, "without replaying")) ev.level = .warn;
    } else if (has(msg, "recover") or has(msg, "adopt worker") or has(msg, "reclaimed") or has(msg, "restored") or has(msg, "restart") or has(msg, "migrated")) {
        ev.section = .recovery;
        if (std.mem.startsWith(u8, msg, "Migrated ")) ev.summary = try fmt(a, "migrated {s}", .{msg[9..]});
    } else if (has(msg, "shutdown command received")) {
        ev.summary = try fmt(a, "{s} stop requested ({s} active session(s))", .{ subject, word(msg, "; ") });
    } else if (has(msg, "shutting down (exit ")) {
        ev.summary = try fmt(a, "{s} stopped (exit {s}, {s} session(s) closed)", .{ subject, word(msg, "exit "), word(msg, "closing ") });
    } else if (has(msg, "Evicted empty session worker")) {
        ev.summary = try fmt(a, "evicted empty session worker {s} on last detach", .{worker});
    } else if (ev.level == .info and !has(msg, "shutting down") and !has(msg, "passivated") and !has(msg, "evicted") and !has(msg, "woke session") and !has(msg, "unresponsive") and !has(msg, "could not") and !has(msg, "disconnected")) {
        return null;
    }
    return ev;
}

pub fn journal(a: A, row: V, id: S) !?Event {
    const name = text(row, "event");
    const p = core.field(row, "payload");
    const at = core.integer(row, "ts_ms");
    if (at <= 0) return null;
    const subject = try fmt(a, "session {s}", .{id});
    var ev = Event{ .at = at, .subject = subject, .summary = "" };
    if (eq(name, "turn.outcome")) {
        const outcome = text(p, "outcome");
        if (!eq(outcome, "completed") and !eq(outcome, "failed") and !eq(outcome, "interrupted")) return null;
        ev.level = if (eq(outcome, "failed")) .@"error" else if (eq(outcome, "interrupted")) .warn else .info;
        ev.summary = try fmt(a, "{s}: turn {s}", .{ subject, outcome });
    } else if (eq(name, "error")) {
        const msg = firstLine(text(p, "message"));
        ev.level = .@"error";
        ev.timeout = has(msg, "timed out") or has(msg, "timeout");
        ev.summary = try fmt(a, "{s}: {s}", .{ subject, msg });
    } else if (eq(name, "ptc.kernel_started")) {
        ev.section = .recovery;
        ev.summary = try fmt(a, "{s}: {s}", .{ subject, name });
    } else return null;
    return ev;
}
