//! Ethernet controller of the Pano Logic G1 design (`CKTPAN`).
//!
//! The controller keeps received frames in four 2 KB slots and sends from two.
//! Its receive interrupt is a level: it stays up while a slot is full. So the
//! interrupt routine masks it, and `tryReceiveFrame` opens it again once every
//! slot has been read. Registers: `docs/registers.md` of the FPGA project.

const std = @import("std");

pub const PlatformOps = struct {
    disableInterrupts: *const fn () usize,
    restoreInterrupts: *const fn (usize) void,
};

const REG_ID: usize = 0x00;
const REG_STATUS: usize = 0x04;
const REG_CTRL: usize = 0x08;
const REG_RX_HEAD: usize = 0x0C;
const REG_RX_POP: usize = 0x10;
const REG_TX_GO: usize = 0x14;
const REG_MAC_LO: usize = 0x18;
const REG_MAC_HI: usize = 0x1C;
const RX_SLOTS: usize = 0x2000;
const TX_SLOTS: usize = 0x4000;
const SLOT_SIZE: usize = 0x800;

const ID_VALUE: u32 = 0x3148_5445; // "ETH1"
const STATUS_TX_BUSY: u32 = 1 << 1; // slot 0; slot 1 is the next bit
const STATUS_RX_AVAIL: u32 = 1 << 8;
const CTRL_RX_ENABLE: u32 = 1 << 0;
const CTRL_RX_IRQ: u32 = 1 << 1;
/// Take only frames of EtherType 0x88B5, the TurboDOS link protocol.
const CTRL_TDOS_ONLY: u32 = 1 << 2;

const MAX_FRAME: usize = 1514;

var base: usize = 0;
var ops: PlatformOps = undefined;
var mac: [6]u8 = @splat(0);
var tx_slot: u1 = 0;

inline fn reg(offset: usize) *volatile u32 {
    return @ptrFromInt(base + offset);
}

/// Returns false when the design in the FPGA has no Ethernet controller.
pub fn init(base_addr: usize, platform_ops: PlatformOps) bool {
    base = base_addr;
    ops = platform_ops;
    if (reg(REG_ID).* != ID_VALUE) {
        base = 0;
        return false;
    }
    std.mem.writeInt(u32, mac[0..4], reg(REG_MAC_LO).*, .little);
    std.mem.writeInt(u16, mac[4..6], @truncate(reg(REG_MAC_HI).*), .little);
    tx_slot = 0;
    reg(REG_CTRL).* = CTRL_RX_ENABLE | CTRL_TDOS_ONLY;
    return true;
}

/// Opens the receive interrupt. A frame that came since `init` raises it at
/// once, so this has to wait until there is a handler for it.
pub fn enableInterrupt() void {
    if (base == 0) return;
    reg(REG_CTRL).* = CTRL_RX_ENABLE | CTRL_RX_IRQ | CTRL_TDOS_ONLY;
}

pub fn isAvailable() bool {
    return base != 0;
}

pub fn macAddress() [6]u8 {
    return mac;
}

/// Returns true if a received frame is waiting.
pub fn handleInterrupt() bool {
    if (base == 0) return false;
    if ((reg(REG_STATUS).* & STATUS_RX_AVAIL) == 0) return false;
    reg(REG_CTRL).* = CTRL_RX_ENABLE | CTRL_TDOS_ONLY;
    return true;
}

/// Starts sending a frame without its checksum. Returns false if both slots
/// are still being sent: the link protocol then sends it again.
pub fn sendFrame(frame: []const u8) bool {
    if (base == 0 or frame.len < 14 or frame.len > MAX_FRAME) return false;
    const irq_state = ops.disableInterrupts();
    defer ops.restoreInterrupts(irq_state);

    if ((reg(REG_STATUS).* & (STATUS_TX_BUSY << tx_slot)) != 0) return false;
    const slot = TX_SLOTS + @as(usize, tx_slot) * SLOT_SIZE;
    var i: usize = 0;
    while (i < frame.len) : (i += 4) {
        var word: [4]u8 = @splat(0);
        const n = @min(4, frame.len - i);
        @memcpy(word[0..n], frame[i..][0..n]);
        reg(slot + i).* = std.mem.readInt(u32, &word, .little);
    }
    reg(REG_TX_GO).* = (@as(u32, @intCast(frame.len)) << 16) | tx_slot;
    tx_slot ^= 1;
    return true;
}

/// Takes the oldest received frame, without its checksum. Frames larger than
/// `buf` are dropped.
pub fn tryReceiveFrame(buf: []u8) ?usize {
    if (base == 0) return null;
    const irq_state = ops.disableInterrupts();
    defer ops.restoreInterrupts(irq_state);

    while ((reg(REG_STATUS).* & STATUS_RX_AVAIL) != 0) {
        const head = reg(REG_RX_HEAD).*;
        const len: usize = head >> 16;
        const slot = RX_SLOTS + @as(usize, head & 3) * SLOT_SIZE;
        const fits = len <= buf.len and len <= SLOT_SIZE;
        if (fits) {
            var i: usize = 0;
            while (i < len) : (i += 4) {
                var word: [4]u8 = undefined;
                std.mem.writeInt(u32, &word, reg(slot + i).*, .little);
                const n = @min(4, len - i);
                @memcpy(buf[i..][0..n], word[0..n]);
            }
        }
        reg(REG_RX_POP).* = 1;
        if (fits) return len;
    }
    enableInterrupt();
    return null;
}
