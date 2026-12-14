//! The kernel supplies an operation and its arguments, never the destination,
//! credentials or executable. Snapshot user settings before requesting approval.
const std = @import("std");
const Session = @import("../session/session.zig").Session;
const process = @import("../../core/process.zig");
const http = @import("../../core/http_endpoint.zig");
const Outcome = @import("tools.zig").Outcome;
const A = std.mem.Allocator;
const S = []const u8;
const eq = std.mem.eql;

pub fn handles(tool: S) bool {
    for ([_]S{ "websearch", "artifact.publish", "artifact.list", "artifact.whoami", "artifact.delete" }) |name|
        if (eq(u8, name, tool)) return true;
    return false;
}

const Config = struct {
    endpoint: S = "",
    provider: enum { serper, eco } = .serper,
    api_key: ?S = null,
    token: ?S = null,
    namespace: ?S = null,
    timeout: u8 = 45,
    num_results: u8 = 5,
    max_mb: u8 = 100,
};

fn config(s: *Session, a: A, section: S) !Config {
    const path = try a.print("{s}/config.json", .{s.rt.paths.home_dir});
    const bytes = std.Io.Dir.cwd().readFileAlloc(s.rt.io, path, a, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
    if (root != .object) return error.InvalidConfig;
    const value = root.object.get(section) orelse return .{};
    return std.json.parseFromValueLeaky(Config, a, value, .{ .ignore_unknown_fields = true });
}

fn fail(s: *Session, message: S) !Outcome {
    return .{ .err = try s.allocator.dupe(u8, message) };
}

pub fn run(s: *Session, token: *process.CancelToken, tool: S, args: std.json.ObjectMap) !Outcome {
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const search = eq(u8, tool, "websearch");
    const section: S = if (search) "websearch" else "artifact";
    for ([_]S{ "PYLON_OFFLINE", "PI_OFFLINE" }) |key| {
        const flag = s.rt.getEnv(key) orelse continue;
        for ([_]S{ "1", "on", "yes", "true" }) |value| if (std.ascii.eqlIgnoreCase(flag, value))
            return fail(s, "External services are disabled by offline mode.");
    }
    const cfg = config(s, a, section) catch return fail(s, "Invalid service settings in PYLON_HOME/config.json. Check the provider and options.");
    if (cfg.endpoint.len == 0) return fail(s, if (search)
        "Set websearch.endpoint and websearch.api_key in PYLON_HOME/config.json before searching."
    else
        "Set artifact.endpoint and artifact.token in PYLON_HOME/config.json before using private artifacts.");
    http.validate(cfg.endpoint) catch return fail(s, "Use an HTTPS or loopback HTTP endpoint without credentials, query or fragment.");
    const secret = (if (search) cfg.api_key else cfg.token) orelse return fail(s, if (search)
        "Missing websearch.api_key in PYLON_HOME/config.json."
    else
        "Missing artifact.token in PYLON_HOME/config.json.");
    http.validateToken(secret) catch return fail(s, "Invalid service credential in PYLON_HOME/config.json.");
    const uri = try std.Uri.parse(cfg.endpoint);
    const host = try uri.host.?.toRawMaybeAlloc(a);
    const port = if (uri.port) |p| try a.print(":{d}", .{p}) else "";
    const operation = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = args }, .{});
    const service: S = if (search) @tagName(cfg.provider) else "private static Spaces";
    const description = try a.print("{s} via {s} at {s}://{s}{s} {s}", .{ tool, service, uri.scheme, host, port, operation });
    const prompt = try s.requestApproval(.{
        .kind = tool,
        .effect = .exec,
        .inside = true,
        .escalate = true,
        .cwd = s.workspace.canonical_path,
        .command = description,
        .justification = if (search) "Send this query to the configured search provider." else "Use the configured private artifact service.",
        .token = token,
    });
    if (prompt == .rejected) return .{ .err = prompt.rejected };
    if (token.isCancelled()) return error.Interrupted;

    const helper = try std.fs.path.join(a, &.{ std.fs.path.dirname(s.rt.paths.python_script) orelse ".", "host_services.py" });
    const request = try std.json.Stringify.valueAlloc(a, .{
        .tool = tool,
        .args = std.json.Value{ .object = args },
        .workspace = s.workspace.canonical_path,
        .endpoint = cfg.endpoint,
        .credential = secret,
        .provider = cfg.provider,
        .namespace = cfg.namespace,
        .max_mb = cfg.max_mb,
        .num_results = cfg.num_results,
        .timeout = cfg.timeout,
    }, .{});
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", s.rt.getEnv("PATH") orelse "/usr/bin:/bin");
    const result = process.capture(a, s.rt.io, .{
        .token = token,
        .argv = &.{ "python3", "-I", "-S", helper },
        .stdin_data = request,
        .environ_map = &env,
        .timeout_ms = if (search) 125_000 else 240_000,
        .discard_stderr = true,
        .max_output = 2 * 1024 * 1024,
    }) catch |err| switch (err) {
        error.Timeout => return fail(s, "Service call timed out. Check the remote state before retrying a change."),
        else => return err,
    };
    if (token.isCancelled()) return error.Interrupted;
    if (result.term != .exited or result.term.exited != 0) return fail(s, "The isolated service helper failed. Check the installed Python runtime.");
    const reply = std.json.parseFromSliceLeaky(struct {
        result: ?std.json.Value = null,
        message: ?S = null,
    }, a, result.stdout, .{}) catch return fail(s, "Invalid response from the service helper.");
    if (reply.message) |message| return fail(s, message);
    const value = reply.result orelse return fail(s, "The service helper returned no result.");
    return .{ .ok = try std.json.Stringify.valueAlloc(s.allocator, value, .{}) };
}
