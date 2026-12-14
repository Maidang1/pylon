//! Five-field UTC cron. Precompute allowed field values, then search calendar days
//! (not individual minutes). Gregorian dates and weekdays repeat every 400 years.
const std = @import("std");
const epoch = std.time.epoch;
const cycle_days = 146097;

const Field = enum {
    minute,
    hour,
    day,
    month,
    weekday,

    fn parseValue(field: Field, text: []const u8) !usize {
        const months = [_][]const u8{ "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec" };
        const weekdays = [_][]const u8{ "sun", "mon", "tue", "wed", "thu", "fri", "sat" };
        if (field == .month) for (months, 1..) |name, i| {
            if (std.ascii.eqlIgnoreCase(name, text)) return i;
        };
        if (field == .weekday) for (weekdays, 0..) |name, i| {
            if (std.ascii.eqlIgnoreCase(name, text)) return i;
        };
        return number(text);
    }

    fn mask(field: Field, spec: []const u8, prime: bool) !u64 {
        const min: usize = if (field == .month or field == .day) 1 else 0;
        const max: usize = switch (field) {
            .minute => 59,
            .hour => 23,
            .day => 31,
            .month => 12,
            .weekday => 7,
        };
        var bits: u64 = 0;
        var list = std.mem.splitScalar(u8, spec, ',');
        while (list.next()) |part| {
            var steps = std.mem.splitScalar(u8, part, '/');
            const range = steps.next().?;
            const step_text = steps.next();
            const step = if (step_text) |n| try number(n) else 1;
            if (step == 0 or (prime and step > max) or steps.next() != null) return error.InvalidCronStep;
            var low = min;
            var high = max;
            if (!std.mem.eql(u8, range, "*")) {
                var ends = std.mem.splitScalar(u8, range, '-');
                low = try field.parseValue(ends.next().?);
                if (ends.next()) |end| {
                    high = try field.parseValue(end);
                    if (field == .weekday and low > high and std.ascii.eqlIgnoreCase(end, "sun")) high = 7;
                } else if (step_text == null or prime) high = low;
                if (ends.next() != null) return error.InvalidCronRange;
            }
            if (low < min or high > max or low > high) return error.InvalidCronRange;
            var n = low;
            while (true) {
                bits |= bit(if (field == .weekday and n == 7) 0 else n);
                if (step > high - n) break;
                n += step;
            }
        }
        return bits;
    }
};

fn number(text: []const u8) !usize {
    if (text.len == 0) return error.InvalidCronField;
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidCronField;
    return std.fmt.parseUnsigned(usize, text, 10) catch error.InvalidCronField;
}

fn bit(n: usize) u64 {
    return @as(u64, 1) << @intCast(n);
}

pub const Cron = struct {
    mins: u64,
    hours: u64,
    days: u64,
    months: u64,
    weekdays: u64,
    either_day: bool,
    prime: bool,

    pub fn parse(expr: []const u8) !Cron {
        return parseWithRules(expr, false);
    }

    /// Prime requires both day fields. Keep persisted /schedule jobs on
    /// their original Unix cron rules, including N/step through field end.
    pub fn parseWithRules(expr: []const u8, prime: bool) !Cron {
        var fields = std.mem.tokenizeAny(u8, expr, " \t\r\n");
        var parts: [5][]const u8 = undefined;
        for (&parts) |*part| part.* = fields.next() orelse return error.ExpectedFiveCronFields;
        if (fields.next() != null) return error.ExpectedFiveCronFields;
        return .{
            .mins = try Field.minute.mask(parts[0], prime),
            .hours = try Field.hour.mask(parts[1], prime),
            .days = try Field.day.mask(parts[2], prime),
            .months = try Field.month.mask(parts[3], prime),
            .weekdays = try Field.weekday.mask(parts[4], prime),
            .either_day = !prime and parts[2][0] != '*' and parts[4][0] != '*',
            .prime = prime,
        };
    }

    /// First matching UTC minute strictly after the supplied Unix timestamp.
    pub fn nextAfter(cron: Cron, ms: i64) !i64 {
        const minute = @divFloor(ms, 60000) + 1;
        const first_day = @divFloor(minute, 1440);
        // Use an equivalent Gregorian year in the range std.time.epoch supports.
        const date = (epoch.EpochDay{ .day = @intCast(@mod(first_day, cycle_days)) }).calculateYearDay();
        var year = date.year;
        var month_day = date.calculateMonthDay();
        for (0..cycle_days + 1) |offset| {
            if (cron.prime and offset > 366) break;
            const day = first_day + @as(i64, @intCast(offset));
            const month = month_day.month.numeric();
            const dom = cron.days & bit(@as(usize, month_day.day_index) + 1) != 0;
            const dow = cron.weekdays & bit(@intCast(@mod(day + 4, 7))) != 0;
            if (cron.months & bit(month) != 0 and (if (cron.either_day) dom or dow else dom and dow)) {
                const from: usize = if (offset == 0) @intCast(@mod(minute, 1440)) else 0;
                for (from / 60..24) |hour| {
                    if (cron.hours & bit(hour) == 0) continue;
                    const min = if (hour == from / 60) from % 60 else 0;
                    const matches = cron.mins & ~(bit(min) - 1);
                    if (matches != 0) {
                        const at_min = day * 1440 + @as(i64, @intCast(hour * 60 + @ctz(matches)));
                        if (cron.prime and at_min > minute + 366 * 1440) return error.NoMatchingCronDate;
                        return std.math.mul(i64, at_min, 60000) catch error.TimestampOutOfRange;
                    }
                }
            }
            if (month_day.day_index + 1 < epoch.getDaysInMonth(year, month_day.month)) {
                month_day.day_index += 1;
            } else {
                month_day.day_index = 0;
                if (month == 12) year += 1;
                month_day.month = if (month == 12) .jan else @fromBackingInt(@intCast(month + 1));
            }
        }
        return error.NoMatchingCronDate;
    }
};

test "UTC cron uses steps, names, Sunday aliases and day-of-month or weekday" {
    // Jan 1, 1970 was a Thursday.
    const every = try Cron.parse("*/15 0-2 * JAN THU");
    try std.testing.expectEqual(@as(i64, 900000), try every.nextAfter(0));
    const either = try Cron.parse("5 0 2 JAN SUN,7");
    try std.testing.expectEqual(@as(i64, 86400000 + 300000), try either.nextAfter(0));
    try std.testing.expectEqual(@as(i64, 3 * 86400000 + 300000), try either.nextAfter(86400000 + 300000));
    const weekend = try Cron.parse("0 0 * * SAT-SUN");
    try std.testing.expectEqual(@as(i64, 2 * 86400000), try weekend.nextAfter(0));
}

test "Prime cron intersects calendar days and limits the horizon without changing saved Unix schedules" {
    const t = std.testing;
    const day = std.time.ms_per_day;
    // Friday the 13th first occurred in February 1970.
    try t.expectEqual(43 * day, try (try Cron.parseWithRules("0 0 13 * 5", true)).nextAfter(0));
    try t.expectEqual(day, try (try Cron.parse("0 0 13 * 5")).nextAfter(0));
    try t.expectEqual(65 * 60_000, try (try Cron.parseWithRules("5/15 * * * *", true)).nextAfter(5 * 60_000));
    try t.expectError(error.NoMatchingCronDate, (try Cron.parseWithRules("0 0 29 2 *", true)).nextAfter(0));
    try t.expectError(error.InvalidCronStep, Cron.parseWithRules("*/60 * * * *", true));
}

test "UTC cron checks calendar dates and rejects impossible schedules" {
    const leap = try Cron.parse("0 0 29 FEB *");
    try std.testing.expectEqual(@as(i64, 68169600000), try leap.nextAfter(0)); // 1972-02-29
    const impossible = try Cron.parse("0 0 31 FEB *");
    try std.testing.expectError(error.NoMatchingCronDate, impossible.nextAfter(0));
    try std.testing.expectError(error.InvalidCronStep, Cron.parse("*/0 * * * *"));
    try std.testing.expectError(error.InvalidCronRange, Cron.parse("60 * * * *"));
    try std.testing.expectError(error.ExpectedFiveCronFields, Cron.parse("0 0 * *"));
}
