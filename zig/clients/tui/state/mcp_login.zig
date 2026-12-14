//! Run the installed CLI's MCP login in its own process group. The CLI owns
//! PKCE, callback handling and grant storage. Never forward raw stderr.
const std = @import("std");
const process = @import("../../../core/process.zig");
const State = @import("state.zig").State;
const j = @import("state_json.zig");
const eq = @import("../../../core/values.zig").eq;
const S = []const u8;
const A = std.mem.Allocator;

pub fn check(s: *State, name: S, url: S) !void {
    const paths = s.paths orelse return error.NoLocalHome;
    const io = s.io orelse return error.NoLocalHome;
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ paths.home, "config.json" }), a, .unlimited);
    const root = try std.json.parseFromSliceLeaky(j.Value, a, config, .{});
    const entry = j.get(j.get(root, "mcpServers"), name);
    if (entry != .object or !eq(j.text(entry, "url"), url) or j.get(entry, "command") != .null or
        (j.get(entry, "enabled") != .null and !j.flag(entry, "enabled"))) return error.RegistrationChanged;
    if (std.mem.indexOfScalar(u8, url, '#') != null) return error.InvalidEndpoint;
    const headers = j.get(entry, "headers");
    if (headers == .object) for (headers.object.keys()) |key| {
        if (std.ascii.eqlIgnoreCase(key, "Authorization")) return error.ConfiguredAuthorization;
    };
}

fn consent(bytes: S) ?S {
    const prefix = "Authorize Pylon in your browser:\n";
    const start = (std.mem.indexOf(u8, bytes, prefix) orelse return null) + prefix.len;
    const tail = bytes[start..];
    const url = tail[0 .. std.mem.indexOfScalar(u8, tail, '\n') orelse return null];
    for (url) |c| if (c <= ' ' or c >= 127 or c == '\\' or c == '#') return null;
    const base = url[0 .. std.mem.indexOfScalar(u8, url, '?') orelse return null];
    @import("../../../core/http_endpoint.zig").validate(base) catch return null;
    return url;
}

pub const Job = struct {
    child: std.process.Child,
    io: std.Io,
    output: std.ArrayList(u8) = .empty,
    link: ?S = null,

    pub fn start(s: *State, name: S, url: S) !Job {
        try check(s, name, url);
        const io = s.io.?;
        const paths = s.paths.?;
        const env = paths.environ_map orelse return error.NoLocalHome;
        var arena = std.heap.ArenaAllocator.init(s.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const cli = env.get("PYLON_CLI_PATH") orelse try std.fs.path.join(a, &.{ try std.process.executableDirPathAlloc(io, a), "pylon-agent" });
        var child_env = try env.clone(a);
        try child_env.put("PYLON_HOME", paths.home);
        return .{ .io = io, .child = try std.process.spawn(io, .{
            .argv = &.{ cli, "mcp", "login", name, "--no-browser" },
            .cwd = .{ .path = s.workspace },
            .environ_map = &child_env,
            .pgid = 0,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .pipe,
        }) };
    }

    pub fn deinit(job: *Job, a: A) void {
        if (job.child.id) |pid| {
            process.killGroup(pid);
            job.child.kill(job.io);
        }
        if (job.link) |url| a.free(url);
        job.output.deinit(a);
    }

    pub fn poll(job: *Job, a: A) !?bool {
        const pipe = job.child.stderr.?;
        var fd = [1]std.posix.pollfd{.{ .fd = pipe.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        var buf: [4096]u8 = undefined;
        while (std.c.poll(&fd, 1, 0) > 0) {
            const n = std.c.read(pipe.handle, &buf, buf.len);
            if (n <= 0) break;
            try job.output.appendSlice(a, buf[0..@intCast(n)]);
            if (job.link == null) {
                if (consent(job.output.items)) |link| job.link = try a.dupe(u8, link);
            }
        }
        const term = process.tryReapExited(&job.child) orelse return null;
        pipe.close(job.io);
        job.child.stderr = null;
        job.child.id = null;
        return term.success();
    }

    pub fn failure(job: *const Job) S {
        const bytes = job.output.items;
        if (std.mem.indexOf(u8, bytes, "Use --client-id") != null) return "OAuth needs a registered client. Use mcp login with --client-id and --port.";
        if (std.mem.indexOf(u8, bytes, "callback timed out") != null) return "OAuth callback timed out.";
        if (std.mem.indexOf(u8, bytes, "declined") != null) return "OAuth authorization declined.";
        if (std.mem.indexOf(u8, bytes, "does not match") != null or std.mem.indexOf(u8, bytes, "issuer mismatch") != null) return "OAuth resource or issuer mismatch.";
        return "OAuth login failed. Check Python 3, server metadata and callback access.";
    }
};

test "MCP login only exposes a complete consent URL from the local CLI" {
    const prefix = "Authorize Pylon in your browser:\n";
    try std.testing.expect(consent(prefix ++ "https://example.org/auth?state=a") == null);
    try std.testing.expect(consent(prefix ++ "http://remote.example/auth?state=b\n") == null);
    try std.testing.expect(consent(prefix ++ "https://example.org/auth?state=\x1b]test\n") == null);
    try std.testing.expectEqualStrings("http://127.0.0.1:3000/auth?state=c", consent(prefix ++ "http://127.0.0.1:3000/auth?state=c\nignored").?);
}
