//! VirtIO 1.x over PCI, presented as the virtio-mmio version 2 register set,
//! so that `virtio_net.zig` and `virtio_blk.zig` serve both MMIO and PCI
//! (VirtIO 1.2, sections 4.1 and 4.2).

const std = @import("std");

pub const ConfigOps = struct {
    /// PCI configuration space of bus 0: 32-bit access, `offset` aligned.
    read: *const fn (devfn: u8, offset: u8) u32,
    write: *const fn (devfn: u8, offset: u8, val: u32) void,
    /// Kernel address of a device register block, or null if out of reach.
    mapMmio: *const fn (phys: u64, len: u32) ?usize,
};

pub const Error = error{ NoModernInterface, BarOutOfReach, NoInterruptLine };

pub const DeviceKind = enum(u32) {
    net = 1,
    blk = 2,
    rng = 4,
};

const VENDOR_VIRTIO: u16 = 0x1AF4;
const NET_TRANSITIONAL: u16 = 0x1000;
const NET_MODERN: u16 = 0x1041;
const BLK_TRANSITIONAL: u16 = 0x1001;
const BLK_MODERN: u16 = 0x1042;
const RNG_TRANSITIONAL: u16 = 0x1005;
const RNG_MODERN: u16 = 0x1044;

const CAP_VENDOR: u8 = 0x09;
const CFG_COMMON: u8 = 1;
const CFG_NOTIFY: u8 = 2;
const CFG_ISR: u8 = 3;
const CFG_DEVICE: u8 = 4;

// Common configuration structure.
const C_DEVICE_FEATURE_SELECT: usize = 0x00;
const C_DEVICE_FEATURE: usize = 0x04;
const C_DRIVER_FEATURE_SELECT: usize = 0x08;
const C_DRIVER_FEATURE: usize = 0x0C;
const C_DEVICE_STATUS: usize = 0x14;
const C_QUEUE_SELECT: usize = 0x16;
const C_QUEUE_SIZE: usize = 0x18;
const C_QUEUE_ENABLE: usize = 0x1C;
const C_QUEUE_NOTIFY_OFF: usize = 0x1E;
const C_QUEUE_DESC: usize = 0x20;
const C_QUEUE_DRIVER: usize = 0x28;
const C_QUEUE_DEVICE: usize = 0x30;

fn mmio(comptime T: type, addr: usize) *volatile T {
    return @ptrFromInt(addr);
}

/// Per-device VirtIO-PCI state translating virtio-mmio v2 accesses to PCI BARs.
pub const PciDevice = struct {
    common: usize = 0,
    notify: usize = 0,
    notify_mult: u32 = 0,
    isr: usize = 0,
    device: usize = 0,
    irq: u32 = 0,
    notify_addr: [2]usize = @splat(0),
    queue_sel: usize = 0,
    device_id: u32 = 0,

    pub fn readReg(self: *const PciDevice, offset: usize) u32 {
        return switch (offset) {
            0x000 => 0x74726976, // MagicValue
            0x004 => 2, // Version
            0x008 => self.device_id, // DeviceID: 1=net, 2=blk
            0x010 => mmio(u32, self.common + C_DEVICE_FEATURE).*,
            0x034 => mmio(u16, self.common + C_QUEUE_SIZE).*, // QueueNumMax
            0x044 => mmio(u16, self.common + C_QUEUE_ENABLE).*, // QueueReady
            0x060 => mmio(u8, self.isr).*, // InterruptStatus; reading also acknowledges
            0x070 => mmio(u8, self.common + C_DEVICE_STATUS).*,
            else => 0,
        };
    }

    pub fn writeReg(self: *PciDevice, offset: usize, val: u32) void {
        switch (offset) {
            0x014 => mmio(u32, self.common + C_DEVICE_FEATURE_SELECT).* = val,
            0x020 => mmio(u32, self.common + C_DRIVER_FEATURE).* = val,
            0x024 => mmio(u32, self.common + C_DRIVER_FEATURE_SELECT).* = val,
            0x030 => {
                self.queue_sel = val;
                mmio(u16, self.common + C_QUEUE_SELECT).* = @truncate(val);
            },
            0x038 => mmio(u16, self.common + C_QUEUE_SIZE).* = @truncate(val),
            0x044 => {
                const off = mmio(u16, self.common + C_QUEUE_NOTIFY_OFF).*;
                if (self.queue_sel < self.notify_addr.len) {
                    self.notify_addr[self.queue_sel] = self.notify + @as(usize, off) * self.notify_mult;
                }
                mmio(u16, self.common + C_QUEUE_ENABLE).* = @truncate(val);
            },
            0x050 => {
                if (val < self.notify_addr.len and self.notify_addr[val] != 0) {
                    mmio(u16, self.notify_addr[val]).* = @truncate(val); // QueueNotify
                }
            },
            0x064 => {}, // InterruptACK: done by the read
            0x070 => {
                mmio(u8, self.common + C_DEVICE_STATUS).* = @truncate(val);
                // A reset is complete when the status reads 0 (4.1.4.3.2).
                if (val == 0) while (mmio(u8, self.common + C_DEVICE_STATUS).* != 0) std.atomic.spinLoopHint();
            },
            0x080, 0x084 => mmio(u32, self.common + C_QUEUE_DESC + (offset - 0x080)).* = val,
            0x090, 0x094 => mmio(u32, self.common + C_QUEUE_DRIVER + (offset - 0x090)).* = val,
            0x0A0, 0x0A4 => mmio(u32, self.common + C_QUEUE_DEVICE + (offset - 0x0A0)).* = val,
            else => {},
        }
    }

    pub fn readConfigByte(self: *const PciDevice, offset: usize) u8 {
        return mmio(u8, self.device + (offset - 0x100)).*;
    }
};

fn matchesKind(dev_id: u16, kind: DeviceKind) bool {
    return switch (kind) {
        .net => dev_id == NET_TRANSITIONAL or dev_id == NET_MODERN,
        .blk => dev_id == BLK_TRANSITIONAL or dev_id == BLK_MODERN,
        .rng => dev_id == RNG_TRANSITIONAL or dev_id == RNG_MODERN,
    };
}

/// Scans bus 0 for all VirtIO PCI functions matching `kind`, enables each,
/// maps its capabilities, and stores them in `out`. Returns the count found.
pub fn probeKind(cfg: ConfigOps, kind: DeviceKind, out: []PciDevice) Error!usize {
    if (out.len == 0) return 0;

    var count: usize = 0;
    var devfn: usize = 0;
    while (devfn < 256) : (devfn += 1) {
        const df: u8 = @intCast(devfn);
        const id = cfg.read(df, 0);
        if (@as(u16, @truncate(id)) != VENDOR_VIRTIO) continue;
        const dev_id: u16 = @truncate(id >> 16);
        if (!matchesKind(dev_id, kind)) continue;

        cfg.write(df, 0x04, (cfg.read(df, 0x04) & 0xFFFF) | 0x0006); // memory, bus master
        var dev: PciDevice = .{ .device_id = @intFromEnum(kind) };
        try mapCapabilities(cfg, df, &dev);
        if (kind == .rng) { // asked by looking: its interrupt is off, the line may be shared
            cfg.write(df, 0x04, (cfg.read(df, 0x04) & 0xFFFF) | 0x0400);
            out[count] = dev;
            return count + 1;
        }
        // Interrupt line as the firmware routed it: 0xFF is none, and 0 to 2
        // belong to the timer, the keyboard and the cascade.
        const line = cfg.read(df, 0x3C) & 0xFF;
        if (line < 3 or line > 15) return error.NoInterruptLine;
        dev.irq = line;
        out[count] = dev;
        count += 1;
        if (count == out.len) break;
    }
    return count;
}

fn mapCapabilities(cfg: ConfigOps, df: u8, dev: *PciDevice) Error!void {
    dev.common = 0;
    dev.notify = 0;
    dev.isr = 0;
    dev.device = 0;
    var ptr: u8 = @truncate(cfg.read(df, 0x34) & 0xFC);
    var guard: usize = 0;
    while (ptr != 0 and guard < 48) : (guard += 1) {
        const head = cfg.read(df, ptr);
        if (@as(u8, @truncate(head)) == CAP_VENDOR) {
            const kind: u8 = @truncate(head >> 24);
            const slot: ?*usize = switch (kind) {
                CFG_COMMON => &dev.common,
                CFG_NOTIFY => &dev.notify,
                CFG_ISR => &dev.isr,
                CFG_DEVICE => &dev.device,
                else => null,
            };
            if (slot) |s| {
                const bar: u8 = @truncate(cfg.read(df, ptr + 4));
                if (s.* == 0 and bar <= 5) {
                    const offset = cfg.read(df, ptr + 8);
                    const length = cfg.read(df, ptr + 12);
                    s.* = cfg.mapMmio(barAddr(cfg, df, bar) + offset, length) orelse
                        return error.BarOutOfReach;
                    if (kind == CFG_NOTIFY) dev.notify_mult = cfg.read(df, ptr + 16);
                }
            }
        }
        ptr = @truncate((head >> 8) & 0xFC);
    }
    if (dev.common == 0 or dev.notify == 0 or dev.isr == 0 or dev.device == 0) {
        return error.NoModernInterface;
    }
}

fn barAddr(cfg: ConfigOps, df: u8, bar: u8) u64 {
    const reg: u8 = 0x10 + bar * 4;
    const lo = cfg.read(df, reg);
    var addr: u64 = lo & 0xFFFF_FFF0;
    if ((lo & 0x6) == 0x4 and bar < 5) addr |= @as(u64, cfg.read(df, reg + 4)) << 32;
    return addr;
}

// --- virtio-mmio register callbacks (`base` is `@intFromPtr(&PciDevice)`) ---

pub fn readReg(base: usize, offset: usize) u32 {
    const dev: *const PciDevice = @ptrFromInt(base);
    return dev.readReg(offset);
}

pub fn writeReg(base: usize, offset: usize, val: u32) void {
    const dev: *PciDevice = @ptrFromInt(base);
    dev.writeReg(offset, val);
}

pub fn readConfigByte(base: usize, offset: usize) u8 {
    const dev: *const PciDevice = @ptrFromInt(base);
    return dev.readConfigByte(offset);
}
