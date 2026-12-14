//! Read-only UTC timeline. Structured logs and their rotation take precedence.
//! A local daemon started without stderr logging still persists session events.
const std = @import("std");
const core = @import("../shared/client.zig");
const events = @import("incident_events.zig");
const iso = @import("../shared/utc.zig").timestamp;
const isoDate = @import("../acp/acp_protocol.zig").isoDate;
const S = []const u8;
const A = std.mem.Allocator;
const Event = events.Event;
const Ctx = core.Context;
const eq = core.eq;
const fmt = std.fmt.allocPrint;
const cwd = std.Io.Dir.cwd;
const day_ms = 86_400_000;

fn bound(raw: S, now: i64, strict: bool) ?i64 {
    const s = std.mem.trim(u8, raw, " \r\n\t");
    if (s.len == 5 and s[2] == ':') {
        var buf: [19]u8 = undefined;
        const time = std.fmt.bufPrint(&buf, "1970-01-01T{s}:00", .{s}) catch return null;
        return now - @mod(now, day_ms) + (iso(time) orelse return null);
    }
    if (s.len < 10) return null;
    var parts = std.mem.splitAny(u8, s[10..], "Z+-");
    const time = parts.first();
    const zone = s[10 + time.len ..];
    if (strict and time.len > 13) return null;
    const rest: S = if (time.len == 0) "T00:00:00" else if (time.len == 6) ":00" else "";
    if (time.len != 0 and time.len != 6 and time.len < 9) return null;
    var zone_buf: [6]u8 = undefined;
    const tz = switch (zone.len) {
        3 => std.fmt.bufPrint(&zone_buf, "{s}:00", .{zone}) catch return null,
        5 => std.fmt.bufPrint(&zone_buf, "{s}:{s}", .{ zone[0..3], zone[3..] }) catch return null,
        else => zone,
    };
    var buf: [64]u8 = undefined;
    const full = std.fmt.bufPrint(&buf, "{s}{s}{s}{s}", .{ s[0..10], time, rest, tz }) catch return null;
    return iso(full);
}

const Window = struct {
    start: i64,
    end: i64,
    session: S = "",

    fn parse(ctx: *Ctx, args: []const S) !Window {
        const now: i64 = @intCast(std.Io.Clock.real.now(ctx.io).toMilliseconds());
        var w = Window{ .start = now - day_ms, .end = now };
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            var pair = std.mem.splitScalar(u8, args[i], '=');
            const flag = pair.first();
            if (!eq(flag, "--since") and !eq(flag, "--until") and !eq(flag, "--session"))
                return ctx.fail(try fmt(ctx.allocator, "Unknown option for incident: {s}", .{args[i]}));
            const value = if (flag.len < args[i].len) pair.rest() else blk: {
                i += 1;
                if (i == args.len) break :blk @as(S, "");
                break :blk args[i];
            };
            if (std.mem.trim(u8, value, " \r\n\t").len == 0 or std.mem.startsWith(u8, value, "--"))
                return ctx.fail(try fmt(ctx.allocator, "Option {s} requires a value.", .{flag}));
            if (eq(flag, "--session")) {
                w.session = value;
                continue;
            }
            const time = bound(value, now, true) orelse return ctx.fail(try fmt(ctx.allocator, "Invalid time for {s}: \"{s}\". Use an ISO date/time, date, or HH:MM (today, UTC).", .{ flag, value }));
            if (time < 0) return ctx.fail("Incident timestamps must be in or after 1970 UTC.");
            if (eq(flag, "--since")) w.start = time else w.end = time;
        }
        if (w.end <= w.start) return ctx.fail("--until must be after --since.");
        return w;
    }
};

const Source = enum { structured, daemon, journal };
const Report = struct {
    ctx: *Ctx,
    window: Window,
    names: std.ArrayList(S) = .empty,
    lines: usize = 0,
    skipped: usize = 0,
    valid: usize = 0,
    in_window: usize = 0,
    rows: std.ArrayList(Event) = .empty,
    workers: std.AutoHashMapUnmanaged(i64, S) = .empty,

    fn collect(self: *Report, a: A, line: S, source: Source, journal_id: S) !bool {
        var row: core.Value = .null;
        var msg: S = "";
        var at: i64 = 0;
        if (line[0] == '[' and source == .daemon) {
            const close = std.mem.indexOfScalar(u8, line, ']') orelse return false;
            at = bound(line[1..close], 0, false) orelse return false;
            msg = std.mem.trim(u8, line[close + 1 ..], " \t");
            if (std.mem.startsWith(u8, msg, "supervisor:")) msg = std.mem.trimStart(u8, msg["supervisor:".len..], " \t");
        } else {
            row = std.json.parseFromSliceLeaky(core.Value, a, line, .{ .duplicate_field_behavior = .use_last }) catch return false;
            if (row != .object) return false;
            if (source == .journal) {
                if (!eq(core.text(row, "type"), "event")) return true;
                at = core.integer(row, "ts_ms");
            } else {
                msg = core.text(row, "msg");
                if (msg.len == 0) msg = core.text(row, "message");
                at = if (core.field(row, "ts_ms") == .integer) core.integer(row, "ts_ms") else bound(core.text(row, "ts"), 0, false) orelse return false;
            }
        }
        if (source != .journal and msg.len == 0) return false;
        const id = if (source == .journal) journal_id else events.sessionId(row, msg);
        const pid = core.integer(row, "pid");
        var worker = events.workerId(core.text(row, "socketPath"), msg, row);
        const allocator = self.ctx.allocator;
        if (pid > 0 and worker.len > 0 and events.has(msg, "daemon listening on") and !events.has(msg, "stderr:"))
            try self.workers.put(allocator, pid, try allocator.dupe(u8, worker));
        if (worker.len == 0 and events.has(msg, "provider stream failure")) worker = self.workers.get(pid) orelse "";
        if (at < self.window.start or at > self.window.end) return true;
        var item = (if (source == .journal) try events.journal(a, row, id) else try events.classify(a, at, row, msg, id, worker)) orelse return true;
        self.in_window += 1;
        if (!events.selected(self.window.session, id, worker, row, msg)) return true;
        item.summary = try allocator.dupe(u8, item.summary);
        item.subject = try allocator.dupe(u8, item.subject);
        try self.rows.append(allocator, item);
        return true;
    }

    fn scan(self: *Report, path: S, source: Source, id: S) !void {
        const io = self.ctx.io;
        const meta = cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        if (meta.kind != .file) return;
        const file = cwd().openFile(io, path, .{}) catch |err| {
            try self.ctx.err(try fmt(self.ctx.allocator, "Could not open {s}: {s}\n", .{ path, @errorName(err) }));
            return;
        };
        defer file.close(io);
        if (source != .journal) try self.names.append(self.ctx.allocator, path);
        var buf: [16384]u8 = undefined;
        var reader = file.readerStreaming(io, &buf);
        const input = &reader.interface;
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        while (true) {
            _ = scratch.reset(.retain_capacity);
            const a = scratch.allocator();
            var out: std.Io.Writer.Allocating = .init(a);
            const eof = if (input.streamDelimiter(&out.writer, '\n')) |_| blk: {
                input.toss(1);
                break :blk false;
            } else |err| switch (err) {
                error.EndOfStream => true,
                else => return err,
            };
            const line = std.mem.trim(u8, out.written(), " \t\r\n");
            if (line.len > 0) {
                self.lines += 1;
                if (try self.collect(a, line, source, id)) self.valid += 1 else self.skipped += 1;
            }
            if (eof) break;
        }
    }

    fn read(self: *Report, log_path: S) !void {
        const ctx = self.ctx;
        const a = ctx.allocator;
        const logs = try std.fs.path.join(a, &.{ ctx.paths.home, "logs" });
        for ([_]S{ "agent.jsonl.old", "agent.jsonl" }) |name|
            try self.scan(try std.fs.path.join(a, &.{ logs, name }), .structured, "");
        if (self.valid > 0) return;
        var fallback = Report{ .ctx = ctx, .window = self.window };
        try fallback.scan(log_path, .daemon, "");
        if (fallback.valid == 0) {
            if (try newestLog(ctx, logs)) |file| try fallback.scan(file, .daemon, "");
        }
        if (fallback.valid > 0) {
            self.* = fallback;
            return;
        }
        // Pylon's detached launcher discards stderr. Its root journals have
        // timestamped outcomes and errors even without a configured log.
        const sessions = try std.fs.path.join(a, &.{ ctx.paths.home, "sessions" });
        var dir = cwd().openDir(ctx.io, sessions, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => {
                if (self.lines == 0) self.* = fallback;
                return;
            },
            else => return err,
        };
        defer dir.close(ctx.io);
        var it = dir.iterate();
        var journals = Report{ .ctx = ctx, .window = self.window };
        while (try it.next(ctx.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
            const id = entry.name[0 .. entry.name.len - 6];
            try journals.scan(try std.fs.path.join(a, &.{ sessions, entry.name }), .journal, id);
        }
        if (journals.lines != 0) {
            try journals.names.append(a, try fmt(a, "{s}/*.jsonl", .{sessions}));
            self.* = journals;
        } else if (self.lines == 0) self.* = fallback;
    }

    fn render(self: *Report) !void {
        const ctx = self.ctx;
        const a = ctx.allocator;
        if (self.lines == 0) return ctx.print("No daemon logs found under {s}/logs.\n", .{ctx.paths.home});
        const start = try stamp(a, self.window.start);
        const end = try stamp(a, self.window.end);
        if (self.window.session.len > 0 and self.rows.items.len == 0 and self.in_window != 0)
            return ctx.print("No daemon events between {s} and {s} UTC reference session \"{s}\".\n", .{ start, end, self.window.session });
        try ctx.print("Pylon incident timeline\nWindow: {s} → {s} UTC ({s})\n", .{ start, end, try duration(a, self.window.end - self.window.start) });
        try ctx.print("Source: {s} ({d} lines scanned, {d} events in window", .{ try std.mem.join(a, ", ", self.names.items), self.lines, self.in_window });
        if (self.skipped > 0) try ctx.print(", {d} unreadable skipped", .{self.skipped});
        try ctx.out(")\n");
        if (self.window.session.len > 0) try ctx.print("Session filter: {s}\n", .{self.window.session});
        std.mem.sort(Event, self.rows.items, {}, Event.earlier);
        var groups: std.array_hash_map.String(Aggregate) = .empty;
        var subjects: std.array_hash_map.String(Subject) = .empty;
        for (self.rows.items) |e| {
            const key = try fmt(a, "{s}|{s}|{s}", .{ @tagName(e.section), e.subject, e.summary });
            const g = try groups.getOrPut(a, key);
            if (!g.found_existing) {
                g.value_ptr.* = .{ .first = e, .last = e.at };
            } else {
                const prior = g.value_ptr;
                if (e.forwarded != prior.first.forwarded and e.at - prior.last <= 2000) continue;
                prior.count += 1;
                prior.last = e.at;
            }
            const entry = try subjects.getOrPut(a, e.subject);
            if (!entry.found_existing) entry.value_ptr.* = .{};
            try entry.value_ptr.observe(a, e);
        }
        var timeline: std.ArrayList(Aggregate) = .empty;
        try timeline.appendSlice(a, groups.values());
        for (subjects.keys(), subjects.values()) |name, subject| try subject.anomalies(a, name, &timeline);
        std.mem.sort(Aggregate, timeline.items, {}, Aggregate.earlier);
        for ([_]events.Category{ .supervisor, .anomaly, .recovery }, [_]S{ "Supervisor events", "Session anomalies", "Recovery" }) |kind, title| {
            try ctx.print("\n{s}\n", .{title});
            var found = false;
            for (timeline.items) |group| {
                const e = group.first;
                if (e.section != kind) continue;
                found = true;
                try ctx.print("  {s}  {s:<8}  {s}", .{ try stamp(a, e.at), @tagName(e.level), e.summary });
                if (group.count > 1) try ctx.print(" (x{d}, until {s})", .{ group.count, try stamp(a, group.last) });
                try ctx.out("\n");
            }
            if (!found) try ctx.out("  (none)\n");
        }
    }
};

fn newestLog(ctx: *Ctx, path: S) !?S {
    var dir = cwd().openDir(ctx.io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer dir.close(ctx.io);
    var newest: ?S = null;
    var latest: i96 = 0;
    var it = dir.iterate();
    while (try it.next(ctx.io)) |entry| {
        const name = entry.name;
        if (entry.kind != .file or name.len < 13 or !std.mem.endsWith(u8, name, ".log") or name[name.len - 13] != '.') continue;
        _ = std.fmt.parseInt(u32, name[name.len - 12 .. name.len - 4], 16) catch continue;
        const stat = dir.statFile(ctx.io, name, .{}) catch continue;
        if (stat.mtime.nanoseconds > latest) {
            latest = stat.mtime.nanoseconds;
            newest = try std.fs.path.join(ctx.allocator, &.{ path, name });
        }
    }
    return newest;
}

fn stamp(a: A, time: i64) !S {
    const date = try isoDate(a, time);
    return fmt(a, "{s} {s}", .{ date[5..10], date[11..19] });
}

fn duration(a: A, ms: i64) !S {
    const seconds: u64 = @intCast(@max(1, @divTrunc(ms + 500, 1000)));
    const hi: u64 = if (seconds >= 3600) 3600 else if (seconds >= 60) 60 else return fmt(a, "{d}s", .{seconds});
    const unit: S = if (hi == 3600) "h" else "m";
    const lo = (seconds % hi) / (hi / 60);
    if (lo == 0) return fmt(a, "{d}{s}", .{ seconds / hi, unit });
    return fmt(a, "{d}{s}{d}{s}", .{ seconds / hi, unit, lo, if (hi == 3600) "m" else "s" });
}

const Aggregate = struct {
    first: Event,
    last: i64,
    count: usize = 1,

    fn earlier(_: void, lhs: Aggregate, rhs: Aggregate) bool {
        return lhs.first.at < rhs.first.at;
    }

    fn anomaly(a: A, list: *std.ArrayList(Aggregate), at: i64, name: S, level: events.Level, summary: S) !void {
        try list.append(a, .{ .first = .{ .at = at, .section = .anomaly, .subject = name, .summary = summary, .level = level }, .last = at });
    }
};

const Subject = struct {
    times: std.ArrayList(i64) = .empty,
    timeouts: std.ArrayList(i64) = .empty,
    warnings: std.ArrayList(i64) = .empty,

    fn observe(s: *Subject, a: A, e: Event) !void {
        try s.times.append(a, e.at);
        if (e.timeout) try s.timeouts.append(a, e.at);
        if (e.level != .info) try s.warnings.append(a, e.at);
    }

    fn anomalies(s: Subject, a: A, name: S, timeline: *std.ArrayList(Aggregate)) !void {
        for ([_][]const i64{ s.timeouts.items, s.warnings.items }, [_]i64{ 30, 10 }, [_]usize{ 2, 3 }, [_]S{ "command timeouts", "warnings/errors" }) |times, minutes, threshold, label| {
            var begin: usize = 0;
            var best: []const i64 = &.{};
            for (times, 0..) |at, i| {
                while (at - times[begin] > minutes * 60_000) begin += 1;
                if (i - begin + 1 > best.len) best = times[begin .. i + 1];
            }
            if (best.len >= threshold) {
                const span = try duration(a, best[best.len - 1] - best[0]);
                try Aggregate.anomaly(a, timeline, best[0], name, .@"error", try fmt(a, "{s}: {d} {s} over {s}", .{ name, best.len, label, span }));
            }
        }
        if (!std.mem.startsWith(u8, name, "session ")) return;
        for (s.times.items[1..], 1..) |at, i| {
            const prev = s.times.items[i - 1];
            if (at - prev >= 600_000) try Aggregate.anomaly(a, timeline, prev, name, .warn, try fmt(a, "{s}: {s} event gap (no logged events)", .{ name, try duration(a, at - prev) }));
        }
    }
};

pub fn run(ctx: *Ctx, args: []const S, log_path: S) !u8 {
    var report = Report{ .ctx = ctx, .window = try Window.parse(ctx, args) };
    try report.read(log_path);
    try report.render();
    return 0;
}

test "incident UTC bounds, fractional seconds and invalid dates" {
    try std.testing.expectEqual(@as(?i64, 1709164800000), bound("2024-02-29", 0, true));
    try std.testing.expectEqual(@as(?i64, 1709164800000), bound("2024-02-29T08:00+0800", 0, true));
    try std.testing.expectEqual(@as(?i64, 1709164800120), bound("2024-02-29 00:00:00.12Z", 0, true));
    try std.testing.expectEqual(@as(?i64, day_ms + 3720000), bound("01:02", day_ms + 3000, true));
    for ([_]S{ "2025-02-29", "2024-09-01T00:00+24", "24:00", "2024-03-31T12:00:00.4444Z" }) |value| try std.testing.expectEqual(null, bound(value, 0, true));
}
