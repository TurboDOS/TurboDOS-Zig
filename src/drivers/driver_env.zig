//! What a driver of the interface in `driver_abi.zig` uses to reach the kernel, linked
//! in or in a file of its own.

const std = @import("std");
pub const abi = @import("driver_abi.zig");

/// Set by `OP_START`, before anything else is called.
pub var kernel: *const abi.Kernel = undefined;

/// A line for the user. The kernel puts the driver's name in front.
pub fn message(comptime fmt: []const u8, args: anytype) void {
    var buf: [100]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
    kernel.message(text.ptr, @intCast(text.len));
}

pub fn delayUs(us: u32) void {
    kernel.delayUs(us);
}

pub fn disableInterrupts() usize {
    return kernel.disableInterrupts();
}

pub fn restoreInterrupts(state: usize) void {
    kernel.restoreInterrupts(state);
}

pub fn virtToPhys(addr: usize) u64 {
    return kernel.virtToPhys(addr);
}

/// The PCI configuration of one device.
pub const Pci = struct {
    place: u32,

    pub fn read(self: Pci, offset: u8) u32 {
        return kernel.pciRead(self.place, offset);
    }

    pub fn write(self: Pci, offset: u8, val: u32) void {
        kernel.pciWrite(self.place, offset, val);
    }

    /// The physical address of the register block that the first one or two base
    /// address registers name. 0: the firmware has given it none.
    pub fn firstBlock(self: Pci) u64 {
        const bar = self.read(0x10);
        const low: u64 = bar & 0xFFFF_FFF0;
        return if (bar & 6 == 4) low | @as(u64, self.read(0x14)) << 32 else low;
    }

    /// Its interrupt line, or 0. Lines 0 to 2 are the timer, the keyboard and the
    /// cascade, and 0xFF is none.
    pub fn line(self: Pci) u8 {
        const n: u8 = @truncate(self.read(0x3C));
        return if (n >= 3 and n <= 15) n else 0;
    }

    /// Memory and bus master on, and the interrupt line on or off.
    pub fn enable(self: Pci, interrupts: bool) void {
        const off: u32 = if (interrupts) 0 else 0x0400;
        self.write(0x04, (self.read(0x04) & 0xFBFF) | 0x0006 | off);
    }
};
