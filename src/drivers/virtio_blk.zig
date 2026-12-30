//! Modern VirtIO-MMIO v2 / VirtIO-PCI Block Driver (`DISK_VIRTIO`).
//!
//! Targets VirtIO 1.x (`Version == 2`, `VIRTIO_F_VERSION_1`) per VirtIO 1.2
//! section 5.2; legacy v1 devices are rejected with `error.LegacyDeviceVersion`
//! so callers can print a fatal diagnostic recommending
//! `-global virtio-mmio.force-legacy=false`.

const std = @import("std");
const dtb = @import("dtb.zig");

pub const WaitIoHandler = *const fn (dev_idx: usize) void;

pub const PlatformOps = struct {
    fenceIo: *const fn () void,
    disableInterrupts: *const fn () usize,
    restoreInterrupts: *const fn (usize) void,
    enableIrq: *const fn (u32) void,
    /// Set where the registers are not plain virtio-mmio (see virtio_pci.zig).
    readReg: ?*const fn (base: usize, offset: usize) u32 = null,
    writeReg: ?*const fn (base: usize, offset: usize, val: u32) void = null,
    readConfigByte: ?*const fn (base: usize, offset: usize) u8 = null,
    /// Set where kernel addresses differ from physical ones.
    virtToPhys: ?*const fn (virt: usize) u64 = null,
};

const VIRTIO_MAGIC: u32 = 0x74726976;
const VIRTIO_VERSION_MODERN: u32 = 2;
const VIRTIO_DEV_BLK: u32 = 2;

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
const REG_INTERRUPT_STATUS: usize = 0x060;
const REG_INTERRUPT_ACK: usize = 0x064;
const REG_STATUS: usize = 0x070;
const REG_QUEUE_DESC_LOW: usize = 0x080;
const REG_QUEUE_DESC_HIGH: usize = 0x084;
const REG_QUEUE_DRIVER_LOW: usize = 0x090;
const REG_QUEUE_DRIVER_HIGH: usize = 0x094;
const REG_QUEUE_DEVICE_LOW: usize = 0x0A0;
const REG_QUEUE_DEVICE_HIGH: usize = 0x0A4;
const REG_CONFIG: usize = 0x100;

const STATUS_ACKNOWLEDGE: u32 = 1;
const STATUS_DRIVER: u32 = 2;
const STATUS_DRIVER_OK: u32 = 4;
const STATUS_FEATURES_OK: u32 = 8;
const STATUS_FAILED: u32 = 128;

// VirtIO 1.2 section 5.2.3 feature bits.
const VIRTIO_BLK_F_RO: u32 = 1 << 5; // bit 5
const VIRTIO_BLK_F_BLK_SIZE: u32 = 1 << 6; // bit 6
const VIRTIO_BLK_F_FLUSH: u32 = 1 << 9; // bit 9
const VIRTIO_F_VERSION_1_BIT: u32 = 1 << 0; // bit 32 (word 1)

// VirtIO 1.2 section 5.2.4 config space offsets relative to REG_CONFIG.
const CFG_CAPACITY_OFF: usize = 0x00; // u64 (in 512-byte sectors)
const CFG_BLK_SIZE_OFF: usize = 0x14; // u32 (when VIRTIO_BLK_F_BLK_SIZE negotiated)

const REQ_QUEUE: u32 = 0;
const QUEUE_SIZE: u16 = 16;

const VIRTQ_DESC_F_NEXT: u16 = 1;
const VIRTQ_DESC_F_WRITE: u16 = 2;

pub const SECTOR_SIZE: usize = 512;
pub const BOUNCE_SECTORS: usize = 8;
pub const BOUNCE_SIZE: usize = BOUNCE_SECTORS * SECTOR_SIZE;
pub const MAX_DEVICES: usize = 4;

pub const VIRTIO_BLK_T_IN: u32 = 0;
pub const VIRTIO_BLK_T_OUT: u32 = 1;
pub const VIRTIO_BLK_T_FLUSH: u32 = 4;

pub const VIRTIO_BLK_S_OK: u8 = 0;
pub const VIRTIO_BLK_S_IOERR: u8 = 1;
pub const VIRTIO_BLK_S_UNSUPP: u8 = 2;

pub const VirtioBlkReqHdr = extern struct {
    req_type: u32,
    reserved: u32,
    sector: u64,
};

pub const VirtqDesc = extern struct {
    addr: u64,
    len: u32,
    flags: u16,
    next: u16,
};

pub const VirtqAvail = extern struct {
    flags: u16,
    idx: u16,
    ring: [QUEUE_SIZE]u16,
    used_event: u16,
};

pub const VirtqUsedElem = extern struct {
    id: u32,
    len: u32,
};

pub const VirtqUsed = extern struct {
    flags: u16,
    idx: u16,
    ring: [QUEUE_SIZE]VirtqUsedElem,
    avail_event: u16,
};

comptime {
    if (@sizeOf(VirtioBlkReqHdr) != 16) @compileError("VirtioBlkReqHdr must be 16 bytes");
    if (@offsetOf(VirtioBlkReqHdr, "req_type") != 0) @compileError("VirtioBlkReqHdr.req_type offset");
    if (@offsetOf(VirtioBlkReqHdr, "reserved") != 4) @compileError("VirtioBlkReqHdr.reserved offset");
    if (@offsetOf(VirtioBlkReqHdr, "sector") != 8) @compileError("VirtioBlkReqHdr.sector offset");
    if (@sizeOf(VirtqDesc) != 16) @compileError("VirtqDesc must be 16 bytes");
    if (@sizeOf(VirtqUsedElem) != 8) @compileError("VirtqUsedElem must be 8 bytes");
    if (@sizeOf(VirtqAvail) != 4 + 2 * QUEUE_SIZE + 2) @compileError("VirtqAvail size mismatch");
    if (@offsetOf(VirtqUsed, "ring") != 4) @compileError("VirtqUsed.ring offset mismatch");
    if (@offsetOf(VirtqUsed, "avail_event") != 4 + 8 * QUEUE_SIZE) @compileError("VirtqUsed.avail_event offset mismatch");
    if (@sizeOf(VirtqUsed) != 136) @compileError("VirtqUsed size mismatch");
}

const QueueMem = extern struct {
    desc: [QUEUE_SIZE]VirtqDesc align(4096),
    avail: VirtqAvail align(16),
    used: VirtqUsed align(4096),
};

pub const InitError = error{
    LegacyDeviceVersion,
    MissingVersion1Feature,
    FeaturesRejected,
    QueueTooSmall,
    QueueAlreadyReady,
};

pub const IoError = error{
    InvalidDevice,
    ReadOnly,
    IoError,
    NotReady,
    Unsupported,
};

pub const ProbeFailure = struct {
    base: usize = 0,
    version: u32 = 0,
};

pub const DeviceInfo = struct {
    sector_count: u64 = 0,
    sector_size: u32 = SECTOR_SIZE,
    read_only: bool = false,
    flush_supported: bool = false,
    name: [16]u8 = @splat(0),
    name_len: u8 = 0,

    pub fn nameSlice(self: *const DeviceInfo) []const u8 {
        return self.name[0..self.name_len];
    }
};

const BlkDevice = struct {
    active: bool = false,
    base: usize = 0,
    irq: u32 = 0,
    capacity: u64 = 0,
    sector_size: u32 = 0,
    read_only: bool = false,
    flush_supported: bool = false,
    name: [16]u8 = @splat(0),
    name_len: u8 = 0,
    last_used: u16 = 0,
    req_hdr: VirtioBlkReqHdr align(16) = .{ .req_type = 0, .reserved = 0, .sector = 0 },
    req_status: u8 align(16) = 0,
};

var devices: [MAX_DEVICES]BlkDevice = @splat(.{});
var queues: [MAX_DEVICES]QueueMem align(4096) = undefined;
var bounces: [MAX_DEVICES][BOUNCE_SIZE]u8 align(4096) = undefined;
var device_count: usize = 0;
var ops: PlatformOps = undefined;
var wait_handler: ?WaitIoHandler = null;
pub var last_probe_failure: ProbeFailure = .{};

inline fn regRead(base: usize, offset: usize) u32 {
    if (ops.readReg) |f| return f(base, offset);
    const ptr: *const volatile u32 = @ptrFromInt(base + offset);
    return ptr.*;
}

inline fn regWrite(base: usize, offset: usize, val: u32) void {
    if (ops.writeReg) |f| return f(base, offset, val);
    const ptr: *volatile u32 = @ptrFromInt(base + offset);
    ptr.* = val;
}

inline fn configByteRead(base: usize, offset: usize) u8 {
    if (ops.readConfigByte) |f| return f(base, offset);
    const ptr: *const volatile u8 = @ptrFromInt(base + offset);
    return ptr.*;
}

fn readConfigU32(base: usize, offset: usize) u32 {
    var val: u32 = 0;
    for (0..4) |i| {
        val |= @as(u32, configByteRead(base, offset + i)) << @intCast(i * 8);
    }
    return val;
}

fn readConfigU64(base: usize, offset: usize) u64 {
    var val: u64 = 0;
    for (0..8) |i| {
        val |= @as(u64, configByteRead(base, offset + i)) << @intCast(i * 8);
    }
    return val;
}

inline fn physAddr(ptr: anytype) u64 {
    if (ops.virtToPhys) |f| return f(@intFromPtr(ptr));
    return @as(u64, @intFromPtr(ptr));
}

inline fn readVolatileU16(ptr: *const volatile u16) u16 {
    return ptr.*;
}

inline fn writeVolatileU16(ptr: *volatile u16, val: u16) void {
    ptr.* = val;
}

fn writeQueueAddrs(base: usize, q: *const QueueMem) void {
    const desc_pa = physAddr(&q.desc);
    const avail_pa = physAddr(&q.avail);
    const used_pa = physAddr(&q.used);

    regWrite(base, REG_QUEUE_DESC_LOW, @truncate(desc_pa));
    regWrite(base, REG_QUEUE_DESC_HIGH, @truncate(desc_pa >> 32));
    regWrite(base, REG_QUEUE_DRIVER_LOW, @truncate(avail_pa));
    regWrite(base, REG_QUEUE_DRIVER_HIGH, @truncate(avail_pa >> 32));
    regWrite(base, REG_QUEUE_DEVICE_LOW, @truncate(used_pa));
    regWrite(base, REG_QUEUE_DEVICE_HIGH, @truncate(used_pa >> 32));
}

fn setupQueue(base: usize, queue_idx: u32, q: *QueueMem) InitError!void {
    regWrite(base, REG_QUEUE_SEL, queue_idx);
    if (regRead(base, REG_QUEUE_READY) != 0) {
        return error.QueueAlreadyReady;
    }
    const max_num = regRead(base, REG_QUEUE_NUM_MAX);
    if (max_num < QUEUE_SIZE) {
        return error.QueueTooSmall;
    }

    @memset(std.mem.asBytes(q), 0);
    regWrite(base, REG_QUEUE_NUM, QUEUE_SIZE);
    writeQueueAddrs(base, q);
    ops.fenceIo();
    regWrite(base, REG_QUEUE_READY, 1);
}

fn initOneDevice(dev_idx: usize, base: usize, irq: u32) InitError!void {
    const dev = &devices[dev_idx];
    dev.active = false;
    dev.base = base;
    dev.irq = irq;
    dev.last_used = 0;

    // 1. Reset device.
    regWrite(base, REG_STATUS, 0);
    ops.fenceIo();

    // 2. Acknowledge & Driver.
    var status: u32 = STATUS_ACKNOWLEDGE | STATUS_DRIVER;
    regWrite(base, REG_STATUS, status);

    // 3. Feature negotiation: VIRTIO_F_VERSION_1 (bit 32) plus optional RO, BLK_SIZE, FLUSH.
    regWrite(base, REG_DEVICE_FEATURES_SEL, 0);
    const feat_lo = regRead(base, REG_DEVICE_FEATURES);
    regWrite(base, REG_DEVICE_FEATURES_SEL, 1);
    const feat_hi = regRead(base, REG_DEVICE_FEATURES);

    if ((feat_hi & VIRTIO_F_VERSION_1_BIT) == 0) {
        regWrite(base, REG_STATUS, status | STATUS_FAILED);
        return error.MissingVersion1Feature;
    }

    const wanted_lo = VIRTIO_BLK_F_RO | VIRTIO_BLK_F_BLK_SIZE | VIRTIO_BLK_F_FLUSH;
    const negotiated_lo = feat_lo & wanted_lo;
    const negotiated_hi = VIRTIO_F_VERSION_1_BIT;

    regWrite(base, REG_DRIVER_FEATURES_SEL, 0);
    regWrite(base, REG_DRIVER_FEATURES, negotiated_lo);
    regWrite(base, REG_DRIVER_FEATURES_SEL, 1);
    regWrite(base, REG_DRIVER_FEATURES, negotiated_hi);

    // 4. FEATURES_OK and verify it remains set.
    status |= STATUS_FEATURES_OK;
    regWrite(base, REG_STATUS, status);
    ops.fenceIo();
    if ((regRead(base, REG_STATUS) & STATUS_FEATURES_OK) == 0) {
        regWrite(base, REG_STATUS, status | STATUS_FAILED);
        return error.FeaturesRejected;
    }

    // 5. Inspect device configuration: 64-bit capacity in 512-byte sectors.
    dev.capacity = readConfigU64(base, REG_CONFIG + CFG_CAPACITY_OFF);
    dev.read_only = (negotiated_lo & VIRTIO_BLK_F_RO) != 0;
    dev.flush_supported = (negotiated_lo & VIRTIO_BLK_F_FLUSH) != 0;
    if ((negotiated_lo & VIRTIO_BLK_F_BLK_SIZE) != 0) {
        const cfg_blk_size = readConfigU32(base, REG_CONFIG + CFG_BLK_SIZE_OFF);
        dev.sector_size = if (cfg_blk_size != 0) cfg_blk_size else SECTOR_SIZE;
    } else {
        dev.sector_size = SECTOR_SIZE;
    }

    var name_buf: [16]u8 = @splat(0);
    const name_s = std.fmt.bufPrint(&name_buf, "vd{d}", .{dev_idx}) catch "vd?";
    dev.name = name_buf;
    dev.name_len = @intCast(name_s.len);

    // 6. Setup requestq (queue 0).
    setupQueue(base, REQ_QUEUE, &queues[dev_idx]) catch |err| {
        regWrite(base, REG_STATUS, status | STATUS_FAILED);
        return err;
    };

    dev.active = true;

    // 7. Enable IRQ and mark DRIVER_OK.
    if (dev.irq != 0) {
        ops.enableIrq(dev.irq);
    }
    status |= STATUS_DRIVER_OK;
    regWrite(base, REG_STATUS, status);
    ops.fenceIo();
}

/// Probes up to `MAX_DEVICES` modern VirtIO block devices in `dtb_info.virtio_mmio`.
/// Returns the number of initialized block devices.
pub fn init(dtb_info: *const dtb.DtbInfo, platform_ops: PlatformOps) InitError!usize {
    device_count = 0;
    for (&devices) |*d| d.active = false;
    ops = platform_ops;
    last_probe_failure = .{};

    for (dtb_info.virtio_mmio[0..dtb_info.virtio_mmio_count]) |slot| {
        if (slot.base == 0) continue;
        const magic = regRead(slot.base, REG_MAGIC_VALUE);
        if (magic != VIRTIO_MAGIC) continue;
        const dev_id = regRead(slot.base, REG_DEVICE_ID);
        if (dev_id != VIRTIO_DEV_BLK) continue;

        const ver = regRead(slot.base, REG_VERSION);
        if (ver != VIRTIO_VERSION_MODERN) {
            last_probe_failure = .{ .base = slot.base, .version = ver };
            return error.LegacyDeviceVersion;
        }

        if (device_count >= MAX_DEVICES) break;
        try initOneDevice(device_count, slot.base, slot.irq);
        device_count += 1;
    }

    return device_count;
}

pub fn setWaitHandler(handler: ?WaitIoHandler) void {
    wait_handler = handler;
}

pub fn deviceCount() usize {
    return device_count;
}

pub fn deviceInfo(dev_idx: usize) ?DeviceInfo {
    if (dev_idx >= device_count or !devices[dev_idx].active) return null;
    const d = &devices[dev_idx];
    return .{
        .sector_count = d.capacity,
        .sector_size = d.sector_size,
        .read_only = d.read_only,
        .flush_supported = d.flush_supported,
        .name = d.name,
        .name_len = d.name_len,
    };
}

/// Returns true if the active request on `dev_idx` has appeared in the used ring.
pub fn isComplete(dev_idx: usize) bool {
    if (dev_idx >= device_count or !devices[dev_idx].active) return true;
    ops.fenceIo();
    const used_idx = readVolatileU16(&queues[dev_idx].used.idx);
    return used_idx != devices[dev_idx].last_used;
}

/// Services all initialized block devices sharing `irq_num`.
/// Returns true if at least one block device raised and acknowledged an interrupt.
pub fn handleIrq(irq_num: u32) bool {
    var handled = false;
    for (0..device_count) |i| {
        const dev = &devices[i];
        if (!dev.active or dev.irq != irq_num) continue;
        const isr = regRead(dev.base, REG_INTERRUPT_STATUS);
        if (isr != 0) {
            regWrite(dev.base, REG_INTERRUPT_ACK, isr);
            handled = true;
        }
    }
    return handled;
}

fn submitAndWait(dev_idx: usize, req_type: u32, sector: u64, data_len: usize, device_writes_data: bool) IoError!void {
    const dev = &devices[dev_idx];
    const q = &queues[dev_idx];
    const wait_fn = wait_handler orelse return error.NotReady;

    dev.req_hdr = .{
        .req_type = req_type,
        .reserved = 0,
        .sector = sector,
    };
    dev.req_status = 0xFF;

    if (req_type == VIRTIO_BLK_T_FLUSH) {
        // 2-descriptor chain: header (device-readable) -> status (device-writable).
        q.desc[0] = .{
            .addr = physAddr(&dev.req_hdr),
            .len = @sizeOf(VirtioBlkReqHdr),
            .flags = VIRTQ_DESC_F_NEXT,
            .next = 1,
        };
        q.desc[1] = .{
            .addr = physAddr(&dev.req_status),
            .len = 1,
            .flags = VIRTQ_DESC_F_WRITE,
            .next = 0,
        };
    } else {
        // 3-descriptor chain: header -> DMA bounce buffer -> status.
        q.desc[0] = .{
            .addr = physAddr(&dev.req_hdr),
            .len = @sizeOf(VirtioBlkReqHdr),
            .flags = VIRTQ_DESC_F_NEXT,
            .next = 1,
        };
        q.desc[1] = .{
            .addr = physAddr(&bounces[dev_idx]),
            .len = @intCast(data_len),
            .flags = VIRTQ_DESC_F_NEXT | (if (device_writes_data) VIRTQ_DESC_F_WRITE else 0),
            .next = 2,
        };
        q.desc[2] = .{
            .addr = physAddr(&dev.req_status),
            .len = 1,
            .flags = VIRTQ_DESC_F_WRITE,
            .next = 0,
        };
    }

    ops.fenceIo();
    const avail_idx = readVolatileU16(&q.avail.idx);
    writeVolatileU16(&q.avail.ring[avail_idx % QUEUE_SIZE], 0);
    ops.fenceIo();
    writeVolatileU16(&q.avail.idx, avail_idx +% 1);
    ops.fenceIo();

    regWrite(dev.base, REG_QUEUE_NOTIFY, REQ_QUEUE);

    // Block via dispatcher semaphore until the disk ISR advances the used ring.
    while (!isComplete(dev_idx)) {
        wait_fn(dev_idx);
    }

    const irq_state = ops.disableInterrupts();
    dev.last_used +%= 1;
    ops.restoreInterrupts(irq_state);

    ops.fenceIo();
    const status_ptr: *const volatile u8 = &dev.req_status;
    return switch (status_ptr.*) {
        VIRTIO_BLK_S_OK => {},
        VIRTIO_BLK_S_UNSUPP => error.Unsupported,
        else => error.IoError,
    };
}

pub fn readSectors(dev_idx: usize, lba: u64, count: usize, buf: []u8) IoError!void {
    if (dev_idx >= device_count or !devices[dev_idx].active) return error.InvalidDevice;
    const dev = &devices[dev_idx];
    const end_lba = std.math.add(u64, lba, @as(u64, count)) catch return error.IoError;
    if (end_lba > dev.capacity) return error.IoError;
    if (count * SECTOR_SIZE != buf.len) return error.IoError;

    var done_sectors: usize = 0;
    while (done_sectors < count) {
        const chunk_sectors = @min(count - done_sectors, BOUNCE_SECTORS);
        const chunk_bytes = chunk_sectors * SECTOR_SIZE;
        const byte_off = done_sectors * SECTOR_SIZE;

        try submitAndWait(dev_idx, VIRTIO_BLK_T_IN, lba + done_sectors, chunk_bytes, true);
        @memcpy(buf[byte_off .. byte_off + chunk_bytes], bounces[dev_idx][0..chunk_bytes]);
        done_sectors += chunk_sectors;
    }
}

pub fn writeSectors(dev_idx: usize, lba: u64, count: usize, buf: []const u8) IoError!void {
    if (dev_idx >= device_count or !devices[dev_idx].active) return error.InvalidDevice;
    const dev = &devices[dev_idx];
    if (dev.read_only) return error.ReadOnly;
    const end_lba = std.math.add(u64, lba, @as(u64, count)) catch return error.IoError;
    if (end_lba > dev.capacity) return error.IoError;
    if (count * SECTOR_SIZE != buf.len) return error.IoError;

    var done_sectors: usize = 0;
    while (done_sectors < count) {
        const chunk_sectors = @min(count - done_sectors, BOUNCE_SECTORS);
        const chunk_bytes = chunk_sectors * SECTOR_SIZE;
        const byte_off = done_sectors * SECTOR_SIZE;

        @memcpy(bounces[dev_idx][0..chunk_bytes], buf[byte_off .. byte_off + chunk_bytes]);
        try submitAndWait(dev_idx, VIRTIO_BLK_T_OUT, lba + done_sectors, chunk_bytes, false);
        done_sectors += chunk_sectors;
    }
}

pub fn flush(dev_idx: usize) IoError!void {
    if (dev_idx >= device_count or !devices[dev_idx].active) return error.InvalidDevice;
    const dev = &devices[dev_idx];
    if (!dev.flush_supported) return;
    try submitAndWait(dev_idx, VIRTIO_BLK_T_FLUSH, 0, 0, false);
}
