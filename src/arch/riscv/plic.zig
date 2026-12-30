//! SiFive / QEMU virt PLIC (Platform-Level Interrupt Controller) driver.
//!
//! Uses S-mode context `2 * hartid + 1`.

var plic_base: usize = 0;
var s_context: usize = 1;

const PRIORITY_OFFSET: usize = 0x000000;
const ENABLE_OFFSET: usize = 0x002000;
const ENABLE_STRIDE: usize = 0x80;
const CONTEXT_OFFSET: usize = 0x200000;
const CONTEXT_STRIDE: usize = 0x1000;
const THRESHOLD_REG_OFFSET: usize = 0x00;
const CLAIM_REG_OFFSET: usize = 0x04;

inline fn regPtr(offset: usize) *volatile u32 {
    return @ptrFromInt(plic_base + offset);
}

pub fn init(base_addr: usize, hartid: usize) void {
    plic_base = base_addr;
    s_context = 2 * hartid + 1;

    // Accept all priorities >= 1 by setting threshold to 0.
    regPtr(CONTEXT_OFFSET + s_context * CONTEXT_STRIDE + THRESHOLD_REG_OFFSET).* = 0;
}

pub fn enableIrq(irq: u32, priority: u32) void {
    if (plic_base == 0 or irq == 0) return;

    // Set priority (1..7)
    regPtr(PRIORITY_OFFSET + @as(usize, irq) * 4).* = priority;

    // Enable IRQ bit for our S-mode context
    const word_idx = @as(usize, irq / 32);
    const bit: u5 = @intCast(irq % 32);
    const en_off = ENABLE_OFFSET + s_context * ENABLE_STRIDE + word_idx * 4;
    const cur = regPtr(en_off).*;
    regPtr(en_off).* = cur | (@as(u32, 1) << bit);
}

pub fn disableIrq(irq: u32) void {
    if (plic_base == 0 or irq == 0) return;
    const word_idx = @as(usize, irq / 32);
    const bit: u5 = @intCast(irq % 32);
    const en_off = ENABLE_OFFSET + s_context * ENABLE_STRIDE + word_idx * 4;
    const cur = regPtr(en_off).*;
    regPtr(en_off).* = cur & ~(@as(u32, 1) << bit);
}

pub fn claim() u32 {
    if (plic_base == 0) return 0;
    return regPtr(CONTEXT_OFFSET + s_context * CONTEXT_STRIDE + CLAIM_REG_OFFSET).*;
}

pub fn complete(irq: u32) void {
    if (plic_base == 0 or irq == 0) return;
    regPtr(CONTEXT_OFFSET + s_context * CONTEXT_STRIDE + CLAIM_REG_OFFSET).* = irq;
}
