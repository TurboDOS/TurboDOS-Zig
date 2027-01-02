//! TurboDOS-Zig U-mode syscall helpers (`ECALL`, or `INT 0x30` on x86-64) for all Phase 1 C- and T-functions.

const builtin = @import("builtin");

pub const BASE_PAGE_TAIL_LEN: usize = 0x1080;
pub const BASE_PAGE_TAIL_PTR: usize = 0x1081;
/// The whole tail, up to 1,023 characters: its length in 16 bits, and the text.
pub const BASE_PAGE_LONG_TAIL: usize = 0x1100;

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

/// `tdos_usrfn_t` (`241 TDOS_USER_FUNC`, matches `src/kernel/osntry.zig`).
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
    if (@offsetOf(TdosUserFunc, "buf_ptr") != 16) @compileError("TdosUserFunc.buf_ptr must be at offset 16");
}

/// Answers the calls in host tests (`fake.zig`).
pub var test_kernel: if (builtin.is_test) *const fn (usize, usize, usize, usize) usize else void = undefined;

pub inline fn ecall(func: usize, a0: usize, a1: usize, a2: usize) usize {
    if (builtin.is_test) return test_kernel(func, a0, a1, a2);
    if (builtin.cpu.arch == .x86_64) {
        return asm volatile ("int $0x30"
            : [ret] "={rax}" (-> usize),
            : [num] "{rax}" (func),
              [arg0] "{rdi}" (a0),
              [arg1] "{rsi}" (a1),
              [arg2] "{rdx}" (a2),
            : .{ .memory = true }
        );
    }
    var ret: usize = undefined;
    asm volatile ("ecall"
        : [ret] "={x10}" (ret),
        : [arg0] "{x10}" (a0),
          [arg1] "{x11}" (a1),
          [arg2] "{x12}" (a2),
          [num] "{x17}" (func),
        : .{ .memory = true }
    );
    return ret;
}

pub fn exit() noreturn {
    _ = ecall(0, 0, 0, 0);
    while (true) {}
}

pub fn cRead() u8 {
    return @truncate(ecall(1, 0, 0, 0));
}

pub fn cWrite(ch: u8) void {
    _ = ecall(2, ch, 0, 0);
}

pub fn cRawRead() u8 {
    return @truncate(ecall(3, 0, 0, 0));
}

pub fn cRawWrite(ch: u8) void {
    _ = ecall(4, ch, 0, 0);
}

pub fn cListWrite(ch: u8) usize {
    return ecall(5, ch, 0, 0);
}

pub fn cRawIo(dl: u8) u8 {
    return @truncate(ecall(6, dl, 0, 0));
}

pub fn writeStr(s: []const u8) void {
    for (s) |ch| {
        cWrite(ch);
    }
}

pub fn writeHex(val: usize) void {
    const hex = "0123456789ABCDEF";
    writeStr("0x");
    var shift: i32 = @bitSizeOf(usize) - 4;
    while (shift >= 0) : (shift -= 4) {
        const nib: usize = (val >> @intCast(shift)) & 0xF;
        cWrite(hex[nib]);
    }
}

pub fn writeInt(val: i64) void {
    var v = val;
    if (v < 0) {
        cWrite('-');
        v = -v;
    }
    var buf: [24]u8 = undefined;
    var i: usize = 0;
    var uv: u64 = @intCast(v);
    if (uv == 0) {
        cWrite('0');
        return;
    }
    while (uv > 0) : (i += 1) {
        buf[i] = @intCast('0' + (uv % 10));
        uv /= 10;
    }
    while (i > 0) {
        i -= 1;
        cWrite(buf[i]);
    }
}

pub fn cWriteStrAddr(addr: usize) usize {
    return ecall(9, addr, 0, 0);
}

pub fn cWriteStr(str_ptr: [*]const u8) usize {
    return cWriteStrAddr(@intFromPtr(str_ptr));
}

pub fn cReadStrAddr(addr: usize) usize {
    return ecall(10, addr, 0, 0);
}

pub fn cReadStr(buf: [*]u8) usize {
    return cReadStrAddr(@intFromPtr(buf));
}

pub fn cStat() u8 {
    return @truncate(ecall(11, 0, 0, 0));
}

pub fn sBdosVer() u16 {
    return @truncate(ecall(12, 0, 0, 0));
}

pub fn drvAllReset() u16 {
    return @truncate(ecall(13, 0, 0, 0));
}

pub fn drvSet(drv: u8) u16 {
    return @truncate(ecall(14, drv, 0, 0));
}

pub fn fOpenAddr(fcb_addr: usize) usize {
    return ecall(15, fcb_addr, 0, 0);
}

pub fn fOpen(fcb: *[36]u8) u8 {
    return @truncate(fOpenAddr(@intFromPtr(fcb)));
}

pub fn fCloseAddr(fcb_addr: usize) usize {
    return ecall(16, fcb_addr, 0, 0);
}

pub fn fClose(fcb: *[36]u8) u8 {
    return @truncate(fCloseAddr(@intFromPtr(fcb)));
}

pub fn fSearchFirstAddr(fcb_addr: usize) usize {
    return ecall(17, fcb_addr, 0, 0);
}

pub fn fSearchFirst(fcb: *[36]u8) u8 {
    return @truncate(fSearchFirstAddr(@intFromPtr(fcb)));
}

pub fn fSearchNextAddr(fcb_addr: usize) usize {
    return ecall(18, fcb_addr, 0, 0);
}

pub fn fSearchNext(fcb: *[36]u8) u8 {
    return @truncate(fSearchNextAddr(@intFromPtr(fcb)));
}

pub fn fDeleteAddr(fcb_addr: usize) usize {
    return ecall(19, fcb_addr, 0, 0);
}

pub fn fDelete(fcb: *[36]u8) u8 {
    return @truncate(fDeleteAddr(@intFromPtr(fcb)));
}

pub fn fReadSeqAddr(fcb_addr: usize) usize {
    return ecall(20, fcb_addr, 0, 0);
}

pub fn fReadSeq(fcb: *[36]u8) u8 {
    return @truncate(fReadSeqAddr(@intFromPtr(fcb)));
}

pub fn fWriteSeqAddr(fcb_addr: usize) usize {
    return ecall(21, fcb_addr, 0, 0);
}

pub fn fWriteSeq(fcb: *[36]u8) u8 {
    return @truncate(fWriteSeqAddr(@intFromPtr(fcb)));
}

pub fn fMakeAddr(fcb_addr: usize) usize {
    return ecall(22, fcb_addr, 0, 0);
}

pub fn fMake(fcb: *[36]u8) u8 {
    return @truncate(fMakeAddr(@intFromPtr(fcb)));
}

pub fn fRenameAddr(fcb_addr: usize) usize {
    return ecall(23, fcb_addr, 0, 0);
}

pub fn fRename(fcb: *[36]u8) u8 {
    return @truncate(fRenameAddr(@intFromPtr(fcb)));
}

pub fn drvLoginVec() u16 {
    return @truncate(ecall(24, 0, 0, 0));
}

pub fn drvGet() u8 {
    return @truncate(ecall(25, 0, 0, 0));
}

pub fn fDmaOffAddr(dma_addr: usize) usize {
    return ecall(26, dma_addr, 0, 0);
}

pub fn fDmaOff(dma: *[128]u8) usize {
    return fDmaOffAddr(@intFromPtr(dma));
}

pub fn fSetAttribAddr(fcb_addr: usize) usize {
    return ecall(30, fcb_addr, 0, 0);
}

pub fn fSetAttrib(fcb: *[36]u8) u8 {
    return @truncate(fSetAttribAddr(@intFromPtr(fcb)));
}

pub fn fAttrib(fcb: *[36]u8) u8 {
    return fSetAttrib(fcb);
}

pub fn fUserNum(val: u8) usize {
    return ecall(32, val, 0, 0);
}

pub fn fReadRandAddr(fcb_addr: usize) usize {
    return ecall(33, fcb_addr, 0, 0);
}

pub fn drvWriteProtect() u8 {
    return @truncate(ecall(28, 0, 0, 0));
}

pub fn drvRoVec() u16 {
    return @truncate(ecall(29, 0, 0, 0));
}

pub fn drvReset(mask: u16) u8 {
    return @truncate(ecall(37, mask, 0, 0));
}

pub fn fReadRand(fcb: *[36]u8) u8 {
    return @truncate(fReadRandAddr(@intFromPtr(fcb)));
}

pub fn fWriteRandAddr(fcb_addr: usize) usize {
    return ecall(34, fcb_addr, 0, 0);
}

pub fn fWriteRand(fcb: *[36]u8) u8 {
    return @truncate(fWriteRandAddr(@intFromPtr(fcb)));
}

pub fn fSizeAddr(fcb_addr: usize) usize {
    return ecall(35, fcb_addr, 0, 0);
}

pub fn fSize(fcb: *[36]u8) u8 {
    return @truncate(fSizeAddr(@intFromPtr(fcb)));
}

pub fn fRandRecAddr(fcb_addr: usize) usize {
    return ecall(36, fcb_addr, 0, 0);
}

pub fn fRandRec(fcb: *[36]u8) u8 {
    return @truncate(fRandRecAddr(@intFromPtr(fcb)));
}

pub fn fWriteZfAddr(fcb_addr: usize) usize {
    return ecall(40, fcb_addr, 0, 0);
}

pub fn fWriteZf(fcb: *[36]u8) u8 {
    return @truncate(fWriteZfAddr(@intFromPtr(fcb)));
}

pub fn fLockAddr(fcb_addr: usize) usize {
    return ecall(42, fcb_addr, 0, 0);
}

pub fn fLock(fcb: *[36]u8) u8 {
    return @truncate(fLockAddr(@intFromPtr(fcb)));
}

pub fn fUnlockAddr(fcb_addr: usize) usize {
    return ecall(43, fcb_addr, 0, 0);
}

pub fn fUnlock(fcb: *[36]u8) u8 {
    return @truncate(fUnlockAddr(@intFromPtr(fcb)));
}

pub fn drvSpace(drv: u8) u16 {
    return @truncate(ecall(46, drv, 0, 0));
}

pub fn fTimeDate(fcb: *[36]u8) u8 {
    return @truncate(ecall(102, @intFromPtr(fcb), 0, 0));
}

pub fn tSet(time: *const TdosTime) u16 {
    return @truncate(ecall(104, @intFromPtr(time), 0, 0));
}

pub fn tGet(time: *TdosTime) u16 {
    return @truncate(ecall(105, @intFromPtr(time), 0, 0));
}

pub fn pCode(val: u16) u16 {
    return @truncate(ecall(108, val, 0, 0));
}

pub fn cDelim(val: u16) u16 {
    return @truncate(ecall(110, val, 0, 0));
}

pub fn pDelay(ticks: u16) u16 {
    return @truncate(ecall(141, ticks, 0, 0));
}

pub fn pDispatch() u16 {
    return @truncate(ecall(142, 0, 0, 0));
}

pub fn pCli(cmd: ?[*:0]const u8) usize {
    return ecall(150, if (cmd) |p| @intFromPtr(p) else 0, 0, 0);
}

pub fn sOsVer() u16 {
    return @truncate(ecall(163, 0, 0, 0));
}

pub fn tdosNodeInfo(out: *TdosNodeInfo) u16 {
    return @truncate(ecall(230, @intFromPtr(out), 0, 0));
}

pub fn tdosAllocInfo(info: *TdosAllocInfo) u16 {
    return @truncate(ecall(231, @intFromPtr(info), 0, 0));
}

pub fn tdosChdir(path: [*:0]const u8) u16 {
    return @truncate(ecall(232, @intFromPtr(path), 0, 0));
}

pub fn tdosGetcwd(cwd: *TdosCwd) u16 {
    return @truncate(ecall(233, @intFromPtr(cwd), 0, 0));
}

pub fn tdosMkdir(path: [*:0]const u8) u16 {
    return @truncate(ecall(234, @intFromPtr(path), 0, 0));
}

pub fn tdosRmdir(path: [*:0]const u8) u16 {
    return @truncate(ecall(235, @intFromPtr(path), 0, 0));
}

pub fn tdosOpenLen(fcb: *[36]u8) u16 {
    return @truncate(ecall(236, @intFromPtr(fcb), 0, 0));
}

/// T-function 17 (function 269): `WARMSTRT.AUT` runs in this session when there is no
/// other command, or not.
pub fn tdosAutoload(on: bool) void {
    _ = ecall(269, @intFromBool(on), 0, 0);
}

pub fn tdosMakeLen(fcb: *[36]u8) u16 {
    return @truncate(ecall(237, @intFromPtr(fcb), 0, 0));
}

pub fn tdosSetLen(fcb: *[36]u8) u16 {
    return @truncate(ecall(238, @intFromPtr(fcb), 0, 0));
}

pub fn tdosGetLen(fcb: *[36]u8) u16 {
    return @truncate(ecall(239, @intFromPtr(fcb), 0, 0));
}

pub fn tdosLockRange(lock_ptr: usize) u16 {
    return @truncate(ecall(240, lock_ptr, 0, 0));
}

pub fn tdosUserFunc(req: *TdosUserFunc) u16 {
    return @truncate(ecall(241, @intFromPtr(req), 0, 0));
}

pub fn tdosActivateDo(fcb: ?*const [36]u8) u8 {
    return @truncate(ecall(249, if (fcb) |p| @intFromPtr(p) else 0, 0, 0));
}

pub fn tdosLockDrive(drv: u8, lock: bool) u8 {
    return @truncate(ecall(250, drv, if (lock) 0xFF else 0x00, 0));
}

pub fn tdosRebuildMap(drv: u8) u8 {
    return @truncate(ecall(251, drv, 0, 0));
}

pub fn tdosFlushBuffers(drv: u8, flags: u8) u8 {
    return @truncate(ecall(252, drv, flags, 0));
}

pub fn tdosReorgDir(drv: u8) u8 {
    return @truncate(ecall(253, drv, 0, 0));
}
