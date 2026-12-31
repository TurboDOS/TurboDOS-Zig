//! Pseudo terminals (`PTYMGR`): functions 245 to 247.
//!
//! A program holds the terminal of a session: it reads what the session prints
//! and types for it. That is what a Telnet or SSH server needs. The functions,
//! the first half of the blocks and the results -1 to -6 are those of TurboDOS 86
//! PC SMP (`PROGRAMMERS_GUIDE_386.md` there), with the number of a session in
//! place of that of an AP.
//!
//! What a session prints is kept by its console (`conmgr`). While somebody holds
//! the terminal, a program in the session waits when its output isn't read. The
//! holder waits with function 265 (`waitmgr`).

const std = @import("std");
const build_options = @import("build_options");
const conmgr = @import("conmgr.zig");
const dspchr = @import("dspchr.zig");
const netreq = @import("netreq.zig");
const session = @import("session.zig");
const waitmgr = @import("waitmgr.zig");

pub const enabled = build_options.has_ptymgr;

pub const Result = enum(i32) {
    ok = 0,
    /// Another program has it, or it is the machine's own console.
    busy = -2,
    not_held = -3,
    bad_parameter = -4,
    /// The session has ended, or there is none with this number.
    ended = -6,
    // -7 means "try again" in PC SMP.
    too_many = -12,
    not_privileged = -13,
    no_memory = -14,

    fn value(self: Result) isize {
        return @backingInt(self);
    }
};

pub const Operation = enum(u32) {
    status = 0,
    claim = 1,
    release = 2,
    // Not in PC SMP:
    /// Starts a session and holds its terminal. Its number is in `number`.
    start = 3,
    /// Tells the session to end. The terminal still has to be released.
    end = 4,
    /// Sets the size of the screen.
    size = 5,
    /// As `claim`, also for a session on the machine's own console, which keeps it.
    share = 6,
    _,
};

/// `start`: begin as `user`, instead of the user of `AUTUSR`.
const SET_USER: u8 = 1;
const PRIVILEGED: u8 = 2;
/// `start`: `LOGON` asks who it is. In the answer: nobody is logged on.
const LOG_ON: u8 = 4;

/// `tdos_con_t`
pub const Control = extern struct {
    op: Operation = .status,
    number: u32 = 0,
    /// The process that holds it, or 0.
    owner: u16 = 0,
    /// 1: the caller holds it.
    ready: u16 = 0,
    /// 1: the session runs.
    up: u16 = 0,
    /// The caller's own session.
    self: u16 = 0,
    // Not in PC SMP:
    user: u8 = 0,
    flags: u8 = 0,
    cols: u16 = 0,
    rows: u16 = 0,
    /// 1: the user wants to disconnect (attention key `D`).
    leave: u8 = 0,
    /// The attention character, or 0 while the session has none.
    attention: u8 = 0,
    /// Whose session it is. The kernel only keeps it, for the next holder.
    name: [8]u8 = @splat(' '),
};

/// `tdos_conio_t`
pub const Transfer = extern struct {
    number: u32 = 0,
    buf: usize = 0,
    len: u32 = 0,
};

comptime {
    if (@sizeOf(Control) != 32) @compileError("Control must be 32 bytes");
    if (@offsetOf(Control, "user") != 16) @compileError("Control.user offset");
    if (@offsetOf(Transfer, "len") != 2 * @sizeOf(usize)) @compileError("Transfer.len offset");
}

fn find(number: u32) ?*session.SessionCtx {
    return session.findById(std.math.cast(u16, number) orelse return null);
}

fn heldByCaller(s: *const session.SessionCtx) bool {
    return s.console.holder != null and s.console.holder == dspchr.currentProcess();
}

/// The session whose terminal the caller holds.
fn held(number: u32) ?*session.SessionCtx {
    const s = find(number) orelse return null;
    return if (heldByCaller(s)) s else null;
}

/// At the end of every program: the sessions that it held go on without it.
pub fn endProgram() void {
    session.forEachHeldBy(dspchr.currentProcess() orelse return, session.release);
}

pub noinline fn call(func: usize, block: usize, mem: anytype) isize {
    const bad = Result.bad_parameter.value();
    if (func == 245) {
        var ctl: Control = undefined;
        if (!mem.copyFromUser(std.mem.asBytes(&ctl), block)) return bad;
        const res = control(&ctl);
        if (res == .bad_parameter) return bad;
        fillStatus(&ctl);
        return if (mem.copyToUser(block, std.mem.asBytes(&ctl))) res.value() else bad;
    }
    var io: Transfer = undefined;
    if (!mem.copyFromUser(std.mem.asBytes(&io), block)) return bad;
    const s = held(io.number) orelse return Result.not_held.value();
    var buf: [256]u8 = undefined;
    var done: usize = 0;
    while (done < io.len) {
        const part = buf[0..@min(buf.len, io.len - done)];
        const n = if (func == 246) blk: {
            const n = conmgr.ptyReadTx(&s.console, part);
            if (!mem.copyToUser(io.buf +% done, part[0..n])) return bad;
            break :blk n;
        } else blk: {
            if (s.exiting) break :blk 0;
            if (!mem.copyFromUser(part, io.buf +% done)) return bad;
            break :blk conmgr.ptyFeedRx(&s.console, part);
        };
        done += n;
        if (n < part.len) break;
    }
    if (done == 0 and (s.ended or (func == 247 and s.exiting))) return Result.ended.value();
    return @intCast(done);
}

fn control(ctl: *Control) Result {
    switch (ctl.op) {
        .status => return if (isNumber(ctl.number)) .ok else .bad_parameter,
        .claim, .start, .share => {
            const me = dspchr.currentProcess() orelse return .bad_parameter;
            if (!netreq.isPrivileged()) return .not_privileged;
            if (ctl.op == .start) return start(ctl, me);
            if (!isNumber(ctl.number) or ctl.number == session.currentId()) return .bad_parameter;
            const s = find(ctl.number) orelse return .ended;
            if (heldByCaller(s)) return .ok;
            if (s.console.holder != null) return .busy;
            if (s.exiting) return .ended;
            return if (conmgr.hold(&s.console, me, ctl.op == .share)) .ok else .busy;
        },
        .release, .end, .size => {
            const s = held(ctl.number) orelse return .not_held;
            switch (ctl.op) {
                .release => session.release(s),
                .end => session.beginEnd(s),
                else => setSize(s, ctl),
            }
            return .ok;
        },
        _ => return .bad_parameter,
    }
}

fn isNumber(n: u32) bool {
    return (n >= 1 and n <= session.MAX_SESSIONS) or
        (n >= session.FIRST_TERMINAL_ID and n < session.FIRST_TERMINAL_ID + session.MAX_TERMINALS);
}

fn start(ctl: *Control, me: *dspchr.Process) Result {
    if (ctl.user > 31 or ctl.flags & ~(SET_USER | PRIVILEGED | LOG_ON) != 0) return .bad_parameter;
    const user: session.Start = if (ctl.flags & LOG_ON != 0)
        .log_on
    else if (ctl.flags & SET_USER == 0)
        .automatic
    else
        .{ .user = .{ .number = ctl.user, .privileged = ctl.flags & PRIVILEGED != 0 } };
    const s = session.spawnTerminal(me, user, ctl.name) catch |err| return switch (err) {
        error.SessionTableFull => .too_many,
        error.OutOfMemory => .no_memory,
    };
    setSize(s, ctl);
    ctl.number = s.id;
    return .ok;
}

fn setSize(s: *session.SessionCtx, ctl: *const Control) void {
    if (s.console.shared) return; // it has the size of its own screen
    if (ctl.cols != 0) s.console.vterm.cols = ctl.cols;
    if (ctl.rows != 0) s.console.vterm.rows = ctl.rows;
}

fn fillStatus(ctl: *Control) void {
    const number = ctl.number;
    ctl.* = .{ .op = ctl.op, .number = number, .self = session.currentId() };
    const s = find(number) orelse return;
    const con = &s.console;
    if (con.holder) |p| ctl.owner = p.id;
    ctl.ready = @intFromBool(heldByCaller(s));
    ctl.up = @intFromBool(!s.exiting);
    ctl.user = s.net_session.user;
    ctl.flags = if (!s.net_session.logged_on) LOG_ON else if (s.net_session.privileged) PRIVILEGED else 0;
    ctl.cols = con.vterm.cols;
    ctl.rows = con.vterm.rows;
    ctl.leave = @intFromBool(con.leave);
    ctl.attention = con.vterm.effectiveAttentionChar() orelse 0;
    ctl.name = s.owner_user_id;
}

// --- For `waitmgr` ---

/// What is ready now, or null when the caller doesn't hold this terminal.
pub fn ready(number: u32) ?u8 {
    const s = held(number) orelse return null;
    const r = conmgr.ptyReady(&s.console);
    var got: u8 = 0;
    if (r.output) got |= waitmgr.READABLE;
    if (r.room and !s.exiting) got |= waitmgr.WRITABLE;
    // First the rest of the output.
    if (s.ended and !r.output) got |= waitmgr.FAILED;
    if (s.console.leave) got |= waitmgr.LEAVE;
    return got;
}

pub fn setWaited(number: u32, on: bool) void {
    const s = held(number) orelse return;
    conmgr.setHolderWaits(&s.console, on);
}
