//! No built-in destination. User consent is bound to an exact collector
//! endpoint. Project settings and environment opt-outs can only narrow it.
const std = @import("std");
const fs = @import("../fs.zig");
const api = @import("../protocol/reporting.zig");
const Channel = api.Channel;
const S = []const u8;
const A = std.mem.Allocator;
const eq = std.mem.eql;

pub const Context = struct {
    io: std.Io,
    home: S,
    workspace: S,
    env: ?*const std.process.Environ.Map,

    fn variable(c: Context, key: S) ?S {
        return (c.env orelse return null).get(key);
    }

    pub fn path(c: Context, a: A, channel: Channel, name: S) !S {
        return a.print("{s}/{s}.{s}.json", .{ c.home, @tagName(channel), name });
    }

    pub fn read(c: Context, a: A, path_name: S) !?S {
        return std.Io.Dir.cwd().readFileAlloc(c.io, path_name, a, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
    }

    fn config(c: Context, a: A, source: S, channel: Channel) !Config {
        const bytes = try c.read(a, source) orelse return .{};
        const doc = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
        if (doc != .object) return error.InvalidConfig;
        const section = doc.object.get(@tagName(channel)) orelse return .{};
        return std.json.parseFromValueLeaky(Config, a, section, .{ .ignore_unknown_fields = true });
    }

    fn target(c: Context, a: A, channel: Channel) !?S {
        const setting = try c.config(a, try a.print("{s}/config.json", .{c.home}), channel);
        const url = c.variable(if (channel == .telemetry) "PYLON_TELEMETRY_URL" else "PYLON_TRACES_URL") orelse setting.endpoint orelse return null;
        try validate(url);
        return url;
    }

    fn blocked(c: Context, a: A, channel: Channel) !?S {
        for ([_]S{ "DO_NOT_TRACK", "PYLON_OFFLINE", "PI_OFFLINE" }) |key| {
            if (truth(c.variable(key)) == true) return key;
        }
        const disable = if (channel == .telemetry) "PYLON_TELEMETRY" else "PYLON_TRACES";
        if (truth(c.variable(disable)) == false) return disable;
        const global = try c.config(a, try a.print("{s}/config.json", .{c.home}), channel);
        if (global.enabled == false) return "global opt-out";
        const project = try c.config(a, try a.print("{s}/.pylon/settings.json", .{c.workspace}), channel);
        if (project.enabled == false) return "project opt-out";
        return null;
    }

    fn permission(c: Context, a: A, channel: Channel) !?Consent {
        const bytes = try c.read(a, try c.path(a, channel, "consent")) orelse return null;
        return try std.json.parseFromSliceLeaky(Consent, a, bytes, .{});
    }

    pub fn ticket(c: Context, a: A, channel: Channel) !?Ticket {
        const consent = try c.permission(a, channel) orelse return null;
        if (try c.blocked(a, channel) != null) return null;
        const endpoint = try c.target(a, channel) orelse return null;
        if (!eq(u8, consent.endpoint_hash, &digest(endpoint))) return null;
        return .{ .url = endpoint, .nonce = consent.nonce };
    }

    pub fn credential(c: Context, a: A, url: S) !?S {
        const bytes = try c.read(a, try c.path(a, .traces, "credential")) orelse return null;
        const saved = try std.json.parseFromSliceLeaky(Credential, a, bytes, .{});
        if (!eq(u8, saved.endpoint_hash, &digest(url))) return null;
        try validateToken(saved.token);
        return saved.token;
    }

    pub fn control(c: Context, a: A, request: api.Request) !S {
        const channel = request.channel;
        const consent_file = try c.path(a, channel, "consent");
        switch (request.action) {
            .off => {
                std.Io.Dir.cwd().deleteFile(c.io, consent_file) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => return err,
                };
                return a.print("{s} is off. No further uploads will start.", .{label(channel)});
            },
            .on, .login => {
                const url = try c.target(a, channel) orelse return error.CollectorNotConfigured;
                const endpoint_hash = digest(url);
                if (request.action == .login) {
                    if (channel != .traces) return error.InvalidAction;
                    const token = c.variable("PYLON_TRACES_TOKEN") orelse return error.MissingTraceToken;
                    try validateToken(token);
                    const bytes = try std.json.Stringify.valueAlloc(a, Credential{ .endpoint_hash = &endpoint_hash, .token = token }, .{});
                    try fs.atomicWriteFile(a, c.io, try c.path(a, channel, "credential"), bytes, .fromMode(0o600));
                    return "Saved a collector token locally. It has not been verified. Upload settings are unchanged.";
                }
                if (try c.blocked(a, channel) != null) return error.OptedOut;
                var nonce: [16]u8 = undefined;
                c.io.random(&nonce);
                const bytes = try std.json.Stringify.valueAlloc(a, Consent{ .endpoint_hash = &endpoint_hash, .nonce = nonce }, .{});
                try fs.atomicWriteFile(a, c.io, consent_file, bytes, .fromMode(0o600));
            },
            .status => {},
            else => return error.InvalidAction,
        }
        const endpoint = try c.target(a, channel);
        const consent = try c.permission(a, channel);
        const reason: S = if (try c.blocked(a, channel)) |why| why else if (endpoint == null) "no collector configured" else if (consent == null) "no consent" else if (!eq(u8, consent.?.endpoint_hash, &digest(endpoint.?))) "collector changed, enable again" else "";
        const host = if (endpoint) |url| try (try std.Uri.parse(url)).host.?.toRawMaybeAlloc(a) else "none";
        const token: S = if (channel == .traces and endpoint != null and try c.credential(a, endpoint.?) != null) " · saved collector token" else "";
        const detail = if (channel == .telemetry) "Anonymous turn counters only. No prompts, code or identifiers." else "Automatic upload of new turn metadata. Use /traces preview before manual sharing.";
        const last = try c.receipt(a, channel, endpoint);
        return a.print("{s} is {s}{s}. Collector host {s}{s}.\n{s}\n{s}", .{
            label(channel), if (reason.len == 0) "on" else "off", if (reason.len == 0) "" else try a.print(" ({s})", .{reason}),
            host,           token,                                detail,
            last,
        });
    }

    fn receipt(c: Context, a: A, channel: Channel, url: ?S) !S {
        const none = "No delivery recorded for this collector.";
        const endpoint = url orelse return none;
        const bytes = try c.read(a, try c.path(a, channel, "last")) orelse return none;
        const last = std.json.parseFromSliceLeaky(Receipt, a, bytes, .{}) catch return none;
        if (!eq(u8, last.endpoint_hash, &digest(endpoint))) return none;
        return a.print("Last delivery {s} · {s} · Unix time {d}", .{
            if (last.ok) "accepted" else "failed",
            if (last.http_status) |code| try a.print("HTTP {d}", .{code}) else "transport error",
            last.timestamp,
        });
    }
};

const Config = struct { enabled: ?bool = null, endpoint: ?S = null };
const Consent = struct { endpoint_hash: S, nonce: [16]u8 };
const Credential = struct { endpoint_hash: S, token: S };
pub const Ticket = struct { url: S, nonce: [16]u8 };
pub const Receipt = struct { endpoint_hash: S, timestamp: i64, ok: bool, http_status: ?u16 };

pub fn digest(url: S) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(url, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}

fn label(channel: Channel) S {
    return if (channel == .telemetry) "Telemetry" else "Trace sharing";
}

fn truth(value: ?S) ?bool {
    const word = std.mem.trim(u8, value orelse return null, " \t\r\n");
    for ([_]S{ "true", "on", "1", "yes" }) |yes| if (std.ascii.eqlIgnoreCase(word, yes)) return true;
    for ([_]S{ "false", "off", "0", "no" }) |no| if (std.ascii.eqlIgnoreCase(word, no)) return false;
    return null;
}

const http = @import("../http_endpoint.zig");

fn validate(url: S) !void {
    http.validate(url) catch return error.InvalidCollector;
}

fn validateToken(token: S) !void {
    http.validateToken(token) catch return error.InvalidTraceToken;
}

pub fn message(err: anyerror) S {
    return switch (err) {
        error.CollectorNotConfigured => "No collector configured. Set telemetry.endpoint or traces.endpoint in your Pylon home config.json before enabling.",
        error.InvalidCollector => "Invalid collector. Use HTTPS or loopback HTTP without credentials, query or fragment.",
        error.MissingTraceToken, error.InvalidTraceToken => "Set a valid PYLON_TRACES_TOKEN in the process environment. Never paste credentials into a prompt.",
        error.OptedOut => "Sharing is disabled by the environment or settings. Check status.",
        error.Disabled => "Trace sharing is off or the collector changed. Check /traces status and explicitly enable sharing.",
        error.NoTrace => "No eligible recorded model steps to upload.",
        error.TraceTooLarge => "Trace is too large to upload.",
        error.NoSession => "Attach a root session before sharing a trace.",
        error.TemporarySession => "Temporary sessions cannot upload traces.",
        error.InvalidAction => "Unsupported sharing action.",
        else => "Sharing failed. Check local settings, file permissions and collector availability.",
    };
}

test "collector addresses reject credentials, fragments, query strings and cleartext remote hosts" {
    try validate("http://127.0.0.1:3691/metrics");
    try validate("https://collector.example/trace");
    for ([_]S{ "http://collector.example/", "https://secret@collector.example", "https://host/?token=private", "https://host/#key", "http://127.0.0.1.evil/", "http://127.0.0.1:50/\r\nx" }) |url|
        try std.testing.expectError(error.InvalidCollector, validate(url));
}
