//! Intel gigabit Ethernet on PCI Express (`CKTE1K`): the 82579 of PCs with a
//! chipset of the 6 and 7 series, and the 82574, which QEMU has as `e1000e`.
//!
//! The registers and the 16-byte descriptors are the same since the 82540.
//! In the 82579 the MAC is part of the chipset and the PHY is a chip of its own,
//! which the firmware (and Intel's Management Engine) has set up. So `start`
//! resets the MAC and leaves the PHY alone, but for one erratum.
//!
//! It is a driver of the interface in `driver_abi.zig`: linked in, or as the file
//! CKTE1K.DRV. It drives one card.

const std = @import("std");
pub const env = @import("driver_env.zig");
const abi = env.abi;

const VENDOR_INTEL: u16 = 0x8086;

const Model = struct {
    device: u16,
    name: []const u8,
    /// The MAC is in the chipset.
    pch: bool,
};

const models = [_]Model{
    .{ .device = 0x1502, .name = "82579LM", .pch = true },
    .{ .device = 0x1503, .name = "82579V", .pch = true },
    .{ .device = 0x10D3, .name = "82574L", .pch = false },
};

const ids = blk: {
    var list: [models.len]abi.Id = undefined;
    for (&list, models) |*id, m| id.* = .pci(VENDOR_INTEL, m.device);
    break :blk list;
};

pub const info: abi.Info = .{
    .kind = abi.KIND_NETWORK,
    .major = 1,
    .minor = 0,
    .name = "CKTE1K  ".*,
    .version = "1.0\x00\x00\x00\x00\x00".*,
    .entry = entry,
    .ids = &ids,
    .id_count = ids.len,
};

const REG_CTRL = 0x0000;
const REG_STATUS = 0x0008;
const REG_CTRL_EXT = 0x0018;
const REG_MDIC = 0x0020;
const REG_ICR = 0x00C0;
const REG_IMS = 0x00D0;
const REG_IMC = 0x00D8;
const REG_RCTL = 0x0100;
const REG_TCTL = 0x0400;
const REG_EXTCNF_CTRL = 0x0F00;
const REG_RX_RING = 0x2800;
const REG_TX_RING = 0x3800;
const REG_MTA = 0x5200;
const REG_RAL0 = 0x5400;
const REG_RAH0 = 0x5404;
const REGS_SIZE = 0x2_0000;

// In a ring's block of registers.
const RING_ADDR_LO = 0x00;
const RING_ADDR_HI = 0x04;
const RING_LEN = 0x08;
const RING_HEAD = 0x10;
const RING_TAIL = 0x18;
const RING_CTL = 0x28;
const RING_ENABLE: u32 = 1 << 25;

const CTRL_LINK_RESET: u32 = 1 << 3;
const CTRL_AUTO_SPEED: u32 = 1 << 5;
const CTRL_SET_LINK_UP: u32 = 1 << 6;
const CTRL_FORCE_SPEED: u32 = 1 << 11;
const CTRL_FORCE_DUPLEX: u32 = 1 << 12;
const CTRL_RESET: u32 = 1 << 26;
const STATUS_LINK_UP: u32 = 1 << 1;
/// Tells the Management Engine that a driver has the MAC.
const CTRL_EXT_DRIVER_LOADED: u32 = 1 << 28;
const EXTCNF_SOFTWARE_OWNS: u32 = 1 << 5;

const RCTL_ENABLE: u32 = 1 << 1;
const RCTL_BROADCAST: u32 = 1 << 15;
const RCTL_STRIP_CRC: u32 = 1 << 26;
const TCTL_ENABLE: u32 = 1 << 1;
const TCTL_PAD_SHORT: u32 = 1 << 3;
const TCTL_COLLISIONS: u32 = 15 << 4 | 63 << 12;
const TCTL_COLLISIONS_MASK: u32 = 0xFF << 4 | 0x3FF << 12;

const INT_LINK: u32 = 1 << 2;
const INT_RX_LOW: u32 = 1 << 4;
const INT_RX_OVERRUN: u32 = 1 << 6;
const INT_RX: u32 = 1 << 7;

const MDIC_WRITE: u32 = 1 << 26;
const MDIC_READ: u32 = 2 << 26;
const MDIC_READY: u32 = 1 << 28;
const MDIC_ERROR: u32 = 1 << 30;
const PHY_ADDR: u32 = 1;
const PHY_PAGE_SELECT: u5 = 31;
const PAGE_KMRN_MODE = 769;
const REG_KMRN_MODE: u5 = 16;
const KMRN_MDIO_SLOW: u16 = 1 << 10;
const PAGE_POWER = 770;
const REG_POWER: u5 = 17;
const POWER_K1: u16 = 1 << 14;

const DESC_DONE: u8 = 1 << 0;
const DESC_END: u8 = 1 << 1;
/// Checksum, symbol, sequence, carrier or data error.
const RX_ERRORS: u8 = 0x97;
const TX_END_CRC_REPORT: u8 = 1 << 0 | 1 << 1 | 1 << 3;

const RING_SIZE = 32;
const BUF_SIZE = 2048;
const MAX_FRAME = 1514;

const RxDesc = extern struct {
    addr: u64,
    length: u16,
    checksum: u16,
    status: u8,
    errors: u8,
    special: u16,
};

const TxDesc = extern struct {
    addr: u64,
    length: u16,
    checksum_offset: u8,
    command: u8,
    status: u8,
    checksum_start: u8,
    special: u16,
};

comptime {
    if (@sizeOf(RxDesc) != 16 or @sizeOf(TxDesc) != 16) @compileError("descriptors must be 16 bytes");
}

var rx_ring: [RING_SIZE]RxDesc align(4096) = undefined;
var tx_ring: [RING_SIZE]TxDesc align(4096) = undefined;
var rx_bufs: [RING_SIZE][BUF_SIZE]u8 align(4096) = undefined;
var tx_bufs: [RING_SIZE][BUF_SIZE]u8 align(4096) = undefined;

var pci: env.Pci = undefined;
var base: usize = 0;
var model: *const Model = &models[0];
var mac: [6]u8 = @splat(0);
/// The next descriptor to look at, to use, and to take back.
var rx_next: usize = 0;
var tx_next: usize = 0;
var tx_oldest: usize = 0;
var tx_used: usize = 0;

inline fn reg(offset: usize) *volatile u32 {
    return @ptrFromInt(base + offset);
}

const Error = error{ BadAddress, NoMacAddress };

fn entry(op: u32, _: usize, packet: ?*anyopaque) callconv(.c) i32 {
    switch (op) {
        abi.OP_START => return start(@ptrCast(@alignCast(packet.?))),
        abi.OP_STOP => stop(),
        abi.OP_ENABLE => {
            pci.enable(true);
            reg(REG_IMS).* = INT_LINK | INT_RX_LOW | INT_RX_OVERRUN | INT_RX;
        },
        abi.OP_INTERRUPT => return if (handleInterrupt()) abi.EVENT_RECEIVED else 0,
        abi.OP_SEND => {
            const frame: *const abi.Frame = @ptrCast(@alignCast(packet.?));
            return @intFromBool(sendFrame(frame.data[0..frame.len]));
        },
        abi.OP_RECEIVE => {
            const frame: *abi.Frame = @ptrCast(@alignCast(packet.?));
            frame.len = @intCast(tryReceiveFrame(frame.data[0..frame.len]) orelse return 0);
            return 1;
        },
        abi.OP_ROOM => return @intCast(transmitRoom()),
        abi.OP_STATE => {
            const state: *abi.NetState = @ptrCast(@alignCast(packet.?));
            state.link_up = @intFromBool(linkUp());
            state.mac = mac;
        },
        else => return abi.ERR_UNKNOWN,
    }
    return 0;
}

fn start(packet: *abi.Start) i32 {
    env.kernel = packet.kernel;
    if (base != 0) return abi.ERR_REFUSED; // it has a card already
    model = for (&models) |*m| {
        if (packet.vendor == VENDOR_INTEL and packet.device == m.device) break m;
    } else return abi.ERR_REFUSED;
    pci = .{ .place = packet.place };
    startCard() catch |err| {
        base = 0;
        env.message("the Ethernet chip doesn't start: {s}", .{@errorName(err)});
        return abi.ERR_DEVICE;
    };
    packet.irq = pci.line();
    packet.model = @splat(0);
    _ = std.fmt.bufPrint(&packet.model, "Intel {s}", .{model.name}) catch {};
    return 0;
}

fn startCard() Error!void {
    wake();
    pci.enable(false);
    const addr = pci.firstBlock();
    if (addr == 0) return error.BadAddress;
    base = env.kernel.mapDevice(addr, REGS_SIZE);
    if (base == 0) return error.BadAddress;
    reset();
    if (model.pch) stopK1();
    try readMac();
    startRings();
}

/// No interrupt and no frame from now on.
fn stop() void {
    if (base == 0) return;
    reset();
    if (model.pch) reg(REG_CTRL_EXT).* &= ~CTRL_EXT_DRIVER_LOADED;
    pci.write(0x04, pci.read(0x04) & 0xFFFF & ~@as(u32, 0x0004) | 0x0400);
    base = 0;
}

/// To power state D0: the system that ran before may have left it asleep.
fn wake() void {
    var ptr: u8 = @truncate(pci.read(0x34) & 0xFC);
    for (0..48) |_| {
        if (ptr == 0) return;
        const head = pci.read(ptr);
        if (head & 0xFF == 1) {
            const state = pci.read(ptr + 4);
            if (state & 3 == 0) return;
            // Not the bit that is cleared by writing it.
            pci.write(ptr + 4, state & ~@as(u32, 0x8003));
            env.delayUs(10_000);
            return;
        }
        ptr = @truncate((head >> 8) & 0xFC);
    }
}

fn reset() void {
    reg(REG_IMC).* = 0xFFFF_FFFF;
    reg(REG_RCTL).* = 0;
    reg(REG_TCTL).* = TCTL_PAD_SHORT;
    _ = reg(REG_STATUS).*;
    env.delayUs(10_000);
    const ctrl = reg(REG_CTRL).*;
    // Without the PHY, which keeps its link. Nothing is read until it is done.
    if (model.pch) _ = ownPhy();
    reg(REG_CTRL).* = ctrl | CTRL_RESET;
    env.delayUs(20_000);
    if (model.pch) releasePhy();
    reg(REG_IMC).* = 0xFFFF_FFFF;
    _ = reg(REG_ICR).*;
    reg(REG_CTRL).* = (ctrl | CTRL_AUTO_SPEED | CTRL_SET_LINK_UP) &
        ~(CTRL_LINK_RESET | CTRL_FORCE_SPEED | CTRL_FORCE_DUPLEX | CTRL_RESET);
    if (model.pch) reg(REG_CTRL_EXT).* |= CTRL_EXT_DRIVER_LOADED;
    env.delayUs(20_000);
}

/// The PHY has other users: the MAC itself and the Management Engine.
fn ownPhy() bool {
    for (0..100) |_| {
        const val = reg(REG_EXTCNF_CTRL).*;
        if (val & EXTCNF_SOFTWARE_OWNS == 0) {
            reg(REG_EXTCNF_CTRL).* = val | EXTCNF_SOFTWARE_OWNS;
            // It stays only if nobody else has it.
            if (reg(REG_EXTCNF_CTRL).* & EXTCNF_SOFTWARE_OWNS != 0) return true;
        }
        env.delayUs(1000);
    }
    return false;
}

fn releasePhy() void {
    reg(REG_EXTCNF_CTRL).* &= ~EXTCNF_SOFTWARE_OWNS;
}

fn mdic(command: u32) ?u16 {
    reg(REG_MDIC).* = command;
    for (0..100) |_| {
        env.delayUs(50);
        const val = reg(REG_MDIC).*;
        if (val & MDIC_READY == 0) continue;
        env.delayUs(100); // the 82579 may repeat an answer that is read too soon
        return if (val & MDIC_ERROR == 0) @truncate(val) else null;
    }
    return null;
}

fn phyWrite(number: u5, val: u16) bool {
    return mdic(MDIC_WRITE | PHY_ADDR << 21 | @as(u32, number) << 16 | val) != null;
}

/// Reads a PHY register, changes it and writes it back.
fn phyChange(page: u16, number: u5, set: u16, clear: u16) bool {
    if (!phyWrite(PHY_PAGE_SELECT, page << 5)) return false;
    const old = mdic(MDIC_READ | PHY_ADDR << 21 | @as(u32, number) << 16) orelse return false;
    return phyWrite(number, (old | set) & ~clear);
}

/// Intel's erratum 23 of the 6 series: with the power saving state K1, the 82579
/// loses frames at 100 and 1000 Mbit/s. The link protocol would send them again,
/// so it is no reason to stop if this fails.
fn stopK1() void {
    if (!ownPhy()) return;
    defer releasePhy();
    _ = phyChange(PAGE_KMRN_MODE, REG_KMRN_MODE, KMRN_MDIO_SLOW, 0) and
        phyChange(PAGE_POWER, REG_POWER, 0, POWER_K1);
}

/// The reset has loaded it from the card's memory.
fn readMac() Error!void {
    std.mem.writeInt(u32, mac[0..4], reg(REG_RAL0).*, .little);
    std.mem.writeInt(u16, mac[4..6], @truncate(reg(REG_RAH0).*), .little);
    if (mac[0] & 1 != 0 or std.mem.allEqual(u8, &mac, 0)) return error.NoMacAddress;
}

fn startRing(block: usize, ring: usize) void {
    const phys = env.virtToPhys(ring);
    reg(block + RING_ADDR_LO).* = @truncate(phys);
    reg(block + RING_ADDR_HI).* = @truncate(phys >> 32);
    reg(block + RING_LEN).* = RING_SIZE * 16;
    reg(block + RING_HEAD).* = 0;
    reg(block + RING_TAIL).* = 0;
    reg(block + RING_CTL).* |= RING_ENABLE;
}

fn startRings() void {
    for (0..32) |i| reg(REG_MTA + 4 * i).* = 0; // no multicast
    for (&rx_ring, &rx_bufs) |*d, *buf| {
        d.* = std.mem.zeroes(RxDesc);
        d.addr = env.virtToPhys(@intFromPtr(buf));
    }
    tx_ring = @splat(std.mem.zeroes(TxDesc));
    rx_next = 0;
    tx_next = 0;
    tx_oldest = 0;
    tx_used = 0;
    startRing(REG_TX_RING, @intFromPtr(&tx_ring));
    startRing(REG_RX_RING, @intFromPtr(&rx_ring));
    reg(REG_TCTL).* = (reg(REG_TCTL).* & ~TCTL_COLLISIONS_MASK) | TCTL_COLLISIONS | TCTL_ENABLE | TCTL_PAD_SHORT;
    reg(REG_RCTL).* = RCTL_ENABLE | RCTL_BROADCAST | RCTL_STRIP_CRC;
    // One stays with the driver: head = tail means that the ring is empty.
    reg(REG_RX_RING + RING_TAIL).* = RING_SIZE - 1;
}

fn linkUp() bool {
    return base != 0 and reg(REG_STATUS).* & STATUS_LINK_UP != 0;
}

fn statusOf(desc: anytype) u8 {
    const p: *volatile u8 = &desc.status;
    return p.*;
}

/// Returns true if a received frame is waiting. Reading the cause register
/// lowers the interrupt line. Safe to call at any time with interrupts off.
fn handleInterrupt() bool {
    if (base == 0) return false;
    _ = reg(REG_ICR).*;
    return statusOf(&rx_ring[rx_next]) & DESC_DONE != 0;
}

fn takeBackLocked() void {
    while (tx_used > 0 and statusOf(&tx_ring[tx_oldest]) & DESC_DONE != 0) {
        tx_oldest = (tx_oldest + 1) % RING_SIZE;
        tx_used -= 1;
    }
}

/// How many frames `sendFrame` can take now.
fn transmitRoom() usize {
    if (base == 0) return 0;
    const state = env.disableInterrupts();
    defer env.restoreInterrupts(state);
    takeBackLocked();
    return RING_SIZE - 1 - tx_used;
}

/// Starts sending a frame without its checksum. Returns false if the ring is
/// full: the link protocol then sends it again.
fn sendFrame(frame: []const u8) bool {
    if (base == 0 or frame.len < 14 or frame.len > MAX_FRAME) return false;
    const state = env.disableInterrupts();
    defer env.restoreInterrupts(state);
    takeBackLocked();
    if (tx_used == RING_SIZE - 1) return false;
    const i = tx_next;
    @memcpy(tx_bufs[i][0..frame.len], frame);
    tx_ring[i] = .{
        .addr = env.virtToPhys(@intFromPtr(&tx_bufs[i])),
        .length = @intCast(frame.len),
        .checksum_offset = 0,
        .command = TX_END_CRC_REPORT,
        .status = 0,
        .checksum_start = 0,
        .special = 0,
    };
    tx_next = (i + 1) % RING_SIZE;
    tx_used += 1;
    // x86 keeps the order of stores, also into the device; the compiler has to.
    asm volatile ("" ::: .{ .memory = true });
    reg(REG_TX_RING + RING_TAIL).* = @intCast(tx_next);
    return true;
}

/// Takes the oldest received frame, without its checksum. Damaged frames and
/// those larger than `buf` are dropped.
fn tryReceiveFrame(buf: []u8) ?usize {
    if (base == 0) return null;
    const state = env.disableInterrupts();
    defer env.restoreInterrupts(state);
    while (true) {
        const d = &rx_ring[rx_next];
        const status = statusOf(d);
        if (status & DESC_DONE == 0) return null;
        asm volatile ("" ::: .{ .memory = true });
        const len: usize = d.length;
        // The next frame's descriptor tells if this one was longer than a buffer.
        const whole = status & DESC_END != 0 and !rx_in_pieces;
        rx_in_pieces = status & DESC_END == 0;
        const good = whole and d.errors & RX_ERRORS == 0 and len <= buf.len and len <= BUF_SIZE;
        if (good) @memcpy(buf[0..len], rx_bufs[rx_next][0..len]);
        d.status = 0;
        asm volatile ("" ::: .{ .memory = true });
        reg(REG_RX_RING + RING_TAIL).* = @intCast(rx_next);
        rx_next = (rx_next + 1) % RING_SIZE;
        if (good) return len;
    }
}

/// The last descriptor was not the end of its frame.
var rx_in_pieces: bool = false;
