//! Architecture-independent Block Device Abstraction (`BLKDEV`).
//!
//! Provides a registry of up to 8 block devices (`0..7`) with a `BlockOps`
//! vtable, per-device `dspchr.Semaphore` mutual exclusion, bounds/overflow
//! validation, read-only enforcement, and interrupt-driven wait support.

const std = @import("std");
const builtin = @import("builtin");

const hal = if (builtin.is_test) TestHal else @import("hal");
const dspchr = if (builtin.is_test) TestDspchr else @import("dspchr.zig");

pub const MAX_DEVICES: usize = 8;

pub const Error = error{
    InvalidDevice,
    OutOfBounds,
    InvalidBufferSize,
    ReadOnly,
    IoError,
    NotReady,
    RegistryFull,
    Unsupported,
};

pub const BlockOps = struct {
    readSectors: *const fn (ctx: usize, lba: u64, count: usize, buf: []u8) Error!void,
    writeSectors: *const fn (ctx: usize, lba: u64, count: usize, buf: []const u8) Error!void,
    flush: *const fn (ctx: usize) Error!void,
    sectorCount: *const fn (ctx: usize) u64,
    sectorSize: *const fn (ctx: usize) u32,
    isReadOnly: *const fn (ctx: usize) bool,
    name: *const fn (ctx: usize) []const u8,
    /// Another number: another medium, or none. Null: it can't be changed.
    media: ?*const fn (ctx: usize) u32 = null,
    /// Without a medium: it may still find one by itself (`waitForStart`).
    isStarting: ?*const fn (ctx: usize) bool = null,
};

pub const DeviceInfo = struct {
    index: usize,
    sector_count: u64,
    sector_size: u32,
    read_only: bool,
    name: [16]u8 = @splat(0),
    name_len: u8 = 0,

    pub fn nameSlice(self: *const DeviceInfo) []const u8 {
        return self.name[0..self.name_len];
    }
};

const DeviceSlot = struct {
    active: bool = false,
    ctx: usize = 0,
    ops: BlockOps = undefined,
    mutex: dspchr.Semaphore = dspchr.Semaphore.init(1),
    /// The medium that the file system knows. Reads and writes are refused while
    /// there is another, so that nothing of the old one ends up on it.
    media: u32 = 0,

    fn mediaNow(self: *const DeviceSlot) u32 {
        return if (self.ops.media) |f| f(self.ctx) else 0;
    }

    fn checkMedia(self: *const DeviceSlot) Error!void {
        if (self.mediaNow() != self.media) return error.NotReady;
    }
};

var slots: [MAX_DEVICES]DeviceSlot = @splat(.{});
var slot_count: usize = 0;
var disk_io_sems: [MAX_DEVICES]dspchr.Semaphore = @splat(dspchr.Semaphore.init(0));
var disk_io_armed: [MAX_DEVICES]bool = @splat(false);
var disk_irq_count: u64 = 0;

var hal_names: [MAX_DEVICES][16]u8 = @splat(@splat(0));
var hal_name_lens: [MAX_DEVICES]u8 = @splat(0);

fn mapHalError(err: hal.DiskError) Error {
    return switch (err) {
        error.InvalidDevice => error.InvalidDevice,
        error.ReadOnly => error.ReadOnly,
        error.IoError => error.IoError,
        error.NotReady => error.NotReady,
        error.Unsupported => error.Unsupported,
    };
}

fn halReadSectors(ctx: usize, lba: u64, count: usize, buf: []u8) Error!void {
    hal.diskReadSectors(ctx, lba, count, buf) catch |err| return mapHalError(err);
}

fn halWriteSectors(ctx: usize, lba: u64, count: usize, buf: []const u8) Error!void {
    hal.diskWriteSectors(ctx, lba, count, buf) catch |err| return mapHalError(err);
}

fn halFlush(ctx: usize) Error!void {
    hal.diskFlush(ctx) catch |err| return mapHalError(err);
}

fn halSectorCount(ctx: usize) u64 {
    return if (hal.diskInfo(ctx)) |info| info.sector_count else 0;
}

fn halSectorSize(ctx: usize) u32 {
    return if (hal.diskInfo(ctx)) |info| info.sector_size else 512;
}

fn halIsReadOnly(ctx: usize) bool {
    return if (hal.diskInfo(ctx)) |info| info.read_only else true;
}

fn halName(ctx: usize) []const u8 {
    if (ctx >= MAX_DEVICES) return "";
    return hal_names[ctx][0..hal_name_lens[ctx]];
}

fn halMedia(ctx: usize) u32 {
    return if (hal.diskInfo(ctx)) |info| info.media else 0;
}

fn halIsStarting(ctx: usize) bool {
    return hal.diskIsStarting(ctx);
}

const hal_block_ops: BlockOps = .{
    .readSectors = halReadSectors,
    .writeSectors = halWriteSectors,
    .flush = halFlush,
    .sectorCount = halSectorCount,
    .sectorSize = halSectorSize,
    .isReadOnly = halIsReadOnly,
    .name = halName,
    .media = halMedia,
    .isStarting = halIsStarting,
};

fn onDiskIrq() void {
    disk_irq_count += 1;
    for (0..MAX_DEVICES) |i| {
        if (disk_io_sems[i].count < 0 or disk_io_armed[i]) {
            disk_io_armed[i] = false;
            disk_io_sems[i].signal();
        }
    }
}

fn waitDiskIo(dev_idx: usize) void {
    const irq = hal.disableInterrupts();
    if (hal.diskIsComplete(dev_idx)) {
        hal.restoreInterrupts(irq);
        return;
    }
    if (dev_idx < MAX_DEVICES) {
        disk_io_armed[dev_idx] = true;
    }
    hal.restoreInterrupts(irq);
    if (dev_idx < MAX_DEVICES) {
        disk_io_sems[dev_idx].wait();
    }
}

pub fn reset() void {
    slots = @splat(.{});
    slot_count = 0;
    disk_io_sems = @splat(dspchr.Semaphore.init(0));
    disk_io_armed = @splat(false);
    disk_irq_count = 0;
    hal_names = @splat(@splat(0));
    hal_name_lens = @splat(0);
}

pub fn init() void {
    reset();
    hal.setInterruptHandler(.disk, onDiskIrq);
    hal.setDiskWaitHandler(waitDiskIo);

    const count = @min(hal.diskCount(), MAX_DEVICES);
    for (0..count) |i| {
        if (hal.diskInfo(i)) |info| {
            hal_names[i] = info.name;
            hal_name_lens[i] = info.name_len;
            _ = register(hal_block_ops, i) catch break;
        }
    }
}

pub fn register(ops: BlockOps, ctx: usize) Error!usize {
    if (slot_count >= MAX_DEVICES) return error.RegistryFull;
    if (ops.sectorSize(ctx) == 0) return error.InvalidDevice;

    const idx = slot_count;
    slots[idx] = .{
        .active = true,
        .ctx = ctx,
        .ops = ops,
        .mutex = dspchr.Semaphore.init(1),
    };
    slots[idx].media = slots[idx].mediaNow();
    slot_count += 1;
    return idx;
}

pub fn deviceCount() usize {
    return slot_count;
}

pub fn irqCount() u64 {
    const irq = hal.disableInterrupts();
    defer hal.restoreInterrupts(irq);
    const cnt: *const volatile u64 = &disk_irq_count;
    return cnt.*;
}

pub fn deviceInfo(dev_idx: usize) ?DeviceInfo {
    if (dev_idx >= slot_count or !slots[dev_idx].active) return null;
    const s = &slots[dev_idx];
    const src_name = s.ops.name(s.ctx);
    var name_buf: [16]u8 = @splat(0);
    const copy_len: usize = @min(src_name.len, name_buf.len);
    @memcpy(name_buf[0..copy_len], src_name[0..copy_len]);
    return .{
        .index = dev_idx,
        .sector_count = s.ops.sectorCount(s.ctx),
        .sector_size = s.ops.sectorSize(s.ctx),
        .read_only = s.ops.isReadOnly(s.ctx),
        .name = name_buf,
        .name_len = @intCast(copy_len),
    };
}

/// For a disk without a medium: waits while the hardware is still looking for it. USB
/// finds the sticks only some seconds after the start, and a new one has to get ready.
/// The driver sets the limit.
pub fn waitForStart(dev_idx: usize) void {
    if (dev_idx >= slot_count or !slots[dev_idx].active) return;
    const s = &slots[dev_idx];
    while (s.ops.sectorCount(s.ctx) == 0) {
        const starting = s.ops.isStarting orelse return;
        if (!starting(s.ctx)) return;
        dspchr.delay(5);
    }
}

/// True once after the medium has changed. The caller has to forget what it knows
/// of the old one; from now on the new one can be read and written.
pub fn takeMediaChange(dev_idx: usize) bool {
    if (dev_idx >= slot_count or !slots[dev_idx].active) return false;
    const slot = &slots[dev_idx];
    const now = slot.mediaNow();
    if (now == slot.media) return false;
    slot.media = now;
    return true;
}

/// The medium that the file system knows (`takeMediaChange`).
pub fn knownMedia(dev_idx: usize) u32 {
    return if (dev_idx < slot_count) slots[dev_idx].media else 0;
}

/// There is another one now: reads and writes can't succeed before
/// `takeMediaChange`.
pub fn isMediaOther(dev_idx: usize) bool {
    if (dev_idx >= slot_count or !slots[dev_idx].active) return false;
    return slots[dev_idx].mediaNow() != slots[dev_idx].media;
}

fn validateTransfer(slot: *const DeviceSlot, lba: u64, count: usize, buf_len: usize) Error!void {
    const sec_size: usize = @intCast(slot.ops.sectorSize(slot.ctx));
    const expected_len = std.math.mul(usize, count, sec_size) catch return error.InvalidBufferSize;
    if (buf_len != expected_len) return error.InvalidBufferSize;

    const sec_count = slot.ops.sectorCount(slot.ctx);
    const end_lba = std.math.add(u64, lba, @as(u64, count)) catch return error.OutOfBounds;
    if (end_lba > sec_count) return error.OutOfBounds;
}

pub fn readSectors(dev_idx: usize, lba: u64, count: usize, buf: []u8) Error!void {
    if (dev_idx >= slot_count or !slots[dev_idx].active) return error.InvalidDevice;
    const slot = &slots[dev_idx];
    try slot.checkMedia();
    try validateTransfer(slot, lba, count, buf.len);

    slot.mutex.wait();
    defer slot.mutex.signal();

    if (count == 0) return;
    try slot.checkMedia();
    try slot.ops.readSectors(slot.ctx, lba, count, buf);
}

pub fn writeSectors(dev_idx: usize, lba: u64, count: usize, buf: []const u8) Error!void {
    if (dev_idx >= slot_count or !slots[dev_idx].active) return error.InvalidDevice;
    const slot = &slots[dev_idx];
    try slot.checkMedia();
    try validateTransfer(slot, lba, count, buf.len);
    if (slot.ops.isReadOnly(slot.ctx)) return error.ReadOnly;

    slot.mutex.wait();
    defer slot.mutex.signal();

    if (count == 0) return;
    try slot.checkMedia();
    try slot.ops.writeSectors(slot.ctx, lba, count, buf);
}

pub fn flush(dev_idx: usize) Error!void {
    if (dev_idx >= slot_count or !slots[dev_idx].active) return error.InvalidDevice;
    const slot = &slots[dev_idx];

    slot.mutex.wait();
    defer slot.mutex.signal();

    try slot.checkMedia();
    try slot.ops.flush(slot.ctx);
}

// --- Host unit tests ---

const TestHal = struct {
    pub const DiskInfo = struct {
        sector_count: u64 = 0,
        sector_size: u32 = 512,
        read_only: bool = false,
        flush_supported: bool = false,
        media: u32 = 0,
        name: [16]u8 = @splat(0),
        name_len: u8 = 0,
    };
    pub const DiskError = error{ InvalidDevice, ReadOnly, IoError, NotReady, Unsupported };
    pub const InterruptSource = enum { console_rx, console_tx, timer, link, disk };

    pub fn disableInterrupts() usize {
        return 0;
    }
    pub fn restoreInterrupts(_: usize) void {}
    pub fn setInterruptHandler(_: InterruptSource, _: ?*const fn () void) void {}
    pub fn setDiskWaitHandler(_: ?*const fn (usize) void) void {}
    pub fn diskCount() usize {
        return 0;
    }
    pub fn diskInfo(_: usize) ?DiskInfo {
        return null;
    }
    pub fn diskIsComplete(_: usize) bool {
        return true;
    }
    pub fn diskIsStarting(_: usize) bool {
        return false;
    }
    pub fn diskReadSectors(_: usize, _: u64, _: usize, _: []u8) DiskError!void {
        return error.InvalidDevice;
    }
    pub fn diskWriteSectors(_: usize, _: u64, _: usize, _: []const u8) DiskError!void {
        return error.InvalidDevice;
    }
    pub fn diskFlush(_: usize) DiskError!void {
        return error.InvalidDevice;
    }
};

const TestDspchr = struct {
    var ticks: u64 = 0;
    var during_delay: *const fn () void = undefined;
    pub fn delay(n: u64) void {
        ticks += n;
        during_delay();
    }
    pub const Semaphore = struct {
        count: isize = 0,
        waits: usize = 0,
        signals: usize = 0,

        pub fn init(initial: isize) Semaphore {
            return .{ .count = initial };
        }

        pub fn wait(self: *Semaphore) void {
            self.waits += 1;
            self.count -= 1;
        }

        pub fn signal(self: *Semaphore) void {
            self.signals += 1;
            self.count += 1;
        }
    };
};

const MockDisk = struct {
    data: []u8,
    sector_count: u64,
    sector_size: u32 = 512,
    read_only: bool = false,
    name_str: []const u8,
    read_calls: usize = 0,
    write_calls: usize = 0,
    flush_calls: usize = 0,
};

fn mockRead(ctx: usize, lba: u64, count: usize, buf: []u8) Error!void {
    const m: *MockDisk = @ptrFromInt(ctx);
    m.read_calls += 1;
    const off: usize = @intCast(lba * m.sector_size);
    const len: usize = count * m.sector_size;
    @memcpy(buf, m.data[off .. off + len]);
}

fn mockWrite(ctx: usize, lba: u64, count: usize, buf: []const u8) Error!void {
    const m: *MockDisk = @ptrFromInt(ctx);
    m.write_calls += 1;
    if (m.read_only) return error.ReadOnly;
    const off: usize = @intCast(lba * m.sector_size);
    const len: usize = count * m.sector_size;
    @memcpy(m.data[off .. off + len], buf);
}

fn mockFlush(ctx: usize) Error!void {
    const m: *MockDisk = @ptrFromInt(ctx);
    m.flush_calls += 1;
}

fn mockSectorCount(ctx: usize) u64 {
    const m: *const MockDisk = @ptrFromInt(ctx);
    return m.sector_count;
}

fn mockSectorSize(ctx: usize) u32 {
    const m: *const MockDisk = @ptrFromInt(ctx);
    return m.sector_size;
}

fn mockIsReadOnly(ctx: usize) bool {
    const m: *const MockDisk = @ptrFromInt(ctx);
    return m.read_only;
}

fn mockName(ctx: usize) []const u8 {
    const m: *const MockDisk = @ptrFromInt(ctx);
    return m.name_str;
}

const mock_ops: BlockOps = .{
    .readSectors = mockRead,
    .writeSectors = mockWrite,
    .flush = mockFlush,
    .sectorCount = mockSectorCount,
    .sectorSize = mockSectorSize,
    .isReadOnly = mockIsReadOnly,
    .name = mockName,
};

test "waiting for a disk that the hardware is still looking for" {
    const T = struct {
        var disk: MockDisk = undefined;
        var starting = true;
        var comes_at: u64 = 0;
        var ends_at: u64 = 0;

        fn isStarting(_: usize) bool {
            return starting;
        }
        fn step() void {
            if (TestDspchr.ticks == comes_at) disk.sector_count = 16;
            if (TestDspchr.ticks == ends_at) starting = false;
        }
        /// The ticks that it took.
        fn wait(now: u64, comes: u64, ends: u64) u64 {
            TestDspchr.ticks = now;
            disk.sector_count = 0;
            starting = true;
            comes_at = comes;
            ends_at = ends;
            waitForStart(0);
            return TestDspchr.ticks - now;
        }
    };
    reset();
    defer reset();
    TestDspchr.during_delay = T.step;
    T.disk = .{ .data = &.{}, .sector_count = 0, .read_only = false, .name_str = "late" };
    var mock = mock_ops;
    mock.isStarting = T.isStarting;
    _ = try register(mock, @intFromPtr(&T.disk));
    try std.testing.expectEqual(100, T.wait(50, 150, 0)); // found
    try std.testing.expectEqual(50, T.wait(50, 0, 100)); // there is none
    waitForStart(1);

    // Another kind of disk has no such state.
    reset();
    T.disk.sector_count = 0;
    _ = try register(mock_ops, @intFromPtr(&T.disk));
    TestDspchr.ticks = 0;
    waitForStart(0);
    try std.testing.expectEqual(0, TestDspchr.ticks);
}

test "blkdev registry, bounds, overflow, read-only, and multi-sector IO" {
    reset();

    var rw_storage: [16 * 512]u8 = @splat(0);
    var ro_storage: [8 * 512]u8 = @splat(0xA5);

    var rw_disk: MockDisk = .{
        .data = &rw_storage,
        .sector_count = 16,
        .read_only = false,
        .name_str = "mock0",
    };
    var ro_disk: MockDisk = .{
        .data = &ro_storage,
        .sector_count = 8,
        .read_only = true,
        .name_str = "mock1",
    };

    const idx0 = try register(mock_ops, @intFromPtr(&rw_disk));
    const idx1 = try register(mock_ops, @intFromPtr(&ro_disk));
    try std.testing.expectEqual(@as(usize, 0), idx0);
    try std.testing.expectEqual(@as(usize, 1), idx1);
    try std.testing.expectEqual(@as(usize, 2), deviceCount());

    const info0 = deviceInfo(0).?;
    try std.testing.expectEqual(@as(u64, 16), info0.sector_count);
    try std.testing.expectEqual(@as(u32, 512), info0.sector_size);
    try std.testing.expect(!info0.read_only);
    try std.testing.expectEqualStrings("mock0", info0.nameSlice());

    const info1 = deviceInfo(1).?;
    try std.testing.expectEqual(@as(u64, 8), info1.sector_count);
    try std.testing.expect(info1.read_only);
    try std.testing.expectEqualStrings("mock1", info1.nameSlice());
    try std.testing.expect(deviceInfo(2) == null);

    // Multi-sector write + flush + read back on RW device.
    var wbuf: [10 * 512]u8 = undefined;
    for (&wbuf, 0..) |*b, i| b.* = @truncate(i *% 7 +% 3);
    try writeSectors(0, 3, 10, &wbuf);
    try flush(0);
    try std.testing.expectEqual(@as(usize, 1), rw_disk.write_calls);
    try std.testing.expectEqual(@as(usize, 1), rw_disk.flush_calls);

    var rbuf: [10 * 512]u8 = @splat(0);
    try readSectors(0, 3, 10, &rbuf);
    try std.testing.expectEqualSlices(u8, &wbuf, &rbuf);

    // Read from RO device succeeds; write is rejected BEFORE touching hardware.
    var ro_sec: [512]u8 = @splat(0);
    try readSectors(1, 0, 1, &ro_sec);
    try std.testing.expectEqual(@as(u8, 0xA5), ro_sec[0]);
    try std.testing.expectError(error.ReadOnly, writeSectors(1, 0, 1, &ro_sec));
    try std.testing.expectEqual(@as(usize, 0), ro_disk.write_calls);

    // Bounds & overflow checks (hardware never touched).
    const prev_reads = rw_disk.read_calls;
    const prev_writes = rw_disk.write_calls;
    try std.testing.expectError(error.OutOfBounds, readSectors(0, 16, 1, &ro_sec));
    try std.testing.expectError(error.OutOfBounds, readSectors(0, 15, 2, rbuf[0..1024]));
    try std.testing.expectError(error.OutOfBounds, readSectors(0, std.math.maxInt(u64), 1, &ro_sec));
    try std.testing.expectError(error.OutOfBounds, writeSectors(0, 16, 1, &ro_sec));
    try std.testing.expectError(error.OutOfBounds, writeSectors(0, std.math.maxInt(u64) - 2, 4, rbuf[0..2048]));
    try std.testing.expectError(error.InvalidBufferSize, readSectors(0, 0, 1, ro_sec[0..256]));
    try std.testing.expectError(error.InvalidDevice, readSectors(7, 0, 1, &ro_sec));
    try std.testing.expectEqual(prev_reads, rw_disk.read_calls);
    try std.testing.expectEqual(prev_writes, rw_disk.write_calls);

    // Mutex wait/signal must stay balanced (count returns to 1).
    try std.testing.expectEqual(@as(isize, 1), slots[0].mutex.count);
    try std.testing.expectEqual(slots[0].mutex.waits, slots[0].mutex.signals);
}

test "blkdev registry capacity limit" {
    reset();
    var storage: [512]u8 = @splat(0);
    var disk: MockDisk = .{
        .data = &storage,
        .sector_count = 1,
        .name_str = "d",
    };
    for (0..MAX_DEVICES) |i| {
        try std.testing.expectEqual(i, try register(mock_ops, @intFromPtr(&disk)));
    }
    try std.testing.expectError(error.RegistryFull, register(mock_ops, @intFromPtr(&disk)));
}

test "a changed medium is refused until the file system has seen it" {
    reset();
    defer reset();
    const S = struct {
        var media: u32 = 5;
        fn number(_: usize) u32 {
            return media;
        }
    };
    var storage: [4 * 512]u8 = @splat(0);
    var disk: MockDisk = .{ .data = &storage, .sector_count = 4, .name_str = "stick" };
    var stick_ops = mock_ops;
    stick_ops.media = S.number;
    const idx = try register(stick_ops, @intFromPtr(&disk));

    var buf: [512]u8 = @splat(1);
    try writeSectors(idx, 0, 1, &buf);
    try std.testing.expect(!takeMediaChange(idx));
    S.media += 2;
    try std.testing.expectError(error.NotReady, writeSectors(idx, 0, 1, &buf));
    try std.testing.expectError(error.NotReady, readSectors(idx, 0, 1, &buf));
    try std.testing.expectError(error.NotReady, flush(idx));
    try std.testing.expectEqual(@as(usize, 1), disk.write_calls);
    try std.testing.expect(isMediaOther(idx));
    try std.testing.expect(takeMediaChange(idx));
    try std.testing.expect(!isMediaOther(idx));
    try std.testing.expect(!takeMediaChange(idx));
    try readSectors(idx, 0, 1, &buf);
}
