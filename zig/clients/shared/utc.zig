//! UTC timestamp parsing for A2A filters and the incident timeline.
const std = @import("std");
const eq = @import("client.zig").eq;
const S = []const u8;

fn number(s: S) ?u32 {
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u32, s, 10) catch null;
}

pub fn timestamp(s: S) ?i64 {
    if (s.len < 19 or s[4] != '-' or s[7] != '-' or (s[10] != 'T' and s[10] != ' ') or s[13] != ':' or s[16] != ':') return null;
    const y = number(s[0..4]) orelse return null;
    const m = number(s[5..7]) orelse return null;
    const d = number(s[8..10]) orelse return null;
    const hour = number(s[11..13]) orelse return null;
    const minute = number(s[14..16]) orelse return null;
    const second = number(s[17..19]) orelse return null;
    const epoch = std.time.epoch;
    if (y < 1970 or m < 1 or m > 12 or d == 0 or d > epoch.getDaysInMonth(@intCast(y), @fromBackingInt(@intCast(m))) or hour > 23 or minute > 59 or second > 59) return null;
    var days: i64 = d - 1;
    for (1970..y) |year| days += epoch.getDaysInYear(@intCast(year));
    for (1..m) |month| days += epoch.getDaysInMonth(@intCast(y), @fromBackingInt(@intCast(month)));
    var ms: i64 = 0;
    var rest = s[19..];
    if (std.mem.startsWith(u8, rest, ".")) {
        var n: usize = 1;
        while (n < rest.len and std.ascii.isDigit(rest[n])) : (n += 1) {
            if (n <= 3) ms = ms * 10 + (rest[n] - '0');
        }
        if (n == 1) return null;
        if (n == 2) ms *= 100 else if (n == 3) ms *= 10;
        rest = rest[n..];
    }
    var seconds = days * 86400 + hour * 3600 + minute * 60 + second;
    if (rest.len == 6 and (rest[0] == '-' or rest[0] == '+') and rest[3] == ':') {
        const oh = number(rest[1..3]) orelse return null;
        const om = number(rest[4..6]) orelse return null;
        if (oh > 23 or om > 59) return null;
        const offset: i64 = oh * 3600 + om * 60;
        seconds += if (rest[0] == '-') offset else -offset;
    } else if (rest.len != 0 and !eq(rest, "Z")) return null;
    return seconds * 1000 + ms;
}
