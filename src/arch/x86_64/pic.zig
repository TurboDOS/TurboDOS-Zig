//! The two 8259 interrupt controllers and the 8254 timer of a PC.

const port = @import("port.zig");

const PIC1: u16 = 0x20;
const PIC2: u16 = 0xA0;
const PIT_CH0: u16 = 0x40;
const PIT_CH2: u16 = 0x42;
const PIT_CMD: u16 = 0x43;
const PORT_B: u16 = 0x61;

pub const PIT_HZ: u32 = 1_193_182;

var mask: u16 = 0xFFFF;
var muted = false;

fn writeMask() void {
    const now = if (muted) 0xFFFF else mask;
    port.out8(PIC1 + 1, @truncate(now));
    port.out8(PIC2 + 1, @truncate(now >> 8));
}

/// For good: another controller is in use.
pub fn mute() void {
    muted = true;
    writeMask();
}

/// Moves IRQ 0..15 to vectors `base`..`base + 15`, all masked but the cascade.
pub fn init(base: u8) void {
    port.out8(PIC1, 0x11);
    port.out8(PIC2, 0x11);
    port.out8(PIC1 + 1, base);
    port.out8(PIC2 + 1, base + 8);
    port.out8(PIC1 + 1, 4);
    port.out8(PIC2 + 1, 2);
    port.out8(PIC1 + 1, 1);
    port.out8(PIC2 + 1, 1);
    mask = 0xFFFF & ~@as(u16, 1 << 2);
    writeMask();
}

pub fn enableIrq(irq: u32) void {
    if (irq > 15) return;
    mask &= ~(@as(u16, 1) << @as(u4, @intCast(irq)));
    writeMask();
}

pub fn disableIrq(irq: u32) void {
    if (irq > 15) return;
    mask |= @as(u16, 1) << @as(u4, @intCast(irq));
    writeMask();
}

/// IRQ 7 and 15 also appear when a request vanishes. Those are not in service
/// and must not be acknowledged (the first PIC still wants its EOI for 15).
pub fn isSpurious(irq: usize) bool {
    if (irq != 7 and irq != 15) return false;
    const base: u16 = if (irq == 7) PIC1 else PIC2;
    port.out8(base, 0x0B); // read the in-service register
    if ((port.in8(base) & 0x80) != 0) return false;
    if (irq == 15) port.out8(PIC1, 0x20);
    return true;
}

pub fn endOfInterrupt(irq: usize) void {
    if (irq >= 8) port.out8(PIC2, 0x20);
    port.out8(PIC1, 0x20);
}

pub fn startTimer(hz: u32) void {
    const divisor: u16 = @intCast(PIT_HZ / hz);
    port.out8(PIT_CMD, 0x34); // channel 0, low then high byte, rate generator
    port.out8(PIT_CH0, @truncate(divisor));
    port.out8(PIT_CH0, @truncate(divisor >> 8));
}

/// Waits without interrupts, by channel 2 of the timer, which is the one for the
/// loudspeaker. For the start of the system only.
pub fn delayUs(us: u32) void {
    var left: u64 = @as(u64, us) * PIT_HZ / 1_000_000 + 1;
    while (left > 0) {
        const count: u16 = @intCast(@min(left, 0xFFFF));
        left -= count;
        const off = port.in8(PORT_B) & 0xFC;
        port.out8(PORT_B, off); // gate closed, loudspeaker off
        port.out8(PIT_CMD, 0xB0); // channel 2, low then high byte, one count
        port.out8(PIT_CH2, @truncate(count));
        port.out8(PIT_CH2, @truncate(count >> 8));
        port.out8(PORT_B, off | 1);
        // Reading the port takes about 1 us on a PC, so this ends in any case.
        for (0..1_000_000) |_| if (port.in8(PORT_B) & 0x20 != 0) break;
        port.out8(PORT_B, off);
    }
}
