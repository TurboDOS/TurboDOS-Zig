//! Realtek's Ethernet for 10 and 100 Mbit/s on PCI Express, 10ec:8136 (`CKTRTL.DRV`):
//! RTL8101E to RTL8107E, which laptops have. Also the older RTL8139C+ on PCI, because it
//! has the same rings and QEMU can be one.
//!
//! All of them have the PCI number 8136, and a field in the register TXCFG tells which one
//! it is. Realtek's data sheets leave out a lot. The registers and the differences between
//! the chips were looked up in FreeBSD's driver re (Bill Paul, BSD) and OpenBSD's of the
//! same name.
//!
//! It is a driver of the interface in `driver_abi.zig`. It drives one card.

const std = @import("std");
pub const env = @import("driver_env.zig");
const abi = env.abi;

const REALTEK: u16 = 0x10EC;
const RTL8136: u16 = 0x8136;
const RTL8139: u16 = 0x8139;

const ids = [_]abi.Id{ .pci(REALTEK, RTL8136), .pci(REALTEK, RTL8139) };

pub const info: abi.Info = .{
    .kind = abi.KIND_NETWORK,
    .major = 1,
    .minor = 0,
    .name = "CKTRTL  ".*,
    .version = "1.0\x00\x00\x00\x00\x00".*,
    .entry = entry,
    .ids = &ids,
    .id_count = ids.len,
};

const Chip = struct {
    device: u16 = RTL8136,
    /// In TXCFG.
    revision: u32,
    name: []const u8,
    kind: Kind = .middle,
    /// Its PHY can be switched off in the register PMCH.
    phy_power: bool = false,
    /// The MAC can be in a deep sleep.
    mac_sleep: bool = false,

    /// What differs in how they are started and stopped.
    const Kind = enum { rtl8139, first, middle, gated };
};

const chips = [_]Chip{
    .{ .device = RTL8139, .revision = 0x7480_0000, .name = "RTL8139C+", .kind = .rtl8139 },
    .{ .revision = 0x3080_0000, .name = "RTL8100E", .kind = .first },
    .{ .revision = 0x3400_0000, .name = "RTL8101E", .kind = .first },
    .{ .revision = 0x3480_0000, .name = "RTL8102E" },
    .{ .revision = 0x2480_0000, .name = "RTL8102EL" },
    .{ .revision = 0x24C0_0000, .name = "RTL8102EL" },
    .{ .revision = 0x34C0_0000, .name = "RTL8103E", .mac_sleep = true },
    .{ .revision = 0x2400_0000, .name = "RTL8401E", .phy_power = true },
    .{ .revision = 0x4080_0000, .name = "RTL8105E", .phy_power = true },
    .{ .revision = 0x40C0_0000, .name = "RTL8105E", .phy_power = true },
    .{ .revision = 0x4400_0000, .name = "RTL8402", .phy_power = true },
    .{ .revision = 0x4480_0000, .name = "RTL8106E", .phy_power = true },
    .{ .revision = 0x5080_0000, .name = "RTL8106EUS", .kind = .gated },
    .{ .revision = 0x5400_0000, .name = "RTL8107E", .kind = .gated },
};
const REVISION_MASK: u32 = 0x7CC0_0000;
const RTL8401E: u32 = 0x2400_0000;

const REG_MAC = 0x00;
const REG_MULTICAST = 0x08;
const REG_TX_RING = 0x20;
const REG_COMMAND = 0x37;
const REG_TX_START = 0x38;
const REG_INT_MASK = 0x3C;
const REG_INT_STATUS = 0x3E;
const REG_TXCFG = 0x40;
const REG_RXCFG = 0x44;
const REG_MISSED = 0x4C;
const REG_CONFIG_LOCK = 0x50;
const REG_CONFIG2 = 0x53;
const REG_TIMER_INT = 0x58;
const REG_PHY = 0x60;
const REG_8139_MII_CONTROL = 0x62;
const REG_8139_MII_STATUS = 0x64;
const REG_LINK = 0x6C;
const REG_MAC_DEBUG = 0x6D;
const REG_GPIO = 0x6E;
const REG_PHY_POWER = 0x6F;
const REG_8401_POWER = 0xD1;
const REG_FIFO_STATUS = 0xD3;
const REG_8139_TX_START = 0xD9;
const REG_MAX_FRAME = 0xDA;
const REG_CPLUS = 0xE0;
const REG_INT_DELAY = 0xE2;
const REG_RX_RING = 0xE4;
const REG_EARLY_TX = 0xEC;
const REG_MISC = 0xF0;
const REGS_SIZE = 0x100;

const COMMAND_TX_ON: u8 = 0x04;
const COMMAND_RX_ON: u8 = 0x08;
const COMMAND_RESET: u8 = 0x10;
const COMMAND_STOP: u8 = 0x80;
const TX_START: u8 = 0x40;

const INT_RX: u16 = 0x0001;
const INT_RX_ERROR: u16 = 0x0002;
const INT_RX_LOW: u16 = 0x0010;
const INT_LINK: u16 = 0x0020;
const INT_RX_OVERRUN: u16 = 0x0040;

/// The usual gap between frames, and no limit for a burst on the bus.
const TXCFG: u32 = 0x0300_0700;
const TXCFG_EMPTY: u32 = 0x0000_0800;
/// A frame goes to memory as a whole, and in bursts without a limit.
const RXCFG: u32 = 0x0000_FF00;
const RXCFG_OWN: u32 = 0x02;
const RXCFG_BROADCAST: u32 = 0x08;
const RXCFG_ACCEPT: u32 = 0x0F;

const CPLUS_TX: u16 = 0x0001;
const CPLUS_RX: u16 = 0x0002;
const CPLUS_MULTIPLE: u16 = 0x0008;
const CPLUS_NO_STATISTICS: u16 = 0x0080;

const CONFIG_UNLOCK: u8 = 0xC0;
const CONFIG2_MSI: u8 = 0x20;
const LINK_UP: u8 = 0x02;
const FIFOS_EMPTY: u8 = 0x30;
/// Keeps received frames out of the MAC.
const MISC_RX_GATE: u32 = 0x0008_0000;

const PHY_BUSY: u32 = 0x8000_0000;
const PHY_TRIES = 2000;
// The PHY's registers, as IEEE 802.3 has them.
const MII_CONTROL = 0;
const MII_OFFER = 4;
const MII_POWER = 0x0E;
const MII_PAGE = 0x1F;
const MII_NEGOTIATE: u16 = 0x1200;
const MII_LINK: u16 = 0x0004;
/// 10 and 100 Mbit/s, half and full duplex.
const OFFER: u16 = 0x01E1;

const PCI_EXPRESS = 0x10;
const LINK_CONTROL = 0x10;
/// The power saving states L0s and L1, and switching off the clock.
const LINK_SAVING: u32 = 0x0103;

const DESC_CHIP: u32 = 0x8000_0000;
const DESC_LAST_OF_RING: u32 = 0x4000_0000;
const DESC_WHOLE: u32 = 0x3000_0000; // first and last piece of the frame

const RING_SIZE = 32;
const BUF_SIZE = 2048;
const MIN_FRAME = 60;
const MAX_FRAME = 1514;
const CHECKSUM = 4;

const Desc = extern struct {
    status: u32,
    vlan: u32,
    addr: u64,
};

comptime {
    if (@sizeOf(Desc) != 16) @compileError("descriptors must be 16 bytes");
}

var rx_ring: [RING_SIZE]Desc align(4096) = undefined;
var tx_ring: [RING_SIZE]Desc align(4096) = undefined;
var rx_bufs: [RING_SIZE][BUF_SIZE]u8 align(4096) = undefined;
var tx_bufs: [RING_SIZE][BUF_SIZE]u8 align(4096) = undefined;

var pci: env.Pci = undefined;
var base: usize = 0;
var chip: *const Chip = &chips[0];
var mac: [6]u8 = @splat(0);
/// The next descriptor to look at, to use, and to take back.
var rx_next: usize = 0;
var tx_next: usize = 0;
var tx_oldest: usize = 0;
var tx_used: usize = 0;

inline fn reg(comptime T: type, offset: usize) *volatile T {
    return @ptrFromInt(base + offset);
}

const Error = error{ BadAddress, NoReset, NoMacAddress };

fn entry(op: u32, _: usize, packet: ?*anyopaque) callconv(.c) i32 {
    switch (op) {
        abi.OP_START => return start(@ptrCast(@alignCast(packet.?))),
        abi.OP_STOP => stop(),
        abi.OP_ENABLE => {
            pci.enable(true);
            reg(u16, REG_INT_MASK).* = INT_RX | INT_RX_ERROR | INT_RX_LOW | INT_LINK | INT_RX_OVERRUN;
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
    pci = .{ .place = packet.place };
    const known = startCard(packet.device) catch |err| {
        base = 0;
        env.message("the Ethernet chip doesn't start: {s}", .{@errorName(err)});
        return abi.ERR_DEVICE;
    };
    if (!known) {
        // Another driver can have it.
        const revision = reg(u32, REG_TXCFG).*;
        base = 0;
        env.message("no Realtek chip that it knows: {x:0>4}, revision 0x{x:0>8}", .{ packet.device, revision });
        return abi.ERR_REFUSED;
    }
    packet.irq = pci.line();
    packet.model = @splat(0);
    _ = std.fmt.bufPrint(&packet.model, "Realtek {s}", .{chip.name}) catch {};
    return 0;
}

/// Returns false for a chip that isn't in the table.
fn startCard(device: u16) Error!bool {
    pci.wake();
    pci.enable(false);
    const addr = pci.firstBlock();
    if (addr == 0) return error.BadAddress;
    base = env.kernel.mapDevice(addr, REGS_SIZE);
    if (base == 0) return error.BadAddress;
    const revision = reg(u32, REG_TXCFG).* & REVISION_MASK;
    chip = for (&chips) |*c| {
        if (c.device == device and c.revision == revision) break c;
    } else return false;
    stopSaving();
    quiet();
    if (!reset()) return error.NoReset;
    wakeChip();
    try readMac();
    startRings();
    negotiate();
    return true;
}

/// No interrupt and no frame from now on.
fn stop() void {
    if (base == 0) return;
    quiet();
    _ = reset();
    pci.write(0x04, pci.read(0x04) & 0xFFFF & ~@as(u32, 0x0004) | 0x0400);
    base = 0;
}

/// The power saving of PCI Express makes many of these chips stop sending.
fn stopSaving() void {
    const at = pci.capability(PCI_EXPRESS) orelse return;
    // The upper half is the status, with bits that are cleared by writing them.
    const control = pci.read(at + LINK_CONTROL) & 0xFFFF;
    if (control & LINK_SAVING != 0) pci.write(at + LINK_CONTROL, control & ~LINK_SAVING);
}

fn waitFor(comptime T: type, offset: usize, mask: T, wanted: T, tries: usize, us: u32) bool {
    for (0..tries) |_| {
        if (reg(T, offset).* & mask == wanted) return true;
        env.delayUs(us);
    }
    return false;
}

/// Ends what the chip is doing, as far as it answers. The reset comes next anyway.
fn quiet() void {
    reg(u16, REG_INT_MASK).* = 0;
    reg(u32, REG_RXCFG).* &= ~RXCFG_ACCEPT;
    switch (chip.kind) {
        .rtl8139, .first => reg(u8, REG_COMMAND).* = 0,
        .middle => reg(u8, REG_COMMAND).* = COMMAND_STOP | COMMAND_TX_ON | COMMAND_RX_ON,
        .gated => {
            reg(u32, REG_MISC).* |= MISC_RX_GATE;
            env.delayUs(2000);
            _ = waitFor(u32, REG_TXCFG, TXCFG_EMPTY, TXCFG_EMPTY, 100, 100);
            reg(u8, REG_COMMAND).* &= ~(COMMAND_TX_ON | COMMAND_RX_ON);
            _ = waitFor(u8, REG_FIFO_STATUS, FIFOS_EMPTY, FIFOS_EMPTY, 500, 20);
        },
    }
    env.delayUs(1000);
}

fn reset() bool {
    reg(u8, REG_COMMAND).* = COMMAND_RESET;
    const done = waitFor(u8, REG_COMMAND, COMMAND_RESET, 0, 1000, 10);
    reg(u16, REG_INT_MASK).* = 0;
    reg(u16, REG_INT_STATUS).* = 0xFFFF;
    return done;
}

fn wakeChip() void {
    if (chip.kind == .rtl8139) return;
    // The line, and no messages instead of it.
    reg(u8, REG_CONFIG_LOCK).* = CONFIG_UNLOCK;
    reg(u8, REG_CONFIG2).* &= ~CONFIG2_MSI;
    reg(u8, REG_CONFIG_LOCK).* = 0;
    if (chip.mac_sleep) {
        const gpio = reg(u8, REG_GPIO).*;
        reg(u8, REG_GPIO).* = if (reg(u8, REG_MAC_DEBUG).* & 0x80 != 0) gpio | 1 else gpio & ~@as(u8, 1);
    }
    if (chip.phy_power) reg(u8, REG_PHY_POWER).* |= 0x80;
    if (chip.revision == RTL8401E) reg(u8, REG_8401_POWER).* &= ~@as(u8, 0x08);
    phyWrite(MII_PAGE, 0);
    phyWrite(MII_POWER, 0);
}

fn phyWrite(number: u5, val: u16) void {
    reg(u32, REG_PHY).* = PHY_BUSY | @as(u32, number) << 16 | val;
    _ = waitFor(u32, REG_PHY, PHY_BUSY, 0, PHY_TRIES, 25);
    env.delayUs(20); // before the next one
}

/// Agrees with the other end about speed and duplex, and the MAC gets that from the PHY.
/// The system before may have left the slowest speed, to save power while the PC is off.
fn negotiate() void {
    if (chip.kind == .rtl8139) {
        reg(u16, REG_8139_MII_CONTROL).* = MII_NEGOTIATE;
        return;
    }
    phyWrite(MII_OFFER, OFFER);
    phyWrite(MII_CONTROL, MII_NEGOTIATE);
}

/// The chip has loaded it from its own memory.
fn readMac() Error!void {
    std.mem.writeInt(u32, mac[0..4], reg(u32, REG_MAC).*, .little);
    std.mem.writeInt(u16, mac[4..6], @truncate(reg(u32, REG_MAC + 4).*), .little);
    if (mac[0] & 1 != 0 or std.mem.allEqual(u8, &mac, 0)) return error.NoMacAddress;
}

fn setRing(offset: usize, ring: *const [RING_SIZE]Desc) void {
    const phys = env.virtToPhys(@intFromPtr(ring));
    reg(u32, offset + 4).* = @truncate(phys >> 32);
    reg(u32, offset).* = @truncate(phys);
}

/// The mark at the end of a ring, which has to stay there.
fn endMark(i: usize) u32 {
    return if (i == RING_SIZE - 1) DESC_LAST_OF_RING else 0;
}

fn setStatus(d: *Desc, val: u32) void {
    // x86 keeps the order of stores, also into the device; the compiler has to.
    asm volatile ("" ::: .{ .memory = true });
    const p: *volatile u32 = &d.status;
    p.* = val;
    asm volatile ("" ::: .{ .memory = true });
}

fn statusOf(d: *Desc) u32 {
    const p: *volatile u32 = &d.status;
    return p.*;
}

fn startRings() void {
    for (&rx_ring, &rx_bufs, 0..) |*d, *buf, i| {
        d.* = .{ .status = 0, .vlan = 0, .addr = env.virtToPhys(@intFromPtr(buf)) };
        setStatus(d, DESC_CHIP | endMark(i) | BUF_SIZE);
    }
    for (&tx_ring, 0..) |*d, i| d.* = .{ .status = endMark(i), .vlan = 0, .addr = 0 };
    rx_next = 0;
    tx_next = 0;
    tx_oldest = 0;
    tx_used = 0;
    const old = chip.kind == .rtl8139 or chip.kind == .first;
    // This one before all others.
    reg(u16, REG_CPLUS).* = CPLUS_TX | CPLUS_MULTIPLE | if (old) CPLUS_RX else CPLUS_NO_STATISTICS;
    setRing(REG_RX_RING, &rx_ring);
    setRing(REG_TX_RING, &tx_ring);
    const on = COMMAND_TX_ON | COMMAND_RX_ON;
    const gated = chip.kind == .gated;
    if (gated) reg(u32, REG_MISC).* &= ~MISC_RX_GATE else reg(u8, REG_COMMAND).* = on;
    reg(u32, REG_TXCFG).* = TXCFG;
    reg(u8, REG_EARLY_TX).* = 16;
    reg(u32, REG_MULTICAST).* = 0;
    reg(u32, REG_MULTICAST + 4).* = 0;
    if (chip.kind != .rtl8139) {
        reg(u16, REG_INT_DELAY).* = 0x5100; // for sent frames only
        reg(u32, REG_TIMER_INT).* = 0;
        reg(u16, REG_MAX_FRAME).* = BUF_SIZE;
    }
    reg(u32, REG_MISSED).* = 0;
    // Frames come from now on.
    reg(u32, REG_RXCFG).* = RXCFG | RXCFG_OWN | RXCFG_BROADCAST;
    if (gated) reg(u8, REG_COMMAND).* = on;
}

fn linkUp() bool {
    if (base == 0) return false;
    if (chip.kind == .rtl8139) return reg(u16, REG_8139_MII_STATUS).* & MII_LINK != 0;
    return reg(u8, REG_LINK).* & LINK_UP != 0;
}

fn pokeSender() void {
    reg(u8, if (chip.kind == .rtl8139) REG_8139_TX_START else REG_TX_START).* = TX_START;
}

/// Returns true if a received frame is waiting. Writing the causes back lowers the
/// interrupt line. Safe to call at any time with interrupts off.
fn handleInterrupt() bool {
    if (base == 0) return false;
    const causes = reg(u16, REG_INT_STATUS).*;
    if (causes != 0) reg(u16, REG_INT_STATUS).* = causes;
    // Some of the chips forget a start that comes while they are still sending.
    takeBackLocked();
    if (tx_used > 0) pokeSender();
    return statusOf(&rx_ring[rx_next]) & DESC_CHIP == 0;
}

fn takeBackLocked() void {
    while (tx_used > 0 and statusOf(&tx_ring[tx_oldest]) & DESC_CHIP == 0) {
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
    const len = @max(frame.len, MIN_FRAME); // the oldest chips don't fill it up
    @memcpy(tx_bufs[i][0..frame.len], frame);
    @memset(tx_bufs[i][frame.len..len], 0);
    tx_ring[i].vlan = 0;
    tx_ring[i].addr = env.virtToPhys(@intFromPtr(&tx_bufs[i]));
    setStatus(&tx_ring[i], DESC_CHIP | DESC_WHOLE | endMark(i) | @as(u32, @intCast(len)));
    tx_next = (i + 1) % RING_SIZE;
    tx_used += 1;
    pokeSender();
    return true;
}

/// The length of a good frame, without its checksum. The gigabit chips and those on PCI
/// Express have one more bit for the length, and the errors one bit higher.
fn goodLength(status: u32) ?usize {
    const old = chip.kind == .rtl8139;
    const errors: u32 = if (old) 0x0010_0000 else 0x0020_0000;
    const len: usize = status & @as(u32, if (old) 0x1FFF else 0x3FFF);
    if (status & DESC_WHOLE != DESC_WHOLE or status & errors != 0) return null;
    return if (len > CHECKSUM and len <= BUF_SIZE) len - CHECKSUM else null;
}

/// Takes the oldest received frame, without its checksum. Damaged frames and
/// those larger than `buf` are dropped.
fn tryReceiveFrame(buf: []u8) ?usize {
    if (base == 0) return null;
    const state = env.disableInterrupts();
    defer env.restoreInterrupts(state);
    while (true) {
        const i = rx_next;
        const status = statusOf(&rx_ring[i]);
        if (status & DESC_CHIP != 0) return null;
        asm volatile ("" ::: .{ .memory = true });
        const len = goodLength(status);
        const fits = len != null and len.? <= buf.len;
        if (fits) @memcpy(buf[0..len.?], rx_bufs[i][0..len.?]);
        rx_ring[i].vlan = 0;
        setStatus(&rx_ring[i], DESC_CHIP | endMark(i) | BUF_SIZE);
        rx_next = (i + 1) % RING_SIZE;
        if (fits) return len;
    }
}

// --- Tests ---

/// A chip as far as the registers show it. It acts while the driver waits.
const FakeChip = struct {
    var regs: [REGS_SIZE]u8 align(8) = undefined;
    var config: [64]u32 = undefined;
    var phy: [32]u16 = undefined;
    var revision: u32 = 0;
    var resets: usize = 0;
    var said: [100]u8 = undefined;
    var said_len: usize = 0;

    fn get(comptime T: type, offset: usize) T {
        return std.mem.readInt(T, regs[offset..][0..@sizeOf(T)], .little);
    }

    fn set(comptime T: type, offset: usize, val: T) void {
        std.mem.writeInt(T, regs[offset..][0..@sizeOf(T)], val, .little);
    }

    fn init(wanted: u32) void {
        base = 0;
        revision = wanted;
        regs = @splat(0);
        regs[0..6].* = .{ 0x10, 0x62, 0xE5, 1, 2, 3 };
        set(u32, REG_TXCFG, wanted | 0x0000_0800);
        regs[REG_CONFIG2] = CONFIG2_MSI | 0x1C;
        regs[REG_FIFO_STATUS] = FIFOS_EMPTY;
        phy = @splat(0xFFFF);
        config = @splat(0);
        config[0x10 / 4] = 0xE001; // ports
        config[0x18 / 4] = 0xF000_0004; // 64 bits
        config[0x1C / 4] = 0x1;
        config[0x34 / 4] = 0x40;
        config[0x3C / 4] = 0x010A;
        config[0x40 / 4] = 0x7001; // power management
        config[0x44 / 4] = 0x0103; // D3
        config[0x70 / 4] = 0x0010; // PCI Express
        config[0x80 / 4] = 0x1011_0142;
        resets = 0;
        said_len = 0;
    }

    fn act() void {
        if (regs[REG_COMMAND] & COMMAND_RESET != 0) {
            regs[REG_COMMAND] = 0;
            resets += 1;
        }
        const val = get(u32, REG_PHY);
        if (val & PHY_BUSY != 0) {
            phy[val >> 16 & 31] = @truncate(val);
            set(u32, REG_PHY, val & ~PHY_BUSY);
        }
    }

    fn message(text: [*]const u8, len: u32) callconv(.c) void {
        @memcpy(said[0..len], text[0..len]);
        said_len = len;
    }
    fn fatal(_: [*]const u8, _: u32) callconv(.c) noreturn {
        @panic("fatal");
    }
    fn delay(_: u32) callconv(.c) void {
        act();
    }
    fn disable() callconv(.c) usize {
        return 0;
    }
    fn restore(_: usize) callconv(.c) void {}
    fn read(_: u32, offset: u32) callconv(.c) u32 {
        return config[offset / 4];
    }
    fn write(_: u32, offset: u32, val: u32) callconv(.c) void {
        config[offset / 4] = val;
    }
    fn map(phys: u64, _: u32) callconv(.c) usize {
        return if (phys == 0x1_F000_0000) @intFromPtr(&regs) else 0;
    }
    fn toPhys(addr: usize) callconv(.c) u64 {
        return addr;
    }

    const kernel: abi.Kernel = .{
        .message = message,
        .fatal = fatal,
        .delayUs = delay,
        .disableInterrupts = disable,
        .restoreInterrupts = restore,
        .pciRead = read,
        .pciWrite = write,
        .mapDevice = map,
        .virtToPhys = toPhys,
        .usb = undefined,
    };

    fn startDriver(device: u16) struct { i32, abi.Start } {
        var packet: abi.Start = .{ .place = 0, .vendor = REALTEK, .device = device, .class = 0x020000, .kernel = &kernel };
        return .{ entry(abi.OP_START, 0, &packet), packet };
    }
};

test "each chip starts, and the next one is refused" {
    for (&chips) |*c| {
        FakeChip.init(c.revision);
        const result, const packet = FakeChip.startDriver(c.device);
        try std.testing.expectEqual(0, result);
        try std.testing.expectEqualStrings(c.name, abi.textOf(&packet.model)["Realtek ".len..]);
        try std.testing.expectEqual(10, packet.irq);
        try std.testing.expectEqual(1, FakeChip.resets);
        try std.testing.expectEqual([6]u8{ 0x10, 0x62, 0xE5, 1, 2, 3 }, mac);
        try std.testing.expectEqual(COMMAND_TX_ON | COMMAND_RX_ON, FakeChip.regs[REG_COMMAND]);
        try std.testing.expectEqual(@intFromPtr(&rx_ring), FakeChip.get(u64, REG_RX_RING));
        try std.testing.expectEqual(@intFromPtr(&tx_ring), FakeChip.get(u64, REG_TX_RING));
        try std.testing.expectEqual(0xFF0A, FakeChip.get(u32, REG_RXCFG));
        try std.testing.expectEqual(0, FakeChip.get(u32, REG_MISC));
        try std.testing.expectEqual(0x0100, FakeChip.config[0x44 / 4] & 0x0103); // D0
        try std.testing.expectEqual(0x0040, FakeChip.config[0x80 / 4]);
        try std.testing.expectEqual(@as(u8, if (c.phy_power) 0x80 else 0), FakeChip.regs[REG_PHY_POWER]);
        if (c.device == RTL8136) {
            try std.testing.expectEqual(0x1C, FakeChip.regs[REG_CONFIG2]);
            try std.testing.expectEqual(BUF_SIZE, FakeChip.get(u16, REG_MAX_FRAME));
            try std.testing.expectEqual(MII_NEGOTIATE, FakeChip.phy[MII_CONTROL]);
            try std.testing.expectEqual(OFFER, FakeChip.phy[MII_OFFER]);
            try std.testing.expectEqual(0, FakeChip.phy[MII_PAGE]);
            try std.testing.expectEqual(0, FakeChip.phy[MII_POWER]);
        }
        try std.testing.expectEqual(abi.ERR_REFUSED, FakeChip.startDriver(c.device)[0]);
        _ = entry(abi.OP_ENABLE, 0, null);
        try std.testing.expectEqual(0x0006, FakeChip.config[1] & 0x0406);
        _ = entry(abi.OP_STOP, 0, null);
        try std.testing.expectEqual(0x0402, FakeChip.config[1] & 0x0406);
        try std.testing.expectEqual(0, FakeChip.get(u16, REG_INT_MASK));
        try std.testing.expectEqual(0, transmitRoom());
    }
}

test "a chip that isn't in the table is refused, with its revision" {
    FakeChip.init(0x7C80_0000);
    try std.testing.expectEqual(abi.ERR_REFUSED, FakeChip.startDriver(RTL8136)[0]);
    try std.testing.expectEqualStrings("no Realtek chip that it knows: 8136, revision 0x7c800800", FakeChip.said[0..FakeChip.said_len]);
    // The same revision under another number.
    FakeChip.init(chips[0].revision);
    try std.testing.expectEqual(abi.ERR_REFUSED, FakeChip.startDriver(RTL8136)[0]);
    FakeChip.init(0x4480_0000);
    FakeChip.regs[0..6].* = @splat(0);
    try std.testing.expectEqual(abi.ERR_DEVICE, FakeChip.startDriver(RTL8136)[0]);
}

test "frames go through the rings, more than these have" {
    FakeChip.init(0x4480_0000);
    try std.testing.expectEqual(0, FakeChip.startDriver(RTL8136)[0]);
    var frame: [MAX_FRAME]u8 = undefined;
    for (&frame, 0..) |*b, i| b.* = @truncate(i);
    for (0..RING_SIZE - 1) |_| try std.testing.expect(sendFrame(frame[0..20]));
    try std.testing.expect(!sendFrame(&frame) and transmitRoom() == 0);
    try std.testing.expectEqual(0xB000_003C, tx_ring[0].status);
    try std.testing.expectEqual(0, tx_bufs[0][20]);
    for (&tx_ring) |*d| d.status &= ~DESC_CHIP;
    try std.testing.expect(sendFrame(&frame));
    try std.testing.expectEqual(0xF000_0000 | MAX_FRAME, tx_ring[RING_SIZE - 1].status);
    try std.testing.expectEqual(RING_SIZE - 2, transmitRoom());
    // A start that the chip has forgotten.
    FakeChip.regs[REG_TX_START] = 0;
    _ = handleInterrupt();
    try std.testing.expectEqual(TX_START, FakeChip.regs[REG_TX_START]);

    var buf: [MAX_FRAME]u8 = undefined;
    for (0..3 * RING_SIZE) |n| {
        const i = n % RING_SIZE;
        const len = 60 + n;
        try std.testing.expect(!handleInterrupt() and tryReceiveFrame(&buf) == null);
        try std.testing.expectEqual(DESC_CHIP | endMark(i) | BUF_SIZE, rx_ring[i].status);
        @memset(rx_bufs[i][0..len], @truncate(n));
        rx_ring[i].status = DESC_WHOLE | endMark(i) | 0x0400_0000 | @as(u32, @intCast(len + CHECKSUM));
        try std.testing.expect(handleInterrupt());
        try std.testing.expectEqual(len, tryReceiveFrame(&buf).?);
        try std.testing.expect(std.mem.allEqual(u8, buf[0..len], @truncate(n)));
    }
    // Damaged, in pieces, too short, too long.
    for ([_]u32{ DESC_WHOLE | 0x0020_0040, 0x2000_0040, DESC_WHOLE | 4, DESC_WHOLE | 2000 }, 0..) |status, i| rx_ring[i].status = status;
    try std.testing.expectEqual(null, tryReceiveFrame(&buf));
    try std.testing.expectEqual(4, rx_next);
}
