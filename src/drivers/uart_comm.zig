//! Serial ports with a chip of the 16450 family, as comm channels (`COMUART`): any
//! number of them, besides the one that the console has (`uart16550.zig`).
//!
//! The chip is found by looking (`identify`): 16450 without a FIFO, 16550A with 16
//! bytes, 16650 and later ones with an EFR register, which get the use of 32, and
//! 16750 with 64. The last two stop and start with CTS and RTS by themselves; for the
//! others the driver does it.
//!
//! The board says where ports can be (`add`), and calls `handleInterrupt` and `tick`.
//! 8086 Implementor's Guide, section 5, "Comm Driver".

const std = @import("std");
const comm = @import("comm.zig");

pub const PORTS = 8;

const REG_DATA = 0; // RBR, THR; DLL with DLAB
const REG_IER = 1; // DLM with DLAB
const REG_IIR = 2; // read
const REG_FCR = 2; // write
const REG_EFR = 2; // 16650, with LCR = LCR_EFR
const REG_LCR = 3;
const REG_MCR = 4;
const REG_LSR = 5;
const REG_MSR = 6;

const IER_RX = 0x01;
const IER_TX = 0x02;
const IER_MODEM = 0x08;
const IIR_NONE = 0x01;
const IIR_64 = 0x20;
const FCR_ON = 0x01;
const FCR_CLEAR = 0x06;
const FCR_64 = 0x20;
/// Interrupt with 8 of 16 bytes, 24 of 32 (16650) or 32 of 64 (16750).
const FCR_TRIGGER = 0x80;
const LCR_8N1 = 0x03;
const LCR_DLAB = 0x80;
const LCR_EFR = 0xBF;
const MCR_DTR = 0x01;
const MCR_RTS = 0x02;
/// Lets the interrupt out on a PC.
const MCR_OUT2 = 0x08;
const MCR_LOOP = 0x10;
const MCR_AUTO = 0x20; // 16750
const EFR_ENHANCED = 0x10;
const EFR_AUTO = 0xC0;
const LSR_DATA = 0x01;
const LSR_BREAK = 0x10;
const LSR_ROOM = 0x20;
const LSR_EMPTY = 0x40;

const RTS = 0x80;
const DTR = 0x40;
const CTS = 0x80;

/// With less room than this for input, RTS goes off, and on again with the other.
const ROOM_LOW = 256;
const ROOM_HIGH = 512;
/// Most times that one interrupt looks at a port, so that a broken one can't hold
/// the machine.
const MAX_LOOKS = 64;

pub const Ops = struct {
    disable: *const fn () usize,
    restore: *const fn (usize) void,
};

pub const Kind = enum { @"16450", @"16550A", @"16650", @"16750" };

pub const Place = struct {
    base: usize,
    irq: u32,
    /// For registers that are not in memory.
    read: ?*const fn (base: usize, offset: usize) u8 = null,
    write: ?*const fn (base: usize, offset: usize, val: u8) void = null,
    /// The interrupt line is seen only when it goes on (ISA).
    edge: bool = false,
};

const Port = struct {
    place: Place,
    kind: Kind,
    rate: u8 = comm.RATE_9600,
    /// For when all output has gone out.
    new_rate: ?u8 = null,
    controls: u8 = RTS | DTR,
    signals: u8 = 0,
    rx_full: bool = false,
    /// The chip still sends. It has no interrupt for the end of that, so `tick` looks.
    sending: bool = false,
    ier: u8 = IER_RX | IER_MODEM,
    rx: comm.Ring(1024) = .{},
    tx: comm.Ring(512) = .{},

    fn get(p: *const Port, reg: usize) u8 {
        return regRead(&p.place, reg);
    }

    fn set(p: *const Port, reg: usize, val: u8) void {
        regWrite(&p.place, reg, val);
    }

    fn handshake(p: *const Port) bool {
        return p.rate & comm.RATE_CTS != 0;
    }

    fn setControls(p: *const Port) void {
        var mcr: u8 = MCR_OUT2;
        if (p.controls & DTR != 0) mcr |= MCR_DTR;
        if (p.controls & RTS != 0 and !p.rx_full) mcr |= MCR_RTS;
        if (p.kind == .@"16750" and p.handshake()) mcr |= MCR_AUTO;
        p.set(REG_MCR, mcr);
    }

    fn setRate(p: *Port, rate: u8) void {
        p.rate = rate;
        p.new_rate = null;
        // 1.8432 MHz / 16, the clock that all of them have had since the PC.
        const baud = comm.bauds[rate & 0x0F];
        const divisor: u16 = @intCast((115200 + baud / 2) / baud);
        p.set(REG_LCR, LCR_8N1 | LCR_DLAB);
        p.set(REG_DATA, @truncate(divisor));
        p.set(REG_IER, @truncate(divisor >> 8));
        if (p.kind == .@"16650") {
            p.set(REG_LCR, LCR_EFR);
            p.set(REG_EFR, EFR_ENHANCED | if (p.handshake()) @as(u8, EFR_AUTO) else 0);
        }
        p.set(REG_LCR, LCR_8N1);
        if (!p.handshake()) p.rx_full = false;
        p.setControls();
    }

    /// The other side doesn't want more now.
    fn held(p: *const Port) bool {
        if (p.kind == .@"16650" or p.kind == .@"16750") return false; // the chip stops
        return p.handshake() and p.signals & CTS == 0;
    }

    fn lookAtSignals(p: *Port) bool {
        const msr = p.get(REG_MSR);
        const now = (msr & 0x10) << 3 | (msr & 0x20) << 1 | (msr & 0x80) >> 2 | (msr & 0x40) >> 2;
        defer p.signals = now;
        return now != p.signals;
    }

    /// Does all that there is to do. Tells whether something has changed for a program.
    fn serve(p: *Port) bool {
        var changed = p.lookAtSignals();
        for (0..1024) |_| {
            const lsr = p.get(REG_LSR);
            if (lsr & LSR_DATA == 0) break;
            if (lsr == 0xFF) break; // the card has gone
            if (p.stopped()) break;
            const byte = p.get(REG_DATA);
            // A break comes as a 0 that nobody has sent.
            if (lsr & LSR_BREAK != 0) continue;
            if (p.rate & comm.RATE_NO_INPUT != 0 or p.rx.room() == 0) continue;
            p.rx.put(byte);
            changed = true;
            if (p.handshake() and !p.rx_full and p.rx.room() < ROOM_LOW) {
                p.rx_full = true;
                p.setControls();
            }
        }
        return p.fill() or changed;
    }

    /// What comes now stays in the chip, until somebody reads. RTS is off.
    fn stopped(p: *const Port) bool {
        return p.rx_full and p.rx.room() == 0 and p.rate & comm.RATE_NO_INPUT == 0;
    }

    /// Gives the chip what it has room for.
    fn fill(p: *Port) bool {
        var some = false;
        if (p.tx.len() > 0 and !p.held() and p.get(REG_LSR) & LSR_ROOM != 0) {
            // The transmitter tells when it has room for so many.
            const room: usize = switch (p.kind) {
                .@"16450" => 1,
                .@"16550A", .@"16650" => 16,
                .@"16750" => 64,
            };
            for (0..@min(room, p.tx.len())) |_| p.set(REG_DATA, p.tx.get());
            some = true;
            p.sending = true;
        }
        const ier: u8 = (if (p.stopped()) @as(u8, 0) else IER_RX) | IER_MODEM | if (p.tx.len() > 0 and !p.held()) @as(u8, IER_TX) else 0;
        if (ier != p.ier) {
            p.ier = ier;
            p.set(REG_IER, ier);
        }
        return some;
    }

    /// Is all output on the line? Then a new rate can begin.
    fn lookIfSent(p: *Port) bool {
        const was = p.sending;
        if (p.sending and p.get(REG_LSR) & LSR_EMPTY != 0) p.sending = false;
        if (p.new_rate) |rate| {
            // While CTS is off, it can take for ever.
            const blocked = p.handshake() and p.signals & CTS == 0;
            if (blocked or (p.tx.len() == 0 and !p.sending)) {
                p.setRate(rate);
                _ = p.fill(); // without the handshake, CTS holds nothing back
                return true;
            }
        }
        return was and !p.sending;
    }
};

var ops: Ops = undefined;
var ports: [PORTS]?Port = @splat(null);

fn regRead(place: *const Place, reg: usize) u8 {
    if (place.read) |f| return f(place.base, reg);
    return @as(*volatile u8, @ptrFromInt(place.base + reg)).*;
}

fn regWrite(place: *const Place, reg: usize, val: u8) void {
    if (place.write) |f| return f(place.base, reg, val);
    @as(*volatile u8, @ptrFromInt(place.base + reg)).* = val;
}

pub fn init(platform_ops: Ops) void {
    ops = platform_ops;
    ports = @splat(null);
}

/// Null: there is no such chip.
fn identify(place: *const Place) ?Kind {
    regWrite(place, REG_LCR, LCR_8N1);
    regWrite(place, REG_IER, 0);
    if (regRead(place, REG_IER) != 0) return null;
    // Its outputs come back as its inputs: OUT2 as DCD, RTS as CTS.
    regWrite(place, REG_MCR, MCR_LOOP | MCR_OUT2 | MCR_RTS);
    const back = regRead(place, REG_MSR) & 0xF0;
    regWrite(place, REG_MCR, 0);
    if (back != 0x90) return null;

    regWrite(place, REG_FCR, FCR_ON);
    if (regRead(place, REG_IIR) >> 6 != 3) {
        // Also the first 16550, whose FIFO doesn't work.
        regWrite(place, REG_FCR, 0);
        return .@"16450";
    }
    // Without an EFR this is IIR, with its two bits for the FIFO. Another system can have
    // set the EFR; without one, the 0 goes to FCR.
    regWrite(place, REG_LCR, LCR_EFR);
    regWrite(place, REG_EFR, 0);
    regWrite(place, REG_LCR, LCR_8N1);
    regWrite(place, REG_FCR, FCR_ON);
    regWrite(place, REG_LCR, LCR_EFR);
    const efr = regRead(place, REG_EFR);
    regWrite(place, REG_LCR, LCR_8N1);
    if (efr == 0) return .@"16650";
    regWrite(place, REG_LCR, LCR_8N1 | LCR_DLAB);
    regWrite(place, REG_FCR, FCR_ON | FCR_64);
    const big = regRead(place, REG_IIR) & IIR_64 != 0;
    if (!big) regWrite(place, REG_FCR, FCR_ON);
    regWrite(place, REG_LCR, LCR_8N1);
    return if (big) .@"16750" else .@"16550A";
}

/// Is there a port at `place`? Then it is channel `channel`. Interrupts are off, and the
/// board enables this one.
pub fn add(channel: usize, place: Place) bool {
    if (channel >= PORTS or ports[channel] != null) return false;
    const kind = identify(&place) orelse return false;
    ports[channel] = .{ .place = place, .kind = kind };
    const p = &ports[channel].?;
    if (kind != .@"16450") {
        // The size only changes while DLAB is on.
        p.set(REG_LCR, LCR_8N1 | LCR_DLAB);
        p.set(REG_FCR, FCR_ON | FCR_CLEAR | FCR_TRIGGER | if (kind == .@"16750") @as(u8, FCR_64) else 0);
    }
    p.setRate(p.rate);
    _ = p.get(REG_LSR);
    _ = p.get(REG_DATA);
    _ = p.lookAtSignals();
    p.set(REG_IER, p.ier);
    return true;
}

pub fn usesIrq(irq: u32) bool {
    for (ports) |port| if (port) |p| if (p.place.irq == irq) return true;
    return false;
}

/// True: something has changed on a channel.
pub fn handleInterrupt(irq: u32) bool {
    var changed = false;
    for (&ports) |*port| if (port.*) |*p| if (p.place.irq == irq) {
        for (0..MAX_LOOKS) |_| {
            if (p.get(REG_IIR) & IIR_NONE != 0) break;
            changed = p.serve() or changed;
        }
        if (p.place.edge) {
            // Drop the line, so that what came in meanwhile raises it again.
            p.set(REG_IER, 0);
            p.set(REG_IER, p.ier);
        }
    };
    return changed;
}

/// With each tick of the clock.
pub fn tick() bool {
    var changed = false;
    for (&ports) |*port| if (port.*) |*p| {
        changed = p.lookIfSent() or changed;
        // If an interrupt of the transmitter got lost.
        if (p.tx.len() > 0) changed = p.fill() or changed;
        // Of two ISA ports on one line, one can hide the request of the other.
        if (p.place.edge and shared(p)) changed = p.serve() or changed;
    };
    return changed;
}

/// The console can be the other one (COM1, with COM3).
fn shared(p: *const Port) bool {
    if (p.place.irq == console_irq) return true;
    for (&ports) |*other| if (other.*) |*o| if (o != p and o.place.irq == p.place.irq) return true;
    return false;
}

pub var console_irq: ?u32 = null;

// The kernel's comm channels. None of these waits.

pub fn state(channel: usize) comm.State {
    if (channel >= PORTS) return .{};
    const irq = ops.disable();
    defer ops.restore(irq);
    const p = if (ports[channel]) |*p| p else return .{};
    return .{
        .present = true,
        .settled = p.new_rate == null,
        .input = p.rx.len() > 0,
        .room = p.tx.room() > 0,
        // The chip doesn't tell how many it still has.
        .unsent = p.tx.len() + @intFromBool(p.sending),
        .rate = p.rate,
        .signals = p.signals,
    };
}

pub fn read(channel: usize) ?u8 {
    if (channel >= PORTS) return null;
    const irq = ops.disable();
    defer ops.restore(irq);
    const p = if (ports[channel]) |*p| p else return null;
    if (p.rx.len() == 0) return null;
    const byte = p.rx.get();
    if (p.rx_full and p.rx.room() >= ROOM_HIGH) {
        p.rx_full = false;
        p.setControls();
        _ = p.fill();
    }
    return byte;
}

/// False: there is no room.
pub fn write(channel: usize, byte: u8) bool {
    if (channel >= PORTS) return false;
    const irq = ops.disable();
    defer ops.restore(irq);
    const p = if (ports[channel]) |*p| p else return false;
    if (p.tx.room() == 0) return false;
    p.tx.put(byte);
    _ = p.fill();
    return true;
}

/// Before, the channel has to be settled and all output taken. What the chip still has
/// goes out first.
pub fn setRate(channel: usize, rate: u8) void {
    if (channel >= PORTS) return;
    const irq = ops.disable();
    defer ops.restore(irq);
    const p = if (ports[channel]) |*p| p else return;
    p.new_rate = rate & ~@as(u8, comm.RATE_UNUSED);
    _ = p.lookIfSent();
}

pub fn setControls(channel: usize, controls: u8) void {
    if (channel >= PORTS) return;
    const irq = ops.disable();
    defer ops.restore(irq);
    const p = if (ports[channel]) |*p| p else return;
    p.controls = controls & (RTS | DTR);
    p.setControls();
}

/// A chip for the tests.
const Fake = struct {
    kind: ?Kind = .@"16550A",
    ier: u8 = 0,
    lcr: u8 = 0,
    mcr: u8 = 0,
    fcr: u8 = 0,
    efr: u8 = 0,
    divisor: [2]u8 = .{ 0, 0 },
    /// CTS, DSR, DCD.
    msr: u8 = 0xB0,
    lsr: u8 = LSR_ROOM | LSR_EMPTY,
    input: []const u8 = "",
    out: comm.Ring(4096) = .{},
    burst: usize = 0,

    var chips: [2]Fake = undefined;

    fn begin(kind: ?Kind) *Fake {
        chips = @splat(.{ .kind = kind });
        console_irq = null;
        init(.{ .disable = off, .restore = on });
        return &chips[0];
    }
    fn placeOf(n: usize) Place {
        return .{ .base = n, .irq = 3, .read = readReg, .write = writeReg, .edge = true };
    }
    fn off() usize {
        return 0;
    }
    fn on(_: usize) void {}

    fn readReg(base: usize, reg: usize) u8 {
        const c = &chips[base];
        const kind = c.kind orelse return 0xFF;
        return switch (reg) {
            REG_DATA => blk: {
                if (c.input.len == 0) break :blk 0;
                defer c.input = c.input[1..];
                break :blk c.input[0];
            },
            REG_IER => c.ier,
            REG_IIR => blk: {
                if (kind == .@"16650" and c.lcr == LCR_EFR) break :blk c.efr;
                const fifo: u8 = if (kind != .@"16450" and c.fcr & FCR_ON != 0) 0xC0 else 0;
                const big: u8 = if (kind == .@"16750") c.fcr & FCR_64 else 0;
                const pending = (c.ier & IER_RX != 0 and c.input.len > 0) or (c.ier & IER_TX != 0 and c.lsr & LSR_ROOM != 0);
                break :blk fifo | big | @intFromBool(!pending);
            },
            REG_LSR => c.lsr | @intFromBool(c.input.len > 0),
            REG_MSR => if (c.mcr & MCR_LOOP != 0)
                (c.mcr & MCR_OUT2) << 4 | (c.mcr & MCR_RTS) << 3
            else
                c.msr,
            else => 0,
        };
    }

    fn writeReg(base: usize, reg: usize, val: u8) void {
        const c = &chips[base];
        const kind = c.kind orelse return;
        const dlab = c.lcr & LCR_DLAB != 0;
        switch (reg) {
            REG_DATA => if (dlab) {
                c.divisor[0] = val;
            } else {
                c.out.put(val);
                c.burst += 1;
                c.lsr = 0;
            },
            REG_IER => if (dlab) {
                c.divisor[1] = val;
            } else {
                c.ier = val;
            },
            REG_FCR => if (kind == .@"16650" and c.lcr == LCR_EFR) {
                c.efr = val;
            } else {
                c.fcr = if (dlab) val else val & ~@as(u8, FCR_64);
            },
            REG_LCR => c.lcr = val,
            REG_MCR => c.mcr = val,
            else => {},
        }
    }

    /// The chip has sent all of it.
    fn sendAll(c: *Fake) void {
        c.burst = 0;
        c.lsr = LSR_ROOM | LSR_EMPTY;
        _ = handleInterrupt(3);
    }
};

test "each chip is known, and gets as much as it can take" {
    for ([_]struct { Kind, usize }{ .{ .@"16450", 1 }, .{ .@"16550A", 16 }, .{ .@"16650", 16 }, .{ .@"16750", 64 } }) |case| {
        const c = Fake.begin(case[0]);
        try std.testing.expect(add(2, Fake.placeOf(0)));
        try std.testing.expectEqual(case[0], ports[2].?.kind);
        try std.testing.expect(state(2).present and !state(0).present);
        try std.testing.expectEqual([2]u8{ 12, 0 }, c.divisor);
        try std.testing.expectEqual(MCR_OUT2 | MCR_DTR | MCR_RTS, c.mcr);
        for (0..200) |i| try std.testing.expect(write(2, @truncate(i)));
        c.sendAll();
        try std.testing.expectEqual(case[1], c.burst);
        while (c.out.len() < 200) c.sendAll();
        c.sendAll();
        try std.testing.expectEqual(IER_RX | IER_MODEM, c.ier);
        for (0..200) |i| try std.testing.expectEqual(@as(u8, @truncate(i)), c.out.get());
    }
    _ = Fake.begin(null);
    try std.testing.expect(!add(0, Fake.placeOf(0)));
    try std.testing.expect(!write(0, 'x'));
}

test "CTS holds the output, by the driver or by the chip" {
    var c = Fake.begin(.@"16550A");
    _ = add(0, Fake.placeOf(0));
    setRate(0, comm.RATE_CTS | 2);
    try std.testing.expectEqual([2]u8{ 1, 0 }, c.divisor);
    c.msr = 0;
    _ = tick();
    c.ier |= IER_RX;
    c.input = "x";
    try std.testing.expect(handleInterrupt(3));
    try std.testing.expect(write(0, 'a'));
    c.sendAll();
    try std.testing.expectEqual(0, c.out.len());
    // No interrupt that would come again and again.
    try std.testing.expectEqual(0, c.ier & IER_TX);
    c.msr = 0x10;
    c.input = "y";
    _ = handleInterrupt(3);
    try std.testing.expectEqual('a', c.out.get());

    c = Fake.begin(.@"16650");
    _ = add(0, Fake.placeOf(0));
    setRate(0, comm.RATE_CTS | 2);
    try std.testing.expectEqual(EFR_ENHANCED | EFR_AUTO, c.efr);
    c = Fake.begin(.@"16750");
    _ = add(0, Fake.placeOf(0));
    setRate(0, comm.RATE_CTS | 2);
    try std.testing.expect(c.mcr & MCR_AUTO != 0);
}

test "RTS goes off before the input is full, and on again" {
    const c = Fake.begin(.@"16550A");
    _ = add(0, Fake.placeOf(0));
    setRate(0, comm.RATE_CTS | 14);
    const text: [900]u8 = @splat('t');
    c.input = &text;
    _ = handleInterrupt(3);
    try std.testing.expectEqual(0, c.mcr & MCR_RTS);
    for (0..text.len) |_| try std.testing.expectEqual('t', read(0).?);
    try std.testing.expectEqual(null, read(0));
    try std.testing.expect(c.mcr & MCR_RTS != 0);
}

test "a new rate waits for the last character" {
    const c = Fake.begin(.@"16550A");
    _ = add(0, Fake.placeOf(0));
    _ = write(0, 'a');
    c.lsr = LSR_ROOM;
    setRate(0, 15);
    try std.testing.expect(!state(0).settled and state(0).rate == 14);
    try std.testing.expect(!tick() and state(0).unsent == 1);
    c.lsr = LSR_ROOM | LSR_EMPTY;
    try std.testing.expect(tick());
    try std.testing.expect(state(0).settled and state(0).rate == 15);
    try std.testing.expectEqual([2]u8{ 6, 0 }, c.divisor);
}

test "two ISA ports on one line both get served" {
    _ = Fake.begin(.@"16550A");
    _ = add(0, Fake.placeOf(0));
    _ = add(1, Fake.placeOf(1));
    Fake.chips[1].input = "b";
    // Its request was hidden, so there is no interrupt.
    try std.testing.expect(tick());
    try std.testing.expectEqual('b', read(1).?);
    try std.testing.expectEqual(0x80 | 0x40 | 0x20, state(1).signals);
}

test "with the handshake, no input is lost when nobody reads" {
    const c = Fake.begin(.@"16550A");
    _ = add(0, Fake.placeOf(0));
    setRate(0, comm.RATE_CTS | 14);
    var text: [1100]u8 = undefined;
    for (&text, 0..) |*b, i| b.* = @truncate(i *% 7);
    c.input = &text;
    _ = handleInterrupt(3);
    try std.testing.expectEqual(text.len - 1024, c.input.len);
    try std.testing.expectEqual(0, c.ier & IER_RX);
    for (text) |b| {
        if (c.ier & IER_RX != 0) _ = handleInterrupt(3);
        try std.testing.expectEqual(b, read(0) orelse return error.Lost);
    }
    try std.testing.expect(c.mcr & MCR_RTS != 0);
    // Input that is switched off doesn't stop anything.
    c.input = &text;
    _ = handleInterrupt(3);
    setRate(0, comm.RATE_CTS | comm.RATE_NO_INPUT | 14);
    _ = handleInterrupt(3);
    try std.testing.expectEqual(0, c.input.len);
}

test "output held by CTS goes out when a new rate has no handshake" {
    const c = Fake.begin(.@"16550A");
    _ = add(0, Fake.placeOf(0));
    setRate(0, comm.RATE_CTS | 14);
    c.msr = 0;
    c.input = "x";
    _ = handleInterrupt(3);
    _ = write(0, 'a');
    setRate(0, 14);
    _ = tick();
    _ = handleInterrupt(3);
    try std.testing.expectEqual(1, c.out.len());
}

test "a 16650 whose EFR is in use is known" {
    const c = Fake.begin(.@"16650");
    c.efr = EFR_ENHANCED;
    _ = add(0, Fake.placeOf(0));
    try std.testing.expectEqual(Kind.@"16650", ports[0].?.kind);
}
