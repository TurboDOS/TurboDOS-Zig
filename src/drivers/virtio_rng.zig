//! VirtIO entropy device (VirtIO 1.2, section 5.4), over virtio-mmio version 2 or
//! PCI (`virtio_pci.zig`): random bytes from the host.
//!
//! The device may take its time, so nobody waits for it, and it needs no interrupt:
//! one request is always on its way or done, and `take` looks if it is.

const std = @import("std");
const dtb = @import("dtb.zig");

pub const PlatformOps = struct {
    fenceIo: *const fn () void,
    readReg: ?*const fn (base: usize, offset: usize) u32 = null,
    writeReg: ?*const fn (base: usize, offset: usize, val: u32) void = null,
    /// Set where kernel addresses differ from physical ones.
    virtToPhys: ?*const fn (virt: usize) u64 = null,
};

pub const LEN = 32;

const VIRTIO_MAGIC: u32 = 0x74726976;
const VIRTIO_VERSION_MODERN: u32 = 2;
const VIRTIO_DEV_RNG: u32 = 4;

const REG_MAGIC_VALUE: usize = 0x000;
const REG_VERSION: usize = 0x004;
const REG_DEVICE_ID: usize = 0x008;
const REG_DEVICE_FEATURES: usize = 0x010;
const REG_DEVICE_FEATURES_SEL: usize = 0x014;
const REG_DRIVER_FEATURES: usize = 0x020;
const REG_DRIVER_FEATURES_SEL: usize = 0x024;
const REG_QUEUE_SEL: usize = 0x030;
const REG_QUEUE_NUM_MAX: usize = 0x034;
const REG_QUEUE_NUM: usize = 0x038;
const REG_QUEUE_READY: usize = 0x044;
const REG_QUEUE_NOTIFY: usize = 0x050;
const REG_STATUS: usize = 0x070;
const REG_QUEUE_DESC_LOW: usize = 0x080;
const REG_QUEUE_DRIVER_LOW: usize = 0x090;
const REG_QUEUE_DEVICE_LOW: usize = 0x0A0;

const STATUS_ACKNOWLEDGE: u32 = 1;
const STATUS_DRIVER: u32 = 2;
const STATUS_DRIVER_OK: u32 = 4;
const STATUS_FEATURES_OK: u32 = 8;
const STATUS_FAILED: u32 = 128;

const FEATURE_VERSION_1: u32 = 1; // bit 32
const DESC_WRITE: u16 = 2;
const AVAIL_NO_INTERRUPT: u16 = 1;

const QUEUE_SIZE = 2;

const Queue = extern struct {
    desc: [QUEUE_SIZE]extern struct { addr: u64, len: u32, flags: u16, next: u16 } align(16),
    avail: extern struct { flags: u16, idx: u16, ring: [QUEUE_SIZE]u16, used_event: u16 } align(4),
    used: extern struct {
        flags: u16,
        idx: u16,
        ring: [QUEUE_SIZE]extern struct { id: u32, len: u32 },
        avail_event: u16,
    } align(4),
};

var queue: Queue align(64) = std.mem.zeroes(Queue);
var device_buf: [LEN]u8 align(64) = @splat(0);
var ops: PlatformOps = undefined;
/// 0: no device.
var base: usize = 0;
var used_seen: u16 = 0;
/// What has come so far. The device may give less than it was asked for.
var pool: [LEN]u8 = @splat(0);
var pool_len: usize = 0;

fn regRead(at: usize, offset: usize) u32 {
    if (ops.readReg) |f| return f(at, offset);
    return @as(*const volatile u32, @ptrFromInt(at + offset)).*;
}

fn regWrite(at: usize, offset: usize, val: u32) void {
    if (ops.writeReg) |f| return f(at, offset, val);
    @as(*volatile u32, @ptrFromInt(at + offset)).* = val;
}

fn writeAddress(at: usize, offset: usize, ptr: anytype) void {
    const phys = physAddr(ptr);
    regWrite(at, offset, @truncate(phys));
    regWrite(at, offset + 4, @truncate(phys >> 32));
}

fn physAddr(ptr: anytype) u64 {
    const virt = @intFromPtr(ptr);
    return if (ops.virtToPhys) |f| f(virt) else virt;
}

/// Takes the first entropy device into use. False: there is none, or none that works.
pub fn init(info: *const dtb.DtbInfo, platform_ops: PlatformOps) bool {
    ops = platform_ops;
    base = 0;
    for (info.virtio_mmio[0..info.virtio_mmio_count]) |slot| {
        if (slot.base == 0 or regRead(slot.base, REG_MAGIC_VALUE) != VIRTIO_MAGIC) continue;
        if (regRead(slot.base, REG_DEVICE_ID) != VIRTIO_DEV_RNG) continue;
        if (regRead(slot.base, REG_VERSION) != VIRTIO_VERSION_MODERN) continue;
        if (start(slot.base)) return true;
        regWrite(slot.base, REG_STATUS, STATUS_FAILED);
    }
    return false;
}

fn start(at: usize) bool {
    regWrite(at, REG_STATUS, 0);
    ops.fenceIo();
    var status = STATUS_ACKNOWLEDGE | STATUS_DRIVER;
    regWrite(at, REG_STATUS, status);

    regWrite(at, REG_DEVICE_FEATURES_SEL, 1);
    if (regRead(at, REG_DEVICE_FEATURES) & FEATURE_VERSION_1 == 0) return false;
    regWrite(at, REG_DRIVER_FEATURES_SEL, 0);
    regWrite(at, REG_DRIVER_FEATURES, 0);
    regWrite(at, REG_DRIVER_FEATURES_SEL, 1);
    regWrite(at, REG_DRIVER_FEATURES, FEATURE_VERSION_1);
    status |= STATUS_FEATURES_OK;
    regWrite(at, REG_STATUS, status);
    ops.fenceIo();
    if (regRead(at, REG_STATUS) & STATUS_FEATURES_OK == 0) return false;

    regWrite(at, REG_QUEUE_SEL, 0);
    if (regRead(at, REG_QUEUE_READY) != 0 or regRead(at, REG_QUEUE_NUM_MAX) < QUEUE_SIZE) return false;
    queue = std.mem.zeroes(Queue);
    queue.desc[0] = .{ .addr = physAddr(&device_buf), .len = LEN, .flags = DESC_WRITE, .next = 0 };
    queue.avail.flags = AVAIL_NO_INTERRUPT;
    used_seen = 0;
    pool_len = 0;
    regWrite(at, REG_QUEUE_NUM, QUEUE_SIZE);
    writeAddress(at, REG_QUEUE_DESC_LOW, &queue.desc);
    writeAddress(at, REG_QUEUE_DRIVER_LOW, &queue.avail);
    writeAddress(at, REG_QUEUE_DEVICE_LOW, &queue.used);
    ops.fenceIo();
    regWrite(at, REG_QUEUE_READY, 1);
    regWrite(at, REG_STATUS, status | STATUS_DRIVER_OK);
    base = at;
    ask();
    return true;
}

fn ask() void {
    const idx: *volatile u16 = &queue.avail.idx;
    queue.avail.ring[idx.* % QUEUE_SIZE] = 0;
    ops.fenceIo();
    idx.* +%= 1;
    ops.fenceIo();
    regWrite(base, REG_QUEUE_NOTIFY, 0);
}

/// `LEN` new random bytes, each time others, or false if they are not there yet.
pub fn take(out: *[LEN]u8) bool {
    if (base == 0) return false;
    if (@as(*const volatile u16, &queue.used.idx).* != used_seen) {
        ops.fenceIo();
        const got = @as(*const volatile u32, &queue.used.ring[used_seen % QUEUE_SIZE].len).*;
        used_seen +%= 1;
        const n = @min(got, LEN - pool_len);
        @memcpy(pool[pool_len..][0..n], device_buf[0..n]);
        std.crypto.secureZero(u8, &device_buf);
        pool_len += n;
        ops.fenceIo();
        ask();
    }
    if (pool_len < LEN) return false;
    out.* = pool;
    std.crypto.secureZero(u8, &pool);
    pool_len = 0;
    return true;
}
