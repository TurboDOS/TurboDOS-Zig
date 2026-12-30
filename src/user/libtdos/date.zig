//! CP/M 1978-epoch date/time conversions, parsing, and DOS timestamp decoding.

const std = @import("std");

pub const Ymd = struct {
    year: u16,
    month: u8,
    day: u8,
};

pub const Hms = struct {
    hour: u8,
    min: u8,
    sec: u8,
};

pub const YmdHms = struct {
    ymd: Ymd,
    hms: Hms,
};

pub const MONTH_NAMES = [_][]const u8{
    "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
};

pub fn monthName(month: u8) []const u8 {
    if (month < 1 or month > 12) return "???";
    return MONTH_NAMES[month - 1];
}

pub fn parseMonthName(s: []const u8) ?u8 {
    if (s.len != 3) return null;
    for (MONTH_NAMES, 1..) |m, idx| {
        if (std.ascii.eqlIgnoreCase(s, m)) return @intCast(idx);
    }
    return null;
}

pub fn isLeapYear(year: u16) bool {
    return (year % 4 == 0) and (year % 100 != 0 or year % 400 == 0);
}

pub fn daysInMonth(year: u16, month: u8) u8 {
    const mdays = [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (month < 1 or month > 12) return 0;
    if (month == 2 and isLeapYear(year)) return 29;
    return mdays[month - 1];
}

/// TurboDOS epoch `1948-01-01` -> CP/M epoch `1978-01-01` offset (`1978 - 1948` = 10958 days).
pub const TDOS_TO_CPM_DAYS: u16 = 0x2ACE;

/// Converts 1-based CP/M days since `1977-12-31` (`1 = 1978-01-01`) to civil `(year, month, day)`.
/// Values `0` and `>= 54579` represent `1948..1977` dates stored in TurboDOS `u16` modular day space.
pub fn cpmDaysToYmd(cpm_days: u16) Ymd {
    const signed_cpm: i64 = if (cpm_days == 0)
        0
    else if (cpm_days >= 54579)
        @as(i64, cpm_days) - 65536
    else
        @as(i64, cpm_days);
    // Unix epoch 1970-01-01 is day 0; 1978-01-01 is Unix day 2922, so unix_days = signed_cpm + 2921.
    const z: i64 = signed_cpm + 2921 + 719468;
    const era: i64 = @divFloor(if (z >= 0) z else z - 146096, 146097);
    const doe: i64 = z - era * 146097;
    const yoe: i64 = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const y: i64 = yoe + era * 400;
    const doy: i64 = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp: i64 = @divFloor(5 * doy + 2, 153);
    const d: i64 = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m: i64 = mp + (if (mp < 10) @as(i64, 3) else @as(i64, -9));
    const yr: i64 = y + @as(i64, if (m <= 2) 1 else 0);
    return .{
        .year = @intCast(yr),
        .month = @intCast(m),
        .day = @intCast(d),
    };
}

/// Converts `(year, month, day)` to 1-based CP/M days (`1 = 1978-01-01`, modular `u16` for `1948..1977`).
/// Supports 2-digit years (`78..99 -> 1978..1999`, `00..77 -> 2000..2077`) and 4-digit years (`1948..2099`).
pub fn ymdToCpmDays(raw_year: u16, month: u8, day: u8) ?u16 {
    const year: u16 = if (raw_year < 100)
        (if (raw_year >= 78) 1900 + raw_year else 2000 + raw_year)
    else
        raw_year;
    if (year < 1948 or year > 2099) return null;
    const max_d = daysInMonth(year, month);
    if (max_d == 0 or day < 1 or day > max_d) return null;

    var tdos_days: u32 = 0;
    var y: u16 = 1948;
    while (y < year) : (y += 1) {
        tdos_days += if (isLeapYear(y)) 366 else 365;
    }
    var m: u8 = 1;
    while (m < month) : (m += 1) {
        tdos_days += daysInMonth(year, m);
    }
    tdos_days += day;
    return @truncate(tdos_days -% TDOS_TO_CPM_DAYS);
}

fn parseYearPart(s: []const u8) ?u16 {
    if (s.len == 2) {
        const yy = std.fmt.parseInt(u16, s, 10) catch return null;
        return if (yy >= 78) 1900 + yy else 2000 + yy;
    }
    if (s.len == 4) {
        const yyyy = std.fmt.parseInt(u16, s, 10) catch return null;
        if (yyyy < 1948 or yyyy > 2099) return null;
        return yyyy;
    }
    return null;
}

/// Parses `dd mmm yy`, `dd mmm yyyy`, `YYYY-MM-DD`, `YYYY/MM/DD`, `MM/DD/YY`, `MM/DD/YYYY`, `MM-DD-YY`, `MM-DD-YYYY`.
pub fn parseDateStr(raw: []const u8) ?Ymd {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return null;

    var year: u16 = undefined;
    var month: u8 = undefined;
    var day: u8 = undefined;

    if (std.mem.indexOfAny(u8, s, "-/")) |_| {
        const sep: u8 = if (std.mem.indexOfScalar(u8, s, '-') != null) '-' else '/';
        if (std.mem.indexOfScalar(u8, s, if (sep == '-') '/' else '-') != null) return null;
        var it = std.mem.splitScalar(u8, s, sep);
        const p1 = it.next() orelse return null;
        const p2 = it.next() orelse return null;
        const p3 = it.next() orelse return null;
        if (it.next() != null) return null;

        if (p1.len == 4) {
            year = parseYearPart(p1) orelse return null;
            if (p2.len == 0 or p2.len > 2 or p3.len == 0 or p3.len > 2) return null;
            month = std.fmt.parseInt(u8, p2, 10) catch return null;
            day = std.fmt.parseInt(u8, p3, 10) catch return null;
        } else {
            if (p1.len == 0 or p1.len > 2 or p2.len == 0 or p2.len > 2) return null;
            month = std.fmt.parseInt(u8, p1, 10) catch return null;
            day = std.fmt.parseInt(u8, p2, 10) catch return null;
            year = parseYearPart(p3) orelse return null;
        }
    } else {
        var it = std.mem.tokenizeAny(u8, s, " \t");
        const p1 = it.next() orelse return null;
        const p2 = it.next() orelse return null;
        const p3 = it.next() orelse return null;
        if (it.next() != null) return null;

        if (p1.len == 0 or p1.len > 2) return null;
        day = std.fmt.parseInt(u8, p1, 10) catch return null;
        month = parseMonthName(p2) orelse return null;
        year = parseYearPart(p3) orelse return null;
    }

    const max_d = daysInMonth(year, month);
    if (max_d == 0 or day < 1 or day > max_d) return null;
    return .{ .year = year, .month = month, .day = day };
}

/// Parses `HH:MM` or `HH:MM:SS` (`00..23`, `00..59`, `00..59`).
pub fn parseTimeStr(s: []const u8) ?Hms {
    var it = std.mem.splitScalar(u8, s, ':');
    const p_h = it.next() orelse return null;
    const p_m = it.next() orelse return null;
    const p_s = it.next();
    if (it.next() != null) return null;

    if (p_h.len == 0 or p_h.len > 2 or p_m.len == 0 or p_m.len > 2) return null;
    const hour = std.fmt.parseInt(u8, p_h, 10) catch return null;
    const min = std.fmt.parseInt(u8, p_m, 10) catch return null;
    var sec: u8 = 0;
    if (p_s) |ps| {
        if (ps.len == 0 or ps.len > 2) return null;
        sec = std.fmt.parseInt(u8, ps, 10) catch return null;
    }
    if (hour >= 24 or min >= 60 or sec >= 60) return null;
    return .{ .hour = hour, .min = min, .sec = sec };
}

pub fn dosDateTimeToYmdHms(fdate: u16, ftime: u16) ?YmdHms {
    const year: u16 = 1980 + ((fdate >> 9) & 0x7F);
    const month: u8 = @intCast((fdate >> 5) & 0x0F);
    const day: u8 = @intCast(fdate & 0x1F);
    const max_d = daysInMonth(year, month);
    if (max_d == 0 or day < 1 or day > max_d) return null;

    const hour: u8 = @intCast((ftime >> 11) & 0x1F);
    const min: u8 = @intCast((ftime >> 5) & 0x3F);
    const sec: u8 = @intCast((ftime & 0x1F) * 2);
    if (hour >= 24 or min >= 60 or sec >= 60) return null;

    return .{
        .ymd = .{ .year = year, .month = month, .day = day },
        .hms = .{ .hour = hour, .min = min, .sec = sec },
    };
}

test "cpmDaysToYmd and ymdToCpmDays round-trip and boundary dates" {
    try std.testing.expectEqual(@as(?u16, 1), ymdToCpmDays(1978, 1, 1));
    try std.testing.expectEqual(@as(?u16, 1), ymdToCpmDays(78, 1, 1));
    try std.testing.expectEqual(@as(?u16, 8095), ymdToCpmDays(2000, 2, 29));
    try std.testing.expectEqual(@as(?u16, 8095), ymdToCpmDays(0, 2, 29));
    try std.testing.expectEqual(@as(?u16, 0), ymdToCpmDays(1977, 12, 31));
    try std.testing.expectEqual(@as(?u16, null), ymdToCpmDays(1947, 12, 31));
    try std.testing.expectEqual(@as(?u16, null), ymdToCpmDays(2100, 1, 1));
    try std.testing.expectEqual(@as(?u16, null), ymdToCpmDays(2025, 2, 29));

    const d1948 = ymdToCpmDays(1948, 1, 1).?;
    try std.testing.expectEqual(Ymd{ .year = 1948, .month = 1, .day = 1 }, cpmDaysToYmd(d1948));
    try std.testing.expectEqual(Ymd{ .year = 1977, .month = 12, .day = 31 }, cpmDaysToYmd(0));
    const d2099 = ymdToCpmDays(2099, 12, 31).?;
    try std.testing.expectEqual(Ymd{ .year = 2099, .month = 12, .day = 31 }, cpmDaysToYmd(d2099));

    const d = cpmDaysToYmd(8095);
    try std.testing.expectEqual(@as(u16, 2000), d.year);
    try std.testing.expectEqual(@as(u8, 2), d.month);
    try std.testing.expectEqual(@as(u8, 29), d.day);

    const d2026 = ymdToCpmDays(2026, 12, 30).?;
    const back = cpmDaysToYmd(d2026);
    try std.testing.expectEqual(@as(u16, 2026), back.year);
    try std.testing.expectEqual(@as(u8, 12), back.month);
    try std.testing.expectEqual(@as(u8, 30), back.day);

    const d2077 = ymdToCpmDays(77, 12, 31).?;
    try std.testing.expectEqual(@as(u16, 2077), cpmDaysToYmd(d2077).year);
}

test "parseDateStr, parseTimeStr, and dosDateTimeToYmdHms" {
    const ug1 = parseDateStr("30 Dec 26").?;
    try std.testing.expectEqual(Ymd{ .year = 2026, .month = 12, .day = 30 }, ug1);

    const ug2 = parseDateStr("7 dec 1948").?;
    try std.testing.expectEqual(Ymd{ .year = 1948, .month = 12, .day = 7 }, ug2);

    const ug3 = parseDateStr("01 Jan 78").?;
    try std.testing.expectEqual(Ymd{ .year = 1978, .month = 1, .day = 1 }, ug3);

    const ug4 = parseDateStr("31 Dec 77").?;
    try std.testing.expectEqual(Ymd{ .year = 2077, .month = 12, .day = 31 }, ug4);

    const a = parseDateStr("2026-12-30").?;
    try std.testing.expectEqual(Ymd{ .year = 2026, .month = 12, .day = 30 }, a);

    const b = parseDateStr("12/30/26").?;
    try std.testing.expectEqual(Ymd{ .year = 2026, .month = 12, .day = 30 }, b);

    const c = parseDateStr("01/05/78").?;
    try std.testing.expectEqual(Ymd{ .year = 1978, .month = 1, .day = 5 }, c);

    try std.testing.expect(parseDateStr("2025-02-29") == null);
    try std.testing.expect(parseDateStr("30 Foo 26") == null);
    try std.testing.expectEqual(Ymd{ .year = 1977, .month = 12, .day = 31 }, parseDateStr("1977-12-31").?);
    try std.testing.expectEqual(Ymd{ .year = 1948, .month = 1, .day = 1 }, parseDateStr("1948-01-01").?);
    try std.testing.expect(parseDateStr("1947-12-31") == null);
    try std.testing.expect(parseDateStr("2100-01-01") == null);
    try std.testing.expect(parseDateStr("13/01/26") == null);

    try std.testing.expectEqualStrings("Dec", monthName(12));
    try std.testing.expectEqualStrings("Jan", monthName(1));

    const t1 = parseTimeStr("14:30:05").?;
    try std.testing.expectEqual(Hms{ .hour = 14, .min = 30, .sec = 5 }, t1);
    const t2 = parseTimeStr("09:05").?;
    try std.testing.expectEqual(Hms{ .hour = 9, .min = 5, .sec = 0 }, t2);
    try std.testing.expect(parseTimeStr("24:00") == null);

    // 2026-12-30 => ((46 << 9) | (12 << 5) | 30) = 0x5D9E; 14:30:10 => ((14 << 11) | (30 << 5) | 5) = 0x73C5
    const dt = dosDateTimeToYmdHms(0x5D9E, 0x73C5).?;
    try std.testing.expectEqual(Ymd{ .year = 2026, .month = 12, .day = 30 }, dt.ymd);
    try std.testing.expectEqual(Hms{ .hour = 14, .min = 30, .sec = 10 }, dt.hms);
}
