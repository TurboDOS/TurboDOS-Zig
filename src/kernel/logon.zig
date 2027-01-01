//! Who a session belongs to: T-function 14 (Log-On/Log-Off), and what a session
//! does while nobody is logged on.
//!
//! As `FILCOM.A` and `AUTLOG.A` do it, with one difference: nobody sees a prompt
//! before the log-on. The command interpreter runs `LOGON` instead, as the operating
//! system would (user 31 or 0, privileged), so that it can read the file of the users
//! wherever that is. Apart from `COLDSTRT.AUT` (`autlod`), nothing else runs until
//! `LOGON` has called T-function 14.

const std = @import("std");
const cmdint = @import("cmdint.zig");
const domgr = @import("domgr.zig");
const netreq = @import("netreq.zig");
const session = @import("session.zig");
const sysgen_par = @import("sysgen_par.zig");
const vfs = @import("vfs.zig");

/// `LOGUSR`: the library for the log-on.
pub const USER: u8 = 31;
/// `DX` of T-function 14.
const LOG_OFF: u16 = 0xFFFF;
const NO_DRIVE: u8 = 0xFF;

/// T-function 14. `name` is for the log-on, up to 8 characters. False: refused.
pub fn call(dx: u16, name: *const [8]u8) netreq.Error!bool {
    const s = session.current() orelse return false;
    if (s.isService()) return false;
    const log = try netreq.currentSession();
    if (dx == LOG_OFF) {
        if (!log.logged_on) return false;
        log.logged_on = false;
        log.logged_off = true;
        nobody(log);
        s.owner_user_id = @splat(' ');
        // The rest of the command line was for the user who has left.
        domgr.cancelAll();
        cmdint.clearSavedLines();
        // The do-files needed the drives until now.
        vfs.setSessionDrives(log, sysgen_par.readConfig().dskast);
        log.resetTables();
    } else {
        const drive: u8 = @truncate(dx >> 8);
        if (log.logged_on or log.logged_off or (drive > 15 and drive != NO_DRIVE)) return false;
        set(log, .{ .number = @intCast(dx & 0x1F), .privileged = dx & 0x80 != 0 });
        if (drive != NO_DRIVE) log.current_drive = drive;
        s.owner_user_id = name.*;
        s.warm = .on; // this user may have a file of their own
    }
    log.log_count +%= 1;
    return true;
}

fn set(log: *netreq.Session, user: session.StartUser) void {
    log.user = user.number;
    log.privileged = user.privileged;
    log.logged_on = true;
    log.areas |= @as(u32, 1) << @intCast(user.number & 31); // the way back
}

/// The program that has logged the user off still runs, or has just ended.
pub fn hasLoggedOff() bool {
    return (netreq.currentSession() catch return false).logged_off;
}

/// Before every C-function with an FCB. A program that has logged its user off is in
/// the library of `USERID.SYS`, but `LOGOFF` needs only the log there. The functions
/// that read and write are among them: a file server opens a file again by its name.
pub fn mayUseFile(func: u8, fcb: *const [36]u8) bool {
    if (func == 16 or !hasLoggedOff()) return true;
    switch (func) {
        17, 18, 19, 22, 23, 30 => return false,
        else => {},
    }
    for (fcb[1..12], "SYSLOG  SYS") |x, y| {
        if (x & 0x7F != y) return false;
    }
    return true;
}

pub fn nobody(log: *netreq.Session) void {
    log.user = USER;
    log.privileged = false;
    log.current_drive = 0;
}

/// The user a session begins with. Without one, `LOGON` runs.
fn automatic(s: *const session.SessionCtx) ?session.StartUser {
    if (s.isService()) return .{ .number = 0, .privileged = true };
    switch (s.start_user) {
        .automatic => {},
        .log_on => return null,
        .user => |u| return u,
    }
    const autusr = sysgen_par.readConfig().autusr;
    if (autusr == 0xFF) return null;
    return .{ .number = autusr & 0x1F, .privileged = autusr & 0x80 != 0 };
}

/// At the start of a session.
pub fn begin(s: *session.SessionCtx, log: *netreq.Session) void {
    log.logged_on = false;
    log.logged_off = false;
    log.resetTables();
    s.warm = .on;
    if (automatic(s)) |u| set(log, u) else nobody(log);
}

pub const Next = enum {
    /// Somebody is logged on.
    go_on,
    /// `LOGON` is to be run.
    run_logon,
    /// The session is over: the session of a terminal ends with the log-off, or
    /// when nobody has logged on.
    end,
};

/// Before the command interpreter asks for a command. `tried`: `LOGON` has just run.
pub fn next(s: *session.SessionCtx, log: *netreq.Session, tried: bool) Next {
    if (log.logged_on) return .go_on;
    if (s.isTerminal() and (tried or log.logged_off)) return .end;
    begin(s, log);
    return if (log.logged_on) .go_on else .run_logon;
}

test "T-function 14, and what a session does without a user" {
    const t = std.testing;
    session.init();
    defer session.init();
    defer sysgen_par.sys_config.autusr = 0xFF;
    sysgen_par.sys_config.autusr = 0x80;

    const s = try session.create();
    session.setTestCurrent(s);
    defer session.setTestCurrent(null);
    const log = try netreq.currentSession();
    const joe = "JOE     ";
    begin(s, log);
    try t.expect(log.logged_on and log.privileged and log.user == 0);
    try t.expectEqual(Next.go_on, next(s, log, false));
    try t.expect(!try call(0xFF05, joe)); // somebody is logged on

    // With an automatic user, that one is back at once.
    try t.expect(try call(LOG_OFF, joe));
    try t.expect(!log.logged_on and !log.privileged and log.user == USER);
    try t.expect(!try call(LOG_OFF, joe));
    try t.expect(!try call(0xFF05, joe)); // not before the next command
    var fcb: [36]u8 = @splat(0);
    fcb[1..12].* = "SYSLOG  SYS".*;
    try t.expect(mayUseFile(15, &fcb) and mayUseFile(35, &fcb) and mayUseFile(21, &fcb));
    try t.expect(!mayUseFile(19, &fcb) and !mayUseFile(23, &fcb));
    fcb[1..12].* = "USERID  SYS".*;
    try t.expect(!mayUseFile(15, &fcb) and !mayUseFile(20, &fcb) and !mayUseFile(33, &fcb) and mayUseFile(16, &fcb));
    fcb[1..12].* = @splat('?');
    try t.expect(!mayUseFile(15, &fcb) and !mayUseFile(17, &fcb));
    try t.expectEqual(Next.go_on, next(s, log, false));
    try t.expect(log.logged_on and log.user == 0);

    // Without one, `LOGON` runs, again and again.
    sysgen_par.sys_config.autusr = 0xFF;
    try t.expect(try call(LOG_OFF, joe));
    try t.expectEqual(Next.run_logon, next(s, log, false));
    try t.expectEqual(Next.run_logon, next(s, log, true));
    try t.expect(!try call(0x1005, joe)); // no such drive
    try t.expect(try call(0x0105, joe));
    try t.expect(log.logged_on and !log.privileged and log.user == 5 and log.current_drive == 1);
    try t.expectEqualStrings(joe, &s.owner_user_id);
    try t.expectEqual(Next.go_on, next(s, log, true));

    // The session of a terminal ends.
    s.id = session.FIRST_TERMINAL_ID;
    try t.expect(try call(LOG_OFF, joe));
    try t.expectEqual(Next.end, next(s, log, false));
    s.start_user = .log_on;
    sysgen_par.sys_config.autusr = 0x80;
    begin(s, log);
    try t.expectEqual(Next.run_logon, next(s, log, false));
    try t.expectEqual(Next.end, next(s, log, true));
}
