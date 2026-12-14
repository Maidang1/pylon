//! Prime passes already-resolved MCP entries. Never expand daemon environment
//! variables, inherit settings-only permissions or publish literal values.
const std = @import("std");
const config = @import("config.zig");
const server = @import("server_entry.zig");
const A = std.mem.Allocator;
const S = []const u8;
const V = std.json.Value;
const invalid = error.InvalidAcpServer;

fn literal(v: V) !S {
    if (v != .string or std.mem.indexOfScalar(u8, v.string, 0) != null) return invalid;
    return v.string;
}

fn pairs(a: A, out: *std.ArrayList(server.KeyVal), value: V, http: bool) !void {
    if (value != .object) return invalid;
    var it = value.object.iterator();
    while (it.next()) |pair| {
        const key = pair.key_ptr.*;
        const val = try literal(pair.value_ptr.*);
        if (key.len == 0 or std.mem.indexOfAny(u8, key, "=\x00") != null) return invalid;
        if (http) {
            for (key) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "!#$%&'*+.^_`|~-", ch) == null) return invalid;
            for (val) |ch| if ((ch < 32 and ch != 9) or ch == 127) return invalid;
            for (out.items) |kv| if (std.ascii.eqlIgnoreCase(kv.key, key)) return invalid;
        }
        try out.ensureUnusedCapacity(a, 1);
        const k = try a.dupe(u8, key);
        errdefer a.free(k);
        out.appendAssumeCapacity(.{ .key = k, .value = try a.dupe(u8, val) });
    }
    std.mem.sort(server.KeyVal, out.items, {}, struct {
        fn less(_: void, x: server.KeyVal, y: server.KeyVal) bool {
            return std.mem.lessThan(u8, x.key, y.key);
        }
    }.less);
}

pub fn parse(a: A, io: std.Io, workspace: S, home: S, spec: V) !server.ServerEntry {
    if (spec != .object) return invalid;
    const obj = spec.object;
    const name = try literal(obj.get("name") orelse return invalid);
    if (!config.isValidServerName(name) or !std.ascii.isAlphanumeric(name[0])) return invalid;
    const kind = try literal(obj.get("type") orelse return invalid);
    const transport = std.meta.stringToEnum(server.TransportKind, kind) orelse return invalid;
    var e: server.ServerEntry = .{ .name = try a.dupe(u8, name), .source = .acp, .transport = transport, .status = .connecting };
    errdefer e.deinit(a);
    switch (transport) {
        .http => {
            const url = try literal(obj.get("url") orelse return invalid);
            try @import("connections.zig").validateUrl(url);
            e.url = try a.dupe(u8, url);
            if (obj.get("headers")) |headers| try pairs(a, &e.headers, headers, true);
        },
        .stdio => {
            const command = try literal(obj.get("command") orelse return invalid);
            const cwd = try literal(obj.get("cwd") orelse return invalid);
            if (command.len == 0 or cwd.len == 0) return invalid;
            e.command = try a.dupe(u8, command);
            e.cwd = try a.dupe(u8, cwd);
            if (obj.get("args")) |args| {
                if (args != .array) return invalid;
                try e.args.ensureTotalCapacity(a, args.array.items.len);
                for (args.array.items) |arg| e.args.appendAssumeCapacity(try a.dupe(u8, try literal(arg)));
            }
            if (obj.get("env")) |env| try pairs(a, &e.env, env, false);
            if (!try config.trustedStdio(a, io, home, workspace, &e)) return error.ServerUntrusted;
        },
    }
    return e;
}
