const std = @import("std");
const core = @import("../shared/client.zig");
const S = []const u8;
const eq = core.eq;

fn trim(s: S) S {
    return std.mem.trim(u8, s, " \t\r\n");
}

pub const Options = struct {
    host: S = "127.0.0.1",
    port: u16 = 7800,
    max_contexts: usize = 64,
    public_url: ?S = null,
    clients_file: ?S = null,

    pub fn parse(ctx: *core.Context, args: []const S) !Options {
        var result: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const flag = args[i];
            if (eq(flag, "--resume") or eq(flag, "-r") or eq(flag, "--continue") or eq(flag, "-c") or eq(flag, "--fork") or eq(flag, "--session"))
                return ctx.fail("--mode a2a gives every conversation its own session; --fork, --resume, --session and --continue do not apply");
            if (eq(flag, "--search")) {
                try ctx.env.put("PYLON_WEB_SEARCH", "1");
                continue;
            }
            i += 1;
            if (i >= args.len or std.mem.startsWith(u8, args[i], "--"))
                return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Unknown option or missing argument to {s} in --mode a2a", .{flag}));
            const val = args[i];
            if (eq(flag, "--a2a-host")) {
                result.host = val;
            } else if (eq(flag, "--a2a-port")) {
                result.port = std.fmt.parseInt(u16, val, 10) catch return ctx.fail("--a2a-port must be a port number");
            } else if (eq(flag, "--a2a-max-contexts")) {
                result.max_contexts = std.fmt.parseInt(usize, val, 10) catch 0;
                if (result.max_contexts == 0) return ctx.fail("--a2a-max-contexts must be a positive number");
            } else if (eq(flag, "--a2a-public-url")) {
                const uri = std.Uri.parse(val) catch return ctx.fail("Invalid --a2a-public-url");
                if (uri.host == null or uri.user != null or (!std.ascii.eqlIgnoreCase(uri.scheme, "https") and !std.ascii.eqlIgnoreCase(uri.scheme, "http")))
                    return ctx.fail("--a2a-public-url needs an HTTP(S) URL without credentials");
                result.public_url = val;
            } else if (eq(flag, "--a2a-clients")) {
                result.clients_file = val;
            } else if (eq(flag, "--daemon-socket")) {
                ctx.paths.socket = try core.path(ctx, val);
                try ctx.env.put("PYLON_SOCK", ctx.paths.socket);
            } else if (eq(flag, "--cwd")) {
                const path = try core.path(ctx, val);
                try std.process.setCurrentPath(ctx.io, path);
                ctx.paths.workspace = try std.process.currentPathAlloc(ctx.io, ctx.allocator);
            } else if (eq(flag, "--subagent-effort")) {
                ctx.subagent_effort = std.meta.stringToEnum(core.SubagentEffort, val) orelse return ctx.fail("Invalid --subagent-effort");
            } else return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Unknown --mode a2a option {s}", .{flag}));
        }
        return result;
    }

    pub fn address(self: Options, io: std.Io) !std.Io.net.IpAddress {
        const net = std.Io.net;
        if (std.ascii.eqlIgnoreCase(self.host, "localhost")) return .{ .ip4 = .loopback(self.port) };
        if (net.IpAddress.resolve(io, self.host, self.port)) |ip| return ip else |_| {}
        const name = try net.HostName.init(self.host);
        var buf: [16]net.HostName.LookupResult = undefined;
        var results: std.Io.Queue(net.HostName.LookupResult) = .init(&buf);
        try name.lookup(io, &results, .{ .port = self.port });
        while (results.getOne(io)) |item| {
            if (item == .address) return item.address;
        } else |err| if (err != error.Closed) return err;
        return error.NoAddressReturned;
    }
};

pub fn digest(value: S) [32]u8 {
    var bytes: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(value, &bytes, .{});
    return bytes;
}

pub const Clients = struct {
    by_digest: std.AutoHashMapUnmanaged([32]u8, S) = .empty,
    minted: ?S = null,

    fn add(self: *Clients, ctx: *core.Context, client: S, token: S) !void {
        if (trim(token).len == 0) return ctx.fail("An A2A client has an empty token");
        const entry = try self.by_digest.getOrPut(ctx.allocator, digest(trim(token)));
        if (entry.found_existing) return ctx.fail("Two A2A clients share a token");
        entry.value_ptr.* = client;
    }

    pub fn load(ctx: *core.Context, file: ?S) !Clients {
        var clients: Clients = .{};
        // Paths.spawnChild passes this map to pylond and its kernel.
        const local = trim(ctx.env.get("PYLON_A2A_TOKEN") orelse "");
        const prime = trim(ctx.env.get("PRIME_AGENT_A2A_TOKEN") orelse "");
        defer _ = ctx.env.swapRemove("PYLON_A2A_TOKEN");
        defer _ = ctx.env.swapRemove("PRIME_AGENT_A2A_TOKEN");
        if (local.len > 0 and prime.len > 0) return ctx.fail("Set only one of PYLON_A2A_TOKEN and PRIME_AGENT_A2A_TOKEN");
        const configured = if (local.len > 0) local else prime;
        if (file) |path| {
            if (configured.len > 0) return ctx.fail("--a2a-clients conflicts with PYLON_A2A_TOKEN or PRIME_AGENT_A2A_TOKEN");
            const raw = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.allocator, .unlimited) catch |err|
                return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "reading --a2a-clients {s}: {s}", .{ path, @errorName(err) }));
            const invalid = "--a2a-clients must be a JSON object of client name to token";
            const map = std.json.parseFromSliceLeaky(core.Value, ctx.allocator, raw, .{}) catch return ctx.fail(invalid);
            if (map != .object) return ctx.fail(invalid);
            if (map.object.count() == 0) return ctx.fail("No A2A clients are configured");
            var iter = map.object.iterator();
            while (iter.next()) |pair| {
                if (pair.value_ptr.* != .string) return ctx.fail(invalid);
                try clients.add(ctx, pair.key_ptr.*, pair.value_ptr.string);
            }
        } else {
            if (configured.len == 0) {
                var random: [32]u8 = undefined;
                try ctx.io.randomSecure(&random);
                clients.minted = try ctx.allocator.dupe(u8, &std.fmt.bytesToHex(random, .lower));
            }
            try clients.add(ctx, "default", clients.minted orelse configured);
        }
        return clients;
    }

    pub fn authenticate(self: *const Clients, header: S) ?S {
        const cut = std.mem.indexOfScalar(u8, header, ' ') orelse return null;
        if (!std.ascii.eqlIgnoreCase(header[0..cut], "bearer")) return null;
        return self.by_digest.get(digest(trim(header[cut + 1 ..])));
    }

    pub fn publish(self: *const Clients, ctx: *core.Context, bound: std.Io.net.IpAddress) !?S {
        const token = self.minted orelse return null;
        const addr = try std.fmt.allocPrint(ctx.allocator, "{f}", .{bound});
        const host = std.mem.trim(u8, addr[0..std.mem.lastIndexOfScalar(u8, addr, ':').?], "[]");
        const suffix = try ctx.allocator.dupe(u8, host);
        for (suffix) |*ch| if (ch.* == '.' or ch.* == ':') {
            ch.* = '-';
        };
        const path = try std.fmt.allocPrint(ctx.allocator, "{s}/a2a-token-{d}-{s}", .{ ctx.paths.home, bound.getPort(), suffix });
        const body = try std.fmt.allocPrint(ctx.allocator, "{s}\n", .{token});
        try @import("../../core/fs.zig").atomicWriteFile(ctx.allocator, ctx.io, path, body, .fromMode(0o600));
        return path;
    }
};
