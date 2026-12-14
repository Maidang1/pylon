//! The CLI and TUI share heartbeat options. Leave prompt whitespace intact.
const std = @import("std");
const text = @import("../../core/text.zig");
const Delivery = @import("../../core/protocol/commands.zig").HeartbeatDelivery;

pub const usage = "Use /heartbeat [--steer|--follow-up] [--every 5m|@daily|\"MIN HOUR DAY MONTH WEEKDAY\"] [--] <prompt> or /heartbeat pause|resume|stop|clear [id].";
const S = []const u8;
const Spec = struct { interval: S, unit: ?u8, cron: ?S = null, prompt: S, delivery_mode: Delivery };
const same = std.ascii.eqlIgnoreCase;

fn deliveryValue(value: S) ?Delivery {
    if (same(value, "steer")) return .steer;
    if (same(value, "follow-up") or same(value, "follow_up")) return .follow_up;
    return null;
}

pub fn cronAlias(expr: S) ?S {
    for ([_][2]S{
        .{ "@hourly", "0 * * * *" }, .{ "@daily", "0 0 * * *" },
        .{ "@weekly", "0 0 * * 0" }, .{ "@monthly", "0 0 1 * *" },
    }) |alias| if (std.mem.eql(u8, expr, alias[0])) return alias[1];
    return null;
}

pub fn quoted(raw: S) ?struct { value: S, rest: S } {
    if (raw.len == 0 or (raw[0] != '"' and raw[0] != '\'')) return null;
    const end = std.mem.findScalarPos(u8, raw, 1, raw[0]) orelse return null;
    if (end + 1 < raw.len and !std.ascii.isWhitespace(raw[end + 1])) return null;
    return .{ .value = text.trim(raw[1..end]), .rest = text.trim(raw[end + 1 ..]) };
}

pub fn action(raw: []const u8) ?@import("../../core/protocol/commands.zig").HeartbeatAction {
    if (std.mem.eql(u8, raw, "pause")) return .pause;
    if (std.mem.eql(u8, raw, "resume")) return .@"resume";
    if (std.mem.eql(u8, raw, "clear") or std.mem.eql(u8, raw, "stop")) return .stop;
    return null;
}

pub fn mode(token: []const u8) ?Delivery {
    if (std.ascii.startsWithIgnoreCase(token, "--deliver=")) return deliveryValue(token["--deliver=".len..]);
    if (std.mem.startsWith(u8, token, "--")) return deliveryValue(token[2..]);
    return null;
}

pub fn parse(raw: []const u8, comptime words: anytype, comptime spelledUnit: anytype) ?Spec {
    var rest = text.trim(raw);
    // The callers have already handled well-formed management commands.
    // A missing job ID must never create a recurring "pause" prompt.
    const first = words(rest).first;
    for ([_][]const u8{ "pause", "resume", "stop", "clear", "cancel", "remove", "list", "status" }) |op| {
        if (std.mem.eql(u8, first, op)) return null;
    }
    var delivery: ?Delivery = null;
    var interval: ?[]const u8 = null;
    var unit: ?u8 = null;
    while (rest.len != 0) {
        const token = words(rest);
        if (std.mem.eql(u8, token.first, "--")) {
            rest = token.rest;
            break;
        }
        if (mode(token.first)) |value| {
            if (delivery != null) return null;
            delivery = value;
            rest = token.rest;
        } else if (same(token.first, "--deliver")) {
            if (delivery != null) return null;
            const value = words(token.rest);
            delivery = deliveryValue(value.first) orelse return null;
            rest = value.rest;
        } else if (same(token.first, "every") or same(token.first, "each") or same(token.first, "--every") or std.mem.startsWith(u8, token.first, "--every=")) {
            if (interval != null) return null;
            const input = if (std.mem.startsWith(u8, token.first, "--every=")) rest["--every=".len..] else token.rest;
            if (input.len == 0 or std.ascii.isWhitespace(input[0])) return null;
            if (input[0] == '"' or input[0] == '\'') {
                const arg = quoted(input) orelse return null;
                if (arg.value.len == 0) return null;
                interval = arg.value;
                rest = arg.rest;
                continue;
            }
            const arg = words(input);
            interval = arg.first;
            rest = arg.rest;
            if (std.ascii.isDigit(arg.first[arg.first.len - 1])) {
                const next = words(rest);
                unit = spelledUnit(next.first);
                if (unit != null) rest = next.rest;
            }
        } else if (interval == null and std.ascii.isDigit(token.first[0])) {
            interval = token.first;
            rest = token.rest;
        } else {
            if (token.first[0] == '-') return null;
            const last = text.lastToken(rest);
            const prefix = text.trim(rest[0 .. rest.len - last.len]);
            const penultimate = text.lastToken(prefix);
            if (same(penultimate, "--deliver")) {
                if (delivery != null) return null;
                delivery = deliveryValue(last) orelse return null;
                rest = text.trim(prefix[0 .. prefix.len - penultimate.len]);
            } else if (mode(last)) |value| {
                if (delivery != null) return null;
                delivery = value;
                rest = prefix;
            } else if (same(last, "--deliver") or std.ascii.startsWithIgnoreCase(last, "--deliver=")) return null;
            if (mode(text.lastToken(rest)) != null) return null;
            break;
        }
    }
    if (rest.len == 0) return null;
    var period = interval orelse "5m";
    const head = words(period);
    if (same(head.first, "every") or same(head.first, "each")) period = head.rest;
    var cron = cronAlias(period);
    if (cron == null) {
        var fields = std.mem.tokenizeAny(u8, period, " \t\r\n");
        var count: usize = 0;
        while (fields.next() != null) count += 1;
        if (count == 5) {
            cron = period;
        } else {
            var n: usize = 0;
            while (n < period.len and std.ascii.isDigit(period[n])) n += 1;
            if (n == 0) return null;
            if (n < period.len) unit = spelledUnit(text.trim(period[n..])) orelse return null;
            period = period[0..n];
        }
    }
    return .{ .interval = period, .unit = unit, .cron = cron, .prompt = rest, .delivery_mode = delivery orelse .steer };
}
