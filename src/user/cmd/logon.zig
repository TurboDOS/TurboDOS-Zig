//! `LOGON`: asks who the user is and logs them on, as in the User's Guide.
//!
//! The system runs it by itself while nobody is logged on. It differs from
//! LOGON.CMD in three things: a password is not shown, it gives up after some wrong
//! answers, and it doesn't ask for the date, which comes from the file server.

const std = @import("std");
const tdos = @import("libtdos");

const io = tdos.io;
const logon = tdos.logon;
const users = tdos.users;

const MAX_WRONG = 5;
/// After each wrong answer, in ticks of 20 ms.
const PAUSE = 50;

/// Never right.
const TOO_LONG = "?????????";

var file_buf: [16384]u8 = undefined;

export fn main() callconv(.c) usize {
    if (logon.isLoggedOn()) {
        io.writeLine("You are logged on. Use LOGOFF first.");
        return 1;
    }
    io.writeStr("\r\nSystem log on\r\n\r\n");
    var name_buf: [users.MAX_NAME]u8 = undefined;
    var password_buf: [users.MAX_NAME]u8 = undefined;
    var name: []const u8 = "";
    var wrong: usize = 0;
    const user = while (wrong < MAX_WRONG) {
        if (name.len == 0) {
            name = ask("Enter user id: ", &name_buf, true) orelse TOO_LONG;
            if (name.len == 0) continue;
        }
        var password: ?[]const u8 = null;
        var result = check(name, null) orelse return failed();
        if (result == .wrong_password) {
            password = ask("Enter password: ", &password_buf, false) orelse TOO_LONG;
            // Read again, so that a change counts at once.
            result = check(name, password) orelse return failed();
        }
        @memset(&password_buf, 0);
        switch (result) {
            .ok => |u| break u,
            .unknown_user => {
                io.writeStr("Invalid user id\x07\r\n");
                name = "";
            },
            .wrong_password => io.writeStr("Incorrect password\x07\r\n"),
        }
        wrong += 1;
        _ = tdos.sys.pDelay(PAUSE);
    } else return failed();

    const log = logon.findLog();
    if (log) |where| {
        var activity_buf: [logon.ACTIVITY_LEN]u8 = undefined;
        const activity = ask("Enter activity: ", &activity_buf, true) orelse &activity_buf;
        var now: tdos.sys.TdosTime = .{};
        _ = tdos.sys.tGet(&now);
        // Without the line in the log nobody gets in.
        if (!logon.append(where, &logon.entry(now, &user.name, user.number, true, activity))) return failed();
    }
    if (!logon.logOn(user)) return failed();
    if (user.command.len != 0) {
        var line: [128]u8 = @splat(0);
        const n = @min(user.command.len, line.len - 1);
        @memcpy(line[0..n], user.command[0..n]);
        _ = tdos.sys.pCli(line[0..n :0].ptr);
    }
    // The passwords of others.
    @memset(&file_buf, 0);
    return 0;
}

fn check(name: []const u8, password: ?[]const u8) ?users.Result {
    const text = logon.readUsers(&file_buf) orelse return null;
    return users.check(text, name, password);
}

fn failed() usize {
    @memset(&file_buf, 0);
    io.writeLine("Unable to log on");
    return 1;
}

/// A line from the keyboard. Null: too long, or with a control character in it.
fn ask(question: []const u8, buf: []u8, show: bool) ?[]const u8 {
    io.writeStr(question);
    @memset(buf, ' ');
    var len: usize = 0;
    var bad = false;
    while (true) {
        const key = tdos.sys.cRawIo(0xFD);
        switch (key) {
            '\r', '\n' => {
                io.writeStr("\r\n");
                return if (bad or len > buf.len) null else buf[0..len];
            },
            0x03 => {
                io.writeStr("^C\r\n");
                @memset(&file_buf, 0);
                tdos.sys.exit();
            },
            0x08, 0x7F => if (len > 0) {
                len -= 1;
                if (show) io.writeStr("\x08 \x08");
            },
            ' '...'~' => {
                if (len < buf.len) buf[len] = key;
                // Counted, but not kept: too long is wrong, not cut.
                if (len < 255) {
                    len += 1;
                    if (show) io.writeByte(key);
                }
            },
            else => bad = true,
        }
    }
}
