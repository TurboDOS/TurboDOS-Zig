//! `LOGOFF`: ends the work of the user in this session, as in the User's Guide.

const tdos = @import("libtdos");
const logon = tdos.logon;

export fn main() callconv(.c) usize {
    const number: u8 = @truncate(tdos.sys.fUserNum(0xFF));
    // On a FAT disk nobody can write to the log any more after the log-off.
    const before = logon.logIsOnFat();
    if (!logon.isLoggedOn()) return failed();
    if (before) if (logon.findLog()) |where| note(where, number);
    if (!logon.logOff()) return failed();
    if (!before) note(logon.USER, number);
    return 0;
}

fn failed() usize {
    tdos.io.writeLine("Unable to log off");
    return 1;
}

fn note(where: u8, number: u8) void {
    var now: tdos.sys.TdosTime = .{};
    _ = tdos.sys.tGet(&now);
    _ = logon.append(where, &logon.entry(now, &@splat(' '), number, false, "--------   LOG  OFF   ---------"));
}
