//! QEMU RISC-V `virt` platform wiring (RV64 and RV32).
//!
//! Connects DTB discovery, PLIC, 16550A UART0, and 50 Hz SBI timer.

const std = @import("std");
const build_options = @import("build_options");
const csr = @import("../../arch/riscv/csr.zig");
const ctx_mod = @import("../../arch/riscv/context.zig");
const plic = @import("../../arch/riscv/plic.zig");
const dtb = @import("../../drivers/dtb.zig");
const uart = @import("../../drivers/uart16550.zig");
const virtio_net = @import("../../drivers/virtio_net.zig");
const virtio_blk = if (build_options.has_disk_virtio) @import("../../drivers/virtio_blk.zig") else struct {};
const virtio_rng = @import("../../drivers/virtio_rng.zig");
const uart_comm = @import("../../drivers/uart_comm.zig");
const pci_serial = @import("../../drivers/pci_serial.zig");
const hal = @import("../../hal.zig");
const user_mem = @import("../../arch/riscv/user_mem.zig");
const mmu = switch (build_options.arch) {
    .rv64 => @import("../../arch/riscv/mmu_sv39.zig"),
    .rv32 => @import("../../arch/riscv/mmu_sv32.zig"),
    else => @compileError("PLAT_QEMU_VIRT needs ARCH_RV64 or ARCH_RV32"),
};

extern fn trap_entry() callconv(.c) void;
extern fn enter_user_asm(entry: usize, user_sp: usize) callconv(.c) void;
extern fn save_user_fp(state: *UserFpState) callconv(.c) void;
extern fn restore_user_fp(state: *const UserFpState) callconv(.c) void;
extern fn clear_user_fp_safe() callconv(.c) void;
extern const __kernel_start: u8;
extern const __kernel_end: u8;

pub const Context = ctx_mod.Context;
pub const ProcessEntry = ctx_mod.ProcessEntry;
pub const UserMmu = mmu.UserMmu;

pub const UserFpState = extern struct {
    f: [32]u64 align(16) = @splat(0),
    fcsr: u32 = 0,
    _pad0: u32 = 0,
    initialized: bool = false,
    _pad1: [7]u8 = @splat(0),
};

comptime {
    if (@offsetOf(UserFpState, "f") != 0 or @offsetOf(UserFpState, "fcsr") != 256) {
        @compileError("UserFpState layout mismatch with user_enter.S");
    }
}

const FALLBACK_VIRT_UART_BASE: usize = 0x1000_0000;
const TICK_HZ: u64 = 50;

var initialized: bool = false;
var info: dtb.DtbInfo = .{};
var tick_interval: u64 = 200_000; // updated from DTB timebase-frequency / 50
var next_tick_deadline: u64 = 0;
var tick_counter: u64 = 0;

var console_rx_handler: ?hal.InterruptHandler = null;
var console_tx_handler: ?hal.InterruptHandler = null;
var timer_handler: ?hal.InterruptHandler = null;
var link_handler: ?hal.InterruptHandler = null;
var disk_handler: ?hal.InterruptHandler = null;
var comm_handler: ?hal.InterruptHandler = null;
var tx_wait_handler: ?hal.TxWaitHandler = null;
var syscall_handler: ?hal.SyscallHandler = null;
var user_tick_handler: ?hal.UserTickHandler = null;
var user_exit_result: hal.UserExit = .aborted;

var reserved_buf: [dtb.MAX_RESERVED_RANGES]hal.PhysRange = @splat(.{ .start = 0, .size = 0 });
var reserved_len: usize = 0;

fn fenceIo() void {
    csr.fenceIo();
}

fn irqDisable() usize {
    return csr.disableInterrupts();
}

fn irqRestore(state: usize) void {
    csr.restoreInterrupts(state);
}

fn enablePlicIrq(irq: u32) void {
    plic.enableIrq(irq, 1);
}

/// The physical address of the device that the drivers know as `base`.
fn physOf(devices: *const dtb.DtbInfo, base: usize) usize {
    for (devices.virtio_mmio, info.virtio_mmio) |d, phys| if (d.base == base) return phys.base;
    return base;
}

pub fn init(hartid: usize, dtb_phys: usize) void {
    info = dtb.parse(dtb_phys) catch |err| {
        // Fallback UART output before DTB discovery succeeds.
        uart.init(FALLBACK_VIRT_UART_BASE, .{});
        var buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "\r\nFATAL: DTB parse failed: {s}\r\n", .{@errorName(err)}) catch
            "\r\nFATAL: DTB parse failed\r\n";
        uart.write(msg);
        csr.sbiShutdown(true);
    };

    mmu.initKernel(info.ram_base, info.ram_size);
    uart.init(mmu.mmio(info.uart_base), .{});

    reserved_len = info.reserved_count;
    for (0..reserved_len) |i| {
        reserved_buf[i] = .{
            .start = info.reserved_ranges[i].start,
            .size = info.reserved_ranges[i].size,
        };
    }

    if (info.timebase_freq >= TICK_HZ) {
        tick_interval = info.timebase_freq / TICK_HZ;
    }

    plic.init(mmu.mmio(info.plic_base), hartid);
    if (info.uart_irq != 0) {
        plic.enableIrq(info.uart_irq, 1);
    }
    uart.enableRxInterrupt();

    // The drivers get the addresses at which the kernel sees the devices.
    var devices = info;
    for (devices.virtio_mmio[0..devices.virtio_mmio_count]) |*d| d.base = mmu.mmio(d.base);

    if (build_options.has_cktvio) {
        _ = virtio_net.init(&devices, .{
            .fenceIo = fenceIo,
            .disableInterrupts = irqDisable,
            .restoreInterrupts = irqRestore,
            .enableIrq = enablePlicIrq,
        }) catch |err| {
            if (err == error.LegacyDeviceVersion) {
                const fail = virtio_net.last_probe_failure;
                var buf: [200]u8 = undefined;
                const msg = std.fmt.bufPrint(
                    &buf,
                    "\r\nFATAL: virtio-net at 0x{x} has VirtIO MMIO version {d} (legacy v1). Pass -global virtio-mmio.force-legacy=false to QEMU.\r\n",
                    .{ physOf(&devices, fail.base), fail.version },
                ) catch "\r\nFATAL: legacy virtio-net detected; pass -global virtio-mmio.force-legacy=false\r\n";
                uart.write(msg);
            } else {
                var buf: [128]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "\r\nFATAL: virtio-net init failed: {s}\r\n", .{@errorName(err)}) catch
                    "\r\nFATAL: virtio-net init failed\r\n";
                uart.write(msg);
            }
            csr.sbiShutdown(true);
        };
    }

    if (build_options.has_disk_virtio) {
        _ = virtio_blk.init(&devices, .{
            .fenceIo = fenceIo,
            .disableInterrupts = irqDisable,
            .restoreInterrupts = irqRestore,
            .enableIrq = enablePlicIrq,
            .log = uart.write,
        }) catch |err| {
            if (err == error.LegacyDeviceVersion) {
                const fail = virtio_blk.last_probe_failure;
                var buf: [200]u8 = undefined;
                const msg = std.fmt.bufPrint(
                    &buf,
                    "\r\nFATAL: virtio-blk at 0x{x} has VirtIO MMIO version {d} (legacy v1). Pass -global virtio-mmio.force-legacy=false to QEMU.\r\n",
                    .{ physOf(&devices, fail.base), fail.version },
                ) catch "\r\nFATAL: legacy virtio-blk detected; pass -global virtio-mmio.force-legacy=false\r\n";
                uart.write(msg);
            } else {
                var buf: [128]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "\r\nFATAL: virtio-blk init failed: {s}\r\n", .{@errorName(err)}) catch
                    "\r\nFATAL: virtio-blk init failed\r\n";
                uart.write(msg);
            }
            csr.sbiShutdown(true);
        };
    }

    if (build_options.has_rndmgr) _ = virtio_rng.init(&devices, .{ .fenceIo = fenceIo });
    if (build_options.has_comuart) initSerialPorts();

    // Direct trap vector mode (lower 2 bits = 0), with sscratch == 0 in S-mode.
    csr.writeSscratch(0);
    csr.writeStvec(@intFromPtr(&trap_entry) & ~@as(usize, 0x3));

    // Schedule first 50 Hz timer tick.
    const now = csr.readTime();
    next_tick_deadline = now + tick_interval;
    csr.sbiSetTimer(next_tick_deadline);

    // Enable supervisor timer & external interrupts, then global SSTATUS.SIE.
    csr.setSie(csr.SIE_STIE | csr.SIE_SEIE);
    _ = csr.setSstatus(csr.SSTATUS_SIE);

    initialized = true;
}

fn pciRegister(devfn: u8, offset: u8) *volatile u32 {
    return @ptrFromInt(mmu.mmio(info.pci.?.config + (@as(usize, devfn) << 12) + (offset & 0xFC)));
}

fn pciRead(devfn: u8, offset: u8) u32 {
    return pciRegister(devfn, offset).*;
}

fn pciWrite(devfn: u8, offset: u8, val: u32) void {
    pciRegister(devfn, offset).* = val;
    csr.fenceIo();
}

/// On RV32 a program's memory lies over the I/O space of the PCI bus. The kernel is where
/// it is without paging, so paging is off for the access.
const pci_io = struct {
    fn read(base: usize, offset: usize) u8 {
        const irq = csr.disableInterrupts();
        defer csr.restoreInterrupts(irq);
        const satp = csr.readSatp();
        csr.writeSatp(0);
        defer csr.writeSatp(satp);
        return @as(*volatile u8, @ptrFromInt(base + offset)).*;
    }

    fn write(base: usize, offset: usize, val: u8) void {
        const irq = csr.disableInterrupts();
        defer csr.restoreInterrupts(irq);
        const satp = csr.readSatp();
        csr.writeSatp(0);
        defer csr.writeSatp(satp);
        @as(*volatile u8, @ptrFromInt(base + offset)).* = val;
    }
};

fn noMemory(_: u64, _: u32) ?usize {
    return null;
}

/// Serial ports on PCI cards. The firmware gives the cards no addresses.
fn initSerialPorts() void {
    uart_comm.init(.{ .disable = irqDisable, .restore = irqRestore });
    const pci = info.pci orelse return;
    if (pci.io_size == 0) return;
    var window: pci_serial.Window = .{ .next = 0x1000, .end = @min(pci.io_size, 0x1_0000) };
    var found: [uart_comm.PORTS]pci_serial.Found = undefined;
    var channel: usize = 0;
    for (found[0..pci_serial.find(.{ .read = pciRead, .write = pciWrite, .mapMmio = noMemory }, &window, &found)]) |f| {
        if (f.pin < 1 or f.pin > 4) continue;
        const irq = pci.irqs[((f.devfn >> 3) + f.pin - 1) % 4];
        const place: uart_comm.Place = if (build_options.arch == .rv32)
            .{ .base = pci.io + f.port, .irq = irq, .read = pci_io.read, .write = pci_io.write }
        else
            .{ .base = mmu.mmio(pci.io + f.port), .irq = irq };
        if (irq == 0 or !uart_comm.add(channel, place)) continue;
        plic.enableIrq(irq, 1);
        channel += 1;
    }
}

export fn trapDispatch(tf: *csr.TrapFrame) callconv(.c) usize {
    const is_irq = (tf.scause & csr.CAUSE_INTERRUPT_BIT) != 0;
    const code = tf.scause & ~csr.CAUSE_INTERRUPT_BIT;
    const from_user = (tf.sstatus & csr.SSTATUS_SPP) == 0;

    if (is_irq) {
        switch (code) {
            csr.CAUSE_SUPERVISOR_TIMER => {
                const tc: *volatile u64 = &tick_counter;
                const now = csr.readTime();
                while (next_tick_deadline <= now) {
                    tc.* = tc.* + 1;
                    next_tick_deadline +%= tick_interval;
                }
                csr.sbiSetTimer(next_tick_deadline);
                if (build_options.has_comuart and uart_comm.tick()) if (comm_handler) |h| h();
                if (timer_handler) |h| h();
                if (from_user) {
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
            },
            csr.CAUSE_SUPERVISOR_EXTERNAL => {
                const irq = plic.claim();
                if (irq != 0) {
                    var woke = false;
                    if (irq == info.uart_irq) {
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
                    } else if (build_options.has_cktvio and virtio_net.isAvailable() and irq == virtio_net.irq()) {
                        if (virtio_net.handleInterrupt()) {
                            if (link_handler) |h| {
                                h();
                                woke = true;
                            }
                        }
                    } else if (build_options.has_disk_virtio and virtio_blk.handleIrq(irq)) {
                        if (disk_handler) |h| {
                            h();
                            woke = true;
                        }
                    } else if (build_options.has_comuart and uart_comm.handleInterrupt(irq)) {
                        if (comm_handler) |h| {
                            h();
                            woke = true;
                        }
                    }
                    plic.complete(irq);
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
                }
            },
            else => {},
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
    csr.sbiShutdown(true);
}

comptime {
    _ = &trapDispatch;
}

fn consoleWritePolled(bytes: []const u8) void {
    if (!initialized) {
        // Allow early panic output if UART has not been initialized yet.
        if (info.uart_base == 0) uart.init(FALLBACK_VIRT_UART_BASE, .{});
    }
    uart.write(bytes);
}

pub const comm = @import("../../drivers/comm_channels.zig");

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
    return @intCast(info.ram_base);
}

pub fn ramSize() usize {
    const max_usize = std.math.maxInt(usize);
    if (info.ram_size > max_usize) return max_usize;
    return @intCast(info.ram_size);
}

pub fn ramInstalled() u64 {
    return ramSize();
}

pub fn dtbRange() hal.MemRange {
    return .{
        .start = info.dtb_start,
        .size = info.dtb_size,
    };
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
    return reserved_buf[0..reserved_len];
}

pub fn contextInit(ctx: *Context, stack_top: usize, entry: ProcessEntry, arg: usize) void {
    ctx_mod.contextInit(ctx, stack_top, entry, arg);
}

pub inline fn contextSwitch(from: *Context, to: *const Context) void {
    ctx_mod.contextSwitch(from, to);
}

pub fn consoleDeviceAddr() usize {
    return info.uart_base;
}

pub fn timebaseFrequency() u64 {
    return info.timebase_freq;
}

pub fn linkAvailable() bool {
    return build_options.has_cktvio and virtio_net.isAvailable();
}

pub fn linkMac() [6]u8 {
    if (!build_options.has_cktvio or !virtio_net.isAvailable()) return @splat(0);
    return virtio_net.macAddress();
}

pub fn linkSend(frame: []const u8) bool {
    if (!build_options.has_cktvio or !virtio_net.isAvailable()) return false;
    return virtio_net.sendFrame(frame);
}

pub fn linkTransmitRoom() usize {
    return if (linkAvailable()) virtio_net.transmitRoom() else 0;
}

pub fn linkTryReceive(buf: []u8) ?usize {
    if (!build_options.has_cktvio or !virtio_net.isAvailable()) return null;
    return virtio_net.tryReceiveFrame(buf);
}

fn mapDiskError(err: anytype) hal.DiskError {
    return switch (err) {
        error.InvalidDevice => error.InvalidDevice,
        error.ReadOnly => error.ReadOnly,
        error.IoError => error.IoError,
        error.NotReady => error.NotReady,
        error.Unsupported => error.Unsupported,
    };
}

pub fn setDiskWaitHandler(handler: ?hal.DiskWaitHandler) void {
    if (!build_options.has_disk_virtio) return;
    virtio_blk.setWaitHandler(handler);
}

pub fn diskCount() usize {
    if (!build_options.has_disk_virtio) return 0;
    return virtio_blk.deviceCount();
}

pub fn diskInfo(idx: usize) ?hal.DiskInfo {
    if (!build_options.has_disk_virtio) return null;
    const d = virtio_blk.deviceInfo(idx) orelse return null;
    return .{
        .sector_count = d.sector_count,
        .sector_size = d.sector_size,
        .read_only = d.read_only,
        .flush_supported = d.flush_supported,
        .name = d.name,
        .name_len = d.name_len,
    };
}

pub fn diskIsComplete(idx: usize) bool {
    if (!build_options.has_disk_virtio) return true;
    return virtio_blk.isComplete(idx);
}

pub fn diskReadSectors(idx: usize, lba: u64, count: usize, buf: []u8) hal.DiskError!void {
    if (!build_options.has_disk_virtio) return error.InvalidDevice;
    virtio_blk.readSectors(idx, lba, count, buf) catch |err| return mapDiskError(err);
}

pub fn diskWriteSectors(idx: usize, lba: u64, count: usize, buf: []const u8) hal.DiskError!void {
    if (!build_options.has_disk_virtio) return error.InvalidDevice;
    virtio_blk.writeSectors(idx, lba, count, buf) catch |err| return mapDiskError(err);
}

pub fn diskFlush(idx: usize) hal.DiskError!void {
    if (!build_options.has_disk_virtio) return error.InvalidDevice;
    virtio_blk.flush(idx) catch |err| return mapDiskError(err);
}

/// From the entropy device, and the first time from the seed that QEMU puts into
/// the device tree, so there are random numbers without that device too.
pub fn hardwareRandom(out: *[32]u8) bool {
    if (virtio_rng.take(out)) return true;
    const S = struct {
        var seed_used = false;
    };
    if (S.seed_used or info.rng_seed_len < out.len) return false;
    S.seed_used = true;
    out.* = info.rng_seed;
    return true;
}

pub fn bootEntropy() u32 {
    var h: u64 = csr.readTime() ^ 0x9E37_79B9_7F4A_7C15;
    for (info.rng_seed[0..info.rng_seed_len]) |b| {
        h ^= b;
        h *%= 0x100000001B3;
    }
    const mac = linkMac();
    for (mac) |b| {
        h ^= b;
        h *%= 0x100000001B3;
    }
    h ^= @as(u64, ticks50Hz()) << 16;
    h = (h ^ (h >> 30)) *% 0xBF58476D1CE4E5B9;
    h = (h ^ (h >> 27)) *% 0x94D049BB133111EB;
    h ^= h >> 31;
    const out: u32 = @truncate(h ^ (h >> 32));
    return if (out == 0) 1 else out;
}

pub fn shutdown() noreturn {
    _ = disableInterrupts();
    uart.flushPolled();
    csr.sbiShutdown(false);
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
    csr.sbiShutdown(true);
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

pub fn fpSave(state: *UserFpState) void {
    save_user_fp(state);
    state.initialized = true;
}

pub fn fpRestore(state: *const UserFpState) void {
    if (state.initialized) {
        restore_user_fp(state);
    } else {
        clear_user_fp_safe();
    }
}

pub fn fpClear() void {
    clear_user_fp_safe();
}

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
