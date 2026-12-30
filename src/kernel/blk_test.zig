//! Phase 2a VirtIO Block Driver + `blkdev` live QEMU self-test (`-Dtest_blk=true`).
//!
//! Runs under `dspchr` (proving interrupt-driven `Semaphore.wait()` works alongside
//! 50 Hz ticks) and verifies:
//! 1. Device 0 (RW, 1 MiB = 2048 sectors) and Device 1 (RO, 64 KiB = 128 sectors)
//!    discovered with exact capacities and RO flags.
//! 2. Reads pre-populated host pattern from Device 0 (LBA 0, LBA 1, multi-sector
//!    LBA 10..21 spanning >8 sectors to test chunking, LBA 2047) and Device 1 (LBA 0).
//! 3. Writes new multi-sector pattern to Device 0 (LBA 2..11 spanning >8 sectors
//!    and LBA 100), flushes (`flush()`), reads back and verifies byte-for-byte.
//! 4. Rejects out-of-bounds read/write (`LBA 2048`, `LBA 2047 count=2`,
//!    `maxInt(u64)`) and rejects write to Device 1 (`error.ReadOnly`).
//! 5. Verifies `disk_irqs > 0` (proving interrupt-driven completion).
//! 6. Prints `BLK_TEST_PASS` and shuts down cleanly.

const std = @import("std");
const hal = @import("hal");
const dspchr = @import("dspchr.zig");
const blkdev = @import("blkdev.zig");

fn printFmt(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch "<fmt overflow>";
    hal.consoleWrite(s);
}

fn require(cond: bool, msg: []const u8) void {
    if (!cond) {
        hal.consoleWrite("\r\nBLK_TEST_FAIL: ");
        hal.consoleWrite(msg);
        hal.consoleWrite("\r\n");
        @panic(msg);
    }
}

fn expectedHostByte(disk_id: u8, lba: u64, off: usize) u8 {
    return @truncate(((lba *% 131) +% @as(u64, off) +% (@as(u64, disk_id) *% 73)) ^ (lba >> 8));
}

fn writePatternByte(lba: u64, off: usize) u8 {
    return @truncate((((lba *% 197) +% @as(u64, off) +% 0x5A) ^ (lba >> 4)) ^ 0xA5);
}

fn verifyHostSector(buf: []const u8, disk_id: u8, lba: u64) void {
    require(buf.len == 512, "verifyHostSector len != 512");
    for (buf, 0..) |b, i| {
        if (b != expectedHostByte(disk_id, lba, i)) {
            printFmt("BLK_TEST_FAIL: mismatch disk={d} lba={d} off={d} got=0x{x:0>2} exp=0x{x:0>2}\r\n", .{
                disk_id, lba, i, b, expectedHostByte(disk_id, lba, i),
            });
            @panic("host pattern mismatch");
        }
    }
}

var sec_buf: [512]u8 = undefined;
var lba100_buf: [512]u8 = undefined;
var multi_buf: [12 * 512]u8 = undefined;
var write_buf: [10 * 512]u8 = undefined;
var readback_buf: [10 * 512]u8 = @splat(0);
var two_sec: [1024]u8 = @splat(0);

pub fn runnerProc(_: usize) callconv(.c) void {
    // Yield briefly so 50 Hz timer ticks run alongside blk_test under dspchr.
    const t0 = hal.ticks50Hz();
    dspchr.delay(2);
    const t1 = hal.ticks50Hz();
    require(t1 > t0, "50 Hz ticks did not advance");

    // 1. Verify Device 0 (RW, 2048 sectors) and Device 1 (RO, 128 sectors).
    require(blkdev.deviceCount() == 2, "expected exactly 2 block devices");

    const d0 = blkdev.deviceInfo(0) orelse {
        require(false, "missing device 0");
        unreachable;
    };
    const d1 = blkdev.deviceInfo(1) orelse {
        require(false, "missing device 1");
        unreachable;
    };

    printFmt("BLK_TEST: dev0={s} sectors={d} sec_size={d} ro={}\r\n", .{
        d0.nameSlice(), d0.sector_count, d0.sector_size, d0.read_only,
    });
    printFmt("BLK_TEST: dev1={s} sectors={d} sec_size={d} ro={}\r\n", .{
        d1.nameSlice(), d1.sector_count, d1.sector_size, d1.read_only,
    });

    require(d0.sector_count == 2048, "dev0 sector_count != 2048");
    require(d0.sector_size == 512, "dev0 sector_size != 512");
    require(!d0.read_only, "dev0 should be RW");
    require(d1.sector_count == 128, "dev1 sector_count != 128");
    require(d1.sector_size == 512, "dev1 sector_size != 512");
    require(d1.read_only, "dev1 should be RO");

    // 2. Read pre-populated host patterns.
    blkdev.readSectors(0, 0, 1, &sec_buf) catch require(false, "read dev0 LBA 0 failed");
    verifyHostSector(&sec_buf, 0, 0);

    blkdev.readSectors(0, 1, 1, &sec_buf) catch require(false, "read dev0 LBA 1 failed");
    verifyHostSector(&sec_buf, 0, 1);

    // Multi-sector read spanning >8 sectors (LBA 10..21 = 12 sectors = 6144 bytes).
    blkdev.readSectors(0, 10, 12, &multi_buf) catch require(false, "read dev0 LBA 10..21 failed");
    for (0..12) |s| {
        verifyHostSector(multi_buf[s * 512 .. (s + 1) * 512], 0, 10 + s);
    }

    // Last sector LBA 2047.
    blkdev.readSectors(0, 2047, 1, &sec_buf) catch require(false, "read dev0 LBA 2047 failed");
    verifyHostSector(&sec_buf, 0, 2047);

    // RO Device 1 LBA 0.
    blkdev.readSectors(1, 0, 1, &sec_buf) catch require(false, "read dev1 LBA 0 failed");
    verifyHostSector(&sec_buf, 1, 0);

    // 3. Write new multi-sector pattern (LBA 2..11 = 10 sectors > 8-sector bounce) and LBA 100.
    for (0..10) |s| {
        const lba = 2 + s;
        for (0..512) |off| {
            write_buf[s * 512 + off] = writePatternByte(lba, off);
        }
    }
    blkdev.writeSectors(0, 2, 10, &write_buf) catch require(false, "write dev0 LBA 2..11 failed");

    for (&lba100_buf, 0..) |*b, off| b.* = writePatternByte(100, off);
    blkdev.writeSectors(0, 100, 1, &lba100_buf) catch require(false, "write dev0 LBA 100 failed");

    blkdev.flush(0) catch require(false, "flush dev0 failed");

    @memset(&readback_buf, 0);
    blkdev.readSectors(0, 2, 10, &readback_buf) catch require(false, "readback dev0 LBA 2..11 failed");
    require(std.mem.eql(u8, &write_buf, &readback_buf), "readback LBA 2..11 mismatch");

    blkdev.readSectors(0, 100, 1, &sec_buf) catch require(false, "readback dev0 LBA 100 failed");
    require(std.mem.eql(u8, &lba100_buf, &sec_buf), "readback LBA 100 mismatch");

    // 4. Reject out-of-bounds read/write and RO write.
    @memset(&two_sec, 0);
    if (blkdev.readSectors(0, 2048, 1, &sec_buf)) |_| {
        require(false, "OOB read LBA 2048 succeeded");
    } else |err| require(err == error.OutOfBounds, "OOB read LBA 2048 wrong error");

    if (blkdev.writeSectors(0, 2048, 1, &sec_buf)) |_| {
        require(false, "OOB write LBA 2048 succeeded");
    } else |err| require(err == error.OutOfBounds, "OOB write LBA 2048 wrong error");

    if (blkdev.readSectors(0, 2047, 2, &two_sec)) |_| {
        require(false, "OOB read LBA 2047 count=2 succeeded");
    } else |err| require(err == error.OutOfBounds, "OOB read LBA 2047 count=2 wrong error");

    if (blkdev.writeSectors(0, 2047, 2, &two_sec)) |_| {
        require(false, "OOB write LBA 2047 count=2 succeeded");
    } else |err| require(err == error.OutOfBounds, "OOB write LBA 2047 count=2 wrong error");

    if (blkdev.readSectors(0, std.math.maxInt(u64), 1, &sec_buf)) |_| {
        require(false, "OOB read maxInt(u64) succeeded");
    } else |err| require(err == error.OutOfBounds, "OOB read maxInt(u64) wrong error");

    if (blkdev.writeSectors(0, std.math.maxInt(u64), 1, &sec_buf)) |_| {
        require(false, "OOB write maxInt(u64) succeeded");
    } else |err| require(err == error.OutOfBounds, "OOB write maxInt(u64) wrong error");

    if (blkdev.writeSectors(1, 0, 1, &sec_buf)) |_| {
        require(false, "write to RO dev1 succeeded");
    } else |err| require(err == error.ReadOnly, "write to RO dev1 wrong error");

    // 5. Verify interrupt-driven completion.
    const irqs = blkdev.irqCount();
    printFmt("BLK_TEST: disk_irqs={d} ticks={d}..{d}\r\n", .{ irqs, t0, hal.ticks50Hz() });
    require(irqs > 0, "expected disk_irqs > 0");

    hal.consoleWrite("BLK_TEST_PASS\r\n");
    hal.shutdown();
}
