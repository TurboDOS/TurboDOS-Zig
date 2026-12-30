//! PC platform wiring (x86-64): PVH boot, 8259 PIC, 8254 timer, COM1 and a
//! virtio-net PCI card. QEMU: `-machine pc` or `q35`.

const std = @import("std");
const build_options = @import("build_options");
const cpu = @import("../../arch/x86_64/cpu.zig");
const ctx_mod = @import("../../arch/x86_64/context.zig");
const mmu = @import("../../arch/x86_64/mmu.zig");
const pic = @import("../../arch/x86_64/pic.zig");
const port = @import("../../arch/x86_64/port.zig");
const user_mem = @import("../../arch/x86_64/user_mem.zig");
const dtb = @import("../../drivers/dtb.zig");
const uart = @import("../../drivers/uart16550.zig");
const virtio_net = @import("../../drivers/virtio_net.zig");
const virtio_pci = @import("../../drivers/virtio_pci.zig");
const hal = @import("../../hal.zig");
const pvh = @import("pvh.zig");

extern fn enter_user_asm(entry: usize, user_sp: usize, rsp0_ptr: usize) callconv(.c) void;
extern const __kernel_start: u8;
extern const __kernel_end: u8;

pub const Context = ctx_mod.Context;
pub const ProcessEntry = ctx_mod.ProcessEntry;
pub const hw_info_name = "PVH";
pub const fault_names = [3][]const u8{ "vector", "rip", "cr2" };

const COM1: u16 = 0x3F8;
const COM1_IRQ: usize = 4;
const TIMER_IRQ: usize = 0;
const TICK_HZ: u32 = 50;
const LOW_RAM_END: usize = 0x10_0000; // memory below 1 MiB is not used

var ram_end_phys: usize = 0;
var tick_counter: u64 = 0;
var initialized: bool = false;

var console_rx_handler: ?hal.InterruptHandler = null;
var console_tx_handler: ?hal.InterruptHandler = null;
var timer_handler: ?hal.InterruptHandler = null;
var link_handler: ?hal.InterruptHandler = null;
var tx_wait_handler: ?hal.TxWaitHandler = null;
var syscall_handler: ?hal.SyscallHandler = null;
var user_tick_handler: ?hal.UserTickHandler = null;
var user_exit_result: hal.UserExit = .aborted;

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    var buf: [160]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "\r\nFATAL: " ++ fmt ++ "\r\n", args) catch "\r\nFATAL\r\n";
    uart.write(msg);
    powerOff();
}

/// ACPI S5 through the PM1a control register, where QEMU's `pc` (0x604) and
/// `q35` (0x604 too, since 2.x) put it. A real PC stays halted.
fn powerOff() noreturn {
    _ = cpu.disableInterrupts();
    port.out16(0x604, 0x2000);
    cpu.haltForever();
}

fn pciAddress(devfn: u8, offset: u8) u32 {
    return 0x8000_0000 | (@as(u32, devfn) << 8) | (offset & 0xFC);
}

fn pciRead(devfn: u8, offset: u8) u32 {
    port.out32(0xCF8, pciAddress(devfn, offset));
    return port.in32(0xCFC);
}

fn pciWrite(devfn: u8, offset: u8, val: u32) void {
    port.out32(0xCF8, pciAddress(devfn, offset));
    port.out32(0xCFC, val);
}

fn uartRead(base: usize, offset: usize) u8 {
    return port.in8(@intCast(base + offset));
}

fn uartWrite(base: usize, offset: usize, val: u8) void {
    port.out8(@intCast(base + offset), val);
}

fn mapMmio(phys: u64, len: u32) ?usize {
    if (phys < mmu.MMIO_PHYS_BASE or phys + len > 0x1_0000_0000) return null;
    return mmu.MMIO_WINDOW + (@as(usize, @intCast(phys)) - mmu.MMIO_PHYS_BASE);
}

fn fenceIo() void {
    cpu.fence();
}

fn irqDisable() usize {
    return cpu.disableInterrupts();
}

fn irqRestore(state: usize) void {
    cpu.restoreInterrupts(state);
}

fn virtToPhys(virt: usize) u64 {
    return mmu.virtToPhys(virt);
}

pub fn init(_: usize, start_info: usize) void {
    cpu.init();
    uart.init(COM1, .{ .read = uartRead, .write = uartWrite });

    const kernel_phys = mmu.virtToPhys(@intFromPtr(&__kernel_start));
    const end = pvh.ramEndAbove(start_info, kernel_phys, mmu.KERNEL_OFFSET) catch |err|
        fail("no memory map from the PVH loader: {s}", .{@errorName(err)});
    ram_end_phys = @intCast(@min(end, mmu.MAX_RAM));

    pic.init(@intCast(cpu.VEC_IRQ0));
    pic.enableIrq(COM1_IRQ);
    uart.enableRxInterrupt();

    if (build_options.has_cktvio) initLink();

    pic.startTimer(TICK_HZ);
    pic.enableIrq(TIMER_IRQ);
    initialized = true;
    cpu.enableInterrupts();
}

fn initLink() void {
    const irq = virtio_pci.probe(.{
        .read = pciRead,
        .write = pciWrite,
        .mapMmio = mapMmio,
    }) catch |err| fail("virtio-net PCI card: {s}", .{@errorName(err)});
    if (irq == null) return;

    var info: dtb.DtbInfo = .{};
    info.virtio_mmio[0] = .{ .base = 1, .irq = irq.? }; // virtio_pci knows the address
    info.virtio_mmio_count = 1;
    _ = virtio_net.init(&info, .{
        .fenceIo = fenceIo,
        .disableInterrupts = irqDisable,
        .restoreInterrupts = irqRestore,
        .enableIrq = pic.enableIrq,
        .readReg = virtio_pci.readReg,
        .writeReg = virtio_pci.writeReg,
        .readConfigByte = virtio_pci.readConfigByte,
        .virtToPhys = virtToPhys,
    }) catch |err| fail("virtio-net init failed: {s}", .{@errorName(err)});
}

fn handleIrq(irq: usize, from_user: bool) usize {
    if (pic.isSpurious(irq)) return 0;

    if (irq == TIMER_IRQ) {
        const tc: *volatile u64 = &tick_counter;
        tc.* = tc.* + 1;
        pic.endOfInterrupt(irq);
        if (timer_handler) |h| h();
        if (from_user) {
            if (user_tick_handler) |uh| {
                cpu.enableInterrupts();
                const keep_going = uh();
                _ = cpu.disableInterrupts();
                if (!keep_going) {
                    user_exit_result = .aborted;
                    return 1;
                }
            }
        }
        return 0;
    }

    if (irq == COM1_IRQ) {
        const ev = uart.handleInterrupt();
        // The PIC sees only edges: drop the line so that a request that came
        // in meanwhile raises it again.
        uart.rearmInterrupts();
        if (ev.rx_ready) {
            if (console_rx_handler) |h| h();
        }
        if (ev.tx_drained) {
            if (console_tx_handler) |h| h();
        }
    } else if (build_options.has_cktvio and virtio_net.isAvailable() and irq == virtio_net.irq()) {
        if (virtio_net.handleInterrupt()) {
            if (link_handler) |h| h();
        }
    }
    pic.endOfInterrupt(irq);
    return 0;
}

/// Called by `trap.S` for every vector. Non-zero ends the running program.
export fn trapDispatch(tf: *cpu.TrapFrame) callconv(.c) usize {
    const from_user = (tf.cs & 3) == 3;
    // Always: an interrupt can also arrive inside copyFromUser/copyToUser, and
    // the CPU leaves AC set then. `iretq` gives the copy its AC back.
    cpu.denyUserAccess();

    if (tf.vector >= cpu.VEC_IRQ0 and tf.vector < cpu.VEC_IRQ0 + 16) {
        return handleIrq(tf.vector - cpu.VEC_IRQ0, from_user);
    }

    if (from_user) {
        if (tf.vector == cpu.VEC_SYSCALL) {
            const handler = syscall_handler orelse {
                user_exit_result = .aborted;
                return 1;
            };
            cpu.enableInterrupts();
            const res = handler(tf.rax, tf.rdi, tf.rsi, tf.rdx);
            _ = cpu.disableInterrupts();
            switch (res) {
                .continue_with_result => |val| {
                    tf.rax = val;
                    return 0;
                },
                .exit => |code| user_exit_result = .{ .exited = code },
                .aborted => user_exit_result = .aborted,
            }
            return 1;
        }
        user_exit_result = .{ .fault = .{
            .scause = tf.vector,
            .sepc = tf.rip,
            .stval = if (tf.vector == cpu.VEC_PAGE_FAULT) cpu.readCr2() else 0,
        } };
        return 1;
    }

    var buf: [160]u8 = undefined;
    const msg = std.fmt.bufPrint(
        &buf,
        "\r\n[TRAP] unhandled exception vector={d} err=0x{x} rip=0x{x} cr2=0x{x}\r\n",
        .{ tf.vector, tf.err, tf.rip, cpu.readCr2() },
    ) catch "\r\n[TRAP] unhandled exception\r\n";
    uart.write(msg);
    powerOff();
}

comptime {
    _ = &trapDispatch;
}

pub fn consoleWrite(bytes: []const u8) void {
    const waiter = if (initialized and cpu.interruptsEnabled()) tx_wait_handler else null;
    const wait_fn = waiter orelse {
        uart.write(bytes);
        return;
    };
    for (bytes) |ch| {
        while (!consoleTryWrite(ch)) wait_fn();
    }
}

pub fn consoleTryRead() ?u8 {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    return uart.tryReadLocked();
}

pub fn setAttentionChar(ch: u8) void {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    uart.setAttentionCharLocked(ch);
}

pub fn takeAttentionFlag() bool {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    return uart.takeAttentionFlagLocked();
}

pub fn consoleTryWrite(ch: u8) bool {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    return uart.tryWriteByteLocked(ch);
}

pub fn consoleTxReady() bool {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    return uart.hasTxSpaceLocked();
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
        .link => link_handler = handler,
    }
}

pub inline fn enableInterrupts() void {
    cpu.enableInterrupts();
}

pub inline fn disableInterrupts() usize {
    return cpu.disableInterrupts();
}

pub inline fn restoreInterrupts(state: usize) void {
    cpu.restoreInterrupts(state);
}

pub fn ticks50Hz() u64 {
    const tc: *const volatile u64 = &tick_counter;
    return tc.*;
}

pub inline fn waitInterrupt() void {
    cpu.waitInterrupt();
}

/// RAM as the kernel sees it (`mmu.KERNEL_OFFSET` + physical address).
pub fn ramStart() usize {
    return mmu.KERNEL_OFFSET + LOW_RAM_END;
}

pub fn ramSize() usize {
    return ram_end_phys - LOW_RAM_END;
}

pub fn ramPhysStart() u64 {
    return LOW_RAM_END;
}

/// The PVH block lies outside the managed RAM and is not needed after init.
pub fn dtbRange() hal.MemRange {
    return .{ .start = 0, .size = 0 };
}

pub fn kernelRange() hal.MemRange {
    const start = @intFromPtr(&__kernel_start);
    return .{ .start = start, .size = @intFromPtr(&__kernel_end) - start };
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
    return COM1;
}

pub fn timebaseFrequency() u64 {
    return pic.PIT_HZ;
}

pub fn linkAvailable() bool {
    return build_options.has_cktvio and virtio_net.isAvailable();
}

pub fn linkMac() [6]u8 {
    if (!linkAvailable()) return @splat(0);
    return virtio_net.macAddress();
}

pub fn linkSend(frame: []const u8) bool {
    if (!linkAvailable()) return false;
    return virtio_net.sendFrame(frame);
}

pub fn linkTryReceive(buf: []u8) ?usize {
    if (!linkAvailable()) return null;
    return virtio_net.tryReceiveFrame(buf);
}

/// Start value for the link's boot id: the time stamp counter and the
/// battery-backed clock, mixed with the station address.
pub fn bootEntropy() u32 {
    var h: u64 = cpu.readTsc() ^ 0x9E37_79B9_7F4A_7C15;
    for ([_]u8{ 0, 2, 4, 7, 8, 9 }) |reg| {
        port.out8(0x70, reg);
        h = (h ^ port.in8(0x71)) *% 0x100000001B3;
    }
    for (linkMac()) |b| h = (h ^ b) *% 0x100000001B3;
    h = (h ^ (h >> 30)) *% 0xBF58476D1CE4E5B9;
    h = (h ^ (h >> 27)) *% 0x94D049BB133111EB;
    const out: u32 = @truncate(h ^ (h >> 32));
    return if (out == 0) 1 else out;
}

pub fn shutdown() noreturn {
    _ = disableInterrupts();
    uart.flushPolled();
    powerOff();
}

pub fn panicHalt(msg: []const u8, ret_addr: ?usize) noreturn {
    _ = disableInterrupts();
    uart.write("\r\n*** KERNEL PANIC ***\r\n");
    uart.write(msg);
    if (ret_addr) |ra| {
        var buf: [48]u8 = undefined;
        uart.write(std.fmt.bufPrint(&buf, " (ra=0x{x})", .{ra}) catch "");
    }
    uart.write("\r\n");
    powerOff();
}

pub fn mmuSetPageAllocator(alloc: hal.PageAllocFn, free: hal.PageFreeFn) void {
    mmu.setPageAllocator(alloc, free);
}

pub fn mmuCreateUser(tpa_size: usize) !void {
    try mmu.createUser(tpa_size);
}

pub fn mmuDestroyUser() void {
    mmu.destroyUser();
}

/// Nothing to do: x86 keeps the instruction cache coherent, and `iretq` into
/// the program serializes.
pub fn fenceI() void {}

pub fn isValidUserRange(user_addr: usize, len: usize) bool {
    return user_mem.isValidUserRange(user_addr, len, mmu.activeTpaSize());
}

pub fn copyFromUser(dst: []u8, user_addr: usize) bool {
    return user_mem.copyFromUser(dst, user_addr, mmu.activeTpaSize());
}

pub fn copyToUser(user_addr: usize, src: []const u8) bool {
    return user_mem.copyToUser(user_addr, src, mmu.activeTpaSize());
}

pub fn setSyscallHandler(handler: ?hal.SyscallHandler) void {
    syscall_handler = handler;
}

pub fn setUserTickHandler(handler: ?hal.UserTickHandler) void {
    user_tick_handler = handler;
}

pub fn enterUser(entry: usize, user_sp: usize) hal.UserExit {
    const prev_irq = disableInterrupts();
    defer restoreInterrupts(prev_irq);
    user_exit_result = .aborted;
    enter_user_asm(entry, user_sp, cpu.rsp0Ptr());
    return user_exit_result;
}
