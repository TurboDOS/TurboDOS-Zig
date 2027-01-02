const std = @import("std");
const tdos = @import("libtdos");

fn printDateTime(t: *const tdos.tdos.TdosTime) void {
    const ymd = tdos.date.cpmDaysToYmd(t.days);
    const m_name = tdos.date.monthName(ymd.month);
    const yy: u8 = @intCast(ymd.year % 100);
    tdos.io.writeFmt("Date: {d:0>2} {s} {d:0>2}\r\n", .{ ymd.day, m_name, yy });
    tdos.io.writeFmt("Time: {d:0>2}:{d:0>2}:{d:0>2}\r\n", .{ t.hour, t.min, t.sec });
}

fn interactiveSet(t: *tdos.tdos.TdosTime) bool {
    var line_buf: [130]u8 = undefined;
    if (tdos.io.readPromptLine("Date: ", &line_buf)) |date_str| {
        const ymd = tdos.date.parseDateStr(date_str) orelse {
            tdos.io.screenLine("Invalid date (valid 1948..2099)");
            return false;
        };
        t.days = tdos.date.ymdToCpmDays(ymd.year, ymd.month, ymd.day) orelse {
            tdos.io.screenLine("Invalid date (valid 1948..2099)");
            return false;
        };
    }

    if (tdos.io.readPromptLine("Time: ", &line_buf)) |time_str| {
        const hms = tdos.date.parseTimeStr(time_str) orelse {
            tdos.io.screenLine("Invalid time (use HH:MM[:SS])");
            return false;
        };
        t.hour = hms.hour;
        t.min = hms.min;
        t.sec = hms.sec;
    }
    return true;
}

export fn main() callconv(.c) usize {
    var t: tdos.tdos.TdosTime = .{};
    if (tdos.sys.tGet(&t) != 0) {
        tdos.io.screenLine("Unable to read date/time");
        return 1;
    }

    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);

    const tok1 = tdos.args.nextToken(&rest) orelse {
        printDateTime(&t);
        return 0;
    };

    if (!std.ascii.eqlIgnoreCase(tok1, "SET") or tdos.args.nextToken(&rest) != null) {
        tdos.io.screenLine("Usage: DATE [SET]");
        return 1;
    }

    if (!interactiveSet(&t)) return 1;

    if (tdos.sys.tSet(&t) != 0) {
        tdos.io.screenLine("Unable to set date/time");
        return 1;
    }

    return 0;
}
