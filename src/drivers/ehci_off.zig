//! Takes a USB 2 controller (EHCI) away from the BIOS and stops it. There is no
//! driver for it here, but the BIOS works with it by interrupts that no system
//! sees (SMI), for a stick or a USB keyboard. That must have ended before the
//! plugs of an Intel chipset move to the USB 3 controller, or the BIOS looks for
//! devices that are gone.
//! Written from the EHCI specification 1.0 (2.1.7, 2.2.4, 2.3, 5.1).

const std = @import("std");

const HCCPARAMS = 0x08;
const COMMAND = 0x00;
const STATUS = 0x04;
const INTERRUPTS = 0x08;
const CONFIG_FLAG = 0x40;
const RUN: u32 = 1 << 0;
const HALTED: u32 = 1 << 12;
const CAUSES: u32 = 0x3F;

const LEGACY = 1;
const BIOS_OWNS: u32 = 1 << 16;
const OS_OWNS: u32 = 1 << 24;

pub const Ops = struct {
    /// The controller's PCI configuration.
    read: *const fn (offset: u8) u32,
    write: *const fn (offset: u8, val: u32) void,
    /// Ticks of 1/50 s.
    delay: *const fn (ticks: u64) void,
};

/// `base`: its registers.
pub fn stop(base: usize, ops: Ops) void {
    const op = base + (reg(base).* & 0xFF);
    var at: u8 = @truncate(reg(base + HCCPARAMS).* >> 8);
    var had = false;
    for (0..16) |_| {
        if (at < 0x40) break;
        const cap = ops.read(at);
        if (cap & 0xFF == LEGACY) {
            had = cap & BIOS_OWNS != 0;
            takeOver(at, cap, ops);
        }
        at = @truncate(cap >> 8);
    }
    reg(op + INTERRUPTS).* = 0;
    reg(op + COMMAND).* &= ~RUN;
    for (0..5) |_| {
        if (reg(op + STATUS).* & HALTED != 0) break;
        ops.delay(1);
    }
    reg(op + STATUS).* = CAUSES;
    if (had) reg(op + CONFIG_FLAG).* = 0;
}

fn takeOver(at: u8, cap: u32, ops: Ops) void {
    if (cap & BIOS_OWNS != 0) {
        ops.write(at, cap | OS_OWNS);
        for (0..50) |_| {
            if (ops.read(at) & BIOS_OWNS == 0) break;
            ops.delay(1);
        } else ops.write(at, (cap | OS_OWNS) & ~BIOS_OWNS);
    }
    ops.write(at + 4, 0); // none of its SMIs any more
}

inline fn reg(addr: usize) *volatile u32 {
    return @ptrFromInt(addr);
}

const Fake = struct {
    var regs: [32]u32 = undefined;
    var legacy: u32 = 0;
    var smi: u32 = 0;
    var ticks: usize = 0;
    var gives = true;

    fn read(offset: u8) u32 {
        return if (offset == 0x68) legacy else smi;
    }
    fn write(offset: u8, val: u32) void {
        if (offset == 0x6C) {
            smi = val;
            return;
        }
        legacy = val;
    }
    fn delay(n: u64) void {
        ticks += n;
        if (gives and ticks == 3) legacy &= ~BIOS_OWNS;
        if (regs[8] & RUN == 0) regs[9] |= HALTED;
    }
};

test "the BIOS lets go, or is made to" {
    for ([_]bool{ true, false }) |gives| {
        Fake.regs = @splat(0);
        Fake.regs[0] = 0x0100_0020;
        Fake.regs[2] = 0x6800;
        Fake.regs[8] = RUN | 0x30;
        Fake.regs[8 + 16] = 1;
        Fake.legacy = BIOS_OWNS | LEGACY;
        Fake.smi = 0x2001;
        Fake.ticks = 0;
        Fake.gives = gives;
        stop(@intFromPtr(&Fake.regs), .{ .read = Fake.read, .write = Fake.write, .delay = Fake.delay });
        try std.testing.expectEqual(OS_OWNS | LEGACY, Fake.legacy);
        try std.testing.expectEqual(0, Fake.smi);
        try std.testing.expectEqual(0x30, Fake.regs[8]);
        try std.testing.expectEqual(0, Fake.regs[8 + 16]);
        try std.testing.expect(Fake.ticks < 60);
    }
}
