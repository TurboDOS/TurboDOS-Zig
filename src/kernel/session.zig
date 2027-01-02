//! Per-session execution context (`SessionCtx`) and session table.
//!
//! Pure arch- and platform-free kernel module that binds each session's
//! `osntry`, `cmdint`, `domgr`, `conmgr`, `vfs`/`fat_fs`, and `netreq` state
//! into a single `SessionCtx` attached to `dspchr.Process.session_ctx`.

const std = @import("std");
const builtin = @import("builtin");

const build_options = if (builtin.is_test) struct {} else @import("build_options");
const hal = if (builtin.is_test) struct {
    const console_size = .{ .cols = 80, .rows = 24 };
} else @import("hal");
const dspchr = if (builtin.is_test) struct {
    pub const Process = struct {
        id: u8 = 0,
        in_user_mode: bool = false,
    };
    pub fn currentSessionCtx() ?*anyopaque {
        return null;
    }
    pub fn setCurrentSessionCtx(_: ?*anyopaque) void {}
    pub fn setProcessSessionCtx(_: *Process, _: ?*anyopaque) void {}
} else @import("dspchr.zig");
const sysgen_par = @import("sysgen_par.zig");
const osntry = @import("osntry.zig");
const cmdint = @import("cmdint.zig");
const domgr = @import("domgr.zig");
const vterm = @import("vterm.zig");
const conmgr = if (builtin.is_test) struct {} else @import("conmgr.zig");
const cpucon = if (builtin.is_test) struct {
    const enabled = false;
} else @import("cpucon.zig");
const vfs = @import("vfs.zig");
const netreq = @import("netreq.zig");
const conrdr = if (builtin.is_test) struct {
    const State = struct {};
} else @import("conrdr.zig");
const svctab = @import("svctab.zig");
const autlod = @import("autlod.zig");

pub const SessionId = u16;
/// Sessions of users.
pub const MAX_SESSIONS: usize = 4;
/// The session of service `i` (`svcmgr`) has the number `FIRST_SERVICE_ID + i`.
/// It is not a user's session: no list, key or session call reaches it.
const FIRST_SERVICE_ID: SessionId = 101;
/// Sessions of users that `ptymgr` starts for a program, such as a Telnet
/// server. They never have the machine's own console.
pub const MAX_TERMINALS: usize = if (builtin.is_test) 2 else if (build_options.has_ptymgr) 8 else 0;
pub const FIRST_TERMINAL_ID: SessionId = 11;

pub const Error = error{
    SessionTableFull,
};

pub const FLAG_CURRENT: u8 = 0x01;
pub const FLAG_UART_FOCUS: u8 = 0x02;
pub const FLAG_IN_USER_MODE: u8 = 0x04;
pub const FLAG_EXITING: u8 = 0x08;
pub const FLAG_RAW_8BIT: u8 = 0x10;
/// A program holds the session's terminal (`ptymgr`).
pub const FLAG_HELD: u8 = 0x20;
const LIST_LEN: usize = 7;

pub const SessionEntryInfo = extern struct {
    id: u16 align(1) = 0,
    pid: u8 = 0,
    user: u8 = 0,
    drive: u8 = 0,
    flags: u8 = 0,
    transport_kind: u8 = 0,
    atn_char: u8 = 0x13,
    rsvd: [8]u8 = @splat(0),
};

pub const SesCtlList = extern struct {
    count: u8 = 0,
    max_sessions: u8 = MAX_SESSIONS,
    current_id: u16 align(1) = 0,
    uart_id: u16 align(1) = 0,
    /// How many sessions there are. `count` is how many are in this block.
    total: u8 = 0,
    rsvd: u8 = 0,
    entries: [LIST_LEN]SessionEntryInfo = @splat(.{}),
    pad: [128 - 8 - LIST_LEN * @sizeOf(SessionEntryInfo)]u8 = @splat(0),
};

comptime {
    if (@sizeOf(SessionEntryInfo) != 16) @compileError("SessionEntryInfo must be 16 bytes");
    if (@sizeOf(SesCtlList) != 128) @compileError("SesCtlList must be 128 bytes");
}

pub const EndResult = enum {
    ok,
    not_found,
    last_session,
    timeout,
};

pub const ConsoleState = if (builtin.is_test) struct {
    vterm: vterm.VTerm = .{},
} else conmgr.ConsoleState;

const UserFpState = if (builtin.is_test) struct { initialized: bool = false } else hal.UserFpState;

pub const SessionCtx = struct {
    in_use: bool = false,
    id: SessionId = 0,
    /// Unique for each session, unlike `id`, which is used again.
    serial: u32 = 0,
    proc: ?*dspchr.Process = null,
    exiting: bool = false,
    /// It has ended, but the holder of its terminal hasn't released it yet.
    ended: bool = false,
    /// Whose session it is, as the program that started it said (`ptymgr`).
    owner_user_id: [8]u8 = @splat(' '),
    /// Whom it starts with.
    start_user: Start = .automatic,
    os_state: osntry.ProcessState = .{},
    line_state: cmdint.LineState = .{},
    do_mgr: domgr.DoManager = domgr.initKernelManager(),
    console: ConsoleState = .{},
    fs_state: vfs.SessionFsState = .{},
    net_session: netreq.Session = .{},
    fp_state: UserFpState = .{},
    redirect: conrdr.State = .{},
    /// Whether `WARMSTRT.AUT` runs before the next prompt.
    warm: autlod.Warm = .on,
    /// What to run, in the session of a service.
    service: ?*const svctab.Definition = null,
    /// How the last command of a service ended.
    end_reason: svctab.Reason = .none,
    end_code: u16 = 0,

    pub fn isService(self: *const SessionCtx) bool {
        return self.service != null;
    }

    /// Started by `ptymgr`.
    pub fn isTerminal(self: *const SessionCtx) bool {
        return self.id >= FIRST_TERMINAL_ID and !self.isService();
    }
};

pub const StartUser = struct { number: u8, privileged: bool };
pub const Start = union(enum) {
    /// The user of `AUTUSR`, or `log_on` if there is none.
    automatic,
    /// Nobody: `LOGON` asks who it is.
    log_on,
    /// The program that started the session has checked the user.
    user: StartUser,
};

/// First the sessions of users: those of the machine's own console, then those
/// of `ptymgr`. Then one for each service.
var all_sessions: [MAX_SESSIONS + MAX_TERMINALS + svctab.MAX_SERVICES]SessionCtx = undefined;
const sessions = all_sessions[0 .. MAX_SESSIONS + MAX_TERMINALS];
const service_sessions = all_sessions[MAX_SESSIONS + MAX_TERMINALS ..];
var sessions_initialized: bool = false;
var next_serial: u32 = 1;
var test_current: ?*SessionCtx = null;

fn zeroSessionSlot(s: *SessionCtx) void {
    @memset(std.mem.asBytes(s), 0);
    s.proc = null;
    s.exiting = false;
}

fn initSessionSlot(s: *SessionCtx, id: SessionId) void {
    zeroSessionSlot(s);
    s.in_use = true;
    s.id = id;
    s.serial = next_serial;
    next_serial +%= 1;
    s.proc = null;
    s.exiting = false;
    s.owner_user_id = @splat(' ');
    s.start_user = .automatic;
    s.os_state = .{};
    s.do_mgr.ops = domgr.kernelOps();
    s.console.vterm = .{ .session_id = id, .cols = hal.console_size.cols, .rows = hal.console_size.rows };
    s.fs_state.session_id = id;
    s.fs_state.reset();
}

fn isSessionIdInUse(id: SessionId) bool {
    for (sessions) |*s| {
        if (s.in_use and s.id == id) return true;
    }
    return false;
}

/// Returns the lowest free number (`1..MAX_SESSIONS`), so that each session can
/// be reached with one digit after the attention character.
fn allocSessionId() SessionId {
    var candidate: SessionId = 1;
    while (isSessionIdInUse(candidate)) candidate += 1;
    return candidate;
}

fn provideOsState() ?*osntry.ProcessState {
    const s = current() orelse return null;
    return &s.os_state;
}

fn provideConsole() ?*conmgr.ConsoleState {
    const s = current() orelse return null;
    return &s.console;
}

fn provideLineState() ?*cmdint.LineState {
    const s = current() orelse return null;
    return &s.line_state;
}

fn provideDoMgr() ?*domgr.DoManager {
    const s = current() orelse return null;
    return &s.do_mgr;
}

fn provideFsState() ?*vfs.SessionFsState {
    const s = current() orelse return null;
    return &s.fs_state;
}

fn provideNetSession() ?*netreq.Session {
    const s = current() orelse return null;
    return &s.net_session;
}

pub fn init() void {
    @memset(std.mem.asBytes(&all_sessions), 0);
    sessions_initialized = true;
    if (comptime builtin.is_test) {
        test_current = null;
    }
    osntry.setStateProvider(provideOsState);
    if (comptime !builtin.is_test) {
        conmgr.setConsoleProvider(provideConsole);
        conmgr.setExitingProvider(isCurrentExiting);
    }
    cmdint.setLineStateProvider(provideLineState);
    domgr.setManagerProvider(provideDoMgr);
    vfs.setSessionFsProvider(provideFsState);
    vfs.setSessionFsIter(forEachFsState);
    netreq.setSessionProvider(provideNetSession);
}

pub fn create() Error!*SessionCtx {
    if (!sessions_initialized) {
        @memset(std.mem.asBytes(&all_sessions), 0);
        sessions_initialized = true;
    }
    for (sessions[0..MAX_SESSIONS]) |*s| {
        if (!s.in_use) {
            const id = allocSessionId();
            initSessionSlot(s, id);
            if (comptime !builtin.is_test) conmgr.giveScreen(&s.console, @intCast(id - 1));
            return s;
        }
    }
    return error.SessionTableFull;
}

pub fn destroy(sess: *SessionCtx) void {
    if (!sess.in_use or sess.ended) return;

    // Scope all teardown actions (.DO file closes, user switches, local handle
    // cleanup, and remote T-0 FCD_LAST logoff) to `sess` rather than the caller.
    if (comptime builtin.is_test) {
        const prev = test_current;
        const self_destroy = (prev == sess);
        test_current = sess;
        defer test_current = if (self_destroy) null else prev;

        if (sess.console.vterm.transport_kind == .uart) {
            if (findAlternateActiveNonExiting(sess)) |alt| {
                alt.console.vterm.transport_kind = .uart;
            }
        }
        sess.do_mgr.cancelAll();
        vfs.closeSessionHandles(sess.id);
        vfs.unlockSessionDrives(sess.id);
        if (sess.net_session.in_use and sess.net_session.server_count > 0) {
            netreq.resetSessionFor(&sess.net_session) catch {};
        }
        sess.line_state.clear();
        zeroSessionSlot(sess);
        return;
    }

    const prev_ctx = dspchr.currentSessionCtx();
    const self_destroy = (prev_ctx == @as(?*anyopaque, sess));
    if (!self_destroy) {
        dspchr.setCurrentSessionCtx(sess);
    }
    defer dspchr.setCurrentSessionCtx(if (self_destroy) null else prev_ctx);

    if (conmgr.isUartAttached(&sess.console)) {
        if (findAlternateActiveNonExiting(sess)) |alt| {
            conmgr.switchUart(&alt.console, "");
        } else {
            conmgr.detachUart(&sess.console);
        }
    }
    conmgr.emptyScreen(&sess.console);
    sess.do_mgr.cancelAll();
    vfs.closeSessionHandles(sess.id);
    vfs.unlockSessionDrives(sess.id);
    if (sess.net_session.in_use and sess.net_session.server_count > 0) {
        netreq.resetSessionFor(&sess.net_session) catch {};
    }
    sess.line_state.clear();
    if (isHeld(sess)) {
        // The holder still has to read the last output: see `release`.
        sess.proc = null;
        sess.exiting = true;
        sess.ended = true;
        conmgr.wakeHolder(&sess.console);
        return;
    }
    zeroSessionSlot(sess);
}

/// The holder of the terminal gives it back.
pub fn release(sess: *SessionCtx) void {
    if (sess.ended) return zeroSessionSlot(sess);
    conmgr.letGo(&sess.console, if (sess.isTerminal()) .detached else .pty);
}

pub fn attachProcess(sess: *SessionCtx, proc: *dspchr.Process) void {
    sess.proc = proc;
    dspchr.setProcessSessionCtx(proc, sess);
}

pub fn setTestCurrent(sess: ?*SessionCtx) void {
    if (comptime builtin.is_test) {
        test_current = sess;
    }
}

pub fn findById(id: SessionId) ?*SessionCtx {
    for (sessions) |*s| {
        if (s.in_use and s.id == id) return s;
    }
    return null;
}

pub fn isCurrentExiting() bool {
    return if (current()) |s| s.exiting else false;
}

pub fn currentId() SessionId {
    return if (current()) |s| s.id else 0;
}

pub fn activeNonExitingCount() usize {
    var count: usize = 0;
    for (sessions[0..MAX_SESSIONS]) |*s| {
        if (s.in_use and !s.exiting) count += 1;
    }
    return count;
}

fn isHeld(s: *const SessionCtx) bool {
    return if (comptime builtin.is_test) false else conmgr.isHeld(&s.console);
}

fn isHeldAlone(s: *const SessionCtx) bool {
    return if (comptime builtin.is_test) false else conmgr.isHeldAlone(&s.console);
}

/// The session that gets the machine's own console when `exclude` ends. One whose
/// terminal a program holds is the last choice: the program loses it.
fn findAlternateActiveNonExiting(exclude: *const SessionCtx) ?*SessionCtx {
    if (current()) |cur| {
        if (cur != exclude and cur.in_use and !cur.exiting and !cur.isService() and !cur.isTerminal() and !isHeldAlone(cur)) {
            return cur;
        }
    }
    var held: ?*SessionCtx = null;
    for (sessions[0..MAX_SESSIONS]) |*s| {
        if (s == exclude or !s.in_use or s.exiting) continue;
        if (!isHeldAlone(s)) return s;
        if (held == null) held = s;
    }
    if (comptime !builtin.is_test) if (held) |s| release(s);
    return held;
}

/// Lists up to 7 sessions, without the first `skip`.
pub fn fillList(out: *SesCtlList, skip: usize) void {
    out.* = .{};
    const cur = current();
    out.current_id = if (cur) |c| c.id else 0;
    var idx: usize = 0;
    for (sessions) |*s| {
        if (!s.in_use) continue;
        const is_cur = (cur == s);
        const st = if (comptime builtin.is_test)
            s.console.vterm.fillStatus()
        else
            conmgr.getStatusFor(&s.console);
        const has_uart = if (comptime builtin.is_test)
            (s.console.vterm.transport_kind == .uart)
        else
            conmgr.isUartAttached(&s.console);
        if (has_uart) {
            out.uart_id = s.id;
        }
        const in_user = if (s.proc) |p| p.in_user_mode else false;
        var flags: u8 = 0;
        if (is_cur) flags |= FLAG_CURRENT;
        if (has_uart) flags |= FLAG_UART_FOCUS;
        if (in_user) flags |= FLAG_IN_USER_MODE;
        if (s.exiting) flags |= FLAG_EXITING;
        if ((st.effective_mode & 0x02) != 0) flags |= FLAG_RAW_8BIT;
        if (isHeld(s)) flags |= FLAG_HELD;

        out.total += 1;
        if (out.total <= skip or idx == LIST_LEN) continue;
        out.entries[idx] = .{
            .id = s.id,
            .pid = if (s.proc) |p| p.id else s.net_session.pid,
            .user = s.net_session.user,
            .drive = s.net_session.current_drive,
            .flags = flags,
            .transport_kind = st.transport_kind,
            .atn_char = st.atn_char,
        };
        idx += 1;
    }
    out.count = @intCast(idx);
}

pub fn spawn(make_foreground: bool) (Error || error{OutOfMemory})!*SessionCtx {
    if (comptime builtin.is_test) {
        const s = try create();
        if (make_foreground) {
            for (sessions) |*other| {
                if (other.in_use and other != s) {
                    other.console.vterm.transport_kind = .pty;
                }
            }
            s.console.vterm.transport_kind = .uart;
        } else {
            s.console.vterm.transport_kind = .pty;
        }
        return s;
    }

    const cfg = sysgen_par.readConfig();
    const s = try create();
    conmgr.initPty(&s.console, cfg.atnchr);
    if (make_foreground) {
        conmgr.switchUart(&s.console, "");
    }
    var name_buf: [16]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "cmdint{d}", .{s.id}) catch "cmdint";
    const proc = dspchr.createProcess(name, cmdint.shellProc, 0) catch {
        destroy(s);
        return error.OutOfMemory;
    };
    attachProcess(s, proc);
    return s;
}

/// Starts a session whose terminal `holder` holds.
pub fn spawnTerminal(holder: *dspchr.Process, start: Start, name_of_user: [8]u8) (Error || error{OutOfMemory})!*SessionCtx {
    const s, const i = for (sessions[MAX_SESSIONS..], 0..) |*s, i| {
        if (!s.in_use) break .{ s, i };
    } else return error.SessionTableFull;
    initSessionSlot(s, FIRST_TERMINAL_ID + @as(SessionId, @intCast(i)));
    s.start_user = start;
    s.owner_user_id = name_of_user;
    conmgr.initPty(&s.console, sysgen_par.readConfig().atnchr);
    _ = conmgr.hold(&s.console, holder, false);
    var name_buf: [16]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "cmdint{d}", .{s.id}) catch "cmdint";
    const proc = dspchr.createProcess(name, cmdint.shellProc, 0) catch {
        zeroSessionSlot(s);
        return error.OutOfMemory;
    };
    attachProcess(s, proc);
    return s;
}

/// Calls `visit` for each session whose terminal `holder` holds.
pub fn forEachHeldBy(holder: *const dspchr.Process, visit: *const fn (*SessionCtx) void) void {
    for (sessions) |*s| if (s.in_use and s.console.holder == holder) visit(s);
}

/// Ends the session without waiting for it.
pub fn beginEnd(s: *SessionCtx) void {
    if (s.ended) return;
    s.exiting = true;
    interrupt(s);
}

/// A session that a program holds for itself, or that `ptymgr` started, does not get the
/// machine's own console.
fn canHaveUart(s: *const SessionCtx) bool {
    return !s.exiting and !s.isTerminal() and !isHeldAlone(s);
}

pub fn isCurrentTerminal() bool {
    return if (current()) |s| s.isTerminal() else false;
}

/// An unprivileged user can't end a session of another terminal.
pub fn mayEnd(id: SessionId) bool {
    if (netreq.isPrivileged()) return true;
    const cur = current() orelse return false;
    const target = findById(id) orelse return true; // there is nothing to end
    return id == 0 or target == cur or (!cur.isTerminal() and !target.isTerminal());
}

pub fn switchFocus(id: SessionId) bool {
    const s = findById(id) orelse return false;
    if (!canHaveUart(s) or isCurrentTerminal()) return false;
    if (comptime builtin.is_test) {
        for (sessions) |*other| {
            if (other.in_use and other != s) {
                other.console.vterm.transport_kind = .pty;
            }
        }
        s.console.vterm.transport_kind = .uart;
        return true;
    }
    conmgr.switchUart(&s.console, "");
    return true;
}

/// The attention process (`ATTEND`): answers the attention character on every
/// session's console. It is a process of its own so that it also answers while
/// a session's process computes or waits in the kernel, for example for a disk
/// or a server.
pub fn attentionProc(_: usize) callconv(.c) void {
    while (true) {
        conmgr.waitAttention();
        while (conmgr.sessionKey()) |id| {
            const from = for (sessions) |*s| {
                if (s.in_use and conmgr.isUartAttached(&s.console)) break &s.console;
            } else if (cpucon.enabled) cpucon.shown() else null;
            if (from) |con| switchByKey(con, id) else conmgr.dropSessionKey();
        }
        for (sessions) |*s| {
            while (s.in_use and !s.exiting) {
                const key = conmgr.nextAttentionKey(&s.console) orelse break;
                handleSessionKey(s, key);
            }
        }
    }
}

/// Handles an attention key that isn't one of `CONMGR`'s: a digit goes to that
/// session, `L` lists the sessions, and `D` disconnects a terminal that a
/// program holds. Any other key rings the bell, and the
/// request stays open.
fn handleSessionKey(s: *SessionCtx, key: u8) void {
    switch (key) {
        // A PC's keyboard sends 0 for a 2 when Ctrl is still down.
        0 => return switchByKey(&s.console, 2),
        '1'...'9' => return switchByKey(&s.console, key - '0'),
        'D', 'd' => if (conmgr.askToLeave(&s.console)) return,
        'L', 'l' => {
            var buf: [400]u8 = undefined;
            conmgr.showAttentionList(&s.console, formatKeyList(&buf, s));
            return;
        },
        else => {},
    }
    conmgr.writeAttention(&s.console, "\x07");
}

/// A session that can't be reached is told in words, as not every screen has a
/// bell, and the program runs on. So it does after the session's own number.
///
/// The numbers after `MAX_SESSIONS` are the sessions of a second core (`cpucon`).
fn switchByKey(from: *ConsoleState, id: SessionId) void {
    var buf: [40]u8 = undefined;
    if (cpucon.enabled) if (id > MAX_SESSIONS and hal.second_cpu.isAvailable()) return switchToSecondCpu(from, @intCast(id - MAX_SESSIONS));
    const to = findById(id);
    if (to == null or &to.?.console != from) {
        if (to != null and canHaveUart(to.?) and conmgr.canLeaveUart(from)) {
            const banner = std.fmt.bufPrint(&buf, "\r\n[Session {d}]\r\n", .{id}) catch "\r\n";
            return conmgr.switchUart(&to.?.console, banner);
        }
        const why = if (to == null) "No session" else "Can't go to session";
        conmgr.showAttentionList(from, std.fmt.bufPrint(&buf, "\x07\r\n[{s} {d}]", .{ why, id }) catch "\x07");
    }
    endSwitch(from);
}

/// The console stays where it is.
fn endSwitch(from: *ConsoleState) void {
    if (conmgr.sessionKey() != null) conmgr.dropSessionKey();
    conmgr.resumeAfterAttention(from);
}

fn switchToSecondCpu(from: *ConsoleState, n: SessionId) void {
    var buf: [40]u8 = undefined;
    const to = cpucon.find(n);
    if (to == null or to.? != from) {
        if (to != null and conmgr.canLeaveUart(from)) {
            noteLeft(from);
            cpucon.select(n);
            return conmgr.switchUart(to.?, cpucon.banner(&buf, n));
        }
        const why = if (to == null) "No session" else "Can't go to session";
        conmgr.showAttentionList(from, std.fmt.bufPrint(&buf, "\x07\r\n[{s} {d} on CPU 2]", .{ why, n }) catch "\x07");
    }
    endSwitch(from);
}

/// The session that the console was at before it went to the second core.
var left_session: SessionId = 1;

fn noteLeft(from: *const ConsoleState) void {
    for (sessions[0..MAX_SESSIONS]) |*s| if (s.in_use and &s.console == from) {
        left_session = s.id;
    };
}

/// For the command `CPU2`. False: the caller isn't on the machine's own console.
pub fn goToSecondCpu() bool {
    const s = current() orelse return false;
    if (!conmgr.isUartAttached(&s.console)) return false;
    left_session = s.id;
    const n = cpucon.current();
    cpucon.select(n);
    var buf: [40]u8 = undefined;
    conmgr.switchUart(cpucon.find(n) orelse return false, cpucon.banner(&buf, n));
    return true;
}

/// Back from there.
pub fn leaveSecondCpu() void {
    const to = blk: {
        if (findById(left_session)) |s| if (canHaveUart(s)) break :blk s;
        for (sessions[0..MAX_SESSIONS]) |*s| if (s.in_use and canHaveUart(s)) break :blk s;
        return;
    };
    conmgr.switchUart(&to.console, "\r\n[CPU 2 goes on]\r\n");
}

/// The list for `L`, in the order of the numbers. `cur` is marked with `*`.
fn formatKeyList(buf: []u8, cur: *const SessionCtx) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll("\r\n  ID  USR  DRV  STATE\r\n") catch {};
    var id: SessionId = 1;
    while (id < FIRST_TERMINAL_ID + MAX_TERMINALS) : (id += 1) {
        const s = findById(id) orelse continue;
        const in_user = if (s.proc) |p| p.in_user_mode else false;
        const state: []const u8 = if (s.exiting) "EXIT" else if (in_user) "USER" else "CMD";
        w.print("{c} {d:>2}  {d:>3}   {c}:  {s}\r\n", .{
            @as(u8, if (s == cur) '*' else ' '),
            s.id,
            s.net_session.user,
            'A' + (s.net_session.current_drive & 0x0F),
            state,
        }) catch {};
    }
    return w.buffered();
}

pub fn requestEnd(id: SessionId) EndResult {
    const target = if (id == 0)
        (current() orelse return .not_found)
    else
        (findById(id) orelse return .not_found);
    if (target.isService() or target.ended) return .not_found;

    if (!target.exiting and !target.isTerminal() and activeNonExitingCount() <= 1) return .last_session;

    const target_serial = target.serial;
    target.exiting = true;
    if (comptime builtin.is_test) {
        destroy(target);
        return .ok;
    }

    if (conmgr.isUartAttached(&target.console)) {
        if (findAlternateActiveNonExiting(target)) |alt| {
            conmgr.switchUart(&alt.console, "");
        }
    }
    interrupt(target);
    if (target != current()) {
        var waited: usize = 0;
        while (target.in_use and !target.ended and target.serial == target_serial and waited < 250) : (waited += 1) {
            dspchr.delay(1);
        }
        if (target.in_use and !target.ended and target.serial == target_serial) {
            return .timeout;
        }
    }
    return .ok;
}

/// Takes the process of a session that is `exiting` out of its wait.
fn interrupt(target: *SessionCtx) void {
    conmgr.setAbortFor(&target.console);
    if (target.proc) |p| {
        dspchr.wakeDelayed(p);
    }
}

/// Starts the session of service `i`: the command interpreter runs its command
/// and ends. Its output goes to `log`.
pub fn startService(i: usize, def: *const svctab.Definition, log: *svctab.LogRing) error{OutOfMemory}!void {
    const s = &service_sessions[i];
    initSessionSlot(s, FIRST_SERVICE_ID + @as(SessionId, @intCast(i)));
    conmgr.initService(&s.console, log);
    s.service = def;
    var name_buf: [16]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "service{d}", .{i + 1}) catch "service";
    const proc = dspchr.createProcess(name, cmdint.shellProc, 0) catch {
        zeroSessionSlot(s);
        return error.OutOfMemory;
    };
    attachProcess(s, proc);
}

/// Tells the session of service `i` to end, whatever its program does.
pub fn endService(i: usize) void {
    const s = &service_sessions[i];
    if (!s.in_use) return;
    s.exiting = true;
    interrupt(s);
}

pub fn currentServiceIndex() ?usize {
    const s = current() orelse return null;
    return if (s.isService()) s.id - FIRST_SERVICE_ID else null;
}

/// Notes how a command ended, for `svcmgr`.
pub fn noteEnd(reason: svctab.Reason, code: u16) void {
    const s = current() orelse return;
    s.end_reason = reason;
    s.end_code = code;
}

pub fn ptyFeedRx(id: SessionId, bytes: []const u8) ?usize {
    const s = findById(id) orelse return null;
    if (isHeld(s)) return null;
    if (comptime builtin.is_test) return 0;
    return conmgr.ptyFeedRx(&s.console, bytes);
}

pub fn ptyReadTx(id: SessionId, out: []u8) ?usize {
    const s = findById(id) orelse return null;
    if (isHeld(s)) return null;
    if (comptime builtin.is_test) return 0;
    return conmgr.ptyReadTx(&s.console, out);
}

pub fn shutdownAll() void {
    const cur = current();
    for (&all_sessions) |*s| {
        if (!s.in_use or s == cur) continue;
        vfs.closeSessionHandles(s.id);
        if (s.net_session.in_use and s.net_session.server_count > 0) {
            netreq.resetSessionFor(&s.net_session) catch {};
        }
    }
    if (cur) |s| {
        if (s.in_use) {
            vfs.closeSessionHandles(s.id);
            if (s.net_session.in_use and s.net_session.server_count > 0) {
                netreq.resetSessionFor(&s.net_session) catch {};
            }
        }
    }
    vfs.flushAll();
}

pub fn current() ?*SessionCtx {
    if (comptime builtin.is_test) {
        return test_current;
    }
    const ptr = dspchr.currentSessionCtx() orelse return null;
    return @ptrCast(@alignCast(ptr));
}

pub fn currentFpState() ?*UserFpState {
    const s = current() orelse return null;
    return &s.fp_state;
}

pub fn activeCount() usize {
    var count: usize = 0;
    for (sessions) |*s| {
        if (s.in_use) count += 1;
    }
    return count;
}

pub fn forEachFsState(ctx: *anyopaque, visit: vfs.SessionFsVisitor) void {
    for (&all_sessions) |*s| {
        if (s.in_use and !s.ended) {
            if (visit(ctx, &s.fs_state)) break;
        }
    }
}

test "SessionCtx isolation across os_state, line_state, vterm, fs_state, net_session, and destroy" {
    init();
    defer {
        osntry.setStateProvider(null);
        cmdint.setLineStateProvider(null);
        domgr.setManagerProvider(null);
        vfs.setSessionFsProvider(null);
        vfs.setSessionFsIter(null);
        netreq.setSessionProvider(null);
        test_current = null;
    }

    const s1 = try create();
    const s2 = try create();
    try std.testing.expectEqual(@as(SessionId, 1), s1.id);
    try std.testing.expectEqual(@as(SessionId, 2), s2.id);
    try std.testing.expectEqual(@as(usize, 2), activeCount());

    // Mutate Session 1 state through provider-backed modules.
    test_current = s1;
    osntry.dmaBuf()[0] = 0xAA;
    osntry.setReturnCode(0x1234);
    try std.testing.expectEqual(@as(u16, 0), try osntry.pCode(0x5678));
    s1.os_state.string_delim = '#';
    try std.testing.expect(cmdint.sendCommandLine("DIR B:"));
    s1.console.vterm.setSessionMode(.{ .atn_enable = false, .raw_8bit = true });
    s1.console.vterm.setProgramMode(.{ .atn_enable = true, .raw_8bit = false });
    try std.testing.expectEqual(@as(u16, 1), s1.fs_state.session_id);
    const s1_sub = "SUB1";
    @memcpy(s1.fs_state.cwds[1].path[1 .. 1 + s1_sub.len], s1_sub);
    s1.fs_state.cwds[1].len = 1 + s1_sub.len;
    s1.fs_state.cwds[1].cluster = 42;
    try netreq.setUser(3);
    try netreq.setCurrentDrive(2);

    // Switch to Session 2 and verify clean defaults and independent mutations.
    test_current = s2;
    try std.testing.expectEqual(@as(u8, 0), osntry.dmaBuf()[0]);
    try std.testing.expectEqual(@as(u16, 0), osntry.lastReturnCode());
    try std.testing.expectEqual(@as(u8, '$'), s2.os_state.string_delim);
    try std.testing.expect(!cmdint.hasPendingOrSaved());
    try std.testing.expectEqual(@as(u16, 2), s2.console.vterm.session_id);
    try std.testing.expectEqual(@as(u32, 0x09), s2.console.vterm.effectiveMode().toFlags());
    try std.testing.expectEqual(@as(u16, 2), s2.fs_state.session_id);
    try std.testing.expectEqual(@as(u32, 0), s2.fs_state.cwds[1].cluster);
    try std.testing.expectEqual(@as(u8, 0), (try netreq.currentSession()).user);
    try std.testing.expectEqual(@as(u8, 0), (try netreq.currentSession()).current_drive);

    osntry.dmaBuf()[0] = 0xBB;
    osntry.setReturnCode(0xDEAD);
    s2.os_state.string_delim = '@';
    try std.testing.expect(cmdint.sendCommandLine("VER"));
    s2.console.vterm.setSessionMode(.{ .atn_enable = true, .raw_8bit = false, .ff_translate = true });
    s2.fs_state.cwds[1].cluster = 99;
    try netreq.setUser(7);
    try netreq.setCurrentDrive(4);

    // Destroy Session 2 and verify Session 1 remains completely untouched.
    destroy(s2);
    try std.testing.expectEqual(@as(usize, 1), activeCount());
    try std.testing.expect(!s2.in_use);
    try std.testing.expectEqual(@as(SessionId, 0), s2.id);

    // The next session takes the lowest free number again.
    const s2b = try create();
    try std.testing.expectEqual(@as(SessionId, 2), s2b.id);
    const s3 = try create();
    try std.testing.expectEqual(@as(SessionId, 3), s3.id);
    destroy(s2b);
    const s2c = try create();
    try std.testing.expectEqual(@as(SessionId, 2), s2c.id);
    try std.testing.expect(s2c.serial > s3.serial);
    var list_buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "\r\n  ID  USR  DRV  STATE\r\n* " ++ " 1    3   C:  CMD\r\n" ++
            "   2    0   A:  CMD\r\n   3    0   A:  CMD\r\n",
        formatKeyList(&list_buf, s1),
    );
    destroy(s2c);
    destroy(s3);

    test_current = s1;
    try std.testing.expectEqual(@as(u8, 0xAA), osntry.dmaBuf()[0]);
    try std.testing.expectEqual(@as(u16, 0x5678), osntry.lastReturnCode());
    try std.testing.expectEqual(@as(u8, '#'), s1.os_state.string_delim);
    try std.testing.expect(cmdint.hasPendingOrSaved());
    try std.testing.expectEqual(@as(u16, 1), s1.console.vterm.session_id);
    try std.testing.expectEqual(@as(u32, 0x0A), s1.console.vterm.session_mode.toFlags());
    try std.testing.expectEqual(@as(u32, 0x09), s1.console.vterm.program_mode.?.toFlags());
    try std.testing.expectEqual(@as(u32, 42), s1.fs_state.cwds[1].cluster);
    try std.testing.expectEqualStrings("\\SUB1", s1.fs_state.cwds[1].path[0..s1.fs_state.cwds[1].len]);
    try std.testing.expectEqual(@as(u8, 3), (try netreq.currentSession()).user);
    try std.testing.expectEqual(@as(u8, 2), (try netreq.currentSession()).current_drive);

    // Fill remaining slots up to MAX_SESSIONS and verify SessionTableFull.
    const sa = try create();
    const sb = try create();
    const sc = try create();
    try std.testing.expectEqual(@as(usize, MAX_SESSIONS), activeCount());
    try std.testing.expectError(error.SessionTableFull, create());
    destroy(sa);
    destroy(sb);
    destroy(sc);
    destroy(s1);
    try std.testing.expectEqual(@as(usize, 0), activeCount());
}

test "session.destroy(s2) called from s1 closes s2's do-files and sends T-0 with s2's PID without touching s1" {
    const msgfmt = @import("msgfmt.zig");

    init();
    defer {
        osntry.setStateProvider(null);
        cmdint.setLineStateProvider(null);
        domgr.setManagerProvider(null);
        vfs.setSessionFsProvider(null);
        vfs.setSessionFsIter(null);
        netreq.setSessionProvider(null);
        test_current = null;
    }

    const Hook = struct {
        var close_calls: usize = 0;
        var last_close_sid: SessionId = 0;
        var last_close_pid: u8 = 0;
        var last_close_user: u8 = 0;
        var user_switches: usize = 0;

        fn curDrive() u8 {
            return (netreq.currentSession() catch return 0).current_drive;
        }
        fn curUser() u8 {
            return (netreq.currentSession() catch return 0).user;
        }
        fn setUser(u: u8) void {
            user_switches += 1;
            netreq.setUser(u) catch {};
        }
        fn fcbOpen(_: u8, _: *[36]u8) u8 {
            return 0;
        }
        fn fcbRead(_: u8, _: *[36]u8, _: *[128]u8) u8 {
            return 1;
        }
        fn fcbClose(_: u8, _: *[36]u8) u8 {
            close_calls += 1;
            last_close_sid = if (current()) |c| c.id else 0;
            if (netreq.currentSession()) |ns| {
                last_close_pid = ns.pid;
                last_close_user = ns.user;
            } else |_| {}
            return 0;
        }
        fn saveLine() bool {
            return cmdint.saveCommandLine();
        }
        fn clearLines() void {
            cmdint.clearSavedLines();
        }
        fn setRestore() void {
            cmdint.setRestoreFlag();
        }
    };
    Hook.close_calls = 0;
    Hook.last_close_sid = 0;
    Hook.last_close_pid = 0;
    Hook.last_close_user = 0;
    Hook.user_switches = 0;

    const ops: domgr.Ops = .{
        .currentDrive = Hook.curDrive,
        .currentUser = Hook.curUser,
        .setUser = Hook.setUser,
        .fcbOpen = Hook.fcbOpen,
        .fcbReadSeq = Hook.fcbRead,
        .fcbClose = Hook.fcbClose,
        .saveCommandLine = Hook.saveLine,
        .clearSavedLines = Hook.clearLines,
        .setRestoreFlag = Hook.setRestore,
    };

    const cfg = sysgen_par.SysConfig.defaultConfig();
    const s1 = try create();
    const s2 = try create();

    s1.do_mgr = domgr.DoManager.init(ops);
    s2.do_mgr = domgr.DoManager.init(ops);
    s1.net_session = netreq.Session.initFromConfig(10, cfg);
    s1.net_session.user = 1;
    _ = s1.net_session.noteServer(.{ .did = 0x0101, .oid = 0x0120, .opr = 10, .lvl = 0 });

    s2.net_session = netreq.Session.initFromConfig(20, cfg);
    s2.net_session.user = 7;
    _ = s2.net_session.noteServer(.{ .did = 0x0101, .oid = 0x0120, .opr = 20, .lvl = 0 });

    // Activate a .DO file in Session 1 (at user 1) and Session 2 (at user 7, then switch s2 to user 5).
    const fcb12 = [12]u8{ 1, 'T', 'E', 'S', 'T', ' ', ' ', ' ', ' ', 'D', 'O', ' ' };
    test_current = s1;
    try std.testing.expectEqual(@as(u8, 0), domgr.activate(&fcb12));

    test_current = s2;
    try std.testing.expectEqual(@as(u8, 0), domgr.activate(&fcb12));
    s2.net_session.user = 5;

    // Prepare mock T-0 reply for netreq.resetSessionFor(&s2.net_session).
    netreq.testResetNetMock();
    var t0_rep: [msgfmt.MSG_HDR_LEN + 8]u8 = @splat(0);
    const rep_hdr: *msgfmt.MsgHeader = @ptrCast(&t0_rep[0]);
    rep_hdr.* = .{
        .len = msgfmt.MSG_HDR_LEN + 8,
        .did = 0x0120,
        .pid = 0,
        .sid = 0x0101,
        .oid = 0x0120,
        .opr = 20, // s2 PID
        .lvl = 0,
        .fcd = 0,
    };
    netreq.testPushReply(&t0_rep);

    // Now Session 1 destroys Session 2!
    test_current = s1;
    destroy(s2);

    // 1. Caller's current session restored to s1, and s1's state is completely untouched.
    try std.testing.expectEqual(@as(?*SessionCtx, s1), current());
    try std.testing.expectEqual(@as(u8, 1), s1.net_session.user);
    try std.testing.expectEqual(@as(u8, 10), s1.net_session.pid);
    try std.testing.expectEqual(@as(usize, 1), s1.net_session.server_count);
    try std.testing.expect(s1.do_mgr.isActive());

    // 2. s2's .DO file close executed under s2's context with s2's PID (20) and frame user (7).
    try std.testing.expectEqual(@as(usize, 1), Hook.close_calls);
    try std.testing.expectEqual(@as(SessionId, 2), Hook.last_close_sid);
    try std.testing.expectEqual(@as(u8, 20), Hook.last_close_pid);
    try std.testing.expectEqual(@as(u8, 7), Hook.last_close_user);

    // 3. Remote T-0 (FCD_LAST) was sent to 0x0101 using s2's PID (20), NOT s1's PID (10).
    try std.testing.expectEqual(@as(usize, 1), netreq.testSentCount());
    const sent = netreq.testSentFrame(0);
    const sent_hdr: *const msgfmt.MsgHeader = @ptrCast(sent[0..msgfmt.MSG_HDR_LEN].ptr);
    const sent_regs: *const msgfmt.MsgRegs = @ptrCast(sent[msgfmt.MSG_HDR_LEN .. msgfmt.MSG_HDR_LEN + 8].ptr);
    try std.testing.expectEqual(@as(u16, 0x0101), sent_hdr.did);
    try std.testing.expect((sent_hdr.fcd & msgfmt.FCD_LAST) != 0);
    try std.testing.expectEqual(@as(u8, 20), sent_hdr.opr); // s2.pid!
    try std.testing.expectEqual(@as(u8, 0), sent_regs.cl); // T-0

    // Clean up s1 cleanly as well.
    netreq.testResetNetMock();
    rep_hdr.opr = 10;
    netreq.testPushReply(&t0_rep);
    destroy(s1);
    try std.testing.expectEqual(@as(?*SessionCtx, null), current());
    try std.testing.expectEqual(@as(usize, 0), activeCount());
}

test "isCurrentExiting and requestEnd retry behavior" {
    init();
    defer {
        osntry.setStateProvider(null);
        cmdint.setLineStateProvider(null);
        domgr.setManagerProvider(null);
        vfs.setSessionFsProvider(null);
        vfs.setSessionFsIter(null);
        netreq.setSessionProvider(null);
        test_current = null;
    }

    const s1 = try create();
    const s2 = try create();
    test_current = s1;

    try std.testing.expect(!isCurrentExiting());
    s1.exiting = true;
    try std.testing.expect(isCurrentExiting());
    s1.exiting = false;
    try std.testing.expect(!isCurrentExiting());

    // Even if s2 is already marked exiting (e.g. a retry after timeout),
    // requestEnd(s2.id) does not short-circuit and still proceeds to end s2.
    s2.exiting = true;
    try std.testing.expectEqual(@as(usize, 1), activeNonExitingCount());
    try std.testing.expectEqual(EndResult.ok, requestEnd(s2.id));
    try std.testing.expect(!s2.in_use);

    // Now s1 is the only active non-exiting session -> .last_session.
    try std.testing.expectEqual(EndResult.last_session, requestEnd(s1.id));

    destroy(s1);
}

test "session.destroy unlocks T-25 drive locks held by that session" {
    init();
    var cfg = @import("sysgen_par.zig").SysConfig.defaultConfig();
    cfg.dskast[0] = .{ .flag = 0x00, .target = 0x0000 }; // A: local vd0
    vfs.initFromConfig(cfg);
    defer {
        vfs.fat_fs.reset();
        osntry.setStateProvider(null);
        cmdint.setLineStateProvider(null);
        domgr.setManagerProvider(null);
        vfs.setSessionFsProvider(null);
        vfs.setSessionFsIter(null);
        netreq.setSessionProvider(null);
        test_current = null;
    }

    const s1 = try create();
    const s2 = try create();
    for ([_]*SessionCtx{ s1, s2 }) |s| {
        s.net_session = netreq.Session.initFromConfig(@intCast(s.id), cfg);
    }

    test_current = s1;
    try std.testing.expectEqual(@as(u8, 0), try vfs.lockDrive(0, true));

    test_current = s2;
    try std.testing.expect(vfs.fat_fs.isDriveLockedByOther(0));
    try std.testing.expectEqual(@as(u8, 0xFF), try vfs.lockDrive(0, true));

    destroy(s1);
    try std.testing.expect(!vfs.fat_fs.isDriveLockedByOther(0));
    try std.testing.expectEqual(@as(u8, 0), try vfs.lockDrive(0, true));
    destroy(s2);
}
