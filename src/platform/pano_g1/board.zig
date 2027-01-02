//! Pano Logic G1 board: VexRiscv (RV32IMAC, Sv32, no floating point) in the FPGA.
//!
//! The design has fixed addresses, so there is no device tree. The console is
//! two devices that show the same: the screen (`CONVGA`), and registers that
//! look like a 16550 (`CONUART`), which are read and typed on over JTAG; the USB
//! keyboard (`KBDUSB`) types on both. The USB bus (`USBMGR`) is on an ISP1760
//! (`USBISP`), with USB sticks (`DSKUSB`) as the disks 0 and 1, and USB serial
//! adapters (`COMUSB`) as the comm channels 0 and 1. The timer
//! and the devices reach the CPU through VexRiscv's own interrupt mask and
//! pending registers, so there is no PLIC, and the machine-mode monitor is
//! only used to start the kernel. Registers: `docs/registers.md` of the FPGA
//! project.

const std = @import("std");
const build_options = @import("build_options");
const csr = @import("../../arch/riscv/csr.zig");
const ctx_mod = @import("../../arch/riscv/context.zig");
const uart = @import("../../drivers/uart16550.zig");
const vga = @import("../../drivers/pano_vga.zig");
const far = @import("../../drivers/pano_far.zig");
const isp1760 = @import("../../drivers/isp1760.zig");
const usb = @import("../usb_system.zig");
const pano_eth = @import("../../drivers/pano_eth.zig");
pub const flash = @import("../../drivers/pano_flash.zig");
pub const second_cpu = @import("../../drivers/pano_cpu2.zig");
const uart_comm = @import("../../drivers/uart_comm.zig");
const hal = @import("../../hal.zig");
const user_mem = @import("../../arch/riscv/user_mem.zig");
const mmu = @import("../../arch/riscv/mmu_sv32.zig");

extern fn trap_entry() callconv(.c) void;
extern fn enter_user_asm(entry: usize, user_sp: usize) callconv(.c) void;
extern const __kernel_start: u8;
extern const __kernel_end: u8;

pub const Context = ctx_mod.Context;
pub const ProcessEntry = ctx_mod.ProcessEntry;
pub const UserMmu = mmu.UserMmu;

/// Nothing to save. Programs that use `float` or `double` end with an illegal
/// instruction fault.
pub const UserFpState = extern struct {
    initialized: bool = false,
};

pub const hw_info_name = "FPGA";

/// The second core has no screen of its own: its console is shown on that of the first.
pub const console_size = .{ vga.COLS, vga.ROWS };

const RAM_BASE: usize = 0x4000_0000;
/// All devices lie in the 4 MB from here, which one MMU entry covers. The CPU
/// doesn't cache addresses above 0x8000_0000.
const IO_BASE: usize = 0xF000_0000;
const SYS_ID: usize = IO_BASE + 0x000;
const SYS_RAM_SIZE: usize = IO_BASE + 0x004;
const SYS_TIMEBASE: usize = IO_BASE + 0x008;
const SYS_ENTROPY: usize = IO_BASE + 0x00C;
const SYS_POWER: usize = IO_BASE + 0x010;
const SYS_USB_RUN: usize = IO_BASE + 0x018;
const TIMER_NOW_LO: usize = IO_BASE + 0x100;
const TIMER_NOW_HI: usize = IO_BASE + 0x104;
const TIMER_CMP_LO: usize = IO_BASE + 0x108;
const TIMER_CMP_HI: usize = IO_BASE + 0x10C;
const SYS_CPU: usize = IO_BASE + 0x110;
const UART_BASE: usize = IO_BASE + 0x1000;
/// The other side of the second core's console
const COM_BASE: usize = IO_BASE + 0x1100;
const ETH_BASE: usize = IO_BASE + 0x2000;
const VGA_BASE: usize = IO_BASE + 0x7000;
const FLASH_BASE: usize = IO_BASE + 0xE000;
const USB_BASE: usize = IO_BASE + 0x40000;

const SYS_ID_VALUE: u32 = 0x3147_4E50; // "PNG1"
const POWER_OFF: u32 = 0x5555;
const POWER_FAIL: u32 = 0x3333;

const IRQ_TIMER: usize = 1 << 0;
const IRQ_CONSOLE: usize = 1 << 1;
const IRQ_ETH: usize = 1 << 2;
const IRQ_USB: usize = 1 << 3;
const COM_LINE = 4;
const IRQ_COM: usize = if (build_options.has_cpupan) 1 << COM_LINE else 0;

const TICK_HZ: u32 = 50;

var initialized: bool = false;
var ram_size: usize = 0;
var timebase: u32 = 0;
var tick_interval: u64 = 0;
var next_tick_deadline: u64 = 0;
var tick_counter: u64 = 0;

var console_rx_handler: ?hal.InterruptHandler = null;
var console_tx_handler: ?hal.InterruptHandler = null;
var disk_handler: ?hal.InterruptHandler = null;
var comm_handler: ?hal.InterruptHandler = null;
var timer_handler: ?hal.InterruptHandler = null;
var link_handler: ?hal.InterruptHandler = null;
var tx_wait_handler: ?hal.TxWaitHandler = null;
var syscall_handler: ?hal.SyscallHandler = null;
var user_tick_handler: ?hal.UserTickHandler = null;
var user_exit_result: hal.UserExit = .aborted;

inline fn ioReg(addr: usize) *volatile u32 {
    return @ptrFromInt(addr);
}

/// VexRiscv's supervisor interrupt mask register.
fn setIrqMask(mask: usize) void {
    asm volatile ("csrw 0x9C0, %[mask]"
        :
        : [mask] "r" (mask),
    );
}

/// VexRiscv's supervisor pending register: the lines that are up and enabled.
fn pendingIrqs() usize {
    return asm volatile ("csrr %[ret], 0xDC0"
        : [ret] "=r" (-> usize),
    );
}

fn readTime() u64 {
    while (true) {
        const hi = ioReg(TIMER_NOW_HI).*;
        const lo = ioReg(TIMER_NOW_LO).*;
        if (ioReg(TIMER_NOW_HI).* == hi) return (@as(u64, hi) << 32) | lo;
    }
}

fn setTimer(deadline: u64) void {
    // Never let the half-written value lie in the past.
    ioReg(TIMER_CMP_HI).* = 0xFFFF_FFFF;
    ioReg(TIMER_CMP_LO).* = @truncate(deadline);
    ioReg(TIMER_CMP_HI).* = @truncate(deadline >> 32);
}

/// The console has one register per word: this CPU always reads whole words,
/// and reading the receive register takes a byte from its queue.
fn uartRead(base: usize, offset: usize) u8 {
    return @truncate(ioReg(base + offset * 4).*);
}

fn uartWrite(base: usize, offset: usize, val: u8) void {
    ioReg(base + offset * 4).* = val;
}

/// Only reports the end: nothing is switched off, so a panic message stays on
/// the screen. The simulator ends here.
fn powerOff(failure: bool) noreturn {
    ioReg(SYS_POWER).* = if (failure) POWER_FAIL else POWER_OFF;
    _ = csr.disableInterrupts();
    while (true) csr.wfi();
}

fn irqDisable() usize {
    return csr.disableInterrupts();
}

fn irqRestore(state: usize) void {
    csr.restoreInterrupts(state);
}

pub fn init(_: usize, _: usize) void {
    uart.init(UART_BASE, .{ .read = uartRead, .write = uartWrite });
    if (ioReg(SYS_ID).* != SYS_ID_VALUE) {
        uart.write("\r\nFATAL: this is not the Pano G1 design\r\n");
        powerOff(true);
    }
    if (build_options.has_convga) vga.init(VGA_BASE, deviceTyped);
    if (build_options.has_concpu) far.init();
    ram_size = ioReg(SYS_RAM_SIZE).*;
    if (build_options.has_cpupan and second_cpu.init(SYS_CPU)) {
        ram_size /= 2; // the upper half is the second core's
        uart_comm.init(.{ .disable = irqDisable, .restore = irqRestore });
        _ = uart_comm.add(0, .{ .base = COM_BASE, .irq = COM_LINE, .read = uartRead, .write = uartWrite });
    }
    timebase = ioReg(SYS_TIMEBASE).*;
    mmu.initKernel(RAM_BASE, ram_size);
    _ = mmu.mmio(IO_BASE); // the programs' tables get an entry for it
    tick_interval = @max(1, timebase / TICK_HZ);
    uart.enableRxInterrupt();

    if (build_options.has_circuit) {
        _ = pano_eth.init(ETH_BASE, .{
            .disableInterrupts = irqDisable,
            .restoreInterrupts = irqRestore,
        });
    }

    if (build_options.has_flspan) _ = flash.init(FLASH_BASE);

    // Direct trap vector mode (lower 2 bits = 0), with sscratch == 0 in S-mode.
    csr.writeSscratch(0);
    csr.writeStvec(@intFromPtr(&trap_entry) & ~@as(usize, 0x3));

    next_tick_deadline = readTime() + tick_interval;
    setTimer(next_tick_deadline);

    setIrqMask(IRQ_TIMER | IRQ_CONSOLE | IRQ_ETH | IRQ_COM);
    csr.setSie(csr.SIE_SEIE);
    _ = csr.setSstatus(csr.SSTATUS_SIE);

    initialized = true;
}

fn handleTimer() void {
    const tc: *volatile u64 = &tick_counter;
    const now = readTime();
    while (next_tick_deadline <= now) {
        tc.* = tc.* + 1;
        next_tick_deadline +%= tick_interval;
    }
    setTimer(next_tick_deadline);
    if (build_options.has_usbmgr) usb.tick();
    if (build_options.has_cpupan and uart_comm.tick()) wakeComm();
    if (timer_handler) |h| h();
}

/// Returns true if a process may have become ready.
fn handleConsole() bool {
    var woke = false;
    const ev = uart.handleInterrupt();
    if (ev.rx_ready) {
        if (console_rx_handler) |h| {
            h();
            woke = true;
        }
    }
    if (ev.tx_drained) {
        if (console_tx_handler) |h| {
            h();
            woke = true;
        }
    }
    return woke;
}

export fn trapDispatch(tf: *csr.TrapFrame) callconv(.c) usize {
    const is_irq = (tf.scause & csr.CAUSE_INTERRUPT_BIT) != 0;
    const code = tf.scause & ~csr.CAUSE_INTERRUPT_BIT;
    const from_user = (tf.sstatus & csr.SSTATUS_SPP) == 0;

    if (is_irq) {
        if (code != csr.CAUSE_SUPERVISOR_EXTERNAL) return 0;
        const pending = pendingIrqs();
        var woke = false;
        if ((pending & IRQ_TIMER) != 0) {
            handleTimer();
            woke = true;
        }
        if ((pending & IRQ_CONSOLE) != 0 and handleConsole()) woke = true;
        if ((pending & IRQ_ETH) != 0 and pano_eth.handleInterrupt()) {
            if (link_handler) |h| {
                h();
                woke = true;
            }
        }
        if (build_options.has_usbmgr and (pending & IRQ_USB) != 0) {
            isp1760.handleInterrupt();
            woke = true;
        }
        if (build_options.has_cpupan and (pending & IRQ_COM) != 0 and uart_comm.handleInterrupt(COM_LINE)) {
            wakeComm();
            woke = true;
        }
        if (from_user and woke) {
            if (user_tick_handler) |uh| {
                enableInterrupts();
                const keep_going = uh();
                _ = disableInterrupts();
                if (!keep_going) {
                    user_exit_result = .aborted;
                    return 1;
                }
            }
        }
        return 0;
    }

    if (from_user) {
        if (code == csr.CAUSE_USER_ECALL) {
            tf.sepc +%= 4;
            if (syscall_handler) |sh| {
                const a7 = tf.regs[17];
                const a0 = tf.regs[10];
                const a1 = tf.regs[11];
                const a2 = tf.regs[12];
                enableInterrupts();
                const res = sh(a7, a0, a1, a2);
                _ = disableInterrupts();
                switch (res) {
                    .continue_with_result => |val| {
                        if (mmu.lazy.takeStarved()) {
                            user_exit_result = .no_memory;
                            return 1;
                        }
                        tf.regs[10] = val;
                        return 0;
                    },
                    .exit => |exit_code| {
                        user_exit_result = .{ .exited = exit_code };
                        return 1;
                    },
                    .aborted => {
                        user_exit_result = .aborted;
                        return 1;
                    },
                }
            }
            user_exit_result = .aborted;
            return 1;
        }

        switch (code) {
            csr.CAUSE_FETCH_PAGE_FAULT, csr.CAUSE_LOAD_PAGE_FAULT, csr.CAUSE_STORE_PAGE_FAULT => switch (mmu.lazy.touch(tf.stval)) {
                .mapped => return 0,
                .no_memory => {
                    user_exit_result = .no_memory;
                    return 1;
                },
                .present, .outside => {},
            },
            else => {},
        }
        user_exit_result = .{ .fault = .{
            .scause = tf.scause,
            .sepc = tf.sepc,
            .stval = tf.stval,
        } };
        return 1;
    }

    var buf: [160]u8 = undefined;
    const msg = std.fmt.bufPrint(
        &buf,
        "\r\n[TRAP] unhandled exception scause=0x{x} sepc=0x{x} stval=0x{x}\r\n",
        .{ tf.scause, tf.sepc, tf.stval },
    ) catch "\r\n[TRAP] unhandled exception\r\n";
    consoleWritePolled(msg);
    powerOff(true);
}

comptime {
    _ = &trapDispatch;
}

/// Input that doesn't come through the console's registers: keys of the USB
/// keyboard, and what the terminal answers a program that asked for its state.
fn deviceTyped(bytes: []const u8) void {
    for (bytes) |b| _ = uart.receiveLocked(b);
    if (console_rx_handler) |h| h();
}

fn usbReset(on: bool) void {
    ioReg(SYS_USB_RUN).* = if (on) 0 else 3;
}

fn usbEnableInterrupt(on: bool) void {
    setIrqMask(IRQ_TIMER | IRQ_CONSOLE | IRQ_ETH | IRQ_COM | if (on) IRQ_USB else 0);
}

fn wakeDisk() void {
    if (disk_handler) |h| h();
}

fn wakeComm() void {
    if (comm_handler) |h| h();
}

fn usbProcess(delay: hal.DelayFn) void {
    const ops: usb.Ops = .{
        .irq = .{ .disable = irqDisable, .restore = irqRestore },
        .typed = deviceTyped,
        .wakeDisk = wakeDisk,
        .wakeComm = wakeComm,
    };
    isp1760.init(USB_BASE, .{ .irq = ops.irq, .reset = usbReset, .enableInterrupt = usbEnableInterrupt });
    usb.run(&isp1760.host, ops, delay);
}

pub const driver_process: ?hal.DriverProcess = if (build_options.has_usbmgr) usbProcess else null;

fn consoleWritePolled(bytes: []const u8) void {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    if (build_options.has_concpu) return far.writePolled(bytes);
    if (build_options.has_convga) vga.screens.write(bytes);
    uart.write(bytes);
}

pub fn consoleWrite(bytes: []const u8) void {
    const interrupts_on = (csr.readSstatus() & csr.SSTATUS_SIE) != 0;
    const waiter = if (initialized and interrupts_on) tx_wait_handler else null;
    if (waiter == null) {
        consoleWritePolled(bytes);
        return;
    }
    const wait_fn = waiter.?;
    for (bytes) |ch| {
        while (!consoleTryWrite(ch)) {
            wait_fn();
        }
    }
}

pub fn consoleTryRead() ?u8 {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    return uart.tryReadLocked();
}

pub fn consoleQuiet() bool {
    return uart.isQuiet();
}

pub fn setAttentionChar(ch: ?u8) void {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    uart.setAttentionCharLocked(ch);
}

pub fn setSessionKeyHandler(handler: *const fn (number: u8) void) void {
    if (build_options.has_concpu) far.sessionKey = handler else @import("../../drivers/hid_keys.zig").sessionKey = handler;
}

pub fn takeAttentionFlag() bool {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    return uart.takeAttentionFlagLocked();
}

pub fn consoleBeginAttention() void {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    uart.beginAttentionLocked();
}

pub fn consoleEndAttention() void {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    uart.endAttentionLocked();
}

pub fn consoleInputBeforeAttention() usize {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    return uart.inputBeforeAttentionLocked();
}

pub fn consoleTryReadAttentionKey() ?u8 {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    return uart.tryReadAttentionKeyLocked();
}

pub fn consoleWaitTx() void {
    if (tx_wait_handler) |wait_fn| wait_fn() else uart.flushPolled();
}

pub fn consoleTryWrite(ch: u8) bool {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    if (build_options.has_concpu) return far.tryWrite(ch);
    if (!uart.tryWriteByteLocked(ch)) return false;
    if (build_options.has_convga) vga.screens.write(&.{ch});
    return true;
}

/// The second core's are on the first one.
pub const has_screens = build_options.has_convga or build_options.has_concpu;
pub const screens = if (build_options.has_concpu) far.screens else vga.screens;

pub fn screensReady() bool {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    return !build_options.has_concpu or far.ready();
}

pub fn showSecondCpu(on: bool) void {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    if (build_options.has_convga) vga.setSecond(if (on) .on else .off);
}

/// Without the screen. The second core has nothing else.
pub fn consoleTryWriteSerial(ch: u8) bool {
    if (build_options.has_concpu) return true;
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    return uart.tryWriteByteLocked(ch);
}

pub fn consoleTxReady() bool {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    return if (build_options.has_concpu) far.ready() else uart.hasTxSpaceLocked();
}

pub fn setTxWaitHandler(handler: ?hal.TxWaitHandler) void {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    tx_wait_handler = handler;
}

pub fn setInterruptHandler(source: hal.InterruptSource, handler: ?hal.InterruptHandler) void {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    switch (source) {
        .console_rx => console_rx_handler = handler,
        .console_tx => console_tx_handler = handler,
        .timer => timer_handler = handler,
        .link => {
            link_handler = handler;
            if (build_options.has_circuit and handler != null) pano_eth.enableInterrupt();
        },
        .disk => disk_handler = handler,
        .comm => comm_handler = handler,
    }
}

pub inline fn enableInterrupts() void {
    _ = csr.setSstatus(csr.SSTATUS_SIE);
}

pub inline fn disableInterrupts() usize {
    return csr.disableInterrupts();
}

pub inline fn restoreInterrupts(state: usize) void {
    csr.restoreInterrupts(state);
}

pub fn ticks50Hz() u64 {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    const tc: *const volatile u64 = &tick_counter;
    return tc.*;
}

pub inline fn waitInterrupt() void {
    csr.wfi();
}

pub fn ramStart() usize {
    return RAM_BASE;
}

pub fn ramSize() usize {
    return ram_size;
}

pub fn startScreen() hal.StartScreen {
    const second = ioReg(SYS_CPU).* & 1 != 0;
    const two = second or build_options.has_cpupan and second_cpu.isAvailable();
    return .{ .machine = "Pano G1", .cpu = if (second) 2 else 1, .cpus = if (two) 2 else 1 };
}

pub fn ramInstalled() u64 {
    return ram_size;
}

pub fn dtbRange() hal.MemRange {
    return .{ .start = 0, .size = 0 };
}

pub fn kernelRange() hal.MemRange {
    const start = @intFromPtr(&__kernel_start);
    const end = @intFromPtr(&__kernel_end);
    return .{
        .start = start,
        .size = end - start,
    };
}

pub fn reservedRanges() []const hal.PhysRange {
    return &.{};
}

pub fn contextInit(ctx: *Context, stack_top: usize, entry: ProcessEntry, arg: usize) void {
    ctx_mod.contextInit(ctx, stack_top, entry, arg);
}

pub inline fn contextSwitch(from: *Context, to: *const Context) void {
    ctx_mod.contextSwitch(from, to);
}

pub fn consoleDeviceAddr() usize {
    return UART_BASE;
}

pub fn timebaseFrequency() u64 {
    return timebase;
}

pub fn linkAvailable() bool {
    return build_options.has_circuit and pano_eth.isAvailable();
}

pub fn linkMac() [6]u8 {
    return pano_eth.macAddress();
}

pub fn linkSend(frame: []const u8) bool {
    return pano_eth.sendFrame(frame);
}

pub fn linkTryReceive(buf: []u8) ?usize {
    return pano_eth.tryReceiveFrame(buf);
}

pub const comm = @import("../../drivers/comm_channels.zig");

pub const setDiskWaitHandler = usb.setDiskWaitHandler;
pub const diskCount = usb.diskCount;
pub const diskInfo = usb.diskInfo;
pub const diskIsStarting = usb.diskIsStarting;
pub const diskIsComplete = usb.diskIsComplete;
pub const diskReadSectors = usb.diskReadSectors;
pub const diskWriteSectors = usb.diskWriteSectors;
pub const diskFlush = usb.diskFlush;

/// tdfsd tells a restarted machine by a new number, and this board has no clock
/// to make one from, so the design supplies a random one.
pub fn bootEntropy() u32 {
    const out = ioReg(SYS_ENTROPY).* ^ @as(u32, @truncate(readTime()));
    return if (out == 0) 1 else out;
}

pub fn shutdown() noreturn {
    _ = disableInterrupts();
    uart.flushPolled();
    powerOff(false);
}

pub fn panicHalt(msg: []const u8, ret_addr: ?usize) noreturn {
    _ = disableInterrupts();
    consoleWritePolled("\r\n*** KERNEL PANIC ***\r\n");
    consoleWritePolled(msg);
    if (ret_addr) |ra| {
        var buf: [48]u8 = undefined;
        const ra_str = std.fmt.bufPrint(&buf, " (ra=0x{x})", .{ra}) catch "";
        consoleWritePolled(ra_str);
    }
    consoleWritePolled("\r\n");
    powerOff(true);
}

pub fn mmuSetPageAllocator(alloc: hal.PageAllocFn, free: hal.PageFreeFn) void {
    mmu.setPageAllocator(alloc, free);
}

pub fn mmuCreateUser(tpa_size: usize) !UserMmu {
    return try mmu.createUser(tpa_size);
}

pub fn mmuMaxTpaSize() usize {
    return mmu.maxTpaSize();
}

pub fn mmuSwitchUser(mmu_ctx: ?UserMmu) void {
    mmu.switchUser(mmu_ctx);
}

pub fn mmuDestroyUser(mmu_ctx: *UserMmu) void {
    mmu.destroyUser(mmu_ctx);
}

pub fn fpSave(_: *UserFpState) void {}

pub fn fpRestore(_: *const UserFpState) void {}

pub fn fpClear() void {}

pub fn getKernelRsp0() usize {
    return 0;
}

pub fn setKernelRsp0(_: usize) void {}

pub fn fenceI() void {
    csr.fenceI();
}

pub fn isValidUserRange(user_addr: usize, len: usize) bool {
    return user_mem.isValidUserRange(user_addr, len, mmu.activeTpaSize());
}

pub fn copyFromUser(dst: []u8, user_addr: usize) bool {
    if (!isValidUserRange(user_addr, dst.len) or !mmu.lazy.ensure(user_addr, dst.len)) return false;
    return user_mem.copyFromUser(dst, user_addr, mmu.activeTpaSize());
}

pub fn copyToUser(user_addr: usize, src: []const u8) bool {
    if (!isValidUserRange(user_addr, src.len) or !mmu.lazy.ensure(user_addr, src.len)) return false;
    return user_mem.copyToUser(user_addr, src, mmu.activeTpaSize());
}

pub fn zeroUser(user_addr: usize, len: usize) bool {
    if (!isValidUserRange(user_addr, len)) return false;
    mmu.lazy.zero(user_addr, len);
    return true;
}

pub fn takeUserOutOfMemory() bool {
    return mmu.lazy.takeStarved();
}

pub fn setSyscallHandler(handler: ?hal.SyscallHandler) void {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    syscall_handler = handler;
}

pub fn setUserTickHandler(handler: ?hal.UserTickHandler) void {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    user_tick_handler = handler;
}

pub fn enterUser(entry: usize, user_sp: usize) hal.UserExit {
    const prev_irq = disableInterrupts();
    defer restoreInterrupts(prev_irq);
    user_exit_result = .aborted;
    enter_user_asm(entry, user_sp);
    return user_exit_result;
}
