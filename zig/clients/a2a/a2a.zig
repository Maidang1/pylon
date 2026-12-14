//! Native A2A 1.0 HTTP client of the local Pylon daemon.
const std = @import("std");
const core = @import("../shared/client.zig");
const config = @import("config.zig");
const http = @import("http.zig");
const Server = @import("server.zig").Server;

var stopping = std.atomic.Value(bool).init(false);

fn stop(_: std.posix.SIG) callconv(.c) void {
    stopping.store(true, .release);
}

pub fn run(ctx: *core.Context, args: []const []const u8) !u8 {
    const options = try config.Options.parse(ctx, args);
    const clients = try config.Clients.load(ctx, options.clients_file);
    const address = try options.address(ctx.io);
    if (!ctx.no_session) return serve(ctx, options, clients, address);

    return @import("../shared/private_daemon.zig").run(ctx, serve, .{ options, clients, address });
}

fn serve(ctx: *core.Context, options: config.Options, clients: config.Clients, address: std.Io.net.IpAddress) !u8 {
    var daemon = try ctx.connect();
    defer daemon.deinit();

    stopping.store(false, .release);
    const action: std.posix.Sigaction = .{ .handler = .{ .handler = stop }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var old_int: std.posix.Sigaction = undefined;
    var old_term: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, &action, &old_int);
    defer std.posix.sigaction(.INT, &old_int, null);
    std.posix.sigaction(.TERM, &action, &old_term);
    defer std.posix.sigaction(.TERM, &old_term, null);

    var listener = try address.listen(ctx.io, .{});
    defer listener.deinit(ctx.io);
    const bound = listener.socket.address;
    const token_file = try clients.publish(ctx, bound);
    defer if (token_file) |path| std.Io.Dir.cwd().deleteFile(ctx.io, path) catch |err| {
        std.log.warn("a2a: cannot remove {s}: {s}", .{ path, @errorName(err) });
    };
    var server = Server{ .ctx = ctx, .table = .{ .io = ctx.io, .max_contexts = options.max_contexts, .run_id = (try core.uuid(ctx))[0..8] } };
    defer server.table.deinit();
    const gate = http.Gate{ .server = &server, .clients = clients, .local = http.loopback(bound), .public_url = options.public_url };
    var requests: std.Io.Group = .init;
    defer requests.cancel(ctx.io);
    defer server.shutdown();

    if (!gate.local) try ctx.err(try std.fmt.allocPrint(ctx.allocator, "Warning: --mode a2a is listening on {f}: bearer tokens do not encrypt traffic. Put TLS in front of it.\n", .{bound}));
    if (token_file) |path| try ctx.err(try std.fmt.allocPrint(ctx.allocator, "a2a: minted a bearer token for this run in {s} (send \"Authorization: Bearer <token>\")\n", .{path}));
    try ctx.err(try std.fmt.allocPrint(ctx.allocator, "a2a: listening on http://{f}\n", .{bound}));
    var fds = [_]std.c.pollfd{
        .{ .fd = listener.socket.handle, .events = std.c.POLL.IN, .revents = 0 },
        .{ .fd = daemon.stream.socket.handle, .events = std.c.POLL.IN, .revents = 0 },
    };
    while (!stopping.load(.acquire)) {
        const ready = try std.posix.poll(&fds, 100);
        if (ready == 0 or stopping.load(.acquire)) continue;
        if (fds[1].revents != 0) {
            var scratch = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer scratch.deinit();
            _ = try daemon.nextAlloc(scratch.allocator(), 0);
        }
        if (fds[0].revents == 0) continue;
        const stream = listener.accept(ctx.io) catch |err| {
            std.log.warn("a2a: accept failed: {s}", .{@errorName(err)});
            try ctx.io.sleep(.fromMilliseconds(100), .awake);
            continue;
        };
        requests.concurrent(ctx.io, http.Gate.handle, .{ &gate, stream }) catch |err| {
            stream.close(ctx.io);
            return err;
        };
    }
    return 0;
}

test {
    _ = config;
    _ = http;
    _ = @import("protocol.zig");
    _ = @import("tasks.zig");
}
