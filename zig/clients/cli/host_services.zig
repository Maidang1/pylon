//! The inspection commands never call Context.connect: that path can start
//! pylond or restart a stale build. Mutations re-check the selected endpoint.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("../shared/client.zig");
const host = @import("host.zig");
const S = []const u8;
const Ctx = core.Context;
const eq = core.eq;
const cwd = std.Io.Dir.cwd;
const Stat = std.Io.File.Stat;
const Status = enum { current, stale, @"unreachable", @"orphan-file" };
const Info = struct {
    socketPath: S,
    pid: ?i32 = null,
    uptimeSeconds: ?u64 = null,
    protocolVersion: ?u16 = null,
    executablePath: ?S = null,
    pidSource: ?S = null,
    sessionCount: ?usize = null,
    status: Status = .@"unreachable",
    isDefault: bool,
    detail: ?S = null,
};

const Service = struct {
    info: Info,
    socket: ?Stat,
    marker: ?Stat,
    marker_path: S,
    verified: bool = false,
};

fn stat(ctx: *Ctx, path: S) !?Stat {
    return cwd().statFile(ctx.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

fn uptime(raw: S) ?u64 {
    // ps etime is [[days-]hours:]minutes:seconds.
    var clock = raw;
    var days: u64 = 0;
    if (std.mem.indexOfScalar(u8, clock, '-')) |sep| {
        days = std.fmt.parseInt(u32, clock[0..sep], 10) catch return null;
        clock = clock[sep + 1 ..];
    }
    var it = std.mem.splitBackwardsScalar(u8, clock, ':');
    const seconds: u64 = std.fmt.parseInt(u8, it.first(), 10) catch return null;
    const minutes: u64 = std.fmt.parseInt(u8, it.next() orelse return null, 10) catch return null;
    const hours: u64 = std.fmt.parseInt(u32, it.next() orelse "0", 10) catch return null;
    return days * 86400 + hours * 3600 + minutes * 60 + seconds;
}

// A PID file on its own cannot establish that the named process owns the
// socket. Verify the kernel's identity for this exact Unix connection.
fn peerPid(conn: *core.Connection) ?i32 {
    const fd = conn.stream.socket.handle;
    switch (builtin.os.tag) {
        .macos => {
            var pid: i32 = 0;
            var len: std.c.socklen_t = @sizeOf(i32);
            // sys/un.h SOL_LOCAL, LOCAL_PEERPID
            if (std.c.getsockopt(fd, 0, 0x002, &pid, &len) == 0 and pid > 1) return pid;
        },
        .linux => {
            var cred: extern struct { pid: i32, uid: u32, gid: u32 } = undefined;
            var len: std.c.socklen_t = @sizeOf(@TypeOf(cred));
            if (std.c.getsockopt(fd, std.c.SOL.SOCKET, std.c.SO.PEERCRED, &cred, &len) == 0 and cred.pid > 1) return cred.pid;
        },
        else => {},
    }
    return null;
}

fn sessionCount(conn: *core.Connection) !usize {
    // Catalog merges loaded roots (including unsaved ones) with the index,
    // de-duplicating IDs across workspaces.
    var total: usize = 0;
    for ([_]bool{ false, true }) |archived| {
        try conn.sendCommand(.{ .@"session.list" = .{ .scope = "all", .view = "catalog", .archived = archived } });
        const event = try conn.next(1500) orelse return error.ProbeTimedOut;
        if (!eq(core.text(event, "type"), "session.list_result")) return error.UnexpectedDaemonReply;
        const rows = core.field(core.field(event, "payload"), "sessions");
        if (rows != .array) return error.InvalidSessionList;
        total += rows.array.items.len;
    }
    return total;
}

fn inspect(base: *Ctx, path: S) !?Service {
    var ctx = base.*;
    ctx.mute_errors = true;
    ctx.paths.socket = path;
    const marker = try std.fmt.allocPrint(ctx.allocator, "{s}.pid", .{path});
    var service = Service{
        .info = .{ .socketPath = path, .isDefault = eq(path, base.paths.socket) },
        .socket = try stat(&ctx, path),
        .marker = try stat(&ctx, marker),
        .marker_path = marker,
    };
    if (service.socket == null and service.marker == null) {
        const standard = try std.fs.path.join(ctx.allocator, &.{ ctx.paths.home, "pylond.sock" });
        if (service.info.isDefault and eq(path, standard)) {
            const lock = try host.inspectHomeLock(&ctx);
            if (lock.held) {
                if (eq(lock.process.state, "pylond")) {
                    service.info.pid = lock.process.pid;
                    service.info.pidSource = "lock";
                    service.info.executablePath = lock.process.command;
                    if (lock.process.elapsed) |value| service.info.uptimeSeconds = uptime(value);
                }
                service.info.detail = "home lock held without a reachable socket";
                return service;
            }
        }
        return null;
    }
    const info = &service.info;
    if ((service.socket != null and service.socket.?.kind != .unix_domain_socket) or
        (service.marker != null and service.marker.?.kind != .file))
    {
        info.detail = "unexpected file type at socket or PID path";
        return service;
    }
    const proc = try host.inspectPid(&ctx);
    var conn = core.Connection.open(&ctx) catch |err| {
        if ((err == error.ConnectionRefused or (err == error.FileNotFound and service.socket == null)) and
            (eq(proc.state, "missing") or eq(proc.state, "stale")))
        {
            info.status = .@"orphan-file";
        } else info.detail = @errorName(err);
        return service;
    };
    defer conn.deinit();
    if (peerPid(&conn)) |pid| {
        info.pid = pid;
        info.pidSource = "listener";
        if (proc.pid == pid and eq(proc.state, "pylond")) {
            service.verified = true;
            info.executablePath = proc.command;
            if (proc.elapsed) |value| info.uptimeSeconds = uptime(value);
        }
    }
    if (!service.verified) info.detail = "cannot verify pylond PID against socket owner";
    info.sessionCount = sessionCount(&conn) catch |err| {
        info.detail = @errorName(err);
        if (err == error.UnsupportedProtocolVersion) info.status = .stale;
        return service;
    };
    info.protocolVersion = conn.protocol_version;
    info.status = if (conn.protocol_version == null) .stale else .current;
    if (service.marker) |file| {
        const binary = cwd().statFile(ctx.io, ctx.paths.binary, .{}) catch return service;
        if (binary.mtime.compare(.gt, file.mtime)) info.status = .stale;
    }
    return service;
}

fn discover(ctx: *Ctx) ![]const Service {
    const a = ctx.allocator;
    var list: std.ArrayList(Service) = .empty;
    if (try inspect(ctx, ctx.paths.socket)) |service| try list.append(a, service);
    const standard = try std.fs.path.join(a, &.{ ctx.paths.home, "pylond.sock" });
    // A pin selects only that socket, never its parent directory.
    if (ctx.env.get("PYLON_SOCK") != null or !eq(standard, ctx.paths.socket)) return list.items;
    var dir = cwd().openDir(ctx.io, ctx.paths.home, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return list.items,
        else => return err,
    };
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (try it.next(ctx.io)) |entry| {
        if (entry.kind != .unix_domain_socket or !std.mem.endsWith(u8, entry.name, ".sock") or eq(entry.name, "pylond.sock")) continue;
        const path = try std.fs.path.join(a, &.{ ctx.paths.home, entry.name });
        // Additional sockets require a Pylon name or a matching live owner.
        const named = std.mem.startsWith(u8, entry.name, "pylond-") or std.mem.startsWith(u8, entry.name, "pylond.");
        if (!named and try stat(ctx, try std.fmt.allocPrint(a, "{s}.pid", .{path})) == null) continue;
        if (try inspect(ctx, path)) |service| {
            if (named or service.verified) try list.append(a, service);
        }
    }
    return list.items;
}

fn show(ctx: *Ctx, services: []const Service, json: bool) !u8 {
    if (json) {
        const rows = try ctx.allocator.alloc(Info, services.len);
        for (services, rows) |service, *row| row.* = service.info;
        try ctx.print("{s}\n", .{try core.stringify(ctx.allocator, rows)});
    } else if (services.len == 0) {
        try ctx.out("No background services found.\n");
    } else {
        try ctx.out("socket  pid  status  sessions  uptime (s)\n");
        for (services) |s| {
            const row = s.info;
            try ctx.print("{s}{s}  {?d}  {s}  {?d}  {?d}", .{ row.socketPath, if (row.isDefault) " *" else "", row.pid, @tagName(row.status), row.sessionCount, row.uptimeSeconds });
            if (row.detail) |reason| try ctx.print("  {s}", .{reason});
            try ctx.out("\n");
        }
        try ctx.out("* default background service\n");
    }
    return 0;
}

fn sameFile(prev: ?Stat, current: ?Stat) bool {
    if (prev == null or current == null) return prev == null and current == null;
    return prev.?.inode == current.?.inode and prev.?.kind == current.?.kind;
}

fn removeOrphan(ctx: *Ctx, s: Service) !void {
    // Reprobe immediately before unlinking, including after forced exit.
    const fresh = try inspect(ctx, s.info.socketPath) orelse return;
    if (fresh.info.status != .@"orphan-file" or !sameFile(s.socket, fresh.socket) or !sameFile(s.marker, fresh.marker)) return error.EndpointChanged;
    if (fresh.socket != null) try cwd().deleteFile(ctx.io, fresh.info.socketPath);
    if (fresh.marker != null) try cwd().deleteFile(ctx.io, fresh.marker_path);
}

fn waitForExit(ctx: *Ctx, service: Service, attempts: usize) !bool {
    const pid = service.info.pid.?;
    for (0..attempts) |_| {
        try ctx.io.sleep(.fromMilliseconds(50), .awake);
        std.posix.kill(pid, @fromBackingInt(0)) catch |err| switch (err) {
            error.ProcessNotFound => return true,
            else => return err,
        };
        if (try stat(ctx, service.marker_path) == null and try stat(ctx, service.info.socketPath) == null) return true;
    }
    return false;
}

const Result = union(enum) { action: S, reason: S };

fn apply(ctx: *Ctx, old: Service, fix: bool, force: bool) !Result {
    if (old.info.status == .@"orphan-file") {
        try removeOrphan(ctx, old);
        return .{ .action = if (old.socket == null) "removed stale PID file" else "removed stale socket file" };
    }
    if (fix and old.info.isDefault) return .{ .reason = "default background service" };
    if (!old.verified) return .{ .reason = old.info.detail orelse "unverified socket owner" };
    if (old.info.status == .@"unreachable" and !force) return .{ .reason = "unreachable; use shutdown --force" };
    if (fix and old.info.sessionCount != 0) return .{ .reason = "has sessions or unknown session count" };
    const fresh = try inspect(ctx, old.info.socketPath) orelse return .{ .reason = "service disappeared" };
    if (!fresh.verified or fresh.info.pid != old.info.pid or !sameFile(old.socket, fresh.socket))
        return .{ .reason = "socket owner changed" };
    if (fix and fresh.info.sessionCount != 0) return .{ .reason = "no longer idle" };
    if (!force and fresh.info.status == .@"unreachable") return .{ .reason = "no longer reachable" };
    const pid = fresh.info.pid.?;
    try std.posix.kill(pid, .TERM);
    var killed = false;
    if (!try waitForExit(ctx, fresh, 100)) {
        if (!force) return .{ .reason = "timed out waiting for shutdown" };
        if (try inspect(ctx, fresh.info.socketPath)) |remaining| {
            if (!remaining.verified or remaining.info.pid != pid or !sameFile(fresh.socket, remaining.socket))
                return .{ .reason = "cannot verify the remaining process" };
            try std.posix.kill(pid, .KILL);
            killed = true;
            if (!try waitForExit(ctx, remaining, 40)) return .{ .reason = "could not confirm forced shutdown" };
        }
    }
    try removeOrphan(ctx, fresh);
    return .{ .action = if (killed) "force-stopped background service" else if (fix) "stopped idle background service" else "stopped background service" };
}

fn confirm(ctx: *Ctx) !bool {
    if (!try std.Io.File.stdin().isTty(ctx.io))
        return ctx.fail("Shutdown requires confirmation in an interactive terminal. Use \"pylon-agent shutdown --force\".");
    try ctx.err("Stop all selected background services? Active work will be interrupted. [y/N] ");
    var buf: [128]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(ctx.io, &buf);
    const line = (try reader.interface.takeDelimiter('\n')) orelse return false;
    const answer = std.mem.trim(u8, line, " \t\r");
    return std.ascii.eqlIgnoreCase(answer, "yes") or std.ascii.eqlIgnoreCase(answer, "y");
}

pub fn run(ctx: *Ctx, args: []const S) !u8 {
    const shutdown = eq(args[0], "shutdown");
    var json = false;
    var fix = false;
    var force = false;
    for (args[1..]) |arg| {
        if (eq(arg, "--json")) {
            json = true;
        } else if (eq(arg, "--force") and shutdown) {
            force = true;
        } else if (eq(arg, "--fix") and eq(args[0], "doctor")) {
            fix = true;
        } else return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Unknown option for {s}: {s}", .{ args[0], arg }));
    }
    const services = try discover(ctx);
    if (!fix and !shutdown) return show(ctx, services, json);
    if (shutdown and services.len > 0 and !force and !json and !try confirm(ctx)) {
        try ctx.out("Shutdown cancelled.\n");
        return 0;
    }
    var actions: std.ArrayList(struct { socketPath: S, action: S }) = .empty;
    var reasons: std.ArrayList(struct { socketPath: S, reason: S }) = .empty;
    for (services) |s| {
        const result: Result = if (shutdown and json and !force)
            .{ .reason = "confirmation required; use \"pylon-agent shutdown --force --json\"" }
        else
            apply(ctx, s, fix, force) catch |err| .{ .reason = @errorName(err) };
        switch (result) {
            .action => |action| try actions.append(ctx.allocator, .{ .socketPath = s.info.socketPath, .action = action }),
            .reason => |reason| try reasons.append(ctx.allocator, .{ .socketPath = s.info.socketPath, .reason = reason }),
        }
    }
    if (json) {
        const body = if (fix) try core.stringify(ctx.allocator, .{ .reaped = actions.items, .skipped = reasons.items }) else try core.stringify(ctx.allocator, .{ .stopped = actions.items, .failed = reasons.items });
        try ctx.print("{s}\n", .{body});
    } else {
        if (services.len == 0) try ctx.out("No background services found.\n");
        for (actions.items) |item| try ctx.print("{s}: {s}\n", .{ item.socketPath, item.action });
        for (reasons.items) |item| try ctx.print("{s} {s}: {s}\n", .{ if (fix) "Kept" else "Failed", item.socketPath, item.reason });
    }
    return if (shutdown and reasons.items.len > 0) 1 else 0;
}

test "host status parses ps elapsed time" {
    try std.testing.expectEqual(@as(?u64, 123), uptime("02:03"));
    try std.testing.expectEqual(@as(?u64, 93784), uptime("1-02:03:04"));
    try std.testing.expectEqual(null, uptime("unknown"));
}
