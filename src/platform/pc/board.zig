//! PC platform wiring (x86-64): PVH boot, 8259 PIC, 8254 timer, COM1 and an
//! Ethernet card: virtio-net (`CKTVIO`, QEMU's `-machine pc` or `q35`) or one of
//! Intel's (`CKTE1K`), or one whose driver is in a file (`LODDRV`). A real PC starts from a stick (`stickboot.S`), and has the
//! console on its screen (`CONVGA`) and keyboard (`KBDPS2`) too. COM1 may be
//! missing then.
//!
//! When a UEFI has started it (`uefiboot.zig`), the old interrupt chips are left
//! alone. The CPU's own timer interrupts a thousand times a second, and each time
//! all devices are looked at.

const std = @import("std");
const build_options = @import("build_options");
const apic = @import("../../arch/x86_64/apic.zig");
const cpu = @import("../../arch/x86_64/cpu.zig");
const ctx_mod = @import("../../arch/x86_64/context.zig");
const mmu = @import("../../arch/x86_64/mmu.zig");
const pic = @import("../../arch/x86_64/pic.zig");
const port = @import("../../arch/x86_64/port.zig");
const user_mem = @import("../../arch/x86_64/user_mem.zig");
const dtb = @import("../../drivers/dtb.zig");
const uart = @import("../../drivers/uart16550.zig");
const virtio_net = @import("../../drivers/virtio_net.zig");
const intel_eth = @import("../../drivers/intel_eth.zig");
const net_port = @import("../../drivers/net_port.zig");
const driver_file = @import("../../drivers/driver_file.zig");
const usb_eth = @import("../../drivers/usb_eth.zig");
const vga = @import("../../drivers/vga_text.zig");
const conpic = @import("../../drivers/conpic.zig");
const kbd = @import("../../drivers/i8042.zig");
const virtio_blk = if (build_options.has_disk_virtio) @import("../../drivers/virtio_blk.zig") else struct {};
const virtio_pci = @import("../../drivers/virtio_pci.zig");
const uart_comm = @import("../../drivers/uart_comm.zig");
const pci_serial = @import("../../drivers/pci_serial.zig");
const xhci = @import("../../drivers/xhci.zig");
const ehci_off = @import("../../drivers/ehci_off.zig");
const usb = @import("../usb_system.zig");
const usb_port = @import("../../drivers/usb_port.zig");
const usb_bus = @import("../../drivers/usb_bus.zig");
const virtio_rng = @import("../../drivers/virtio_rng.zig");
const hal = @import("../../hal.zig");
const efi_info = @import("efi_info.zig");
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

pub const console_size = if (build_options.has_convga) .{ vga.COLS, vga.ROWS } else .{ 80, 24 };

const abi = net_port.abi;
/// The circuit's card has a driver with the interface of `driver_abi.zig`.
const has_net_port = build_options.has_ckte1k or build_options.has_loddrv;
/// The drivers of this kind that are linked in. Each is asked before those in files.
const linked_in = if (build_options.has_ckte1k) [_]*const abi.Info{&intel_eth.info} else [0]*const abi.Info{};
/// What is behind the network circuit, unless an adapter on USB is.
const nic = if (has_net_port) net_port else virtio_net;

const VGA_TEXT: usize = 0xB_8000;
const COM1: u16 = 0x3F8;
const COM1_IRQ: usize = 4;
const TIMER_IRQ: usize = 0;
const KEYBOARD_IRQ: usize = 1;
/// COM2 to COM4: comm channels 0 to 2, also when one is missing. Ports on PCI cards
/// come after them.
const isa_ports = [_]struct { base: u16, irq: u32 }{
    .{ .base = 0x2F8, .irq = 3 },
    .{ .base = 0x3E8, .irq = 4 },
    .{ .base = 0x2E8, .irq = 3 },
};
const TICK_HZ: u32 = 50;
/// How often the devices are looked at, when `polled`.
const POLL_HZ: u32 = 1000;
const LOW_RAM_END: usize = 0x10_0000; // memory below 1 MiB is not used

var ram_buf: [32]mmu.PhysRange = undefined;
/// RAM above 1 MiB, sorted. On a PC with more than about 3 GiB it has a hole.
var ram_ranges: []mmu.PhysRange = &.{};
var hole_buf: [ram_buf.len]hal.PhysRange = undefined;
/// Where the kernel's image and the page tables behind it end.
var kernel_end_phys: usize = 0;
var tick_counter: u64 = 0;
var initialized: bool = false;
/// Null: started by a BIOS, or by QEMU.
var efi: ?efi_info.EfiInfo = null;
/// From the loader (`hal.bootSector`), copied before its memory is used again.
var boot_sector: ?[512]u8 = null;
/// The devices don't interrupt, see above.
var polled = false;
var tick_tsc: u64 = 0;
/// When the next tick is due, by the time stamp counter.
var next_tick: u64 = 0;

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
    writePolled(msg);
    powerOff();
}

/// ACPI S5 through the PM1a control register, where QEMU's `pc` (0x604) and
/// `q35` (0x604 too, since 2.x) put it. A real PC has something else there, so
/// it only stops.
fn powerOff() noreturn {
    _ = cpu.disableInterrupts();
    if (cpu.isVirtual()) port.out16(0x604, 0x2000);
    cpu.haltForever();
}

fn pciSelect(bus: u8, devfn: u8, offset: u8) void {
    port.out32(0xCF8, 0x8000_0000 | @as(u32, bus) << 16 | @as(u32, devfn) << 8 | (offset & 0xFC));
}

fn pciReadOn(bus: u8, devfn: u8, offset: u8) u32 {
    pciSelect(bus, devfn, offset);
    return port.in32(0xCFC);
}

fn pciRead(devfn: u8, offset: u8) u32 {
    return pciReadOn(0, devfn, offset);
}

fn pciWriteOn(bus: u8, devfn: u8, offset: u8, val: u32) void {
    pciSelect(bus, devfn, offset);
    port.out32(0xCFC, val);
}

fn pciWrite(devfn: u8, offset: u8, val: u32) void {
    pciWriteOn(0, devfn, offset, val);
}

/// Calls `visit` for each PCI function of the machine.
fn eachPciDevice(visit: *const fn (bus: u8, devfn: u8, id: u32) void) void {
    for (0..256) |bus| for (0..32) |dev| {
        for (0..8) |func| {
            const devfn: u8 = @intCast(dev << 3 | func);
            const id = pciReadOn(@intCast(bus), devfn, 0);
            if (id & 0xFFFF == 0xFFFF) {
                if (func == 0) break;
                continue;
            }
            visit(@intCast(bus), devfn, id);
            // Has it more functions than this one?
            if (func == 0 and pciReadOn(@intCast(bus), devfn, 0x0C) & 0x80_0000 == 0) break;
        }
    };
}

/// PCI interrupt lines are shared and stay up until the device is served. The
/// firmware may have left one up that no driver here knows. A driver turns its
/// own device's interrupt on again.
fn silencePciDevice(bus: u8, devfn: u8, id: u32) void {
    if (id & 0xFFFF == 0x1AF4) return; // virtio: serves itself
    const command = pciReadOn(bus, devfn, 0x04) & 0xFFFF;
    pciWriteOn(bus, devfn, 0x04, command | 0x0400);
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

/// Laptops have no COM1. All bits read as 1 there, which looks like input that
/// never ends. The scratch register of a 16550 keeps what is written.
fn hasCom1() bool {
    for ([_]u8{ 0x5A, 0xA5 }) |val| {
        port.out8(COM1 + 7, val);
        if (port.in8(COM1 + 7) != val) return false;
    }
    return true;
}

/// Without waiting for an interrupt.
fn writePolled(bytes: []const u8) void {
    const prev = cpu.disableInterrupts();
    defer cpu.restoreInterrupts(prev);
    if (build_options.has_convga) {
        vga.screens.write(bytes);
        vga.show();
    }
    uart.write(bytes);
}

fn delayUs(us: u32) void {
    const e = efi orelse return pic.delayUs(us);
    const from = cpu.readTsc();
    const wait = e.tsc_hz / 1_000_000 * us + e.tsc_hz % 1_000_000 * us / 1_000_000;
    while (cpu.readTsc() -% from < wait) asm volatile ("pause");
}

/// Input that doesn't come through COM1: keys, and what the terminal answers a
/// program that asked for its state. Interrupts are off.
fn deviceTyped(bytes: []const u8) void {
    for (bytes) |b| _ = uart.receiveLocked(b);
    if (console_rx_handler) |h| h();
}

pub fn bootSector() ?*const [512]u8 {
    return if (boot_sector) |*sector| sector else null;
}

pub fn init(_: usize, start_info: usize) void {
    cpu.init();
    const has_com1 = hasCom1();
    if (has_com1) uart.init(COM1, .{ .read = uartRead, .write = uartWrite });
    mmu.initDevices();
    efi = pvh.efiInfo(start_info, mmu.KERNEL_OFFSET, mmu.BOOT_RAM);
    if (pvh.bootSector(start_info, mmu.KERNEL_OFFSET, mmu.BOOT_RAM)) |sector| boot_sector = sector.*;
    if (build_options.has_convga) {
        if (efi) |*e| initPicture(&e.picture) else vga.init(mmu.KERNEL_OFFSET + VGA_TEXT, .{ .in8 = readPort, .out8 = writePort }, deviceTyped);
    }

    ram_ranges = pvh.ramRanges(mmu.PhysRange, start_info, mmu.KERNEL_OFFSET, LOW_RAM_END, mmu.MAX_RAM, &ram_buf) catch |err|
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
    if (has_com1) {
        pic.enableIrq(COM1_IRQ);
        uart.enableRxInterrupt();
    }

    if (has_net_port) eachPciDevice(silencePciDevice);
    if (build_options.has_kbdps2) {
        if (kbd.init(.{ .in8 = readPort, .out8 = writePort, .delayUs = delayUs, .typed = deviceTyped })) {
            pic.enableIrq(KEYBOARD_IRQ);
        } else writePolled("No keyboard controller (8042) in this PC\r\n");
    }
    if (build_options.has_cktvio) initLink();
    if (build_options.has_ckte1k) initLinkedIn();
    if (build_options.has_disk_virtio) initDisks();
    if (build_options.has_rndmgr) initRandom();
    if (build_options.has_comuart) initSerialPorts();

    if (efi) |*e| startPolling(e.tsc_hz);
    if (!polled) {
        pic.startTimer(TICK_HZ);
        pic.enableIrq(TIMER_IRQ);
    }
    initialized = true;
    cpu.enableInterrupts();
}

fn initPicture(p: *const efi_info.Picture) void {
    const glyphs_len: usize = 256 * (p.glyph_width / 8) * p.glyph_height;
    const bytes = @as(u64, p.stride) * p.height * 4;
    if (p.address == 0 or bytes > 1 << 30 or glyphs_len > 65536 or p.glyphs > mmu.BOOT_RAM - glyphs_len) return;
    const at = mmu.mapPicture(p.address, @intCast(bytes)) orelse return;
    vga.initPicture(.{
        .pixels = @ptrFromInt(at),
        .width = p.width,
        .height = p.height,
        .stride = p.stride,
        .red_shift = if (p.red_shift == 0) 0 else 16,
        .glyphs = @as([*]const u8, @ptrFromInt(mmu.KERNEL_OFFSET + @as(usize, @intCast(p.glyphs))))[0..glyphs_len],
        .glyph_width = p.glyph_width,
        .glyph_height = p.glyph_height,
    }, deviceTyped);
}

fn startPolling(tsc_hz: u64) void {
    if (mmu.mapDevice(apic.IO_APIC, 0x20)) |base| apic.silenceLines(base);
    apic.start(@intCast(cpu.VEC_IRQ0 + TIMER_IRQ), @intCast(cpu.VEC_IRQ0 + 15), POLL_HZ, tsc_hz, mmu.mapDevice) catch |err| {
        var buf: [80]u8 = undefined;
        return writePolled(std.fmt.bufPrint(&buf, "The CPU's timer doesn't start ({s}), trying the old one\r\n", .{@errorName(err)}) catch "");
    };
    pic.mute();
    tick_tsc = tsc_hz / TICK_HZ;
    next_tick = cpu.readTsc() +% tick_tsc;
    polled = true;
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

fn readPort(number: u16) u8 {
    return port.in8(number);
}

fn writePort(number: u16, val: u8) void {
    port.out8(number, val);
}

// --- Drivers with the interface of `driver_abi.zig` ---

const driver_kernel: abi.Kernel = .{
    .message = driverMessage,
    .fatal = driverFatal,
    .delayUs = driverDelay,
    .disableInterrupts = driverIrqDisable,
    .restoreInterrupts = driverIrqRestore,
    .pciRead = driverPciRead,
    .pciWrite = driverPciWrite,
    .mapDevice = driverMapDevice,
    .virtToPhys = driverVirtToPhys,
    .usb = &usb_port.functions,
};

/// The driver that has the card, or that is being started.
var driver_name: [8]u8 = @splat(' ');
/// The drivers from files. They stay in memory when their device is pulled out.
var loaded: [8]?struct { name: [8]u8, memory: []const u8, entry: abi.Entry } = @splat(null);
/// Set while a process starts a driver: then long waits leave the CPU to others.
var driver_sleep: ?hal.DelayFn = null;
/// Where a driver's message goes while it starts. It is for who has asked for that.
var driver_told: [120]u8 = undefined;
var driver_told_len: ?usize = null;

fn driverMessage(text: [*]const u8, len: u32) callconv(.c) void {
    if (driver_told_len != null) {
        const n = @min(len, driver_told.len);
        @memcpy(driver_told[0..n], text[0..n]);
        driver_told_len = n;
        return;
    }
    writePolled(abi.textOf(&driver_name));
    writePolled(": ");
    writePolled(text[0..len]);
    writePolled("\r\n");
}

fn driverFatal(text: [*]const u8, len: u32) callconv(.c) noreturn {
    fail("driver {s}: {s}", .{ abi.textOf(&driver_name), text[0..@min(len, 100)] });
}

fn driverDelay(us: u32) callconv(.c) void {
    const us_per_tick = 1_000_000 / TICK_HZ;
    const sleep = driver_sleep orelse return delayUs(us);
    if (us < us_per_tick / 4) return delayUs(us);
    sleep(us / us_per_tick + 2); // the first tick can come at once
}

fn driverIrqDisable() callconv(.c) usize {
    return irqDisable();
}

fn driverIrqRestore(state: usize) callconv(.c) void {
    irqRestore(state);
}

fn driverPciRead(place: u32, offset: u32) callconv(.c) u32 {
    const irqs = irqDisable();
    defer irqRestore(irqs);
    return pciReadOn(@truncate(place >> 8), @truncate(place), @truncate(offset));
}

fn driverPciWrite(place: u32, offset: u32, val: u32) callconv(.c) void {
    const irqs = irqDisable();
    defer irqRestore(irqs);
    pciWriteOn(@truncate(place >> 8), @truncate(place), @truncate(offset), val);
}

fn driverMapDevice(phys: u64, len: u32) callconv(.c) usize {
    return mmu.mapDevice(phys, len) orelse 0;
}

fn driverVirtToPhys(addr: usize) callconv(.c) u64 {
    return virtToPhys(addr);
}

const NET_DEVICES = 8;
var net_devices: [NET_DEVICES + usb_bus.MAX_DEVICES]hal.DriverDevice = undefined;
/// The first ones, which don't change.
var pci_device_count: usize = 0;
var pci_searched = false;

fn noteEthernet(bus: u8, devfn: u8, id: u32) void {
    const class = pciReadOn(bus, devfn, 0x08) >> 8;
    if (class >> 8 != 0x0200 or pci_device_count == NET_DEVICES) return;
    net_devices[pci_device_count] = .{
        .bus = .pci,
        .ethernet = true,
        .place = @as(u32, bus) << 8 | devfn,
        .vendor = @truncate(id),
        .device = @truncate(id >> 16),
        .class = class,
    };
    pci_device_count += 1;
}

/// The Ethernet cards on the PCI bus, and all devices on USB that the kernel can't use,
/// when there is no card for the circuit yet.
pub fn driverDevices() []const hal.DriverDevice {
    if (!has_net_port or nic.isAvailable()) return &.{};
    if (build_options.has_cktusb and usb_eth.isAttached()) return &.{};
    if (!pci_searched) eachPciDevice(noteEthernet);
    pci_searched = true;
    var n = pci_device_count;
    if (build_options.has_loddrv) for (0..usb_bus.MAX_DEVICES) |i| {
        const d = usb_port.get(i) orelse continue;
        net_devices[n] = .{
            .bus = .usb,
            .ethernet = usb_eth.isEthernetMaker(d.vendor, d.product),
            .place = d.place,
            .vendor = d.vendor,
            .device = d.product,
            .class = d.class,
        };
        n += 1;
    };
    return net_devices[0..n];
}

pub fn driverIsRunning() bool {
    return nic.isAvailable();
}

/// Returns the driver's answer, 0 when it has taken the device. For one on USB, this is in
/// the process of the bus.
fn startDriver(name: *const [8]u8, entry: abi.Entry, dev: *const hal.DriverDevice) i32 {
    driver_name = name.*;
    var packet: abi.Start = .{
        .place = dev.place,
        .vendor = dev.vendor,
        .device = dev.device,
        .class = dev.class,
        .kernel = &driver_kernel,
    };
    const on_usb = build_options.has_loddrv and dev.bus == .usb;
    if (on_usb and !usb_port.offer(dev.place)) return abi.ERR_DEVICE;
    const answer = net_port.start(entry, &packet, on_usb);
    if (answer != 0) {
        if (on_usb) usb_port.takeBack();
        return answer;
    }
    net_model = packet.model;
    if (on_usb) usb_port.enable();
    if (net_port.irq() != 0) pic.enableIrq(net_port.irq());
    net_port.enable();
    return 0;
}

var net_model: [28]u8 = @splat(0);

fn describeCard(buf: []u8) []const u8 {
    const m = net_port.macAddress();
    var irq: [12]u8 = undefined;
    const how = if (net_port.onUsb()) "on USB" else std.fmt.bufPrint(&irq, "IRQ {d}", .{net_port.irq()}) catch "";
    const link = if (net_port.linkUp()) "link up" else "no link yet";
    return std.fmt.bufPrint(buf, "{s}, address {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}, {s}, {s}", .{
        abi.textOf(&net_model), m[0], m[1], m[2], m[3], m[4], m[5], how, link,
    }) catch "";
}

fn initLinkedIn() void {
    for (driverDevices()) |*dev| for (linked_in) |info| {
        if (startDriver(&info.name, info.entry, dev) != 0) continue;
        var buf: [120]u8 = undefined;
        writePolled("Ethernet: ");
        writePolled(describeCard(&buf));
        return writePolled("\r\n");
    };
    writePolled("No Ethernet chip that CKTE1K knows\r\n");
    for (net_devices[0..pci_device_count]) |dev| {
        var buf: [80]u8 = undefined;
        writePolled(std.fmt.bufPrint(&buf, "  this PC has {x:0>4}:{x:0>4}\r\n", .{ dev.vendor, dev.device }) catch "");
    }
    if (build_options.has_cktusb) writePolled("A USB Ethernet adapter will do\r\n");
}

const DriverStart = struct { name: [8]u8, entry: abi.Entry, dev: *const hal.DriverDevice, answer: i32 };
var usb_start: DriverStart = undefined;

/// Starts a driver from a file. `number` is its place in `loaded`.
fn startLoaded(number: u8, dev: *const hal.DriverDevice, sleep: hal.DelayFn) hal.DriverLoad {
    const d = loaded[number].?;
    driver_sleep = sleep;
    driver_told_len = 0;
    const answer = if (dev.bus == .usb) blk: {
        usb_start = .{ .name = d.name, .entry = d.entry, .dev = dev, .answer = abi.ERR_DEVICE };
        const S = struct {
            fn start() void {
                usb_start.answer = startDriver(&usb_start.name, usb_start.entry, usb_start.dev);
            }
        };
        _ = usb_port.run(S.start, sleep);
        break :blk usb_start.answer;
    } else startDriver(&d.name, d.entry, dev);
    const told = driver_told[0..driver_told_len.?];
    driver_told_len = null;
    driver_sleep = null;
    if (answer == 0) return .{ .started = .{ .text = describeCard(&driver_told), .number = number } };
    if (answer == abi.ERR_REFUSED) return .refused;
    return .{ .failed = if (told.len > 0) told else "the device doesn't start" };
}

pub fn driverAgain(number: u8, dev: *const hal.DriverDevice, sleep: hal.DelayFn) hal.DriverLoad {
    return startLoaded(number, dev, sleep);
}

/// Starts the driver in `file` for a device. What it answers is good until the next call.
pub fn driverLoad(file: []const u8, dev: *const hal.DriverDevice, sleep: hal.DelayFn) hal.DriverLoad {
    const h = driver_file.check(file) catch |err| return .{ .failed = driver_file.describe(err) };
    driver_file.checkInterface(h.kind, h.major, h.minor) catch |err| return .{ .failed = driver_file.describe(err) };
    const number: u8 = for (loaded, 0..) |d, i| {
        if (d == null) break @intCast(i);
    } else return .{ .failed = "too many drivers are in memory" };

    const pages = std.mem.alignForward(usize, h.memory_size, mmu.PAGE_SIZE) / mmu.PAGE_SIZE;
    const got = page_alloc.?(pages) orelse return .{ .failed = "not enough memory" };
    // Only there can the CPU execute it, see mmu.zig.
    const phys = mmu.virtToPhys(@intFromPtr(got));
    if (phys + h.memory_size > mmu.BOOT_RAM) {
        page_free.?(got, pages);
        return .{ .failed = "no memory below 1 GB" };
    }
    const memory = @as([*]align(4096) u8, @ptrFromInt(mmu.KERNEL_OFFSET + phys))[0..h.memory_size];
    const entry = driver_file.place(file, &h, memory);
    loaded[number] = .{ .name = h.name, .memory = memory, .entry = @ptrFromInt(entry) };
    const res = startLoaded(number, dev, sleep);
    if (res != .started) {
        loaded[number] = null;
        page_free.?(got, pages);
    }
    return res;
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

/// The USB 3 controllers on the PCI bus, and their interrupt lines.
var usb_pci: [xhci.MAX_UNITS]struct { bus: u8, devfn: u8, id: u32, irq: u8 } = undefined;
var usb_count: usize = 0;

fn isUsbIrq(irq: usize) bool {
    if (!build_options.has_usbmgr) return false;
    for (usb_pci[0..usb_count]) |u| if (u.irq == irq) return true;
    return false;
}

const PciPlace = struct { bus: u8, devfn: u8 };
/// Intel's USB 2 controllers.
var ehci: [2]PciPlace = undefined;
var ehci_count: usize = 0;
/// The one that `ehciRead` and `ehciWrite` are for.
var ehci_now: PciPlace = undefined;

const CLASS_XHCI = 0x0C0330;
const CLASS_EHCI = 0x0C0320;
const INTEL = 0x8086;

fn findUsb(bus: u8, devfn: u8, id: u32) void {
    const class = pciReadOn(bus, devfn, 0x08) >> 8;
    if (class == CLASS_XHCI and usb_count < usb_pci.len) {
        const line: u8 = @truncate(pciReadOn(bus, devfn, 0x3C));
        usb_pci[usb_count] = .{ .bus = bus, .devfn = devfn, .id = id, .irq = if (line >= 3 and line <= 15) line else 0 };
        usb_count += 1;
    }
    if (class == CLASS_EHCI and id & 0xFFFF == INTEL and ehci_count < ehci.len) {
        ehci[ehci_count] = .{ .bus = bus, .devfn = devfn };
        ehci_count += 1;
    }
}

/// Intel's chipsets with both kinds of controllers have their USB 3 plugs on the
/// USB 2 one at first. The masks say which ports can be moved (Linux does the same).
/// The BIOS has to let go of the USB 2 one first: it may still work with a stick
/// there, unseen, and would wait for it for ever.
fn takeUsbPorts(unit: usize, delay: hal.DelayFn) void {
    const at = usb_pci[unit];
    if (at.id & 0xFFFF != INTEL or ehci_count == 0) return;
    for (ehci[0..ehci_count]) |place| {
        if (pciReadOn(place.bus, place.devfn, 0x04) & 2 == 0) continue; // off
        const bar = pciReadOn(place.bus, place.devfn, 0x10) & 0xFFFF_FFF0;
        const regs = (if (bar == 0) null else mmu.mapDevice(bar, 0x400)) orelse continue;
        usbStep("a USB 2 controller");
        ehci_now = place;
        ehci_off.stop(regs, .{ .read = ehciRead, .write = ehciWrite, .delay = delay });
    }
    usbStep("the plugs");
    pciWriteOn(at.bus, at.devfn, 0xD8, pciReadOn(at.bus, at.devfn, 0xDC));
    pciWriteOn(at.bus, at.devfn, 0xD0, pciReadOn(at.bus, at.devfn, 0xD4));
}

fn ehciRead(offset: u8) u32 {
    return pciReadOn(ehci_now.bus, ehci_now.devfn, offset);
}

fn ehciWrite(offset: u8, val: u32) void {
    pciWriteOn(ehci_now.bus, ehci_now.devfn, offset, val);
}

/// With -Dtrace_usb=true.
fn usbStep(what: []const u8) void {
    if (!build_options.trace_usb) return;
    writePolled("USB: ");
    writePolled(what);
    writePolled("\r\n");
}

/// Ticks, and the interrupts of the USB and of the network line, in hexadecimal
/// in the top right corner of the screen: what stands still is what has stopped.
fn showHeartbeat() void {
    var buf: [40]u8 = undefined;
    const usb_irq = if (usb_count > 0) usb_pci[0].irq else 0;
    const usb_n = irq_total[usb_irq];
    const net_n = irq_total[nic.irq() & 15];
    const text = std.fmt.bufPrint(&buf, " {x:0>4} {d}:{x:0>6} {d}:{x:0>6}", .{ @as(u16, @truncate(tick_counter)), usb_irq, usb_n & 0xFFFFFF, nic.irq(), net_n & 0xFFFFFF }) catch return;
    vga.corner(text);
}

/// Interrupts of each line for which no driver had anything to do, since the last
/// tick. And all of them, since the start.
var irq_count: [16]u16 = @splat(0);
var irq_total: [16]u32 = @splat(0);
/// More than this in a tick, 50,000 a second, and nothing else would run.
const IRQ_LIMIT = 1000;

/// PCI lines are shared. If a device that no driver here serves holds one up, it
/// is switched off: the timer looks at the network card and at USB as well. Those
/// that a driver has served don't count: a tick can be late, in QEMU on a busy
/// computer, and then many of them come between two.
fn guardLine(irq: usize) void {
    irq_count[irq] += 1;
    if (irq_count[irq] < IRQ_LIMIT) return;
    pic.disableIrq(@intCast(irq));
    irq_count[irq] = 0;
    var buf: [80]u8 = undefined;
    writePolled(std.fmt.bufPrint(&buf, "\r\nIRQ {d} never stops, so it is off\r\n", .{irq}) catch "");
}

fn enableUsbInterrupt(unit: usize, on: bool) void {
    const at = usb_pci[unit];
    const command = pciReadOn(at.bus, at.devfn, 0x04) & 0xFFFF;
    pciWriteOn(at.bus, at.devfn, 0x04, if (on and !polled) command & ~@as(u32, 0x0400) else command | 0x0400);
    if (on and at.irq != 0) pic.enableIrq(at.irq);
}

fn wakeDisk() void {
    if (disk_handler) |h| h();
}

fn wakeComm() void {
    if (comm_handler) |h| h();
}

/// How the BIOS has left the controller, for `trace_usb`: who owns it, if it runs,
/// Intel's plugs that are moved to it (D0, D8), and the state of each plug.
fn showUsbState(unit: usize, regs: usize) void {
    const at = usb_pci[unit];
    var buf: [200]u8 = undefined;
    const caps = mmio32(regs + 0x10) >> 16;
    var ext: usize = @as(usize, caps) * 4;
    for (0..64) |_| {
        if (ext == 0) break;
        const cap = mmio32(regs + ext);
        if (cap & 0xFF == 1) {
            usbStep(std.fmt.bufPrint(&buf, "legacy {x:0>8} {x:0>8}", .{ cap, mmio32(regs + ext + 4) }) catch "");
            break;
        }
        if (cap >> 8 & 0xFF == 0) break;
        ext += (cap >> 8 & 0xFF) * 4;
    }
    const op = regs + (mmio32(regs) & 0xFF);
    usbStep(std.fmt.bufPrint(&buf, "command {x:0>8} status {x:0>8} pci {x:0>8} D0 {x:0>8} D8 {x:0>8}", .{
        mmio32(op), mmio32(op + 4), pciReadOn(at.bus, at.devfn, 0x04), pciReadOn(at.bus, at.devfn, 0xD0), pciReadOn(at.bus, at.devfn, 0xD8),
    }) catch "");
    var w: std.Io.Writer = .fixed(&buf);
    w.writeAll("plugs") catch {};
    for (0..@min(mmio32(regs + 4) >> 24, 20)) |p| w.print(" {x}", .{mmio32(op + 0x400 + p * 0x10)}) catch {};
    usbStep(w.buffered());
}

fn mmio32(addr: usize) u32 {
    return @as(*volatile u32, @ptrFromInt(addr)).*;
}

/// Kernel address of its registers.
fn usbRegisters(unit: usize) ?usize {
    const at = usb_pci[unit];
    // Memory and bus master on.
    pciWriteOn(at.bus, at.devfn, 0x04, (pciReadOn(at.bus, at.devfn, 0x04) & 0xFFFF) | 0x0406);
    const bar = pciReadOn(at.bus, at.devfn, 0x10);
    var addr: u64 = bar & 0xFFFF_FFF0;
    if (bar & 6 == 4) addr |= @as(u64, pciReadOn(at.bus, at.devfn, 0x14)) << 32;
    if (build_options.trace_usb) {
        var buf: [80]u8 = undefined;
        usbStep(std.fmt.bufPrint(&buf, "controller {x:0>8} at {x}, line {d}, {d} USB 2 controllers", .{ at.id, addr, at.irq, ehci_count }) catch "");
    }
    const regs = (if (addr == 0) null else mmu.mapDevice(addr, 0x1_0000)) orelse return null;
    if (build_options.trace_usb) showUsbState(unit, regs);
    return regs;
}

fn wakeLink() void {
    if (link_handler) |h| h();
}

var ethernet_told = false;

/// The first time only: later it would be in the middle of somebody's work.
fn foundEthernet(vendor: u16, product: u16, mac: ?[6]u8) void {
    if (ethernet_told or !onUsb()) return;
    // There may be a file for it. If not, that is told later.
    if (build_options.has_loddrv and mac == null) return;
    var buf: [120]u8 = undefined;
    writePolled(if (mac) |m| std.fmt.bufPrint(&buf, "USB Ethernet: {x:0>4}:{x:0>4}, address {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\r\n", .{
        vendor, product, m[0], m[1], m[2], m[3], m[4], m[5],
    }) catch "" else std.fmt.bufPrint(&buf, "The USB Ethernet adapter {x:0>4}:{x:0>4} has no CDC-ECM, so CKTUSB can't use it\r\n", .{ vendor, product }) catch "");
    ethernet_told = mac != null;
}

fn usbDone(packet: *abi.Done) void {
    if (net_port.done(packet)) wakeLink();
}

fn usbProcess(delay: hal.DelayFn) void {
    eachPciDevice(findUsb);
    if (usb_count == 0) return writePolled("No USB 3 controller in this PC\r\n");
    var regs: [xhci.MAX_UNITS]usize = undefined;
    var n: usize = 0;
    for (0..usb_count) |i| {
        regs[n] = usbRegisters(i) orelse {
            writePolled("A USB controller has no address\r\n");
            continue;
        };
        usb_pci[n] = usb_pci[i];
        n += 1;
    }
    usb_count = n;
    const ops: usb.Ops = .{
        .irq = .{ .disable = irqDisable, .restore = irqRestore },
        .typed = deviceTyped,
        .wakeDisk = wakeDisk,
        .wakeComm = wakeComm,
        .wakeLink = wakeLink,
        .foundEthernet = foundEthernet,
        .port = .{
            .irq = .{ .disable = irqDisable, .restore = irqRestore },
            .done = usbDone,
            .gone = net_port.gone,
            .look = net_port.look,
        },
    };
    xhci.init(regs[0..n], .{ .irq = ops.irq, .virtToPhys = virtToPhys, .takePorts = takeUsbPorts, .step = usbStep, .enableInterrupt = enableUsbInterrupt });
    usb.run(&xhci.host, ops, delay);
}

pub const driver_process: ?hal.DriverProcess = if (build_options.has_usbmgr) usbProcess else null;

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

/// Fifty times a second.
fn tick() void {
    const tc: *volatile u64 = &tick_counter;
    tc.* = tc.* + 1;
    irq_count = @splat(0);
    if (build_options.trace_usb and build_options.has_convga) showHeartbeat();
    if (build_options.has_convga) vga.show();
    // Also here, for a PC whose firmware gave the card no interrupt.
    if (has_net_port and nic.handleInterrupt()) {
        if (link_handler) |h| h();
    }
    if (build_options.has_usbmgr) {
        _ = xhci.handleInterrupt();
        usb.tick();
    }
    if (build_options.has_comuart) {
        if (uart_comm.tick()) if (comm_handler) |h| h();
        // Another port on the line can have hidden a request of the console.
        if (uart_comm.usesIrq(COM1_IRQ)) _ = serveConsole();
    }
    if (timer_handler) |h| h();
}

/// Serves the devices on a line. Tells whether a process has been woken.
fn serveLine(irq: usize) bool {
    var woke = false;
    if (irq == COM1_IRQ) woke = serveConsole();
    if (build_options.has_comuart and uart_comm.handleInterrupt(@intCast(irq))) {
        if (comm_handler) |h| {
            h();
            woke = true;
        }
    }
    if (build_options.has_kbdps2 and irq == KEYBOARD_IRQ and kbd.handleInterrupt()) woke = true;
    if (has_net_port and irq != 0 and irq == nic.irq() and nic.handleInterrupt()) {
        if (link_handler) |h| {
            h();
            woke = true;
        }
    }
    if (build_options.has_usbmgr and isUsbIrq(irq) and xhci.handleInterrupt()) woke = true;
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
    return woke;
}

/// The program goes on, or another process runs first. Non-zero ends the program.
fn leaveToUser() usize {
    const uh = user_tick_handler orelse return 0;
    cpu.enableInterrupts();
    const keep_going = uh();
    _ = cpu.disableInterrupts();
    if (keep_going) return 0;
    user_exit_result = .aborted;
    return 1;
}

/// The CPU's timer, POLL_HZ times a second.
fn poll(from_user: bool) usize {
    apic.endOfInterrupt();
    var woke = false;
    for (0..16) |irq| woke = serveLine(irq) or woke;
    // These may have no line that the kernel knows.
    if (build_options.has_usbmgr and xhci.handleInterrupt()) woke = true;
    if (has_net_port and nic.irq() == 0 and nic.handleInterrupt()) {
        if (link_handler) |h| {
            h();
            woke = true;
        }
    }
    if (build_options.has_conpic) vga.showPictures();
    const now = cpu.readTsc();
    // After a second without interrupts, time has stood still.
    if (now -% next_tick < 1 << 63 and now -% next_tick > tick_tsc * TICK_HZ) next_tick = now;
    while (now -% next_tick < 1 << 63) {
        next_tick +%= tick_tsc;
        tick();
        woke = true;
    }
    return if (from_user and woke) leaveToUser() else 0;
}

fn handleIrq(irq: usize, from_user: bool) usize {
    if (polled) return if (irq == TIMER_IRQ) poll(from_user) else 0;
    if (pic.isSpurious(irq)) return 0;

    if (irq == TIMER_IRQ) {
        pic.endOfInterrupt(irq);
        tick();
        return if (from_user) leaveToUser() else 0;
    }

    irq_total[irq] +%= 1;
    const woke = serveLine(irq);
    if (!woke and ((has_net_port and irq == nic.irq()) or (build_options.has_usbmgr and isUsbIrq(irq)))) guardLine(irq);
    pic.endOfInterrupt(irq);
    return if (from_user and woke) leaveToUser() else 0;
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

    if (tf.vector == cpu.VEC_STRAY) {
        apic.endOfInterrupt();
        return 0;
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
    for (&loaded) |*l| if (l.*) |*d| {
        const at = @intFromPtr(d.memory.ptr);
        if (tf.rip < at or tf.rip >= at + d.memory.len) continue;
        writePolled(std.fmt.bufPrint(&buf, "\r\nIn the driver {s}, at 0x{x}:", .{ abi.textOf(&d.name), tf.rip - at }) catch "");
    };
    const msg = std.fmt.bufPrint(
        &buf,
        "\r\n[TRAP] unhandled exception vector={d} err=0x{x} rip=0x{x} cr2=0x{x}\r\n",
        .{ tf.vector, tf.err, tf.rip, cpu.readCr2() },
    ) catch "\r\n[TRAP] unhandled exception\r\n";
    writePolled(msg);
    powerOff();
}

comptime {
    _ = &trapDispatch;
}

pub const comm = @import("../../drivers/comm_channels.zig");

pub fn consoleWrite(bytes: []const u8) void {
    const waiter = if (initialized and cpu.interruptsEnabled()) tx_wait_handler else null;
    const wait_fn = waiter orelse {
        writePolled(bytes);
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

pub fn consoleQuiet() bool {
    return uart.isQuiet();
}

pub fn setAttentionChar(ch: ?u8) void {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    uart.setAttentionCharLocked(ch);
}

pub fn setSessionKeyHandler(handler: *const fn (number: u8) void) void {
    @import("../../drivers/hid_keys.zig").sessionKey = handler;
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
    if (!serialTryWrite(ch)) return false;
    if (build_options.has_convga) vga.screens.write(&.{ch});
    return true;
}

pub const has_screens = build_options.has_convga;
pub const screens = vga.screens;

/// Without the screen.
pub fn consoleTryWriteSerial(ch: u8) bool {
    const prev = disableInterrupts();
    defer restoreInterrupts(prev);
    return serialTryWrite(ch);
}

/// A picture that the screen shows would keep COM1 busy for minutes.
var serial_filter: conpic.Filter = .{};

fn serialTryWrite(ch: u8) bool {
    if (build_options.has_conpic and vga.showsPictures()) return serial_filter.write(ch, uart.tryWriteByteLocked);
    return uart.tryWriteByteLocked(ch);
}

pub fn setPictureMemory(alloc: hal.PageAllocFn, free: hal.PageFreeFn, pages: usize) void {
    vga.setPictureMemory(alloc, free, pages);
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

/// The circuit is an adapter on USB: the PC has no card that `nic` drives. It may
/// be plugged in later.
fn onUsb() bool {
    return build_options.has_cktusb and (!has_net_port or !nic.isAvailable());
}

pub fn linkAvailable() bool {
    // With LODDRV, the card's driver comes later.
    return build_options.has_circuit and (build_options.has_loddrv or onUsb() or nic.isAvailable());
}

pub fn linkMac() [6]u8 {
    if (!linkAvailable()) return @splat(0);
    return if (onUsb()) usb_eth.macAddress() else nic.macAddress();
}

pub fn linkCable() ?bool {
    if (onUsb()) return usb_eth.linkUp();
    return if (has_net_port and nic.isAvailable()) nic.linkUp() else null;
}

pub fn linkSend(frame: []const u8) bool {
    if (!linkAvailable()) return false;
    return if (onUsb()) usb_eth.sendFrame(frame) else nic.sendFrame(frame);
}

pub fn linkTransmitRoom() usize {
    if (!linkAvailable()) return 0;
    return if (onUsb()) usb_eth.transmitRoom() else nic.transmitRoom();
}

pub fn linkTryReceive(buf: []u8) ?usize {
    if (!linkAvailable()) return null;
    return if (onUsb()) usb_eth.tryReceiveFrame(buf) else nic.tryReceiveFrame(buf);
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
    if (build_options.has_dskusb) return usb.setDiskWaitHandler(handler);
    if (!build_options.has_disk_virtio) return;
    virtio_blk.setWaitHandler(handler);
}

pub fn diskCount() usize {
    if (build_options.has_dskusb) return usb.diskCount();
    if (!build_options.has_disk_virtio) return 0;
    return virtio_blk.deviceCount();
}

pub fn diskInfo(idx: usize) ?hal.DiskInfo {
    if (build_options.has_dskusb) return usb.diskInfo(idx);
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

pub fn diskIsStarting(idx: usize) bool {
    return build_options.has_dskusb and usb.diskIsStarting(idx);
}

pub fn diskIsComplete(idx: usize) bool {
    if (build_options.has_dskusb) return usb.diskIsComplete(idx);
    if (!build_options.has_disk_virtio) return true;
    return virtio_blk.isComplete(idx);
}

pub fn diskReadSectors(idx: usize, lba: u64, count: usize, buf: []u8) hal.DiskError!void {
    if (build_options.has_dskusb) return usb.diskReadSectors(idx, lba, count, buf);
    if (!build_options.has_disk_virtio) return error.InvalidDevice;
    virtio_blk.readSectors(idx, lba, count, buf) catch |err| return mapDiskError(err);
}

pub fn diskWriteSectors(idx: usize, lba: u64, count: usize, buf: []const u8) hal.DiskError!void {
    if (build_options.has_dskusb) return usb.diskWriteSectors(idx, lba, count, buf);
    if (!build_options.has_disk_virtio) return error.InvalidDevice;
    virtio_blk.writeSectors(idx, lba, count, buf) catch |err| return mapDiskError(err);
}

pub fn diskFlush(idx: usize) hal.DiskError!void {
    if (build_options.has_dskusb) return usb.diskFlush(idx);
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
    if (has_net_port) nic.stop();
    uart.flushPolled();
    if (!cpu.isVirtual()) writePolled("\r\nThe computer can be switched off now.\r\n");
    powerOff();
}

pub fn panicHalt(msg: []const u8, ret_addr: ?usize) noreturn {
    _ = disableInterrupts();
    writePolled("\r\n*** KERNEL PANIC ***\r\n");
    writePolled(msg);
    if (ret_addr) |ra| {
        var buf: [48]u8 = undefined;
        writePolled(std.fmt.bufPrint(&buf, " (ra=0x{x})", .{ra}) catch "");
    }
    writePolled("\r\n");
    powerOff();
}

var page_alloc: ?hal.PageAllocFn = null;
var page_free: ?hal.PageFreeFn = null;

pub fn mmuSetPageAllocator(alloc: hal.PageAllocFn, free: hal.PageFreeFn) void {
    mmu.setPageAllocator(alloc, free);
    page_alloc = alloc;
    page_free = free;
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
