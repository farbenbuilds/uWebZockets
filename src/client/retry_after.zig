//! Shared RFC 9110 Retry-After parser for outbound HTTP services.
const std = @import("std");
const client = @import("types.zig");
const cookie = @import("../http/cookie.zig");

const date_layout: cookie.HttpDateBuffer = "Sun, 00 Jan 0000 00:00:00 GMT".*;

fn days_before_year(year: u64) u64 {
    const years = year - 1;
    return years * 365 + years / 4 - years / 100 + years / 400;
}

fn month_of(value: []const u8) ?std.time.epoch.Month {
    for (std.meta.tags(std.time.epoch.Month)) |month| {
        if (std.ascii.eqlIgnoreCase(value[8..11], @tagName(month))) return month;
    }
    return null;
}

fn imf_date_ms(value: []const u8) ?u64 {
    var canonical: cookie.HttpDateBuffer = undefined;
    if (value.len != canonical.len) return null;
    const parsed = std.fmt.parseUnsigned(u16, value[12..16], 10) catch return null;
    if (parsed < 1900) return null;
    // The formatter starts at 1970. A full Gregorian cycle preserves weekdays.
    const before_epoch = parsed < std.time.epoch.epoch_year;
    const year = if (before_epoch) parsed + 400 else parsed;
    var days = days_before_year(year) - days_before_year(std.time.epoch.epoch_year);
    const target = month_of(value) orelse return null;
    for (std.meta.tags(std.time.epoch.Month)) |month| {
        if (month == target) break;
        days += std.time.epoch.getDaysInMonth(year, month);
    }
    const day = std.fmt.parseUnsigned(u64, value[5..7], 10) catch return null;
    if (day == 0) return null;
    const hour = std.fmt.parseUnsigned(u64, value[17..19], 10) catch return null;
    const minute = std.fmt.parseUnsigned(u64, value[20..22], 10) catch return null;
    const second = std.fmt.parseUnsigned(u64, value[23..25], 10) catch return null;
    const seconds = (days + day - 1) * std.time.epoch.secs_per_day + hour * 3600 + minute * 60 + second;
    // Round-tripping checks the calendar, weekday and exact GMT syntax together.
    const text = cookie.format_http_date(&canonical, @intCast(seconds)) catch return null;
    if (before_epoch) @memcpy(canonical[12..16], value[12..16]);
    if (!std.mem.eql(u8, value, text)) return null;
    return if (before_epoch) 0 else seconds * std.time.ms_per_s;
}

/// Compare month, day and time when the two-digit year lands on the cutoff.
fn later_in_year(date: []const u8, now: []const u8) ?bool {
    const month = month_of(date) orelse return null;
    const current = month_of(now) orelse return null;
    if (month != current) return @backingInt(month) > @backingInt(current);
    const order = std.mem.order(u8, date[5..7], now[5..7]);
    if (order != .eq) return order == .gt;
    return std.mem.order(u8, date[17..25], now[17..25]) == .gt;
}

fn rfc850_date_ms(value: []const u8, unix_ms: u64) ?u64 {
    if (value.len < 30 or value.len > 33) return null;
    const weekday = value[0 .. value.len - 24];
    const names = [_][]const u8{
        "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday",
    };
    for (names) |name| {
        if (std.mem.eql(u8, weekday, name)) break;
    } else return null;
    const tail = value[weekday.len..];
    if (!std.mem.eql(u8, tail[0..2], ", ") or tail[4] != '-' or tail[8] != '-') return null;
    if (!std.ascii.isDigit(tail[9]) or !std.ascii.isDigit(tail[10])) return null;
    var date = date_layout;
    @memcpy(date[0..3], weekday[0..3]);
    @memcpy(date[5..7], tail[2..4]);
    @memcpy(date[8..11], tail[5..8]);
    @memcpy(date[16..], tail[11..]);

    // RFC 9110 section 5.6.7 selects the most recent matching year no more
    // than fifty calendar years ahead, even when that crosses a century.
    var current: cookie.HttpDateBuffer = undefined;
    const now = cookie.format_http_date(&current, @intCast(unix_ms / std.time.ms_per_s)) catch return null;
    const year = std.fmt.parseUnsigned(u16, now[12..16], 10) catch return null;
    const cutoff = year + 50;
    const suffix = std.fmt.parseUnsigned(u16, tail[9..11], 10) catch return null;
    var resolved = cutoff / 100 * 100 + suffix;
    if (resolved > cutoff or (resolved == cutoff and (later_in_year(&date, now) orelse return null))) {
        resolved -= 100;
    }
    _ = std.fmt.bufPrint(date[12..16], "{d:0>4}", .{resolved}) catch return null;
    return imf_date_ms(&date);
}

fn http_date_ms(value: []const u8, unix_ms: u64) ?u64 {
    if (value.len == date_layout.len) return imf_date_ms(value);
    if (value.len != 24) return rfc850_date_ms(value, unix_ms);
    // asctime permits a leading space in place of the first day digit.
    if (value[3] != ' ' or value[7] != ' ' or value[10] != ' ' or value[19] != ' ') return null;
    var date = date_layout;
    @memcpy(date[0..3], value[0..3]);
    @memcpy(date[5..7], value[8..10]);
    if (date[5] == ' ') date[5] = '0';
    @memcpy(date[8..11], value[4..7]);
    @memcpy(date[12..16], value[20..24]);
    @memcpy(date[17..25], value[11..19]);
    return imf_date_ms(&date);
}

/// Convert an absolute date once on receipt. All subsequent waits are monotonic.
pub fn retry_after_ms(headers: []const client.Header, unix_ms: u64) ?u64 {
    for (headers) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "Retry-After")) continue;
        if (header.value.len == 0) return null;
        if (!std.ascii.isDigit(header.value[0])) {
            const target = http_date_ms(header.value, unix_ms) orelse return null;
            return target -| unix_ms;
        }
        var seconds: u64 = 0;
        for (header.value) |digit| {
            if (!std.ascii.isDigit(digit)) return null;
            seconds = seconds *| 10 +| (digit - '0');
        }
        return seconds *| std.time.ms_per_s;
    }
    return null;
}
