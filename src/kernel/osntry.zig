//! TurboDOS OS Entry / Syscall Dispatcher (`OSNTRY`).
//!
//! Strictly CPU- and board-independent: relies only on `dspchr`, `link_v3`,
//! `netreq`, `vfs`, `fs/tdfsd_fs`, and `conmgr`.
//!
//! Implements TurboDOS syscall dispatch (`0..261`, matching `ROADMAP.md` 3.3
//! and `PLAN_TURBODOS_ZIG.md` 4.2) for both in-kernel callers (`cmdint`) and
//! Step 1.6 U-mode `ECALL` callers.

const std = @import("std");
const dspchr = @import("dspchr.zig");
const link_v3 = @import("link_v3.zig");
const netreq = @import("netreq.zig");
const vfs = @import("vfs.zig");
const tdfsd_fs = @import("fs/tdfsd_fs.zig");
const conmgr = @import("conmgr.zig");

pub const Error = error{
    Aborted,
    InvalidPointer,
    InvalidArgument,
    ProgramTerminated,
} || vfs.Error || conmgr.Error;

/// `tdos_time_t` (5 bytes packed): binary CP/M 1978 epoch (`1 = 1978-01-01`).
pub const TdosTime = extern struct {
    days: u16 align(1) = 0,
    hour: u8 = 0,
    min: u8 = 0,
    sec: u8 = 0,
};

/// `tdos_nodeinfo_t` (8 bytes).
pub const TdosNodeInfo = extern struct {
    origin: u16 = 0,
    unit: u16 = 0,
    version: u8 = 0,
    priv: u8 = 0,
    rsvd: u16 = 0,
};

/// `tdos_allocinfo_t` (8 bytes).
pub const TdosAllocInfo = extern struct {
    drv: u8 = 0,
    blksiz: u8 = 0,
    dirblks: u8 = 0,
    rsvd: u8 = 0,
    total_blks: u16 = 0,
    free_blks: u16 = 0,
};

/// `tdos_cwd_t` (128 bytes).
pub const TdosCwd = extern struct {
    drv: u8 = 0,
    rsvd: [3]u8 = @splat(0),
    path: [124]u8 = @splat(0),
};

/// `tdos_usrfn_t` (`usize` `buf_ptr` per `PLAN_TURBODOS_ZIG.md` Section 4.2).
pub const TdosUserFunc = extern struct {
    route_ch: u8 = 0,
    func_bl: u8 = 0,
    arg_bh: u8 = 0,
    rsvd: u8 = 0,
    dx: u16 = 0,
    ax_out: u16 = 0,
    bx_out: u16 = 0,
    cx_out: u16 = 0,
    dx_out: u16 = 0,
    rsvd2: u16 = 0,
    buf_ptr: usize = 0,
};

comptime {
    if (@sizeOf(TdosTime) != 5) @compileError("TdosTime must be 5 bytes");
    if (@sizeOf(TdosNodeInfo) != 8) @compileError("TdosNodeInfo must be 8 bytes");
    if (@sizeOf(TdosAllocInfo) != 8) @compileError("TdosAllocInfo must be 8 bytes");
    if (@sizeOf(TdosCwd) != 128) @compileError("TdosCwd must be 128 bytes");
}

pub const UserMem = struct {
    isValidUserRange: *const fn (user_addr: usize, len: usize) bool,
    copyFromUser: *const fn (dst: []u8, user_addr: usize) bool,
    copyToUser: *const fn (user_addr: usize, src: []const u8) bool,
};

/// Days between TurboDOS epoch (`1947-12-31`) and CP/M epoch (`1977-12-31`).
pub const TDOS_TO_CPM_DAYS: u16 = 0x2ACE; // 10958 days

pub const ProcessState = struct {
    dma_buf: [128]u8 = @splat(0),
    user_dma_addr: usize = 0x1080, // Base Page + 0x80 (0x0000..0x0FFF is NULL guard)
    return_code: u16 = 0,
    string_delim: u8 = '$',
    last_lock_count_m1: u8 = 0,
};

pub var state: ProcessState = .{};

pub fn init() void {
    state = .{};
}

pub fn currentDrive() Error!u8 {
    return (try netreq.currentSession()).current_drive;
}

pub fn currentUser() Error!u8 {
    return (try netreq.currentSession()).user;
}

pub fn isAbortError(err: anyerror) bool {
    return err == error.Aborted or err == error.ServerAbort;
}

pub fn dmaBuf() *[128]u8 {
    return &state.dma_buf;
}

pub fn checkAbort() Error!void {
    try conmgr.checkAttention();
}

/// Section 4.7 program end / abort cleanup: runs `T-28` (end print job,
/// ignoring errors if no printer) and `T-0` (`netreq.resetSession()`).
pub fn endProgramCleanup() void {
    var regs: netreq.Regs = .{ .cl = 28 };
    netreq.callTFunction(&regs, null, null, null) catch {};
    netreq.resetSession() catch {};
}

// --- Console syscalls (1, 2, 6, 9, 10, 11, 110) ---

pub fn cRead() Error!u8 {
    try checkAbort();
    const ch = try conmgr.readChar();
    if (ch >= 0x20 or ch == '\r' or ch == '\n' or ch == '\t' or ch == 0x08) {
        conmgr.writeByte(ch);
    }
    return ch;
}

pub fn cWrite(ch: u8) Error!void {
    try checkAbort();
    conmgr.writeByte(ch);
}

pub fn cRawIo(dl: u8) Error!u8 {
    try checkAbort();
    return switch (dl) {
        0xFF => conmgr.tryReadChar() orelse 0,
        0xFE => if (conmgr.hasInput()) 0xFF else 0,
        0xFD => try conmgr.readChar(),
        else => {
            conmgr.writeByte(dl);
            return 0;
        },
    };
}

pub fn cWriteStr(s: []const u8) Error!void {
    try checkAbort();
    for (s) |ch| {
        if (ch == state.string_delim) break;
        try checkAbort();
        conmgr.writeByte(ch);
    }
}

pub fn cReadStr(buf: []u8) Error!usize {
    try checkAbort();
    return try conmgr.readLine(buf);
}

pub fn cStat() Error!u8 {
    try checkAbort();
    return if (conmgr.hasInput()) 0xFF else 0x00;
}

// --- System & Drive syscalls (12..14, 24..26, 32, 46, 104, 105, 108, 141, 142, 163) ---

pub fn sBdosVer() Error!u16 {
    try checkAbort();
    return 0x0022;
}

pub fn drvAllReset() Error!u16 {
    try checkAbort();
    try netreq.setCurrentDrive(0);
    vfs.init();
    return 0;
}

pub fn drvSet(drv: u8) Error!u16 {
    try checkAbort();
    if (drv >= 16) return 0xFF;
    if (vfs.getDriveKind(drv) == .unassigned) return 0xFF;
    try netreq.setCurrentDrive(drv);
    return 0;
}

pub fn drvLoginVec() Error!u16 {
    try checkAbort();
    return vfs.loggedDriveMask();
}

pub fn drvGet() Error!u8 {
    try checkAbort();
    return (try netreq.currentSession()).current_drive;
}

pub fn fUserNum(val: u8) Error!u8 {
    try checkAbort();
    const sess = try netreq.currentSession();
    if (val == 0xFF) return sess.user;
    try netreq.setUser(val);
    return sess.user;
}

pub fn drvSpace(drv: u8) Error!u16 {
    try checkAbort();
    const info = try vfs.allocInfo(drv);
    const shift: u5 = @intCast(info.blksiz & 0x07);
    const free_recs: u32 = @as(u32, info.free_blks) << shift;
    state.dma_buf[0] = @truncate(free_recs);
    state.dma_buf[1] = @truncate(free_recs >> 8);
    state.dma_buf[2] = @truncate(free_recs >> 16);
    return 0;
}

pub fn tSet(time: *const TdosTime) Error!u16 {
    try checkAbort();
    const tdos_days = time.days +% TDOS_TO_CPM_DAYS;
    var regs: netreq.Regs = .{
        .cl = 9,
        .bl = @truncate(tdos_days),
        .bh = @truncate(tdos_days >> 8),
        .dh = time.hour,
        .dl = time.min,
        .ch = time.sec,
    };
    try netreq.callTFunction(&regs, null, null, null);
    return regs.al;
}

pub fn tGet(out: *TdosTime) Error!u16 {
    try checkAbort();
    var regs: netreq.Regs = .{ .cl = 10 };
    try netreq.callTFunction(&regs, null, null, null);
    const tdos_days: u16 = @as(u16, regs.bl) | (@as(u16, regs.bh) << 8);
    out.* = .{
        .days = tdos_days -% TDOS_TO_CPM_DAYS,
        .hour = regs.dh,
        .min = regs.dl,
        .sec = regs.ch,
    };
    return regs.al;
}

pub fn pCode(val: u16) Error!u16 {
    try checkAbort();
    if (val == 0xFFFF) return state.return_code;
    state.return_code = val;
    return 0;
}

pub fn pDelay(ticks: u16) Error!u16 {
    try checkAbort();
    dspchr.delay(ticks);
    try checkAbort();
    return 0;
}

pub fn pDispatch() Error!u16 {
    try checkAbort();
    dspchr.delay(0);
    try checkAbort();
    return 0;
}

pub fn sOsVer() Error!u16 {
    try checkAbort();
    return 0x2001;
}

// --- FCB syscalls (15..23, 30, 33..36, 40, 42, 43) ---

fn callFcb(fn_num: u8, fcb: *[36]u8, has_dma_in: bool, has_dma_out: bool, ch: u8) Error!u8 {
    try checkAbort();
    const cur_drv = (try netreq.currentSession()).current_drive;
    var regs: netreq.Regs = .{ .cl = fn_num, .ch = ch };
    try vfs.fcbOp(
        fn_num,
        cur_drv,
        &regs,
        fcb,
        if (has_dma_in) &state.dma_buf else null,
        if (has_dma_out) &state.dma_buf else null,
    );
    return regs.al;
}

pub fn fOpen(fcb: *[36]u8) Error!u8 {
    return try callFcb(15, fcb, false, false, 0);
}

pub fn fClose(fcb: *[36]u8) Error!u8 {
    return try callFcb(16, fcb, false, false, 0);
}

pub fn fSearchFirst(fcb: *[36]u8) Error!u8 {
    return try callFcb(17, fcb, false, true, 0);
}

pub fn fSearchNext(fcb: *[36]u8) Error!u8 {
    return try callFcb(18, fcb, false, true, 0);
}

pub fn fDelete(fcb: *[36]u8) Error!u8 {
    return try callFcb(19, fcb, false, false, 0);
}

pub fn fReadSeq(fcb: *[36]u8) Error!u8 {
    return try callFcb(20, fcb, false, true, 0);
}

pub fn fWriteSeq(fcb: *[36]u8) Error!u8 {
    return try callFcb(21, fcb, true, false, 0);
}

pub fn fMake(fcb: *[36]u8) Error!u8 {
    return try callFcb(22, fcb, false, false, 0);
}

pub fn fRename(fcb: *[36]u8) Error!u8 {
    return try callFcb(23, fcb, false, false, 0);
}

pub fn fSetAttrib(fcb: *[36]u8) Error!u8 {
    return try callFcb(30, fcb, false, false, 0);
}

pub fn fReadRand(fcb: *[36]u8) Error!u8 {
    return try callFcb(33, fcb, false, true, 0);
}

pub fn fWriteRand(fcb: *[36]u8) Error!u8 {
    return try callFcb(34, fcb, true, false, 0);
}

pub fn fSize(fcb: *[36]u8) Error!u8 {
    return try callFcb(35, fcb, false, false, 0);
}

pub fn fRandRec(fcb: *[36]u8) Error!u8 {
    return try callFcb(36, fcb, false, false, 0);
}

pub fn fWriteZf(fcb: *[36]u8) Error!u8 {
    return try callFcb(40, fcb, true, false, 0);
}

pub fn fLock(fcb: *[36]u8, count_m1: u8) Error!u8 {
    return try callFcb(42, fcb, false, false, count_m1);
}

pub fn fUnlock(fcb: *[36]u8, count_m1: u8) Error!u8 {
    return try callFcb(43, fcb, false, false, count_m1);
}

// --- TurboDOS Extended syscalls (230..241) ---

pub fn tdosNodeInfo(out: *TdosNodeInfo) Error!u16 {
    try checkAbort();
    const sess = try netreq.currentSession();
    out.* = .{
        .origin = 2,
        .unit = link_v3.myNode(),
        .version = 0x14,
        .priv = if (sess.privileged) 0x80 else 0x00,
        .rsvd = 0,
    };
    return 0;
}

pub fn tdosAllocInfo(info: *TdosAllocInfo) Error!u16 {
    try checkAbort();
    const cur_drv = (try netreq.currentSession()).current_drive;
    const drv: u8 = if (info.drv == 0xFF) cur_drv else info.drv;
    if (drv >= 16) return 0xFFFF;
    const res = vfs.allocInfo(drv) catch |err| {
        if (isAbortError(err)) return err;
        return 0xFFFF;
    };
    info.* = .{
        .drv = drv,
        .blksiz = res.blksiz,
        .dirblks = res.dirblks,
        .rsvd = 0,
        .total_blks = res.total_blks,
        .free_blks = res.free_blks,
    };
    return 0;
}

pub fn tdosChdir(path: []const u8) Error!u16 {
    try checkAbort();
    return try vfs.chdir((try netreq.currentSession()).current_drive, path);
}

pub fn tdosGetcwd(cwd: *TdosCwd) Error!u16 {
    try checkAbort();
    var resolved_drv: u8 = 0;
    const al = try vfs.getcwd(cwd.drv, (try netreq.currentSession()).current_drive, &resolved_drv, &cwd.path);
    if (al == 0) {
        cwd.drv = resolved_drv;
        cwd.rsvd = .{ 0, 0, 0 };
    }
    return al;
}

pub fn tdosMkdir(path: []const u8) Error!u16 {
    try checkAbort();
    return try vfs.mkdir((try netreq.currentSession()).current_drive, path);
}

pub fn tdosRmdir(path: []const u8) Error!u16 {
    try checkAbort();
    return try vfs.rmdir((try netreq.currentSession()).current_drive, path);
}

pub fn tdosOpenLen(fcb: *[36]u8) Error!u16 {
    try checkAbort();
    return try vfs.openLen((try netreq.currentSession()).current_drive, fcb);
}

pub fn tdosMakeLen(fcb: *[36]u8) Error!u16 {
    try checkAbort();
    return try vfs.makeLen((try netreq.currentSession()).current_drive, fcb);
}

pub fn tdosSetLen(fcb: *[36]u8) Error!u16 {
    try checkAbort();
    return try vfs.setLen((try netreq.currentSession()).current_drive, fcb);
}

pub fn tdosGetLen(fcb: *[36]u8) Error!u16 {
    try checkAbort();
    return try vfs.getLen((try netreq.currentSession()).current_drive, fcb);
}

pub fn tdosUserFunc(req: *TdosUserFunc, buf: ?*[128]u8) Error!u16 {
    try checkAbort();
    const res = try tdfsd_fs.userFunc(
        req.route_ch,
        req.func_bl,
        req.arg_bh,
        req.dx,
        if (buf) |b| b else null,
        buf,
    );
    req.ax_out = res.al;
    req.bx_out = @as(u16, res.bl) | (@as(u16, res.bh) << 8);
    req.cx_out = @as(u16, res.cl) | (@as(u16, res.ch) << 8);
    req.dx_out = @as(u16, res.dl) | (@as(u16, res.dh) << 8);
    return res.al;
}

// --- Unified ECALL dispatch for U-mode callers (Step 1.6 ready) ---

fn readUserCString(user_addr: usize, out: []u8, mem: UserMem) bool {
    var i: usize = 0;
    while (i < out.len) : (i += 1) {
        const addr = std.math.add(usize, user_addr, i) catch return false;
        var b: [1]u8 = undefined;
        if (!mem.copyFromUser(&b, addr)) return false;
        out[i] = b[0];
        if (b[0] == 0) return true;
    }
    return false;
}

pub const DispatchOutcome = union(enum) {
    ok: isize,
    terminated,
    aborted,
};

pub fn dispatchSyscall(func: usize, a0: usize, a1: usize, a2: usize, mem: UserMem) DispatchOutcome {
    _ = a1;
    _ = a2;

    if (func == 0) {
        return .terminated;
    }

    conmgr.checkAttention() catch return .aborted;

    switch (func) {
        1 => {
            const ch = cRead() catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF };
            return .{ .ok = ch };
        },
        2 => {
            cWrite(@truncate(a0)) catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF };
            return .{ .ok = 0 };
        },
        6 => {
            const res = cRawIo(@truncate(a0)) catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF };
            return .{ .ok = res };
        },
        9 => {
            var off: usize = 0;
            while (true) : (off += 1) {
                const addr = std.math.add(usize, a0, off) catch return .{ .ok = 0xFFFF };
                var b: [1]u8 = undefined;
                if (!mem.copyFromUser(&b, addr)) return .{ .ok = 0xFFFF };
                if (b[0] == state.string_delim) break;
                conmgr.checkAttention() catch return .aborted;
                conmgr.writeByte(b[0]);
            }
            return .{ .ok = 0 };
        },
        10 => {
            var hdr: [2]u8 = undefined;
            if (!mem.copyFromUser(&hdr, a0)) return .{ .ok = 0xFFFF };
            const addr_len = std.math.add(usize, a0, 1) catch return .{ .ok = 0xFFFF };
            const addr_buf = std.math.add(usize, a0, 2) catch return .{ .ok = 0xFFFF };
            const maxlen: usize = @min(@as(usize, hdr[0]), 254);
            var line: [254]u8 = undefined;
            const n = cReadStr(line[0..maxlen]) catch |err| {
                return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF };
            };
            const len_byte: [1]u8 = .{@intCast(n)};
            if (!mem.copyToUser(addr_len, &len_byte)) return .{ .ok = 0xFFFF };
            if (n > 0 and !mem.copyToUser(addr_buf, line[0..n])) return .{ .ok = 0xFFFF };
            return .{ .ok = 0 };
        },
        11 => {
            const s = cStat() catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF };
            return .{ .ok = s };
        },
        12 => return .{ .ok = @intCast(sBdosVer() catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF }) },
        13 => return .{ .ok = @intCast(drvAllReset() catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF }) },
        14 => return .{ .ok = @intCast(drvSet(@truncate(a0)) catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF }) },
        15, 16, 17, 18, 19, 20, 21, 22, 23, 30, 33, 34, 35, 36, 40, 42, 43 => {
            const fn_num: u8 = @intCast(func);
            var fcb: [36]u8 = undefined;
            if (!mem.copyFromUser(&fcb, a0)) return .{ .ok = 0xFFFF };

            const needs_dma_in = (fn_num == 21 or fn_num == 34 or fn_num == 40);
            const sends_dma_out = (fn_num == 17 or fn_num == 18 or fn_num == 20 or fn_num == 33);

            if (needs_dma_in) {
                if (!mem.copyFromUser(&state.dma_buf, state.user_dma_addr)) return .{ .ok = 0xFFFF };
            }

            const ch: u8 = if (fn_num == 42 or fn_num == 43) state.last_lock_count_m1 else 0;
            const al = callFcb(fn_num, &fcb, needs_dma_in, sends_dma_out, ch) catch |err| {
                return if (isAbortError(err)) .aborted else .{ .ok = 0xFF };
            };

            if (!mem.copyToUser(a0, &fcb)) return .{ .ok = 0xFFFF };
            const should_copy_dma_out = switch (fn_num) {
                17, 18 => al != 0xFF,
                20, 33 => al == 0,
                else => false,
            };
            if (should_copy_dma_out) {
                if (!mem.copyToUser(state.user_dma_addr, &state.dma_buf)) return .{ .ok = 0xFFFF };
            }
            return .{ .ok = al };
        },
        24 => return .{ .ok = @intCast(drvLoginVec() catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF }) },
        25 => return .{ .ok = @intCast(drvGet() catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF }) },
        26 => {
            if (!mem.isValidUserRange(a0, 128)) return .{ .ok = 0xFFFF };
            state.user_dma_addr = a0;
            return .{ .ok = 0 };
        },
        32 => return .{ .ok = @intCast(fUserNum(@truncate(a0)) catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF }) },
        46 => {
            _ = drvSpace(@truncate(a0)) catch |err| {
                return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF };
            };
            if (!mem.copyToUser(state.user_dma_addr, state.dma_buf[0..3])) return .{ .ok = 0xFFFF };
            return .{ .ok = 0 };
        },
        104 => {
            var t: TdosTime = undefined;
            if (!mem.copyFromUser(std.mem.asBytes(&t), a0)) return .{ .ok = 0xFFFF };
            const res = tSet(&t) catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF };
            return .{ .ok = @intCast(res) };
        },
        105 => {
            var t: TdosTime = .{};
            const res = tGet(&t) catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF };
            if (!mem.copyToUser(a0, std.mem.asBytes(&t))) return .{ .ok = 0xFFFF };
            return .{ .ok = @intCast(res) };
        },
        108 => return .{ .ok = @intCast(pCode(@truncate(a0)) catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF }) },
        110 => {
            if (a0 == 0xFFFF) return .{ .ok = state.string_delim };
            state.string_delim = @truncate(a0);
            return .{ .ok = 0 };
        },
        141 => return .{ .ok = @intCast(pDelay(@truncate(a0)) catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF }) },
        142 => return .{ .ok = @intCast(pDispatch() catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF }) },
        163 => return .{ .ok = @intCast(sOsVer() catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF }) },
        230 => {
            var ni: TdosNodeInfo = .{};
            const res = tdosNodeInfo(&ni) catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF };
            if (!mem.copyToUser(a0, std.mem.asBytes(&ni))) return .{ .ok = 0xFFFF };
            return .{ .ok = @intCast(res) };
        },
        231 => {
            var ai: TdosAllocInfo = .{};
            if (!mem.copyFromUser(std.mem.asBytes(&ai), a0)) return .{ .ok = 0xFFFF };
            const res = tdosAllocInfo(&ai) catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF };
            if (!mem.copyToUser(a0, std.mem.asBytes(&ai))) return .{ .ok = 0xFFFF };
            return .{ .ok = @intCast(res) };
        },
        232, 234, 235 => {
            var path_buf: [128]u8 = undefined;
            if (!readUserCString(a0, &path_buf, mem)) return .{ .ok = 0xFFFF };
            const path_len = std.mem.indexOfScalar(u8, &path_buf, 0) orelse path_buf.len;
            const path = path_buf[0..path_len];
            const res = switch (func) {
                232 => tdosChdir(path),
                234 => tdosMkdir(path),
                else => tdosRmdir(path),
            } catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFF };
            return .{ .ok = @intCast(res) };
        },
        233 => {
            var cwd: TdosCwd = .{};
            if (!mem.copyFromUser(std.mem.asBytes(&cwd)[0..1], a0)) return .{ .ok = 0xFFFF };
            const res = tdosGetcwd(&cwd) catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFF };
            if (!mem.copyToUser(a0, std.mem.asBytes(&cwd))) return .{ .ok = 0xFFFF };
            return .{ .ok = @intCast(res) };
        },
        236, 237, 238, 239 => {
            var fcb: [36]u8 = undefined;
            if (!mem.copyFromUser(&fcb, a0)) return .{ .ok = 0xFFFF };
            const res = switch (func) {
                236 => tdosOpenLen(&fcb),
                237 => tdosMakeLen(&fcb),
                238 => tdosSetLen(&fcb),
                else => tdosGetLen(&fcb),
            } catch |err| return if (isAbortError(err)) .aborted else .{ .ok = 0xFF };
            if (!mem.copyToUser(a0, &fcb)) return .{ .ok = 0xFFFF };
            return .{ .ok = @intCast(res) };
        },
        241 => {
            var req: TdosUserFunc = undefined;
            if (!mem.copyFromUser(std.mem.asBytes(&req), a0)) return .{ .ok = 0xFFFF };
            var buf: [128]u8 = @splat(0);
            const has_buf = (req.buf_ptr != 0);
            if (has_buf and !mem.copyFromUser(&buf, req.buf_ptr)) return .{ .ok = 0xFFFF };
            const res = tdosUserFunc(&req, if (has_buf) &buf else null) catch |err| {
                return if (isAbortError(err)) .aborted else .{ .ok = 0xFFFF };
            };
            if (has_buf and !mem.copyToUser(req.buf_ptr, &buf)) return .{ .ok = 0xFFFF };
            if (!mem.copyToUser(a0, std.mem.asBytes(&req))) return .{ .ok = 0xFFFF };
            return .{ .ok = @intCast(res) };
        },
        242...248, 250...255 => return .{ .ok = 0xFFFF },
        256...261 => return .{ .ok = vfs.vfsNotSupported() },
        else => return .{ .ok = 0xFFFF },
    }
}
