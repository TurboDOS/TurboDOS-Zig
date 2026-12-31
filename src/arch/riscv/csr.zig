//! RISC-V S-mode CSR helpers, TrapFrame layout, and OpenSBI ecall wrappers.

const builtin = @import("builtin");

pub const SSTATUS_SIE: usize = 1 << 1;
pub const SSTATUS_SPIE: usize = 1 << 5;
pub const SSTATUS_SPP: usize = 1 << 8;
pub const SSTATUS_FS_MASK: usize = 3 << 13;
pub const SSTATUS_FS_INITIAL: usize = 1 << 13;
pub const SSTATUS_SUM: usize = 1 << 18;

pub const SIE_SSIE: usize = 1 << 1;
pub const SIE_STIE: usize = 1 << 5;
pub const SIE_SEIE: usize = 1 << 9;

pub const CAUSE_INTERRUPT_BIT: usize = @as(usize, 1) << (@bitSizeOf(usize) - 1);
pub const CAUSE_SUPERVISOR_SOFTWARE: usize = 1;
pub const CAUSE_SUPERVISOR_TIMER: usize = 5;
pub const CAUSE_SUPERVISOR_EXTERNAL: usize = 9;
pub const CAUSE_USER_ECALL: usize = 8;
pub const CAUSE_FETCH_PAGE_FAULT: usize = 12;
pub const CAUSE_LOAD_PAGE_FAULT: usize = 13;
pub const CAUSE_STORE_PAGE_FAULT: usize = 15;

/// Layout matching `trap.S`.
pub const TrapFrame = extern struct {
    regs: [32]usize,
    sepc: usize,
    sstatus: usize,
    scause: usize,
    stval: usize,
};

comptime {
    if (@sizeOf(TrapFrame) != 36 * @sizeOf(usize)) {
        @compileError("TrapFrame size mismatch with trap.S");
    }
    if (@offsetOf(TrapFrame, "sepc") != 32 * @sizeOf(usize)) {
        @compileError("TrapFrame.sepc offset mismatch");
    }
    if (@offsetOf(TrapFrame, "sstatus") != 33 * @sizeOf(usize)) {
        @compileError("TrapFrame.sstatus offset mismatch");
    }
    if (@offsetOf(TrapFrame, "scause") != 34 * @sizeOf(usize)) {
        @compileError("TrapFrame.scause offset mismatch");
    }
    if (@offsetOf(TrapFrame, "stval") != 35 * @sizeOf(usize)) {
        @compileError("TrapFrame.stval offset mismatch");
    }
}

pub inline fn readSstatus() usize {
    return asm volatile ("csrr %[ret], sstatus"
        : [ret] "=r" (-> usize),
    );
}

pub inline fn writeSstatus(val: usize) void {
    asm volatile ("csrw sstatus, %[val]"
        :
        : [val] "r" (val),
        : .{ .memory = true }
    );
}

pub inline fn setSstatus(mask: usize) usize {
    return asm volatile ("csrrs %[old], sstatus, %[mask]"
        : [old] "=r" (-> usize),
        : [mask] "r" (mask),
        : .{ .memory = true }
    );
}

pub inline fn clearSstatus(mask: usize) usize {
    return asm volatile ("csrrc %[old], sstatus, %[mask]"
        : [old] "=r" (-> usize),
        : [mask] "r" (mask),
        : .{ .memory = true }
    );
}

pub inline fn readSie() usize {
    return asm volatile ("csrr %[ret], sie"
        : [ret] "=r" (-> usize),
    );
}

pub inline fn writeSie(val: usize) void {
    asm volatile ("csrw sie, %[val]"
        :
        : [val] "r" (val),
    );
}

pub inline fn setSie(mask: usize) void {
    asm volatile ("csrs sie, %[mask]"
        :
        : [mask] "r" (mask),
    );
}

pub inline fn writeStvec(val: usize) void {
    asm volatile ("csrw stvec, %[val]"
        :
        : [val] "r" (val),
    );
}

pub inline fn readScause() usize {
    return asm volatile ("csrr %[ret], scause"
        : [ret] "=r" (-> usize),
    );
}

pub inline fn readSepc() usize {
    return asm volatile ("csrr %[ret], sepc"
        : [ret] "=r" (-> usize),
    );
}

pub inline fn readStval() usize {
    return asm volatile ("csrr %[ret], stval"
        : [ret] "=r" (-> usize),
    );
}

pub inline fn readTime() u64 {
    if (@bitSizeOf(usize) == 64) {
        return asm volatile ("csrr %[ret], time"
            : [ret] "=r" (-> u64),
        );
    } else {
        while (true) {
            const hi1 = asm volatile ("csrr %[ret], timeh"
                : [ret] "=r" (-> u32),
            );
            const lo = asm volatile ("csrr %[ret], time"
                : [ret] "=r" (-> u32),
            );
            const hi2 = asm volatile ("csrr %[ret], timeh"
                : [ret] "=r" (-> u32),
            );
            if (hi1 == hi2) {
                return (@as(u64, hi1) << 32) | @as(u64, lo);
            }
        }
    }
}

pub inline fn wfi() void {
    asm volatile ("wfi"
        :
        :
        : .{ .memory = true }
    );
}

pub inline fn fenceIo() void {
    asm volatile ("fence iorw, iorw"
        :
        :
        : .{ .memory = true }
    );
}

pub inline fn readSatp() usize {
    return asm volatile ("csrr %[ret], satp"
        : [ret] "=r" (-> usize),
    );
}

pub inline fn writeSatp(val: usize) void {
    asm volatile ("csrw satp, %[val]"
        :
        : [val] "r" (val),
        : .{ .memory = true }
    );
}

pub inline fn writeSscratch(val: usize) void {
    asm volatile ("csrw sscratch, %[val]"
        :
        : [val] "r" (val),
        : .{ .memory = true }
    );
}

pub inline fn sfenceVma() void {
    asm volatile ("sfence.vma zero, zero"
        :
        :
        : .{ .memory = true }
    );
}

/// As `sfenceVma`, for one page.
pub inline fn sfenceVmaPage(va: usize) void {
    asm volatile ("sfence.vma %[va], zero"
        :
        : [va] "r" (va),
        : .{ .memory = true });
}

pub inline fn fenceI() void {
    asm volatile ("fence.i"
        :
        :
        : .{ .memory = true }
    );
}

pub inline fn disableInterrupts() usize {
    return clearSstatus(SSTATUS_SIE);
}

pub inline fn restoreInterrupts(prev_sstatus: usize) void {
    if ((prev_sstatus & SSTATUS_SIE) != 0) {
        _ = setSstatus(SSTATUS_SIE);
    }
}

// --- OpenSBI ecall interface ---

pub const SBI_EID_LEGACY_SET_TIMER: usize = 0x00;
pub const SBI_EID_LEGACY_SHUTDOWN: usize = 0x08;
pub const SBI_EID_BASE: usize = 0x10;
pub const SBI_EID_TIME: usize = 0x54494D45; // "TIME"
pub const SBI_EID_SRST: usize = 0x53525354; // "SRST"

pub const SBI_FID_TIME_SET_TIMER: usize = 0;
pub const SBI_FID_SRST_SYSTEM_RESET: usize = 0;

pub const SBI_SRST_TYPE_SHUTDOWN: usize = 0;
pub const SBI_SRST_REASON_NONE: usize = 0;
pub const SBI_SRST_REASON_SYSFAIL: usize = 1;

pub const SbiRet = struct {
    err: isize,
    value: isize,
};

pub fn sbiCall(eid: usize, fid: usize, arg0: usize, arg1: usize, arg2: usize) SbiRet {
    var err_out: isize = undefined;
    var val_out: isize = undefined;
    asm volatile ("ecall"
        : [err_out] "={x10}" (err_out),
          [val_out] "={x11}" (val_out),
        : [a0] "{x10}" (arg0),
          [a1] "{x11}" (arg1),
          [a2] "{x12}" (arg2),
          [a6] "{x16}" (fid),
          [a7] "{x17}" (eid),
        : .{ .memory = true }
    );
    return .{ .err = err_out, .value = val_out };
}

/// Sets the next supervisor timer event via SBI TIME extension (0x54494D45, FID 0),
/// falling back to legacy SBI_SET_TIMER (0x00) if unsupported.
pub fn sbiSetTimer(stime_value: u64) void {
    const a0: usize = @truncate(stime_value);
    const a1: usize = if (@bitSizeOf(usize) == 32) @truncate(stime_value >> 32) else 0;
    const ret = sbiCall(SBI_EID_TIME, SBI_FID_TIME_SET_TIMER, a0, a1, 0);
    if (ret.err != 0) {
        _ = sbiCall(SBI_EID_LEGACY_SET_TIMER, 0, a0, a1, 0);
    }
}

/// Shuts down the system cleanly via SBI SRST (0x53525354), falling back to legacy shutdown.
pub fn sbiShutdown(failure: bool) noreturn {
    const reason: usize = if (failure) SBI_SRST_REASON_SYSFAIL else SBI_SRST_REASON_NONE;
    _ = sbiCall(SBI_EID_SRST, SBI_FID_SRST_SYSTEM_RESET, SBI_SRST_TYPE_SHUTDOWN, reason, 0);
    _ = sbiCall(SBI_EID_LEGACY_SHUTDOWN, 0, 0, 0, 0);
    _ = disableInterrupts();
    while (true) {
        wfi();
    }
}
