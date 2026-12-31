//! Finds serial ports on PCI cards (class 7, 16450 to 16950) whose registers are in I/O
//! space, one after the other in each I/O window of the card. `uart_comm.zig` sees which
//! are there.

const std = @import("std");
const virtio_pci = @import("virtio_pci.zig");

pub const ConfigOps = virtio_pci.ConfigOps;

pub const Found = struct {
    /// I/O address.
    port: u16,
    devfn: u8,
    /// Interrupt line as the firmware has set it, and pin (1 to 4).
    line: u8,
    pin: u8,
};

/// Where no firmware has given the cards their addresses.
pub const Window = struct {
    next: u32,
    end: u32,

    fn take(self: *Window, size: u32) ?u32 {
        const at = std.mem.alignForward(u32, self.next, size);
        if (at + size > self.end) return null;
        self.next = at + size;
        return at;
    }
};

const CLASS_SERIAL = 0x0700;
const PORT_SIZE = 8;
/// In one window. A larger one is for something else.
const MAX_PORTS = 8;

/// Ports on bus 0. Returns how many are in `out`.
pub fn find(cfg: ConfigOps, window: ?*Window, out: []Found) usize {
    var count: usize = 0;
    for (0..256) |i| {
        const df: u8 = @intCast(i);
        const id: u16 = @truncate(cfg.read(df, 0));
        if (id == 0xFFFF or id == 0) continue;
        const class = cfg.read(df, 0x08);
        // Programming interfaces 0 to 6 are the 16450 to the 16950.
        if (class >> 16 != CLASS_SERIAL or class >> 8 & 0xFF > 6) continue;
        const irq = cfg.read(df, 0x3C);
        const command = cfg.read(df, 0x04) & 0xFFFF;
        // The card answers nowhere while the addresses change.
        cfg.write(df, 0x04, command & ~@as(u32, 3));
        const first = count;
        for (0..6) |n| {
            const reg: u8 = @intCast(0x10 + 4 * n);
            var bar = cfg.read(df, reg);
            cfg.write(df, reg, 0xFFFF_FFFF);
            const mask = cfg.read(df, reg);
            cfg.write(df, reg, bar);
            if (mask & 1 == 0) continue;
            // The upper half can be fixed at 0.
            const size = ~((mask & 0xFFFC) | 0xFFFF_0000) + 1;
            if (size < PORT_SIZE) continue;
            if (window) |w| {
                bar = (w.take(size) orelse continue) | 1;
                cfg.write(df, reg, bar);
            }
            const base = bar & 0xFFFC;
            if (base == 0) continue;
            for (0..@min(size / PORT_SIZE, MAX_PORTS)) |k| {
                if (count == out.len) break;
                out[count] = .{ .port = @intCast(base + k * PORT_SIZE), .devfn = df, .line = @truncate(irq), .pin = @truncate(irq >> 8) };
                count += 1;
            }
        }
        // With I/O and its interrupt, if it has a port.
        cfg.write(df, 0x04, if (count > first) (command & 0xFBFF) | 1 else command);
    }
    return count;
}

/// A bus for the tests with a card for three ports, at slot 3.
const Fake = struct {
    var regs: [16]u32 = undefined;

    fn begin(bars: [3]u32) ConfigOps {
        regs = @splat(0);
        regs[0] = 0x0003_1B36;
        regs[1] = 2;
        regs[2] = 0x0700_0201;
        regs[4..7].* = bars;
        regs[15] = 0x0000_010B;
        return .{ .read = read, .write = write, .mapMmio = map };
    }
    fn read(df: u8, offset: u8) u32 {
        return if (df == 3 << 3) regs[offset / 4] else 0xFFFF_FFFF;
    }
    fn write(df: u8, offset: u8, val: u32) void {
        if (df != 3 << 3) return;
        const i = offset / 4;
        if (i >= 4 and i < 10) std.debug.assert(regs[1] & 3 == 0);
        // Bar 0: 8 I/O addresses. Bar 1: 16. Bar 2: memory.
        regs[i] = switch (i) {
            4 => val & 0xFFFF_FFF8 | 1,
            5 => val & 0xFFFF_FFF0 | 1,
            6 => val & 0xFFFF_F000,
            7, 8, 9 => 0,
            else => val,
        };
    }
    fn map(_: u64, _: u32) ?usize {
        return null;
    }
};

test "the ports of a card, with and without firmware" {
    var found: [4]Found = undefined;
    try std.testing.expectEqual(3, find(Fake.begin(.{ 0xC009, 0xC011, 0xFEBF_0000 }), null, &found));
    try std.testing.expectEqual(Found{ .port = 0xC018, .devfn = 24, .line = 11, .pin = 1 }, found[2]);
    try std.testing.expectEqual([_]u32{ 0xC009, 0xC011, 0xFEBF_0000 }, Fake.regs[4..7].*);
    try std.testing.expectEqual(3, Fake.regs[1]);

    var window: Window = .{ .next = 0x1000, .end = 0x1020 };
    try std.testing.expectEqual(3, find(Fake.begin(.{ 1, 1, 0 }), &window, &found));
    try std.testing.expectEqual(0x1010, found[1].port);
    try std.testing.expectEqual(0x1011, Fake.regs[5]);
    // Nothing is left.
    try std.testing.expectEqual(0, find(Fake.begin(.{ 1, 1, 0 }), &window, &found));
}
