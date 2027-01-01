//! xHCI USB host controller (`USBXHC`), the USB 3 ports of a PC and the `Host`
//! of `usb_bus.zig`.
//! Written from the specification (xHCI 1.2, 2019; the numbers in brackets are
//! its sections), with facts about Intel's chips from Linux's pci-quirks.c.
//!
//! Software puts requests (TRB, [6.4]) in rings in memory, one ring for each
//! endpoint and one for commands, and rings a doorbell. The answers come in the
//! event ring. The controller gives devices their addresses itself, so it has to
//! be told about every device, hub and endpoint before they are used.
//!
//! The root ports look like a hub to the bus (`rootHub`). USB 3 plugs have two
//! ports here: one for USB 2 devices and one for super speed. A PC can have more
//! than one controller (`Unit`): the bus sees one hub with the ports of all.

const std = @import("std");
const usb = @import("usb_bus.zig");

const Target = usb.Target;
const Error = usb.Error;
const DelayFn = usb.DelayFn;

// Capability registers [5.3], from the base.
const CAP_LENGTH: usize = 0x00;
const CAP_HCS1: usize = 0x04;
const CAP_HCS2: usize = 0x08;
const CAP_HCC1: usize = 0x10;
const CAP_DOORBELLS: usize = 0x14;
const CAP_RUNTIME: usize = 0x18;
// Operational registers [5.4], after them.
const OP_COMMAND: usize = 0x00;
const OP_STATUS: usize = 0x04;
const OP_PAGE_SIZE: usize = 0x08;
const OP_RING: usize = 0x18;
const OP_CONTEXTS: usize = 0x30;
const OP_CONFIG: usize = 0x38;
const OP_PORTS: usize = 0x400;
const PORT_STRIDE: usize = 0x10;
// Runtime registers [5.5]: the first interrupter.
const RT_IMAN: usize = 0x20;
const RT_IMOD: usize = 0x24;
const RT_SEGMENTS: usize = 0x28;
const RT_TABLE: usize = 0x30;
const RT_DEQUEUE: usize = 0x38;

const CMD_RUN: u32 = 1 << 0;
const CMD_RESET: u32 = 1 << 1;
const CMD_INTERRUPTS: u32 = 1 << 2;
const STS_HALTED: u32 = 1 << 0;
const STS_HOST_ERROR: u32 = 1 << 2;
const STS_EVENT: u32 = 1 << 3;
const STS_NOT_READY: u32 = 1 << 11;
const STS_CONTROLLER_ERROR: u32 = 1 << 12;
const HCC1_BIG_CONTEXTS: u32 = 1 << 2;
const HCC1_PORT_POWER: u32 = 1 << 3;
const IMAN_PENDING: u32 = 1 << 0;
const IMAN_ENABLE: u32 = 1 << 1;
const DEQUEUE_BUSY: u32 = 1 << 3;

// Port status and control [5.4.8].
const PORT_CONNECTED: u32 = 1 << 0;
const PORT_ENABLED: u32 = 1 << 1;
const PORT_RESET: u32 = 1 << 4;
const PORT_POWER: u32 = 1 << 9;
const PORT_CONNECTED_CHANGED: u32 = 1 << 17;
const PORT_ENABLED_CHANGED: u32 = 1 << 18;
const PORT_CHANGES: u32 = 0x7F << 17;
const PORT_RESET_CHANGED: u32 = 1 << 21;
const PORT_WARM_RESET: u32 = 1 << 31;
/// What a write keeps: power, the indicator, and what wakes the PC.
const PORT_KEEP: u32 = PORT_POWER | 3 << 14 | 7 << 25;
const LINK_INACTIVE = 6;
const LINK_COMPLIANCE = 10;

// Extended capabilities [7]: the BIOS's.
const EXT_LEGACY = 1;
const LEGACY_BIOS_OWNS: u32 = 1 << 16;
const LEGACY_OS_OWNS: u32 = 1 << 24;
/// The enable bits of its interrupts, and the causes, which are cleared by a 1.
const LEGACY_SMI_ENABLES: u32 = 1 << 0 | 1 << 4 | 7 << 13;
const LEGACY_SMI_CAUSES: u32 = 7 << 29;

const Trb = extern struct { ptr: u64 = 0, status: u32 = 0, control: u32 = 0 };

const TRB_CYCLE: u32 = 1 << 0;
const TRB_TOGGLE_CYCLE: u32 = 1 << 1;
const TRB_SHORT_TOO: u32 = 1 << 2;
const TRB_INTERRUPT: u32 = 1 << 5;
const TRB_IMMEDIATE: u32 = 1 << 6;
const TRB_IN: u32 = 1 << 16;
const NORMAL: u32 = 1 << 10;
const SETUP: u32 = 2 << 10;
const DATA: u32 = 3 << 10;
const STATUS: u32 = 4 << 10;
const LINK: u32 = 6 << 10;
const ENABLE_SLOT: u32 = 9 << 10;
const DISABLE_SLOT: u32 = 10 << 10;
const ADDRESS_DEVICE: u32 = 11 << 10;
const CONFIGURE_ENDPOINT: u32 = 12 << 10;
const EVALUATE_CONTEXT: u32 = 13 << 10;
const RESET_ENDPOINT: u32 = 14 << 10;
const STOP_ENDPOINT: u32 = 15 << 10;
const SET_DEQUEUE: u32 = 16 << 10;
const EVENT_TRANSFER = 32;
const EVENT_COMMAND = 33;

// Completion codes [6.4.5].
const SUCCESS = 1;
const STALL = 6;
const SHORT_PACKET = 13;
/// 26 to 28: the endpoint was stopped by a command.
const STOPPED_FIRST = 26;
const STOPPED_LAST = 28;

// The state of an endpoint [6.2.3].
const EP_RUNNING = 1;
const EP_HALTED = 2;

// Types of endpoints [6.2.3].
const EP_BULK_OUT = 2;
const EP_CONTROL = 4;
const EP_BULK_IN = 6;
const EP_INTERRUPT_IN = 7;

/// Devices the controller knows. The root hub is not one of them.
const SLOTS = usb.MAX_DEVICES;
const CONTEXTS = 32;
const MAX_SCRATCH = 128;
pub const MAX_UNITS = 2;
const PAGE = 4096;
const BULK_SLOTS = 8;
const PIPES = 8;
const ROOT_ADDR = 1;
/// In ticks of 1/50 s.
const CONTROL_TIMEOUT = 50;
const COMMAND_TIMEOUT = 100;

pub const Ops = struct {
    irq: usb.IrqOps,
    virtToPhys: *const fn (virt: usize) u64,
    /// Before a controller is reset, after the BIOS has let go of it: Intel's chipsets of 2012 to 2014 have the USB
    /// 2 side of these ports on another controller until they are told.
    takePorts: *const fn (unit: usize, delay: DelayFn) void,
    /// Told before each step, to find out where a PC stops.
    step: *const fn (what: []const u8) void,
    /// Lets the interrupt of the controller through.
    enableInterrupt: *const fn (unit: usize, on: bool) void,
};

pub const host: usb.Host = .{
    .start = start,
    .stop = stop,
    .control = control,
    .openDevice = openDevice,
    .updateDevice = updateDevice,
    .closeDevice = closeDevice,
    .openInterrupt = openInterrupt,
    .closeInterrupt = closeInterrupt,
    .openBulk = openBulk,
    .cancelBulk = cancelBulk,
    .closeBulk = closeBulk,
    .startBulk = startBulk,
    .readBulk = readBulk,
    .resetEndpoint = resetBulk,
    .look = look,
};

/// A ring of requests [4.9.2]. The last one leads back to the first.
fn Ring(comptime size: usize) type {
    return struct {
        trbs: [size]Trb align(1024),
        next: usize,
        cycle: u1,

        const Self = @This();

        fn reset(r: *Self) void {
            r.trbs = @splat(.{});
            r.next = 0;
            r.cycle = 1;
        }

        /// Returns the address of the request. The controller sees it at once, so
        /// the word with the cycle bit goes last.
        fn put(r: *Self, trb: Trb) u64 {
            const at = r.next;
            r.write(at, trb);
            r.next += 1;
            if (r.next == size - 1) {
                r.write(r.next, .{ .ptr = ops.virtToPhys(@intFromPtr(&r.trbs)), .control = LINK | TRB_TOGGLE_CYCLE });
                r.next = 0;
                r.cycle ^= 1;
            }
            return ops.virtToPhys(@intFromPtr(&r.trbs[at]));
        }

        fn write(r: *Self, at: usize, trb: Trb) void {
            const p: *volatile Trb = &r.trbs[at];
            p.ptr = trb.ptr;
            p.status = trb.status;
            barrier();
            p.control = trb.control | r.cycle;
            barrier();
        }

        /// Where the controller starts, with the cycle bit.
        fn start(r: *const Self) u64 {
            return ops.virtToPhys(@intFromPtr(&r.trbs)) | r.cycle;
        }
    };
}

const EndpointRing = Ring(16);
const EVENTS = 128;

const Device = struct {
    /// The controller that it is on.
    unit: u8 = 0,
    /// 0: none.
    slot: u8 = 0,
    /// The endpoints that the controller knows, by their number there.
    known: u32 = 0,
};

/// An endpoint other than 0, and its ring.
const Endpoint = struct {
    addr: u7 = 0,
    /// Its number at the controller: 2 * endpoint, and 1 more for IN. 0: none.
    id: u5 = 0,
    kind: u3 = 0,
    max_packet: u11 = 0,
    interval: u8 = 0,
    ring: *EndpointRing = undefined,
    /// It has stopped, or something is left in its ring.
    broken: bool = false,

    fn slot(e: *const Endpoint) u8 {
        return devices[e.addr].slot;
    }

    fn unit(e: *const Endpoint) *Unit {
        return &units[devices[e.addr].unit];
    }
};

const BulkSlot = struct {
    open: bool = false,
    /// OUT and IN.
    ends: [2]Endpoint = @splat(.{}),
    transfer: ?*usb.Bulk = null,
    /// The address of its request.
    trb: u64 = 0,
};

const Pipe = struct {
    end: Endpoint = .{},
    on_data: ?usb.DataFn = null,
    trb: u64 = 0,
    failures: u8 = 0,
};

/// A controller, and the memory that only it uses. All of it is below 4 GiB, and
/// no piece goes across a boundary of 64 KB.
const Unit = struct {
    device_table: [256]u64 align(PAGE),
    command_ring: Ring(32),
    events: [EVENTS]Trb align(PAGE),
    event_segment: [2]u64 align(64),
    scratch_list: [MAX_SCRATCH]u64 align(PAGE),
    scratch: [MAX_SCRATCH][PAGE]u8 align(PAGE),

    base: usize,
    op: usize,
    runtime: usize,
    doorbells: usize,
    /// 0: it isn't in use, because it didn't start.
    ports: u8,
    /// A context has 8 words, or 16.
    context_words: usize,
    event_next: usize,
    event_cycle: u1,
};
var units: [MAX_UNITS]Unit = undefined;
var unit_count: usize = 0;

// By the address of a device on the bus.
var contexts: [usb.MAX_DEVICES + 1][CONTEXTS * 16]u32 align(PAGE) = undefined;
var control_rings: [usb.MAX_DEVICES + 1]EndpointRing = undefined;
var devices: [usb.MAX_DEVICES + 1]Device = @splat(.{});

var input: [(CONTEXTS + 1) * 16]u32 align(PAGE) = undefined;
var bulk_rings: [BULK_SLOTS][2]EndpointRing = undefined;
var pipe_rings: [PIPES]EndpointRing = undefined;
var control_buf: [usb.MAX_CONTROL]u8 align(1024) = undefined;
var bulk_bufs: [BULK_SLOTS][usb.MAX_BULK]u8 align(usb.MAX_BULK) = undefined;
var pipe_bufs: [PIPES][usb.MAX_INTERRUPT]u8 align(1024) = undefined;

comptime {
    std.debug.assert(@sizeOf(Trb) == 16);
    std.debug.assert(PIPES * usb.MAX_INTERRUPT <= 1024);
}

var ops: Ops = undefined;
/// The controllers work. Without, everything fails until the next `start`.
var running = false;

var bulks: [BULK_SLOTS]BulkSlot = @splat(.{});
var pipes: [PIPES]Pipe = @splat(.{});

// One command and one control transfer at a time, whatever controller it is on.
var command_trb: u64 = 0;
var command_code: ?u8 = null;
var command_slot: u8 = 0;

const Stage = enum { idle, busy, done, stalled, failed };
var control_stage: Stage = .idle;
var control_addr: u7 = 0;
var control_data_trb: u64 = 0;
var control_left: u32 = 0;

inline fn reg(addr: usize) *volatile u32 {
    return @ptrFromInt(addr);
}

/// The lower half first: some controllers take the address with the upper one.
fn writeAddress(addr: usize, val: u64) void {
    reg(addr).* = @truncate(val);
    reg(addr + 4).* = @truncate(val >> 32);
}

/// The CPUs this runs on keep the order of stores; the compiler has to too.
inline fn barrier() void {
    asm volatile ("" ::: .{ .memory = true });
}

/// The controller and its own number of a port of the hub that the bus sees.
fn unitPort(port: usize) ?struct { *Unit, usize } {
    var left = port;
    if (left == 0) return null;
    for (units[0..unit_count]) |*u| {
        if (left <= u.ports) return .{ u, left };
        left -= u.ports;
    }
    return null;
}

fn portReg(u: *const Unit, port: usize) *volatile u32 {
    return reg(u.op + OP_PORTS + (port - 1) * PORT_STRIDE);
}

/// Before the bus runs: where the registers of each controller are.
pub fn init(bases: []const usize, platform_ops: Ops) void {
    unit_count = @min(bases.len, MAX_UNITS);
    for (units[0..unit_count], bases[0..unit_count]) |*u, at| {
        u.base = at;
        u.op = 0;
        u.ports = 0;
    }
    ops = platform_ops;
}

fn waitFor(addr: usize, mask: u32, want: u32, ticks: usize, delay: DelayFn) bool {
    for (0..ticks) |_| {
        if (reg(addr).* & mask == want) return true;
        delay(1);
    }
    return reg(addr).* & mask == want;
}

/// The BIOS may use the controller for a stick or a USB keyboard, by interrupts that
/// no system sees (SMI). It isn't asked to stop [4.22.1], because asking is such an
/// interrupt too: a ThinkPad T430s stood still at that point. First its interrupts go off, then the
/// controller is taken. All it did there ends with the reset that follows.
fn takeFromBios(base: usize) void {
    var at: usize = @as(usize, reg(base + CAP_HCC1).* >> 16) * 4;
    for (0..64) |_| {
        if (at == 0) return;
        const cap = reg(base + at).*;
        if (cap & 0xFF == EXT_LEGACY) {
            ops.step("the BIOS's interrupts off");
            reg(base + at + 4).* = (reg(base + at + 4).* & ~LEGACY_SMI_ENABLES) | LEGACY_SMI_CAUSES;
            ops.step("the controller is ours");
            reg(base + at).* = (cap | LEGACY_OS_OWNS) & ~LEGACY_BIOS_OWNS;
            return;
        }
        const next = cap >> 8 & 0xFF;
        if (next == 0) return;
        at += next * 4;
    }
}

/// A controller that doesn't start is left out.
fn start(delay: DelayFn) Error!void {
    running = false;
    devices = @splat(.{});
    bulks = @splat(.{});
    pipes = @splat(.{});
    control_stage = .idle;
    var any = false;
    for (units[0..unit_count], 0..) |*u, i| {
        ops.enableInterrupt(i, false);
        u.ports = 0;
        if (startUnit(u, i, delay)) any = true else |_| {
            u.ports = 0;
            if (u.op != 0) reg(u.op + OP_COMMAND).* = 0;
        }
    }
    if (!any) return error.NoChip;
    running = true;
    for (units[0..unit_count], 0..) |*u, i| {
        if (u.ports != 0) ops.enableInterrupt(i, true);
    }
    ops.step("look at the plugs");
    // For the plugs to be seen, and super speed links to come up.
    delay(10);
}

fn startUnit(u: *Unit, number: usize, delay: DelayFn) Error!void {
    const base = u.base;
    const length = reg(base + CAP_LENGTH).*;
    if (length == 0xFFFF_FFFF or length & 0xFF == 0) return error.NoChip;
    const op = base + (length & 0xFF);
    u.op = op;
    const runtime = base + (reg(base + CAP_RUNTIME).* & ~@as(u32, 31));
    u.runtime = runtime;
    u.doorbells = base + (reg(base + CAP_DOORBELLS).* & ~@as(u32, 3));
    ops.step("take the controller from the BIOS");
    takeFromBios(base);
    ops.step("stop USB 2 and move the plugs");
    ops.takePorts(number, delay);
    ops.step("halt");
    if (!waitFor(op + OP_STATUS, STS_NOT_READY, 0, 250, delay)) return error.NoChip;
    reg(op + OP_COMMAND).* &= ~(CMD_RUN | CMD_INTERRUPTS);
    if (!waitFor(op + OP_STATUS, STS_HALTED, STS_HALTED, 5, delay)) return error.NoChip;
    ops.step("reset");
    reg(op + OP_COMMAND).* = CMD_RESET;
    // Intel's chips must not be read for a millisecond now.
    delay(2);
    if (!waitFor(op + OP_COMMAND, CMD_RESET, 0, 50, delay)) return error.NoChip;
    if (!waitFor(op + OP_STATUS, STS_NOT_READY, 0, 250, delay)) return error.NoChip;

    const hcs1 = reg(base + CAP_HCS1).*;
    const hcs2 = reg(base + CAP_HCS2).*;
    const hcc1 = reg(base + CAP_HCC1).*;
    const ports: u8 = @truncate(hcs1 >> 24);
    u.context_words = if (hcc1 & HCC1_BIG_CONTEXTS != 0) 16 else 8;
    const pads = (hcs2 >> 21 & 31) << 5 | hcs2 >> 27;
    if (pads > MAX_SCRATCH or reg(op + OP_PAGE_SIZE).* & 1 == 0) return error.NoChip;

    ops.step("memory");
    // Its memory.
    u.device_table = @splat(0);
    for (u.scratch_list[0..pads], u.scratch[0..pads]) |*entry, *page| {
        @memset(page, 0);
        entry.* = ops.virtToPhys(@intFromPtr(page));
    }
    if (pads > 0) u.device_table[0] = ops.virtToPhys(@intFromPtr(&u.scratch_list));
    u.command_ring.reset();
    u.events = @splat(.{});
    u.event_next = 0;
    u.event_cycle = 1;
    u.event_segment = .{ ops.virtToPhys(@intFromPtr(&u.events)), EVENTS };
    barrier();

    reg(op + OP_CONFIG).* = @min(hcs1 & 0xFF, SLOTS);
    writeAddress(op + OP_CONTEXTS, ops.virtToPhys(@intFromPtr(&u.device_table)));
    writeAddress(op + OP_RING, u.command_ring.start());
    reg(runtime + RT_SEGMENTS).* = 1;
    writeAddress(runtime + RT_DEQUEUE, ops.virtToPhys(@intFromPtr(&u.events)));
    writeAddress(runtime + RT_TABLE, ops.virtToPhys(@intFromPtr(&u.event_segment)));
    reg(runtime + RT_IMOD).* = 160; // times 250 ns: at most one in 40 us
    reg(runtime + RT_IMAN).* = IMAN_PENDING | IMAN_ENABLE;
    ops.step("run");
    reg(op + OP_COMMAND).* = CMD_RUN | CMD_INTERRUPTS;
    if (!waitFor(op + OP_STATUS, STS_HALTED, 0, 5, delay)) return error.NoChip;
    if (hcc1 & HCC1_PORT_POWER != 0) {
        for (1..@as(usize, ports) + 1) |p| portReg(u, p).* = (portReg(u, p).* & PORT_KEEP) | PORT_POWER;
    }
    u.ports = ports;
}

fn stop() void {
    running = false;
    for (units[0..unit_count], 0..) |*u, i| {
        ops.enableInterrupt(i, false);
        if (u.op != 0) reg(u.op + OP_COMMAND).* = 0;
    }
}

// Commands. Only in the process of the bus.

fn commandDone() bool {
    const p: *const volatile ?u8 = &command_code;
    return p.* != null;
}

fn command(u: *Unit, trb: Trb, delay: DelayFn) Error!void {
    if (!running) return error.NoChip;
    {
        const irq = ops.irq.disable();
        defer ops.irq.restore(irq);
        command_code = null;
        command_trb = u.command_ring.put(trb);
        reg(u.doorbells).* = 0;
    }
    var ticks: usize = 0;
    while (!commandDone()) : (ticks += 1) {
        if (ticks == COMMAND_TIMEOUT or !running) {
            // It answers commands always, so it has to be started again.
            stop();
            return error.TimedOut;
        }
        delay(1);
    }
    if (command_code.? != SUCCESS) return error.Failed;
}

fn slotCommand(u: *Unit, kind: u32, slot: u8, delay: DelayFn) Error!void {
    return command(u, .{
        .ptr = ops.virtToPhys(@intFromPtr(&input)),
        .control = kind | @as(u32, slot) << 24,
    }, delay);
}

/// Context `i` of the input: 0 is the control context, 1 the device, 2 its
/// endpoint 0, and so on [6.2.5].
fn inputContext(u: *const Unit, i: usize) []u32 {
    return input[i * u.context_words ..][0..8];
}

/// What the controller says: 0 is the device.
fn outputContext(u: *const Unit, addr: u7, i: usize) *volatile [8]u32 {
    return @ptrCast(&contexts[addr][i * u.context_words]);
}

fn speedCode(s: usb.Speed) u32 {
    return switch (s) {
        .full => 1,
        .low => 2,
        .high => 3,
        .super => 4,
    };
}

/// The port of the root, and the ports of the hubs after it, the first one in
/// the lowest bits [8.9 of the USB 3 specification].
fn route(t: Target) struct { u8, u20 } {
    var hubs: u20 = 0;
    var path = t.path;
    for (1..t.depth) |_| {
        hubs = hubs << 4 | @as(u20, @truncate(path & 15));
        path >>= 4;
    }
    return .{ @truncate(path), hubs };
}

fn fillControlEndpoint(u: *const Unit, t: Target, ring: u64) void {
    const c = inputContext(u, 2);
    c[1] = 3 << 1 | EP_CONTROL << 3 | @as(u32, t.max_packet) << 16;
    c[2] = @truncate(ring);
    c[3] = @truncate(ring >> 32);
    c[4] = 8;
}

/// The bus calls it instead of sending SET_ADDRESS.
fn openDevice(t: Target, addr: u7, delay: DelayFn) Error!void {
    ops.step("a device: enable slot");
    const port, const hubs = route(t);
    const u, const root_port = unitPort(port) orelse return error.NoPort;
    try command(u, .{ .control = ENABLE_SLOT }, delay);
    const slot = command_slot;
    if (slot == 0 or slot > SLOTS) return error.Failed;
    devices[addr] = .{ .unit = @intCast((@intFromPtr(u) - @intFromPtr(&units)) / @sizeOf(Unit)), .slot = slot, .known = 1 << 1 };
    errdefer closeDevice(addr, delay);
    contexts[addr] = @splat(0);
    control_rings[addr].reset();
    u.device_table[slot] = ops.virtToPhys(@intFromPtr(&contexts[addr]));

    input = @splat(0);
    input[1] = 3; // the device and endpoint 0
    const d = inputContext(u, 1);
    d[0] = hubs | speedCode(t.speed) << 20 | 1 << 27;
    d[1] = @as(u32, @intCast(root_port)) << 16;
    // A slow device behind a fast hub, which translates for it.
    if ((t.speed == .low or t.speed == .full) and t.tt_hub > ROOT_ADDR) {
        d[2] = devices[t.tt_hub].slot | @as(u32, t.tt_port) << 8;
    }
    fillControlEndpoint(u, t, control_rings[addr].start());
    barrier();
    ops.step("a device: address");
    try slotCommand(u, ADDRESS_DEVICE, slot, delay);
    ops.step("a device: answers");
}

/// The size of the packets of endpoint 0 is known now, or that it is a hub.
fn updateDevice(t: Target, hub: ?usb.HubInfo, delay: DelayFn) Error!void {
    if (t.addr == ROOT_ADDR) return;
    const u = &units[devices[t.addr].unit];
    const slot = devices[t.addr].slot;
    input = @splat(0);
    if (hub) |h| {
        input[1] = 1;
        const d = inputContext(u, 1);
        for (d[0..3], outputContext(u, t.addr, 0)[0..3]) |*to, *from| to.* = from.*;
        d[0] |= 1 << 26;
        d[1] = (d[1] & 0xFF_FFFF) | @as(u32, h.ports) << 24;
        if (t.speed == .high) d[2] = (d[2] & ~@as(u32, 3 << 16)) | @as(u32, h.think_time) << 16;
        barrier();
        try slotCommand(u, CONFIGURE_ENDPOINT, slot, delay);
    } else {
        input[1] = 1 << 1;
        fillControlEndpoint(u, t, 0);
        barrier();
        try slotCommand(u, EVALUATE_CONTEXT, slot, delay);
    }
}

fn closeDevice(addr: u7, delay: DelayFn) void {
    const u = &units[devices[addr].unit];
    const slot = devices[addr].slot;
    if (slot == 0) return;
    slotCommand(u, DISABLE_SLOT, slot, delay) catch {};
    u.device_table[slot] = 0;
    devices[addr] = .{};
}

/// Times 125 us, as a power of two [6.2.3.6].
fn intervalCode(speed: usb.Speed, interval: u8) u8 {
    return switch (speed) {
        .high, .super => std.math.clamp(interval, 1, 16) - 1,
        .low, .full => 3 + @as(u8, std.math.log2_int(u8, @max(interval, 1))),
    };
}

/// Tells the controller about an endpoint, or that it starts from new: then the
/// toggle is that of a device after CLEAR_FEATURE too.
fn configure(e: *Endpoint, delay: DelayFn) Error!void {
    const dev = &devices[e.addr];
    if (dev.slot == 0) return error.Failed;
    const u = e.unit();
    const bit = @as(u32, 1) << e.id;
    if (dev.known & bit != 0) {
        const state = outputContext(u, e.addr, e.id)[0] & 7;
        const stop_it: u32 = if (state == EP_HALTED) RESET_ENDPOINT else STOP_ENDPOINT;
        if (state == EP_HALTED or state == EP_RUNNING)
            try command(u, .{ .control = stop_it | @as(u32, e.id) << 16 | @as(u32, dev.slot) << 24 }, delay);
    }
    input = @splat(0);
    input[0] = dev.known & bit;
    input[1] = 1 | bit;
    const d = inputContext(u, 1);
    for (d[0..3], outputContext(u, e.addr, 0)[0..3]) |*to, *from| to.* = from.*;
    const last = 31 - @clz(dev.known | bit);
    d[0] = (d[0] & 0x07FF_FFFF) | @as(u32, last) << 27;
    e.ring.reset();
    const c = inputContext(u, @as(usize, e.id) + 1);
    c[0] = @as(u32, e.interval) << 16;
    c[1] = 3 << 1 | @as(u32, e.kind) << 3 | @as(u32, e.max_packet) << 16;
    c[2] = @truncate(e.ring.start());
    c[3] = @truncate(e.ring.start() >> 32);
    c[4] = if (e.kind == EP_INTERRUPT_IN) @as(u32, e.max_packet) << 16 | e.max_packet else 1024;
    barrier();
    try slotCommand(u, CONFIGURE_ENDPOINT, dev.slot, delay);
    dev.known |= bit;
    e.broken = false;
}

/// Interrupts are off.
fn knock(e: *const Endpoint) void {
    reg(e.unit().doorbells + @as(usize, 4) * e.slot()).* = e.id;
}

// Control transfers

fn control(t: Target, setup: [8]u8, data: []u8, delay: DelayFn) Error!usize {
    if (!running) return error.NoChip;
    if (t.path == 0) return rootHub(setup, data);
    const u = &units[devices[t.addr].unit];
    const slot = devices[t.addr].slot;
    if (slot == 0) return error.Failed;
    const in = setup[0] & 0x80 != 0;
    const len: u32 = @intCast(data.len);
    if (!in) @memcpy(control_buf[0..data.len], data);
    {
        const irq = ops.irq.disable();
        defer ops.irq.restore(irq);
        const r = &control_rings[t.addr];
        const kind: u32 = if (len == 0) 0 else if (in) 3 << 16 else 2 << 16;
        control_addr = t.addr;
        control_stage = .busy;
        control_left = 0;
        _ = r.put(.{ .ptr = std.mem.readInt(u64, &setup, .little), .status = 8, .control = SETUP | TRB_IMMEDIATE | kind });
        control_data_trb = if (len == 0) 0 else r.put(.{
            .ptr = ops.virtToPhys(@intFromPtr(&control_buf)),
            .status = len,
            .control = DATA | TRB_SHORT_TOO | if (in) TRB_IN else 0,
        });
        // The other way round, with nothing in it.
        _ = r.put(.{ .control = STATUS | TRB_INTERRUPT | if (in and len > 0) 0 else TRB_IN });
        reg(u.doorbells + @as(usize, 4) * slot).* = 1;
    }
    const stage: *const volatile Stage = &control_stage;
    var ticks: usize = 0;
    while (stage.* == .busy and ticks < CONTROL_TIMEOUT and running) : (ticks += 1) delay(1);
    const result = blk: {
        const irq = ops.irq.disable();
        defer ops.irq.restore(irq);
        defer control_stage = .idle;
        break :blk control_stage;
    };
    if (result == .done) {
        const got = len - @min(control_left, len);
        if (in) @memcpy(data[0..got], control_buf[0..got]);
        return got;
    }
    try restartControl(t.addr, delay);
    return switch (result) {
        .stalled => error.Stalled,
        .failed => error.Failed,
        else => error.TimedOut,
    };
}

/// After an error nothing goes on until the ring starts from new.
fn restartControl(addr: u7, delay: DelayFn) Error!void {
    const u = &units[devices[addr].unit];
    const slot = devices[addr].slot;
    const where = @as(u32, 1) << 16 | @as(u32, slot) << 24;
    switch (outputContext(u, addr, 1)[0] & 7) {
        EP_HALTED => try command(u, .{ .control = RESET_ENDPOINT | where }, delay),
        EP_RUNNING => try command(u, .{ .control = STOP_ENDPOINT | where }, delay),
        else => {},
    }
    control_rings[addr].reset();
    try command(u, .{ .ptr = control_rings[addr].start(), .control = SET_DEQUEUE | where }, delay);
}

// The hub that the root ports would be [11.24 of the USB 2 specification].

fn give(data: []u8, bytes: []const u8) usize {
    const n = @min(data.len, bytes.len);
    @memcpy(data[0..n], bytes[0..n]);
    return n;
}

/// Port status as a hub of USB 2 tells it.
fn hubStatus(p: u32) u32 {
    var s = p & (PORT_CONNECTED | PORT_ENABLED | PORT_RESET);
    if (p & PORT_POWER != 0) s |= 1 << 8;
    switch (p >> 10 & 15) {
        2 => s |= usb.PORT_LOW_SPEED,
        3 => s |= usb.PORT_HIGH_SPEED,
        4...7 => s |= usb.PORT_SUPER_SPEED,
        else => {},
    }
    if (p & PORT_CONNECTED_CHANGED != 0) s |= 1 << 16;
    if (p & PORT_ENABLED_CHANGED != 0) s |= 1 << 17;
    if (p & PORT_RESET_CHANGED != 0) s |= 1 << 20;
    return s;
}

/// The bits to write for a request to a port, on top of what stays.
fn portWrite(p: u32, set: bool, feature: u8) u32 {
    if (set) return switch (feature) {
        usb.FEATURE_POWER => PORT_POWER,
        // A super speed link that has failed needs more than a reset.
        usb.FEATURE_RESET => switch (p >> 5 & 15) {
            LINK_INACTIVE, LINK_COMPLIANCE => PORT_WARM_RESET,
            else => PORT_RESET,
        },
        else => 0,
    };
    return switch (feature) {
        // Super speed ports would need a new plug after this.
        usb.FEATURE_ENABLE => if (p >> 10 & 15 >= 4) 0 else PORT_ENABLED,
        usb.FEATURE_C_CONNECTION => PORT_CONNECTED_CHANGED,
        usb.FEATURE_C_ENABLE => PORT_ENABLED_CHANGED,
        // All the others that a reset can leave, too.
        usb.FEATURE_C_RESET => PORT_CHANGES & ~(PORT_CONNECTED_CHANGED | PORT_ENABLED_CHANGED),
        else => 0,
    };
}

fn rootHub(s: [8]u8, data: []u8) Error!usize {
    var ports: usize = 0;
    for (units[0..unit_count]) |*u| ports += u.ports;
    switch (@as(u16, s[0]) << 8 | s[1]) {
        0x8006 => return give(data, if (s[3] == 1) &.{ 18, 1, 0, 2, 9, 0, 1, 64 } else &.{ 9, 2, 9, 0, 1, 1, 0, 0xE0, 0 }),
        0x0005, 0x0009 => return 0,
        0xA006 => return give(data, &.{ 9, 0x29, @intCast(@min(ports, usb.MAX_PORTS)), 0, 0, 10, 0, 0 }),
        else => {},
    }
    const u, const port = unitPort(s[4]) orelse return error.Stalled;
    const r = portReg(u, port);
    const p = r.*;
    if (p == 0xFFFF_FFFF) return error.NoChip;
    switch (@as(u16, s[0]) << 8 | s[1]) {
        0xA300 => {
            var out: [4]u8 = undefined;
            std.mem.writeInt(u32, &out, hubStatus(p), .little);
            return give(data, &out);
        },
        0x2303, 0x2301 => {
            r.* = (p & PORT_KEEP) | portWrite(p, s[1] == 3, s[2]);
            return 0;
        },
        else => return error.Stalled,
    }
}

// Bulk endpoints

fn openBulk(ends: []const *const usb.Bulk, delay: DelayFn) ?u8 {
    const i = for (&bulks, 0..) |*s, i| {
        if (!s.open) break i;
    } else return null;
    const s = &bulks[i];
    s.* = .{};
    for (ends) |b| {
        const in = @intFromBool(b.in);
        s.ends[in] = .{
            .addr = b.target.addr,
            .id = @as(u5, b.endpoint) << 1 | in,
            .kind = if (b.in) EP_BULK_IN else EP_BULK_OUT,
            .max_packet = b.target.max_packet,
            .ring = &bulk_rings[i][in],
        };
        configure(&s.ends[in], delay) catch return null;
    }
    s.open = true;
    return @intCast(i);
}

fn cancelBulk(slot: u8) void {
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    const b = bulks[slot].transfer orelse return;
    // The request stays in the ring until `resetEndpoint`.
    bulks[slot].ends[@intFromBool(b.in)].broken = true;
    bulks[slot].transfer = null;
}

/// The controller forgets the endpoints with the device.
fn closeBulk(slot: u8) void {
    cancelBulk(slot);
    bulks[slot].open = false;
}

fn startBulk(slot: u8, b: *usb.Bulk, data: []const u8, len: usize) void {
    const s = &bulks[slot];
    const e = &s.ends[@intFromBool(b.in)];
    if (!b.in) @memcpy(bulk_bufs[slot][0..data.len], data);
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    b.len = if (b.in) len else data.len;
    if (e.broken or !running or e.slot() == 0) {
        b.state = .failed;
        b.len = 0;
        return;
    }
    b.state = .busy;
    s.transfer = b;
    s.trb = e.ring.put(.{
        .ptr = ops.virtToPhys(@intFromPtr(&bulk_bufs[slot])),
        .status = @intCast(b.len),
        .control = NORMAL | TRB_INTERRUPT | TRB_SHORT_TOO,
    });
    knock(e);
}

fn readBulk(slot: u8, out: []u8) void {
    @memcpy(out, bulk_bufs[slot][0..out.len]);
}

fn resetBulk(slot: u8, b: *const usb.Bulk, delay: DelayFn) Error!void {
    return configure(&bulks[slot].ends[@intFromBool(b.in)], delay);
}

// Interrupt endpoints

fn openInterrupt(t: Target, endpoint: u4, interval: u8, on_data: usb.DataFn, delay: DelayFn) ?u8 {
    const i = for (&pipes, 0..) |*p, i| {
        if (p.on_data == null) break i;
    } else return null;
    const p = &pipes[i];
    p.* = .{ .end = .{
        .addr = t.addr,
        .id = @as(u5, endpoint) << 1 | 1,
        .kind = EP_INTERRUPT_IN,
        .max_packet = @min(t.max_packet, usb.MAX_INTERRUPT),
        .interval = intervalCode(t.speed, interval),
        .ring = &pipe_rings[i],
    } };
    configure(&p.end, delay) catch return null;
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    p.on_data = on_data;
    armPipe(i);
    return @intCast(i);
}

/// Interrupts are off.
fn armPipe(i: usize) void {
    const p = &pipes[i];
    p.trb = p.end.ring.put(.{
        .ptr = ops.virtToPhys(@intFromPtr(&pipe_bufs[i])),
        .status = p.end.max_packet,
        .control = NORMAL | TRB_INTERRUPT | TRB_SHORT_TOO,
    });
    knock(&p.end);
}

fn closeInterrupt(pipe: u8) void {
    const irq = ops.irq.disable();
    defer ops.irq.restore(irq);
    pipes[pipe].on_data = null;
}

/// In the process of the bus: starts interrupt endpoints again after an error,
/// but not those of a device that is gone and whose hub hasn't said so yet.
fn look(delay: DelayFn) void {
    for (&pipes, 0..) |*p, i| {
        if (p.on_data == null or !p.end.broken or p.failures >= 3) continue;
        p.failures += 1;
        const dev: Target = .{ .addr = p.end.addr, .path = 1 };
        _ = control(dev, .{ 0x02, 1, 0, 0, 0x80 | @as(u8, p.end.id >> 1), 0, 0, 0 }, &.{}, delay) catch continue;
        configure(&p.end, delay) catch continue;
        const irq = ops.irq.disable();
        defer ops.irq.restore(irq);
        armPipe(i);
    }
}

// Events

fn transferEvent(u: *const Unit, e: Trb) void {
    const slot: u8 = @truncate(e.control >> 24);
    const id: u5 = @truncate(e.control >> 16);
    const code: u8 = @truncate(e.status >> 24);
    const left = e.status & 0xFF_FFFF;
    if (code >= STOPPED_FIRST and code <= STOPPED_LAST) return;
    const good = code == SUCCESS or code == SHORT_PACKET;
    if (id == 1) {
        const dev = &devices[control_addr];
        if (control_stage != .busy or slot != dev.slot or u != &units[dev.unit]) return;
        if (!good) {
            control_stage = if (code == STALL) .stalled else .failed;
        } else if (e.ptr == control_data_trb) {
            control_left = left; // the status is still to come
        } else control_stage = .done;
        return;
    }
    for (&bulks) |*s| {
        const b = s.transfer orelse continue;
        const end = &s.ends[@intFromBool(b.in)];
        if (end.id != id or end.slot() != slot or end.unit() != u or s.trb != e.ptr) continue;
        b.len -= @min(left, b.len);
        b.state = if (good) .done else if (code == STALL) .stalled else .failed;
        end.broken = !good;
        s.transfer = null;
        b.on_done();
        return;
    }
    for (&pipes, 0..) |*p, i| {
        const on_data = p.on_data orelse continue;
        if (p.end.id != id or p.end.slot() != slot or p.end.unit() != u or p.trb != e.ptr) continue;
        if (!good) {
            p.end.broken = true;
            return;
        }
        p.failures = 0;
        var data: [usb.MAX_INTERRUPT]u8 = undefined;
        const got = p.end.max_packet - @min(left, p.end.max_packet);
        @memcpy(data[0..got], pipe_bufs[i][0..got]);
        armPipe(i);
        if (got > 0) on_data(data[0..got]);
        return;
    }
}

/// Interrupts are off. Returns true if something has come. The line may belong
/// to other devices too, and some PCs have none for it: then the timer calls.
pub fn handleInterrupt() bool {
    var any = false;
    for (units[0..unit_count], 0..) |*u, i| {
        if (running and u.ports != 0) any = serve(u, i) or any;
    }
    return any;
}

fn serve(u: *Unit, number: usize) bool {
    const op = u.op;
    const runtime = u.runtime;
    const status = reg(op + OP_STATUS).*;
    if (status & (STS_HOST_ERROR | STS_CONTROLLER_ERROR) != 0) {
        running = false; // also when it doesn't exist any more: all bits are 1
        ops.enableInterrupt(number, false);
        for (&bulks) |*s| if (s.transfer) |b| {
            s.transfer = null;
            b.state = .failed;
            b.on_done();
        };
        return true;
    }
    if (status & STS_EVENT != 0) reg(op + OP_STATUS).* = STS_EVENT;
    if (reg(runtime + RT_IMAN).* & IMAN_PENDING != 0) reg(runtime + RT_IMAN).* = IMAN_PENDING | IMAN_ENABLE;
    var any = false;
    for (0..EVENTS) |_| {
        const p: *const volatile Trb = &u.events[u.event_next];
        const word = p.control;
        if (word & TRB_CYCLE != u.event_cycle) break;
        barrier();
        const e: Trb = .{ .ptr = p.ptr, .status = p.status, .control = word };
        u.event_next += 1;
        if (u.event_next == EVENTS) {
            u.event_next = 0;
            u.event_cycle ^= 1;
        }
        any = true;
        switch (word >> 10 & 63) {
            EVENT_TRANSFER => transferEvent(u, e),
            EVENT_COMMAND => if (e.ptr == command_trb) {
                command_slot = @truncate(word >> 24);
                command_code = @truncate(e.status >> 24);
            },
            else => {}, // the bus looks at the ports by itself
        }
    }
    if (any or status & STS_EVENT != 0)
        writeAddress(runtime + RT_DEQUEUE, ops.virtToPhys(@intFromPtr(&u.events[u.event_next])) | DEQUEUE_BUSY);
    return any;
}

fn sameAddress(virt: usize) u64 {
    return virt;
}

test "a ring goes round, and its cycle bit changes" {
    ops.virtToPhys = sameAddress;
    var r: Ring(4) = undefined;
    r.reset();
    const first = r.put(.{ .control = NORMAL });
    try std.testing.expectEqual(@intFromPtr(&r.trbs), first);
    _ = r.put(.{ .control = NORMAL });
    try std.testing.expectEqual(first | 1, r.start());
    _ = r.put(.{ .control = NORMAL });
    // The link has the cycle of its round, and the next request the other one.
    try std.testing.expectEqual(LINK | TRB_TOGGLE_CYCLE | 1, r.trbs[3].control);
    try std.testing.expectEqual(first, r.trbs[3].ptr);
    try std.testing.expectEqual(first, r.put(.{ .control = NORMAL }));
    try std.testing.expectEqual(NORMAL, r.trbs[0].control);
}

test "the controller is taken from the BIOS without its help" {
    const Quiet = struct {
        fn step(_: []const u8) void {}
    };
    ops.step = Quiet.step;
    var regs: [64]u32 align(16) = @splat(0);
    regs[CAP_HCC1 / 4] = 0x20 << 16;
    regs[0x20] = 0x0402; // another capability, and ours 4 words on
    regs[0x24] = LEGACY_BIOS_OWNS | EXT_LEGACY;
    regs[0x25] = 0xE011 | 1 << 20;
    takeFromBios(@intFromPtr(&regs));
    try std.testing.expectEqual(LEGACY_OS_OWNS | EXT_LEGACY, regs[0x24]);
    try std.testing.expectEqual(LEGACY_SMI_CAUSES | 1 << 20, regs[0x25]);
}

test "the way to a device" {
    // Port 18 of the PC, then 3 and 2 of two hubs.
    const root_port, const hubs = route(.{ .path = (18 << 4 | 3) << 4 | 2, .depth = 3 });
    try std.testing.expectEqual(18, root_port);
    try std.testing.expectEqual(0x23, hubs);
    try std.testing.expectEqual(.{ 5, 0 }, route(.{ .path = 5, .depth = 1 }));
}

test "how often an interrupt endpoint is asked" {
    try std.testing.expectEqual(6, intervalCode(.low, 10)); // 8 ms
    try std.testing.expectEqual(3, intervalCode(.full, 1));
    try std.testing.expectEqual(3, intervalCode(.full, 0));
    try std.testing.expectEqual(6, intervalCode(.high, 7));
    try std.testing.expectEqual(15, intervalCode(.super, 255));
}

test "port registers as a hub tells them" {
    const stick = PORT_CONNECTED | PORT_ENABLED | PORT_POWER | 4 << 10 | PORT_CONNECTED_CHANGED;
    try std.testing.expectEqual(3 | 1 << 8 | usb.PORT_SUPER_SPEED | 1 << 16, hubStatus(stick));
    try std.testing.expectEqual(PORT_RESET, portWrite(stick, true, usb.FEATURE_RESET));
    try std.testing.expectEqual(0, portWrite(stick, false, usb.FEATURE_ENABLE));
    try std.testing.expectEqual(PORT_WARM_RESET, portWrite(stick | LINK_INACTIVE << 5, true, usb.FEATURE_RESET));
    // A write must not switch the port off, or clear what nobody has seen yet.
    try std.testing.expectEqual(PORT_POWER, stick & PORT_KEEP);
    try std.testing.expectEqual(PORT_ENABLED, portWrite(3 << 10, false, usb.FEATURE_ENABLE));
}
