//! TurboDOS OS Entry / Syscall Dispatcher (`OSNTRY`).
//!
//! Strictly CPU- and board-independent: relies only on `dspchr`, `link_v3`,
//! `netreq`, `vfs`, `fs/tdfsd_fs`, and `conmgr`.
//!
//! Implements TurboDOS syscall dispatch (`0..262`, matching `ROADMAP.md` 3.3
//! and `PLAN_TURBODOS_ZIG.md` 4.2) for both in-kernel callers (`cmdint`) and
//! Step 1.6 U-mode `ECALL` callers.

const std = @import("std");
const builtin = @import("builtin");
const hal = if (builtin.is_test) struct {
    pub fn shutdown() noreturn {
        @panic("shutdown in test");
    }
    pub fn ticks50Hz() u64 {
        return 0;
    }
} else @import("hal");
const dspchr = if (builtin.is_test) struct {
    pub fn delay(_: u16) void {}
    pub fn yieldUser() void {}
} else @import("dspchr.zig");
const link_v3 = @import("link_v3.zig");
const netreq = @import("netreq.zig");
const sysgen_par = @import("sysgen_par.zig");
const vfs = @import("vfs.zig");
const filecall = @import("filecall.zig");
const conrdr = if (builtin.is_test) struct {
    pub const enabled = false;
} else @import("conrdr.zig");
const tdfsd_fs = @import("fs/tdfsd_fs.zig");
const drvtbl = @import("drvtbl.zig");
const flsmgr = if (@import("builtin").is_test) struct {
    const enabled = false;
    const NAME = "FLASHIO ";
    const MODULE_BASE: u8 = 80;
} else @import("flsmgr.zig");
const cpumgr = if (@import("builtin").is_test) struct {
    const enabled = false;
    const MODULE_BASE: u8 = 88;
    const NAME = "SECCPU  ";
} else @import("cpumgr.zig");
const vterm = @import("vterm.zig");
const conmgr = if (builtin.is_test) struct {
    const Self = @This();
    pub const Error = error{
        Aborted,
        EndOfInput,
    };
    pub var test_vterm: vterm.VTerm = .{};
    pub fn checkAttention() Self.Error!void {}
    pub fn readChar() Self.Error!u8 {
        return 0;
    }
    pub fn readRawByte() Self.Error!u8 {
        return 0;
    }
    pub fn readKeyboard() Self.Error!u8 {
        return 0;
    }
    pub fn tryReadChar() ?u8 {
        return null;
    }
    pub fn hasInput() bool {
        return false;
    }
    pub fn writeByte(_: u8) void {}
    pub fn writeStr(_: []const u8) void {}
    pub fn writeRawByte(_: u8) void {}
    pub fn readLine(_: []u8) Self.Error!usize {
        return 0;
    }
    pub fn getStatus() vterm.ConCtlStatus {
        return test_vterm.fillStatus();
    }
    pub fn setProgramMode(mode: vterm.ConsoleMode) void {
        test_vterm.setProgramMode(mode);
    }
    pub fn clearProgramMode() void {
        test_vterm.clearProgramMode();
    }
    pub fn setSessionMode(mode: vterm.ConsoleMode) void {
        test_vterm.setSessionMode(mode);
    }
    pub fn setAttentionChar(ch: u8) void {
        test_vterm.setAttentionChar(ch);
    }
} else @import("conmgr.zig");
const domgr = if (builtin.is_test) struct {
    pub fn cancelAll() void {}
    pub fn activate(_: *const [12]u8) u8 {
        return 0xFF;
    }
} else @import("domgr.zig");
const cmdint = @import("cmdint.zig");
const session = @import("session.zig");
const logon = @import("logon.zig");
const svcmgr = if (builtin.is_test) struct {
    pub const enabled = false;
} else @import("svcmgr.zig");
const drvmgr = if (builtin.is_test) struct {
    pub const enabled = false;
    pub const Entry = [128]u8;
} else @import("drvmgr.zig");
const netfrm = if (builtin.is_test) struct {
    pub const enabled = false;
} else @import("netfrm.zig");
const socmgr = if (builtin.is_test) struct {
    pub const enabled = false;
} else @import("socmgr.zig");
const ptymgr = if (builtin.is_test) struct {
    pub const enabled = false;
} else @import("ptymgr.zig");
const random = if (builtin.is_test) struct {
    pub const enabled = false;
} else @import("random.zig");
const usrsup = if (builtin.is_test) struct {
    pub const enabled = false;
} else @import("usrsup.zig");
const waitmgr = if (builtin.is_test) struct {
    pub const enabled = false;
} else @import("waitmgr.zig");
const lod386 = @import("lod386.zig");
const emu86 = @import("emu86.zig");
const commgr = @import("commgr.zig");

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
    /// 1: somebody is logged on in this session.
    logged_on: u8 = 0,
    rsvd: u8 = 0,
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

pub const DiskDevInfo = extern struct {
    dev_idx: u8 = 0,
    read_only: u8 = 0,
    busy: u8 = 0,
    name_len: u8 = 0,
    sector_size: u32 align(1) = 512,
    sector_count: u64 align(1) = 0,
    name: [16]u8 = @splat(0),
    pad: [96]u8 = @splat(0),
};

pub const LocalDriveInfo = extern struct {
    drv_idx: u8 = 0,
    dev_idx: u8 = 0,
    is_mounted: u8 = 0,
    hw_ro: u8 = 0,
    sw_ro: u8 = 0,
    busy: u8 = 0,
    fat_type: u8 = 0,
    sec_per_clus: u8 = 0,
    part_sel: u16 align(1) = 0,
    rsvd: u16 align(1) = 0,
    sector_size: u32 align(1) = 512,
    part_lba: u64 align(1) = 0,
    part_sectors: u64 align(1) = 0,
    dev_sectors: u64 align(1) = 0,
    pad: [88]u8 = @splat(0),
};

pub const DiskIoSectorReq = extern struct {
    lba: u64 align(1) = 0,
    sector_count: u16 align(1) = 1, // 1..8
    dev_idx: u8 = 0,
    drv_idx: u8 = 0xFF, // 0..15 for drive-scoped op, 0xFF for device-scoped op
    flags: u8 = 0,
    rsvd: [3]u8 = @splat(0),
    data_ptr: usize align(1) = 0,
    pad: [128 - 16 - @sizeOf(usize)]u8 = @splat(0),
};

comptime {
    if (@sizeOf(DiskDevInfo) != 128) @compileError("DiskDevInfo must be 128 bytes");
    if (@sizeOf(LocalDriveInfo) != 128) @compileError("LocalDriveInfo must be 128 bytes");
    if (@sizeOf(DiskIoSectorReq) != 128) @compileError("DiskIoSectorReq must be 128 bytes");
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
    prog386: if (lod386.enabled) lod386.State else void = if (lod386.enabled) .{} else {},
};

const LocalClock = struct {
    valid: bool = false,
    anchor_days: u16 = 0, // CP/M 1978 epoch (1 = 1978-01-01)
    anchor_sec_of_day: u32 = 0,
    anchor_ticks: u64 = 0,

    fn at(self: *const LocalClock, ticks: u64) TdosTime {
        const seconds = self.anchor_sec_of_day + (ticks -% self.anchor_ticks) / 50;
        const of_day: u32 = @intCast(seconds % 86400);
        return .{
            .days = self.anchor_days +% @as(u16, @truncate(seconds / 86400)),
            .hour = @intCast(of_day / 3600),
            .min = @intCast(of_day % 3600 / 60),
            .sec = @intCast(of_day % 60),
        };
    }
};

var local_clock: LocalClock = .{};

var default_state: ProcessState = .{};

pub const StateProvider = *const fn () ?*ProcessState;
var state_provider: ?StateProvider = null;

pub fn setStateProvider(p: ?StateProvider) void {
    state_provider = p;
}

pub fn activeState() *ProcessState {
    return if (state_provider) |f| (f() orelse &default_state) else &default_state;
}

pub fn resetProgramState() void {
    const s = activeState();
    s.user_dma_addr = 0x1080;
    s.return_code = 0;
    s.string_delim = '$';
    s.last_lock_count_m1 = 0;
}

pub fn setReturnCode(code: u16) void {
    activeState().return_code = code;
}

pub fn lastReturnCode() u16 {
    return activeState().return_code;
}

fn uptimeSeconds() u64 {
    return hal.ticks50Hz() / 50;
}

pub fn initSystem() void {
    local_clock = .{};
    // Without a server and a clock chip the time begins here, until somebody sets it.
    if (comptime !netreq.has_network) setLocalClockAnchor(.{ .days = 731 }, hal.ticks50Hz()); // 1 January 1980
    vfs.setClockFn(localDosDateTime);
    vfs.setUptimeFn(uptimeSeconds);
    vfs.resetRoVector();
}

pub fn initSession() void {
    activeState().* = .{};
    domgr.cancelAll();
    cmdint.clearSavedLines();
}

pub fn init() void {
    initSystem();
    initSession();
}

pub fn setLocalClockAnchor(t: TdosTime, ticks: u64) void {
    if (t.hour >= 24 or t.min >= 60 or t.sec >= 60) return;
    local_clock = .{
        .valid = true,
        .anchor_days = t.days,
        .anchor_sec_of_day = @as(u32, t.hour) * 3600 + @as(u32, t.min) * 60 + @as(u32, t.sec),
        .anchor_ticks = ticks,
    };
}

pub fn syncLocalClockFromMaster() void {
    var t: TdosTime = .{};
    const rc = tGet(&t) catch return;
    if (rc == 0) {
        setLocalClockAnchor(t, hal.ticks50Hz());
    }
}

const Ymd = struct {
    year: u16,
    month: u8,
    day: u8,
};

fn cpmDaysToYmd(cpm_days: u16) Ymd {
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

pub fn currentDosDateTimeAt(ticks: u64) vfs.DosDateTime {
    if (!local_clock.valid) return .{ .date = 0x0021, .time = 0 };

    const elapsed_secs: u64 = (ticks -% local_clock.anchor_ticks) / 50;
    const total_secs: u64 = @as(u64, local_clock.anchor_sec_of_day) + elapsed_secs;
    const extra_days: u64 = total_secs / 86400;
    const sec_of_day: u32 = @intCast(total_secs % 86400);

    const signed_anchor: i64 = if (local_clock.anchor_days == 0)
        0
    else if (local_clock.anchor_days >= 54579)
        @as(i64, local_clock.anchor_days) - 65536
    else
        @as(i64, local_clock.anchor_days);

    const cur_days: u16 = if (extra_days >= 65536)
        54578
    else blk: {
        const sum = signed_anchor + @as(i64, @intCast(extra_days));
        if (sum >= 54579) break :blk 54578;
        break :blk if (sum < 0) @intCast(sum + 65536) else @intCast(sum);
    };

    const ymd = cpmDaysToYmd(cur_days);
    if (ymd.year < 1980) return .{ .date = 0x0021, .time = 0 };

    const clamped_year: u16 = @min(ymd.year, 2107);
    const hour: u16 = @intCast(sec_of_day / 3600);
    const min: u16 = @intCast((sec_of_day % 3600) / 60);
    const sec: u16 = @intCast(sec_of_day % 60);

    return .{
        .date = ((clamped_year - 1980) << 9) | (@as(u16, ymd.month) << 5) | @as(u16, ymd.day),
        .time = (hour << 11) | (min << 5) | (sec / 2),
    };
}

fn localDosDateTime() vfs.DosDateTime {
    return currentDosDateTimeAt(hal.ticks50Hz());
}

pub fn clearPendingCli() void {
    cmdint.clearSavedLines();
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
    return &activeState().dma_buf;
}

pub fn checkAbort() Error!void {
    try conmgr.checkAttention();
}

/// Section 4.7 program end / abort cleanup: restores per-program `VTerm`
/// mode, closes program handles, flushes disks, and runs `T-28` + `T-0`.
pub fn endProgramCleanup() void {
    if (conrdr.enabled) conrdr.close(); // T-0 closes the files on a server
    if (socmgr.enabled) socmgr.endProgram();
    if (ptymgr.enabled) ptymgr.endProgram();
    if (usrsup.enabled) usrsup.endProgram();
    commgr.endProgram();
    if (netfrm.enabled) netfrm.release();
    conmgr.clearProgramMode();
    vfs.closeProgramHandles();
    vfs.unlockCurrentSessionDrives();
    vfs.flushAll();
    var regs: netreq.Regs = .{ .cl = 28 };
    netreq.callTFunction(&regs, null, null, null) catch {};
    netreq.resetSession() catch {};
    // The flags that a program set with T-13 end with it.
    if (emu86.enabled) netreq.setCompat(sysgen_par.readConfig().compat) catch {};
}

// --- Console syscalls (1, 2, 3, 4, 6, 9, 10, 11, 110) ---

pub fn cRead() Error!u8 {
    try checkAbort();
    if (conrdr.enabled) if (try conrdr.read()) |ch| return ch;
    const ch = try conmgr.readChar();
    if (ch >= 0x20 or ch == '\r' or ch == '\n' or ch == '\t' or ch == 0x08) {
        conmgr.writeByte(ch);
    }
    return ch;
}

pub fn cWrite(ch: u8) Error!void {
    try checkAbort();
    if (conrdr.enabled and try conrdr.write(ch)) return;
    conmgr.writeByte(ch);
}

pub fn cRawRead() Error!u8 {
    try checkAbort();
    if (conrdr.enabled) if (try conrdr.read()) |ch| return ch;
    return try conmgr.readRawByte();
}

pub fn cRawWrite(ch: u8) Error!void {
    try checkAbort();
    if (conrdr.enabled and try conrdr.write(ch)) return;
    conmgr.writeRawByte(ch);
}

pub fn cRawIo(dl: u8) Error!u8 {
    try checkAbort();
    if (conrdr.enabled) switch (dl) {
        0xFF => if (try conrdr.tryRead()) |ch| return ch,
        0xFE => if (conrdr.ready()) |is| return if (is) 0xFF else 0,
        0xFD => if (try conrdr.read()) |ch| return ch,
        else => if (try conrdr.write(dl)) return 0,
    };
    return switch (dl) {
        0xFF => conmgr.tryReadChar() orelse 0,
        0xFE => if (conmgr.hasInput()) 0xFF else 0,
        0xFD => try conmgr.readRawByte(),
        else => {
            conmgr.writeRawByte(dl);
            return 0;
        },
    };
}

pub fn cWriteStr(s: []const u8) Error!void {
    const delim = activeState().string_delim;
    for (s) |ch| {
        if (ch == delim) break;
        try cWrite(ch);
    }
}

pub fn cReadStr(buf: []u8) Error!usize {
    try checkAbort();
    if (conrdr.enabled) if (try conrdr.readLine(buf)) |n| return n;
    return try conmgr.readLine(buf);
}

pub fn cStat() Error!u8 {
    try checkAbort();
    const is = if (conrdr.enabled) conrdr.ready() else null;
    return if (is orelse conmgr.hasInput()) 0xFF else 0x00;
}

// --- System & Drive syscalls (12..14, 24..26, 32, 46, 104, 105, 108, 141, 142, 163) ---

pub fn sBdosVer() Error!u16 {
    try checkAbort();
    return 0x0022;
}

pub fn drvAllReset() Error!u16 {
    try checkAbort();
    // Per TurboDOS IPG4 C-13 (FILCOM.A RDSFCN): resets DMA address to default
    // (Base Page + 0x80 = 0x1080) without altering current drive or R/O vector.
    // Only C-37 (drvReset) clears write-protected drives set via C-28.
    activeState().user_dma_addr = 0x1080;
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

pub fn drvRoVec() Error!u16 {
    try checkAbort();
    return try vfs.roDriveMask();
}

pub fn drvGet() Error!u8 {
    try checkAbort();
    return (try netreq.currentSession()).current_drive;
}

pub fn drvWriteProtect() Error!u16 {
    try checkAbort();
    const drv = (try netreq.currentSession()).current_drive;
    try vfs.setDriveRo(drv);
    return 0;
}

pub fn drvReset(mask: u16) Error!u16 {
    try checkAbort();
    vfs.clearRoMask(mask);
    return 0;
}

pub fn fUserNum(val: u8) Error!u8 {
    try checkAbort();
    const sess = try netreq.currentSession();
    if (val == 0xFF or val == sess.user) return sess.user;
    if (!sess.mayUseArea(val)) return 0xFF;
    try netreq.setUser(val);
    return sess.user;
}

pub fn drvSpace(drv: u8) Error!u16 {
    try checkAbort();
    const info = try vfs.allocInfo(drv);
    const shift: u5 = @intCast(info.blksiz & 0x07);
    const free_recs: u32 = @as(u32, info.free_blks) << shift;
    const s = activeState();
    s.dma_buf[0] = @truncate(free_recs);
    s.dma_buf[1] = @truncate(free_recs >> 8);
    s.dma_buf[2] = @truncate(free_recs >> 16);
    return 0;
}

pub fn tSet(time: *const TdosTime) Error!u16 {
    try checkAbort();
    if (comptime !netreq.has_network) {
        if (time.hour >= 24 or time.min >= 60 or time.sec >= 60) return 0xFF;
        setLocalClockAnchor(time.*, hal.ticks50Hz());
        return 0;
    }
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
    if (regs.al == 0) {
        setLocalClockAnchor(time.*, hal.ticks50Hz());
    }
    return regs.al;
}

pub fn tGet(out: *TdosTime) Error!u16 {
    try checkAbort();
    if (comptime !netreq.has_network) {
        out.* = local_clock.at(hal.ticks50Hz());
        return 0;
    }
    var regs: netreq.Regs = .{ .cl = 10 };
    try netreq.callTFunction(&regs, null, null, null);
    const tdos_days: u16 = @as(u16, regs.bl) | (@as(u16, regs.bh) << 8);
    out.* = .{
        .days = tdos_days -% TDOS_TO_CPM_DAYS,
        .hour = regs.dh,
        .min = regs.dl,
        .sec = regs.ch,
    };
    if (regs.al == 0) {
        setLocalClockAnchor(out.*, hal.ticks50Hz());
    }
    return regs.al;
}

pub fn pCode(val: u16) Error!u16 {
    try checkAbort();
    const s = activeState();
    if (val == 0xFFFF) return s.return_code;
    s.return_code = val;
    return 0;
}

pub fn pDelay(ticks: u16) Error!u16 {
    if (ticks == 0) return try pDispatch();
    try checkAbort();
    dspchr.delay(ticks);
    try checkAbort();
    return 0;
}

pub fn pDispatch() Error!u16 {
    try checkAbort();
    // Not to the ready queue: a program that polls would always be there, and one
    // that has been interrupted while it computed would never go on.
    dspchr.yieldUser();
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
    if (!logon.mayUseFile(fn_num, fcb)) return 0xFF;
    const sess = try netreq.currentSession();
    const s = activeState();
    var regs: netreq.Regs = .{ .cl = fn_num, .ch = ch };
    try vfs.fcbOp(
        fn_num,
        sess.current_drive,
        sess.user,
        sess.compat,
        &regs,
        fcb,
        if (has_dma_in) &s.dma_buf else null,
        if (has_dma_out) &s.dma_buf else null,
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

fn toBcd(val: u8) u8 {
    return ((val / 10) << 4) | (val % 10);
}

fn isLeapYear(year: u16) bool {
    return (year % 4 == 0) and (year % 100 != 0 or year % 400 == 0);
}

fn dosDateToCpmDays(fdate: u16) ?u16 {
    const month: u8 = @intCast((fdate >> 5) & 0x0F);
    const day: u8 = @intCast(fdate & 0x1F);
    const year_off: u16 = (fdate >> 9) & 0x7F;
    const year: u16 = 1980 + year_off;
    if (month < 1 or month > 12 or day < 1) return null;

    const mdays = [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    const max_day: u8 = if (month == 2 and isLeapYear(year)) 29 else mdays[month - 1];
    if (day > max_day) return null;

    // 1978-01-01 = day 1; 1978 and 1979 are non-leap (730 days) so 1980-01-01 = day 731.
    var days: u32 = 730;
    var y: u16 = 1980;
    while (y < year) : (y += 1) {
        days += if (isLeapYear(y)) 366 else 365;
    }
    var m: u8 = 1;
    while (m < month) : (m += 1) {
        days += if (m == 2 and isLeapYear(year)) 29 else mdays[m - 1];
    }
    days += day;
    if (days > 0xFFFF) return null;
    return @intCast(days);
}

/// `C-102` (`F_TIMEDATE` Read File Date Stamps), matching `TurboDOS86/pcsmp/FILDAT.A`.
pub fn fTimeDate(fcb: *[36]u8) Error!u8 {
    try checkAbort();
    if (!logon.mayUseFile(102, fcb)) return 0xFF;

    var clean_pat: [11]u8 = undefined;
    for (0..11) |i| {
        const ch = fcb[1 + i] & 0x7F;
        if (ch == '?') return 0xFF;
        clean_pat[i] = std.ascii.toUpper(ch);
    }

    fcb[12] = 0;
    @memset(fcb[24..32], 0);

    const cur_drv = try currentDrive();
    const raw_drv = fcb[0] & 0x7F;
    const drv: u8 = if (raw_drv == 0)
        (cur_drv & 0x0F)
    else if (raw_drv <= 16)
        raw_drv - 1
    else
        return 0xFF;

    const user = try currentUser();
    if (user == 0) {
        var rec: [128]u8 = @splat(0);
        rec[0] = 0;
        rec[1] = 0;
        rec[2] = 0x07; // normal + hidden + system (exclude dir/vol)
        @memcpy(rec[3..14], &clean_pat);
        rec[22] = 0xFF;
        rec[23] = 0xFF;

        if (vfs.fatdirFind(drv, &rec)) |al| {
            if (al == 0) {
                if ((rec[13] & 0x18) != 0) return 0xFF;
                const ftime = @as(u16, rec[14]) | (@as(u16, rec[15]) << 8);
                const fdate = @as(u16, rec[16]) | (@as(u16, rec[17]) << 8);
                const hour: u8 = @intCast((ftime >> 11) & 0x1F);
                const min: u8 = @intCast((ftime >> 5) & 0x3F);
                if (dosDateToCpmDays(fdate)) |days| {
                    if (hour < 24 and min < 60) {
                        fcb[28] = @truncate(days);
                        fcb[29] = @truncate(days >> 8);
                        fcb[30] = toBcd(hour);
                        fcb[31] = toBcd(min);
                    }
                }
                return 0;
            }
            if (al == 0xFF) return 0xFF;
        } else |err| {
            if (isAbortError(err)) return err;
        }
    }

    var tmp_fcb: [36]u8 = @splat(0);
    tmp_fcb[0] = fcb[0];
    @memcpy(tmp_fcb[1..12], &clean_pat);
    const rc = fSearchFirst(&tmp_fcb) catch |err| {
        if (isAbortError(err)) return err;
        return 0xFF;
    };
    return if (rc <= 3) 0 else 0xFF;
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
        .unit = if (netreq.has_network) link_v3.myNode() else 0,
        .version = 0x14,
        .priv = if (sess.privileged) 0x80 else 0x00,
        .logged_on = @intFromBool(sess.logged_on),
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
        return switch (err) {
            error.NetworkError, error.LinkDown, error.PeerCrashed, error.PeerRestarted, error.TxFailed => 0xFFFE,
            else => 0xFFFF,
        };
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
    if (logon.hasLoggedOff()) return 0xFF;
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

/// Directories, and what the module `FATDIR` changes, belong to user 0. The
/// file systems don't know who asks, so others are refused here.
fn mayChangeDirectories() Error!bool {
    const s = try netreq.currentSession();
    return s.privileged or s.user == 0;
}

pub fn tdosMkdir(path: []const u8) Error!u16 {
    try checkAbort();
    if (!try mayChangeDirectories()) return 0xFF;
    return try vfs.mkdir((try netreq.currentSession()).current_drive, path);
}

pub fn tdosRmdir(path: []const u8) Error!u16 {
    try checkAbort();
    if (!try mayChangeDirectories()) return 0xFF;
    return try vfs.rmdir((try netreq.currentSession()).current_drive, path);
}

pub fn tdosOpenLen(fcb: *[36]u8) Error!u16 {
    try checkAbort();
    if (!logon.mayUseFile(15, fcb)) return 0xFF;
    const sess = try netreq.currentSession();
    return try vfs.openLen(sess.current_drive, sess.user, sess.compat, fcb);
}

pub fn tdosMakeLen(fcb: *[36]u8) Error!u16 {
    try checkAbort();
    if (!logon.mayUseFile(22, fcb)) return 0xFF;
    const sess = try netreq.currentSession();
    return try vfs.makeLen(sess.current_drive, sess.user, sess.compat, fcb);
}

pub fn tdosSetLen(fcb: *[36]u8) Error!u16 {
    try checkAbort();
    if (!logon.mayUseFile(47, fcb)) return 0xFF;
    return try vfs.setLen((try netreq.currentSession()).current_drive, fcb);
}

pub fn tdosGetLen(fcb: *[36]u8) Error!u16 {
    try checkAbort();
    if (!logon.mayUseFile(47, fcb)) return 0xFF;
    return try vfs.getLen((try netreq.currentSession()).current_drive, fcb);
}

pub fn tdosLockDrive(drv: u8, dh: u8) Error!u16 {
    try checkAbort();
    if (drv >= 16) return 0xFF;
    const lock = switch (dh) {
        0xFF => true,
        0x00 => false,
        else => return 0xFF,
    };
    return try vfs.lockDrive(drv, lock);
}

pub fn tdosRebuildMap(drv: u8) Error!u16 {
    try checkAbort();
    if (drv >= 16) return 0xFF;
    if (!netreq.isPrivileged()) return 0xFF;
    return try vfs.rebuildMap(drv);
}

pub fn tdosFlushBuffers(drv: u8, dh: u8) Error!u16 {
    try checkAbort();
    if (drv >= 16) return 0xFF;
    return try vfs.flushBuffers(drv, dh);
}

pub fn tdosReorgDir(drv: u8) Error!u16 {
    try checkAbort();
    if (drv >= 16) return 0xFF;
    if (!netreq.isPrivileged()) return 0xFF;
    return try vfs.reorgDir(drv);
}

pub fn tdosUserFunc(req: *TdosUserFunc, buf: ?*[128]u8) Error!u16 {
    return tdosUserFuncWithMem(req, buf, null);
}

const use_diskio_bounce_mutex = !builtin.is_test and vfs.has_disk;
const DiskioBounce = if (vfs.has_disk) struct {
    var buf: [8 * 512]u8 = undefined;
    var mutex = if (use_diskio_bounce_mutex) dspchr.Semaphore.init(1) else struct {}{};
} else struct {};

fn lockDiskioBounce() void {
    if (comptime use_diskio_bounce_mutex) {
        DiskioBounce.mutex.wait();
    }
}

fn unlockDiskioBounce() void {
    if (comptime use_diskio_bounce_mutex) {
        DiskioBounce.mutex.signal();
    }
}

noinline fn diskioReadSectorsUser(req: *TdosUserFunc, buf: ?*[128]u8, user_mem: ?UserMem) Error!u16 {
    if (!(try netreq.currentSession()).privileged) {
        req.ax_out = 6;
        return 6;
    }
    const b = buf orelse {
        req.ax_out = 0xFF;
        return 0xFF;
    };
    const mem = user_mem orelse {
        req.ax_out = 0xFF;
        return 0xFF;
    };
    var sreq: DiskIoSectorReq = undefined;
    @memcpy(std.mem.asBytes(&sreq), b);
    if (sreq.sector_count < 1 or sreq.sector_count > 8) {
        req.ax_out = 0xFF;
        return 0xFF;
    }
    const count: usize = sreq.sector_count;
    const byte_len: usize = count * 512;
    if (sreq.data_ptr == 0 or !mem.isValidUserRange(sreq.data_ptr, byte_len)) {
        req.ax_out = 0xFF;
        return 0xFF;
    }
    _ = std.math.add(u64, sreq.lba, @as(u64, count)) catch {
        req.ax_out = 5;
        return 5;
    };
    lockDiskioBounce();
    defer unlockDiskioBounce();
    const slice = DiskioBounce.buf[0..byte_len];
    vfs.rawDiskRead(sreq.dev_idx, sreq.lba, count, slice) catch |err| {
        const rc: u16 = switch (err) {
            error.InvalidDevice, error.InvalidBufferSize => 0xFF,
            else => 5,
        };
        req.ax_out = rc;
        return rc;
    };
    if (!mem.copyToUser(sreq.data_ptr, slice)) {
        req.ax_out = 0xFF;
        return 0xFF;
    }
    req.ax_out = 0;
    return 0;
}

noinline fn diskioWriteSectorsUser(req: *TdosUserFunc, buf: ?*[128]u8, user_mem: ?UserMem) u16 {
    const b = buf orelse {
        req.ax_out = 0xFF;
        return 0xFF;
    };
    const mem = user_mem orelse {
        req.ax_out = 0xFF;
        return 0xFF;
    };
    var sreq: DiskIoSectorReq = undefined;
    @memcpy(std.mem.asBytes(&sreq), b);
    if (sreq.sector_count < 1 or sreq.sector_count > 8) {
        req.ax_out = 0xFF;
        return 0xFF;
    }
    if (sreq.drv_idx >= 16 and sreq.drv_idx != 0xFF) {
        req.ax_out = 0xFF;
        return 0xFF;
    }
    const count: usize = sreq.sector_count;
    const byte_len: usize = count * 512;
    if (sreq.data_ptr == 0 or !mem.isValidUserRange(sreq.data_ptr, byte_len)) {
        req.ax_out = 0xFF;
        return 0xFF;
    }
    _ = std.math.add(u64, sreq.lba, @as(u64, count)) catch {
        req.ax_out = 5;
        return 5;
    };
    lockDiskioBounce();
    defer unlockDiskioBounce();
    const slice = DiskioBounce.buf[0..byte_len];
    if (!mem.copyFromUser(slice, sreq.data_ptr)) {
        req.ax_out = 0xFF;
        return 0xFF;
    }
    vfs.rawDiskWrite(sreq.dev_idx, sreq.drv_idx, sreq.lba, count, slice) catch |err| {
        const rc: u16 = switch (err) {
            error.Busy => 3,
            error.ReadOnly => 4,
            error.IoError, error.NotReady, error.OutOfBounds, error.Unsupported => 5,
            error.InvalidDevice => 0xFF,
        };
        req.ax_out = rc;
        return rc;
    };
    req.ax_out = 0;
    return 0;
}

noinline fn tdosUserFuncWithMem(req: *TdosUserFunc, buf: ?*[128]u8, user_mem: ?UserMem) Error!u16 {
    try checkAbort();
    if (logon.hasLoggedOff()) {
        req.ax_out = 0xFF;
        return 0xFF;
    }
    if (req.route_ch == 0x00) {
        req.bx_out = 0;
        req.cx_out = 0;
        req.dx_out = 0;
        if (req.func_bl == 0) {
            if (buf) |b| {
                if (std.mem.eql(u8, b[0..8], "PCPOWER ")) {
                    req.ax_out = 1;
                    return 1;
                }
                if (std.mem.eql(u8, b[0..8], "CONCTL  ")) {
                    req.ax_out = 16;
                    return 16;
                }
                if (std.mem.eql(u8, b[0..8], "SESCTL  ")) {
                    req.ax_out = 32;
                    return 32;
                }
                if (comptime vfs.has_disk) {
                    if (std.mem.eql(u8, b[0..8], "DISKIO  ")) {
                        req.ax_out = 48;
                        return 48;
                    }
                }
                if (std.mem.eql(u8, b[0..8], drvtbl.NAME)) {
                    req.ax_out = drvtbl.MODULE_BASE;
                    return drvtbl.MODULE_BASE;
                }
                if (flsmgr.enabled and std.mem.eql(u8, b[0..8], flsmgr.NAME)) {
                    req.ax_out = flsmgr.MODULE_BASE;
                    return flsmgr.MODULE_BASE;
                }
                if (cpumgr.enabled and std.mem.eql(u8, b[0..8], cpumgr.NAME)) {
                    req.ax_out = cpumgr.MODULE_BASE;
                    return cpumgr.MODULE_BASE;
                }
                if (svcmgr.enabled and std.mem.eql(u8, b[0..8], "SVCCTL  ")) {
                    req.ax_out = svcmgr.MODULE_BASE;
                    return svcmgr.MODULE_BASE;
                }
            }
            req.ax_out = 0;
            return 0;
        }
        switch (req.func_bl) {
            drvtbl.MODULE_BASE...drvtbl.MODULE_BASE + 2 => |bl| {
                req.ax_out = if (buf) |b| try drvtbl.call(bl - drvtbl.MODULE_BASE, req.arg_bh, b) else 0xFF;
                return req.ax_out;
            },
            flsmgr.MODULE_BASE...flsmgr.MODULE_BASE + 2 => |bl| {
                req.ax_out = 0xFF;
                if (comptime flsmgr.enabled) {
                    if (buf != null and user_mem != null) req.ax_out = try flsmgr.call(bl - flsmgr.MODULE_BASE, buf.?, user_mem.?);
                }
                return req.ax_out;
            },
            cpumgr.MODULE_BASE...cpumgr.MODULE_BASE + 2 => |bl| {
                req.ax_out = 0xFF;
                if (comptime cpumgr.enabled) {
                    if (buf) |b| req.ax_out = try cpumgr.call(bl - cpumgr.MODULE_BASE, b);
                }
                return req.ax_out;
            },
            1 => {
                req.ax_out = 0;
                return 0;
            },
            2 => {
                if (!netreq.isPrivileged()) {
                    req.ax_out = 0xFF;
                    return 0xFF;
                }
                if (svcmgr.enabled) svcmgr.stopAll();
                session.shutdownAll();
                if (comptime flsmgr.enabled) flsmgr.stop();
                if (comptime cpumgr.enabled) cpumgr.stop();
                hal.shutdown();
            },
            16 => {
                const b = buf orelse {
                    req.ax_out = 0xFF;
                    return 0xFF;
                };
                var st = conmgr.getStatus();
                if (conrdr.enabled) st.redirected = conrdr.flags();
                @memcpy(b, std.mem.asBytes(&st));
                req.ax_out = 0;
                return 0;
            },
            17 => {
                if (req.arg_bh == 1) {
                    conmgr.clearProgramMode();
                } else {
                    const flags: u32 = if (buf) |b|
                        std.mem.readInt(u32, b[0..4], .little)
                    else
                        @as(u32, req.dx);
                    conmgr.setProgramMode(vterm.ConsoleMode.fromFlags(flags));
                }
                req.ax_out = 0;
                return 0;
            },
            18 => {
                const flags: u32 = if (buf) |b|
                    std.mem.readInt(u32, b[0..4], .little)
                else
                    @as(u32, req.dx);
                conmgr.setSessionMode(vterm.ConsoleMode.fromFlags(flags));
                req.ax_out = 0;
                return 0;
            },
            19 => {
                conmgr.setAttentionChar(@truncate(req.dx));
                req.ax_out = 0;
                return 0;
            },
            20 => {
                // To the screen, also when the output of the program goes to a file.
                req.ax_out = 0xFF;
                const b = buf orelse return 0xFF;
                if (req.dx > b.len) return 0xFF;
                conmgr.writeStr(b[0..req.dx]);
                req.ax_out = 0;
                return 0;
            },
            21 => {
                // From the keyboard, also when the input of the program comes from a file.
                req.ax_out = try conmgr.readKeyboard();
                return 0;
            },
            32 => {
                const b = buf orelse {
                    req.ax_out = 0xFF;
                    return 0xFF;
                };
                var list: session.SesCtlList = .{};
                session.fillList(&list, req.dx);
                @memcpy(b, std.mem.asBytes(&list));
                req.ax_out = 0;
                return 0;
            },
            33 => {
                const make_fg = (req.arg_bh == 1);
                // Not from afar: `make_fg` changes the machine's own console, and
                // the new session has the user of `AUTUSR`.
                if (session.isCurrentTerminal() and (make_fg or !netreq.isPrivileged())) {
                    req.ax_out = 0xFF;
                    return 0xFF;
                }
                const s = session.spawn(make_fg) catch {
                    req.ax_out = 0xFF;
                    return 0xFF;
                };
                req.bx_out = s.id;
                req.ax_out = 0;
                return 0;
            },
            34 => {
                const ok = session.switchFocus(req.dx);
                const rc: u16 = if (ok) 0 else 0xFF;
                req.ax_out = rc;
                return rc;
            },
            35 => {
                if (!session.mayEnd(req.dx)) {
                    req.ax_out = 3;
                    return 3;
                }
                const rc: u16 = switch (session.requestEnd(req.dx)) {
                    .ok => 0,
                    .last_session => 1,
                    .timeout => 2,
                    .not_found => 0xFF,
                };
                req.ax_out = rc;
                return rc;
            },
            36 => {
                const b = (if (netreq.isPrivileged()) buf else null) orelse {
                    req.ax_out = 0xFF;
                    return 0xFF;
                };
                if (req.arg_bh == 0) {
                    const n: usize = @min(@as(usize, b[0]), 127);
                    const accepted = session.ptyFeedRx(req.dx, b[1 .. 1 + n]) orelse {
                        req.ax_out = 0xFF;
                        return 0xFF;
                    };
                    req.bx_out = @intCast(accepted);
                    req.ax_out = 0;
                    return 0;
                } else if (req.arg_bh == 1) {
                    const max_n: usize = @min(@as(usize, b[0]), 127);
                    const got = session.ptyReadTx(req.dx, b[1 .. 1 + max_n]) orelse {
                        req.ax_out = 0xFF;
                        return 0xFF;
                    };
                    b[0] = @intCast(got);
                    req.bx_out = @intCast(got);
                    req.ax_out = 0;
                    return 0;
                } else {
                    req.ax_out = 0xFF;
                    return 0xFF;
                }
            },
            48 => {
                if (comptime !vfs.has_disk) {
                    req.ax_out = 0xFF;
                    return 0xFF;
                }
                const b = buf orelse {
                    req.ax_out = 0xFF;
                    return 0xFF;
                };
                req.bx_out = @intCast(vfs.diskCount());
                const dev_idx: usize = req.dx;
                if (vfs.diskInfo(dev_idx)) |info| {
                    const dev_u8: u8 = @intCast(info.index);
                    const out: DiskDevInfo = .{
                        .dev_idx = dev_u8,
                        .read_only = if (info.read_only) 1 else 0,
                        .busy = if (vfs.diskHasOpenFiles(dev_u8)) 1 else 0,
                        .name_len = info.name_len,
                        .sector_size = info.sector_size,
                        .sector_count = info.sector_count,
                        .name = info.name,
                    };
                    @memcpy(b, std.mem.asBytes(&out));
                    req.ax_out = 0;
                    return 0;
                }
                req.ax_out = 0xFF;
                return 0xFF;
            },
            49 => {
                if (comptime !vfs.has_disk) {
                    req.ax_out = 0xFF;
                    return 0xFF;
                }
                const b = buf orelse {
                    req.ax_out = 0xFF;
                    return 0xFF;
                };
                const drv: u8 = @truncate(req.dx);
                if (drv < 16 and vfs.isLocalDrive(drv)) {
                    if (vfs.localDriveGeom(drv)) |geom| {
                        const dinfo = vfs.diskInfo(geom.dev_idx);
                        const out: LocalDriveInfo = .{
                            .drv_idx = drv,
                            .dev_idx = geom.dev_idx,
                            .is_mounted = if (geom.is_mounted) 1 else 0,
                            .hw_ro = if (dinfo != null and geom.hw_ro) 1 else 0,
                            .sw_ro = if (vfs.isDriveRo(drv)) 1 else 0,
                            .busy = if (geom.busy) 1 else 0,
                            .fat_type = geom.fat_type,
                            .sec_per_clus = geom.sec_per_clus,
                            .part_sel = geom.part_sel,
                            .sector_size = if (dinfo) |di| di.sector_size else 512,
                            .part_lba = geom.part_lba,
                            .part_sectors = geom.part_sectors,
                            .dev_sectors = if (dinfo) |di| di.sector_count else 0,
                        };
                        @memcpy(b, std.mem.asBytes(&out));
                        req.ax_out = 0;
                        return 0;
                    }
                }
                req.ax_out = 0xFF;
                return 0xFF;
            },
            50 => {
                if (comptime !vfs.has_disk) {
                    req.ax_out = 0xFF;
                    return 0xFF;
                } else {
                    return try diskioReadSectorsUser(req, buf, user_mem);
                }
            },
            51 => {
                if (comptime !vfs.has_disk) {
                    req.ax_out = 0xFF;
                    return 0xFF;
                } else {
                    if (!(try netreq.currentSession()).privileged) {
                        req.ax_out = 6;
                        return 6;
                    }
                    return diskioWriteSectorsUser(req, buf, user_mem);
                }
            },
            52 => {
                if (comptime !vfs.has_disk) {
                    req.ax_out = 0xFF;
                    return 0xFF;
                }
                if (!(try netreq.currentSession()).privileged) {
                    req.ax_out = 6;
                    return 6;
                }
                var dev_idx: u8 = 0;
                var drv_idx: u8 = 0xFF;
                if (req.arg_bh == 0) {
                    dev_idx = @truncate(req.dx);
                    drv_idx = 0xFF;
                } else if (req.arg_bh == 1) {
                    drv_idx = @truncate(req.dx);
                    const geom = vfs.localDriveGeom(drv_idx) orelse {
                        req.ax_out = 0xFF;
                        return 0xFF;
                    };
                    dev_idx = geom.dev_idx;
                } else {
                    req.ax_out = 0xFF;
                    return 0xFF;
                }
                vfs.rawDiskFlushInvalidate(dev_idx, drv_idx) catch |err| {
                    const rc: u16 = switch (err) {
                        error.Busy => 3,
                        error.ReadOnly => 4,
                        error.IoError, error.NotReady, error.OutOfBounds, error.Unsupported => 5,
                        error.InvalidDevice => 0xFF,
                    };
                    req.ax_out = rc;
                    return rc;
                };
                req.ax_out = 0;
                return 0;
            },
            else => {
                const rc = if (svcmgr.enabled) try serviceFunc(req, buf) else 0xFF;
                req.ax_out = rc;
                return rc;
            },
        }
    }
    // `FATDIR` has base 1 on every server: make, remove, set attributes, rename. It
    // takes these requests on every way to it, not only on that of a drive.
    const changes = switch (req.func_bl) {
        4, 5, 8 => true,
        7 => req.dx >> 8 != 0,
        else => false,
    };
    if (changes and !try mayChangeDirectories()) {
        req.ax_out = 0xFF;
        return 0xFF;
    }
    if ((req.route_ch & 0xF0) == 0x10) {
        const drv = req.route_ch & 0x0F;
        if (vfs.isLocalDrive(drv)) {
            const res = try vfs.localUserFunc(drv, req.func_bl, req.dx, buf);
            req.ax_out = res.al;
            req.bx_out = @as(u16, res.bl) | (@as(u16, res.bh) << 8);
            req.cx_out = @as(u16, res.cl) | (@as(u16, res.ch) << 8);
            req.dx_out = @as(u16, res.dl) | (@as(u16, res.dh) << 8);
            return res.al;
        }
    }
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

/// Functions 242 to 244: IPv4 and ARP frames for the program that has claimed
/// the network card. `block` is the address of its parameters.
noinline fn frameCall(func: usize, block: usize, mem: UserMem) DispatchOutcome {
    const res: netfrm.Result = blk: {
        if (func == 242) {
            var ctl: netfrm.Control = undefined;
            if (!mem.copyFromUser(std.mem.asBytes(&ctl), block)) break :blk .bad_parameter;
            const had_it = netfrm.isOwner();
            const res = netfrm.control(&ctl, netreq.isPrivileged());
            if (socmgr.enabled and had_it and !netfrm.isOwner()) socmgr.providerGone();
            if (res != .no_interface and res != .bad_parameter and
                !mem.copyToUser(block, std.mem.asBytes(&ctl))) break :blk .bad_parameter;
            break :blk res;
        }
        if (!netfrm.isOwner()) break :blk .not_owner;
        var io: netfrm.Transfer = undefined;
        if (!mem.copyFromUser(std.mem.asBytes(&io), block)) break :blk .bad_parameter;
        if (func == 243) {
            if (io.len < netfrm.MAX_FRAME) break :blk .bad_parameter;
            checkAbort() catch return abortWithCleanup();
            const frame = netfrm.next(io.wait);
            checkAbort() catch return abortWithCleanup();
            const f = frame orelse return .{ .ok = 0 };
            defer netfrm.drop();
            return if (mem.copyToUser(io.buf, f)) .{ .ok = @intCast(f.len) } else .{ .ok = netfrm.Result.bad_parameter.value() };
        }
        var buf: [netfrm.MAX_FRAME]u8 = undefined;
        if (io.len > buf.len or !mem.copyFromUser(buf[0..io.len], io.buf)) break :blk .bad_parameter;
        break :blk netfrm.send(&buf, io.len);
    };
    return .{ .ok = res.value() };
}

/// Function 267: `len` random bytes (`random`). 0xFF: there are none yet.
fn randomCall(address: usize, len: usize, mem: UserMem) DispatchOutcome {
    if (len == 0 or len > random.MAX_LEN) return .{ .ok = 0xFFFF };
    var buf: [random.MAX_LEN]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    if (!random.fill(buf[0..len])) return .{ .ok = 0xFF };
    return .{ .ok = if (mem.copyToUser(address, buf[0..len])) 0 else 0xFFFF };
}

/// Functions 263 and 264: TCP connections (`socmgr`).
fn socketCall(func: usize, a0: usize, mem: UserMem) DispatchOutcome {
    if (func == 264) return .{ .ok = socmgr.providerCall(a0, mem) };
    const res = socmgr.programCall(a0, mem) catch |err|
        return if (isAbortError(err)) abortWithCleanup() else .{ .ok = -4 };
    return .{ .ok = res };
}

/// Functions 256 to 261: files by path and handle (`filecall`).
noinline fn pathCall(func: usize, a0: usize, a1: usize, a2: usize, mem: UserMem) DispatchOutcome {
    const res = filecall.call(func, a0, a1, a2, mem) catch return abortWithCleanup();
    return .{ .ok = res };
}

/// Function 265: waits for several things (`waitmgr`).
fn waitCall(a0: usize, a1: usize, a2: usize, mem: UserMem) DispatchOutcome {
    const res = waitmgr.call(a0, a1, a2, mem) catch |err|
        return if (isAbortError(err)) abortWithCleanup() else .{ .ok = -4 };
    return .{ .ok = res };
}

/// Module `SVCCTL`, functions from its base:
///
/// - +0: entry of service `dx` (`svcmgr.SvcEntry`) in the buffer
/// - +1: start (`bh` = 0), stop (1) or restart (2) service `dx`
/// - +2: log of service `bh` (0xFF: the manager's) from the position in the
///   first 4 bytes of the buffer. Returns the next position, the number of
///   bytes and up to 123 bytes
/// - +3: for a service itself: report ready (`bh` = 1), or only ask (0).
///   `bx` = 1 when it should stop
/// - +4: driver `dx` that came from a file (`drvmgr.Entry`) in the buffer
/// - +5: start driver `dx`
fn serviceFunc(req: *TdosUserFunc, buf: ?*[128]u8) Error!u16 {
    switch (req.func_bl -% svcmgr.MODULE_BASE) {
        0 => {
            const b = buf orelse return 0xFF;
            var entry: svcmgr.SvcEntry = .{};
            if (!svcmgr.fillEntry(req.dx, &entry)) return 0xFF;
            b.* = std.mem.asBytes(&entry).*;
        },
        1 => return try svcmgr.control(req.arg_bh, req.dx),
        2 => {
            const b = buf orelse return 0xFF;
            var next: u32 = 0;
            const n = svcmgr.readLog(req.arg_bh, std.mem.readInt(u32, b[0..4], .little), b[5..], &next) orelse return 0xFF;
            std.mem.writeInt(u32, b[0..4], next, .little);
            b[4] = @intCast(n);
        },
        3 => req.bx_out = @intFromBool(svcmgr.ownStatus(req.arg_bh == 1) orelse return 0xFF),
        4 => {
            const b = buf orelse return 0xFF;
            var entry: drvmgr.Entry = undefined;
            if (!drvmgr.enabled or !drvmgr.entry(req.dx, &entry)) return 0xFF;
            b.* = std.mem.asBytes(&entry).*;
        },
        5 => return if (drvmgr.enabled) try drvmgr.startByName(req.dx) else 0xFF,
        else => return 0xFF,
    }
    return 0;
}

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

/// `P_CLI`: 0xFF when too many lines wait already, 0xFFFF when the line is too long.
noinline fn sendLine(address: usize, mem: UserMem) DispatchOutcome {
    var buf: [cmdint.MAX_LINE_LEN + 1]u8 = undefined;
    if (!readUserCString(address, &buf, mem)) return .{ .ok = 0xFFFF };
    const line = std.mem.sliceTo(&buf, 0);
    return .{ .ok = if (cmdint.sendCommandLine(line)) 0 else 0xFF };
}

pub const DispatchOutcome = union(enum) {
    ok: isize,
    terminated,
    aborted,
};

noinline fn syscallReadStr(a0: usize, mem: UserMem) DispatchOutcome {
    var hdr: [2]u8 = undefined;
    if (!mem.copyFromUser(&hdr, a0)) return .{ .ok = 0xFFFF };
    const addr_len = std.math.add(usize, a0, 1) catch return .{ .ok = 0xFFFF };
    const addr_buf = std.math.add(usize, a0, 2) catch return .{ .ok = 0xFFFF };
    const maxlen: usize = @min(@as(usize, hdr[0]), 254);
    var line: [254]u8 = undefined;
    const n = cReadStr(line[0..maxlen]) catch |err| {
        return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF };
    };
    const len_byte: [1]u8 = .{@intCast(n)};
    if (!mem.copyToUser(addr_len, &len_byte)) return .{ .ok = 0xFFFF };
    if (n > 0 and !mem.copyToUser(addr_buf, line[0..n])) return .{ .ok = 0xFFFF };
    return .{ .ok = 0 };
}

noinline fn syscallFcb(fn_num: u8, a0: usize, mem: UserMem) DispatchOutcome {
    const s = activeState();
    var fcb: [36]u8 = undefined;
    if (!mem.copyFromUser(&fcb, a0)) return .{ .ok = 0xFFFF };

    const needs_dma_in = (fn_num == 21 or fn_num == 34 or fn_num == 40);
    const sends_dma_out = (fn_num == 17 or fn_num == 18 or fn_num == 20 or fn_num == 33);

    if (needs_dma_in) {
        if (!mem.copyFromUser(&s.dma_buf, s.user_dma_addr)) return .{ .ok = 0xFFFF };
    }

    const ch: u8 = if (fn_num == 42 or fn_num == 43) s.last_lock_count_m1 else 0;
    const al = callFcb(fn_num, &fcb, needs_dma_in, sends_dma_out, ch) catch |err| {
        return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFF };
    };

    if (!mem.copyToUser(a0, &fcb)) return .{ .ok = 0xFFFF };
    const should_copy_dma_out = switch (fn_num) {
        17, 18 => al != 0xFF,
        20, 33 => al == 0,
        else => false,
    };
    if (should_copy_dma_out) {
        if (!mem.copyToUser(s.user_dma_addr, &s.dma_buf)) return .{ .ok = 0xFFFF };
    }
    return .{ .ok = al };
}

noinline fn syscallPathOp(func: usize, a0: usize, mem: UserMem) DispatchOutcome {
    var path_buf: [128]u8 = undefined;
    if (!readUserCString(a0, &path_buf, mem)) return .{ .ok = 0xFFFF };
    const path_len = std.mem.indexOfScalar(u8, &path_buf, 0) orelse path_buf.len;
    const path = path_buf[0..path_len];
    const res = switch (func) {
        232 => tdosChdir(path),
        234 => tdosMkdir(path),
        else => tdosRmdir(path),
    } catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFF };
    return .{ .ok = @intCast(res) };
}

noinline fn syscallUserFunc(a0: usize, mem: UserMem) DispatchOutcome {
    var req: TdosUserFunc = undefined;
    if (!mem.copyFromUser(std.mem.asBytes(&req), a0)) return .{ .ok = 0xFFFF };
    var buf: [128]u8 = @splat(0);
    const has_buf = (req.buf_ptr != 0);
    if (has_buf and !mem.copyFromUser(&buf, req.buf_ptr)) return .{ .ok = 0xFFFF };
    const res = tdosUserFuncWithMem(&req, if (has_buf) &buf else null, mem) catch |err| {
        return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF };
    };
    if (has_buf and !mem.copyToUser(req.buf_ptr, &buf)) return .{ .ok = 0xFFFF };
    if (!mem.copyToUser(a0, std.mem.asBytes(&req))) return .{ .ok = 0xFFFF };
    return .{ .ok = @intCast(res) };
}

pub noinline fn dispatchSyscall(func: usize, a0: usize, a1: usize, a2: usize, mem: UserMem) DispatchOutcome {
    if (func == 0) {
        // What `main` of a native program returned, unless C-108 set a code.
        if (a0 != 0 and lastReturnCode() == 0) setReturnCode(@truncate(a0));
        return .terminated;
    }

    conmgr.checkAttention() catch {
        return abortWithCleanup();
    };

    const outcome: DispatchOutcome = switch (func) {
        1 => .{ .ok = cRead() catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF } },
        2 => blk: {
            cWrite(@truncate(a0)) catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF };
            break :blk .{ .ok = 0 };
        },
        3 => .{ .ok = cRawRead() catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF } },
        4 => blk: {
            cRawWrite(@truncate(a0)) catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF };
            break :blk .{ .ok = 0 };
        },
        5 => .{ .ok = 0 },
        6 => .{ .ok = cRawIo(@truncate(a0)) catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF } },
        9 => blk: {
            const delim = activeState().string_delim;
            var off: usize = 0;
            while (true) : (off += 1) {
                const addr = std.math.add(usize, a0, off) catch break :blk .{ .ok = 0xFFFF };
                var b: [1]u8 = undefined;
                if (!mem.copyFromUser(&b, addr)) break :blk .{ .ok = 0xFFFF };
                if (b[0] == delim) break;
                cWrite(b[0]) catch return abortWithCleanup();
            }
            break :blk .{ .ok = 0 };
        },
        10 => syscallReadStr(a0, mem),
        11 => .{ .ok = cStat() catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF } },
        12 => .{ .ok = @intCast(sBdosVer() catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF }) },
        13 => .{ .ok = @intCast(drvAllReset() catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF }) },
        14 => .{ .ok = @intCast(drvSet(@truncate(a0)) catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF }) },
        15, 16, 17, 18, 19, 20, 21, 22, 23, 30, 33, 34, 35, 36, 40, 42, 43 => syscallFcb(@intCast(func), a0, mem),
        24 => .{ .ok = @intCast(drvLoginVec() catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF }) },
        25 => .{ .ok = @intCast(drvGet() catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF }) },
        26 => blk: {
            if (!mem.isValidUserRange(a0, 128)) break :blk .{ .ok = 0xFFFF };
            activeState().user_dma_addr = a0;
            break :blk .{ .ok = 0 };
        },
        28 => .{ .ok = @intCast(drvWriteProtect() catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFF }) },
        29 => .{ .ok = @intCast(drvRoVec() catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF }) },
        31 => if (emu86.enabled) emu86.diskParameterBlock(a0, mem) else .{ .ok = 0xFFFF },
        32 => .{ .ok = @intCast(fUserNum(@truncate(a0)) catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF }) },
        37 => .{ .ok = @intCast(drvReset(@truncate(a0)) catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFF }) },
        46 => blk: {
            _ = drvSpace(@truncate(a0)) catch |err| {
                return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF };
            };
            const s = activeState();
            if (!mem.copyToUser(s.user_dma_addr, s.dma_buf[0..3])) break :blk .{ .ok = 0xFFFF };
            break :blk .{ .ok = 0 };
        },
        102 => blk: {
            var fcb: [36]u8 = undefined;
            if (!mem.copyFromUser(&fcb, a0)) break :blk .{ .ok = 0xFFFF };
            const al = fTimeDate(&fcb) catch |err| {
                return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFF };
            };
            if (!mem.copyToUser(a0, &fcb)) break :blk .{ .ok = 0xFFFF };
            break :blk .{ .ok = al };
        },
        104 => blk: {
            var t: TdosTime = undefined;
            if (!mem.copyFromUser(std.mem.asBytes(&t), a0)) break :blk .{ .ok = 0xFFFF };
            const res = tSet(&t) catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF };
            break :blk .{ .ok = @intCast(res) };
        },
        105 => blk: {
            var t: TdosTime = .{};
            const res = tGet(&t) catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF };
            if (!mem.copyToUser(a0, std.mem.asBytes(&t))) break :blk .{ .ok = 0xFFFF };
            break :blk .{ .ok = @intCast(res) };
        },
        108 => .{ .ok = @intCast(pCode(@truncate(a0)) catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF }) },
        110 => blk: {
            const s = activeState();
            if (a0 == 0xFFFF) break :blk .{ .ok = s.string_delim };
            s.string_delim = @truncate(a0);
            break :blk .{ .ok = 0 };
        },
        141 => .{ .ok = @intCast(pDelay(@truncate(a0)) catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF }) },
        142 => .{ .ok = @intCast(pDispatch() catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF }) },
        150 => blk: {
            if (a0 == 0) {
                cmdint.clearSavedLines();
                break :blk .{ .ok = 0 };
            }
            break :blk sendLine(a0, mem);
        },
        163 => .{ .ok = @intCast(sOsVer() catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF }) },
        230 => blk: {
            var ni: TdosNodeInfo = .{};
            const res = tdosNodeInfo(&ni) catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF };
            if (!mem.copyToUser(a0, std.mem.asBytes(&ni))) break :blk .{ .ok = 0xFFFF };
            break :blk .{ .ok = @intCast(res) };
        },
        231 => blk: {
            var ai: TdosAllocInfo = .{};
            if (!mem.copyFromUser(std.mem.asBytes(&ai), a0)) break :blk .{ .ok = 0xFFFF };
            const res = tdosAllocInfo(&ai) catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF };
            if (!mem.copyToUser(a0, std.mem.asBytes(&ai))) break :blk .{ .ok = 0xFFFF };
            break :blk .{ .ok = @intCast(res) };
        },
        232, 234, 235 => syscallPathOp(func, a0, mem),
        233 => blk: {
            var cwd: TdosCwd = .{};
            if (!mem.copyFromUser(std.mem.asBytes(&cwd)[0..1], a0)) break :blk .{ .ok = 0xFFFF };
            const res = tdosGetcwd(&cwd) catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFF };
            if (!mem.copyToUser(a0, std.mem.asBytes(&cwd))) break :blk .{ .ok = 0xFFFF };
            break :blk .{ .ok = @intCast(res) };
        },
        236, 237, 238, 239 => blk: {
            var fcb: [36]u8 = undefined;
            if (!mem.copyFromUser(&fcb, a0)) break :blk .{ .ok = 0xFFFF };
            const res = switch (func) {
                236 => tdosOpenLen(&fcb),
                237 => tdosMakeLen(&fcb),
                238 => tdosSetLen(&fcb),
                else => tdosGetLen(&fcb),
            } catch |err| return if (isAbortError(err))
                abortWithCleanup()
            else if (err == error.NotImplemented or err == error.NotSupported)
                .{ .ok = 0xFFFF }
            else
                .{ .ok = 0xFF };
            if (!mem.copyToUser(a0, &fcb)) break :blk .{ .ok = 0xFFFF };
            break :blk .{ .ok = @intCast(res) };
        },
        241 => syscallUserFunc(a0, mem),
        242...244 => if (netfrm.enabled) frameCall(func, a0, mem) else .{ .ok = -1 },
        245...247 => .{ .ok = if (ptymgr.enabled) ptymgr.call(func, a0, mem) else -1 },
        248 => .{ .ok = (commgr.call(@truncate(a0 >> 16), @truncate(a0 >> 8), @truncate(a0)) catch |err|
            return if (isAbortError(err)) abortWithCleanup() else .{ .ok = if (a0 >> 16 & 0xFF == 38) 0xFF else 0 }) orelse 0xFFFF },
        254, 255 => .{ .ok = 0xFFFF },
        249 => blk: {
            if (a0 == 0) {
                domgr.cancelAll();
                break :blk .{ .ok = 0 };
            }
            var fcb12: [12]u8 = undefined;
            if (!mem.copyFromUser(&fcb12, a0)) break :blk .{ .ok = 0xFFFF };
            if (logon.hasLoggedOff()) break :blk .{ .ok = 0xFF };
            break :blk .{ .ok = domgr.activate(&fcb12) };
        },
        250 => blk: {
            const al = tdosLockDrive(@truncate(a0), @truncate(a1)) catch |err|
                return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFF };
            break :blk .{ .ok = al };
        },
        251 => blk: {
            const al = tdosRebuildMap(@truncate(a0)) catch |err|
                return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFF };
            break :blk .{ .ok = al };
        },
        252 => blk: {
            const al = tdosFlushBuffers(@truncate(a0), @truncate(a1)) catch |err|
                return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFF };
            break :blk .{ .ok = al };
        },
        253 => blk: {
            const al = tdosReorgDir(@truncate(a0)) catch |err|
                return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFF };
            break :blk .{ .ok = al };
        },
        256...261 => pathCall(func, a0, a1, a2, mem),
        263, 264 => if (socmgr.enabled) socketCall(func, a0, mem) else .{ .ok = -1 },
        266 => blk: {
            var name: [8]u8 = @splat(' ');
            if (a1 != 0 and !mem.copyFromUser(&name, a1)) break :blk .{ .ok = 0xFFFF };
            const done = logon.call(@truncate(a0), &name) catch |err| return if (isAbortError(err)) abortWithCleanup() else .{ .ok = 0xFFFF };
            break :blk .{ .ok = if (done) 0 else 0xFF };
        },
        269 => blk: { // T-17
            if (session.current()) |s| s.warm = if (a0 & 0xFF == 0) .off else .on;
            break :blk .{ .ok = 0 };
        },
        267 => if (random.enabled) randomCall(a0, a1, mem) else .{ .ok = 0xFFFF },
        270 => .{ .ok = commgr.control(a0, a1, a2, netreq.isPrivileged(), mem) },
        268 => .{ .ok = if (usrsup.enabled) usrsup.call(a0, a1, netreq.isPrivileged(), mem) else -1 },
        265 => if (waitmgr.enabled) waitCall(a0, a1, a2, mem) else .{ .ok = -1 },
        262 => if (emu86.enabled) emu86.tFunction(a0, a1, mem) else .{ .ok = 0xFFFF },
        else => .{ .ok = 0xFFFF },
    };
    return outcome;
}

pub fn abortWithCleanup() DispatchOutcome {
    domgr.cancelAll();
    cmdint.clearSavedLines();
    return .aborted;
}

test "local clock anchor, 50Hz tick advance, leap-day rollover, and dosDateToCpmDays round-trip" {
    init();
    defer init();

    // Unanchored clock defaults to 1980-01-01 00:00:00
    try std.testing.expectEqual(vfs.DosDateTime{ .date = 0x0021, .time = 0 }, currentDosDateTimeAt(1234));

    // Invalid HMS is ignored
    setLocalClockAnchor(.{ .days = 1000, .hour = 24, .min = 0, .sec = 0 }, 10);
    try std.testing.expect(!local_clock.valid);
    setLocalClockAnchor(.{ .days = 1000, .hour = 0, .min = 60, .sec = 0 }, 10);
    try std.testing.expect(!local_clock.valid);
    setLocalClockAnchor(.{ .days = 1000, .hour = 0, .min = 0, .sec = 60 }, 10);
    try std.testing.expect(!local_clock.valid);

    // 2024-02-28 => ((44 << 9) | (2 << 5) | 28) = 0x585C
    const feb28_dos: u16 = ((2024 - 1980) << 9) | (2 << 5) | 28;
    const feb28_days = dosDateToCpmDays(feb28_dos).?;
    try std.testing.expectEqual(Ymd{ .year = 2024, .month = 2, .day = 28 }, cpmDaysToYmd(feb28_days));

    // Anchor at 2024-02-28 23:59:50 at tick 5000
    setLocalClockAnchor(.{ .days = feb28_days, .hour = 23, .min = 59, .sec = 50 }, 5000);
    const dt0 = currentDosDateTimeAt(5000);
    try std.testing.expectEqual(feb28_dos, dt0.date);
    try std.testing.expectEqual(@as(u16, (23 << 11) | (59 << 5) | 25), dt0.time);

    // + 250 ticks (5 seconds) -> 2024-02-28 23:59:55 (packed sec = 55 / 2 = 27)
    const dt_5s = currentDosDateTimeAt(5250);
    try std.testing.expectEqual(feb28_dos, dt_5s.date);
    try std.testing.expectEqual(@as(u16, (23 << 11) | (59 << 5) | 27), dt_5s.time);

    // + 1000 ticks (20 seconds) -> leap-day rollover 2024-02-29 00:00:10
    const feb29_dos: u16 = ((2024 - 1980) << 9) | (2 << 5) | 29;
    const dt_leap = currentDosDateTimeAt(6000);
    try std.testing.expectEqual(feb29_dos, dt_leap.date);
    try std.testing.expectEqual(@as(u16, (0 << 11) | (0 << 5) | 5), dt_leap.time);
    try std.testing.expectEqual(@as(?u16, feb28_days + 1), dosDateToCpmDays(dt_leap.date));

    // Multi-day rollover (+ 3 days 1 hour 2 minutes 4 seconds) across tick wraparound
    const anchor_wrap: u64 = std.math.maxInt(u64) - 49;
    setLocalClockAnchor(.{ .days = feb28_days, .hour = 0, .min = 0, .sec = 0 }, anchor_wrap);
    const delta_ticks: u64 = (3 * 86400 + 3600 + 120 + 4) * 50;
    const dt_multi = currentDosDateTimeAt(anchor_wrap +% delta_ticks);
    const mar02_dos: u16 = ((2024 - 1980) << 9) | (3 << 5) | 2;
    try std.testing.expectEqual(mar02_dos, dt_multi.date);
    try std.testing.expectEqual(@as(u16, (1 << 11) | (2 << 5) | 2), dt_multi.time);

    // dosDateToCpmDays round-trip on boundary & standard dates
    const roundtrip_dates = [_]Ymd{
        .{ .year = 1980, .month = 1, .day = 1 },
        .{ .year = 2000, .month = 2, .day = 29 },
        .{ .year = 2024, .month = 2, .day = 29 },
        .{ .year = 2026, .month = 12, .day = 30 },
        .{ .year = 2099, .month = 12, .day = 31 },
    };
    for (roundtrip_dates) |ymd| {
        const packed_date: u16 = ((ymd.year - 1980) << 9) | (@as(u16, ymd.month) << 5) | ymd.day;
        const days = dosDateToCpmDays(packed_date).?;
        try std.testing.expectEqual(ymd, cpmDaysToYmd(days));
        setLocalClockAnchor(.{ .days = days, .hour = 14, .min = 31, .sec = 8 }, 0);
        const out = currentDosDateTimeAt(0);
        try std.testing.expectEqual(packed_date, out.date);
        try std.testing.expectEqual(@as(u16, (14 << 11) | (31 << 5) | 4), out.time);
    }

    // Pre-1980 clamps to 1980-01-01 00:00:00
    setLocalClockAnchor(.{ .days = 1, .hour = 12, .min = 0, .sec = 0 }, 0); // 1978-01-01
    try std.testing.expectEqual(vfs.DosDateTime{ .date = 0x0021, .time = 0 }, currentDosDateTimeAt(0));

    // Year > 2107 clamps year to 2107
    const d2099 = dosDateToCpmDays(((2099 - 1980) << 9) | (1 << 5) | 1).?;
    setLocalClockAnchor(.{ .days = d2099, .hour = 0, .min = 0, .sec = 0 }, 0);
    const ten_years_ticks: u64 = 10 * 365 * 86400 * 50;
    const dt_clamped = currentDosDateTimeAt(ten_years_ticks);
    try std.testing.expectEqual(@as(u16, 2107 - 1980), (dt_clamped.date >> 9) & 0x7F);
}

test "T-41 CONCTL module and endProgramCleanup auto-restore" {
    conmgr.test_vterm = .{};

    var buf: [128]u8 = @splat(0);
    @memcpy(buf[0..8], "CONCTL  ");
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = 0,
    };
    const base = try tdosUserFunc(&req, &buf);
    try std.testing.expectEqual(@as(u16, 16), base);
    try std.testing.expectEqual(@as(u16, 16), req.ax_out);

    // Get initial status (base + 0)
    @memset(&buf, 0);
    req = .{ .route_ch = 0x00, .func_bl = @truncate(base) };
    try std.testing.expectEqual(@as(u16, 0), try tdosUserFunc(&req, &buf));
    const st0 = std.mem.bytesAsValue(vterm.ConCtlStatus, &buf);
    try std.testing.expectEqual(@as(u32, 0x09), st0.effective_mode);
    try std.testing.expectEqual(@as(u8, 0), st0.has_program_override);
    try std.testing.expectEqual(@as(u8, 0x13), st0.atn_char);

    // Set program mode (base + 1)
    @memset(&buf, 0);
    std.mem.writeInt(u32, buf[0..4], 0x02, .little);
    req = .{ .route_ch = 0x00, .func_bl = @truncate(base + 1) };
    try std.testing.expectEqual(@as(u16, 0), try tdosUserFunc(&req, &buf));
    try std.testing.expectEqual(@as(u32, 0x02), conmgr.getStatus().effective_mode);
    try std.testing.expectEqual(@as(u8, 1), conmgr.getStatus().has_program_override);

    // endProgramCleanup restores program override
    endProgramCleanup();
    try std.testing.expectEqual(@as(u32, 0x09), conmgr.getStatus().effective_mode);
    try std.testing.expectEqual(@as(u8, 0), conmgr.getStatus().has_program_override);

    // Set session mode (base + 2) and attention char (base + 3)
    std.mem.writeInt(u32, buf[0..4], 0x08, .little);
    req = .{ .route_ch = 0x00, .func_bl = @truncate(base + 2) };
    try std.testing.expectEqual(@as(u16, 0), try tdosUserFunc(&req, &buf));
    try std.testing.expectEqual(@as(u32, 0x08), conmgr.getStatus().session_mode);

    req = .{ .route_ch = 0x00, .func_bl = @truncate(base + 3), .dx = 0x1B };
    try std.testing.expectEqual(@as(u16, 0), try tdosUserFunc(&req, null));
    try std.testing.expectEqual(@as(u8, 0x1B), conmgr.getStatus().atn_char);
}

test "T-41 SESCTL module lookup, list, spawn, switch, and end" {
    session.init();
    defer {
        setStateProvider(null);
        cmdint.setLineStateProvider(null);
        vfs.setSessionFsProvider(null);
        vfs.setSessionFsIter(null);
        netreq.setSessionProvider(null);
        session.setTestCurrent(null);
    }

    const s1 = try session.create();
    session.setTestCurrent(s1);

    var buf: [128]u8 = @splat(0);
    @memcpy(buf[0..8], "SESCTL  ");
    var req: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = 0,
    };
    const base = try tdosUserFunc(&req, &buf);
    try std.testing.expectEqual(@as(u16, 32), base);
    try std.testing.expectEqual(@as(u16, 32), req.ax_out);

    // List sessions (base + 0): only s1
    @memset(&buf, 0);
    req = .{ .route_ch = 0x00, .func_bl = @truncate(base) };
    try std.testing.expectEqual(@as(u16, 0), try tdosUserFunc(&req, &buf));
    const list0 = std.mem.bytesAsValue(session.SesCtlList, &buf);
    try std.testing.expectEqual(@as(u8, 1), list0.count);
    try std.testing.expectEqual(s1.id, list0.current_id);
    try std.testing.expectEqual(s1.id, list0.entries[0].id);

    // Cannot end the last session (base + 3 -> 1)
    req = .{ .route_ch = 0x00, .func_bl = @truncate(base + 3), .dx = s1.id };
    try std.testing.expectEqual(@as(u16, 1), try tdosUserFunc(&req, null));
    try std.testing.expectEqual(@as(u16, 1), req.ax_out);

    // Spawn background session (base + 1, arg_bh = 0)
    req = .{ .route_ch = 0x00, .func_bl = @truncate(base + 1), .arg_bh = 0 };
    try std.testing.expectEqual(@as(u16, 0), try tdosUserFunc(&req, null));
    const s2_id = req.bx_out;
    try std.testing.expect(s2_id != 0 and s2_id != s1.id);

    // List now shows 2 sessions, s1 has UART focus
    @memset(&buf, 0);
    req = .{ .route_ch = 0x00, .func_bl = @truncate(base) };
    try std.testing.expectEqual(@as(u16, 0), try tdosUserFunc(&req, &buf));
    const list1 = std.mem.bytesAsValue(session.SesCtlList, &buf);
    try std.testing.expectEqual(@as(u8, 2), list1.count);
    try std.testing.expectEqual(s1.id, list1.uart_id);

    // Switch UART focus to s2 (base + 2)
    req = .{ .route_ch = 0x00, .func_bl = @truncate(base + 2), .dx = s2_id };
    try std.testing.expectEqual(@as(u16, 0), try tdosUserFunc(&req, null));

    // List confirms s2 now has UART focus
    @memset(&buf, 0);
    req = .{ .route_ch = 0x00, .func_bl = @truncate(base) };
    try std.testing.expectEqual(@as(u16, 0), try tdosUserFunc(&req, &buf));
    const list2 = std.mem.bytesAsValue(session.SesCtlList, &buf);
    try std.testing.expectEqual(s2_id, list2.uart_id);

    // Switch to unknown session returns 0xFF
    req = .{ .route_ch = 0x00, .func_bl = @truncate(base + 2), .dx = 999 };
    try std.testing.expectEqual(@as(u16, 0xFF), try tdosUserFunc(&req, null));

    // End s2 (base + 3 -> 0)
    req = .{ .route_ch = 0x00, .func_bl = @truncate(base + 3), .dx = s2_id };
    try std.testing.expectEqual(@as(u16, 0), try tdosUserFunc(&req, null));

    // Ending s2 again returns 0xFF (not found)
    req = .{ .route_ch = 0x00, .func_bl = @truncate(base + 3), .dx = s2_id };
    try std.testing.expectEqual(@as(u16, 0xFF), try tdosUserFunc(&req, null));

    // Now s1 is the last session again -> ending s1 returns 1
    req = .{ .route_ch = 0x00, .func_bl = @truncate(base + 3), .dx = s1.id };
    try std.testing.expectEqual(@as(u16, 1), try tdosUserFunc(&req, null));

    session.destroy(s1);
}

test "T-41 DISKIO module lookup, dev/drive info, raw read/write, privilege check, and busy check" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 600;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    // Format minimal FAT12 superfloppy on img
    img[0] = 0xEB;
    img[1] = 0x58;
    img[2] = 0x90;
    std.mem.writeInt(u16, img[11..13], 512, .little);
    img[13] = 1;
    std.mem.writeInt(u16, img[14..16], 1, .little);
    img[16] = 2;
    std.mem.writeInt(u16, img[17..19], 64, .little);
    std.mem.writeInt(u16, img[19..21], total_secs, .little);
    img[21] = 0xF8;
    std.mem.writeInt(u16, img[22..24], 2, .little);
    img[510] = 0x55;
    img[511] = 0xAA;
    img[512 + 0] = 0xF8;
    img[512 + 1] = 0xFF;
    img[512 + 2] = 0xFF;
    @memcpy(img[3 * 512 ..][0..512], img[512..1024]);

    const MockBlk = struct {
        var data: []u8 = &.{};
        var read_only: bool = false;
        var flush_calls: usize = 0;
        fn readSectors(_: usize, lba: u64, count: usize, buf: []u8) vfs.blkdev.Error!void {
            const off: usize = @intCast(lba * 512);
            @memcpy(buf, data[off .. off + count * 512]);
        }
        fn writeSectors(_: usize, lba: u64, count: usize, buf: []const u8) vfs.blkdev.Error!void {
            const off: usize = @intCast(lba * 512);
            @memcpy(data[off .. off + count * 512], buf);
        }
        fn flush(_: usize) vfs.blkdev.Error!void {
            flush_calls += 1;
        }
        fn sectorCount(_: usize) u64 {
            return data.len / 512;
        }
        fn sectorSize(_: usize) u32 {
            return 512;
        }
        fn isReadOnly(_: usize) bool {
            return read_only;
        }
        fn name(_: usize) []const u8 {
            return "vd0";
        }
    };
    MockBlk.data = img;
    MockBlk.read_only = false;
    MockBlk.flush_calls = 0;

    const HostUserMem = struct {
        fn isValidUserRange(addr: usize, len: usize) bool {
            return addr != 0 and len > 0;
        }
        fn copyFromUser(dst: []u8, addr: usize) bool {
            const src: [*]const u8 = @ptrFromInt(addr);
            @memcpy(dst, src[0..dst.len]);
            return true;
        }
        fn copyToUser(addr: usize, src: []const u8) bool {
            const dst: [*]u8 = @ptrFromInt(addr);
            @memcpy(dst[0..src.len], src);
            return true;
        }
    };
    const mem: UserMem = .{
        .isValidUserRange = HostUserMem.isValidUserRange,
        .copyFromUser = HostUserMem.copyFromUser,
        .copyToUser = HostUserMem.copyToUser,
    };

    var cfg = @import("sysgen_par.zig").SysConfig.defaultConfig();
    cfg.dskast[0] = .{ .flag = 0x00, .target = 0x0000 }; // A: local vd0
    vfs.blkdev.reset();
    _ = try vfs.blkdev.register(.{
        .readSectors = MockBlk.readSectors,
        .writeSectors = MockBlk.writeSectors,
        .flush = MockBlk.flush,
        .sectorCount = MockBlk.sectorCount,
        .sectorSize = MockBlk.sectorSize,
        .isReadOnly = MockBlk.isReadOnly,
        .name = MockBlk.name,
    }, 0);
    vfs.fat_fs.resetBlockOps();
    vfs.initFromConfig(cfg);
    vfs.resetRoVector();
    netreq.init();
    const sess = try netreq.currentSession();
    sess.privileged = true;
    sess.drives = cfg.dskast;
    defer {
        vfs.fat_fs.reset();
        vfs.blkdev.reset();
        vfs.resetRoVector();
        netreq.init();
    }

    // 1. Lookup "DISKIO  " -> base 48
    var buf: [128]u8 = @splat(0);
    @memcpy(buf[0..8], "DISKIO  ");
    var req: TdosUserFunc = .{ .route_ch = 0x00, .func_bl = 0 };
    const base = try tdosUserFuncWithMem(&req, &buf, mem);
    try std.testing.expectEqual(@as(u16, 48), base);
    try std.testing.expectEqual(@as(u16, 48), req.ax_out);

    // 2. Device info (48)
    @memset(&buf, 0);
    req = .{ .route_ch = 0x00, .func_bl = 48, .dx = 0 };
    try std.testing.expectEqual(@as(u16, 0), try tdosUserFuncWithMem(&req, &buf, mem));
    try std.testing.expectEqual(@as(u16, 1), req.bx_out);
    const dinfo = std.mem.bytesAsValue(DiskDevInfo, &buf);
    try std.testing.expectEqual(@as(u8, 0), dinfo.dev_idx);
    try std.testing.expectEqual(@as(u32, 512), dinfo.sector_size);
    try std.testing.expectEqual(@as(u64, total_secs), dinfo.sector_count);
    try std.testing.expectEqualStrings("vd0", dinfo.name[0..dinfo.name_len]);

    // Invalid device -> 0xFF, bx_out still reports diskCount() = 1
    req = .{ .route_ch = 0x00, .func_bl = 48, .dx = 5 };
    try std.testing.expectEqual(@as(u16, 0xFF), try tdosUserFuncWithMem(&req, &buf, mem));
    try std.testing.expectEqual(@as(u16, 1), req.bx_out);

    // 3. Local drive info (49)
    @memset(&buf, 0);
    req = .{ .route_ch = 0x00, .func_bl = 49, .dx = 0 };
    try std.testing.expectEqual(@as(u16, 0), try tdosUserFuncWithMem(&req, &buf, mem));
    const linfo = std.mem.bytesAsValue(LocalDriveInfo, &buf);
    try std.testing.expectEqual(@as(u8, 0), linfo.drv_idx);
    try std.testing.expectEqual(@as(u8, 0), linfo.dev_idx);
    try std.testing.expectEqual(@as(u64, total_secs), linfo.dev_sectors);

    // 4. Sector read (50): non-privileged rejected with 6
    sess.privileged = false;
    var sec_read: [8 * 512]u8 = @splat(0);
    var sreq: DiskIoSectorReq = .{
        .lba = 0,
        .sector_count = 8,
        .dev_idx = 0,
        .drv_idx = 0xFF,
        .data_ptr = @intFromPtr(&sec_read),
    };
    var ureq: TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = 50,
        .buf_ptr = @intFromPtr(&sreq),
    };
    try std.testing.expectEqual(DispatchOutcome{ .ok = 6 }, dispatchSyscall(241, @intFromPtr(&ureq), 0, 0, mem));

    // Privileged 8-sector batched read (50) via dispatchSyscall(241)
    sess.privileged = true;
    const r_out = dispatchSyscall(241, @intFromPtr(&ureq), 0, 0, mem);
    try std.testing.expectEqual(DispatchOutcome{ .ok = 0 }, r_out);
    try std.testing.expectEqual(@as(u8, 0x55), sec_read[510]);
    try std.testing.expectEqual(@as(u8, 0xAA), sec_read[511]);
    try std.testing.expectEqual(@as(u8, 0xF8), sec_read[512]);

    // 5. Sector write (51): non-privileged rejected with 6
    sess.privileged = false;
    var sec_write: [8 * 512]u8 = @splat(0x5A);
    sreq = .{
        .lba = 10,
        .sector_count = 8,
        .dev_idx = 0,
        .drv_idx = 0,
        .data_ptr = @intFromPtr(&sec_write),
    };
    ureq = .{
        .route_ch = 0x00,
        .func_bl = 51,
        .buf_ptr = @intFromPtr(&sreq),
    };
    try std.testing.expectEqual(DispatchOutcome{ .ok = 6 }, dispatchSyscall(241, @intFromPtr(&ureq), 0, 0, mem));

    // Flush (52): non-privileged rejected with 6
    req = .{ .route_ch = 0x00, .func_bl = 52, .arg_bh = 0, .dx = 0 };
    try std.testing.expectEqual(@as(u16, 6), try tdosUserFuncWithMem(&req, null, mem));

    // Privileged 8-sector batched write succeeds
    sess.privileged = true;
    try std.testing.expectEqual(DispatchOutcome{ .ok = 0 }, dispatchSyscall(241, @intFromPtr(&ureq), 0, 0, mem));
    try std.testing.expectEqualSlices(u8, &sec_write, img[10 * 512 ..][0 .. 8 * 512]);

    // 6. Open file on A: -> busy check returns 3 on write (51) and flush (52)
    var fcb: [36]u8 = @splat(0);
    fcb[0] = 1; // A:
    @memcpy(fcb[1..12], "BUSY    TXT");
    try std.testing.expectEqual(@as(u8, 0), try vfs.fat_fs.fMake(0, 0, 0x80, &fcb));

    try std.testing.expectEqual(DispatchOutcome{ .ok = 3 }, dispatchSyscall(241, @intFromPtr(&ureq), 0, 0, mem));
    req = .{ .route_ch = 0x00, .func_bl = 52, .arg_bh = 1, .dx = 0 };
    try std.testing.expectEqual(@as(u16, 3), try tdosUserFuncWithMem(&req, null, mem));

    // Device info also shows busy = 1
    @memset(&buf, 0);
    req = .{ .route_ch = 0x00, .func_bl = 48, .dx = 0 };
    try std.testing.expectEqual(@as(u16, 0), try tdosUserFuncWithMem(&req, &buf, mem));
    try std.testing.expectEqual(@as(u8, 1), std.mem.bytesAsValue(DiskDevInfo, &buf).busy);

    // Close file -> flush & invalidate (52) succeeds
    try std.testing.expectEqual(@as(u8, 0), try vfs.fat_fs.fClose(0, &fcb));
    req = .{ .route_ch = 0x00, .func_bl = 52, .arg_bh = 1, .dx = 0 };
    try std.testing.expectEqual(@as(u16, 0), try tdosUserFuncWithMem(&req, null, mem));
    try std.testing.expect(MockBlk.flush_calls >= 1);

    // Missing disk on DISKIO 49 reports hw_ro = 0 and dev_sectors = 0
    vfs.blkdev.reset();
    @memset(&buf, 0);
    req = .{ .route_ch = 0x00, .func_bl = 49, .dx = 0 };
    try std.testing.expectEqual(@as(u16, 0), try tdosUserFuncWithMem(&req, &buf, mem));
    const missing_info = std.mem.bytesAsValue(LocalDriveInfo, &buf);
    try std.testing.expectEqual(@as(u8, 0), missing_info.hw_ro);
    try std.testing.expectEqual(@as(u64, 0), missing_info.dev_sectors);
}

test "T-25 syscall 250 lock/unlock drive and endProgramCleanup auto-unlock" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 600;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    const MockBlk = struct {
        var data: []u8 = &.{};
        fn readSectors(_: usize, lba: u64, count: usize, buf: []u8) vfs.blkdev.Error!void {
            const off: usize = @intCast(lba * 512);
            @memcpy(buf, data[off .. off + count * 512]);
        }
        fn writeSectors(_: usize, lba: u64, count: usize, buf: []const u8) vfs.blkdev.Error!void {
            const off: usize = @intCast(lba * 512);
            @memcpy(data[off .. off + count * 512], buf);
        }
        fn flush(_: usize) vfs.blkdev.Error!void {}
        fn sectorCount(_: usize) u64 {
            return data.len / 512;
        }
        fn sectorSize(_: usize) u32 {
            return 512;
        }
        fn isReadOnly(_: usize) bool {
            return false;
        }
        fn name(_: usize) []const u8 {
            return "vd0";
        }
    };
    MockBlk.data = img;

    const HostUserMem = struct {
        fn isValidUserRange(addr: usize, len: usize) bool {
            return addr != 0 and len > 0;
        }
        fn copyFromUser(dst: []u8, addr: usize) bool {
            const src: [*]const u8 = @ptrFromInt(addr);
            @memcpy(dst, src[0..dst.len]);
            return true;
        }
        fn copyToUser(addr: usize, src: []const u8) bool {
            const dst: [*]u8 = @ptrFromInt(addr);
            @memcpy(dst[0..src.len], src);
            return true;
        }
    };
    const mem: UserMem = .{
        .isValidUserRange = HostUserMem.isValidUserRange,
        .copyFromUser = HostUserMem.copyFromUser,
        .copyToUser = HostUserMem.copyToUser,
    };

    const SessEnv = struct {
        var s1: vfs.SessionFsState = .{ .session_id = 1 };
        var s2: vfs.SessionFsState = .{ .session_id = 2 };
        var cur: *vfs.SessionFsState = undefined;
        fn get() ?*vfs.SessionFsState {
            return cur;
        }
    };
    SessEnv.s1 = .{ .session_id = 1 };
    SessEnv.s2 = .{ .session_id = 2 };
    SessEnv.cur = &SessEnv.s1;

    var cfg = @import("sysgen_par.zig").SysConfig.defaultConfig();
    cfg.dskast[0] = .{ .flag = 0x00, .target = 0x0000 }; // A: local vd0
    vfs.blkdev.reset();
    _ = try vfs.blkdev.register(.{
        .readSectors = MockBlk.readSectors,
        .writeSectors = MockBlk.writeSectors,
        .flush = MockBlk.flush,
        .sectorCount = MockBlk.sectorCount,
        .sectorSize = MockBlk.sectorSize,
        .isReadOnly = MockBlk.isReadOnly,
        .name = MockBlk.name,
    }, 0);
    vfs.fat_fs.resetBlockOps();
    vfs.initFromConfig(cfg);
    vfs.setSessionFsProvider(SessEnv.get);
    netreq.init();
    (try netreq.currentSession()).drives = cfg.dskast;
    defer {
        vfs.setSessionFsProvider(null);
        vfs.fat_fs.reset();
        vfs.blkdev.reset();
        netreq.init();
    }

    // Invalid dh / unassigned drive -> 0xFF
    try std.testing.expectEqual(DispatchOutcome{ .ok = 0xFF }, dispatchSyscall(250, 0, 1, 0, mem));
    try std.testing.expectEqual(DispatchOutcome{ .ok = 0xFF }, dispatchSyscall(250, 2, 0xFF, 0, mem));
    try std.testing.expectEqual(DispatchOutcome{ .ok = 0xFF }, dispatchSyscall(250, 16, 0xFF, 0, mem));

    // Session 1 locks A: (0)
    try std.testing.expectEqual(DispatchOutcome{ .ok = 0 }, dispatchSyscall(250, 0, 0xFF, 0, mem));
    SessEnv.cur = &SessEnv.s2;
    try std.testing.expect(vfs.fat_fs.isDriveLockedByOther(0));
    try std.testing.expectEqual(DispatchOutcome{ .ok = 0xFF }, dispatchSyscall(250, 0, 0xFF, 0, mem));
    try std.testing.expectEqual(DispatchOutcome{ .ok = 0xFF }, dispatchSyscall(250, 0, 0x00, 0, mem));

    // Session 1 unlocks A: explicitly
    SessEnv.cur = &SessEnv.s1;
    try std.testing.expectEqual(DispatchOutcome{ .ok = 0 }, dispatchSyscall(250, 0, 0x00, 0, mem));
    SessEnv.cur = &SessEnv.s2;
    try std.testing.expect(!vfs.fat_fs.isDriveLockedByOther(0));

    // Session 1 re-locks A:, then endProgramCleanup() auto-unlocks it
    SessEnv.cur = &SessEnv.s1;
    try std.testing.expectEqual(DispatchOutcome{ .ok = 0 }, dispatchSyscall(250, 0, 0xFF, 0, mem));
    SessEnv.cur = &SessEnv.s2;
    try std.testing.expect(vfs.fat_fs.isDriveLockedByOther(0));

    SessEnv.cur = &SessEnv.s1;
    endProgramCleanup();
    SessEnv.cur = &SessEnv.s2;
    try std.testing.expect(!vfs.fat_fs.isDriveLockedByOther(0));
    try std.testing.expectEqual(DispatchOutcome{ .ok = 0 }, dispatchSyscall(250, 0, 0xFF, 0, mem));
}
