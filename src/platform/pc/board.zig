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
const virtio_blk = if (build_options.has_disk_virtio) @import("../../drivers/virtio_blk.zig") else struct {};
const virtio_pci = @import("../../drivers/virtio_pci.zig");
const uart_comm = @import("../../drivers/uart_comm.zig");
const pci_serial = @import("../../drivers/pci_serial.zig");
const virtio_rng = @import("../../drivers/virtio_rng.zig");
const hal = @import("../../hal.zig");
const pvh = @import("pvh.zig");

extern fn enter_user_asm(entry: usize, user_sp: usize, rsp0_ptr: usize, cs: usize, ss: usize, data_sel: usize) callconv(.c) void;
extern fn save_user_fp(state: *UserFpState) callconv(.c) void;
extern fn restore_user_fp(state: *const UserFpState) callconv(.c) void;
extern fn clear_user_fp() callconv(.c) void;
extern const __kernel_start: u8;
extern const __kernel_end: u8;

pub const Context = ctx_mod.Context;
pub const ProcessEntry = ctx_mod.ProcessEntry;
pub const UserMmu = mmu.UserMmu;

pub const UserFpState = extern struct {
    fx: [512]u8 align(16) = @splat(0),
    initialized: bool = false,
    _pad: [15]u8 = @splat(0),
};

comptime {
    if (@offsetOf(UserFpState, "fx") != 0 or @alignOf(UserFpState) < 16) {
        @compileError("UserFpState layout mismatch with trap.S");
    }
}
pub const hw_info_name = "PVH";
pub const fault_names = [3][]const u8{ "vector", "rip", "cr2" };

const COM1: u16 = 0x3F8;
const COM1_IRQ: usize = 4;
const TIMER_IRQ: usize = 0;
/// COM2 to COM4: comm channels 0 to 2, also when one is missing. Ports on PCI cards
/// come after them.
const isa_ports = [_]struct { base: u16, irq: u32 }{
    .{ .base = 0x2F8, .irq = 3 },
    .{ .base = 0x3E8, .irq = 4 },
    .{ .base = 0x2E8, .irq = 3 },
};
const TICK_HZ: u32 = 50;
const LOW_RAM_END: usize = 0x10_0000; // memory below 1 MiB is not used

var ram_buf: [16]mmu.PhysRange = undefined;
/// RAM above 1 MiB, sorted. On a PC with more than about 3 GiB it has a hole.
var ram_ranges: []mmu.PhysRange = &.{};
var hole_buf: [ram_buf.len]hal.PhysRange = undefined;
/// Where the kernel's image and the page tables behind it end.
var kernel_end_phys: usize = 0;
var tick_counter: u64 = 0;
var initialized: bool = false;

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

var net_pci_dev: virtio_pci.PciDevice = .{};
var rng_pci_dev: [1]virtio_pci.PciDevice = @splat(.{});
var blk_pci_devs: [dtb.MAX_VIRTIO_MMIO]virtio_pci.PciDevice = @splat(.{});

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

    ram_ranges = pvh.ramRanges(start_info, mmu.KERNEL_OFFSET, LOW_RAM_END, mmu.MAX_RAM, &ram_buf) catch |err|
        fail("no memory map from the PVH loader: {s}", .{@errorName(err)});
    const ram_end = ram_ranges[ram_ranges.len - 1].end;
    const tables = std.mem.alignForward(usize, mmu.virtToPhys(@intFromPtr(&__kernel_end)), mmu.PAGE_SIZE);
    kernel_end_phys = tables + mmu.ramTablesSize(ram_end);
    const fits = for (ram_ranges) |r| {
        if (r.start <= LOW_RAM_END and r.end >= kernel_end_phys) break true;
    } else false;
    if (!fits) fail("not enough memory at 1 MiB", .{});
    mmu.mapRam(ram_ranges, ram_end, tables) catch |err|
        fail("can't map the memory: {s}", .{@errorName(err)});

    pic.init(@intCast(cpu.VEC_IRQ0));
    pic.enableIrq(COM1_IRQ);
    uart.enableRxInterrupt();

    if (build_options.has_cktvio) initLink();
    if (build_options.has_disk_virtio) initDisks();
    if (build_options.has_rndmgr) initRandom();
    if (build_options.has_comuart) initSerialPorts();

    pic.startTimer(TICK_HZ);
    pic.enableIrq(TIMER_IRQ);
    initialized = true;
    cpu.enableInterrupts();
}

fn initLink() void {
    var found_devs: [1]virtio_pci.PciDevice = @splat(.{});
    const found = virtio_pci.probeKind(.{
        .read = pciRead,
        .write = pciWrite,
        .mapMmio = mmu.mapDevice,
    }, .net, &found_devs) catch |err| fail("virtio-net PCI card: {s}", .{@errorName(err)});
    if (found == 0) return;
    net_pci_dev = found_devs[0];

    var info: dtb.DtbInfo = .{};
    info.virtio_mmio[0] = .{ .base = @intFromPtr(&net_pci_dev), .irq = net_pci_dev.irq };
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

fn initSerialPorts() void {
    uart_comm.init(.{ .disable = irqDisable, .restore = irqRestore });
    uart_comm.console_irq = COM1_IRQ;
    for (isa_ports, 0..) |p, i| {
        if (uart_comm.add(i, .{ .base = p.base, .irq = p.irq, .read = uartRead, .write = uartWrite, .edge = true })) pic.enableIrq(p.irq);
    }
    var found: [uart_comm.PORTS - isa_ports.len]pci_serial.Found = undefined;
    const cfg: pci_serial.ConfigOps = .{ .read = pciRead, .write = pciWrite, .mapMmio = mmu.mapDevice };
    var channel: usize = isa_ports.len;
    for (found[0..pci_serial.find(cfg, null, &found)]) |f| {
        if (f.line < 3 or f.line > 15) continue;
        if (!uart_comm.add(channel, .{ .base = f.port, .irq = f.line, .read = uartRead, .write = uartWrite })) continue;
        pic.enableIrq(f.line);
        channel += 1;
    }
}

/// The entropy device is optional, and so is one that works.
fn initRandom() void {
    const found = virtio_pci.probeKind(.{
        .read = pciRead,
        .write = pciWrite,
        .mapMmio = mmu.mapDevice,
    }, .rng, &rng_pci_dev) catch return;
    if (found == 0) return;
    var info: dtb.DtbInfo = .{};
    info.virtio_mmio[0] = .{ .base = @intFromPtr(&rng_pci_dev[0]), .irq = 0 };
    info.virtio_mmio_count = 1;
    _ = virtio_rng.init(&info, .{
        .fenceIo = fenceIo,
        .readReg = virtio_pci.readReg,
        .writeReg = virtio_pci.writeReg,
        .virtToPhys = virtToPhys,
    });
}

fn initDisks() void {
    if (!build_options.has_disk_virtio) return;
    const found = virtio_pci.probeKind(.{
        .read = pciRead,
        .write = pciWrite,
        .mapMmio = mmu.mapDevice,
    }, .blk, &blk_pci_devs) catch |err| fail("virtio-blk PCI card: {s}", .{@errorName(err)});
    if (found == 0) return;

    var info: dtb.DtbInfo = .{};
    for (0..found) |i| {
        info.virtio_mmio[i] = .{ .base = @intFromPtr(&blk_pci_devs[i]), .irq = blk_pci_devs[i].irq };
    }
    info.virtio_mmio_count = found;
    _ = virtio_blk.init(&info, .{
        .fenceIo = fenceIo,
        .disableInterrupts = irqDisable,
        .restoreInterrupts = irqRestore,
        .enableIrq = pic.enableIrq,
        .log = uart.write,
        .readReg = virtio_pci.readReg,
        .writeReg = virtio_pci.writeReg,
        .readConfigByte = virtio_pci.readConfigByte,
        .virtToPhys = virtToPhys,
    }) catch |err| fail("virtio-blk init failed: {s}", .{@errorName(err)});
}

/// Tells whether a process has been woken.
fn serveConsole() bool {
    var woke = false;
    const ev = uart.handleInterrupt();
    // The PIC sees only edges: drop the line so that a request that came
    // in meanwhile raises it again.
    uart.rearmInterrupts();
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

fn handleIrq(irq: usize, from_user: bool) usize {
    if (pic.isSpurious(irq)) return 0;

    if (irq == TIMER_IRQ) {
        const tc: *volatile u64 = &tick_counter;
        tc.* = tc.* + 1;
        pic.endOfInterrupt(irq);
        if (build_options.has_comuart) {
            if (uart_comm.tick()) if (comm_handler) |h| h();
            // Another port on the line can have hidden a request of the console.
            if (uart_comm.usesIrq(COM1_IRQ)) _ = serveConsole();
        }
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

    var woke = false;
    if (irq == COM1_IRQ) woke = serveConsole();
    if (build_options.has_comuart and uart_comm.handleInterrupt(@intCast(irq))) {
        if (comm_handler) |h| {
            h();
            woke = true;
        }
    }
    // PCI IRQs can be shared on the 8259 PIC: check all matching VirtIO devices.
    if (build_options.has_cktvio and virtio_net.isAvailable() and irq == virtio_net.irq()) {
        if (virtio_net.handleInterrupt()) {
            if (link_handler) |h| {
                h();
                woke = true;
            }
        }
    }
    if (build_options.has_disk_virtio and virtio_blk.handleIrq(@intCast(irq))) {
        if (disk_handler) |h| {
            h();
            woke = true;
        }
    }
    pic.endOfInterrupt(irq);
    if (from_user and woke) {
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
            const res = if (tf.cs == cpu.SEL_UCODE32)
                // A .386 program: function in EAX, argument in EDX
                handler(@as(u32, @truncate(tf.rax)), @as(u32, @truncate(tf.rdx)), 0, 0)
            else
                handler(tf.rax, tf.rdi, tf.rsi, tf.rdx);
            _ = cpu.disableInterrupts();
            switch (res) {
                .continue_with_result => |val| {
                    if (!mmu.lazy.takeStarved()) {
                        tf.rax = val;
                        return 0;
                    }
                    user_exit_result = .no_memory;
                },
                .exit => |code| user_exit_result = .{ .exited = code },
                .aborted => user_exit_result = .aborted,
            }
            return 1;
        }
        if (tf.vector == cpu.VEC_PAGE_FAULT) switch (mmu.lazy.touch(cpu.readCr2())) {
            .mapped => return 0,
            .no_memory => {
                user_exit_result = .no_memory;
                return 1;
            },
            .present, .outside => {},
        };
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

pub const comm = @import("../../drivers/comm_channels.zig");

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

/// RAM as the kernel sees it (`mmu.RAM_BASE` + physical address).
pub fn ramStart() usize {
    return mmu.RAM_BASE + LOW_RAM_END;
}

/// From the start to the end of RAM, with the hole for PCI cards.
pub fn ramSize() usize {
    return ram_ranges[ram_ranges.len - 1].end - LOW_RAM_END;
}

pub fn ramInstalled() u64 {
    var sum: u64 = 0;
    for (ram_ranges) |r| sum += r.end - r.start;
    return sum;
}

pub fn ramPhysStart() u64 {
    return LOW_RAM_END;
}

/// The PVH block lies outside the managed RAM and is not needed after init.
pub fn dtbRange() hal.MemRange {
    return .{ .start = 0, .size = 0 };
}

pub fn kernelRange() hal.MemRange {
    const start = mmu.virtToPhys(@intFromPtr(&__kernel_start));
    return .{ .start = mmu.RAM_BASE + start, .size = kernel_end_phys - start };
}

pub fn reservedRanges() []const hal.PhysRange {
    var n: usize = 0;
    var end: usize = LOW_RAM_END;
    for (ram_ranges) |r| {
        if (r.start > end) {
            hole_buf[n] = .{ .start = mmu.RAM_BASE + end, .size = r.start - end };
            n += 1;
        }
        end = @max(end, r.end);
    }
    return hole_buf[0..n];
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

pub fn linkTransmitRoom() usize {
    return if (linkAvailable()) virtio_net.transmitRoom() else 0;
}

pub fn linkTryReceive(buf: []u8) ?usize {
    if (!linkAvailable()) return null;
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

/// From the entropy device and the CPU. Both are mixed, so one that is bad does no harm
/// beside the other.
pub fn hardwareRandom(out: *[32]u8) bool {
    const from_device = virtio_rng.take(out);
    if (!from_device) @memset(out, 0);
    var from_cpu: [4]u64 = undefined;
    if (!cpu.hardwareRandom(&from_cpu)) return from_device;
    for (out, std.mem.asBytes(&from_cpu)) |*o, c| o.* ^= c;
    return true;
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
        clear_user_fp();
    }
}

pub fn fpClear() void {
    clear_user_fp();
}

pub fn getKernelRsp0() usize {
    return cpu.getRsp0();
}

pub fn setKernelRsp0(val: usize) void {
    cpu.setRsp0(val);
}

/// Nothing to do: x86 keeps the instruction cache coherent, and `iretq` into
/// the program serializes.
pub fn fenceI() void {}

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
    syscall_handler = handler;
}

pub fn setUserTickHandler(handler: ?hal.UserTickHandler) void {
    user_tick_handler = handler;
}

pub fn enterUser(entry: usize, user_sp: usize) hal.UserExit {
    return runUser(entry, user_sp, cpu.SEL_UCODE, cpu.SEL_UDATA, 0);
}

/// Compatibility mode, with the segments that MON32 gives `.386` programs.
pub fn enterUser386(entry: usize, user_sp: usize) hal.UserExit {
    return runUser(entry, user_sp, cpu.SEL_UCODE32, cpu.SEL_UDATA32, cpu.SEL_UDATA32);
}

fn runUser(entry: usize, user_sp: usize, cs: u16, ss: u16, data_sel: u16) hal.UserExit {
    const prev_irq = disableInterrupts();
    defer restoreInterrupts(prev_irq);
    user_exit_result = .aborted;
    enter_user_asm(entry, user_sp, cpu.rsp0Ptr(), cs, ss, data_sel);
    return user_exit_result;
}
