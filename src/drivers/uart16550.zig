//! 16550A UART driver with interrupt-driven RX & TX ring buffers and polled fallback.

const REG_RBR: usize = 0; // Receive Buffer Register (read)
const REG_THR: usize = 0; // Transmitter Holding Register (write)
const REG_IER: usize = 1; // Interrupt Enable Register
const REG_FCR: usize = 2; // FIFO Control Register (write)
const REG_LCR: usize = 3; // Line Control Register
const REG_MCR: usize = 4; // Modem Control Register
const REG_LSR: usize = 5; // Line Status Register

const IER_ERBFI: u8 = 0x01; // Enable Received Data Available Interrupt
const IER_ETBEI: u8 = 0x02; // Enable Transmitter Holding Register Empty Interrupt
const FCR_ENABLE_CLEAR: u8 = 0x07; // Enable FIFOs, reset RX & TX FIFOs
const LCR_8N1: u8 = 0x03; // 8 data bits, no parity, 1 stop bit
const MCR_DTR_RTS: u8 = 0x03;
const LSR_DR: u8 = 0x01; // Data Ready
const LSR_THRE: u8 = 0x20; // Transmitter Holding Register Empty

const RX_BUF_SIZE: usize = 256;
const RX_BUF_MASK: usize = RX_BUF_SIZE - 1;
pub const TX_BUF_SIZE: usize = 512;
const TX_BUF_MASK: usize = TX_BUF_SIZE - 1;

pub const IrqEvents = struct {
    rx_ready: bool = false,
    tx_drained: bool = false,
};

var uart_base: usize = 0;
var rx_buf: [RX_BUF_SIZE]u8 = @splat(0);
var rx_head: usize = 0;
var rx_tail: usize = 0;
var rx_irq_enabled: bool = false;
var rx_paused: bool = false;
var atn_char: ?u8 = null;
var atn_seen: bool = false;
/// Position in `rx_buf` of the first byte that arrived after the attention
/// character, while an attention request is open.
var atn_mark: ?usize = null;
var stashed_rx: ?u8 = null;

var tx_buf: [TX_BUF_SIZE]u8 = @splat(0);
var tx_head: usize = 0;
var tx_tail: usize = 0;
var tx_active: bool = false;

/// Register access, from the platform where the registers are not in memory
/// (I/O ports on a PC).
pub const RegOps = struct {
    read: ?*const fn (base: usize, offset: usize) u8 = null,
    write: ?*const fn (base: usize, offset: usize, val: u8) void = null,
};

var reg_ops: RegOps = .{};

/// Looks at each byte that comes in, in the interrupt. Null: it isn't input
/// (`pano_far.zig`).
pub var input_filter: ?*const fn (b: u8) ?u8 = null;

fn receiveByte() ?u8 {
    const b = regRead(REG_RBR);
    return if (input_filter) |f| f(b) else b;
}

noinline fn regRead(offset: usize) u8 {
    if (reg_ops.read) |f| return f(uart_base, offset);
    return @as(*volatile u8, @ptrFromInt(uart_base + offset)).*;
}

noinline fn regWrite(offset: usize, val: u8) void {
    if (reg_ops.write) |f| return f(uart_base, offset, val);
    @as(*volatile u8, @ptrFromInt(uart_base + offset)).* = val;
}

fn updateIer() void {
    if (uart_base == 0) return;
    var ier: u8 = 0;
    if (rx_irq_enabled and !rx_paused) {
        ier |= IER_ERBFI;
    }
    if (tx_active) {
        ier |= IER_ETBEI;
    }
    regWrite(REG_IER, ier);
}

pub fn init(base_addr: usize, ops: RegOps) void {
    reg_ops = ops;
    uart_base = base_addr;
    rx_head = 0;
    rx_tail = 0;
    rx_irq_enabled = false;
    rx_paused = false;
    atn_char = null;
    atn_seen = false;
    atn_mark = null;
    stashed_rx = null;
    tx_head = 0;
    tx_tail = 0;
    tx_active = false;

    // Mask UART interrupts while configuring FIFO and line format.
    regWrite(REG_IER, 0x00);
    regWrite(REG_LCR, LCR_8N1);
    regWrite(REG_FCR, FCR_ENABLE_CLEAR);
    regWrite(REG_MCR, MCR_DTR_RTS);

    // Drain any stale RX bytes already in the FIFO.
    while ((regRead(REG_LSR) & LSR_DR) != 0) {
        _ = regRead(REG_RBR);
    }
}

pub fn enableRxInterrupt() void {
    if (uart_base == 0) return;
    rx_irq_enabled = true;
    rx_paused = false;
    updateIer();
}

/// Configures the attention character (e.g. Ctrl-S) recognized even when RX is full,
/// or `null` to disable ISR-level attention detection completely.
/// Caller must hold interrupts disabled.
pub fn setAttentionCharLocked(ch: ?u8) void {
    atn_char = ch;
    endAttentionLocked();
}

/// Opens an attention request at the next unread byte, for an attention
/// character that the caller found in the input itself.
/// Caller must hold interrupts disabled.
pub fn beginAttentionLocked() void {
    atn_mark = rx_tail;
}

/// Closes the attention request: the next attention character opens a new one.
/// Caller must hold interrupts disabled.
pub fn endAttentionLocked() void {
    atn_seen = false;
    atn_mark = null;
}

/// Number of unread bytes that were typed before the attention character.
/// Caller must hold interrupts disabled.
pub fn inputBeforeAttentionLocked() usize {
    const mark = atn_mark orelse return 0;
    return (mark -% rx_tail) & RX_BUF_MASK;
}

/// Takes the first byte typed after the attention character and leaves what
/// was typed ahead of it in the buffer.
/// Caller must hold interrupts disabled.
pub fn tryReadAttentionKeyLocked() ?u8 {
    const mark = atn_mark orelse return tryReadLocked();
    if (mark == rx_tail) return tryReadLocked();
    if (mark == rx_head) {
        // The ring was full of older bytes, so the key can only be the stashed one.
        const key = stashed_rx orelse return null;
        stashed_rx = null;
        rx_paused = false;
        updateIer();
        return key;
    }
    const key = rx_buf[mark];
    var pos = mark;
    while (pos != rx_tail) {
        const prev = (pos -% 1) & RX_BUF_MASK;
        rx_buf[pos] = rx_buf[prev];
        pos = prev;
    }
    rx_tail = (rx_tail + 1) & RX_BUF_MASK;
    atn_mark = (mark + 1) & RX_BUF_MASK;
    unstashLocked();
    return key;
}

/// Moves the stashed byte into the ring if there is room, and lets the UART
/// interrupt again.
fn unstashLocked() void {
    if (stashed_rx) |sb| {
        const next = (rx_head + 1) & RX_BUF_MASK;
        if (next == rx_tail) return;
        rx_buf[rx_head] = sb;
        rx_head = next;
        stashed_rx = null;
    }
    if (rx_paused and uart_base != 0) {
        rx_paused = false;
        updateIer();
    }
}

/// Returns and clears whether `atn_char` was intercepted in the UART ISR.
/// Caller must hold interrupts disabled.
pub fn takeAttentionFlagLocked() bool {
    const seen = atn_seen;
    atn_seen = false;
    return seen;
}

/// Called from the external interrupt handler (PLIC IRQ).
/// When the RX ring is full, consumes `atn_char` if present in RBR (setting `atn_seen`
/// and signaling `rx_ready`), or stashes one byte and masks ERBFI without dropping input
/// so hardware/QEMU applies back-pressure until drained.
/// When TX is active, drains up to 16 bytes into the 16550A FIFO and clears ETBEI
/// once the software TX ring is empty, preserving ERBFI via `updateIer()`.
pub fn handleInterrupt() IrqEvents {
    if (uart_base == 0) return .{};
    var events: IrqEvents = .{};

    while ((regRead(REG_LSR) & LSR_DR) != 0) {
        const head = @atomicLoad(usize, &rx_head, .monotonic);
        const tail = @atomicLoad(usize, &rx_tail, .acquire);
        const next = (head + 1) & RX_BUF_MASK;
        if (next == tail) {
            if (stashed_rx != null) {
                rx_paused = true;
                updateIer();
                break;
            }
            const b = receiveByte() orelse {
                events.rx_ready = true;
                continue;
            };
            if (atn_char != null and b == atn_char.?) {
                if (atn_mark == null) atn_mark = head;
                atn_seen = true;
                events.rx_ready = true;
                continue;
            }
            stashed_rx = b;
            rx_paused = true;
            updateIer();
            break;
        }
        if (stashed_rx) |sb| {
            rx_buf[head] = sb;
            stashed_rx = null;
            @atomicStore(usize, &rx_head, next, .release);
            events.rx_ready = true;
            continue;
        }
        const b = receiveByte() orelse {
            events.rx_ready = true;
            continue;
        };
        // While a request is open, another attention character stays in the
        // input, in its place among the keys.
        if (atn_char != null and b == atn_char.? and atn_mark == null) {
            atn_mark = head;
            atn_seen = true;
            events.rx_ready = true;
            continue;
        }
        rx_buf[head] = b;
        @atomicStore(usize, &rx_head, next, .release);
        events.rx_ready = true;
    }

    if (tx_active) {
        var drained: usize = 0;
        while ((regRead(REG_LSR) & LSR_THRE) != 0) {
            const tail = @atomicLoad(usize, &tx_tail, .monotonic);
            const head = @atomicLoad(usize, &tx_head, .acquire);
            if (tail == head) {
                tx_active = false;
                updateIer();
                break;
            }
            regWrite(REG_THR, tx_buf[tail]);
            @atomicStore(usize, &tx_tail, (tail + 1) & TX_BUF_MASK, .release);
            drained += 1;
            events.tx_drained = true;
            if (drained >= 16) break;
        }
        const tail = @atomicLoad(usize, &tx_tail, .monotonic);
        const head = @atomicLoad(usize, &tx_head, .acquire);
        if (tail == head and tx_active) {
            tx_active = false;
            updateIer();
        }
    }

    return events;
}

/// Input from another device of this console, such as its keyboard. Returns
/// false if the byte got lost because the ring is full.
/// Caller must hold interrupts disabled, and call the receive handler after it.
pub fn receiveLocked(b: u8) bool {
    const head = rx_head;
    const next = (head + 1) & RX_BUF_MASK;
    if (atn_char != null and b == atn_char.? and (atn_mark == null or next == rx_tail)) {
        if (atn_mark == null) atn_mark = head;
        atn_seen = true;
        return true;
    }
    // A stashed byte came first, and it is there only because the ring was full.
    if (next == rx_tail or stashed_rx != null) return false;
    rx_buf[head] = b;
    rx_head = next;
    return true;
}

/// Lowers the interrupt line and raises it again if a request is still open.
/// For controllers that see only edges (8259), at the end of the ISR.
pub fn rearmInterrupts() void {
    if (uart_base == 0) return;
    regWrite(REG_IER, 0);
    updateIer();
}

/// Non-blocking read from the interrupt-filled RX ring buffer.
/// Caller must hold interrupts disabled so re-enabling ERBFI cannot race with the ISR.
pub fn tryReadLocked() ?u8 {
    const tail = @atomicLoad(usize, &rx_tail, .monotonic);
    const head = @atomicLoad(usize, &rx_head, .acquire);
    if (tail == head) {
        if (stashed_rx) |sb| {
            stashed_rx = null;
            if (rx_paused and uart_base != 0) {
                rx_paused = false;
                updateIer();
            }
            return sb;
        }
        if (rx_paused and uart_base != 0) {
            rx_paused = false;
            updateIer();
        }
        return null;
    }
    const ch = rx_buf[tail];
    const new_tail = (tail + 1) & RX_BUF_MASK;
    @atomicStore(usize, &rx_tail, new_tail, .release);
    if (atn_mark == tail) atn_mark = new_tail;
    unstashLocked();
    return ch;
}

/// No input waits here, and no attention request.
pub fn isQuiet() bool {
    return @atomicLoad(usize, &rx_head, .acquire) == @atomicLoad(usize, &rx_tail, .monotonic) and
        @atomicLoad(bool, &atn_seen, .monotonic) == false and
        @atomicLoad(bool, &rx_paused, .monotonic) == false;
}

/// Returns true if the software TX ring can accept at least one more byte.
/// Caller must hold interrupts disabled.
pub fn hasTxSpaceLocked() bool {
    const head = @atomicLoad(usize, &tx_head, .monotonic);
    const tail = @atomicLoad(usize, &tx_tail, .acquire);
    return ((head + 1) & TX_BUF_MASK) != tail;
}

/// Non-blocking write into the interrupt-driven TX ring buffer.
/// Never busy-waits on LSR_THRE. Caller must hold interrupts disabled.
pub fn tryWriteByteLocked(ch: u8) bool {
    if (uart_base == 0) return true;
    const head = @atomicLoad(usize, &tx_head, .monotonic);
    const tail = @atomicLoad(usize, &tx_tail, .acquire);
    const next = (head + 1) & TX_BUF_MASK;
    if (next == tail) {
        return false;
    }
    // Nothing waits, and the UART has room: no interrupt is needed.
    if (head == tail and !tx_active and regRead(REG_LSR) & LSR_THRE != 0) {
        regWrite(REG_THR, ch);
        return true;
    }
    tx_buf[head] = ch;
    @atomicStore(usize, &tx_head, next, .release);
    if (!tx_active) {
        tx_active = true;
        updateIer();
    }
    return true;
}

/// How many bytes the software TX ring can accept. Caller must hold interrupts disabled.
pub fn txRoomLocked() usize {
    return (tx_tail -% tx_head -% 1) & TX_BUF_MASK;
}

/// Sends one byte of a full TX ring, for a caller that can't wait for the interrupt.
/// Gives up when the other side takes nothing. Caller must hold interrupts disabled.
pub fn makeRoomLocked() void {
    if (uart_base == 0 or tx_tail == tx_head) return;
    for (0..100_000) |_| {
        if ((regRead(REG_LSR) & LSR_THRE) == 0) continue;
        regWrite(REG_THR, tx_buf[tx_tail]);
        tx_tail = (tx_tail + 1) & TX_BUF_MASK;
        return;
    }
}

/// Drains any remaining bytes in the software TX ring using polled LSR_THRE.
/// Intended for panic and shutdown paths with interrupts masked.
pub fn flushPolled() void {
    if (uart_base == 0) return;
    while (true) {
        const tail = @atomicLoad(usize, &tx_tail, .monotonic);
        const head = @atomicLoad(usize, &tx_head, .acquire);
        if (tail == head) break;
        while ((regRead(REG_LSR) & LSR_THRE) == 0) {}
        regWrite(REG_THR, tx_buf[tail]);
        @atomicStore(usize, &tx_tail, (tail + 1) & TX_BUF_MASK, .release);
    }
    tx_active = false;
    updateIer();
}

pub fn writeByte(ch: u8) void {
    if (uart_base == 0) return;
    if (@atomicLoad(usize, &tx_tail, .monotonic) != @atomicLoad(usize, &tx_head, .acquire)) {
        flushPolled();
    }
    while ((regRead(REG_LSR) & LSR_THRE) == 0) {}
    regWrite(REG_THR, ch);
}

pub fn write(bytes: []const u8) void {
    for (bytes) |b| {
        writeByte(b);
    }
}

// --- Host unit tests ---

const FakeUart = struct {
    var input: []const u8 = "";
    var room: usize = 0;
    var ier: u8 = 0;
    var sent: [16]u8 = undefined;
    var sent_len: usize = 0;

    fn readReg(_: usize, offset: usize) u8 {
        if (offset == REG_LSR) return (if (input.len > 0) LSR_DR else 0) | (if (room > 0) LSR_THRE else 0);
        if (offset == REG_RBR and input.len > 0) {
            const b = input[0];
            input = input[1..];
            return b;
        }
        return 0;
    }

    fn writeReg(_: usize, offset: usize, val: u8) void {
        if (offset == REG_IER) ier = val;
        if (offset != REG_THR or room == 0) return;
        sent[sent_len] = val;
        sent_len += 1;
        room -= 1;
    }

    fn start() void {
        input = "";
        room = 0;
        sent_len = 0;
        init(1, .{ .read = readReg, .write = writeReg });
        enableRxInterrupt();
        setAttentionCharLocked(0x13);
    }

    fn receive(bytes: []const u8) void {
        input = bytes;
        _ = handleInterrupt();
    }
};

test "the key after the attention character is found behind typed-ahead input" {
    const std = @import("std");
    FakeUart.start();
    FakeUart.receive("12\x133L");
    try std.testing.expect(takeAttentionFlagLocked());
    try std.testing.expectEqual(@as(usize, 2), inputBeforeAttentionLocked());
    try std.testing.expectEqual(@as(?u8, '3'), tryReadAttentionKeyLocked());
    try std.testing.expectEqual(@as(usize, 2), inputBeforeAttentionLocked());
    try std.testing.expectEqual(@as(?u8, '1'), tryReadLocked());
    try std.testing.expectEqual(@as(?u8, 'L'), tryReadAttentionKeyLocked());
    try std.testing.expectEqual(@as(?u8, '2'), tryReadLocked());
    try std.testing.expectEqual(@as(usize, 0), inputBeforeAttentionLocked());
    try std.testing.expectEqual(@as(?u8, null), tryReadAttentionKeyLocked());

    // A second attention character keeps its place among the keys.
    FakeUart.receive("\x11\x132");
    try std.testing.expectEqual(@as(?u8, 0x11), tryReadAttentionKeyLocked());
    endAttentionLocked();
    try std.testing.expectEqual(@as(?u8, 0x13), tryReadLocked());
    beginAttentionLocked();
    try std.testing.expectEqual(@as(?u8, '2'), tryReadAttentionKeyLocked());
}

test "a byte goes out at once if the UART has room, and always after those that wait" {
    const std = @import("std");
    FakeUart.start();
    FakeUart.room = 2;
    for ("abcd") |b| {
        try std.testing.expect(tryWriteByteLocked(b));
        // No interrupt as long as nothing waits
        try std.testing.expectEqual(b > 'b', FakeUart.ier & IER_ETBEI != 0);
    }
    FakeUart.room = 9;
    try std.testing.expect(tryWriteByteLocked('e'));
    try std.testing.expectEqualStrings("ab", FakeUart.sent[0..FakeUart.sent_len]);
    try std.testing.expect(handleInterrupt().tx_drained);
    try std.testing.expectEqualStrings("abcde", FakeUart.sent[0..FakeUart.sent_len]);
    try std.testing.expect(FakeUart.ier & IER_ETBEI == 0);
}

test "the console isn't quiet as long as the kernel has to look at its input" {
    const std = @import("std");
    FakeUart.start();
    try std.testing.expect(isQuiet());
    FakeUart.receive("1");
    try std.testing.expect(!isQuiet());
    _ = tryReadLocked();
    try std.testing.expect(isQuiet());
    FakeUart.receive("\x13");
    try std.testing.expect(!isQuiet());
    _ = takeAttentionFlagLocked();
    try std.testing.expect(isQuiet());
    endAttentionLocked();
}

test "input from another device goes through the same ring" {
    const std = @import("std");
    FakeUart.start();
    FakeUart.receive("1");
    for ("2\x133") |b| try std.testing.expect(receiveLocked(b));
    try std.testing.expect(takeAttentionFlagLocked());
    try std.testing.expectEqual(@as(?u8, '3'), tryReadAttentionKeyLocked());
    endAttentionLocked();
    try std.testing.expectEqual(@as(?u8, '1'), tryReadLocked());
    try std.testing.expectEqual(@as(?u8, '2'), tryReadLocked());
    for (0..RX_BUF_SIZE - 1) |_| try std.testing.expect(receiveLocked('x'));
    try std.testing.expect(!receiveLocked('y'));
    try std.testing.expect(receiveLocked(0x13));
    try std.testing.expect(takeAttentionFlagLocked());
}

test "the attention key is found when the receive ring is full" {
    const std = @import("std");
    FakeUart.start();
    const older: [RX_BUF_SIZE - 1]u8 = @splat('1');
    FakeUart.receive(&older);
    FakeUart.receive("\x13");
    try std.testing.expect(takeAttentionFlagLocked());
    try std.testing.expectEqual(@as(usize, older.len), inputBeforeAttentionLocked());
    try std.testing.expectEqual(@as(?u8, null), tryReadAttentionKeyLocked());
    FakeUart.receive("2");
    try std.testing.expectEqual(@as(?u8, '2'), tryReadAttentionKeyLocked());
    FakeUart.receive("L");
    try std.testing.expectEqual(@as(?u8, 'L'), tryReadAttentionKeyLocked());
    endAttentionLocked();
    for (0..older.len) |_| try std.testing.expectEqual(@as(?u8, '1'), tryReadLocked());
    try std.testing.expectEqual(@as(?u8, null), tryReadLocked());
}
