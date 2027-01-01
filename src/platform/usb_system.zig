//! What a board needs around the USB bus (`USBMGR`): the class drivers of the
//! `.GEN` file, and USB sticks as the disks of the kernel. The board brings the
//! host controller, and runs `run` in its driver process.

const build_options = @import("build_options");
const hal = @import("../hal.zig");
const usb_bus = @import("../drivers/usb_bus.zig");
const usb_kbd = @import("../drivers/usb_kbd.zig");
const usb_msc = @import("../drivers/usb_msc.zig");
const usb_serial = @import("../drivers/usb_serial.zig");
const usb_eth = @import("../drivers/usb_eth.zig");
const usb_port = @import("../drivers/usb_port.zig");

const has_cktusb = build_options.has_cktusb;

pub const Ops = struct {
    irq: usb_bus.IrqOps,
    /// Characters from a keyboard. Interrupts are off for all of these.
    typed: *const fn (bytes: []const u8) void,
    wakeDisk: *const fn () void,
    wakeComm: *const fn () void,
    /// A frame has come.
    wakeLink: *const fn () void = nothing,
    /// An Ethernet adapter has been plugged in. Without an address: it is of no use.
    foundEthernet: *const fn (vendor: u16, product: u16, mac: ?[6]u8) void = nothingFound,
    /// With LODDRV, for a driver from a file.
    port: ?usb_port.Ops = null,
};

fn nothing() void {}
fn nothingFound(_: u16, _: u16, _: ?[6]u8) void {}

const none = [_]*const usb_bus.Driver{};
const drivers = (if (build_options.has_kbdusb) [_]*const usb_bus.Driver{&usb_kbd.driver} else none) ++
    (if (build_options.has_dskusb) [_]*const usb_bus.Driver{&usb_msc.driver} else none) ++
    // Before the serial adapters: the maker's configuration can look like one.
    (if (has_cktusb) [_]*const usb_bus.Driver{&usb_eth.driver} else none) ++
    (if (build_options.has_comusb) [_]*const usb_bus.Driver{&usb_serial.driver} else none) ++
    (if (build_options.has_loddrv) [_]*const usb_bus.Driver{&usb_port.driver} else none);

/// Never returns. The controller has been initialised.
pub fn run(host: *const usb_bus.Host, ops: Ops, delay: hal.DelayFn) void {
    if (build_options.has_kbdusb) usb_kbd.init(.{ .irq = ops.irq, .typed = ops.typed });
    if (build_options.has_dskusb) usb_msc.init(.{ .irq = ops.irq, .wake = ops.wakeDisk });
    if (build_options.has_comusb) usb_serial.init(.{ .irq = ops.irq, .wake = ops.wakeComm });
    if (has_cktusb) usb_eth.init(.{ .irq = ops.irq, .wake = ops.wakeLink, .found = ops.foundEthernet });
    if (build_options.has_loddrv) usb_port.init(ops.port.?);
    const state = ops.irq.disable();
    usb_bus.init(host, &drivers, delay);
    ops.irq.restore(state);
    usb_bus.run();
}

pub const tick = usb_bus.tick;

pub fn setDiskWaitHandler(handler: ?hal.DiskWaitHandler) void {
    usb_msc.setWaitHandler(handler);
}

pub fn diskCount() usize {
    return usb_msc.UNITS;
}

pub fn diskInfo(idx: usize) ?hal.DiskInfo {
    const i = usb_msc.info(idx) orelse return null;
    var out: hal.DiskInfo = .{
        .sector_count = i.sector_count,
        .sector_size = usb_msc.SECTOR,
        .read_only = i.read_only,
        .flush_supported = true,
        .media = i.media,
        .name_len = 4,
    };
    out.name[0..4].* = "usb0".*;
    out.name[3] += @intCast(idx);
    return out;
}

pub fn diskIsStarting(idx: usize) bool {
    return usb_bus.isSearching() or usb_msc.isStarting(idx);
}

pub fn diskIsComplete(idx: usize) bool {
    return usb_msc.isComplete(idx);
}

pub fn diskReadSectors(idx: usize, lba: u64, count: usize, buf: []u8) hal.DiskError!void {
    return usb_msc.readSectors(idx, lba, count, buf);
}

pub fn diskWriteSectors(idx: usize, lba: u64, count: usize, buf: []const u8) hal.DiskError!void {
    return usb_msc.writeSectors(idx, lba, count, buf);
}

pub fn diskFlush(idx: usize) hal.DiskError!void {
    return usb_msc.flush(idx);
}
