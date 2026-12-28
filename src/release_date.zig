const std = @import("std");
const epoch = std.time.epoch;
const testing = std.testing;

/// Returns the date of the first `-YYYYMMDD` part of `version` as MM/DD/YYYY.
/// Returns null when there is no such part or the date does not exist.
pub fn fromVersion(version: []const u8, out: *[10]u8) ?[]const u8 {
    var start: usize = 0;
    while (std.mem.indexOfScalarPos(u8, version, start, '-')) |dash| {
        start = dash + 1;
        const end = start + 8;
        if (end > version.len) return null;
        if (end < version.len and version[end] != '-') continue;
        const digits = version[start..end];
        for (digits) |c| {
            if (!std.ascii.isDigit(c)) break;
        } else {
            const year = std.fmt.parseInt(u16, digits[0..4], 10) catch return null;
            const month_number = std.fmt.parseInt(u4, digits[4..6], 10) catch return null;
            const day = std.fmt.parseInt(u5, digits[6..8], 10) catch return null;
            if (month_number < 1 or month_number > 12) return null;
            const month: epoch.Month = @fromBackingInt(@intCast(month_number));
            if (day < 1 or day > epoch.getDaysInMonth(year, month)) return null;
            return format(month, day, year, out);
        }
    }
    return null;
}

/// Returns the date of `day` days after 1970-01-01 as MM/DD/YYYY.
pub fn fromEpochDay(day: u64, out: *[10]u8) []const u8 {
    const year_day = (epoch.EpochDay{ .day = @intCast(day) }).calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return format(month_day.month, @as(u5, month_day.day_index) + 1, year_day.year, out);
}

fn format(month: epoch.Month, day: u5, year: u16, out: *[10]u8) []const u8 {
    return std.fmt.bufPrint(out, "{d:0>2}/{d:0>2}/{d:0>4}", .{ month.numeric(), day, year }) catch unreachable;
}

test "the flakever version gives its date" {
    var buf: [10]u8 = undefined;
    try testing.expectEqualStrings("12/28/2026", fromVersion("0.1.0-unstable-20261228-0361ed6", &buf).?);
    try testing.expectEqualStrings("12/28/2026", fromVersion("0.1.0-unstable-20261228", &buf).?);
}

test "a version with no date gives null" {
    var buf: [10]u8 = undefined;
    try testing.expectEqual(@as(?[]const u8, null), fromVersion("0.1.0-rc1", &buf));
    try testing.expectEqual(@as(?[]const u8, null), fromVersion("0.1.0", &buf));
}

test "a date that is not real gives null" {
    var buf: [10]u8 = undefined;
    try testing.expectEqual(@as(?[]const u8, null), fromVersion("0.1.0-unstable-20261328-abc", &buf));
    try testing.expectEqual(@as(?[]const u8, null), fromVersion("0.1.0-unstable-20260230-abc", &buf));
}

test "an epoch day gives the calendar date" {
    var buf: [10]u8 = undefined;
    try testing.expectEqualStrings("01/01/1970", fromEpochDay(0, &buf));
    try testing.expectEqualStrings("12/28/2026", fromEpochDay(20815, &buf));
}
