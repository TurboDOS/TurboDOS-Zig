//! T-function 14 (function 266), the files of the LOGON command, and the log of
//! who was here, `SYSLOG.SYS`.

const std = @import("std");
const date = @import("date.zig");
const sys = @import("sys.zig");
const fs_cap = @import("fs_cap.zig");
const users = @import("users.zig");

/// The library for these files. On a FAT disk, which has only user 0, they are there.
pub const USER = 31;
const DRIVE_A = 0;

pub fn isLoggedOn() bool {
    var info: sys.TdosNodeInfo = .{};
    return sys.tdosNodeInfo(&info) == 0 and info.logged_on != 0;
}

/// Logs a user on. False: somebody is, or this program has just logged off.
pub fn logOn(user: users.User) bool {
    const number: u16 = @as(u16, user.number) | (if (user.privileged) @as(u16, 0x80) else 0);
    const drive: u16 = if (user.drive) |d| d else 0xFF;
    return sys.ecall(266, drive << 8 | number, @intFromPtr(&user.name), 0) == 0;
}

/// Logs the user off. After that, nothing more of the command line runs.
pub fn logOff() bool {
    return sys.ecall(266, 0xFFFF, 0, 0) == 0;
}

fn fcbOf(name11: *const [11]u8) [36]u8 {
    var fcb: [36]u8 = @splat(0);
    fcb[0] = DRIVE_A + 1;
    fcb[1..12].* = name11.*;
    return fcb;
}

/// Opens an existing file. Returns its length in bytes, or null.
fn open(fcb: *[36]u8, read_only: bool) ?u32 {
    const clean = fcb.*;
    fcb[32] = @intFromBool(read_only);
    if (sys.tdosOpenLen(fcb) == 0) {
        const len = std.mem.readInt(u32, fcb[32..36], .little);
        fcb[32..36].* = @splat(0);
        return len;
    }
    // The server of this drive knows only whole records.
    fcb.* = clean;
    if (read_only) fcb[6] |= 0x80;
    if (sys.fOpen(fcb) > 3) return null;
    if (sys.fSize(fcb) == 0xFF) {
        _ = sys.fClose(fcb);
        return null;
    }
    const records = std.mem.readInt(u24, fcb[33..36], .little);
    fcb[32..36].* = @splat(0);
    return @as(u32, records) * 128;
}

/// Reads `USERID.SYS`. For the program that the system runs while nobody is logged
/// on, and other privileged ones. Null: it isn't there, can't be read or is too long.
pub fn readUsers(buf: []u8) ?[]const u8 {
    return readFile(findFile(USERS) orelse return null, USERS, buf);
}

pub const USERS = "USERID  SYS";

/// Reads a file of the library `number`. The name is as in an FCB. Null: it isn't
/// there, can't be read or is too long.
pub fn readFile(number: u8, name11: *const [11]u8, buf: []u8) ?[]const u8 {
    const before: u8 = @truncate(sys.fUserNum(0xFF));
    defer _ = sys.fUserNum(before);
    if (sys.fUserNum(number) != number) return null;
    var fcb = fcbOf(name11);
    const len = open(&fcb, true) orelse return null;
    defer _ = sys.fClose(&fcb);
    if (len > buf.len) return null;
    var at: usize = 0;
    while (at < len) {
        var record: [128]u8 = undefined;
        defer std.crypto.secureZero(u8, &record);
        _ = sys.fDmaOff(&record);
        if (sys.fReadSeq(&fcb) != 0) return null;
        const n = @min(record.len, len - at);
        @memcpy(buf[at..][0..n], record[0..n]);
        at += n;
    }
    const end = std.mem.indexOfScalar(u8, buf[0..len], 0x1A) orelse len;
    return buf[0..end];
}

/// Where one of these files is: `USER` or 0. Null: there is none. A file that can't be
/// opened now counts too: another one in library 0 must not take its place.
pub fn findFile(name11: *const [11]u8) ?u8 {
    for ([_]u8{ USER, 0 }) |number| if (fileExists(number, name11)) return number;
    return null;
}

pub fn fileExists(number: u8, name11: *const [11]u8) bool {
    const before: u8 = @truncate(sys.fUserNum(0xFF));
    defer _ = sys.fUserNum(before);
    if (sys.fUserNum(number) != number) return false;
    var entries: [128]u8 = undefined;
    _ = sys.fDmaOff(&entries);
    var fcb = fcbOf(name11);
    return sys.fSearchFirst(&fcb) <= 3;
}

/// Makes a new file `name11` in the library `number`. It is written under the name
/// `temp11` first, so it is there completely or not at all. False: that has failed, or
/// there is such a file, which stays as it is. If the machine stops meanwhile, `temp11`
/// stays there with what it has, until the next call.
pub fn createFile(number: u8, name11: *const [11]u8, temp11: *const [11]u8, data: []const u8) bool {
    const before: u8 = @truncate(sys.fUserNum(0xFF));
    defer _ = sys.fUserNum(before);
    if (sys.fUserNum(number) != number) return false;
    var old = fcbOf(temp11);
    _ = sys.fDelete(&old);
    var fcb = fcbOf(temp11);
    const exact = sys.tdosMakeLen(&fcb) == 0;
    if (!exact) {
        fcb = fcbOf(temp11);
        if (sys.fMake(&fcb) > 3) return false;
    }
    fcb[32..36].* = @splat(0);
    var good = true;
    var rest = data;
    while (good and rest.len > 0) {
        var record: [128]u8 = @splat(0x1A);
        defer std.crypto.secureZero(u8, &record);
        const n = @min(record.len, rest.len);
        @memcpy(record[0..n], rest[0..n]);
        rest = rest[n..];
        _ = sys.fDmaOff(&record);
        good = sys.fWriteSeq(&fcb) == 0;
    }
    if (exact and good) {
        std.mem.writeInt(u32, fcb[32..36], @intCast(data.len), .little);
        _ = sys.tdosSetLen(&fcb); // else the filling ends the text
    }
    if (sys.fClose(&fcb) > 3) good = false;
    if (good) {
        var both = fcbOf(temp11);
        both[16] = DRIVE_A + 1;
        both[17..28].* = name11.*;
        good = sys.fRename(&both) <= 3;
    }
    if (!good) {
        old = fcbOf(temp11);
        _ = sys.fDelete(&old);
    }
    return good;
}

/// Where the log is: `USER` or 0. Null: there is none, and none is wanted.
pub fn findLog() ?u8 {
    return findFile("SYSLOG  SYS");
}

pub fn logIsOnFat() bool {
    return fs_cap.probeDrive(DRIVE_A).kind == .fat;
}

pub const ENTRY_LEN = 64;
pub const ACTIVITY_LEN = 31;

/// A line of the log, exactly as LOGON.CMD and LOGOFF.CMD write it.
pub fn entry(t: sys.TdosTime, name: *const [8]u8, number: u8, on: bool, activity: []const u8) [ENTRY_LEN]u8 {
    var out: [ENTRY_LEN]u8 = @splat(' ');
    const ymd = date.cpmDaysToYmd(t.days);
    _ = std.fmt.bufPrint(&out, "{d:0>2} {s} {d:0>2}{d:0>2}:{d:0>2}:{d:0>2}{s}{d:0>2} {s}", .{
        ymd.day, date.monthName(ymd.month), ymd.year % 100, t.hour, t.min, t.sec, name, number, if (on) "ON " else "OFF",
    }) catch {};
    const n = @min(activity.len, ACTIVITY_LEN);
    @memcpy(out[31..][0..n], activity[0..n]);
    out[62..64].* = "\r\n".*;
    return out;
}

/// Adds a line to the log in the library `number`. Another machine can have it open
/// for a moment.
pub fn append(number: u8, line: *const [ENTRY_LEN]u8) bool {
    const before: u8 = @truncate(sys.fUserNum(0xFF));
    defer _ = sys.fUserNum(before);
    if (sys.fUserNum(number) != number) return false;
    var fcb = fcbOf("SYSLOG  SYS");
    const len = for (0..10) |_| {
        if (open(&fcb, false)) |l| break l;
        fcb = fcbOf("SYSLOG  SYS");
        _ = sys.pDelay(5);
    } else return false;
    defer _ = sys.fClose(&fcb);

    // The end of the text, which can be before the end of the file.
    var buf: [2 * 128]u8 = @splat(0x1A);
    const record: u32 = if (len == 0) 0 else (len - 1) / 128;
    var at: usize = len - record * 128;
    if (at != 0) {
        if (!transfer(&fcb, record, buf[0..128], false)) return false;
        while (at > 0 and (buf[at - 1] == 0x1A or buf[at - 1] == 0)) at -= 1;
        @memset(buf[at..], 0x1A);
    }
    @memcpy(buf[at..][0..ENTRY_LEN], line);
    const end = at + ENTRY_LEN;
    if (!transfer(&fcb, record, buf[0..128], true)) return false;
    if (end > 128 and !transfer(&fcb, record + 1, buf[128..256], true)) return false;
    // Where the length isn't exact, the filling ends the text.
    std.mem.writeInt(u32, fcb[32..36], @intCast(record * 128 + end), .little);
    _ = sys.tdosSetLen(&fcb);
    return true;
}

fn transfer(fcb: *[36]u8, record: u32, buf: *[128]u8, write: bool) bool {
    std.mem.writeInt(u24, fcb[33..36], @intCast(record), .little);
    _ = sys.fDmaOff(buf);
    return (if (write) sys.fWriteRand(fcb) else sys.fReadRand(fcb)) == 0;
}

test "a line of the log looks like that of LOGON.CMD" {
    const t: sys.TdosTime = .{ .days = date.ymdToCpmDays(1984, 4, 15).?, .hour = 14, .min = 25, .sec = 30 };
    try std.testing.expectEqualStrings(
        "15 Apr 8414:25:30BARBARA 05 ON Payroll                        \r\n",
        &entry(t, "BARBARA ", 5, true, "Payroll"),
    );
    try std.testing.expectEqualStrings(
        "15 Apr 8414:25:30        31 OFF--------   LOG  OFF   ---------\r\n",
        &entry(t, "        ", 31, false, "--------   LOG  OFF   ---------"),
    );
}
