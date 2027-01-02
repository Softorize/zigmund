//! IMF-fixdate formatting (RFC 9110 §5.6.7), e.g. `Sun, 06 Nov 1994 08:49:37 GMT`.
const std = @import("std");

const weekday_names = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const month_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// Format `unix_seconds` (clamped to >= 0) as an IMF-fixdate. Caller frees.
pub fn formatAlloc(allocator: std.mem.Allocator, unix_seconds: i64) ![]u8 {
    var buf: [32]u8 = undefined;
    return allocator.dupe(u8, format(&buf, unix_seconds));
}

/// Format into `buf` (29 bytes are always enough).
pub fn format(buf: *[32]u8, unix_seconds: i64) []const u8 {
    // Clamp to 9999-12-31T23:59:59Z: std's calendar math is not meant for
    // far-future values and IMF-fixdate has a 4-digit year.
    const secs: u64 = if (unix_seconds <= 0) 0 else @intCast(@min(unix_seconds, 253_402_300_799));
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = secs };
    const epoch_day = epoch_seconds.getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    const weekday_index: usize = @intCast((epoch_day.day + 4) % 7);
    const month_index: usize = @backingInt(month_day.month) - 1;

    return std.fmt.bufPrint(buf, "{s}, {d:0>2} {s} {d:0>4} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{
        weekday_names[weekday_index],
        month_day.day_index + 1,
        month_names[month_index],
        year_day.year,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    }) catch unreachable;
}

test "formats IMF-fixdate" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("Sun, 06 Nov 1994 08:49:37 GMT", format(&buf, 784111777));
    try std.testing.expectEqualStrings("Thu, 01 Jan 1970 00:00:00 GMT", format(&buf, -5));
    try std.testing.expectEqualStrings("Fri, 31 Dec 9999 23:59:59 GMT", format(&buf, std.math.maxInt(i64)));
}
