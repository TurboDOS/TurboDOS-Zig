//! Microsoft-compliant Master Boot Record (MBR) parser, validator, builder,
//! and partition placement helpers.

const std = @import("std");

pub const TYPE_EMPTY: u8 = 0x00;
pub const TYPE_FAT12: u8 = 0x01;
pub const TYPE_FAT16_LT32M: u8 = 0x04;
pub const TYPE_EXTENDED: u8 = 0x05;
pub const TYPE_FAT16B: u8 = 0x06;
pub const TYPE_NTFS_EXFAT: u8 = 0x07;
pub const TYPE_FAT32_CHS: u8 = 0x0B;
pub const TYPE_FAT32_LBA: u8 = 0x0C;
pub const TYPE_FAT16_LBA: u8 = 0x0E;
pub const TYPE_EXTENDED_LBA: u8 = 0x0F;
pub const TYPE_GPT_PROTECTIVE: u8 = 0xEE;

pub const DEFAULT_DISK_SIG: u32 = 0x5444_4F53; // "TDOS"
pub const MAX_MBR_LBA: u64 = 0xFFFF_FFFF;
pub const CHS_MAX_LBA: u64 = 1024 * 255 * 63; // 16,450,560

pub const PartitionEntry = struct {
    status: u8 = 0,
    start_chs: [3]u8 = .{ 0, 0, 0 },
    part_type: u8 = 0,
    end_chs: [3]u8 = .{ 0, 0, 0 },
    start_lba: u32 = 0,
    sector_count: u32 = 0,
};

pub const Gap = struct {
    start_lba: u64,
    sector_count: u64,
};

pub const ValidateError = error{
    TooManyActive,
    InvalidStatus,
    GptNotSupported,
    InvalidBounds,
    OverlappingPartitions,
};

/// Encodes a 0-based LBA into Microsoft 255-head x 63-sector CHS tuple `{H, S|C_hi, C_lo}`.
/// Saturates at `{ 0xFE, 0xFF, 0xFF }` (`C=1023, H=254, S=63`) when `lba >= 1024 * 255 * 63`.
pub fn lbaToChs(lba: u64) [3]u8 {
    if (lba >= CHS_MAX_LBA) {
        return .{ 0xFE, 0xFF, 0xFF };
    }
    const spc: u64 = 255 * 63; // 16,065 sectors per cylinder
    const cyl = lba / spc;
    const rem = lba % spc;
    const head = rem / 63;
    const sec = (rem % 63) + 1;
    return .{
        @intCast(head),
        @intCast((sec & 0x3F) | ((cyl >> 2) & 0xC0)),
        @intCast(cyl & 0xFF),
    };
}

pub fn isFatType(t: u8) bool {
    return switch (t) {
        TYPE_FAT12,
        TYPE_FAT16_LT32M,
        TYPE_FAT16B,
        TYPE_FAT32_CHS,
        TYPE_FAT32_LBA,
        TYPE_FAT16_LBA,
        => true,
        else => false,
    };
}

pub fn typeName(t: u8) []const u8 {
    return switch (t) {
        TYPE_EMPTY => "Empty",
        TYPE_FAT12 => "FAT12",
        TYPE_FAT16_LT32M => "FAT16 <32M",
        TYPE_EXTENDED => "Extended",
        TYPE_FAT16B => "FAT16B",
        TYPE_NTFS_EXFAT => "NTFS/exFAT",
        TYPE_FAT32_CHS => "FAT32 CHS",
        TYPE_FAT32_LBA => "FAT32 LBA",
        TYPE_FAT16_LBA => "FAT16 LBA",
        TYPE_EXTENDED_LBA => "Extended LBA",
        0x82 => "Linux swap",
        0x83 => "Linux",
        TYPE_GPT_PROTECTIVE => "GPT Protective",
        0xEF => "EFI System",
        else => "Unknown",
    };
}

pub fn parseEntries(sector: *const [512]u8) [4]PartitionEntry {
    var entries: [4]PartitionEntry = undefined;
    for (0..4) |i| {
        const base = 446 + i * 16;
        entries[i] = .{
            .status = sector[base + 0],
            .start_chs = sector[base + 1 ..][0..3].*,
            .part_type = sector[base + 4],
            .end_chs = sector[base + 5 ..][0..3].*,
            .start_lba = std.mem.readInt(u32, sector[base + 8 ..][0..4], .little),
            .sector_count = std.mem.readInt(u32, sector[base + 12 ..][0..4], .little),
        };
    }
    return entries;
}

pub fn readDiskSignature(sector: *const [512]u8) u32 {
    return std.mem.readInt(u32, sector[440..444], .little);
}

pub fn isGptProtective(sector: *const [512]u8) bool {
    if (sector[510] != 0x55 or sector[511] != 0xAA) return false;
    const entries = parseEntries(sector);
    for (entries) |e| {
        if (e.part_type == TYPE_GPT_PROTECTIVE) return true;
    }
    return false;
}

/// Returns true when `sector` looks like a FAT Volume Boot Record (superfloppy)
/// rather than an MBR, so a superfloppy VBR is never mistaken for an MBR.
pub fn looksLikeFatVbr(sector: *const [512]u8) bool {
    if (sector[510] != 0x55 or sector[511] != 0xAA) return false;
    if (sector[0] != 0xEB and sector[0] != 0xE9) return false;

    const bytes_per_sec = std.mem.readInt(u16, sector[11..13], .little);
    if (bytes_per_sec != 512) return false;

    const spc = sector[13];
    if (spc == 0 or spc > 128 or (spc & (spc - 1)) != 0) return false;

    const rsvd = std.mem.readInt(u16, sector[14..16], .little);
    if (rsvd < 1) return false;

    const num_fats = sector[16];
    if (num_fats < 1 or num_fats > 2) return false;

    const tot16 = std.mem.readInt(u16, sector[19..21], .little);
    const tot32 = std.mem.readInt(u32, sector[32..36], .little);
    return tot16 != 0 or tot32 != 0;
}

pub fn isValidMbr(sector: *const [512]u8) bool {
    if (sector[510] != 0x55 or sector[511] != 0xAA) return false;
    if (looksLikeFatVbr(sector)) return false;
    const entries = parseEntries(sector);
    for (entries) |e| {
        if (e.status != 0x00 and e.status != 0x80) return false;
    }
    return true;
}

pub fn initEmpty(sector: *[512]u8, disk_sig: u32) void {
    const empty_entries: [4]PartitionEntry = @splat(.{});
    writeTable(sector, &empty_entries, disk_sig, false);
}

pub fn writeTable(
    sector: *[512]u8,
    entries: *const [4]PartitionEntry,
    disk_sig: u32,
    preserve_boot: bool,
) void {
    if (!preserve_boot) {
        @memset(sector[0..440], 0);
    }
    const sig: u32 = if (disk_sig != 0) disk_sig else DEFAULT_DISK_SIG;
    std.mem.writeInt(u32, sector[440..444], sig, .little);
    sector[444] = 0x00;
    sector[445] = 0x00;

    for (entries, 0..) |e, i| {
        const base = 446 + i * 16;
        if (e.part_type == TYPE_EMPTY or e.sector_count == 0) {
            @memset(sector[base .. base + 16], 0);
        } else {
            const end_lba = @as(u64, e.start_lba) + @as(u64, e.sector_count) - 1;
            const start_chs = lbaToChs(e.start_lba);
            const end_chs = lbaToChs(end_lba);
            sector[base + 0] = e.status;
            @memcpy(sector[base + 1 ..][0..3], &start_chs);
            sector[base + 4] = e.part_type;
            @memcpy(sector[base + 5 ..][0..3], &end_chs);
            std.mem.writeInt(u32, sector[base + 8 ..][0..4], e.start_lba, .little);
            std.mem.writeInt(u32, sector[base + 12 ..][0..4], e.sector_count, .little);
        }
    }

    sector[510] = 0x55;
    sector[511] = 0xAA;
}

pub fn validateTable(entries: *const [4]PartitionEntry, dev_sectors: u64) ValidateError!void {
    const max_end = @min(dev_sectors, MAX_MBR_LBA);
    var active_count: usize = 0;

    for (entries) |e| {
        if (e.status != 0x00 and e.status != 0x80) return error.InvalidStatus;
        if (e.part_type == TYPE_GPT_PROTECTIVE) return error.GptNotSupported;
        if (e.part_type == TYPE_EMPTY) {
            if (e.status != 0x00) return error.InvalidStatus;
            continue;
        }
        if (e.status == 0x80) {
            active_count += 1;
            if (active_count > 1) return error.TooManyActive;
        }
        const start: u64 = e.start_lba;
        const count: u64 = e.sector_count;
        const end: u64 = start + count;
        if (start == 0 or count == 0 or end > max_end) {
            return error.InvalidBounds;
        }
    }

    for (0..4) |i| {
        if (entries[i].part_type == TYPE_EMPTY) continue;
        const s1: u64 = entries[i].start_lba;
        const e1: u64 = s1 + entries[i].sector_count;
        for (i + 1..4) |j| {
            if (entries[j].part_type == TYPE_EMPTY) continue;
            const s2: u64 = entries[j].start_lba;
            const e2: u64 = s2 + entries[j].sector_count;
            if (s1 < e2 and s2 < e1) return error.OverlappingPartitions;
        }
    }
}

/// Microsoft 1 MiB alignment (2048 sectors) on disks >= 4 MiB, or classic
/// 63-sector track alignment on tiny < 4 MiB disks.
pub fn alignGranularity(dev_sectors: u64) u64 {
    return if (dev_sectors >= 8192) 2048 else 63;
}

fn alignUp(val: u64, gran: u64) u64 {
    const rem = val % gran;
    return if (rem == 0) val else val + (gran - rem);
}

pub fn findFreeGap(entries: *const [4]PartitionEntry, dev_sectors: u64, req_sectors: u64) ?Gap {
    const align_g = alignGranularity(dev_sectors);
    const disk_end = @min(dev_sectors, MAX_MBR_LBA);
    if (disk_end <= align_g) return null;

    const Interval = struct { start: u64, end: u64 };
    var used: [4]Interval = undefined;
    var used_cnt: usize = 0;

    for (entries) |e| {
        if (e.part_type == TYPE_EMPTY or e.sector_count == 0) continue;
        const s: u64 = e.start_lba;
        const end: u64 = @min(s + @as(u64, e.sector_count), disk_end);
        if (end > s) {
            used[used_cnt] = .{ .start = s, .end = end };
            used_cnt += 1;
        }
    }

    // Insertion-sort up to 4 occupied intervals by start LBA.
    if (used_cnt > 1) {
        for (1..used_cnt) |i| {
            const key = used[i];
            var j = i;
            while (j > 0 and used[j - 1].start > key.start) : (j -= 1) {
                used[j] = used[j - 1];
            }
            used[j] = key;
        }
    }

    var best: ?Gap = null;
    var cur: u64 = align_g;

    for (used[0..used_cnt]) |iv| {
        if (iv.end <= cur) continue;
        if (iv.start > cur) {
            const gap_start = alignUp(cur, align_g);
            const gap_end = @min(iv.start, disk_end);
            if (gap_end > gap_start) {
                const avail = gap_end - gap_start;
                if (req_sectors == 0) {
                    if (best == null or avail > best.?.sector_count) {
                        best = .{ .start_lba = gap_start, .sector_count = avail };
                    }
                } else if (avail >= req_sectors) {
                    return .{ .start_lba = gap_start, .sector_count = req_sectors };
                }
            }
        }
        cur = @max(cur, iv.end);
    }

    if (cur < disk_end) {
        const gap_start = alignUp(cur, align_g);
        if (disk_end > gap_start) {
            const avail = disk_end - gap_start;
            if (req_sectors == 0) {
                if (best == null or avail > best.?.sector_count) {
                    best = .{ .start_lba = gap_start, .sector_count = avail };
                }
            } else if (avail >= req_sectors) {
                return .{ .start_lba = gap_start, .sector_count = req_sectors };
            }
        }
    }

    return best;
}

pub fn setActive(entries: *[4]PartitionEntry, slot: usize) bool {
    if (slot >= 4) return false;
    if (entries[slot].part_type == TYPE_EMPTY or entries[slot].sector_count == 0) return false;
    for (entries) |*e| {
        e.status = 0x00;
    }
    entries[slot].status = 0x80;
    return true;
}

pub fn suggestFatType(sector_count: u64, start_lba: u64) u8 {
    if (sector_count <= 8192) return TYPE_FAT12;
    if (sector_count < 65536) {
        return if (start_lba + sector_count < CHS_MAX_LBA) TYPE_FAT16_LT32M else TYPE_FAT16_LBA;
    }
    if (sector_count < 131072) return TYPE_FAT16_LBA;
    return TYPE_FAT32_LBA;
}

// --- Host Unit Tests ---

test "lbaToChs encoding and saturation" {
    // LBA 0 -> C=0, H=0, S=1
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 0 }, &lbaToChs(0));
    // LBA 63 -> C=0, H=1, S=1
    try std.testing.expectEqualSlices(u8, &.{ 1, 1, 0 }, &lbaToChs(63));
    // LBA 2048: cyl=0, head=32, sec=33 -> {32, 33, 0}
    try std.testing.expectEqualSlices(u8, &.{ 32, 33, 0 }, &lbaToChs(2048));
    // High cylinder (cyl=1023 = 0x3FF, head=254, sec=63) at LBA = 1024*255*63 - 1
    try std.testing.expectEqualSlices(u8, &.{ 0xFE, 0xFF, 0xFF }, &lbaToChs(CHS_MAX_LBA - 1));
    // Saturation beyond 1024 cylinders
    try std.testing.expectEqualSlices(u8, &.{ 0xFE, 0xFF, 0xFF }, &lbaToChs(CHS_MAX_LBA));
    try std.testing.expectEqualSlices(u8, &.{ 0xFE, 0xFF, 0xFF }, &lbaToChs(100_000_000));
}

test "alignment granularity: 2048 on >=4 MiB and 63 on <4 MiB" {
    try std.testing.expectEqual(@as(u64, 63), alignGranularity(2880));
    try std.testing.expectEqual(@as(u64, 63), alignGranularity(8191));
    try std.testing.expectEqual(@as(u64, 2048), alignGranularity(8192));
    try std.testing.expectEqual(@as(u64, 2048), alignGranularity(131072));
}

test "GPT protective detection and VBR vs MBR discrimination" {
    var sec: [512]u8 = @splat(0);
    // Blank sector -> neither GPT nor valid MBR nor VBR
    try std.testing.expect(!isGptProtective(&sec));
    try std.testing.expect(!looksLikeFatVbr(&sec));
    try std.testing.expect(!isValidMbr(&sec));

    // Empty MBR -> valid MBR, not GPT, not VBR
    initEmpty(&sec, 0x1234_5678);
    try std.testing.expect(!isGptProtective(&sec));
    try std.testing.expect(!looksLikeFatVbr(&sec));
    try std.testing.expect(isValidMbr(&sec));
    try std.testing.expectEqual(@as(u32, 0x1234_5678), readDiskSignature(&sec));

    // GPT protective entry in slot 0
    var gpt_entries: [4]PartitionEntry = @splat(.{});
    gpt_entries[0] = .{
        .status = 0x00,
        .part_type = TYPE_GPT_PROTECTIVE,
        .start_lba = 1,
        .sector_count = 10000,
    };
    writeTable(&sec, &gpt_entries, 0, false);
    try std.testing.expect(isGptProtective(&sec));
    try std.testing.expectError(error.GptNotSupported, validateTable(&gpt_entries, 20000));

    // FAT superfloppy VBR -> looksLikeFatVbr true, isValidMbr false
    var vbr: [512]u8 = @splat(0);
    vbr[0] = 0xEB;
    vbr[1] = 0x58;
    vbr[2] = 0x90;
    std.mem.writeInt(u16, vbr[11..13], 512, .little);
    vbr[13] = 1;
    std.mem.writeInt(u16, vbr[14..16], 32, .little);
    vbr[16] = 2;
    std.mem.writeInt(u32, vbr[32..36], 131072, .little);
    vbr[510] = 0x55;
    vbr[511] = 0xAA;
    try std.testing.expect(looksLikeFatVbr(&vbr));
    try std.testing.expect(!isValidMbr(&vbr));
}

test "writeTable preserves boot code when requested and recomputes CHS" {
    var sec: [512]u8 = @splat(0);
    sec[0] = 0xFA;
    sec[1] = 0x33;
    sec[439] = 0x90;

    var entries: [4]PartitionEntry = @splat(.{});
    entries[0] = .{
        .status = 0x80,
        .part_type = TYPE_FAT32_LBA,
        .start_lba = 2048,
        .sector_count = 131072,
    };
    entries[2] = .{
        .status = 0x00,
        .part_type = TYPE_FAT16_LBA,
        .start_lba = 200000,
        .sector_count = 65536,
    };

    writeTable(&sec, &entries, 0xAABB_CCDD, true);
    try std.testing.expectEqual(@as(u8, 0xFA), sec[0]);
    try std.testing.expectEqual(@as(u8, 0x33), sec[1]);
    try std.testing.expectEqual(@as(u8, 0x90), sec[439]);
    try std.testing.expectEqual(@as(u32, 0xAABB_CCDD), readDiskSignature(&sec));
    try std.testing.expectEqual(@as(u8, 0x00), sec[444]);
    try std.testing.expectEqual(@as(u8, 0x00), sec[445]);
    try std.testing.expect(isValidMbr(&sec));

    const parsed = parseEntries(&sec);
    try std.testing.expectEqualSlices(u8, &lbaToChs(2048), &parsed[0].start_chs);
    try std.testing.expectEqualSlices(u8, &lbaToChs(2048 + 131072 - 1), &parsed[0].end_chs);
    try std.testing.expectEqual(@as(u8, TYPE_EMPTY), parsed[1].part_type);
    try std.testing.expectEqual(@as(u32, 0), parsed[1].start_lba);

    // preserve_boot=false wipes bootstrap code
    writeTable(&sec, &entries, 0, false);
    try std.testing.expectEqual(@as(u8, 0x00), sec[0]);
    try std.testing.expect(readDiskSignature(&sec) != 0);
}

test "validateTable rejects overlaps, multiple active, invalid status, and out-of-bounds" {
    const dev_secs: u64 = 100_000;

    // Overlap
    var overlap: [4]PartitionEntry = @splat(.{});
    overlap[0] = .{ .part_type = TYPE_FAT16B, .start_lba = 2048, .sector_count = 10000 };
    overlap[1] = .{ .part_type = TYPE_FAT16B, .start_lba = 12000, .sector_count = 10000 };
    try std.testing.expectError(error.OverlappingPartitions, validateTable(&overlap, dev_secs));

    // Adjacent partitions are valid
    overlap[1].start_lba = 12048;
    try validateTable(&overlap, dev_secs);

    // Multiple active
    overlap[0].status = 0x80;
    overlap[1].status = 0x80;
    try std.testing.expectError(error.TooManyActive, validateTable(&overlap, dev_secs));

    // setActive clears others
    try std.testing.expect(setActive(&overlap, 1));
    try std.testing.expectEqual(@as(u8, 0x00), overlap[0].status);
    try std.testing.expectEqual(@as(u8, 0x80), overlap[1].status);
    try validateTable(&overlap, dev_secs);

    // Invalid status
    overlap[2] = .{ .status = 0x01, .part_type = TYPE_FAT12, .start_lba = 30000, .sector_count = 1000 };
    try std.testing.expectError(error.InvalidStatus, validateTable(&overlap, dev_secs));

    // Out-of-bounds & 32-bit clamping
    var oob: [4]PartitionEntry = @splat(.{});
    oob[0] = .{ .part_type = TYPE_FAT32_LBA, .start_lba = 2048, .sector_count = 99000 };
    try std.testing.expectError(error.InvalidBounds, validateTable(&oob, dev_secs));

    var big: [4]PartitionEntry = @splat(.{});
    big[0] = .{ .part_type = TYPE_FAT32_LBA, .start_lba = 0xFFFF_FF00, .sector_count = 0x200 };
    try std.testing.expectError(error.InvalidBounds, validateTable(&big, 0x2_0000_0000));
}

test "findFreeGap packs 4 partitions cleanly and finds middle gaps" {
    const dev_secs: u64 = 200_000;
    var entries: [4]PartitionEntry = @splat(.{});

    // Empty disk: max gap starts at 2048
    const g0 = findFreeGap(&entries, dev_secs, 0).?;
    try std.testing.expectEqual(@as(u64, 2048), g0.start_lba);
    try std.testing.expectEqual(@as(u64, dev_secs - 2048), g0.sector_count);

    // Add 4096-sector partition at slot 0, then 8192 at slot 1, then 4096 at slot 2
    const g1 = findFreeGap(&entries, dev_secs, 4096).?;
    entries[0] = .{ .part_type = TYPE_FAT12, .start_lba = @intCast(g1.start_lba), .sector_count = @intCast(g1.sector_count) };
    try std.testing.expectEqual(@as(u64, 2048), g1.start_lba);

    const g2 = findFreeGap(&entries, dev_secs, 8192).?;
    entries[1] = .{ .part_type = TYPE_FAT16_LT32M, .start_lba = @intCast(g2.start_lba), .sector_count = @intCast(g2.sector_count) };
    try std.testing.expectEqual(@as(u64, 6144), g2.start_lba);

    const g3 = findFreeGap(&entries, dev_secs, 4096).?;
    entries[2] = .{ .part_type = TYPE_FAT12, .start_lba = @intCast(g3.start_lba), .sector_count = @intCast(g3.sector_count) };
    try std.testing.expectEqual(@as(u64, 14336), g3.start_lba);

    // Delete middle slot 1 -> creates 8192-sector gap at 6144
    entries[1] = .{};
    // Requesting 16384 skips the 8192 middle gap and places after slot 2 (at 18432)
    const g4 = findFreeGap(&entries, dev_secs, 16384).?;
    try std.testing.expectEqual(@as(u64, 18432), g4.start_lba);
    try std.testing.expectEqual(@as(u64, 16384), g4.sector_count);

    // Requesting 4096 fits in the 8192 middle gap at 6144!
    const g5 = findFreeGap(&entries, dev_secs, 4096).?;
    try std.testing.expectEqual(@as(u64, 6144), g5.start_lba);
    try std.testing.expectEqual(@as(u64, 4096), g5.sector_count);

    // Tiny <4 MiB disk uses 63-sector alignment
    const tiny_empty: [4]PartitionEntry = @splat(.{});
    const gt = findFreeGap(&tiny_empty, 2880, 0).?;
    try std.testing.expectEqual(@as(u64, 63), gt.start_lba);
    try std.testing.expectEqual(@as(u64, 2880 - 63), gt.sector_count);

    // 32-bit LBA clamping on >2 TiB disk
    const huge_gap = findFreeGap(&tiny_empty, 0x2_0000_0000, 0).?;
    try std.testing.expectEqual(@as(u64, 2048), huge_gap.start_lba);
    try std.testing.expectEqual(MAX_MBR_LBA - 2048, huge_gap.sector_count);
}

test "suggestFatType and type helpers" {
    try std.testing.expectEqual(TYPE_FAT12, suggestFatType(2880, 63));
    try std.testing.expectEqual(TYPE_FAT16_LT32M, suggestFatType(32768, 2048));
    try std.testing.expectEqual(TYPE_FAT16_LBA, suggestFatType(32768, CHS_MAX_LBA));
    try std.testing.expectEqual(TYPE_FAT16_LBA, suggestFatType(65536, 2048));
    try std.testing.expectEqual(TYPE_FAT32_LBA, suggestFatType(131072, 2048));
    try std.testing.expect(isFatType(TYPE_FAT12));
    try std.testing.expect(isFatType(TYPE_FAT32_LBA));
    try std.testing.expect(!isFatType(TYPE_GPT_PROTECTIVE));
    try std.testing.expect(!isFatType(TYPE_EMPTY));
}
