//! Device/PKCE authorization runs off the terminal event loop. The helper's
//! access and refresh tokens never enter terminal state or an outbound frame.
const std = @import("std");
const auth = @import("../../../core/provider_auth.zig");
const process = @import("../../../core/process.zig");
const S = []const u8;
const eq = std.mem.eql;
const heap = std.heap.smp_allocator;

pub const Job = struct {
    io: std.Io,
    home: S,
    env: ?*const std.process.Environ.Map = null,
    id: S,
    flow: auth.Flow,
    cancel: process.CancelToken = .{},
    mutex: std.Io.Mutex = .init,
    messages: std.ArrayList(u8) = .empty,
    // Only the main thread reads the complete instructions and owns this URL.
    url: ?S = null,
    attachment: usize = 0,
    future: std.Io.Future(anyerror!void) = undefined,
    done: std.atomic.Value(bool) = .init(false),

    fn progress(ptr: ?*anyopaque, data: S) void {
        const job: *Job = @ptrCast(@alignCast(ptr.?));
        job.mutex.lockUncancelable(job.io);
        defer job.mutex.unlock(job.io);
        job.messages.appendSlice(heap, data) catch job.cancel.cancel();
    }

    fn run(job: *Job) anyerror!void {
        defer job.done.store(true, .release);
        var arena = std.heap.ArenaAllocator.init(heap);
        defer arena.deinit();
        const store = auth.Store{ .a = arena.allocator(), .io = job.io, .home = job.home, .env = job.env, .progress = .{ .ctx = job, .write = progress, .cancel = &job.cancel } };
        if (job.flow == .refresh) {
            _ = try store.refresh(job.id, false);
        } else try store.login(job.id, job.flow, null);
    }

    fn destroy(job: *Job) void {
        if (job.url) |url| heap.free(url);
        job.messages.deinit(heap);
        heap.free(job.id);
        heap.destroy(job);
    }

    pub fn stop(job: *Job) void {
        job.cancel.cancel();
        job.future.await(job.io) catch {};
        job.destroy();
    }
};

// The OAuth helper writes exactly "Open URL" (PKCE) or "Open URL and
// enter code CODE" (device) to stderr. Never copy a code or a whole line.
fn loginUrl(line: S) ?S {
    if (!std.mem.startsWith(u8, line, "Open ")) return null;
    var words = std.mem.tokenizeAny(u8, line[5..], " \r\t");
    const url = words.next() orelse return null;
    if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://")) return null;
    return url;
}

pub fn handleKey(s: anytype, k: @import("../keybindings.zig").Key, empty: bool) !bool {
    const job = s.auth_job orelse return false;
    const url = job.url orelse return false;
    if (job.attachment != s.attachment_generation or job.cancel.isCancelled() or job.done.load(.acquire)) return false;
    if (empty and s.keybindings.matches(.selectCancel, k)) {
        job.cancel.cancel();
        return true;
    }
    if (!s.keybindings.matches(.copyLoginUrl, k) or (k.plain() and !empty)) return false;
    s.clipboard = try s.str(url);
    return true;
}

pub fn poll(s: anytype) !bool {
    const job = s.auth_job orelse return false;
    var dirty = false;
    {
        job.mutex.lockUncancelable(job.io);
        defer job.mutex.unlock(job.io);
        if (std.mem.lastIndexOfScalar(u8, job.messages.items, '\n')) |end| {
            const message = job.messages.items[0..end];
            try s.notice(message);
            var lines = std.mem.splitScalar(u8, message, '\n');
            while (lines.next()) |line| {
                const url = loginUrl(line) orelse continue;
                if (job.url) |previous| heap.free(previous);
                job.url = null;
                job.url = try heap.dupe(u8, url);
                job.attachment = s.attachment_generation;
                const keys = try s.keybindings.label(s.a(), .copyLoginUrl);
                if (!eq(u8, keys, "—")) try s.noticeFmt("{s} copy login URL · /login cancel to stop", .{keys});
            }
            const rest = job.messages.items[end + 1 ..];
            std.mem.copyForwards(u8, job.messages.items[0..rest.len], rest);
            job.messages.items.len = rest.len;
            dirty = true;
        }
    }
    if (!job.done.load(.acquire)) return dirty;
    s.auth_job = null;
    defer job.destroy();
    job.future.await(job.io) catch |err| {
        if (job.cancel.isCancelled()) {
            try s.notice("Provider login cancelled.");
        } else if (err == error.OAuthNotConfigured) {
            try s.notice("No OAuth client configured. Set providers.json, use /config or pipe a key to pylon-agent login ID --api-key-stdin.");
        } else try s.noticeFmt("Provider authentication failed ({s}).", .{@errorName(err)});
        return true;
    };
    if (s.connection == .connected) try s.request("config.get", .{});
    try s.noticeFmt("Provider {s} {s}.", .{ job.id, if (job.flow == .refresh) "refreshed" else "saved and selected" });
    return true;
}

fn storeFor(s: anytype, a: std.mem.Allocator) ?auth.Store {
    const paths = s.paths orelse return null;
    return .{ .a = a, .io = s.io orelse return null, .home = paths.home, .env = paths.environ_map };
}

pub fn rows(s: anytype, a: std.mem.Allocator) ![]const auth.Row {
    const store = storeFor(s, a) orelse return &.{};
    return store.rows();
}

pub fn selected(s: anytype, a: std.mem.Allocator) !?S {
    const store = storeFor(s, a) orelse return null;
    return (try store.state()).selected;
}

pub fn command(s: anytype, cmd: S, args: S) !void {
    return execute(s, cmd, args) catch |err| s.noticeFmt("Provider authentication failed ({s}).", .{@errorName(err)});
}

fn execute(s: anytype, cmd: S, args: S) !void {
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const logout = eq(u8, cmd, "logout");
    const provider = eq(u8, cmd, "provider");
    const plain = std.meta.stringToEnum(auth.Protocol, args) != null;
    const store = storeFor(s, arena.allocator()) orelse {
        if (logout and args.len == 0) return s.saveConfig(.{ .api_key = "" });
        if (provider and plain) return s.saveConfig(.{ .provider = args });
        return s.notice("Provider management needs a local Pylon home.");
    };
    if (eq(u8, args, "cancel") and !logout and !provider) {
        if (s.auth_job) |job| {
            job.cancel.cancel();
            return;
        }
        return s.notice("No provider login is running.");
    }
    if (eq(u8, args, "list") or eq(u8, args, "status")) {
        var any = false;
        for (try store.rows()) |row| {
            if (logout and row.source != .stored) continue;
            try s.noticeFmt("{s}{s} · {s} · {s} {s}{s}{s}", .{ if (row.selected) "* " else "", row.id, @tagName(row.status), @tagName(row.source), row.type orelse "", if (row.device) " · device" else "", if (row.oauth) " · oauth" else "" });
            any = true;
        }
        if (!any) try s.notice("No stored provider credentials.");
        return;
    }
    if (s.auth_job != null) return s.notice("A provider login is running. Use /login cancel first.");
    const data = try store.state();
    if (logout) {
        if (args.len == 0 and data.selected == null) return s.saveConfig(.{ .api_key = "" });
        const id = try store.logout(if (args.len == 0) null else args);
        if (s.connection == .connected) try s.request("config.get", .{});
        return s.noticeFmt("Removed local credential for {s}.", .{id});
    }
    if (provider) {
        if (s.launch_options) |opts| {
            if (opts.provider != null or opts.model != null or opts.api_key != null or opts.thinking != null or opts.service_tier != null) {
                if (!plain and !data.credentials.map.contains(args)) return error.NoStoredCredential;
                return s.saveModel(.{ .provider = args });
            }
        }
        if (plain and !data.credentials.map.contains(args)) {
            if (data.selected != null) try store.select("config");
            return s.saveConfig(.{ .provider = args });
        }
        try store.select(args);
        if (s.connection == .connected) try s.request("config.get", .{});
        return s.noticeFmt("Selected provider {s}.", .{args});
    }
    var words = std.mem.tokenizeAny(u8, args, " \t");
    const first = words.next() orelse return;
    const second = words.next();
    const refresh = eq(u8, first, "refresh");
    const id = if (refresh) second orelse data.selected orelse return error.NoStoredCredential else first;
    const flow: auth.Flow = if (refresh) .refresh else if (second) |option|
        (if (eq(u8, option, "device")) .device else if (eq(u8, option, "oauth")) .oauth else return error.InvalidLoginFlow)
    else
        .auto;
    if (words.next() != null or !auth.validId(id)) return s.notice("Usage: /login ID [device|oauth] or /login refresh [ID]");
    const job = try heap.create(Job);
    errdefer heap.destroy(job);
    job.* = .{ .io = store.io, .home = store.home, .env = store.env, .id = try heap.dupe(u8, id), .flow = flow };
    errdefer heap.free(job.id);
    try s.noticeFmt("Starting provider authentication for {s}. Use /login cancel to stop.", .{id});
    job.future = try store.io.concurrent(Job.run, .{job});
    s.auth_job = job;
}

test "copy only the active device or PKCE verification URL" {
    try std.testing.expectEqualStrings("https://login.example/device?code=short", loginUrl("Open https://login.example/device?code=short and enter code SECRET").?);
    try std.testing.expectEqualStrings("http://127.0.0.1:9999/auth?state=a&next=b", loginUrl("Open http://127.0.0.1:9999/auth?state=a&next=b").?);
    try std.testing.expect(loginUrl("Provider error: https://unexpected.test") == null);
    try std.testing.expect(loginUrl("Open file:///etc/passwd") == null);
}
