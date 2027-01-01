//! The interface between the kernel and its drivers: docs/TURBODOS_ZIG_DRIVERS.md.
//!
//! A driver in a file is built by itself and has to work with every later kernel. So
//! only integers of a fixed size, addresses and the structures below cross from one
//! side to the other, all laid out as in C. **What is in version 1.0 never changes**:
//! no field moves, no number gets another meaning. New things are added at the end of a
//! structure, or get a new number, and the minor version goes up. Each structure that can
//! grow begins with its size, so the other side can tell what is there.
//!
//! As the drivers of TurboDOS (8086 Implementor's Guide, chapter 5), a driver has one
//! entry point, which gets the number of an operation and a packet.

const std = @import("std");
const builtin = @import("builtin");

/// For network cards. Each kind of driver has its own version.
///
/// - 1.0: cards on the PCI bus.
/// - 1.1: and adapters on USB (`Id.USB_DEVICE`, `OP_LOOK`, `OP_DONE`, `OP_GONE`,
///   `Kernel.usb`).
pub const NETWORK_MAJOR: u8 = 1;
pub const NETWORK_MINOR: u8 = 1;

pub const KIND_NETWORK: u16 = 1;

/// What a driver can handle.
pub const Id = extern struct {
    kind: u16,
    /// Vendor, or the class: 0x0200 is Ethernet.
    first: u16,
    /// Device (on USB: product). 0 for a class.
    second: u16 = 0,
    reserved: u16 = 0,

    pub const PCI_DEVICE: u16 = 1;
    /// Class and subclass. A driver with the device's own numbers goes first.
    pub const PCI_CLASS: u16 = 2;
    /// Since 1.1.
    pub const USB_DEVICE: u16 = 3;

    pub fn pci(vendor: u16, device: u16) Id {
        return .{ .kind = PCI_DEVICE, .first = vendor, .second = device };
    }

    pub fn usb(vendor: u16, product: u16) Id {
        return .{ .kind = USB_DEVICE, .first = vendor, .second = product };
    }
};

/// What a driver says about itself. In its file, the header is made from this.
pub const Info = extern struct {
    size: u32 = @sizeOf(Info),
    kind: u16,
    /// The oldest interface with all that the driver uses.
    major: u8,
    minor: u8,
    /// Upper case, with spaces at the end.
    name: [8]u8,
    /// Of the driver: any text, with zeros at the end.
    version: [8]u8,
    entry: Entry,
    ids: [*]const Id,
    id_count: u32,
};

/// `device` is what `Start` has answered, and the packet depends on the operation. The
/// result is an answer of 0 or more, or one of the errors below.
pub const Entry = *const fn (op: u32, device: usize, packet: ?*anyopaque) callconv(.c) i32;

/// "Here is a device, take it or refuse it", with a `Start` packet. May wait. The
/// device's interrupt stays off.
pub const OP_START: u32 = 0;
/// Makes the device quiet, before the system stops. May wait. Not for a device on USB:
/// its bus stops.
pub const OP_STOP: u32 = 1;
/// The kernel is ready: the device's interrupt can go on.
pub const OP_ENABLE: u32 = 2;
/// Looks at the device, at its interrupt and 50 times a second or more besides. The
/// line can be that of another device. Interrupts are off. The answer: `EVENT_RECEIVED`.
/// Not for a device on USB.
pub const OP_INTERRUPT: u32 = 3;
/// For a device on USB, about 10 times a second: the time for `Usb.control` and
/// `Usb.clearPipe`. May wait.
pub const OP_LOOK: u32 = 4;
/// A transfer on a pipe has ended, with a `Done` packet. Interrupts are off. The answer
/// is that of `OP_INTERRUPT`.
pub const OP_DONE: u32 = 5;
/// The device has been pulled out. The kernel has closed its pipes, and doesn't use
/// `handle` any more. Later there can be an `OP_START` for another device. Interrupts are
/// off.
pub const OP_GONE: u32 = 6;
/// Starts sending a `Frame`. The answer: 1, or 0 when there is no room.
pub const OP_SEND: u32 = 16;
/// The oldest received frame, into a `Frame`. The answer: 1, or 0 when there is none.
pub const OP_RECEIVE: u32 = 17;
/// How many frames `OP_SEND` can take now.
pub const OP_ROOM: u32 = 18;
/// Fills a `NetState`.
pub const OP_STATE: u32 = 19;

/// The driver doesn't know this operation: it is older than the kernel.
pub const ERR_UNKNOWN: i32 = -1;
/// `OP_START`: not a device for this driver. Another one can try.
pub const ERR_REFUSED: i32 = -2;
/// `OP_START`: the device doesn't work. The driver has written a message about it.
pub const ERR_DEVICE: i32 = -3;
/// The device on USB has refused the request.
pub const ERR_STALLED: i32 = -4;
/// Any other error on USB, also when the device is gone.
pub const ERR_USB: i32 = -5;

pub const EVENT_RECEIVED: i32 = 1;

pub const Start = extern struct {
    size: u32 = @sizeOf(Start),
    /// For `Kernel.pciRead` and `pciWrite`, or the functions of `Usb`.
    place: u32,
    vendor: u16,
    device: u16,
    /// Class, subclass and programming interface (on USB: protocol, and a device can
    /// have 0 and leave it to its interfaces).
    class: u32,
    kernel: *const Kernel,
    /// The driver's answers.
    handle: usize = 0,
    /// The line of its interrupt, 0: it has none.
    irq: u32 = 0,
    /// What the device is, for the messages: text with zeros at the end.
    model: [28]u8 = @splat(0),
};

/// An Ethernet frame without its checksum.
pub const Frame = extern struct {
    size: u32 = @sizeOf(Frame),
    /// Receiving: the room at `data`, and then the length. A longer frame is dropped.
    len: u32,
    data: [*]u8,
};

pub const NetState = extern struct {
    size: u32 = @sizeOf(NetState),
    /// 1: there is a link with the other end of the cable.
    link_up: u8 = 0,
    reserved: u8 = 0,
    mac: [6]u8 = @splat(0),
};

/// What `OP_DONE` tells.
pub const Done = extern struct {
    size: u32 = @sizeOf(Done),
    pipe: u32,
    /// How many bytes have been moved, or `ERR_STALLED` or `ERR_USB`. After an error the
    /// pipe needs `Usb.clearPipe`.
    result: i32,
    reserved: u32 = 0,
};

/// USB for a driver. Only the one device that the driver has can be reached.
pub const Usb = extern struct {
    size: u32 = @sizeOf(Usb),
    /// The most that one transfer on a pipe can move: 8192 or more.
    max_transfer: u32,
    /// The same for `control`: 256 or more.
    max_control: u32,
    reserved: u32 = 0,
    /// A control transfer. `setup` is as USB has it, with the length of `data` in its last
    /// two bytes. Returns how many bytes have been moved, or an error. Only in `OP_START`
    /// and `OP_LOOK`, because it waits.
    control: *const fn (place: u32, setup: *const [8]u8, data: ?[*]u8) callconv(.c) i32,
    /// Opens a bulk endpoint, with its address and packet size as in its descriptor.
    /// Returns the number of the pipe, or an error. Only in `OP_START`. The kernel
    /// closes the pipes of a device that the driver doesn't take, or that is gone.
    openPipe: *const fn (place: u32, address: u32, max_packet: u32) callconv(.c) i32,
    /// Starts a transfer, from `OP_ENABLE` on. One at a time on each pipe. Returns 0, and
    /// then `OP_DONE` comes, or an error. `data` belongs to the kernel until then. Input
    /// ends with a packet that isn't full, or when `len` bytes have come, which has to be a
    /// multiple of the packet size.
    startPipe: *const fn (pipe: u32, data: [*]u8, len: u32) callconv(.c) i32,
    /// After an error: the endpoint starts from new, on both sides. Returns 0 or an error.
    /// Only in `OP_LOOK`.
    clearPipe: *const fn (pipe: u32) callconv(.c) i32,
};

/// What the kernel does for a driver.
pub const Kernel = extern struct {
    size: u32 = @sizeOf(Kernel),
    reserved: u32 = 0,
    /// A line for the user, without the line end and the driver's name.
    message: *const fn (text: [*]const u8, len: u32) callconv(.c) void,
    /// Stops the system with this message.
    fatal: *const fn (text: [*]const u8, len: u32) callconv(.c) noreturn,
    /// Waits at least this long. In `OP_START` others run meanwhile, when it is long.
    /// Not in the operations that may not wait.
    delayUs: *const fn (us: u32) callconv(.c) void,
    /// Returns the state for `restoreInterrupts`.
    disableInterrupts: *const fn () callconv(.c) usize,
    restoreInterrupts: *const fn (state: usize) callconv(.c) void,
    /// PCI configuration space: 32 bits, `offset` a multiple of 4 below 256.
    pciRead: *const fn (place: u32, offset: u32) callconv(.c) u32,
    pciWrite: *const fn (place: u32, offset: u32, val: u32) callconv(.c) void,
    /// Kernel address of a block of device registers. 0: out of reach.
    mapDevice: *const fn (phys: u64, len: u32) callconv(.c) usize,
    /// For a device that reads and writes memory itself. All of the driver's own memory,
    /// its `.bss` too, is in one piece and below 4 GB.
    virtToPhys: *const fn (addr: usize) callconv(.c) u64,
    /// Since 1.1.
    usb: *const Usb,
};

/// Text in a field that zeros or spaces fill up.
pub fn textOf(field: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, field, 0) orelse field.len;
    return std.mem.trimEnd(u8, field[0..end], " ");
}

pub fn fillText(field: []u8, text: []const u8) void {
    @memset(field, 0);
    const n = @min(field.len, text.len);
    @memcpy(field[0..n], text[0..n]);
}

// Version 1.1, as it has to stay. 64 bits are enough to check: the RISC-V systems have
// all their drivers linked in.
comptime {
    if (@sizeOf(usize) == 8) {
        const offsets = .{
            .{ Id, .{ .kind = 0, .first = 2, .second = 4, .reserved = 6 }, 8 },
            .{ Info, .{ .size = 0, .kind = 4, .major = 6, .minor = 7, .name = 8, .version = 16, .entry = 24, .ids = 32, .id_count = 40 }, 48 },
            .{ Start, .{ .size = 0, .place = 4, .vendor = 8, .device = 10, .class = 12, .kernel = 16, .handle = 24, .irq = 32, .model = 36 }, 64 },
            .{ Frame, .{ .size = 0, .len = 4, .data = 8 }, 16 },
            .{ NetState, .{ .size = 0, .link_up = 4, .reserved = 5, .mac = 6 }, 12 },
            .{ Kernel, .{ .size = 0, .reserved = 4, .message = 8, .fatal = 16, .delayUs = 24, .disableInterrupts = 32, .restoreInterrupts = 40, .pciRead = 48, .pciWrite = 56, .mapDevice = 64, .virtToPhys = 72, .usb = 80 }, 88 },
            .{ Done, .{ .size = 0, .pipe = 4, .result = 8, .reserved = 12 }, 16 },
            .{ Usb, .{ .size = 0, .max_transfer = 4, .max_control = 8, .reserved = 12, .control = 16, .openPipe = 24, .startPipe = 32, .clearPipe = 40 }, 48 },
        };
        for (offsets) |o| {
            for (@typeInfo(@TypeOf(o[1])).@"struct".field_names) |name| {
                if (@offsetOf(o[0], name) != @field(o[1], name)) @compileError("the driver interface has changed: " ++ name);
            }
            // May grow, but never for a driver that was built before.
            if (@sizeOf(o[0]) < o[2]) @compileError("the driver interface has changed: a structure is smaller");
        }
    }
}
