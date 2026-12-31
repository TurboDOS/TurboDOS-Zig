//! Modern VirtIO-MMIO v2 Network Driver (`CKTVIO`).
//!
//! Targets VirtIO 1.x MMIO (`Version == 2`) only; legacy v1 devices are
//! rejected with `error.LegacyDeviceVersion` so callers can print a fatal
//! diagnostic directing the user to pass `-global virtio-mmio.force-legacy=false`.

const std = @import("std");
const dtb = @import("dtb.zig");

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
const VIRTIO_DEV_NET: u32 = 1;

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

const VIRTIO_NET_F_MAC_BIT: u32 = 1 << 5; // feature bit 5 (word 0)
const VIRTIO_F_VERSION_1_BIT: u32 = 1 << 0; // feature bit 32 (word 1)

const RX_QUEUE: u32 = 0;
const TX_QUEUE: u32 = 1;
const QUEUE_SIZE: u16 = 16;

const VIRTQ_DESC_F_WRITE: u16 = 2;

pub const NET_HDR_SIZE: usize = 12;
pub const MAX_FRAME_SIZE: usize = 1536;
const SLOT_BUF_SIZE: usize = 2048;

pub const VirtioNetHdr = extern struct {
    flags: u8,
    gso_type: u8,
    hdr_len: u16,
    gso_size: u16,
    csum_start: u16,
    csum_offset: u16,
    num_buffers: u16,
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
    if (@sizeOf(VirtioNetHdr) != NET_HDR_SIZE) @compileError("VirtioNetHdr must be 12 bytes");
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

pub const ProbeFailure = struct {
    base: usize = 0,
    version: u32 = 0,
};

var rx_queue: QueueMem align(4096) = undefined;
var tx_queue: QueueMem align(4096) = undefined;
var rx_bufs: [QUEUE_SIZE][SLOT_BUF_SIZE]u8 align(4096) = undefined;
var tx_bufs: [QUEUE_SIZE][SLOT_BUF_SIZE]u8 align(4096) = undefined;

var dev_base: usize = 0;
var dev_irq: u32 = 0;
var dev_mac: [6]u8 = @splat(0);
var available: bool = false;
var ops: PlatformOps = undefined;
pub var last_probe_failure: ProbeFailure = .{};

var rx_last_used: u16 = 0;
var tx_last_used: u16 = 0;
var tx_free_stack: [QUEUE_SIZE]u16 = @splat(0);
var tx_free_count: usize = 0;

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

inline fn physAddr(ptr: anytype) u64 {
    if (ops.virtToPhys) |f| return f(@intFromPtr(ptr));
    return @as(u64, @intFromPtr(ptr));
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

inline fn readVolatileU16(ptr: *const volatile u16) u16 {
    return ptr.*;
}

inline fn writeVolatileU16(ptr: *volatile u16, val: u16) void {
    ptr.* = val;
}

inline fn readVolatileUsedElem(ptr: *const volatile VirtqUsedElem) VirtqUsedElem {
    return ptr.*;
}

/// Probes all DTB `virtio,mmio` slots for a modern VirtIO-MMIO v2 network device.
/// Returns `true` if initialized, or `false` if no `virtio-net` device is attached.
pub fn init(dtb_info: *const dtb.DtbInfo, platform_ops: PlatformOps) InitError!bool {
    available = false;
    dev_base = 0;
    dev_irq = 0;
    dev_mac = @splat(0);
    ops = platform_ops;
    last_probe_failure = .{};

    var found_base: usize = 0;
    var found_irq: u32 = 0;
    var found = false;

    for (dtb_info.virtio_mmio[0..dtb_info.virtio_mmio_count]) |slot| {
        if (slot.base == 0) continue;
        const magic = regRead(slot.base, REG_MAGIC_VALUE);
        if (magic != VIRTIO_MAGIC) continue;
        const dev_id = regRead(slot.base, REG_DEVICE_ID);
        if (dev_id != VIRTIO_DEV_NET) continue;

        const ver = regRead(slot.base, REG_VERSION);
        if (ver != VIRTIO_VERSION_MODERN) {
            last_probe_failure = .{ .base = slot.base, .version = ver };
            return error.LegacyDeviceVersion;
        }
        found_base = slot.base;
        found_irq = slot.irq;
        found = true;
        break;
    }

    if (!found) return false;

    // 1. Reset device.
    regWrite(found_base, REG_STATUS, 0);
    ops.fenceIo();

    // 2. Acknowledge & Driver.
    var status: u32 = STATUS_ACKNOWLEDGE | STATUS_DRIVER;
    regWrite(found_base, REG_STATUS, status);

    // 3. Negotiate VIRTIO_NET_F_MAC (bit 5) and VIRTIO_F_VERSION_1 (bit 32).
    regWrite(found_base, REG_DEVICE_FEATURES_SEL, 0);
    const feat_lo = regRead(found_base, REG_DEVICE_FEATURES);
    regWrite(found_base, REG_DEVICE_FEATURES_SEL, 1);
    const feat_hi = regRead(found_base, REG_DEVICE_FEATURES);

    if ((feat_hi & VIRTIO_F_VERSION_1_BIT) == 0) {
        regWrite(found_base, REG_STATUS, status | STATUS_FAILED);
        return error.MissingVersion1Feature;
    }

    const negotiated_lo = feat_lo & VIRTIO_NET_F_MAC_BIT;
    const negotiated_hi = VIRTIO_F_VERSION_1_BIT;

    regWrite(found_base, REG_DRIVER_FEATURES_SEL, 0);
    regWrite(found_base, REG_DRIVER_FEATURES, negotiated_lo);
    regWrite(found_base, REG_DRIVER_FEATURES_SEL, 1);
    regWrite(found_base, REG_DRIVER_FEATURES, negotiated_hi);

    // 4. FEATURES_OK and verify it remains set.
    status |= STATUS_FEATURES_OK;
    regWrite(found_base, REG_STATUS, status);
    ops.fenceIo();
    if ((regRead(found_base, REG_STATUS) & STATUS_FEATURES_OK) == 0) {
        regWrite(found_base, REG_STATUS, status | STATUS_FAILED);
        return error.FeaturesRejected;
    }

    // 5. Read 6-byte MAC address from device config space (0x100..0x105).
    if ((negotiated_lo & VIRTIO_NET_F_MAC_BIT) != 0) {
        for (0..6) |i| {
            dev_mac[i] = configByteRead(found_base, REG_CONFIG + i);
        }
    } else {
        dev_mac = .{ 0x02, 0x00, 0x00, 0x00, 0x00, 0x01 };
    }

    // 6. Setup split virtqueues 0 (RX) and 1 (TX).
    setupQueue(found_base, RX_QUEUE, &rx_queue) catch |err| {
        regWrite(found_base, REG_STATUS, status | STATUS_FAILED);
        return err;
    };
    setupQueue(found_base, TX_QUEUE, &tx_queue) catch |err| {
        regWrite(found_base, REG_STATUS, status | STATUS_FAILED);
        return err;
    };

    // Initialize TX free descriptor stack (0..15).
    tx_last_used = 0;
    tx_free_count = QUEUE_SIZE;
    for (0..QUEUE_SIZE) |i| {
        tx_free_stack[i] = @intCast(QUEUE_SIZE - 1 - i);
        @memset(&tx_bufs[i], 0);
    }

    // Pre-populate all 16 RX descriptors and post them to rx_queue.avail.
    rx_last_used = 0;
    for (0..QUEUE_SIZE) |i| {
        @memset(&rx_bufs[i], 0);
        rx_queue.desc[i] = .{
            .addr = physAddr(&rx_bufs[i]),
            .len = SLOT_BUF_SIZE,
            .flags = VIRTQ_DESC_F_WRITE,
            .next = 0,
        };
        rx_queue.avail.ring[i] = @intCast(i);
    }
    ops.fenceIo();
    writeVolatileU16(&rx_queue.avail.idx, QUEUE_SIZE);
    ops.fenceIo();

    dev_base = found_base;
    dev_irq = found_irq;
    available = true;

    // 7. Enable PLIC IRQ, set DRIVER_OK, and notify RX queue 0.
    if (dev_irq != 0) {
        ops.enableIrq(dev_irq);
    }
    status |= STATUS_DRIVER_OK;
    regWrite(dev_base, REG_STATUS, status);
    ops.fenceIo();
    regWrite(dev_base, REG_QUEUE_NOTIFY, RX_QUEUE);

    return true;
}

pub fn isAvailable() bool {
    return available;
}

pub fn irq() u32 {
    return dev_irq;
}

pub fn macAddress() [6]u8 {
    return dev_mac;
}

pub fn deviceAddr() usize {
    return dev_base;
}

fn drainTxLocked() void {
    ops.fenceIo();
    const used_idx = readVolatileU16(&tx_queue.used.idx);
    while (tx_last_used != used_idx) {
        const slot = tx_last_used % QUEUE_SIZE;
        const elem = readVolatileUsedElem(&tx_queue.used.ring[slot]);
        const desc_id: u16 = @intCast(elem.id);
        if (desc_id < QUEUE_SIZE and tx_free_count < QUEUE_SIZE) {
            tx_free_stack[tx_free_count] = desc_id;
            tx_free_count += 1;
        }
        tx_last_used +%= 1;
    }
}

fn hasPendingRxLocked() bool {
    ops.fenceIo();
    const used_idx = readVolatileU16(&rx_queue.used.idx);
    return rx_last_used != used_idx;
}

/// Called from the PLIC external interrupt handler.
/// Acknowledges device interrupt status, drains completed TX descriptors,
/// and returns `true` if RX frames are waiting in the used ring.
pub fn handleInterrupt() bool {
    if (!available) return false;
    const isr = regRead(dev_base, REG_INTERRUPT_STATUS);
    if (isr != 0) {
        regWrite(dev_base, REG_INTERRUPT_ACK, isr);
    }
    drainTxLocked();
    return hasPendingRxLocked();
}

/// Transmits a raw Ethernet frame (14..1536 bytes), prepending a zeroed
/// 12-byte `virtio_net_hdr_v1`. Returns `false` if unavailable or TX ring full.
pub fn sendFrame(frame: []const u8) bool {
    if (!available or frame.len < 14 or frame.len > MAX_FRAME_SIZE) return false;

    const irq_state = ops.disableInterrupts();
    defer ops.restoreInterrupts(irq_state);

    drainTxLocked();
    if (tx_free_count == 0) return false;

    tx_free_count -= 1;
    const desc_id = tx_free_stack[tx_free_count];
    const slot_buf = &tx_bufs[desc_id];

    // Zero 12-byte virtio_net_hdr_v1 followed by the raw Ethernet frame.
    @memset(slot_buf[0..NET_HDR_SIZE], 0);
    @memcpy(slot_buf[NET_HDR_SIZE .. NET_HDR_SIZE + frame.len], frame);

    tx_queue.desc[desc_id] = .{
        .addr = physAddr(slot_buf),
        .len = @intCast(NET_HDR_SIZE + frame.len),
        .flags = 0,
        .next = 0,
    };
    ops.fenceIo();

    const avail_idx = readVolatileU16(&tx_queue.avail.idx);
    writeVolatileU16(&tx_queue.avail.ring[avail_idx % QUEUE_SIZE], desc_id);
    ops.fenceIo();
    writeVolatileU16(&tx_queue.avail.idx, avail_idx +% 1);
    ops.fenceIo();

    regWrite(dev_base, REG_QUEUE_NOTIFY, TX_QUEUE);
    return true;
}

/// How many frames `sendFrame` can take now.
pub fn transmitRoom() usize {
    if (!available) return 0;
    const irq_state = ops.disableInterrupts();
    defer ops.restoreInterrupts(irq_state);
    drainTxLocked();
    return tx_free_count;
}

/// Receives one Ethernet frame (stripping the 12-byte `virtio_net_hdr_v1`)
/// and re-posts the RX descriptor. Returns `null` if no frame is ready.
pub fn tryReceiveFrame(buf: []u8) ?usize {
    if (!available) return null;

    const irq_state = ops.disableInterrupts();
    defer ops.restoreInterrupts(irq_state);

    while (true) {
        ops.fenceIo();
        const used_idx = readVolatileU16(&rx_queue.used.idx);
        if (rx_last_used == used_idx) return null;

        const used_slot = rx_last_used % QUEUE_SIZE;
        const elem = readVolatileUsedElem(&rx_queue.used.ring[used_slot]);
        rx_last_used +%= 1;

        const desc_id: u16 = @intCast(elem.id);
        const total_len: usize = @intCast(elem.len);

        var out_len: ?usize = null;
        if (desc_id < QUEUE_SIZE) {
            if (total_len > NET_HDR_SIZE) {
                const frame_len = total_len - NET_HDR_SIZE;
                if (frame_len <= buf.len and NET_HDR_SIZE + frame_len <= SLOT_BUF_SIZE) {
                    @memcpy(buf[0..frame_len], rx_bufs[desc_id][NET_HDR_SIZE .. NET_HDR_SIZE + frame_len]);
                    out_len = frame_len;
                }
            }

            // Re-post descriptor back to RX avail ring.
            rx_queue.desc[desc_id] = .{
                .addr = physAddr(&rx_bufs[desc_id]),
                .len = SLOT_BUF_SIZE,
                .flags = VIRTQ_DESC_F_WRITE,
                .next = 0,
            };
            ops.fenceIo();
            const avail_idx = readVolatileU16(&rx_queue.avail.idx);
            writeVolatileU16(&rx_queue.avail.ring[avail_idx % QUEUE_SIZE], desc_id);
            ops.fenceIo();
            writeVolatileU16(&rx_queue.avail.idx, avail_idx +% 1);
            ops.fenceIo();
            regWrite(dev_base, REG_QUEUE_NOTIFY, RX_QUEUE);
        }

        if (out_len) |n| return n;
    }
}
