//! 16550A UART driver with interrupt-driven RX ring buffer and polled TX.

const REG_RBR: usize = 0; // Receive Buffer Register (read)
const REG_THR: usize = 0; // Transmitter Holding Register (write)
const REG_IER: usize = 1; // Interrupt Enable Register
const REG_FCR: usize = 2; // FIFO Control Register (write)
const REG_LCR: usize = 3; // Line Control Register
const REG_MCR: usize = 4; // Modem Control Register
const REG_LSR: usize = 5; // Line Status Register

const IER_ERBFI: u8 = 0x01; // Enable Received Data Available Interrupt
const FCR_ENABLE_CLEAR: u8 = 0x07; // Enable FIFOs, reset RX & TX FIFOs
const LCR_8N1: u8 = 0x03; // 8 data bits, no parity, 1 stop bit
const MCR_DTR_RTS: u8 = 0x03;
const LSR_DR: u8 = 0x01; // Data Ready
const LSR_THRE: u8 = 0x20; // Transmitter Holding Register Empty

const RX_BUF_SIZE: usize = 256;
const RX_BUF_MASK: usize = RX_BUF_SIZE - 1;

var uart_base: usize = 0;
var rx_buf: [RX_BUF_SIZE]u8 = @splat(0);
var rx_head: usize = 0;
var rx_tail: usize = 0;
var rx_paused: bool = false;

inline fn regPtr(offset: usize) *volatile u8 {
    return @ptrFromInt(uart_base + offset);
}

pub fn init(base_addr: usize) void {
    uart_base = base_addr;
    rx_head = 0;
    rx_tail = 0;
    rx_paused = false;

    // Mask UART interrupts while configuring FIFO and line format.
    regPtr(REG_IER).* = 0x00;
    regPtr(REG_LCR).* = LCR_8N1;
    regPtr(REG_FCR).* = FCR_ENABLE_CLEAR;
    regPtr(REG_MCR).* = MCR_DTR_RTS;

    // Drain any stale RX bytes already in the FIFO.
    while ((regPtr(REG_LSR).* & LSR_DR) != 0) {
        _ = regPtr(REG_RBR).*;
    }
}

pub fn enableRxInterrupt() void {
    if (uart_base == 0) return;
    rx_paused = false;
    regPtr(REG_IER).* = IER_ERBFI;
}

/// Called from the external interrupt handler (PLIC IRQ).
/// When the software ring is full, masks ERBFI without reading RBR so hardware/QEMU
/// applies back-pressure instead of dropping input bytes.
pub fn handleInterrupt() void {
    if (uart_base == 0) return;
    while ((regPtr(REG_LSR).* & LSR_DR) != 0) {
        const head = @atomicLoad(usize, &rx_head, .monotonic);
        const tail = @atomicLoad(usize, &rx_tail, .acquire);
        const next = (head + 1) & RX_BUF_MASK;
        if (next == tail) {
            regPtr(REG_IER).* = 0x00;
            rx_paused = true;
            break;
        }
        rx_buf[head] = regPtr(REG_RBR).*;
        @atomicStore(usize, &rx_head, next, .release);
    }
}

/// Non-blocking read from the interrupt-filled RX ring buffer.
/// Caller must hold interrupts disabled so re-enabling ERBFI cannot race with the ISR.
pub fn tryReadLocked() ?u8 {
    const tail = @atomicLoad(usize, &rx_tail, .monotonic);
    const head = @atomicLoad(usize, &rx_head, .acquire);
    if (tail == head) {
        if (rx_paused and uart_base != 0) {
            rx_paused = false;
            regPtr(REG_IER).* = IER_ERBFI;
        }
        return null;
    }
    const ch = rx_buf[tail];
    @atomicStore(usize, &rx_tail, (tail + 1) & RX_BUF_MASK, .release);
    if (rx_paused and uart_base != 0) {
        rx_paused = false;
        regPtr(REG_IER).* = IER_ERBFI;
    }
    return ch;
}

pub fn writeByte(ch: u8) void {
    if (uart_base == 0) return;
    while ((regPtr(REG_LSR).* & LSR_THRE) == 0) {}
    regPtr(REG_THR).* = ch;
}

pub fn write(bytes: []const u8) void {
    for (bytes) |b| {
        writeByte(b);
    }
}
