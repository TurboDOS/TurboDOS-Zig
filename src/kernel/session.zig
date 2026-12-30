//! Per-session execution context (`SessionCtx`) and session table.
//!
//! Pure arch- and platform-free kernel module that binds each session's
//! `osntry`, `cmdint`, `domgr`, `conmgr`, `vfs`/`fat_fs`, and `netreq` state
//! into a single `SessionCtx` attached to `dspchr.Process.session_ctx`.

const std = @import("std");
const builtin = @import("builtin");

const dspchr = if (builtin.is_test) struct {
    pub fn currentSessionCtx() ?*anyopaque {
        return null;
    }
} else @import("dspchr.zig");
const osntry = @import("osntry.zig");
const cmdint = @import("cmdint.zig");
const domgr = @import("domgr.zig");
const vterm = @import("vterm.zig");
const conmgr = if (builtin.is_test) struct {} else @import("conmgr.zig");
const vfs = @import("vfs.zig");
const netreq = @import("netreq.zig");

pub const SessionId = u16;
pub const MAX_SESSIONS: usize = 4;

pub const Error = error{
    SessionTableFull,
};

pub const ConsoleState = if (builtin.is_test) struct {
    vterm: vterm.VTerm = .{},
} else conmgr.ConsoleState;

pub const SessionCtx = struct {
    in_use: bool = false,
    id: SessionId = 0,
    owner_user_id: [16]u8 = @splat(0),
    owner_user_len: u8 = 0,
    os_state: osntry.ProcessState = .{},
    line_state: cmdint.LineState = .{},
    do_mgr: domgr.DoManager = domgr.initKernelManager(),
    console: ConsoleState = .{},
    fs_state: vfs.SessionFsState = .{},
    net_session: netreq.Session = .{},
};

var sessions: [MAX_SESSIONS]SessionCtx = undefined;
var sessions_initialized: bool = false;
var next_session_id: SessionId = 1;
var test_current: ?*SessionCtx = null;

fn zeroSessionSlot(s: *SessionCtx) void {
    @memset(std.mem.asBytes(s), 0);
}

fn initSessionSlot(s: *SessionCtx, id: SessionId) void {
    zeroSessionSlot(s);
    s.in_use = true;
    s.id = id;
    s.os_state = .{};
    s.do_mgr.ops = domgr.kernelOps();
    s.console.vterm = .{ .session_id = id };
    s.fs_state.session_id = id;
    s.fs_state.reset();
}

fn isSessionIdInUse(id: SessionId) bool {
    for (&sessions) |*s| {
        if (s.in_use and s.id == id) return true;
    }
    return false;
}

fn allocSessionId() SessionId {
    var candidate = next_session_id;
    if (candidate == 0) candidate = 1;
    while (isSessionIdInUse(candidate)) {
        candidate +%= 1;
        if (candidate == 0) candidate = 1;
    }
    var next = candidate +% 1;
    if (next == 0) next = 1;
    next_session_id = next;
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
    @memset(std.mem.asBytes(&sessions), 0);
    sessions_initialized = true;
    next_session_id = 1;
    if (comptime builtin.is_test) {
        test_current = null;
    }
    osntry.setStateProvider(provideOsState);
    if (comptime !builtin.is_test) {
        conmgr.setConsoleProvider(provideConsole);
    }
    cmdint.setLineStateProvider(provideLineState);
    domgr.setManagerProvider(provideDoMgr);
    vfs.setSessionFsProvider(provideFsState);
    vfs.setSessionFsIter(forEachFsState);
    netreq.setSessionProvider(provideNetSession);
}

pub fn create() Error!*SessionCtx {
    if (!sessions_initialized) {
        @memset(std.mem.asBytes(&sessions), 0);
        sessions_initialized = true;
    }
    for (&sessions) |*s| {
        if (!s.in_use) {
            const id = allocSessionId();
            initSessionSlot(s, id);
            return s;
        }
    }
    return error.SessionTableFull;
}

pub fn destroy(sess: *SessionCtx) void {
    if (!sess.in_use) return;
    if (comptime builtin.is_test) {
        if (test_current == sess) {
            test_current = null;
        }
    } else {
        conmgr.detachUart(&sess.console);
    }
    sess.do_mgr.cancelAll();
    vfs.closeSessionHandles(sess.id);
    sess.line_state.clear();
    zeroSessionSlot(sess);
}

pub fn current() ?*SessionCtx {
    if (comptime builtin.is_test) {
        return test_current;
    }
    const ptr = dspchr.currentSessionCtx() orelse return null;
    return @ptrCast(@alignCast(ptr));
}

pub fn activeCount() usize {
    var count: usize = 0;
    for (&sessions) |*s| {
        if (s.in_use) count += 1;
    }
    return count;
}

pub fn forEachFsState(ctx: *anyopaque, visit: vfs.SessionFsVisitor) void {
    for (&sessions) |*s| {
        if (s.in_use) {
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
