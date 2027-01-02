//! Pure-Zig Freestanding Read/Write FAT12 / FAT16 / FAT32 Filesystem (`VFS_FAT32`).
//!
//! Strictly architecture- and platform-independent: talks to block devices
//! exclusively through an injectable `BlockOps` interface (defaulting to
//! `blkdev.zig` in kernel builds and a RAM-disk mock in host unit tests).
//!
//! Implements TurboDOS `FATMGR.A` semantics (Phase 2 Step 2 read/write):
//! - MBR partition detection (`0` = auto superfloppy or first FAT MBR, `1..4` explicit)
//! - Strict Microsoft FAT specification BPB validation & FAT12/16/32 classification
//! - 8-slot 512-byte write-back LRU sector cache with error retry/ignore/abort
//! - Per-drive CWD & `FATDIR` (`T-41`) navigation & directory write ops
//!   (`CHDIR`, `GETCWD` `DH=0xFA`, `TEST`/`SPACE`, `MKDIR`, `RMDIR`, `DOFIND`,
//!   `DOATTR`, `RENAME`)
//! - 64-slot open file table with `0xFA71` FCB handle tokens & cached cluster cursor
//! - Reading by path and handle, with long names (`openPath` and what follows it)
//! - Full FAT12/16/32 cluster allocation, chain freeing/truncation, and FSInfo sync
//! - Strict Global (`ATTR_SYSTEM = 0x04`) enforcement when `current_user != 0`
//! - Hardware & volume read-only enforcement

const std = @import("std");
const blkdev = @import("../blkdev.zig");
const netreq = @import("../netreq.zig");
const tdfsd_fs = @import("tdfsd_fs.zig");
const names = @import("fat_names.zig");
const paths = @import("paths.zig");

pub const MAX_DRIVES: usize = 16;
/// For all sessions together, with the directories that are being read.
pub const MAX_OPEN_FILES: usize = 64;
pub const MAX_RECORD_LOCKS: usize = 32;
pub const MAX_DIR_IDS: usize = 32;
pub const CACHE_SLOTS: usize = 8;

pub const ATTR_READ_ONLY: u8 = 0x01;
pub const ATTR_HIDDEN: u8 = 0x02;
pub const ATTR_SYSTEM: u8 = 0x04;
pub const ATTR_VOLUME_ID: u8 = 0x08;
pub const ATTR_DIRECTORY: u8 = 0x10;
pub const ATTR_ARCHIVE: u8 = 0x20;
pub const ATTR_LONG_NAME: u8 = 0x0F;

const HANDLE_MAGIC_0: u8 = 0xFA;
const HANDLE_MAGIC_1: u8 = 0x71;
const SEARCH_MAGIC_0: u8 = 0xFA;
const SEARCH_MAGIC_1: u8 = 0x72;

pub const Error = error{
    InvalidDrive,
    NotReady,
    IoError,
    CorruptFat,
    BadCluster,
    PathTooLong,
    InvalidArgument,
    ServerAbort,
    DriveLocked,
} || blkdev.Error;

pub const FatType = enum {
    fat12,
    fat16,
    fat32,
};

pub const DosDateTime = paths.DosDateTime;

pub const ClockFn = *const fn () DosDateTime;
pub const UptimeFn = *const fn () u64;

pub const BlockOps = struct {
    readSectors: *const fn (dev_idx: usize, lba: u64, count: usize, buf: []u8) blkdev.Error!void,
    writeSectors: *const fn (dev_idx: usize, lba: u64, count: usize, buf: []const u8) blkdev.Error!void,
    flush: *const fn (dev_idx: usize) blkdev.Error!void,
    sectorCount: *const fn (dev_idx: usize) u64,
    sectorSize: *const fn (dev_idx: usize) u32,
    isReadOnly: *const fn (dev_idx: usize) bool,
};

fn defaultReadSectors(dev_idx: usize, lba: u64, count: usize, buf: []u8) blkdev.Error!void {
    return blkdev.readSectors(dev_idx, lba, count, buf);
}

fn defaultWriteSectors(dev_idx: usize, lba: u64, count: usize, buf: []const u8) blkdev.Error!void {
    return blkdev.writeSectors(dev_idx, lba, count, buf);
}

fn defaultFlush(dev_idx: usize) blkdev.Error!void {
    return blkdev.flush(dev_idx);
}

fn defaultSectorCount(dev_idx: usize) u64 {
    return if (blkdev.deviceInfo(dev_idx)) |info| info.sector_count else 0;
}

fn defaultSectorSize(dev_idx: usize) u32 {
    return if (blkdev.deviceInfo(dev_idx)) |info| info.sector_size else 0;
}

fn defaultIsReadOnly(dev_idx: usize) bool {
    return if (blkdev.deviceInfo(dev_idx)) |info| info.read_only else true;
}

pub const default_block_ops: BlockOps = .{
    .readSectors = defaultReadSectors,
    .writeSectors = defaultWriteSectors,
    .flush = defaultFlush,
    .sectorCount = defaultSectorCount,
    .sectorSize = defaultSectorSize,
    .isReadOnly = defaultIsReadOnly,
};

// --- On-disk structures with comptime size/offset checks ---

pub const MbrPartEntry = extern struct {
    boot_ind: u8,
    chs_start: [3]u8,
    part_type: u8,
    chs_end: [3]u8,
    start_lba: u32 align(1),
    sector_count: u32 align(1),
};

pub const MbrSector = extern struct {
    boot_code: [446]u8,
    partitions: [4]MbrPartEntry,
    signature: u16 align(1),
};

pub const BpbCommon = extern struct {
    jmp_boot: [3]u8,
    oem_name: [8]u8,
    bytes_per_sec: u16 align(1),
    sec_per_clus: u8,
    rsvd_sec_cnt: u16 align(1),
    num_fats: u8,
    root_ent_cnt: u16 align(1),
    tot_sec_16: u16 align(1),
    media: u8,
    fat_sz_16: u16 align(1),
    sec_per_trk: u16 align(1),
    num_heads: u16 align(1),
    hidd_sec: u32 align(1),
    tot_sec_32: u32 align(1),
};

pub const BpbFat32Ext = extern struct {
    fat_sz_32: u32 align(1),
    ext_flags: u16 align(1),
    fs_ver: u16 align(1),
    root_clus: u32 align(1),
    fs_info: u16 align(1),
    bk_boot_sec: u16 align(1),
    reserved: [12]u8,
    drv_num: u8,
    reserved1: u8,
    boot_sig: u8,
    vol_id: u32 align(1),
    vol_lab: [11]u8,
    fil_sys_type: [8]u8,
};

pub const FsInfoSector = extern struct {
    lead_sig: u32 align(1),
    reserved1: [480]u8,
    struc_sig: u32 align(1),
    free_count: u32 align(1),
    next_free: u32 align(1),
    reserved2: [12]u8,
    trail_sig: u32 align(1),
};

pub const DirEntry = extern struct {
    name: [11]u8,
    attr: u8,
    nt_res: u8,
    crt_time_tenth: u8,
    crt_time: u16 align(1),
    crt_date: u16 align(1),
    lst_acc_date: u16 align(1),
    fst_clus_hi: u16 align(1),
    wrt_time: u16 align(1),
    wrt_date: u16 align(1),
    fst_clus_lo: u16 align(1),
    file_size: u32 align(1),
};

comptime {
    if (@sizeOf(MbrPartEntry) != 16) @compileError("MbrPartEntry must be 16 bytes");
    if (@offsetOf(MbrPartEntry, "part_type") != 4) @compileError("MbrPartEntry.part_type offset");
    if (@offsetOf(MbrPartEntry, "start_lba") != 8) @compileError("MbrPartEntry.start_lba offset");
    if (@offsetOf(MbrPartEntry, "sector_count") != 12) @compileError("MbrPartEntry.sector_count offset");

    if (@sizeOf(MbrSector) != 512) @compileError("MbrSector must be 512 bytes");
    if (@offsetOf(MbrSector, "partitions") != 446) @compileError("MbrSector.partitions offset");
    if (@offsetOf(MbrSector, "signature") != 510) @compileError("MbrSector.signature offset");

    if (@sizeOf(BpbCommon) != 36) @compileError("BpbCommon must be 36 bytes");
    if (@offsetOf(BpbCommon, "bytes_per_sec") != 11) @compileError("BpbCommon.bytes_per_sec offset");
    if (@offsetOf(BpbCommon, "sec_per_clus") != 13) @compileError("BpbCommon.sec_per_clus offset");
    if (@offsetOf(BpbCommon, "rsvd_sec_cnt") != 14) @compileError("BpbCommon.rsvd_sec_cnt offset");
    if (@offsetOf(BpbCommon, "num_fats") != 16) @compileError("BpbCommon.num_fats offset");
    if (@offsetOf(BpbCommon, "root_ent_cnt") != 17) @compileError("BpbCommon.root_ent_cnt offset");
    if (@offsetOf(BpbCommon, "tot_sec_16") != 19) @compileError("BpbCommon.tot_sec_16 offset");
    if (@offsetOf(BpbCommon, "fat_sz_16") != 22) @compileError("BpbCommon.fat_sz_16 offset");
    if (@offsetOf(BpbCommon, "tot_sec_32") != 32) @compileError("BpbCommon.tot_sec_32 offset");

    if (@sizeOf(BpbFat32Ext) != 54) @compileError("BpbFat32Ext must be 54 bytes");
    if (@offsetOf(BpbFat32Ext, "fat_sz_32") != 0) @compileError("BpbFat32Ext.fat_sz_32 offset");
    if (@offsetOf(BpbFat32Ext, "root_clus") != 8) @compileError("BpbFat32Ext.root_clus offset");
    if (@offsetOf(BpbFat32Ext, "fs_info") != 12) @compileError("BpbFat32Ext.fs_info offset");

    if (@sizeOf(FsInfoSector) != 512) @compileError("FsInfoSector must be 512 bytes");
    if (@offsetOf(FsInfoSector, "struc_sig") != 484) @compileError("FsInfoSector.struc_sig offset");
    if (@offsetOf(FsInfoSector, "free_count") != 488) @compileError("FsInfoSector.free_count offset");
    if (@offsetOf(FsInfoSector, "trail_sig") != 508) @compileError("FsInfoSector.trail_sig offset");

    if (@sizeOf(DirEntry) != 32) @compileError("DirEntry must be 32 bytes");
    if (@offsetOf(DirEntry, "name") != 0) @compileError("DirEntry.name offset");
    if (@offsetOf(DirEntry, "attr") != 11) @compileError("DirEntry.attr offset");
    if (@offsetOf(DirEntry, "fst_clus_hi") != 20) @compileError("DirEntry.fst_clus_hi offset");
    if (@offsetOf(DirEntry, "wrt_time") != 22) @compileError("DirEntry.wrt_time offset");
    if (@offsetOf(DirEntry, "wrt_date") != 24) @compileError("DirEntry.wrt_date offset");
    if (@offsetOf(DirEntry, "fst_clus_lo") != 26) @compileError("DirEntry.fst_clus_lo offset");
    if (@offsetOf(DirEntry, "file_size") != 28) @compileError("DirEntry.file_size offset");
}

// --- Write-Back LRU Sector Cache ---

const SectorKind = enum(u8) { data, fat, dir, fsinfo };

const CacheSlot = struct {
    valid: bool = false,
    dirty: bool = false,
    ignored: bool = false,
    kind: SectorKind = .data,
    drv_idx: u8 = 0,
    dev_idx: u8 = 0,
    owner_session: u16 = 0,
    lba: u64 = 0,
    stamp: u64 = 0,
    data: [512]u8 = @splat(0),
};

fn markDirtyWithOwner(slot: *CacheSlot, kind: SectorKind, owner_sid: u16) void {
    slot.kind = kind;
    slot.dirty = true;
    slot.owner_session = owner_sid;
}

fn markDirty(slot: *CacheSlot, kind: SectorKind) void {
    markDirtyWithOwner(slot, kind, currentFs().session_id);
}

var sector_cache: [CACHE_SLOTS]CacheSlot = @splat(.{});
var cache_clock: u64 = 0;
var flushing_foreign_session: bool = false;

fn invalidateCache() void {
    sector_cache = @splat(.{});
    cache_clock = 0;
}

fn invalidateDeviceCache(dev_idx: u8) void {
    for (&sector_cache) |*slot| {
        if (slot.valid and slot.dev_idx == dev_idx) {
            if (slot.dirty) {
                flushSlot(slot) catch {};
            }
            slot.* = .{};
        }
    }
}

fn nextCacheStamp() u64 {
    cache_clock +%= 1;
    if (cache_clock == 0) {
        for (&sector_cache, 0..) |*slot, i| {
            slot.stamp = if (slot.valid) i + 1 else 0;
        }
        cache_clock = CACHE_SLOTS + 1;
    }
    return cache_clock;
}

fn readSectorWithRetry(
    drv_idx: u8,
    dev_idx: u8,
    lba: u64,
    out: *[512]u8,
    interactive: bool,
) Error!bool {
    while (true) {
        block_ops.readSectors(dev_idx, lba, 1, out) catch |err| {
            // Nothing that the user does brings the old medium back.
            if (!interactive or blkdev.isMediaOther(dev_idx)) return err;
            const info: netreq.DiskErrorInfo = .{
                .err_type = 0, // Read Error
                .drive = drv_idx,
                .track = @truncate(lba >> 5),
                .sector = @intCast(lba & 31),
                .count = 1,
            };
            const choice = netreq.promptDiskError(&info, 0xFFFF) orelse return err;
            switch (choice) {
                'R', 'r' => continue,
                'I', 'i' => {
                    @memset(out, 0);
                    return true;
                },
                else => return error.ServerAbort,
            }
        };
        return false;
    }
}

fn writeSectorWithRetry(drv_idx: u8, dev_idx: u8, lba: u64, data: *const [512]u8) Error!void {
    while (true) {
        block_ops.writeSectors(dev_idx, lba, 1, data) catch |err| {
            if (err == error.ReadOnly) return error.ReadOnly;
            if (blkdev.isMediaOther(dev_idx)) return err;
            const info: netreq.DiskErrorInfo = .{
                .err_type = 1, // Write Error
                .drive = drv_idx,
                .track = @truncate(lba >> 5),
                .sector = @intCast(lba & 31),
                .count = 1,
            };
            const choice = netreq.promptDiskError(&info, 0xFFFF) orelse return err;
            switch (choice) {
                'R', 'r' => continue,
                'I', 'i' => return,
                else => return error.ServerAbort,
            }
        };
        return;
    }
}

fn driveUsesDevice(drv_idx: u8, dev_idx: u8) bool {
    if (drv_idx >= MAX_DRIVES) return false;
    return switch (drives[drv_idx].mount) {
        .mounted => |vol| vol.dev_idx == dev_idx,
        .unprobed => drives[drv_idx].configured and drives[drv_idx].dev_idx == dev_idx,
    };
}

fn markHandlesDamagedForSession(dev_idx: u8, sid: u16) void {
    for (&open_handles) |*h| {
        if (h.used and h.owner_session == sid and driveUsesDevice(h.drv, dev_idx)) {
            h.damaged = true;
        }
    }
    for (&shared_files, 0..) |*sf, sf_idx| {
        if (sf.ref_count > 0 and sf.dirty_meta and driveUsesDevice(sf.drv, dev_idx)) {
            var has_undamaged = false;
            for (&open_handles) |*h| {
                if (h.used and h.shared_idx == sf_idx and !h.damaged) {
                    has_undamaged = true;
                    break;
                }
            }
            if (!has_undamaged or sf.last_writer_session == sid) {
                sf.dirty_meta = false;
            }
        }
    }
}

fn dropSessionDirtySlots(dev_idx: u8, sid: u16) void {
    for (&sector_cache) |*slot| {
        if (slot.dev_idx == dev_idx and slot.dirty and slot.owner_session == sid) {
            slot.dirty = false;
            slot.valid = false;
            slot.ignored = false;
            slot.kind = .data;
            slot.owner_session = 0;
        }
    }
}

fn flushSlotNonInteractive(slot: *CacheSlot) bool {
    if (slot.ignored) {
        slot.dirty = false;
        slot.valid = false;
        slot.ignored = false;
        slot.kind = .data;
        slot.owner_session = 0;
        return false;
    }
    if (slot.valid and slot.dirty) {
        block_ops.writeSectors(slot.dev_idx, slot.lba, 1, &slot.data) catch {
            slot.dirty = false;
            slot.valid = false;
            slot.ignored = false;
            slot.kind = .data;
            slot.owner_session = 0;
            return false;
        };
        slot.dirty = false;
    }
    return true;
}

fn nextClusterNonInteractive(vol: *const FatVolume, cluster: u32) Error!?u32 {
    return nextClusterWithRaw(vol, try readFatRawMode(vol, cluster, false));
}

fn getDirEntryMutNonInteractive(
    vol: *const FatVolume,
    dir_cluster: u32,
    idx: u32,
) Error!?struct { slot: *CacheSlot, off: usize } {
    if (dir_cluster == 0 and vol.fat_type != .fat32) {
        if (idx >= vol.root_ent_cnt) return null;
        const slot = try loadCacheSlot(vol.drv_idx, vol.dev_idx, vol.root_start_lba + (idx / 16), false);
        if (slot.ignored) return error.IoError;
        return .{ .slot = slot, .off = (idx % 16) * 32 };
    }
    const start_clus = if (dir_cluster == 0) vol.root_cluster else dir_cluster;
    if (start_clus < 2 or start_clus >= vol.cluster_count + 2) return error.CorruptFat;
    const entries_per_clus: u32 = @as(u32, vol.sec_per_clus) * 16;
    const target_clus_step = idx / entries_per_clus;
    if (target_clus_step >= vol.cluster_count) return error.CorruptFat;

    var clus = start_clus;
    var step: u32 = 0;
    while (step < target_clus_step) : (step += 1) {
        clus = (try nextClusterNonInteractive(vol, clus)) orelse return null;
    }
    const ent_in_clus = idx % entries_per_clus;
    const lba = clusterToLba(vol, clus) + (ent_in_clus / 16);
    const slot = try loadCacheSlot(vol.drv_idx, vol.dev_idx, lba, false);
    if (slot.ignored) return error.IoError;
    return .{ .slot = slot, .off = (ent_in_clus % 16) * 32 };
}

fn validateClusterChainNonInteractive(vol: *const FatVolume, start_cluster: u32) Error!void {
    if (start_cluster == 0) return;
    if (start_cluster < 2 or start_cluster >= vol.cluster_count + 2) return error.CorruptFat;

    var clus: ?u32 = start_cluster;
    var steps: u32 = 0;
    while (clus) |c| {
        if (steps >= vol.cluster_count) return error.CorruptFat;
        const raw = readFatRawInternal(vol, c, false, true) catch |err| return err;
        clus = nextClusterWithRaw(vol, raw) catch |err| switch (err) {
            error.BadCluster => null,
            else => return err,
        };
        steps += 1;
    }
}

fn flushOtherSessionDirtyNonInteractive(drv: u8, dev_idx: u8, other_sid: u16) void {
    if (flushing_foreign_session) return;
    flushing_foreign_session = true;
    defer flushing_foreign_session = false;

    var had_flushed = false;
    var failed = false;

    for ([_]SectorKind{ .data, .fat }) |kind| {
        for (&sector_cache) |*slot| {
            if (slot.valid and slot.dirty and slot.dev_idx == dev_idx and
                slot.owner_session == other_sid and slot.kind == kind)
            {
                if (flushSlotNonInteractive(slot)) {
                    had_flushed = true;
                } else {
                    failed = true;
                }
            }
        }
    }

    if (failed) {
        markHandlesDamagedForSession(dev_idx, other_sid);
        dropSessionDirtySlots(dev_idx, other_sid);
        return;
    }

    for (&shared_files) |*sf| {
        if (sf.ref_count > 0 and sf.dirty_meta and driveUsesDevice(sf.drv, dev_idx) and
            sf.last_writer_session == other_sid)
        {
            const vol = ensureMountedInternal(sf.drv, false) catch {
                failed = true;
                break;
            };
            if (vol.read_only) {
                sf.dirty_meta = false;
                continue;
            }
            if (sf.file_size == 0 and sf.first_cluster >= 2) {
                validateClusterChainNonInteractive(vol, sf.first_cluster) catch {
                    failed = true;
                    break;
                };
                sf.first_cluster = 0;
                sf.chain_gen +%= 1;
            }
            const loc = (getDirEntryMutNonInteractive(vol, sf.dir_cluster, sf.dir_idx) catch {
                failed = true;
                break;
            }) orelse {
                failed = true;
                break;
            };
            const raw = loc.slot.data[loc.off .. loc.off + 32];
            const dt = getDosDateTime();
            const new_attr = sf.attr | ATTR_ARCHIVE;
            raw[11] = new_attr;
            std.mem.writeInt(u16, raw[18..20], dt.date, .little);
            const hi: u16 = if (vol.fat_type == .fat32) @truncate(sf.first_cluster >> 16) else 0;
            std.mem.writeInt(u16, raw[20..22], hi, .little);
            std.mem.writeInt(u16, raw[22..24], dt.time, .little);
            std.mem.writeInt(u16, raw[24..26], dt.date, .little);
            std.mem.writeInt(u16, raw[26..28], @truncate(sf.first_cluster), .little);
            std.mem.writeInt(u32, raw[28..32], sf.file_size, .little);
            markDirtyWithOwner(loc.slot, .dir, other_sid);
            sf.attr = new_attr;
            sf.dirty_meta = false;
        }
    }

    if (!failed and drv < MAX_DRIVES) {
        switch (drives[drv].mount) {
            .mounted => |*vol| {
                if (vol.dev_idx == dev_idx and !vol.read_only and vol.fs_info_lba != null and vol.fs_info_dirty) {
                    if (loadCacheSlot(vol.drv_idx, vol.dev_idx, vol.fs_info_lba.?, false)) |fsi_slot| {
                        if (!fsi_slot.ignored) {
                            std.mem.writeInt(u32, fsi_slot.data[488..492], vol.free_clusters, .little);
                            std.mem.writeInt(u32, fsi_slot.data[492..496], vol.next_free_hint, .little);
                            markDirtyWithOwner(fsi_slot, .fsinfo, other_sid);
                            vol.fs_info_dirty = false;
                        } else {
                            failed = true;
                        }
                    } else |_| {
                        failed = true;
                    }
                }
            },
            .unprobed => {},
        }
    }

    if (!failed) {
        for ([_]SectorKind{ .dir, .fsinfo }) |kind| {
            for (&sector_cache) |*slot| {
                if (slot.valid and slot.dirty and slot.dev_idx == dev_idx and
                    slot.owner_session == other_sid and slot.kind == kind)
                {
                    if (flushSlotNonInteractive(slot)) {
                        had_flushed = true;
                    } else {
                        failed = true;
                    }
                }
            }
        }
    }

    if (failed) {
        markHandlesDamagedForSession(dev_idx, other_sid);
        dropSessionDirtySlots(dev_idx, other_sid);
        return;
    }

    if (had_flushed) {
        block_ops.flush(dev_idx) catch {};
    }
}

fn prepareSessionMutate(drv: u8, dev_idx: u8) void {
    const cur_sid = currentFs().session_id;
    const prev_sid = last_mutating_session[drv];
    if (prev_sid != 0 and prev_sid != cur_sid) {
        flushOtherSessionDirtyNonInteractive(drv, dev_idx, prev_sid);
    }
    for (&sector_cache) |*slot| {
        if (slot.valid and slot.dirty and slot.dev_idx == dev_idx and
            slot.owner_session != cur_sid and slot.owner_session != 0)
        {
            flushOtherSessionDirtyNonInteractive(slot.drv_idx, dev_idx, slot.owner_session);
        }
    }
    for (&shared_files) |*sf| {
        if (sf.ref_count > 0 and sf.dirty_meta and driveUsesDevice(sf.drv, dev_idx) and
            sf.last_writer_session != 0 and sf.last_writer_session != cur_sid)
        {
            flushOtherSessionDirtyNonInteractive(sf.drv, dev_idx, sf.last_writer_session);
        }
    }
    last_mutating_session[drv] = cur_sid;
}

fn dropDirtyForDevice(dev_idx: u8, aborting_sid: u16) void {
    for (&sector_cache) |*slot| {
        if (slot.dev_idx == dev_idx and slot.dirty and
            (slot.owner_session == aborting_sid or slot.owner_session == 0))
        {
            slot.dirty = false;
            slot.valid = false;
            slot.ignored = false;
            slot.kind = .data;
            slot.owner_session = 0;
        }
    }
    for (&shared_files, 0..) |*sf, sf_idx| {
        if (sf.ref_count > 0 and sf.dirty_meta and driveUsesDevice(sf.drv, dev_idx)) {
            var all_damaged = true;
            for (&open_handles) |*h| {
                if (h.used and h.shared_idx == sf_idx and !h.damaged) {
                    all_damaged = false;
                    break;
                }
            }
            if (sf.last_writer_session == aborting_sid or sf.last_writer_session == 0 or all_damaged) {
                sf.dirty_meta = false;
            }
        }
    }
    for (&sector_cache) |*slot| {
        if (slot.valid and slot.dirty and slot.dev_idx == dev_idx and
            slot.owner_session != aborting_sid and slot.owner_session != 0)
        {
            flushOtherSessionDirtyNonInteractive(slot.drv_idx, dev_idx, slot.owner_session);
        }
    }
    for (&shared_files) |*sf| {
        if (sf.ref_count > 0 and sf.dirty_meta and driveUsesDevice(sf.drv, dev_idx) and
            sf.last_writer_session != aborting_sid and sf.last_writer_session != 0)
        {
            flushOtherSessionDirtyNonInteractive(sf.drv, dev_idx, sf.last_writer_session);
        }
    }
    for (&drives) |*d| {
        switch (d.mount) {
            .mounted => |*vol| {
                if (vol.dev_idx == dev_idx) {
                    vol.fs_info_dirty = false;
                }
            },
            .unprobed => {},
        }
    }
}

fn flushSlot(slot: *CacheSlot) Error!void {
    if (slot.ignored) {
        slot.dirty = false;
        return error.IoError;
    }
    if (slot.valid and slot.dirty) {
        writeSectorWithRetry(slot.drv_idx, slot.dev_idx, slot.lba, &slot.data) catch |err| {
            slot.dirty = false;
            slot.valid = false;
            slot.ignored = false;
            slot.kind = .data;
            slot.owner_session = 0;
            if (err == error.ServerAbort) {
                dropDirtyForDevice(slot.dev_idx, currentFs().session_id);
            }
            return err;
        };
        slot.dirty = false;
    }
}

fn flushDirtyKind(dev_idx: u8, kind: SectorKind) Error!bool {
    const cur_sid = currentFs().session_id;
    var had_dirty = false;
    for (&sector_cache) |*slot| {
        if (slot.valid and slot.dirty and slot.dev_idx == dev_idx and slot.kind == kind) {
            if (!flushing_foreign_session and slot.owner_session != 0 and slot.owner_session != cur_sid) {
                flushOtherSessionDirtyNonInteractive(slot.drv_idx, slot.dev_idx, slot.owner_session);
                had_dirty = true;
            } else {
                try flushSlot(slot);
                had_dirty = true;
            }
        }
    }
    return had_dirty;
}

fn loadCacheSlot(drv_idx: u8, dev_idx: u8, lba: u64, interactive: bool) Error!*CacheSlot {
    for (&sector_cache) |*slot| {
        if (slot.valid and slot.dev_idx == dev_idx and slot.lba == lba) {
            slot.drv_idx = drv_idx;
            slot.stamp = nextCacheStamp();
            return slot;
        }
    }

    var victim_idx: usize = 0;
    var best_tier: u8 = 255;
    var best_stamp: u64 = std.math.maxInt(u64);
    for (&sector_cache, 0..) |*slot, i| {
        const tier: u8 = if (!slot.valid)
            0
        else if (!slot.dirty)
            1
        else if (slot.dev_idx == dev_idx)
            2
        else
            3;
        if (tier < best_tier or (tier == best_tier and slot.stamp < best_stamp)) {
            best_tier = tier;
            best_stamp = slot.stamp;
            victim_idx = i;
            if (tier == 0) break;
        }
    }

    const victim = &sector_cache[victim_idx];
    if (victim.valid and victim.dirty) {
        const cur_sid = currentFs().session_id;
        if (flushing_foreign_session) {
            if (!flushSlotNonInteractive(victim)) return error.IoError;
        } else if (victim.owner_session != 0 and victim.owner_session != cur_sid) {
            flushOtherSessionDirtyNonInteractive(victim.drv_idx, victim.dev_idx, victim.owner_session);
        }
        if (victim.valid and victim.dirty) {
            const is_foreign = victim.dev_idx != dev_idx;
            const v_dev = victim.dev_idx;
            const v_kind = victim.kind;
            if (v_kind == .dir or v_kind == .fat) {
                _ = flushDirtyKind(v_dev, .data) catch |err| blk: {
                    if (!is_foreign) return err;
                    break :blk false;
                };
            }
            if (v_kind == .dir) {
                _ = flushDirtyKind(v_dev, .fat) catch |err| blk: {
                    if (!is_foreign) return err;
                    break :blk false;
                };
            }
            if (victim.valid and victim.dirty) {
                flushSlot(victim) catch |err| {
                    if (!is_foreign) return err;
                };
            }
        }
    }
    victim.valid = false;
    victim.dirty = false;
    victim.ignored = false;
    victim.kind = .data;
    victim.owner_session = 0;
    const ignored = try readSectorWithRetry(drv_idx, dev_idx, lba, &victim.data, interactive);
    victim.valid = true;
    victim.dirty = false;
    victim.ignored = ignored;
    victim.kind = .data;
    victim.drv_idx = drv_idx;
    victim.dev_idx = dev_idx;
    victim.owner_session = 0;
    victim.lba = lba;
    victim.stamp = nextCacheStamp();
    return victim;
}

fn getSectorWithMode(drv_idx: u8, dev_idx: u8, lba: u64, interactive: bool) Error!*const [512]u8 {
    return &(try loadCacheSlot(drv_idx, dev_idx, lba, interactive)).data;
}

fn getSector(drv_idx: u8, dev_idx: u8, lba: u64) Error!*const [512]u8 {
    return getSectorWithMode(drv_idx, dev_idx, lba, true);
}

fn getSectorMut(drv_idx: u8, dev_idx: u8, lba: u64) Error!*CacheSlot {
    const slot = try loadCacheSlot(drv_idx, dev_idx, lba, true);
    if (slot.ignored) return error.IoError;
    return slot;
}

fn flushDevice(drv_idx: u8, dev_idx: u8) Error!void {
    var had_dirty = false;
    if (try flushDirtyKind(dev_idx, .data)) had_dirty = true;
    if (try flushDirtyKind(dev_idx, .fat)) had_dirty = true;
    if (try flushDirtyKind(dev_idx, .dir)) had_dirty = true;

    if (drv_idx < MAX_DRIVES) {
        switch (drives[drv_idx].mount) {
            .mounted => |*vol| {
                if (vol.dev_idx == dev_idx and !vol.read_only and vol.fs_info_lba != null and vol.fs_info_dirty) {
                    try syncFsInfo(vol);
                }
            },
            .unprobed => {},
        }
    }
    if (try flushDirtyKind(dev_idx, .fsinfo)) had_dirty = true;

    if (had_dirty) {
        block_ops.flush(dev_idx) catch |err| switch (err) {
            error.Unsupported => {},
            else => return err,
        };
    }
}

pub fn flushAll() void {
    const cur_sid = currentFs().session_id;
    for (&shared_files) |*sf| {
        if (sf.ref_count > 0 and sf.dirty_meta) {
            if (sf.last_writer_session != 0 and sf.last_writer_session != cur_sid) {
                if (sf.drv < MAX_DRIVES) {
                    const dev_idx = switch (drives[sf.drv].mount) {
                        .mounted => |vol| vol.dev_idx,
                        .unprobed => drives[sf.drv].dev_idx,
                    };
                    flushOtherSessionDirtyNonInteractive(sf.drv, dev_idx, sf.last_writer_session);
                }
            } else {
                flushSharedFile(sf) catch {};
            }
        }
    }
    for (&drives, 0..) |*d, i| {
        switch (d.mount) {
            .mounted => |vol| {
                if (!vol.read_only) {
                    for (&sector_cache) |*slot| {
                        if (slot.valid and slot.dirty and slot.dev_idx == vol.dev_idx and
                            slot.owner_session != 0 and slot.owner_session != cur_sid)
                        {
                            flushOtherSessionDirtyNonInteractive(@intCast(i), vol.dev_idx, slot.owner_session);
                        }
                    }
                    flushDevice(@intCast(i), vol.dev_idx) catch {};
                }
            },
            .unprobed => {},
        }
    }
}

// --- Volume & Drive State ---

/// What tells two volumes apart, from their boot sectors. A copy of a whole stick has
/// the same.
pub const VolumeId = struct {
    serial: u32,
    /// In front of the partition.
    hidden: u32,
    sectors: u32,
};

pub fn volumeId(sec: *const [512]u8) ?VolumeId {
    const bpb: *const BpbCommon = @ptrCast(sec[0..@sizeOf(BpbCommon)]);
    if (std.mem.readInt(u16, sec[510..512], .little) != 0xAA55) return null;
    if (std.mem.littleToNative(u16, bpb.bytes_per_sec) != 512) return null;
    // FAT12 and FAT16 have the serial number where FAT32 has more of its parameters.
    const at: usize = if (bpb.fat_sz_16 != 0) 39 else @sizeOf(BpbCommon) + @offsetOf(BpbFat32Ext, "vol_id");
    const small = std.mem.littleToNative(u16, bpb.tot_sec_16);
    return .{
        .serial = std.mem.readInt(u32, sec[at..][0..4], .little),
        .hidden = std.mem.littleToNative(u32, bpb.hidd_sec),
        .sectors = if (small != 0) small else std.mem.littleToNative(u32, bpb.tot_sec_32),
    };
}

/// Without a question when the drive isn't ready: then it has no volume.
pub fn hasVolume(drv: u8, id: VolumeId) bool {
    const vol = ensureMountedInternal(drv, false) catch return false;
    return std.meta.eql(vol.id, @as(?VolumeId, id));
}

pub const FatVolume = struct {
    drv_idx: u8 = 0,
    dev_idx: u8 = 0,
    fat_type: FatType = .fat16,
    read_only: bool = false,
    part_lba: u64 = 0,
    sec_per_clus: u8 = 1,
    num_fats: u8 = 2,
    fat_start_lba: u64 = 0,
    fat_size_sectors: u32 = 0,
    root_start_lba: u64 = 0,
    root_dir_sectors: u32 = 0,
    root_ent_cnt: u16 = 0,
    root_cluster: u32 = 0,
    data_start_lba: u64 = 0,
    total_sectors: u64 = 0,
    id: ?VolumeId = null,
    cluster_count: u32 = 0,
    free_clusters: u32 = 0,
    fs_info_lba: ?u64 = null,
    fs_info_dirty: bool = false,
    next_free_hint: u32 = 2,
};

const MountState = union(enum) {
    unprobed,
    mounted: FatVolume,
};

const DriveState = struct {
    configured: bool = false,
    dev_idx: u8 = 0,
    part_sel: u16 = 0,
    mount: MountState = .unprobed,
};

pub const DriveCwd = struct {
    cluster: u32 = 0, // 0 = root (even on FAT32)
    path: [124]u8 = initRootPath(),
    len: usize = 1,

    pub fn reset(self: *DriveCwd) void {
        self.cluster = 0;
        self.path = initRootPath();
        self.len = 1;
    }

    fn up(self: *DriveCwd, cluster: u32) void {
        self.cluster = cluster;
        const slash = std.mem.lastIndexOfScalar(u8, self.path[0..self.len], '\\') orelse 0;
        self.len = @max(slash, 1);
        @memset(self.path[self.len..], 0);
    }

    /// False: the path is too long.
    fn down(self: *DriveCwd, name11: *const [11]u8, cluster: u32) bool {
        var buf: [12]u8 = undefined;
        const name = formatTrimmed83(name11, &buf);
        const at = if (self.len > 1) self.len + 1 else 1;
        if (at + name.len >= self.path.len) return false;
        self.path[at - 1] = '\\';
        @memcpy(self.path[at..][0..name.len], name);
        self.len = at + name.len;
        self.cluster = cluster;
        return true;
    }
};

pub const LastSearch = struct {
    active: bool = false,
    drv: u8 = 0,
    dir_cluster: u32 = 0,
    next_idx: u32 = 0,
    pat11: [11]u8 = @splat('?'),
    wild_user: bool = false,
};

pub const SessionFsState = struct {
    session_id: u16 = 0,
    cwds: [MAX_DRIVES]DriveCwd = @splat(.{}),
    last_search: LastSearch = .{},
    kernel_open_mode: bool = false,
    /// The medium of each disk from which its program last read sectors itself.
    raw_media: [blkdev.MAX_DEVICES]?u32 = @splat(null),

    pub fn reset(self: *SessionFsState) void {
        for (&self.cwds) |*c| c.reset();
        self.last_search = .{};
        self.kernel_open_mode = false;
        self.raw_media = @splat(null);
    }
};

fn initRootPath() [124]u8 {
    var p: [124]u8 = @splat(0);
    p[0] = '\\';
    return p;
}

const DirIdEntry = struct {
    used: bool = false,
    drv: u8 = 0,
    cluster: u32 = 0,
};

const ACC_R: u8 = 0x01;
const ACC_W: u8 = 0x02;
const DENY_R: u8 = 0x04;
const DENY_W: u8 = 0x08;
const MODE_PERM: u8 = 0x10;
const MODE_SHARED: u8 = 0x20;
const M_EXCL: u8 = ACC_R | ACC_W | DENY_R | DENY_W;
const M_SHARED: u8 = ACC_R | ACC_W | MODE_SHARED;
const M_PERM: u8 = ACC_R | MODE_PERM;

const SharedFile = struct {
    ref_count: u8 = 0,
    drv: u8 = 0,
    dir_cluster: u32 = 0,
    dir_idx: u32 = 0,
    attr: u8 = 0,
    first_cluster: u32 = 0,
    file_size: u32 = 0,
    dirty_meta: bool = false,
    last_writer_session: u16 = 0,
    chain_gen: u16 = 0,
};

const OpenHandle = struct {
    used: bool = false,
    kernel_owned: bool = false,
    writable: bool = false,
    drv: u8 = 0,
    owner_session: u16 = 0,
    gen: u16 = 0,
    shared_idx: u8 = 0,
    cur_cluster: u32 = 0,
    cur_cluster_idx: u32 = 0,
    seen_chain_gen: u16 = 0,
    acc: u8 = 0,
    deny: u8 = 0,
    mode: u8 = 0,
    wlock: bool = false,
    damaged: bool = false,
    /// Opened with a path: the program has a number instead of an FCB.
    by_path: bool = false,
    is_dir: bool = false,
    /// With a path: the next byte, or the next entry of a directory.
    pos: u64 = 0,
};

const RecordLock = struct {
    used: bool = false,
    /// `start` and `len` count bytes (`T-46`) instead of records (`C-42`). As in
    /// tdfsd, the two kinds don't see each other.
    bytes: bool = false,
    handle_idx: u8 = 0,
    shared_idx: u8 = 0,
    owner_session: u16 = 0,
    start: u32 = 0,
    len: u32 = 0,
};

pub const SessionFsProvider = *const fn () ?*SessionFsState;
pub const SessionFsVisitor = *const fn (ctx: *anyopaque, state: *SessionFsState) bool;
pub const SessionFsIter = *const fn (ctx: *anyopaque, visit: SessionFsVisitor) void;

const DriveLock = struct {
    locked: bool = false,
    owner_session: u16 = 0,
    /// The medium that was locked is gone. This doesn't lock anything, but its
    /// owner can't read or write sectors before it has unlocked the drive.
    lost: bool = false,

    fn isOfOther(self: *const DriveLock, sid: u16) bool {
        return self.locked and !self.lost and self.owner_session != sid;
    }
};

var block_ops: BlockOps = default_block_ops;
var clock_fn: ?ClockFn = null;
var uptime_fn: ?UptimeFn = null;
var drives: [MAX_DRIVES]DriveState = @splat(.{});
var drive_locks: [MAX_DRIVES]DriveLock = @splat(.{});
var shared_files: [MAX_OPEN_FILES]SharedFile = @splat(.{});
var open_handles: [MAX_OPEN_FILES]OpenHandle = @splat(.{});
var record_locks: [MAX_RECORD_LOCKS]RecordLock = @splat(.{});
var default_fs_state: SessionFsState = .{};
var session_fs_provider: ?SessionFsProvider = null;
var session_fs_iter: ?SessionFsIter = null;
var next_gen: u16 = 1;
var dir_ids: [MAX_DIR_IDS]DirIdEntry = @splat(.{});
var dir_id_rr: usize = 0;
var last_mutating_session: [MAX_DRIVES]u16 = @splat(0);

pub fn setSessionFsProvider(p: ?SessionFsProvider) void {
    session_fs_provider = p;
}

pub fn setSessionFsIter(it: ?SessionFsIter) void {
    session_fs_iter = it;
}

fn currentFs() *SessionFsState {
    return if (session_fs_provider) |f| (f() orelse &default_fs_state) else &default_fs_state;
}

pub fn currentSessionId() u16 {
    return currentFs().session_id;
}

fn visitAllFs(ctx: *anyopaque, visit: SessionFsVisitor) void {
    if (session_fs_iter) |it| {
        it(ctx, visit);
    } else {
        _ = visit(ctx, currentFs());
    }
}

fn resetDriveCwdVisitor(raw_ctx: *anyopaque, fs: *SessionFsState) bool {
    const drv_ptr: *const u8 = @ptrCast(raw_ctx);
    fs.cwds[drv_ptr.*].reset();
    return false;
}

fn resetDriveCwdAllSessions(drv_idx: u8) void {
    default_fs_state.cwds[drv_idx].reset();
    if (session_fs_iter) |it| {
        var drv = drv_idx;
        it(&drv, resetDriveCwdVisitor);
    }
}

fn resetSessionFsVisitor(_: *anyopaque, fs: *SessionFsState) bool {
    fs.reset();
    return false;
}

fn resetAllSessionsFs() void {
    default_fs_state.reset();
    if (session_fs_iter) |it| {
        var dummy: u8 = 0;
        it(&dummy, resetSessionFsVisitor);
    }
}

pub fn setClockFn(f: ?ClockFn) void {
    clock_fn = f;
}

/// Seconds since the start, for what may only last a while.
pub fn setUptimeFn(f: ?UptimeFn) void {
    uptime_fn = f;
}

fn getDosDateTime() DosDateTime {
    if (clock_fn) |f| return f();
    return .{ .date = 0x0021, .time = 0 }; // 1980-01-01 00:00:00
}

pub fn setKernelOpenMode(enabled: bool) void {
    currentFs().kernel_open_mode = enabled;
}

pub fn setBlockOps(ops: BlockOps) void {
    block_ops = ops;
    unmountAll();
}

pub fn resetBlockOps() void {
    block_ops = default_block_ops;
    unmountAll();
}

pub fn configureDrive(drv_idx: u8, dev_idx: u8, part_sel: u16) void {
    if (drv_idx >= MAX_DRIVES) return;
    drives[drv_idx] = .{
        .configured = true,
        .dev_idx = dev_idx,
        .part_sel = part_sel,
        .mount = .unprobed,
    };
    resetDriveCwdAllSessions(drv_idx);
}

fn releaseHandleLocks(handle_idx: u8) void {
    for (&record_locks) |*l| {
        if (l.used and l.handle_idx == handle_idx) {
            l.* = .{};
        }
    }
}

fn releaseHandle(handle: *OpenHandle) void {
    const handle_idx: u8 = handleIndex(handle);
    releaseHandleLocks(handle_idx);
    const sf = &shared_files[handle.shared_idx];
    if (sf.ref_count > 0) {
        sf.ref_count -= 1;
        if (sf.ref_count == 0) {
            sf.* = .{};
        }
    }
    handle.* = .{};
}

fn closeOpenFilesFiltered(program_only: bool, session_filter: ?u16) void {
    var flushed_drives: u16 = 0;
    const cur_sid = currentFs().session_id;
    const non_interactive = (session_filter != null and session_filter.? != cur_sid);
    for (&open_handles) |*handle| {
        if (handle.used and
            (!program_only or !handle.kernel_owned) and
            (session_filter == null or handle.owner_session == session_filter.?))
        {
            const sf = &shared_files[handle.shared_idx];
            if (!handle.damaged and sf.dirty_meta and
                (sf.last_writer_session == handle.owner_session or sf.last_writer_session == 0 or sf.ref_count == 1))
            {
                if (non_interactive) {
                    if (handle.drv < MAX_DRIVES) {
                        const dev_idx = switch (drives[handle.drv].mount) {
                            .mounted => |vol| vol.dev_idx,
                            .unprobed => drives[handle.drv].dev_idx,
                        };
                        flushOtherSessionDirtyNonInteractive(handle.drv, dev_idx, session_filter.?);
                    }
                } else {
                    flushSharedFile(sf) catch {};
                    if (handle.drv < MAX_DRIVES) {
                        flushed_drives |= @as(u16, 1) << @intCast(handle.drv);
                    }
                }
            }
            releaseHandle(handle);
        }
    }
    for (0..MAX_DRIVES) |i| {
        if ((flushed_drives & (@as(u16, 1) << @intCast(i))) != 0) {
            switch (drives[i].mount) {
                .mounted => |vol| {
                    if (!vol.read_only) {
                        flushDevice(@intCast(i), vol.dev_idx) catch {};
                    }
                },
                .unprobed => {},
            }
        }
    }
}

pub fn closeAllOpenFiles() void {
    closeOpenFilesFiltered(false, null);
}

pub fn closeProgramOpenFiles() void {
    closeOpenFilesFiltered(true, currentFs().session_id);
}

pub fn closeSessionOpenFiles(session_id: u16) void {
    closeOpenFilesFiltered(false, session_id);
}

pub fn openFileCount() usize {
    var n: usize = 0;
    for (&open_handles) |*handle| {
        if (handle.used) n += 1;
    }
    return n;
}

pub fn hasOpenFilesOnDrive(drv: u8) bool {
    if (drv >= MAX_DRIVES) return false;
    for (&open_handles) |*h| {
        if (h.used and h.drv == drv) return true;
    }
    return false;
}

pub fn hasOpenFilesOnDevice(dev_idx: u8) bool {
    for (&open_handles) |*h| {
        if (h.used and driveUsesDevice(h.drv, dev_idx)) return true;
    }
    return false;
}

const DriveRange = struct {
    dev_idx: u8,
    start: u64,
    end: u64,
};

fn parseMbrEntryBounds(entry: MbrPartEntry, dev_secs: u64, require_fat: bool) ?struct { start: u64, end: u64 } {
    if (entry.boot_ind != 0x00 and entry.boot_ind != 0x80) return null;
    if (require_fat) {
        if (!isFatPartitionType(entry.part_type)) return null;
    } else if (entry.part_type == 0) {
        return null;
    }
    const start_lba = std.mem.littleToNative(u32, entry.start_lba);
    const sec_cnt = std.mem.littleToNative(u32, entry.sector_count);
    if (start_lba == 0 or sec_cnt == 0) return null;
    const part_end = std.math.add(u64, start_lba, sec_cnt) catch return null;
    if (part_end > dev_secs) return null;
    return .{ .start = start_lba, .end = part_end };
}

fn resolveDriveRange(drv: u8) ?DriveRange {
    if (drv >= MAX_DRIVES or !drives[drv].configured) return null;
    return switch (drives[drv].mount) {
        .mounted => |vol| .{
            .dev_idx = vol.dev_idx,
            .start = vol.part_lba,
            .end = vol.part_lba + vol.total_sectors,
        },
        .unprobed => blk: {
            const d = drives[drv];
            if (d.dev_idx >= blkdev.MAX_DEVICES or d.part_sel > 4 or block_ops.sectorSize(d.dev_idx) != 512) {
                break :blk null;
            }
            const dev_secs = block_ops.sectorCount(d.dev_idx);
            if (dev_secs == 0) break :blk null;

            const slot = loadCacheSlot(drv, d.dev_idx, 0, false) catch {
                break :blk .{ .dev_idx = d.dev_idx, .start = 0, .end = dev_secs };
            };
            const mbr: *const MbrSector = @ptrCast(&slot.data);
            const has_mbr = std.mem.littleToNative(u16, mbr.signature) == 0xAA55;

            if (d.part_sel >= 1 and d.part_sel <= 4) {
                if (!has_mbr) break :blk null;
                const entry = mbr.partitions[d.part_sel - 1];
                const bounds = parseMbrEntryBounds(entry, dev_secs, false) orelse break :blk null;
                break :blk .{ .dev_idx = d.dev_idx, .start = bounds.start, .end = bounds.end };
            }

            if (has_mbr) {
                for (mbr.partitions) |entry| {
                    if (parseMbrEntryBounds(entry, dev_secs, true)) |bounds| {
                        break :blk .{ .dev_idx = d.dev_idx, .start = bounds.start, .end = bounds.end };
                    }
                }
            }
            break :blk .{ .dev_idx = d.dev_idx, .start = 0, .end = dev_secs };
        },
    };
}

fn rangesOverlap(a_start: u64, a_end: u64, b_start: u64, b_end: u64) bool {
    return a_start < b_end and b_start < a_end;
}

pub fn drivesOverlap(drv_a: u8, drv_b: u8) bool {
    if (drv_a >= MAX_DRIVES or drv_b >= MAX_DRIVES) return false;
    if (!drives[drv_a].configured or !drives[drv_b].configured) return false;
    if (drv_a == drv_b) return true;
    if (drives[drv_a].dev_idx != drives[drv_b].dev_idx) return false;

    const ra = resolveDriveRange(drv_a);
    const rb = resolveDriveRange(drv_b);
    if (ra != null and rb != null) {
        return rangesOverlap(ra.?.start, ra.?.end, rb.?.start, rb.?.end);
    }
    return drives[drv_a].part_sel == drives[drv_b].part_sel or
        drives[drv_a].part_sel == 0 or
        drives[drv_b].part_sel == 0;
}

pub fn hasOpenFilesOnOverlappingDrives(drv: u8) bool {
    if (drv >= MAX_DRIVES or !drives[drv].configured) return false;
    for (0..MAX_DRIVES) |d| {
        if (drivesOverlap(drv, @intCast(d)) and hasOpenFilesOnDrive(@intCast(d))) return true;
    }
    return false;
}

pub fn hasOpenFilesOnRange(dev_idx: u8, start_lba: u64, sector_count: u64) bool {
    if (start_lba == 0) return hasOpenFilesOnDevice(dev_idx);
    const end_lba = start_lba +| sector_count;
    for (&open_handles) |*h| {
        if (h.used and driveUsesDevice(h.drv, dev_idx)) {
            if (resolveDriveRange(h.drv)) |r| {
                if (rangesOverlap(start_lba, end_lba, r.start, r.end)) return true;
            } else {
                return true;
            }
        }
    }
    return false;
}

fn unmountDriveSlot(drv: u8) void {
    drives[drv].mount = .unprobed;
    last_mutating_session[drv] = 0;
    resetDriveCwdAllSessions(drv);
    for (&old_names) |*o| {
        if (o.drv == drv) o.used = false;
    }
    for (&dir_ids) |*e| {
        if (e.used and e.drv == drv) {
            e.* = .{};
        }
    }
}

fn flushNonOverlappingAndInvalidateCache(dev_idx: u8, unmount_mask: *const [MAX_DRIVES]bool) void {
    for (&sector_cache) |*slot| {
        if (slot.valid and slot.dev_idx == dev_idx) {
            if (slot.dirty and (slot.drv_idx >= MAX_DRIVES or !unmount_mask[slot.drv_idx])) {
                block_ops.writeSectors(slot.dev_idx, slot.lba, 1, &slot.data) catch {};
            }
            slot.* = .{};
        }
    }
}

pub fn invalidateDrive(drv: u8) bool {
    if (drv >= MAX_DRIVES) return false;
    if (hasOpenFilesOnOverlappingDrives(drv)) return false;
    var overlap: [MAX_DRIVES]bool = @splat(false);
    for (0..MAX_DRIVES) |d| {
        overlap[d] = drivesOverlap(drv, @intCast(d));
    }
    if (drives[drv].configured) {
        const dev_idx = switch (drives[drv].mount) {
            .mounted => |vol| vol.dev_idx,
            .unprobed => drives[drv].dev_idx,
        };
        flushNonOverlappingAndInvalidateCache(dev_idx, &overlap);
    }
    for (0..MAX_DRIVES) |d| {
        if (overlap[d]) {
            unmountDriveSlot(@intCast(d));
        }
    }
    return true;
}

pub fn invalidateRange(dev_idx: u8, start_lba: u64, sector_count: u64) bool {
    if (start_lba == 0) return invalidateDevice(dev_idx);
    if (hasOpenFilesOnRange(dev_idx, start_lba, sector_count)) return false;
    const end_lba = start_lba +| sector_count;
    var unmount_mask: [MAX_DRIVES]bool = @splat(false);
    for (0..MAX_DRIVES) |d| {
        if (driveUsesDevice(@intCast(d), dev_idx)) {
            if (resolveDriveRange(@intCast(d))) |r| {
                unmount_mask[d] = rangesOverlap(start_lba, end_lba, r.start, r.end);
            } else {
                unmount_mask[d] = true;
            }
        }
    }
    flushNonOverlappingAndInvalidateCache(dev_idx, &unmount_mask);
    for (0..MAX_DRIVES) |d| {
        if (unmount_mask[d]) {
            unmountDriveSlot(@intCast(d));
        }
    }
    return true;
}

pub fn invalidateDevice(dev_idx: u8) bool {
    if (hasOpenFilesOnDevice(dev_idx)) return false;
    for (&sector_cache) |*slot| {
        if (slot.dev_idx == dev_idx) {
            slot.* = .{};
        }
    }
    for (0..MAX_DRIVES) |drv| {
        if (driveUsesDevice(@intCast(drv), dev_idx)) {
            unmountDriveSlot(@intCast(drv));
        }
    }
    return true;
}

/// The medium is gone, or there is another one. What wasn't written yet is lost,
/// and the files that are open return errors until they are closed.
pub fn mediaChanged(dev_idx: u8) void {
    for (&open_handles) |*h| {
        if (h.used and driveUsesDevice(h.drv, dev_idx)) h.damaged = true;
    }
    for (&shared_files) |*sf| {
        if (sf.ref_count > 0 and driveUsesDevice(sf.drv, dev_idx)) {
            sf.dirty_meta = false;
            // Never the same file as one on the new medium.
            sf.drv = 0xFF;
        }
    }
    for (&sector_cache) |*slot| {
        if (slot.dev_idx == dev_idx) slot.* = .{};
    }
    for (0..MAX_DRIVES) |drv| {
        if (driveUsesDevice(@intCast(drv), dev_idx)) {
            drive_locks[drv].lost = drive_locks[drv].locked;
            unmountDriveSlot(@intCast(drv));
        }
    }
}

/// Whether a program may still read, write or flush sectors: not after the
/// medium that it has locked was changed.
pub fn hasLostLock(dev_idx: u8) bool {
    const cur_sid = currentFs().session_id;
    for (&drive_locks, 0..) |*l, drv| {
        if (l.locked and l.lost and l.owner_session == cur_sid and driveUsesDevice(@intCast(drv), dev_idx)) return true;
    }
    return false;
}

/// For each disk, the medium that the program of this session knows.
pub fn rawMedia() *[blkdev.MAX_DEVICES]?u32 {
    return &currentFs().raw_media;
}

pub fn isDriveLockedByOther(drv: u8) bool {
    const cur_sid = currentFs().session_id;
    return drv < MAX_DRIVES and drive_locks[drv].isOfOther(cur_sid);
}

pub fn isRangeLockedByOther(dev_idx: u8, start_lba: u64, sector_count: u64) bool {
    const cur_sid = currentFs().session_id;
    const end_lba = start_lba +| sector_count;
    for (0..MAX_DRIVES) |d| {
        if (drive_locks[d].isOfOther(cur_sid) and driveUsesDevice(@intCast(d), dev_idx)) {
            if (start_lba == 0) return true;
            if (resolveDriveRange(@intCast(d))) |r| {
                if (rangesOverlap(start_lba, end_lba, r.start, r.end)) return true;
            } else {
                return true;
            }
        }
    }
    return false;
}

pub fn lockDrive(drv: u8, lock: bool) u8 {
    if (drv >= MAX_DRIVES or !drives[drv].configured) return 0xFF;
    const cur_sid = currentFs().session_id;
    if (lock) {
        var overlap: [MAX_DRIVES]bool = @splat(false);
        for (0..MAX_DRIVES) |d| {
            if (drivesOverlap(drv, @intCast(d))) {
                if (drive_locks[d].isOfOther(cur_sid)) return 0xFF;
                if (hasOpenFilesOnDrive(@intCast(d))) return 0xFF;
                overlap[d] = true;
            }
        }
        for (0..MAX_DRIVES) |d| {
            if (overlap[d]) {
                flushAllOpenFilesOnDrive(@intCast(d)) catch {};
                switch (drives[d].mount) {
                    .mounted => |vol| {
                        if (!vol.read_only) {
                            flushDevice(@intCast(d), vol.dev_idx) catch {};
                        }
                    },
                    .unprobed => {},
                }
            }
        }
        for (0..MAX_DRIVES) |d| {
            if (overlap[d]) {
                drive_locks[d] = .{ .locked = true, .owner_session = cur_sid };
            }
        }
        return 0;
    } else {
        if (drive_locks[drv].isOfOther(cur_sid)) return 0xFF;
        var overlap: [MAX_DRIVES]bool = @splat(false);
        for (0..MAX_DRIVES) |d| {
            if (drivesOverlap(drv, @intCast(d))) {
                overlap[d] = true;
            }
        }
        for (0..MAX_DRIVES) |d| {
            // What overlapped on a lost medium can't be known any more.
            if ((overlap[d] or drive_locks[d].lost) and drive_locks[d].locked and drive_locks[d].owner_session == cur_sid) {
                drive_locks[d] = .{};
            }
        }
        return 0;
    }
}

pub fn unlockSessionDrives(session_id: u16) void {
    for (&drive_locks) |*l| {
        if (l.locked and l.owner_session == session_id) {
            l.* = .{};
        }
    }
}

/// IPG5 `T-26` (Flush/Free Buffers) for a local FAT drive.
/// Flushes dirty buffers on `drv` and overlapping aliases; when bit 7 (`0x80`)
/// of `flags` is set ("free buffers unconditionally"), invalidates cached
/// sectors and drops the mount so removable/swapped media remounts cleanly.
pub fn flushBuffers(drv: u8, flags: u8) u8 {
    if (drv >= MAX_DRIVES or !drives[drv].configured) return 0xFF;
    const free_uncond = (flags & 0x80) != 0;
    var overlap: [MAX_DRIVES]bool = @splat(false);
    for (0..MAX_DRIVES) |d| {
        if (drivesOverlap(drv, @intCast(d))) {
            if (isDriveLockedByOther(@intCast(d))) return 0xFF;
            if (free_uncond and hasOpenFilesOnDrive(@intCast(d))) return 0xFF;
            overlap[d] = true;
        }
    }

    var flush_ok = true;
    var flushed_dev = false;
    var target_dev: u8 = drives[drv].dev_idx;
    for (0..MAX_DRIVES) |d| {
        if (!overlap[d]) continue;
        flushAllOpenFilesOnDrive(@intCast(d)) catch {
            flush_ok = false;
        };
        switch (drives[d].mount) {
            .mounted => |vol| {
                target_dev = vol.dev_idx;
                if (!vol.read_only) {
                    flushDevice(@intCast(d), vol.dev_idx) catch {
                        flush_ok = false;
                    };
                    flushed_dev = true;
                }
            },
            .unprobed => {},
        }
    }
    if (!flushed_dev) {
        block_ops.flush(target_dev) catch |err| switch (err) {
            error.Unsupported => {},
            else => {
                flush_ok = false;
            },
        };
    }

    if (free_uncond) {
        if (!invalidateDrive(drv)) return 0xFF;
    }
    return if (flush_ok) 0 else 0xFF;
}

pub const LocalDriveGeom = struct {
    dev_idx: u8 = 0,
    part_sel: u16 = 0,
    is_mounted: bool = false,
    hw_ro: bool = false,
    busy: bool = false,
    fat_type: u8 = 0, // 0=unmounted, 12=FAT12, 16=FAT16, 32=FAT32
    sec_per_clus: u8 = 0,
    part_lba: u64 = 0,
    part_sectors: u64 = 0,
};

pub fn localDriveGeom(drv: u8) ?LocalDriveGeom {
    if (drv >= MAX_DRIVES or !drives[drv].configured) return null;
    const d = &drives[drv];
    const busy = hasOpenFilesOnOverlappingDrives(drv) or isDriveLockedByOther(drv);
    return switch (d.mount) {
        .mounted => |vol| .{
            .dev_idx = vol.dev_idx,
            .part_sel = d.part_sel,
            .is_mounted = true,
            .hw_ro = vol.read_only,
            .busy = busy,
            .fat_type = switch (vol.fat_type) {
                .fat12 => 12,
                .fat16 => 16,
                .fat32 => 32,
            },
            .sec_per_clus = vol.sec_per_clus,
            .part_lba = vol.part_lba,
            .part_sectors = vol.total_sectors,
        },
        .unprobed => .{
            .dev_idx = d.dev_idx,
            .part_sel = d.part_sel,
            .is_mounted = false,
            .hw_ro = if (block_ops.sectorCount(d.dev_idx) == 0) false else block_ops.isReadOnly(d.dev_idx),
            .busy = busy,
        },
    };
}

pub fn unmountAll() void {
    for (&drives) |*d| {
        d.mount = .unprobed;
    }
    drive_locks = @splat(.{});
    closeAllOpenFiles();
    record_locks = @splat(.{});
    last_mutating_session = @splat(0);
    resetAllSessionsFs();
    dir_ids = @splat(.{});
    dir_id_rr = 0;
    for (&old_names) |*o| o.used = false;
    invalidateCache();
}

pub fn reset() void {
    drives = @splat(.{});
    drive_locks = @splat(.{});
    record_locks = @splat(.{});
    last_mutating_session = @splat(0);
    next_gen = 1;
    unmountAll();
}

// --- BPB / MBR Parsing & Mount ---

fn isFatPartitionType(ptype: u8) bool {
    return switch (ptype) {
        0x01, 0x04, 0x06, 0x0B, 0x0C, 0x0E => true,
        else => false,
    };
}

fn validateFatBpb(
    sec: *const [512]u8,
    drv_idx: u8,
    dev_idx: u8,
    part_lba: u64,
    part_sectors: u64,
    disk_sectors: u64,
) ?FatVolume {
    if (sec[510] != 0x55 or sec[511] != 0xAA) return null;

    const bpb: *const BpbCommon = @ptrCast(sec[0..@sizeOf(BpbCommon)]);
    const bytes_per_sec = std.mem.littleToNative(u16, bpb.bytes_per_sec);
    if (bytes_per_sec != 512) return null;

    const spc = bpb.sec_per_clus;
    if (spc == 0 or spc > 128 or (spc & (spc - 1)) != 0) return null;

    const rsvd_sec = std.mem.littleToNative(u16, bpb.rsvd_sec_cnt);
    if (rsvd_sec == 0) return null;

    const num_fats = bpb.num_fats;
    if (num_fats == 0) return null;

    const root_ent_cnt = std.mem.littleToNative(u16, bpb.root_ent_cnt);
    const tot_16 = std.mem.littleToNative(u16, bpb.tot_sec_16);
    const tot_32 = std.mem.littleToNative(u32, bpb.tot_sec_32);
    const fat_16 = std.mem.littleToNative(u16, bpb.fat_sz_16);

    const ext32: *const BpbFat32Ext = @ptrCast(sec[@sizeOf(BpbCommon) .. @sizeOf(BpbCommon) + @sizeOf(BpbFat32Ext)]);
    const fat_32 = std.mem.littleToNative(u32, ext32.fat_sz_32);

    const fat_size: u32 = if (fat_16 != 0) fat_16 else fat_32;
    if (fat_size == 0) return null;

    const total_sectors: u64 = if (tot_16 != 0) tot_16 else tot_32;
    if (total_sectors == 0 or total_sectors > part_sectors) return null;
    const vol_end = std.math.add(u64, part_lba, total_sectors) catch return null;
    if (vol_end > disk_sectors) return null;

    const root_dir_sectors: u32 = ((@as(u32, root_ent_cnt) * 32) + 511) / 512;
    const fat_total = std.math.mul(u64, num_fats, fat_size) catch return null;
    const first_data_sector = std.math.add(u64, rsvd_sec, fat_total) catch return null;
    const data_off = std.math.add(u64, first_data_sector, root_dir_sectors) catch return null;
    if (total_sectors <= data_off) return null;

    const data_sectors = total_sectors - data_off;
    const clusters64 = data_sectors / spc;
    if (clusters64 < 2 or clusters64 > 0x0FFFFFF6) return null;
    const cluster_count: u32 = @intCast(clusters64);

    const fat_type: FatType = if (cluster_count < 4085)
        .fat12
    else if (cluster_count < 65525)
        .fat16
    else
        .fat32;

    var root_clus: u32 = 0;
    if (fat_type == .fat32) {
        if (root_ent_cnt != 0 or fat_16 != 0 or fat_32 == 0) return null;
        if (std.mem.littleToNative(u16, ext32.fs_ver) != 0) return null;
        root_clus = std.mem.littleToNative(u32, ext32.root_clus) & 0x0FFFFFFF;
        if (root_clus < 2 or root_clus >= cluster_count + 2) return null;
    } else {
        if (root_ent_cnt == 0 or fat_16 == 0) return null;
    }

    const fat_bytes = @as(u64, fat_size) * 512;
    const total_entries = @as(u64, cluster_count) + 2;
    const needed_fat_bytes: u64 = switch (fat_type) {
        .fat12 => (total_entries * 3 + 1) / 2,
        .fat16 => total_entries * 2,
        .fat32 => total_entries * 4,
    };
    if (fat_bytes < needed_fat_bytes) return null;

    const fat_start_lba = part_lba + rsvd_sec;
    const root_start_lba = fat_start_lba + fat_total;
    const data_start_lba = part_lba + data_off;

    return .{
        .drv_idx = drv_idx,
        .dev_idx = dev_idx,
        .fat_type = fat_type,
        .part_lba = part_lba,
        .sec_per_clus = spc,
        .num_fats = num_fats,
        .fat_start_lba = fat_start_lba,
        .fat_size_sectors = fat_size,
        .root_start_lba = root_start_lba,
        .root_dir_sectors = root_dir_sectors,
        .root_ent_cnt = root_ent_cnt,
        .root_cluster = root_clus,
        .data_start_lba = data_start_lba,
        .total_sectors = total_sectors,
        .id = volumeId(sec),
        .cluster_count = cluster_count,
        .free_clusters = 0,
    };
}

fn tryMountMbrPartition(
    entry: MbrPartEntry,
    drv_idx: u8,
    dev_idx: u8,
    disk_sectors: u64,
    interactive: bool,
) Error!?FatVolume {
    if (entry.boot_ind != 0x00 and entry.boot_ind != 0x80) return null;
    if (!isFatPartitionType(entry.part_type)) return null;
    const start_lba = std.mem.littleToNative(u32, entry.start_lba);
    const sec_cnt = std.mem.littleToNative(u32, entry.sector_count);
    if (start_lba == 0 or sec_cnt == 0) return null;
    const part_end = std.math.add(u64, start_lba, sec_cnt) catch return null;
    if (part_end > disk_sectors) return null;

    const psec = try getSectorWithMode(drv_idx, dev_idx, start_lba, interactive);
    return validateFatBpb(psec, drv_idx, dev_idx, start_lba, sec_cnt, disk_sectors);
}

fn computeFreeClusters(vol: *FatVolume, bpb_sec: *const [512]u8, interactive: bool) Error!void {
    if (vol.fat_type == .fat32) {
        const ext32: *const BpbFat32Ext = @ptrCast(bpb_sec[@sizeOf(BpbCommon) .. @sizeOf(BpbCommon) + @sizeOf(BpbFat32Ext)]);
        const fs_info_sec = std.mem.littleToNative(u16, ext32.fs_info);
        const rsvd_sec = std.mem.littleToNative(u16, @as(*const BpbCommon, @ptrCast(bpb_sec[0..@sizeOf(BpbCommon)])).rsvd_sec_cnt);
        if (fs_info_sec > 0 and fs_info_sec < rsvd_sec) {
            const fsi_lba = vol.part_lba + fs_info_sec;
            if (getSectorWithMode(vol.drv_idx, vol.dev_idx, fsi_lba, interactive)) |fsec| {
                const fsi: *const FsInfoSector = @ptrCast(fsec);
                const lead = std.mem.littleToNative(u32, fsi.lead_sig);
                const struc = std.mem.littleToNative(u32, fsi.struc_sig);
                const trail = std.mem.littleToNative(u32, fsi.trail_sig);
                const free_cnt = std.mem.littleToNative(u32, fsi.free_count);
                const nxt_free = std.mem.littleToNative(u32, fsi.next_free);
                if (lead == 0x41615252 and struc == 0x61417272 and trail == 0xAA550000) {
                    vol.fs_info_lba = fsi_lba;
                    if (nxt_free >= 2 and nxt_free < vol.cluster_count + 2) {
                        vol.next_free_hint = nxt_free;
                    }
                    if (free_cnt != 0xFFFFFFFF and free_cnt <= vol.cluster_count) {
                        vol.free_clusters = free_cnt;
                        return;
                    }
                }
            } else |err| {
                if (err == error.ServerAbort) return err;
            }
        }
    }

    var free_cnt: u32 = 0;
    var c: u32 = 2;
    const end_c = vol.cluster_count + 2;
    while (c < end_c) : (c += 1) {
        const val = try readFatRawMode(vol, c, interactive);
        if (val == 0) free_cnt += 1;
    }
    vol.free_clusters = free_cnt;
}

fn promptNotReady(drv_idx: u8, interactive: bool) Error!bool {
    if (!interactive) return error.NotReady;
    const info: netreq.DiskErrorInfo = .{
        .err_type = 2, // Not Ready Error
        .drive = drv_idx,
        .track = 0,
        .sector = 0,
        .count = 0,
    };
    const choice = netreq.promptDiskError(&info, 0xFFFF) orelse return error.NotReady;
    return switch (choice) {
        'R', 'r' => {
            // Perhaps a medium was put in while the question was there.
            const dev_idx = drives[drv_idx].dev_idx;
            if (blkdev.takeMediaChange(dev_idx)) mediaChanged(dev_idx);
            return true;
        },
        else => error.ServerAbort,
    };
}

noinline fn ensureMountedInternal(drv_idx: u8, interactive: bool) Error!*FatVolume {
    if (drv_idx >= MAX_DRIVES) return error.InvalidDrive;
    const d = &drives[drv_idx];
    if (!d.configured) return error.InvalidDrive;

    while (true) {
        switch (d.mount) {
            .mounted => |*vol| return vol,
            .unprobed => {},
        }

        if (d.dev_idx >= blkdev.MAX_DEVICES or d.part_sel > 4 or
            block_ops.sectorSize(d.dev_idx) != 512)
        {
            if (try promptNotReady(drv_idx, interactive)) {
                invalidateDeviceCache(d.dev_idx);
                continue;
            }
        }
        if (interactive and block_ops.sectorCount(d.dev_idx) == 0) {
            blkdev.waitForStart(d.dev_idx);
            if (blkdev.takeMediaChange(d.dev_idx)) mediaChanged(d.dev_idx);
        }
        const disk_sectors = block_ops.sectorCount(d.dev_idx);
        if (disk_sectors == 0) {
            if (try promptNotReady(drv_idx, interactive)) {
                invalidateDeviceCache(d.dev_idx);
                continue;
            }
        }

        var sec_copy: [512]u8 = (try getSectorWithMode(drv_idx, d.dev_idx, 0, interactive)).*;
        var mounted_vol: ?FatVolume = null;
        var bpb_lba: u64 = 0;

        if (d.part_sel >= 1 and d.part_sel <= 4) {
            const mbr: *const MbrSector = @ptrCast(&sec_copy);
            if (std.mem.littleToNative(u16, mbr.signature) == 0xAA55) {
                const entry = mbr.partitions[d.part_sel - 1];
                if (try tryMountMbrPartition(entry, drv_idx, d.dev_idx, disk_sectors, interactive)) |v| {
                    mounted_vol = v;
                    bpb_lba = v.part_lba;
                }
            }
        } else {
            // Auto mode: check MBR FAT partitions first if valid MBR signature present,
            // so an MBR over a previously superfloppy-formatted disk doesn't shadow MBR.
            const mbr: *const MbrSector = @ptrCast(&sec_copy);
            if (std.mem.littleToNative(u16, mbr.signature) == 0xAA55) {
                for (mbr.partitions) |entry| {
                    if (try tryMountMbrPartition(entry, drv_idx, d.dev_idx, disk_sectors, interactive)) |v| {
                        mounted_vol = v;
                        bpb_lba = v.part_lba;
                        break;
                    }
                }
            }
            if (mounted_vol == null) {
                if (validateFatBpb(&sec_copy, drv_idx, d.dev_idx, 0, disk_sectors, disk_sectors)) |v| {
                    mounted_vol = v;
                    bpb_lba = 0;
                }
            }
        }

        var vol = mounted_vol orelse {
            if (try promptNotReady(drv_idx, interactive)) {
                invalidateDeviceCache(d.dev_idx);
                continue;
            }
            return error.NotReady;
        };
        vol.read_only = block_ops.isReadOnly(d.dev_idx);
        sec_copy = (try getSectorWithMode(drv_idx, d.dev_idx, bpb_lba, interactive)).*;
        try computeFreeClusters(&vol, &sec_copy, interactive);

        d.mount = .{ .mounted = vol };
        resetDriveCwdAllSessions(drv_idx);
        return switch (d.mount) {
            .mounted => |*v| v,
            else => unreachable,
        };
    }
}

fn ensureMounted(drv_idx: u8) Error!*const FatVolume {
    return ensureMountedInternal(drv_idx, true);
}

fn ensureMountedMut(drv_idx: u8) Error!*FatVolume {
    return ensureMountedInternal(drv_idx, true);
}

// --- FAT Cluster Chain Helpers ---

fn getFatSectorSlot(vol: *const FatVolume, sec_off: u64, interactive: bool) Error!*const CacheSlot {
    const fat0_lba = vol.fat_start_lba + sec_off;
    if (vol.num_fats > 1) {
        var ignored_fat0: ?*const CacheSlot = null;
        if (loadCacheSlot(vol.drv_idx, vol.dev_idx, fat0_lba, false)) |slot| {
            if (!slot.ignored) return slot;
            ignored_fat0 = slot;
        } else |err| {
            if (err != error.IoError) return err;
        }
        var fat_idx: u8 = 1;
        while (fat_idx < vol.num_fats) : (fat_idx += 1) {
            const backup_lba = vol.fat_start_lba + @as(u64, fat_idx) * @as(u64, vol.fat_size_sectors) + sec_off;
            if (loadCacheSlot(vol.drv_idx, vol.dev_idx, backup_lba, false)) |slot| {
                if (!slot.ignored) return slot;
            } else |err| {
                if (err != error.IoError) return err;
            }
        }
        if (ignored_fat0) |slot| return slot;
        if (!interactive) return error.IoError;
    }
    return try loadCacheSlot(vol.drv_idx, vol.dev_idx, fat0_lba, interactive);
}

fn readFatRawInternal(vol: *const FatVolume, cluster: u32, interactive: bool, reject_ignored: bool) Error!u32 {
    if (cluster < 2 or cluster >= vol.cluster_count + 2) return error.CorruptFat;

    switch (vol.fat_type) {
        .fat12 => {
            const fat_offset: u64 = @as(u64, cluster) + (@as(u64, cluster) >> 1);
            const sec_off = fat_offset / 512;
            const ent_off: usize = @intCast(fat_offset % 512);
            if (sec_off >= vol.fat_size_sectors) return error.CorruptFat;

            const slot0 = try getFatSectorSlot(vol, sec_off, interactive);
            if (reject_ignored and slot0.ignored) return error.IoError;
            const b0: u16 = slot0.data[ent_off];
            const b1: u16 = if (ent_off == 511) blk: {
                if (sec_off + 1 >= vol.fat_size_sectors) return error.CorruptFat;
                const slot1 = try getFatSectorSlot(vol, sec_off + 1, interactive);
                if (reject_ignored and slot1.ignored) return error.IoError;
                break :blk slot1.data[0];
            } else slot0.data[ent_off + 1];

            const raw: u16 = b0 | (b1 << 8);
            return if ((cluster & 1) != 0) (raw >> 4) else (raw & 0x0FFF);
        },
        .fat16 => {
            const fat_offset: u64 = @as(u64, cluster) * 2;
            const sec_off = fat_offset / 512;
            const ent_off: usize = @intCast(fat_offset % 512);
            if (sec_off >= vol.fat_size_sectors) return error.CorruptFat;
            const slot = try getFatSectorSlot(vol, sec_off, interactive);
            if (reject_ignored and slot.ignored) return error.IoError;
            return std.mem.readInt(u16, slot.data[ent_off..][0..2], .little);
        },
        .fat32 => {
            const fat_offset: u64 = @as(u64, cluster) * 4;
            const sec_off = fat_offset / 512;
            const ent_off: usize = @intCast(fat_offset % 512);
            if (sec_off >= vol.fat_size_sectors) return error.CorruptFat;
            const slot = try getFatSectorSlot(vol, sec_off, interactive);
            if (reject_ignored and slot.ignored) return error.IoError;
            return std.mem.readInt(u32, slot.data[ent_off..][0..4], .little) & 0x0FFFFFFF;
        },
    }
}

fn readFatRawMode(vol: *const FatVolume, cluster: u32, interactive: bool) Error!u32 {
    return readFatRawInternal(vol, cluster, interactive, false);
}

fn readFatRaw(vol: *const FatVolume, cluster: u32) Error!u32 {
    return readFatRawInternal(vol, cluster, true, false);
}

fn readFatRawChecked(vol: *const FatVolume, cluster: u32) Error!u32 {
    return readFatRawInternal(vol, cluster, true, true);
}

fn nextClusterWithRaw(vol: *const FatVolume, val: u32) Error!?u32 {
    const eoc: u32 = switch (vol.fat_type) {
        .fat12 => 0x0FF8,
        .fat16 => 0xFFF8,
        .fat32 => 0x0FFFFFF8,
    };
    const bad: u32 = switch (vol.fat_type) {
        .fat12 => 0x0FF7,
        .fat16 => 0xFFF7,
        .fat32 => 0x0FFFFFF7,
    };
    if (val >= eoc) return null;
    if (val == bad) return error.BadCluster;
    if (val < 2 or val >= vol.cluster_count + 2) return error.CorruptFat;
    return val;
}

fn nextCluster(vol: *const FatVolume, cluster: u32) Error!?u32 {
    return nextClusterWithRaw(vol, try readFatRaw(vol, cluster));
}

fn nextClusterChecked(vol: *const FatVolume, cluster: u32) Error!?u32 {
    return nextClusterWithRaw(vol, try readFatRawChecked(vol, cluster));
}

fn validateClusterChain(vol: *const FatVolume, start_cluster: u32) Error!void {
    if (start_cluster == 0) return;
    if (start_cluster < 2 or start_cluster >= vol.cluster_count + 2) return error.CorruptFat;

    var clus: ?u32 = start_cluster;
    var steps: u32 = 0;
    while (clus) |c| {
        if (steps >= vol.cluster_count) return error.CorruptFat;
        clus = nextClusterChecked(vol, c) catch |err| switch (err) {
            error.BadCluster => null,
            else => return err,
        };
        steps += 1;
    }
}

fn fatEocValue(fat_type: FatType) u32 {
    return switch (fat_type) {
        .fat12 => 0x0FFF,
        .fat16 => 0xFFFF,
        .fat32 => 0x0FFFFFFF,
    };
}

fn writeFatEntry(vol: *const FatVolume, cluster: u32, val: u32) Error!void {
    if (cluster < 2 or cluster >= vol.cluster_count + 2) return error.CorruptFat;

    var fat_idx: u8 = 0;
    while (fat_idx < vol.num_fats) : (fat_idx += 1) {
        const fat_base = vol.fat_start_lba + @as(u64, fat_idx) * @as(u64, vol.fat_size_sectors);
        switch (vol.fat_type) {
            .fat12 => {
                const fat_offset: u64 = @as(u64, cluster) + (@as(u64, cluster) >> 1);
                const sec_off = fat_offset / 512;
                const ent_off: usize = @intCast(fat_offset % 512);
                if (sec_off >= vol.fat_size_sectors) return error.CorruptFat;

                const v: u16 = @truncate(val & 0x0FFF);
                if (ent_off == 511 and sec_off + 1 >= vol.fat_size_sectors) return error.CorruptFat;
                const slot0 = try getSectorMut(vol.drv_idx, vol.dev_idx, fat_base + sec_off);
                if ((cluster & 1) != 0) {
                    slot0.data[ent_off] = (slot0.data[ent_off] & 0x0F) | @as(u8, @truncate((v << 4) & 0xF0));
                    markDirty(slot0, .fat);
                    if (ent_off == 511) {
                        const slot1 = try getSectorMut(vol.drv_idx, vol.dev_idx, fat_base + sec_off + 1);
                        slot1.data[0] = @truncate(v >> 4);
                        markDirty(slot1, .fat);
                    } else {
                        slot0.data[ent_off + 1] = @truncate(v >> 4);
                    }
                } else {
                    slot0.data[ent_off] = @truncate(v & 0xFF);
                    markDirty(slot0, .fat);
                    if (ent_off == 511) {
                        const slot1 = try getSectorMut(vol.drv_idx, vol.dev_idx, fat_base + sec_off + 1);
                        slot1.data[0] = (slot1.data[0] & 0xF0) | @as(u8, @truncate((v >> 8) & 0x0F));
                        markDirty(slot1, .fat);
                    } else {
                        slot0.data[ent_off + 1] = (slot0.data[ent_off + 1] & 0xF0) | @as(u8, @truncate((v >> 8) & 0x0F));
                    }
                }
            },
            .fat16 => {
                const fat_offset: u64 = @as(u64, cluster) * 2;
                const sec_off = fat_offset / 512;
                const ent_off: usize = @intCast(fat_offset % 512);
                if (sec_off >= vol.fat_size_sectors) return error.CorruptFat;
                const slot = try getSectorMut(vol.drv_idx, vol.dev_idx, fat_base + sec_off);
                std.mem.writeInt(u16, slot.data[ent_off..][0..2], @truncate(val & 0xFFFF), .little);
                markDirty(slot, .fat);
            },
            .fat32 => {
                const fat_offset: u64 = @as(u64, cluster) * 4;
                const sec_off = fat_offset / 512;
                const ent_off: usize = @intCast(fat_offset % 512);
                if (sec_off >= vol.fat_size_sectors) return error.CorruptFat;
                const slot = try getSectorMut(vol.drv_idx, vol.dev_idx, fat_base + sec_off);
                const old = std.mem.readInt(u32, slot.data[ent_off..][0..4], .little);
                const updated = (old & 0xF0000000) | (val & 0x0FFFFFFF);
                std.mem.writeInt(u32, slot.data[ent_off..][0..4], updated, .little);
                markDirty(slot, .fat);
            },
        }
    }
}

fn zeroCluster(vol: *const FatVolume, cluster: u32) Error!void {
    const base_lba = clusterToLba(vol, cluster);
    var s: u8 = 0;
    while (s < vol.sec_per_clus) : (s += 1) {
        const slot = try getSectorMut(vol.drv_idx, vol.dev_idx, base_lba + s);
        @memset(&slot.data, 0);
        markDirty(slot, .data);
    }
}

fn fatEntrySector(vol: *const FatVolume, cluster: u32) u64 {
    return switch (vol.fat_type) {
        .fat12 => (@as(u64, cluster) + (@as(u64, cluster) >> 1)) / 512,
        .fat16 => (@as(u64, cluster) * 2) / 512,
        .fat32 => (@as(u64, cluster) * 4) / 512,
    };
}

fn allocCluster(vol: *FatVolume, prev_cluster: ?u32) Error!?u32 {
    const end_c: u32 = vol.cluster_count + 2;
    var hint = vol.next_free_hint;
    if (hint < 2 or hint >= end_c) hint = 2;

    var found: ?u32 = null;
    var c = hint;
    while (c < end_c) : (c += 1) {
        if ((try readFatRawChecked(vol, c)) == 0) {
            found = c;
            break;
        }
    }
    if (found == null) {
        c = 2;
        while (c < hint) : (c += 1) {
            if ((try readFatRawChecked(vol, c)) == 0) {
                found = c;
                break;
            }
        }
    }
    const new_clus = found orelse return null;

    try writeFatEntry(vol, new_clus, fatEocValue(vol.fat_type));
    if (prev_cluster) |prev| {
        // When linking across FAT sector boundaries, commit the new cluster's EOC
        // to disk before writing `FAT[prev] = new_clus` so no cache eviction or
        // power loss can ever leave an on-disk chain pointing to a free cluster.
        const crosses_sector = fatEntrySector(vol, new_clus) != fatEntrySector(vol, prev) or
            (vol.fat_type == .fat12 and (((@as(u64, new_clus) + (@as(u64, new_clus) >> 1)) % 512) == 511));
        if (crosses_sector) {
            _ = try flushDirtyKind(vol.dev_idx, .data);
            _ = try flushDirtyKind(vol.dev_idx, .fat);
        }
        try writeFatEntry(vol, prev, new_clus);
    }

    vol.free_clusters -|= 1;
    vol.next_free_hint = if (new_clus + 1 < end_c) new_clus + 1 else 2;
    vol.fs_info_dirty = true;
    propagateVolumeFreeState(vol);
    return new_clus;
}

fn freeClusterChain(vol: *FatVolume, start_cluster: u32) Error!void {
    if (start_cluster == 0) return;
    if (start_cluster < 2 or start_cluster >= vol.cluster_count + 2) return error.CorruptFat;

    var clus: ?u32 = start_cluster;
    var steps: u32 = 0;
    while (clus) |c| {
        if (steps >= vol.cluster_count) return error.CorruptFat;
        const nxt = nextCluster(vol, c) catch |err| switch (err) {
            error.BadCluster => null,
            else => return err,
        };
        try writeFatEntry(vol, c, 0);
        if (vol.free_clusters < vol.cluster_count) {
            vol.free_clusters += 1;
        }
        vol.next_free_hint = @min(vol.next_free_hint, c);
        vol.fs_info_dirty = true;
        clus = nxt;
        steps += 1;
    }
    propagateVolumeFreeState(vol);
}

fn truncateClusterChain(vol: *FatVolume, first_cluster: u32, keep_clusters: u32) Error!u32 {
    if (first_cluster < 2) return 0;
    if (keep_clusters == 0) {
        try freeClusterChain(vol, first_cluster);
        return 0;
    }

    var cur = first_cluster;
    var i: u32 = 1;
    while (i < keep_clusters) : (i += 1) {
        if (i >= vol.cluster_count) return error.CorruptFat;
        cur = (try nextCluster(vol, cur)) orelse return first_cluster;
    }
    const tail = try nextCluster(vol, cur);
    if (tail) |t| {
        try writeFatEntry(vol, cur, fatEocValue(vol.fat_type));
        try freeClusterChain(vol, t);
    }
    return first_cluster;
}

fn propagateVolumeFreeState(src: *const FatVolume) void {
    for (&drives, 0..) |*d, i| {
        if (i == src.drv_idx) continue;
        switch (d.mount) {
            .mounted => |*other| {
                if (other.dev_idx == src.dev_idx and other.part_lba == src.part_lba) {
                    other.free_clusters = src.free_clusters;
                    other.next_free_hint = src.next_free_hint;
                    if (!src.fs_info_dirty) {
                        other.fs_info_dirty = false;
                    }
                }
            },
            .unprobed => {},
        }
    }
}

fn syncFsInfo(vol: *FatVolume) Error!void {
    if (vol.fat_type != .fat32 or vol.read_only) return;
    const fsi_lba = vol.fs_info_lba orelse return;
    const slot = try getSectorMut(vol.drv_idx, vol.dev_idx, fsi_lba);
    std.mem.writeInt(u32, slot.data[488..492], vol.free_clusters, .little);
    std.mem.writeInt(u32, slot.data[492..496], vol.next_free_hint, .little);
    markDirty(slot, .fsinfo);
    vol.fs_info_dirty = false;
    propagateVolumeFreeState(vol);
}

fn clusterToLba(vol: *const FatVolume, cluster: u32) u64 {
    return vol.data_start_lba + @as(u64, cluster - 2) * @as(u64, vol.sec_per_clus);
}

fn entryFirstCluster(vol: *const FatVolume, ent: *const DirEntry) u32 {
    const lo: u32 = std.mem.littleToNative(u16, ent.fst_clus_lo);
    if (vol.fat_type != .fat32) return lo;
    const hi: u32 = std.mem.littleToNative(u16, ent.fst_clus_hi);
    return ((hi << 16) | lo) & 0x0FFFFFFF;
}

fn normalizeDirCluster(vol: *const FatVolume, cluster: u32) u32 {
    if (cluster == 0) return 0;
    if (vol.fat_type == .fat32 and cluster == vol.root_cluster) return 0;
    return cluster;
}

// --- Directory Iteration ---

const DirCursor = struct {
    vol: *const FatVolume,
    is_fixed_root: bool,
    cur_cluster: u32,
    clus_step: u32,
    idx: u32,

    fn initAt(vol: *const FatVolume, dir_cluster: u32, start_idx: u32) Error!?DirCursor {
        if (dir_cluster == 0 and vol.fat_type != .fat32) {
            if (start_idx >= vol.root_ent_cnt) return null;
            return .{
                .vol = vol,
                .is_fixed_root = true,
                .cur_cluster = 0,
                .clus_step = 0,
                .idx = start_idx,
            };
        }

        const start_clus = if (dir_cluster == 0) vol.root_cluster else dir_cluster;
        if (start_clus < 2 or start_clus >= vol.cluster_count + 2) return error.CorruptFat;
        const entries_per_clus: u32 = @as(u32, vol.sec_per_clus) * 16;
        const target_clus_step = start_idx / entries_per_clus;
        if (target_clus_step >= vol.cluster_count) return error.CorruptFat;

        var clus = start_clus;
        var step: u32 = 0;
        while (step < target_clus_step) : (step += 1) {
            clus = (try nextCluster(vol, clus)) orelse return null;
        }
        return .{
            .vol = vol,
            .is_fixed_root = false,
            .cur_cluster = clus,
            .clus_step = step,
            .idx = start_idx,
        };
    }

    fn next(self: *DirCursor) Error!?struct { idx: u32, entry: DirEntry } {
        if (self.is_fixed_root) {
            if (self.idx >= self.vol.root_ent_cnt) return null;
            const sec = try getSector(self.vol.drv_idx, self.vol.dev_idx, self.vol.root_start_lba + (self.idx / 16));
            const off: usize = (self.idx % 16) * 32;
            const ent: *const DirEntry = @ptrCast(&sec[off]);
            const cur_idx = self.idx;
            self.idx += 1;
            return .{ .idx = cur_idx, .entry = ent.* };
        }

        const entries_per_clus: u32 = @as(u32, self.vol.sec_per_clus) * 16;
        const target_step = self.idx / entries_per_clus;
        while (self.clus_step < target_step) {
            if (self.clus_step + 1 >= self.vol.cluster_count) return error.CorruptFat;
            self.cur_cluster = (try nextCluster(self.vol, self.cur_cluster)) orelse return null;
            self.clus_step += 1;
        }

        const ent_in_clus = self.idx % entries_per_clus;
        const lba = clusterToLba(self.vol, self.cur_cluster) + (ent_in_clus / 16);
        const sec = try getSector(self.vol.drv_idx, self.vol.dev_idx, lba);
        const off: usize = (ent_in_clus % 16) * 32;
        const ent: *const DirEntry = @ptrCast(&sec[off]);
        const cur_idx = self.idx;
        self.idx += 1;
        return .{ .idx = cur_idx, .entry = ent.* };
    }
};

// --- 8.3 Name Helpers ---

const isValidFatNameChar = names.isShortChar;

fn parseComponent83(comp: []const u8) ?[11]u8 {
    if (comp.len == 0) return null;
    var name11: [11]u8 = @splat(' ');
    if (std.mem.eql(u8, comp, ".")) {
        name11[0] = '.';
        return name11;
    }
    if (std.mem.eql(u8, comp, "..")) {
        name11[0] = '.';
        name11[1] = '.';
        return name11;
    }

    const dot_idx = std.mem.indexOfScalar(u8, comp, '.');
    const name_part = if (dot_idx) |d| comp[0..d] else comp;
    if (name_part.len == 0 or name_part.len > 8) return null;
    for (name_part, 0..) |c, i| {
        if (!isValidFatNameChar(c)) return null;
        name11[i] = std.ascii.toUpper(c);
    }

    if (dot_idx) |d| {
        const ext_part = comp[d + 1 ..];
        if (ext_part.len > 3 or std.mem.indexOfScalar(u8, ext_part, '.') != null) return null;
        for (ext_part, 0..) |c, i| {
            if (!isValidFatNameChar(c)) return null;
            name11[8 + i] = std.ascii.toUpper(c);
        }
    }
    return name11;
}

fn formatTrimmed83(name11: *const [11]u8, out: *[12]u8) []const u8 {
    const name_trimmed = std.mem.trimEnd(u8, name11[0..8], " ");
    const ext_trimmed = std.mem.trimEnd(u8, name11[8..11], " ");
    @memcpy(out[0..name_trimmed.len], name_trimmed);
    var n = name_trimmed.len;
    if (ext_trimmed.len > 0) {
        out[n] = '.';
        n += 1;
        @memcpy(out[n .. n + ext_trimmed.len], ext_trimmed);
        n += ext_trimmed.len;
    }
    return out[0..n];
}

fn extractFcbName11(fcb: *const [36]u8) struct { name11: [11]u8, has_wild: bool } {
    var name11: [11]u8 = undefined;
    var has_wild = false;
    for (0..11) |i| {
        const c = std.ascii.toUpper(fcb[1 + i] & 0x7F);
        if (c == '?') has_wild = true;
        name11[i] = c;
    }
    return .{ .name11 = name11, .has_wild = has_wild };
}

fn matchName83(entry_name: *const [11]u8, pat11: *const [11]u8) bool {
    for (0..11) |i| {
        if (pat11[i] == '?') continue;
        if (std.ascii.toUpper(entry_name[i]) != std.ascii.toUpper(pat11[i])) return false;
    }
    return true;
}

fn findExactWithIdxInDir(
    vol: *const FatVolume,
    dir_cluster: u32,
    name11: *const [11]u8,
    allow_dirs: bool,
) Error!?struct { idx: u32, entry: DirEntry } {
    var cur = (try DirCursor.initAt(vol, dir_cluster, 0)) orelse return null;
    while (try cur.next()) |item| {
        const ent = item.entry;
        if (ent.name[0] == 0x00) return null;
        if (ent.name[0] == 0xE5) continue;
        if (ent.attr == ATTR_LONG_NAME or (ent.attr & ATTR_VOLUME_ID) != 0) continue;
        if (!allow_dirs and (ent.attr & ATTR_DIRECTORY) != 0) continue;
        if (std.mem.eql(u8, &ent.name, name11)) {
            return .{ .idx = item.idx, .entry = ent };
        }
    }
    return null;
}

fn findExactInDir(
    vol: *const FatVolume,
    dir_cluster: u32,
    name11: *const [11]u8,
    allow_dirs: bool,
) Error!?DirEntry {
    const found = (try findExactWithIdxInDir(vol, dir_cluster, name11, allow_dirs)) orelse return null;
    return found.entry;
}

fn getDirEntryMut(
    vol: *const FatVolume,
    dir_cluster: u32,
    idx: u32,
) Error!?struct { slot: *CacheSlot, off: usize } {
    if (dir_cluster == 0 and vol.fat_type != .fat32) {
        if (idx >= vol.root_ent_cnt) return null;
        const slot = try getSectorMut(vol.drv_idx, vol.dev_idx, vol.root_start_lba + (idx / 16));
        return .{ .slot = slot, .off = (idx % 16) * 32 };
    }
    const start_clus = if (dir_cluster == 0) vol.root_cluster else dir_cluster;
    if (start_clus < 2 or start_clus >= vol.cluster_count + 2) return error.CorruptFat;
    const entries_per_clus: u32 = @as(u32, vol.sec_per_clus) * 16;
    const target_clus_step = idx / entries_per_clus;
    if (target_clus_step >= vol.cluster_count) return error.CorruptFat;

    var clus = start_clus;
    var step: u32 = 0;
    while (step < target_clus_step) : (step += 1) {
        clus = (try nextCluster(vol, clus)) orelse return null;
    }
    const ent_in_clus = idx % entries_per_clus;
    const lba = clusterToLba(vol, clus) + (ent_in_clus / 16);
    const slot = try getSectorMut(vol.drv_idx, vol.dev_idx, lba);
    return .{ .slot = slot, .off = (ent_in_clus % 16) * 32 };
}

fn clearPrecedingLfnEntries(
    vol: *const FatVolume,
    dir_cluster: u32,
    short_idx: u32,
    name11: *const [11]u8,
) Error!void {
    if (short_idx == 0) return;
    const chk = names.shortChecksum(name11);
    var idx = short_idx;
    while (idx > 0) {
        idx -= 1;
        const loc = (try getDirEntryMut(vol, dir_cluster, idx)) orelse break;
        const raw = loc.slot.data[loc.off .. loc.off + 32];
        const ord = raw[0];
        const attr = raw[11];
        const lfn_chk = raw[13];
        if (attr != ATTR_LONG_NAME or ord == 0xE5 or ord == 0x00 or lfn_chk != chk) {
            break;
        }
        raw[0] = 0xE5;
        markDirty(loc.slot, .dir);
        if ((ord & 0x40) != 0) break;
    }
}

fn validateShortName11(name11: *const [11]u8) bool {
    if (name11[0] == ' ' or name11[0] == '.') return false;
    var seen_space = false;
    for (name11[0..8]) |c| {
        if (c == ' ') {
            seen_space = true;
        } else if (seen_space or !isValidFatNameChar(c)) {
            return false;
        }
    }
    seen_space = false;
    for (name11[8..11]) |c| {
        if (c == ' ') {
            seen_space = true;
        } else if (seen_space or !isValidFatNameChar(c)) {
            return false;
        }
    }
    return true;
}

fn writeDirEntryBytes(
    raw: *[32]u8,
    name11: *const [11]u8,
    attr: u8,
    first_cluster: u32,
    file_size: u32,
    dt: DosDateTime,
    is_fat32: bool,
) void {
    @memset(raw, 0);
    for (0..11) |i| {
        raw[i] = std.ascii.toUpper(name11[i]);
    }
    raw[11] = attr;
    std.mem.writeInt(u16, raw[14..16], dt.time, .little);
    std.mem.writeInt(u16, raw[16..18], dt.date, .little);
    std.mem.writeInt(u16, raw[18..20], dt.date, .little);
    const hi: u16 = if (is_fat32) @truncate(first_cluster >> 16) else 0;
    std.mem.writeInt(u16, raw[20..22], hi, .little);
    std.mem.writeInt(u16, raw[22..24], dt.time, .little);
    std.mem.writeInt(u16, raw[24..26], dt.date, .little);
    std.mem.writeInt(u16, raw[26..28], @truncate(first_cluster), .little);
    std.mem.writeInt(u32, raw[28..32], file_size, .little);
}

fn createDirEntry(
    vol: *FatVolume,
    dir_cluster: u32,
    name11: *const [11]u8,
    attr: u8,
    first_cluster: u32,
    file_size: u32,
) Error!?u32 {
    var cur = (try DirCursor.initAt(vol, dir_cluster, 0)) orelse return null;
    var free_idx: ?u32 = null;
    while (try cur.next()) |item| {
        if (item.entry.name[0] == 0x00 or item.entry.name[0] == 0xE5) {
            free_idx = item.idx;
            break;
        }
    }
    if (free_idx == null) {
        if (cur.is_fixed_root) return null;
        const new_clus = (try allocCluster(vol, cur.cur_cluster)) orelse return null;
        try zeroCluster(vol, new_clus);
        free_idx = cur.idx;
    }

    const idx = free_idx.?;
    const loc = (try getDirEntryMut(vol, dir_cluster, idx)) orelse return null;
    writeDirEntryBytes(
        loc.slot.data[loc.off..][0..32],
        name11,
        attr,
        first_cluster,
        file_size,
        getDosDateTime(),
        vol.fat_type == .fat32,
    );
    markDirty(loc.slot, .dir);
    return idx;
}

const PathLookupError = error{ PathNotFound, AccessDenied };

fn resolveParentAndLeaf(
    vol: *const FatVolume,
    drv: u8,
    raw_path: []const u8,
) (Error || PathLookupError)!struct { parent_cl: u32, leaf11: [11]u8 } {
    var path = raw_path;
    if (path.len >= 2 and path[1] == ':') {
        path = path[2..];
    }
    if (path.len == 0) return error.AccessDenied;

    var cur_cl = currentFs().cwds[drv].cluster;
    if (path[0] == '/' or path[0] == '\\') {
        cur_cl = 0;
    }

    var it = std.mem.tokenizeAny(u8, path, "/\\");
    var prev_comp: ?[]const u8 = null;
    while (it.next()) |comp| {
        if (prev_comp) |p| {
            if (std.mem.eql(u8, p, ".")) {
                // no-op
            } else if (std.mem.eql(u8, p, "..")) {
                if (cur_cl != 0) {
                    var dotdot: [11]u8 = @splat(' ');
                    dotdot[0] = '.';
                    dotdot[1] = '.';
                    const ent = (try findExactInDir(vol, cur_cl, &dotdot, true)) orelse return error.PathNotFound;
                    if ((ent.attr & ATTR_DIRECTORY) == 0) return error.AccessDenied;
                    cur_cl = normalizeDirCluster(vol, entryFirstCluster(vol, &ent));
                }
            } else {
                const p11 = parseComponent83(p) orelse return error.AccessDenied;
                const ent = (try findExactInDir(vol, cur_cl, &p11, true)) orelse return error.PathNotFound;
                if ((ent.attr & ATTR_DIRECTORY) == 0) return error.AccessDenied;
                cur_cl = normalizeDirCluster(vol, entryFirstCluster(vol, &ent));
            }
        }
        prev_comp = comp;
    }

    const leaf = prev_comp orelse return error.AccessDenied;
    const leaf11 = parseComponent83(leaf) orelse return error.AccessDenied;
    if (!validateShortName11(&leaf11)) return error.AccessDenied;
    return .{ .parent_cl = cur_cl, .leaf11 = leaf11 };
}

fn isClusterInAncestry(vol: *const FatVolume, ancestor_cl: u32, desc_cl: u32) Error!bool {
    var cur = normalizeDirCluster(vol, desc_cl);
    var steps: u32 = 0;
    while (cur != 0) {
        if (cur == ancestor_cl) return true;
        if (steps >= vol.cluster_count) return error.CorruptFat;
        var dotdot: [11]u8 = @splat(' ');
        dotdot[0] = '.';
        dotdot[1] = '.';
        const ent = (try findExactInDir(vol, cur, &dotdot, true)) orelse return false;
        cur = normalizeDirCluster(vol, entryFirstCluster(vol, &ent));
        steps += 1;
    }
    return ancestor_cl == 0;
}

// --- Dir ID Mapping Table ---

fn internDirId(drv: u8, cluster: u32) u16 {
    if (cluster == 0) return 0;
    for (dir_ids, 0..) |e, i| {
        if (e.used and e.drv == drv and e.cluster == cluster) {
            return @intCast(i + 1);
        }
    }
    for (&dir_ids, 0..) |*e, i| {
        if (!e.used) {
            e.* = .{ .used = true, .drv = drv, .cluster = cluster };
            return @intCast(i + 1);
        }
    }
    const idx = dir_id_rr;
    dir_id_rr = (dir_id_rr + 1) % MAX_DIR_IDS;
    dir_ids[idx] = .{ .used = true, .drv = drv, .cluster = cluster };
    return @intCast(idx + 1);
}

fn resolveDirId(drv: u8, dir_id: u16) ?u32 {
    if (dir_id == 0xFFFF) return currentFs().cwds[drv].cluster;
    if (dir_id == 0) return 0;
    const idx: usize = dir_id - 1;
    if (idx >= MAX_DIR_IDS) return null;
    const e = dir_ids[idx];
    if (!e.used or e.drv != drv) return null;
    return e.cluster;
}

// --- Open File Table Helpers ---

fn hasFreeHandleSlot() bool {
    for (&open_handles) |*h| {
        if (!h.used) return true;
    }
    return false;
}

fn hasFreeSharedSlot() bool {
    for (&shared_files) |*sf| {
        if (sf.ref_count == 0) return true;
    }
    return false;
}

fn hasFreeOpenSlot() bool {
    return hasFreeHandleSlot() and hasFreeSharedSlot();
}

fn findSharedFileIdx(drv: u8, dir_cluster: u32, dir_idx: u32) ?u8 {
    for (&shared_files, 0..) |*sf, i| {
        if (sf.ref_count > 0 and sf.drv == drv and sf.dir_cluster == dir_cluster and sf.dir_idx == dir_idx) {
            return @intCast(i);
        }
    }
    return null;
}

fn allocateOpenHandle(
    drv: u8,
    vol: *const FatVolume,
    ent: *const DirEntry,
    dir_cluster: u32,
    dir_idx: u32,
    existing_sf_idx: ?u8,
    writable: bool,
    acc: u8,
    deny: u8,
    mode: u8,
) ?*OpenHandle {
    var free_h_idx: ?usize = null;
    for (&open_handles, 0..) |*h, i| {
        if (!h.used) {
            free_h_idx = i;
            break;
        }
    }
    const h_idx = free_h_idx orelse return null;

    const sf_idx: u8 = if (existing_sf_idx) |idx| blk: {
        shared_files[idx].ref_count += 1;
        break :blk idx;
    } else blk: {
        var found_sf: ?u8 = null;
        for (&shared_files, 0..) |*sf, i| {
            if (sf.ref_count == 0) {
                found_sf = @intCast(i);
                break;
            }
        }
        const idx = found_sf orelse return null;
        shared_files[idx] = .{
            .ref_count = 1,
            .drv = drv,
            .dir_cluster = dir_cluster,
            .dir_idx = dir_idx,
            .attr = ent.attr,
            .first_cluster = entryFirstCluster(vol, ent),
            .file_size = std.mem.littleToNative(u32, ent.file_size),
            .dirty_meta = false,
            .last_writer_session = 0,
            .chain_gen = 0,
        };
        break :blk idx;
    };

    const sf = &shared_files[sf_idx];
    const gen = next_gen;
    next_gen +%= 1;
    if (next_gen == 0) next_gen = 1;
    const fs = currentFs();

    open_handles[h_idx] = .{
        .used = true,
        .kernel_owned = fs.kernel_open_mode,
        .writable = writable,
        .drv = drv,
        .owner_session = fs.session_id,
        .gen = gen,
        .shared_idx = sf_idx,
        .cur_cluster = sf.first_cluster,
        .cur_cluster_idx = 0,
        .seen_chain_gen = sf.chain_gen,
        .acc = acc,
        .deny = deny,
        .mode = mode,
        .wlock = false,
        .damaged = false,
    };

    return &open_handles[h_idx];
}

fn handleIndex(handle: *const OpenHandle) u8 {
    return @intCast((@intFromPtr(handle) - @intFromPtr(&open_handles[0])) / @sizeOf(OpenHandle));
}

fn putHandleInFcb(handle: *const OpenHandle, fcb: *[36]u8) void {
    fcb[16] = HANDLE_MAGIC_0;
    fcb[17] = HANDLE_MAGIC_1;
    fcb[18] = handleIndex(handle);
    fcb[19] = handle.drv;
    std.mem.writeInt(u16, fcb[20..22], handle.gen, .little);
    fcb[22] = 0;
    fcb[23] = 0;
}

fn flushSharedFile(sf: *SharedFile) Error!void {
    if (sf.ref_count == 0 or !sf.dirty_meta) return;
    const vol = try ensureMountedMut(sf.drv);
    if (vol.read_only) {
        sf.dirty_meta = false;
        return;
    }
    var old_first: u32 = 0;
    if (sf.file_size == 0 and sf.first_cluster >= 2) {
        old_first = sf.first_cluster;
        try validateClusterChain(vol, old_first);
        sf.first_cluster = 0;
        sf.chain_gen +%= 1;
    }
    const loc = (try getDirEntryMut(vol, sf.dir_cluster, sf.dir_idx)) orelse return error.CorruptFat;
    const raw = loc.slot.data[loc.off .. loc.off + 32];
    const dt = getDosDateTime();
    const new_attr = sf.attr | ATTR_ARCHIVE;
    raw[11] = new_attr;
    std.mem.writeInt(u16, raw[18..20], dt.date, .little);
    const hi: u16 = if (vol.fat_type == .fat32) @truncate(sf.first_cluster >> 16) else 0;
    std.mem.writeInt(u16, raw[20..22], hi, .little);
    std.mem.writeInt(u16, raw[22..24], dt.time, .little);
    std.mem.writeInt(u16, raw[24..26], dt.date, .little);
    std.mem.writeInt(u16, raw[26..28], @truncate(sf.first_cluster), .little);
    std.mem.writeInt(u32, raw[28..32], sf.file_size, .little);
    const owner = if (sf.last_writer_session != 0) sf.last_writer_session else currentFs().session_id;
    markDirtyWithOwner(loc.slot, .dir, owner);
    sf.attr = new_attr;
    sf.dirty_meta = false;

    if (old_first >= 2) {
        try flushDevice(sf.drv, vol.dev_idx);
        try freeClusterChain(vol, old_first);
    }
}

fn flushAllOpenFilesOnDrive(drv: u8) Error!void {
    const cur_sid = currentFs().session_id;
    for (&shared_files) |*sf| {
        if (sf.ref_count > 0 and sf.drv == drv and sf.dirty_meta and
            (sf.last_writer_session == 0 or sf.last_writer_session == cur_sid))
        {
            try flushSharedFile(sf);
        }
    }
}

fn isOpenByOtherSession(drv: u8, dir_cluster: u32, dir_idx: u32) bool {
    const cur_sid = currentFs().session_id;
    for (&open_handles) |*h| {
        if (h.used and h.owner_session != cur_sid) {
            const sf = &shared_files[h.shared_idx];
            if (sf.drv == drv and sf.dir_cluster == dir_cluster and sf.dir_idx == dir_idx) {
                return true;
            }
        }
    }
    return false;
}

fn isOpenByPath(drv: u8, dir_cluster: u32, dir_idx: u32) bool {
    for (&open_handles) |*h| {
        if (!h.used or !h.by_path) continue;
        const sf = &shared_files[h.shared_idx];
        if (sf.drv == drv and sf.dir_cluster == dir_cluster and sf.dir_idx == dir_idx) return true;
    }
    return false;
}

fn isDirOpenByOtherSession(drv: u8, dir_cluster: u32) bool {
    const cur_sid = currentFs().session_id;
    for (&open_handles) |*h| {
        if (h.used and h.owner_session != cur_sid) {
            const sf = &shared_files[h.shared_idx];
            if (sf.drv == drv and sf.dir_cluster == dir_cluster) {
                return true;
            }
        }
    }
    return false;
}

fn invalidateOwnSessionOpenFilesForEntry(drv: u8, dir_cluster: u32, dir_idx: u32) void {
    const cur_sid = currentFs().session_id;
    for (&open_handles) |*handle| {
        if (handle.used and handle.owner_session == cur_sid) {
            const sf = &shared_files[handle.shared_idx];
            if (sf.drv == drv and sf.dir_cluster == dir_cluster and sf.dir_idx == dir_idx) {
                releaseHandle(handle);
            }
        }
    }
}

fn updateOpenFilesAttr(drv: u8, dir_cluster: u32, dir_idx: u32, new_attr: u8) void {
    for (&shared_files) |*sf| {
        if (sf.ref_count > 0 and sf.drv == drv and sf.dir_cluster == dir_cluster and sf.dir_idx == dir_idx) {
            sf.attr = new_attr;
        }
    }
    if ((new_attr & ATTR_READ_ONLY) != 0) {
        for (&open_handles) |*handle| {
            if (handle.used) {
                const sf = &shared_files[handle.shared_idx];
                if (sf.drv == drv and sf.dir_cluster == dir_cluster and sf.dir_idx == dir_idx) {
                    handle.writable = false;
                    handle.acc = ACC_R;
                    handle.deny = 0;
                    handle.mode &= ~(MODE_SHARED | MODE_PERM);
                }
            }
        }
    }
}

fn lookupOpenHandle(drv: u8, fcb: *const [36]u8) ?*OpenHandle {
    if (fcb[16] != HANDLE_MAGIC_0 or fcb[17] != HANDLE_MAGIC_1) return null;
    const idx = fcb[18];
    if (idx >= MAX_OPEN_FILES) return null;
    if (fcb[19] != drv) return null;
    const gen = std.mem.readInt(u16, fcb[20..22], .little);
    const handle = &open_handles[idx];
    if (!handle.used or handle.drv != drv or handle.gen != gen or handle.by_path or handle.owner_session != currentFs().session_id) return null;
    return handle;
}

// --- FATDIR (`T-41`) Operations ---

/// The root directory is the current one again, for this session. Doesn't need the disk.
pub fn resetDirectory(drv: u8) void {
    currentFs().cwds[drv].reset();
}

pub fn chdir(drv: u8, raw_path: []const u8) Error!u8 {
    if (isDriveLockedByOther(drv)) return 5;
    const vol = try ensureMounted(drv);

    var path = raw_path;
    if (path.len >= 2 and path[1] == ':') {
        path = path[2..];
    }
    if (path.len == 0) return 0;

    const cwd = &currentFs().cwds[drv];
    var new = cwd.*;
    if (path[0] == '/' or path[0] == '\\') new.reset();

    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, ".")) {
            continue;
        }
        if (std.mem.eql(u8, comp, "..")) {
            if (new.cluster == 0) continue;
            const ent = (try findExactInDir(vol, new.cluster, "..         ", true)) orelse return 3;
            if ((ent.attr & ATTR_DIRECTORY) == 0) return 5;
            new.up(normalizeDirCluster(vol, entryFirstCluster(vol, &ent)));
            continue;
        }

        const name11 = parseComponent83(comp) orelse return 5;
        const ent = (try findExactInDir(vol, new.cluster, &name11, true)) orelse return 3;
        if ((ent.attr & ATTR_DIRECTORY) == 0) return 5;
        if (!new.down(&ent.name, normalizeDirCluster(vol, entryFirstCluster(vol, &ent)))) return 5;
    }

    cwd.* = new;
    return 0;
}

pub fn getcwdInfo(drv: u8, out_path: *[124]u8) Error!tdfsd_fs.GetcwdInfo {
    if (isDriveLockedByOther(drv)) return .{ .al = 0xFF, .is_fat = false };
    _ = try ensureMounted(drv);
    const cwd = &currentFs().cwds[drv];
    @memset(out_path, 0);
    const len = @min(cwd.len, 123);
    @memcpy(out_path[0..len], cwd.path[0..len]);
    return .{
        .al = 0,
        .is_fat = true,
    };
}

pub fn fatdirTest(drv: u8, dh: u8, buf: ?*[128]u8) Error!u8 {
    if (isDriveLockedByOther(drv)) return 5;
    const vol = try ensureMounted(drv);
    if (dh == 1) {
        const out = buf orelse return 0xFF;
        const total_kb64 = (@as(u64, vol.cluster_count) * @as(u64, vol.sec_per_clus) * 512) / 1024;
        const free_kb64 = (@as(u64, vol.free_clusters) * @as(u64, vol.sec_per_clus) * 512) / 1024;
        const total_kb: u32 = @intCast(@min(total_kb64, std.math.maxInt(u32)));
        const free_kb: u32 = @intCast(@min(free_kb64, std.math.maxInt(u32)));
        std.mem.writeInt(u32, out[0..4], free_kb, .little);
        std.mem.writeInt(u32, out[4..8], total_kb, .little);
    }
    return 0;
}

pub fn fatdirFind(drv: u8, rec: *[128]u8) Error!u8 {
    if (isDriveLockedByOther(drv)) return 5;
    const vol = try ensureMounted(drv);

    const start_idx = std.mem.readInt(u16, rec[0..2], .little);
    const sattr = rec[2];
    const pat11: [11]u8 = rec[3..14].*;
    const req_dir_id = std.mem.readInt(u16, rec[22..24], .little);
    const dir_cluster = resolveDirId(drv, req_dir_id) orelse return 0xFF;

    var cur = (try DirCursor.initAt(vol, dir_cluster, start_idx)) orelse return 0xFF;
    while (try cur.next()) |item| {
        const ent = item.entry;
        if (ent.name[0] == 0x00) return 0xFF;
        if (ent.name[0] == 0xE5) continue;
        if (ent.attr == ATTR_LONG_NAME) continue;

        if ((ent.attr & ATTR_VOLUME_ID) != 0) {
            if ((sattr & ATTR_VOLUME_ID) == 0) continue;
        } else {
            if (sattr == ATTR_VOLUME_ID) continue;
            if (((~sattr) & ent.attr & 0x16) != 0) continue;
        }

        if (!matchName83(&ent.name, &pat11)) continue;

        const next_idx: u16 = @intCast(@min(item.idx + 1, std.math.maxInt(u16)));
        std.mem.writeInt(u16, rec[0..2], next_idx, .little);
        @memcpy(rec[2..13], &ent.name);
        rec[13] = ent.attr;
        std.mem.writeInt(u16, rec[14..16], std.mem.littleToNative(u16, ent.wrt_time), .little);
        std.mem.writeInt(u16, rec[16..18], std.mem.littleToNative(u16, ent.wrt_date), .little);
        const sz: u32 = if ((ent.attr & ATTR_DIRECTORY) != 0) 0 else std.mem.littleToNative(u32, ent.file_size);
        std.mem.writeInt(u32, rec[18..22], sz, .little);
        const out_dir_id = internDirId(drv, dir_cluster);
        std.mem.writeInt(u16, rec[22..24], out_dir_id, .little);
        return 0;
    }
    return 0xFF;
}

pub fn fatdirAttr(drv: u8, dh: u8, rec: *[128]u8) Error!u8 {
    if (isDriveLockedByOther(drv)) return 5;
    const vol = try ensureMountedMut(drv);

    var name11: [11]u8 = undefined;
    for (0..11) |i| name11[i] = std.ascii.toUpper(rec[i]);

    const dir_cluster = currentFs().cwds[drv].cluster;
    const found = (try findExactWithIdxInDir(vol, dir_cluster, &name11, true)) orelse return 2;

    if (dh == 0) {
        rec[13] = found.entry.attr;
        std.mem.writeInt(u16, rec[14..16], std.mem.littleToNative(u16, found.entry.wrt_time), .little);
        std.mem.writeInt(u16, rec[16..18], std.mem.littleToNative(u16, found.entry.wrt_date), .little);
        const sz: u32 = if ((found.entry.attr & ATTR_DIRECTORY) != 0) 0 else std.mem.littleToNative(u32, found.entry.file_size);
        std.mem.writeInt(u32, rec[18..22], sz, .little);
        const out_dir_id = internDirId(drv, dir_cluster);
        std.mem.writeInt(u16, rec[22..24], out_dir_id, .little);
        return 0;
    }

    if (vol.read_only) return 5;
    if ((found.entry.attr & ATTR_VOLUME_ID) != 0) return 5;
    if (isOpenByOtherSession(drv, dir_cluster, found.idx)) return 5;
    prepareSessionMutate(drv, vol.dev_idx);
    const new_attr = (found.entry.attr & ATTR_DIRECTORY) | (rec[11] & 0x27);
    const loc = (try getDirEntryMut(vol, dir_cluster, found.idx)) orelse return error.CorruptFat;
    loc.slot.data[loc.off + 11] = new_attr;
    markDirty(loc.slot, .dir);
    updateOpenFilesAttr(drv, dir_cluster, found.idx, new_attr);
    try flushDevice(drv, vol.dev_idx);
    return 0;
}

pub fn fatdirMkdir(drv: u8, raw_path: []const u8) Error!u8 {
    if (isDriveLockedByOther(drv)) return 5;
    const vol = try ensureMountedMut(drv);
    if (vol.read_only) return 5;
    prepareSessionMutate(drv, vol.dev_idx);

    const resolved = resolveParentAndLeaf(vol, drv, raw_path) catch |err| switch (err) {
        error.PathNotFound => return 3,
        error.AccessDenied => return 5,
        else => |e| return e,
    };

    if ((try findExactWithIdxInDir(vol, resolved.parent_cl, &resolved.leaf11, true)) != null) {
        return 5;
    }

    const new_cl = (try newDirectoryCluster(vol, resolved.parent_cl)) orelse return 5;
    const created = try createDirEntry(vol, resolved.parent_cl, &resolved.leaf11, ATTR_DIRECTORY, new_cl, 0);
    if (created == null) {
        try freeClusterChain(vol, new_cl);
        return 5;
    }

    try flushDevice(drv, vol.dev_idx);
    return 0;
}

/// A cluster with `.` and `..`, or null if the disk is full.
fn newDirectoryCluster(vol: *FatVolume, parent_cl: u32) Error!?u32 {
    const new_cl = (try allocCluster(vol, null)) orelse return null;
    try zeroCluster(vol, new_cl);

    const dt = getDosDateTime();
    const is_fat32 = (vol.fat_type == .fat32);
    const dir_slot = try getSectorMut(vol.drv_idx, vol.dev_idx, clusterToLba(vol, new_cl));
    const dot_name: [11]u8 = ".          ".*;
    const dotdot_name: [11]u8 = "..         ".*;
    writeDirEntryBytes(dir_slot.data[0..32], &dot_name, ATTR_DIRECTORY, new_cl, 0, dt, is_fat32);
    writeDirEntryBytes(dir_slot.data[32..64], &dotdot_name, ATTR_DIRECTORY, parent_cl, 0, dt, is_fat32);
    markDirty(dir_slot, .data);
    return new_cl;
}

const RmdirCwdCtx = struct {
    vol: *const FatVolume,
    drv: u8,
    target_cl: u32,
    blocked: bool = false,
    err: ?Error = null,
};

fn checkRmdirCwdVisitor(raw_ctx: *anyopaque, fs: *SessionFsState) bool {
    const ctx: *RmdirCwdCtx = @ptrCast(@alignCast(raw_ctx));
    if (isClusterInAncestry(ctx.vol, ctx.target_cl, fs.cwds[ctx.drv].cluster)) |in_anc| {
        if (in_anc) {
            ctx.blocked = true;
            return true;
        }
    } else |e| {
        ctx.err = e;
        return true;
    }
    return false;
}

const RenameCwdCtx = struct {
    vol: *const FatVolume,
    drv: u8,
    moved_dir_cl: u32,
    err: ?Error = null,
};

fn resetMovedCwdVisitor(raw_ctx: *anyopaque, fs: *SessionFsState) bool {
    const ctx: *RenameCwdCtx = @ptrCast(@alignCast(raw_ctx));
    const cwd = &fs.cwds[ctx.drv];
    if (cwd.cluster != 0) {
        if (isClusterInAncestry(ctx.vol, ctx.moved_dir_cl, cwd.cluster)) |in_anc| {
            if (in_anc) cwd.reset();
        } else |e| {
            ctx.err = e;
            return true;
        }
    }
    return false;
}

fn resetMovedCwdAllSessions(vol: *const FatVolume, drv: u8, moved_dir_cl: u32) Error!void {
    var ctx: RenameCwdCtx = .{ .vol = vol, .drv = drv, .moved_dir_cl = moved_dir_cl };
    visitAllFs(&ctx, resetMovedCwdVisitor);
    if (ctx.err) |e| return e;
}

pub fn fatdirRmdir(drv: u8, raw_path: []const u8) Error!u8 {
    if (isDriveLockedByOther(drv)) return 5;
    const vol = try ensureMountedMut(drv);
    if (vol.read_only) return 5;
    prepareSessionMutate(drv, vol.dev_idx);

    const resolved = resolveParentAndLeaf(vol, drv, raw_path) catch |err| switch (err) {
        error.PathNotFound => return 3,
        error.AccessDenied => return 5,
        else => |e| return e,
    };

    const found = (try findExactWithIdxInDir(vol, resolved.parent_cl, &resolved.leaf11, true)) orelse return 3;
    if ((found.entry.attr & ATTR_DIRECTORY) == 0) return 3;
    if ((found.entry.attr & ATTR_READ_ONLY) != 0) return 5;

    return if (try removeDirectory(vol, resolved.parent_cl, found.idx, &found.entry) == .removed) 0 else 5;
}

fn removeDirectory(vol: *FatVolume, parent: u32, idx: u32, ent: *const DirEntry) Error!enum { removed, in_use, not_empty } {
    const drv = vol.drv_idx;
    const target_cl = normalizeDirCluster(vol, entryFirstCluster(vol, ent));
    if (target_cl < 2) return error.CorruptFat;

    var rmdir_ctx: RmdirCwdCtx = .{ .vol = vol, .drv = drv, .target_cl = target_cl };
    visitAllFs(&rmdir_ctx, checkRmdirCwdVisitor);
    if (rmdir_ctx.err) |e| return e;
    if (rmdir_ctx.blocked) return .in_use;
    for (&shared_files) |*sf| {
        if (sf.ref_count > 0 and sf.drv == drv and sf.dir_cluster == target_cl) return .in_use;
    }

    var cur = (try DirCursor.initAt(vol, target_cl, 0)) orelse return error.CorruptFat;
    while (try cur.next()) |item| {
        const e = item.entry;
        if (e.name[0] == 0x00) break;
        if (e.name[0] == 0xE5 or e.attr == ATTR_LONG_NAME) continue;
        if (std.mem.eql(u8, &e.name, ".          ") or std.mem.eql(u8, &e.name, "..         ")) continue;
        return .not_empty;
    }

    try validateClusterChain(vol, target_cl);
    try removeEntry(vol, parent, idx, &ent.name);
    try flushDevice(drv, vol.dev_idx);

    try freeClusterChain(vol, target_cl);
    try flushDevice(drv, vol.dev_idx);
    // Its cluster can be that of another directory soon.
    for (&old_names) |*o| {
        if (o.drv == drv and o.dir_cluster == target_cl) o.used = false;
    }
    return .removed;
}

/// Marks an entry and its long name as free.
fn removeEntry(vol: *const FatVolume, dir_cluster: u32, idx: u32, name11: *const [11]u8) Error!void {
    try clearPrecedingLfnEntries(vol, dir_cluster, idx, name11);
    const loc = (try getDirEntryMut(vol, dir_cluster, idx)) orelse return error.CorruptFat;
    loc.slot.data[loc.off] = 0xE5;
    markDirty(loc.slot, .dir);
}

pub fn fatdirRename(drv: u8, old_path: []const u8, new_path: []const u8) Error!u8 {
    if (isDriveLockedByOther(drv)) return 5;
    const vol = try ensureMountedMut(drv);
    if (vol.read_only) return 5;
    prepareSessionMutate(drv, vol.dev_idx);
    try flushAllOpenFilesOnDrive(drv);

    const src = resolveParentAndLeaf(vol, drv, old_path) catch |err| switch (err) {
        error.PathNotFound => return 3,
        error.AccessDenied => return 5,
        else => |e| return e,
    };
    const dst = resolveParentAndLeaf(vol, drv, new_path) catch |err| switch (err) {
        error.PathNotFound => return 3,
        error.AccessDenied => return 5,
        else => |e| return e,
    };

    const src_found = (try findExactWithIdxInDir(vol, src.parent_cl, &src.leaf11, true)) orelse return 2;
    if ((src_found.entry.attr & ATTR_VOLUME_ID) != 0) return 5;
    if ((try findExactWithIdxInDir(vol, dst.parent_cl, &dst.leaf11, true)) != null) return 5;

    const is_dir = (src_found.entry.attr & ATTR_DIRECTORY) != 0;
    const moved_dir_cl = if (is_dir) normalizeDirCluster(vol, entryFirstCluster(vol, &src_found.entry)) else 0;
    if (is_dir and moved_dir_cl < 2) return 5;
    if (!is_dir and isOpenByOtherSession(drv, src.parent_cl, src_found.idx)) return 5;
    if (is_dir and isDirOpenByOtherSession(drv, moved_dir_cl)) return 5;
    if (src.parent_cl != dst.parent_cl) {
        if (is_dir) {
            if (try isClusterInAncestry(vol, moved_dir_cl, dst.parent_cl)) return 5;
        }
    }
    if (!is_dir) {
        try rememberName(vol, src.parent_cl, src_found.idx, &src_found.entry);
        if (try recallName(vol, dst.parent_cl, &dst.leaf11)) |new| {
            const found: Found = .{ .idx = src_found.idx, .entry = src_found.entry };
            if (try renameEntry(vol, src.parent_cl, &found, dst.parent_cl, &new)) return 0;
        }
    }
    if (src.parent_cl == dst.parent_cl) {
        try clearPrecedingLfnEntries(vol, src.parent_cl, src_found.idx, &src_found.entry.name);
        const loc = (try getDirEntryMut(vol, src.parent_cl, src_found.idx)) orelse return error.CorruptFat;
        @memcpy(loc.slot.data[loc.off .. loc.off + 11], &dst.leaf11);
        loc.slot.data[loc.off + 12] &= ~LOWER_CASE;
        markDirty(loc.slot, .dir);
        if (is_dir) {
            try resetMovedCwdAllSessions(vol, drv, moved_dir_cl);
        }
    } else {
        const dst_idx = (try createDirEntry(
            vol,
            dst.parent_cl,
            &dst.leaf11,
            src_found.entry.attr,
            entryFirstCluster(vol, &src_found.entry),
            std.mem.littleToNative(u32, src_found.entry.file_size),
        )) orelse return 5;

        // Preserve original entry metadata/timestamps verbatim except for the new 8.3 name.
        const dst_loc = (try getDirEntryMut(vol, dst.parent_cl, dst_idx)) orelse return error.CorruptFat;
        const src_bytes = std.mem.asBytes(&src_found.entry);
        @memcpy(dst_loc.slot.data[dst_loc.off + 11 .. dst_loc.off + 32], src_bytes[11..32]);
        dst_loc.slot.data[dst_loc.off + 12] &= ~LOWER_CASE;
        markDirty(dst_loc.slot, .dir);

        try clearPrecedingLfnEntries(vol, src.parent_cl, src_found.idx, &src_found.entry.name);
        const src_loc = (try getDirEntryMut(vol, src.parent_cl, src_found.idx)) orelse return error.CorruptFat;
        src_loc.slot.data[src_loc.off] = 0xE5;
        markDirty(src_loc.slot, .dir);
        invalidateOwnSessionOpenFilesForEntry(drv, src.parent_cl, src_found.idx);

        if (is_dir) {
            try setParent(vol, moved_dir_cl, dst.parent_cl);
            try resetMovedCwdAllSessions(vol, drv, moved_dir_cl);
        }
    }

    try flushDevice(drv, vol.dev_idx);
    return 0;
}

/// After a move: `..` of the directory.
fn setParent(vol: *const FatVolume, dir_cluster: u32, parent: u32) Error!void {
    const dd = (try findExactWithIdxInDir(vol, dir_cluster, "..         ", true)) orelse return;
    const loc = (try getDirEntryMut(vol, dir_cluster, dd.idx)) orelse return error.CorruptFat;
    const hi: u16 = if (vol.fat_type == .fat32) @truncate(parent >> 16) else 0;
    std.mem.writeInt(u16, loc.slot.data[loc.off + 20 ..][0..2], hi, .little);
    std.mem.writeInt(u16, loc.slot.data[loc.off + 26 ..][0..2], @truncate(parent), .little);
    markDirty(loc.slot, .dir);
}

// --- FCB & Extended Operations ---

fn openMode(fcb: *const [36]u8, compat: u8, is_make: bool) u8 {
    const f5 = (fcb[5] & 0x80) != 0;
    const f6 = (fcb[6] & 0x80) != 0;
    const perm = (compat & 0x80) != 0;
    const mixed = (compat & 0x10) != 0;
    const m_ro: u8 = if (mixed) ACC_R else (ACC_R | DENY_W);
    if (is_make) {
        return if (f5) M_SHARED else if (perm) M_PERM else M_EXCL;
    }
    if (!f6) {
        return if (f5) M_SHARED else if (perm) M_PERM else M_EXCL;
    }
    if (!f5) {
        return m_ro;
    }
    return if (perm) M_EXCL else m_ro;
}

fn shareMode(v: u8) u8 {
    var m: u8 = 0;
    if ((v & 0x0B) != 0) m |= ACC_R;
    if ((v & 0x04) != 0) m |= ACC_W;
    if ((v & 0x80) != 0) m |= DENY_R;
    if ((v & 0x40) != 0) m |= DENY_W;
    if ((m & (ACC_R | ACC_W)) == 0) m |= ACC_R;
    if ((m & ACC_W) != 0 and (m & DENY_W) == 0) m |= MODE_SHARED;
    return m;
}

/// Opens a file that was found in a directory, if this user may and the others that have it
/// open allow it. The same for an FCB and for a path.
fn openEntry(
    drv: u8,
    vol: *const FatVolume,
    ent: *const DirEntry,
    dir_cluster: u32,
    dir_idx: u32,
    current_user: u8,
    compat: u8,
    raw_mode: u8,
) error{ NotFound, InUse, TooManyOpen }!*OpenHandle {
    const existing_sf_idx = findSharedFileIdx(drv, dir_cluster, dir_idx);
    const live_attr = if (existing_sf_idx) |idx| shared_files[idx].attr else ent.attr;

    // Strict Global rule: non-zero users can only open files marked ATTR_SYSTEM (0x04).
    if (current_user != 0 and (live_attr & ATTR_SYSTEM) == 0) return error.NotFound;

    const allow_global_write = (compat & 0x20) != 0;
    const ro_requested = (raw_mode & (ACC_W | MODE_PERM)) == 0;
    const writable = !vol.read_only and (live_attr & ATTR_READ_ONLY) == 0 and !ro_requested and
        (current_user == 0 or allow_global_write);
    var acc: u8 = raw_mode & 0x03;
    var deny: u8 = (raw_mode >> 2) & 0x03;
    var mode: u8 = raw_mode & (MODE_PERM | MODE_SHARED);
    if (!writable and ((acc & ACC_W) != 0 or (mode & MODE_PERM) != 0)) {
        acc = ACC_R;
        deny = 0;
        mode &= ~(MODE_SHARED | MODE_PERM);
    }

    const cur_sid = currentFs().session_id;
    if (existing_sf_idx) |sf_idx| {
        for (&open_handles) |*o| {
            if (o.used and o.shared_idx == sf_idx and o.owner_session != cur_sid) {
                if (((acc & o.deny) != 0) or ((o.acc & deny) != 0) or (o.wlock and (deny & ACC_W) != 0)) {
                    return error.InUse;
                }
            }
        }
    }

    return allocateOpenHandle(drv, vol, ent, dir_cluster, dir_idx, existing_sf_idx, writable, acc, deny, mode) orelse error.TooManyOpen;
}

fn fOpenCommon(drv: u8, current_user: u8, compat: u8, fcb: *[36]u8, write_len: bool) Error!u8 {
    if (isDriveLockedByOther(drv)) return 0xFF;
    const vol = try ensureMounted(drv);
    if (current_user != 0 and (compat & 0x04) != 0) return 0xFF;

    const parsed = extractFcbName11(fcb);
    if (parsed.has_wild) return 0xFF;

    try flushAllOpenFilesOnDrive(drv);
    const dir_cluster = currentFs().cwds[drv].cluster;
    const found = (try findExactWithIdxInDir(vol, dir_cluster, &parsed.name11, false)) orelse return 0xFF;
    const ent = found.entry;
    const raw_mode = if (write_len)
        shareMode(if (fcb[32] == 0) 0x05 else fcb[32])
    else
        openMode(fcb, compat, false);
    const handle = openEntry(drv, vol, &ent, dir_cluster, found.idx, current_user, compat, raw_mode) catch return 0xFF;
    putHandleInFcb(handle, fcb);

    const file_size = shared_files[handle.shared_idx].file_size;
    const recs: u64 = (@as(u64, file_size) + 127) / 128;
    fcb[12] = 0; // EX
    fcb[13] = 0; // S1
    fcb[14] = 0; // S2
    fcb[15] = @intCast(@min(recs, 128)); // RC

    if (write_len) {
        std.mem.writeInt(u32, fcb[32..36], file_size, .little);
    }
    return 0;
}

pub fn fOpen(drv: u8, current_user: u8, compat: u8, fcb: *[36]u8) Error!u8 {
    return fOpenCommon(drv, current_user, compat, fcb, false);
}

pub fn openLen(drv: u8, current_user: u8, compat: u8, fcb: *[36]u8) Error!u8 {
    return fOpenCommon(drv, current_user, compat, fcb, true);
}

fn fMakeCommon(drv: u8, current_user: u8, compat: u8, fcb: *[36]u8) Error!u8 {
    if (isDriveLockedByOther(drv)) return 0xFF;
    const vol = try ensureMountedMut(drv);
    if (current_user != 0 or vol.read_only) return 0xFF;
    prepareSessionMutate(drv, vol.dev_idx);

    const parsed = extractFcbName11(fcb);
    if (parsed.has_wild or !validateShortName11(&parsed.name11)) return 0xFF;

    const dir_cluster = currentFs().cwds[drv].cluster;
    if ((try findExactWithIdxInDir(vol, dir_cluster, &parsed.name11, true)) != null) return 0xFF;
    if (!hasFreeOpenSlot()) return 0xFF;

    const with_old_name = if (try recallName(vol, dir_cluster, &parsed.name11)) |new| try createNamed(vol, dir_cluster, &new, ATTR_ARCHIVE, 0) else null;
    const dir_idx = with_old_name orelse
        (try createDirEntry(vol, dir_cluster, &parsed.name11, ATTR_ARCHIVE, 0, 0)) orelse return 0xFF;
    var ent: DirEntry = std.mem.zeroes(DirEntry);
    ent.name = parsed.name11;
    ent.attr = ATTR_ARCHIVE;

    const raw_mode = openMode(fcb, compat, true);
    const acc: u8 = raw_mode & 0x03;
    const deny: u8 = (raw_mode >> 2) & 0x03;
    const mode: u8 = raw_mode & (MODE_PERM | MODE_SHARED);
    putHandleInFcb(allocateOpenHandle(drv, vol, &ent, dir_cluster, dir_idx, null, true, acc, deny, mode) orelse return 0xFF, fcb);
    @memset(fcb[12..16], 0);
    fcb[32] = 0;
    try flushDevice(drv, vol.dev_idx);
    return 0;
}

pub fn fMake(drv: u8, current_user: u8, compat: u8, fcb: *[36]u8) Error!u8 {
    return fMakeCommon(drv, current_user, compat, fcb);
}

pub fn makeLen(drv: u8, current_user: u8, compat: u8, fcb: *[36]u8) Error!u8 {
    const rc = try fMakeCommon(drv, current_user, compat, fcb);
    if (rc == 0) {
        @memset(fcb[32..36], 0);
    }
    return rc;
}

pub fn fClose(drv: u8, fcb: *[36]u8) Error!u8 {
    const partial = (fcb[5] & 0x80) != 0;
    // Before the drive is looked at: its medium may be gone.
    if (lookupOpenHandle(drv, fcb)) |handle| {
        if (handle.damaged) {
            if (!partial) {
                releaseHandle(handle);
                fcb[16] = 0;
                fcb[17] = 0;
            }
            return 0xFF;
        }
    }
    const vol = try ensureMountedMut(drv);
    if (lookupOpenHandle(drv, fcb)) |handle| {
        const shared = &shared_files[handle.shared_idx];
        if (shared.dirty_meta and !vol.read_only and
            (shared.last_writer_session == handle.owner_session or shared.last_writer_session == 0 or shared.ref_count == 1))
        {
            try flushSharedFile(shared);
            try flushDevice(drv, vol.dev_idx);
        }
        if (!partial) {
            releaseHandle(handle);
        }
    }
    if (!partial) {
        fcb[16] = 0;
        fcb[17] = 0;
    }
    return 0;
}

fn fSearchAt(
    drv: u8,
    current_user: u8,
    fcb: *[36]u8,
    dma_out: *[128]u8,
    is_first: bool,
) Error!u8 {
    const fs = currentFs();
    var target_drv = drv;
    var pat11: [11]u8 = undefined;
    var start_idx: u32 = 0;
    var dir_cluster: u32 = 0;

    if (is_first) {
        if (isDriveLockedByOther(target_drv)) {
            fs.last_search = .{};
            return 0xFF;
        }
        _ = try ensureMounted(target_drv);
        const wild_user = (fcb[0] & 0x7F) == '?';
        if (!wild_user and current_user != 0) {
            fs.last_search = .{};
            return 0xFF;
        }
        const parsed = extractFcbName11(fcb);
        pat11 = parsed.name11;
        dir_cluster = fs.cwds[target_drv].cluster;
        start_idx = 0;
        fs.last_search = .{
            .active = true,
            .drv = target_drv,
            .dir_cluster = dir_cluster,
            .next_idx = 0,
            .pat11 = pat11,
            .wild_user = wild_user,
        };
    } else {
        if (fcb[16] == SEARCH_MAGIC_0 and fcb[17] == SEARCH_MAGIC_1 and fcb[18] == drv) {
            _ = try ensureMounted(target_drv);
            if ((fcb[0] & 0x7F) != '?' and current_user != 0) return 0xFF;
            const parsed = extractFcbName11(fcb);
            pat11 = parsed.name11;
            const saved_idx = std.mem.readInt(u16, fcb[19..21], .little);
            if (saved_idx == std.math.maxInt(u16)) return 0xFF;
            start_idx = saved_idx;
            const dir_id = std.mem.readInt(u16, fcb[21..23], .little);
            dir_cluster = resolveDirId(target_drv, dir_id) orelse return 0xFF;
        } else if (fs.last_search.active) {
            target_drv = fs.last_search.drv;
            _ = try ensureMounted(target_drv);
            if (!fs.last_search.wild_user and current_user != 0) return 0xFF;
            pat11 = fs.last_search.pat11;
            dir_cluster = fs.last_search.dir_cluster;
            start_idx = fs.last_search.next_idx;
        } else {
            return 0xFF;
        }
    }

    const vol = blk: {
        if (isDriveLockedByOther(target_drv)) return 0xFF;
        break :blk try ensureMounted(target_drv);
    };
    var cur = (try DirCursor.initAt(vol, dir_cluster, start_idx)) orelse {
        fs.last_search.active = false;
        return 0xFF;
    };
    while (try cur.next()) |item| {
        const ent = item.entry;
        if (ent.name[0] == 0x00) {
            fs.last_search.active = false;
            return 0xFF;
        }
        if (ent.name[0] == 0xE5) continue;
        if (ent.attr == ATTR_LONG_NAME) continue;
        if ((ent.attr & (ATTR_VOLUME_ID | ATTR_DIRECTORY)) != 0) continue;
        if (!matchName83(&ent.name, &pat11)) continue;

        @memset(dma_out[0..32], 0);
        dma_out[0] = 0;
        @memcpy(dma_out[1..12], &ent.name);
        if ((ent.attr & ATTR_READ_ONLY) != 0) dma_out[9] |= 0x80;
        if ((ent.attr & (ATTR_HIDDEN | ATTR_SYSTEM)) != 0) dma_out[10] |= 0x80;
        if ((ent.attr & ATTR_ARCHIVE) != 0) dma_out[11] |= 0x80;

        const file_size = std.mem.littleToNative(u32, ent.file_size);
        const recs: u64 = (@as(u64, file_size) + 127) / 128;
        dma_out[15] = @intCast(@min(recs, 128));

        const next_idx32 = item.idx + 1;
        fs.last_search.next_idx = next_idx32;
        fcb[16] = SEARCH_MAGIC_0;
        fcb[17] = SEARCH_MAGIC_1;
        fcb[18] = target_drv;
        const next_idx16: u16 = @intCast(@min(next_idx32, std.math.maxInt(u16)));
        std.mem.writeInt(u16, fcb[19..21], next_idx16, .little);
        std.mem.writeInt(u16, fcb[21..23], internDirId(target_drv, dir_cluster), .little);
        return 0;
    }
    fs.last_search.active = false;
    return 0xFF;
}

/// Reads from a position up to the end of its sector, of the file or of `out`. 0: the end
/// of the file.
fn readBytesAt(vol: *const FatVolume, handle: *OpenHandle, byte_off: u64, out: []u8) Error!usize {
    const shared = &shared_files[handle.shared_idx];
    if (byte_off >= shared.file_size) return 0;

    if (shared.first_cluster < 2) return error.CorruptFat;

    const bytes_per_clus: u64 = @as(u64, vol.sec_per_clus) * 512;
    const target_clus_idx: u32 = @intCast(byte_off / bytes_per_clus);
    const off_in_clus: usize = @intCast(byte_off % bytes_per_clus);
    const sec_in_clus: u32 = @intCast(off_in_clus / 512);
    const off_in_sec: usize = off_in_clus % 512;

    if (handle.seen_chain_gen != shared.chain_gen or target_clus_idx < handle.cur_cluster_idx or handle.cur_cluster < 2) {
        handle.cur_cluster = shared.first_cluster;
        handle.cur_cluster_idx = 0;
        handle.seen_chain_gen = shared.chain_gen;
    }

    while (handle.cur_cluster_idx < target_clus_idx) {
        if (handle.cur_cluster_idx >= vol.cluster_count) return error.CorruptFat;
        handle.cur_cluster = (try nextCluster(vol, handle.cur_cluster)) orelse return error.CorruptFat;
        handle.cur_cluster_idx += 1;
    }

    const lba = clusterToLba(vol, handle.cur_cluster) + sec_in_clus;
    const sec = try getSector(vol.drv_idx, vol.dev_idx, lba);

    const n: usize = @intCast(@min(out.len, 512 - off_in_sec, shared.file_size - byte_off));
    @memcpy(out[0..n], sec[off_in_sec..][0..n]);
    return n;
}

fn readRecordAt(vol: *const FatVolume, handle: *OpenHandle, rec: u32, dma_out: *[128]u8) Error!u8 {
    const n = try readBytesAt(vol, handle, @as(u64, rec) * 128, dma_out);
    if (n == 0) return 1; // EOF
    @memset(dma_out[n..], 0x1A);
    return 0;
}

pub fn fReadSeq(drv: u8, fcb: *[36]u8, dma_out: *[128]u8) Error!u8 {
    if (isDriveLockedByOther(drv)) return 0xFF;
    const vol = try ensureMounted(drv);
    const handle = lookupOpenHandle(drv, fcb) orelse return 0xFF;
    if (handle.damaged) return 0xFF;

    if (fcb[32] >= 128) return 1;
    // S2 (fcb[14]) is a full 8-bit byte per FILMGR.A (NEXTEXT) & FATMGR.A (DORW),
    // giving up to 256 * 32 * 128 = 1,048,576 records (128 MiB).
    const rec: u32 = (@as(u32, fcb[14]) << 12) |
        (@as(u32, fcb[12] & 0x1F) << 7) |
        @as(u32, fcb[32] & 0x7F);

    const rc = try readRecordAt(vol, handle, rec, dma_out);
    if (rc == 0) {
        fcb[32] += 1;
        if (fcb[32] >= 128) {
            if (!(fcb[14] == 0xFF and fcb[12] == 31)) {
                fcb[32] = 0;
                fcb[12] += 1;
                if (fcb[12] >= 32) {
                    fcb[12] = 0;
                    fcb[14] +%= 1;
                }
            }
        }
    }
    return rc;
}

pub fn fReadRand(drv: u8, fcb: *[36]u8, dma_out: *[128]u8) Error!u8 {
    if (isDriveLockedByOther(drv)) return 0xFF;
    const vol = try ensureMounted(drv);
    const handle = lookupOpenHandle(drv, fcb) orelse return 0xFF;
    if (handle.damaged) return 0xFF;

    const rec: u32 = @as(u32, fcb[33]) |
        (@as(u32, fcb[34]) << 8) |
        (@as(u32, fcb[35]) << 16);
    if (rec >= 0x100000) return 6; // FATMGR.A: seek past 128 MiB CP/M record limit

    // Sync CR/EX/S2 from random record number (full 8-bit S2).
    fcb[32] = @intCast(rec & 0x7F);
    const total_ext = rec >> 7;
    fcb[12] = @intCast(total_ext & 0x1F);
    fcb[14] = @intCast((total_ext >> 5) & 0xFF);

    return try readRecordAt(vol, handle, rec, dma_out);
}

pub fn fSize(drv: u8, current_user: u8, compat: u8, fcb: *[36]u8) Error!u8 {
    if (isDriveLockedByOther(drv)) return 0xFF;
    const vol = try ensureMounted(drv);
    if (current_user != 0 and (compat & 0x04) != 0) return 0xFF;

    const parsed = extractFcbName11(fcb);
    if (parsed.has_wild) return 0xFF;

    const dir_cluster = currentFs().cwds[drv].cluster;
    const found = (try findExactWithIdxInDir(vol, dir_cluster, &parsed.name11, false)) orelse return 0xFF;
    const existing_sf = findSharedFileIdx(drv, dir_cluster, found.idx);
    const live_attr = if (existing_sf) |idx| shared_files[idx].attr else found.entry.attr;
    if (current_user != 0 and (live_attr & ATTR_SYSTEM) == 0) return 0xFF;

    const file_size = if (existing_sf) |idx|
        shared_files[idx].file_size
    else
        std.mem.littleToNative(u32, found.entry.file_size);
    const recs: u32 = @intCast(@min((@as(u64, file_size) + 127) / 128, 0x100000));
    fcb[33] = @truncate(recs);
    fcb[34] = @truncate(recs >> 8);
    fcb[35] = @truncate(recs >> 16);
    return 0;
}

pub fn fRandRec(fcb: *[36]u8) u8 {
    const rec: u32 = ((@as(u32, fcb[14]) << 12) |
        (@as(u32, fcb[12] & 0x1F) << 7)) +
        @as(u32, fcb[32]);
    fcb[33] = @truncate(rec);
    fcb[34] = @truncate(rec >> 8);
    fcb[35] = @truncate(rec >> 16);
    return 0;
}

pub fn getLen(drv: u8, fcb: *[36]u8) Error!u8 {
    if (isDriveLockedByOther(drv)) return 0xFF;
    _ = try ensureMounted(drv);
    const handle = lookupOpenHandle(drv, fcb) orelse return 0xFF;
    if (handle.damaged) return 0xFF;
    const shared = &shared_files[handle.shared_idx];
    std.mem.writeInt(u32, fcb[32..36], shared.file_size, .little);
    return 0;
}

pub fn allocInfo(drv: u8) Error!tdfsd_fs.AllocInfo {
    if (isDriveLockedByOther(drv)) return error.DriveLocked;
    const vol = try ensureMounted(drv);
    var total: u64 = vol.cluster_count;
    var free: u64 = vol.free_clusters;
    var blksiz: u8 = 3;

    switch (vol.sec_per_clus) {
        1 => {
            blksiz = 3;
            total /= 2;
            free /= 2;
        },
        2 => blksiz = 3,
        4 => blksiz = 4,
        8 => blksiz = 5,
        16 => blksiz = 6,
        32 => blksiz = 7,
        64 => {
            blksiz = 7;
            total *= 2;
            free *= 2;
        },
        128 => {
            blksiz = 7;
            total *= 4;
            free *= 4;
        },
        else => {},
    }

    return .{
        .blksiz = blksiz,
        .dirblks = 8,
        .total_blks = @intCast(@min(total, 65534)),
        .free_blks = @intCast(@min(free, 65534)),
    };
}

fn extendClusterChain(
    vol: *FatVolume,
    first_cluster: u32,
    cur_tail: u32,
    cur_clusters: u32,
    target_clusters: u32,
) Error!?struct { first: u32, last: u32 } {
    if (target_clusters <= cur_clusters) {
        return .{ .first = first_cluster, .last = cur_tail };
    }

    const need = target_clusters - cur_clusters;
    if (need > vol.cluster_count) return null;
    if (vol.free_clusters < need) {
        var free_cnt: u32 = 0;
        var c: u32 = 2;
        const end_c = vol.cluster_count + 2;
        while (c < end_c) : (c += 1) {
            if ((try readFatRawChecked(vol, c)) == 0) {
                free_cnt += 1;
                if (free_cnt >= need) break;
            }
        }
        if (c >= end_c) {
            vol.free_clusters = free_cnt;
            propagateVolumeFreeState(vol);
        }
        if (free_cnt < need) {
            return null;
        }
    }

    var first_out = first_cluster;
    var prev: ?u32 = if (cur_clusters == 0) null else cur_tail;
    var newly_allocated_head: ?u32 = null;
    var n = cur_clusters;
    while (n < target_clusters) : (n += 1) {
        const nc = (try allocCluster(vol, prev)) orelse {
            if (cur_clusters > 0) {
                if (newly_allocated_head) |nh| {
                    try writeFatEntry(vol, cur_tail, fatEocValue(vol.fat_type));
                    try freeClusterChain(vol, nh);
                }
            } else if (newly_allocated_head) |nh| {
                try freeClusterChain(vol, nh);
            }
            return null;
        };
        try zeroCluster(vol, nc);
        if (newly_allocated_head == null) newly_allocated_head = nc;
        if (first_out < 2) first_out = nc;
        prev = nc;
    }
    return .{ .first = first_out, .last = prev.? };
}

/// Whether another session has locked one of the records from `first` to `last`.
fn writeBlocked(handle: *const OpenHandle, first: u32, last: u32) u8 {
    for (&open_handles) |*o| {
        if (!o.used or o.shared_idx != handle.shared_idx or o.owner_session == handle.owner_session) continue;
        if ((handle.mode & MODE_PERM) != 0 and ((o.deny & ACC_W) != 0 or o.wlock)) {
            return 8;
        }
    }
    for (&record_locks) |l| {
        if (!l.used or l.bytes or l.shared_idx != handle.shared_idx or l.owner_session == handle.owner_session) continue;
        const ls: u64 = l.start;
        const le: u64 = if (l.len == 0xFFFF_FFFF) 0x1_0000_0000 else ls + l.len;
        if (last >= ls and first < le) return 8;
    }
    return 0;
}

fn writeRecordAt(vol: *FatVolume, handle: *OpenHandle, rec: u32, dma_in: *const [128]u8) Error!u8 {
    return writeBytesAt(vol, handle, @as(u64, rec) * 128, dma_in);
}

/// Writes within one sector.
fn writeBytesAt(vol: *FatVolume, handle: *OpenHandle, byte_off: u64, data: []const u8) Error!u8 {
    const shared = &shared_files[handle.shared_idx];
    if (handle.damaged) return 0xFF;
    if (!handle.writable or vol.read_only or ((handle.acc & ACC_W) == 0 and (handle.mode & MODE_PERM) == 0)) return 0x02;
    const end = byte_off + data.len;
    const blk = writeBlocked(handle, @intCast(byte_off / 128), @intCast((end - 1) / 128));
    if (blk != 0) return blk;
    if ((handle.mode & MODE_PERM) != 0) handle.wlock = true;

    const bytes_per_clus: u64 = @as(u64, vol.sec_per_clus) * 512;
    const target_clus_idx: u32 = @intCast(byte_off / bytes_per_clus);
    const off_in_clus: usize = @intCast(byte_off % bytes_per_clus);
    const sec_in_clus: u32 = @intCast(off_in_clus / 512);
    const off_in_sec: usize = off_in_clus % 512;

    if (handle.seen_chain_gen != shared.chain_gen or handle.cur_cluster < 2) {
        handle.cur_cluster = shared.first_cluster;
        handle.cur_cluster_idx = 0;
        handle.seen_chain_gen = shared.chain_gen;
    }

    if (shared.first_cluster < 2) {
        const ext = (try extendClusterChain(vol, 0, 0, 0, target_clus_idx + 1)) orelse return 0x02;
        shared.first_cluster = ext.first;
        shared.chain_gen +%= 1;
        handle.cur_cluster = ext.last;
        handle.cur_cluster_idx = target_clus_idx;
        handle.seen_chain_gen = shared.chain_gen;
        shared.dirty_meta = true;
        shared.last_writer_session = handle.owner_session;
    } else {
        if (target_clus_idx < handle.cur_cluster_idx) {
            handle.cur_cluster = shared.first_cluster;
            handle.cur_cluster_idx = 0;
        }
        while (handle.cur_cluster_idx < target_clus_idx) {
            if (handle.cur_cluster_idx >= vol.cluster_count) return error.CorruptFat;
            const nxt = (try nextCluster(vol, handle.cur_cluster)) orelse break;
            handle.cur_cluster = nxt;
            handle.cur_cluster_idx += 1;
        }
        if (handle.cur_cluster_idx < target_clus_idx) {
            const ext = (try extendClusterChain(
                vol,
                shared.first_cluster,
                handle.cur_cluster,
                handle.cur_cluster_idx + 1,
                target_clus_idx + 1,
            )) orelse {
                handle.cur_cluster = shared.first_cluster;
                handle.cur_cluster_idx = 0;
                return 0x02;
            };
            handle.cur_cluster = ext.last;
            handle.cur_cluster_idx = target_clus_idx;
        }
    }

    const lba = clusterToLba(vol, handle.cur_cluster) + sec_in_clus;
    const sec_slot = try getSectorMut(vol.drv_idx, vol.dev_idx, lba);
    @memcpy(sec_slot.data[off_in_sec..][0..data.len], data);
    markDirty(sec_slot, .data);

    const new_end: u32 = @intCast(@min(end, std.math.maxInt(u32)));
    shared.file_size = @max(shared.file_size, new_end);
    shared.dirty_meta = true;
    shared.last_writer_session = handle.owner_session;
    return 0;
}

pub fn fWriteSeq(drv: u8, fcb: *[36]u8, dma_in: *const [128]u8) Error!u8 {
    if (isDriveLockedByOther(drv)) return 0xFF;
    const vol = try ensureMountedMut(drv);
    prepareSessionMutate(drv, vol.dev_idx);
    const handle = lookupOpenHandle(drv, fcb) orelse return 0xFF;
    if (handle.damaged) return 0xFF;
    if (vol.read_only or !handle.writable or ((handle.acc & ACC_W) == 0 and (handle.mode & MODE_PERM) == 0)) return 0x02;

    if (fcb[32] >= 128) return 2;
    const rec: u32 = (@as(u32, fcb[14]) << 12) |
        (@as(u32, fcb[12] & 0x1F) << 7) |
        @as(u32, fcb[32] & 0x7F);

    const rc = try writeRecordAt(vol, handle, rec, dma_in);
    if (rc == 0) {
        fcb[32] += 1;
        if (fcb[32] >= 128) {
            if (!(fcb[14] == 0xFF and fcb[12] == 31)) {
                fcb[32] = 0;
                fcb[12] += 1;
                if (fcb[12] >= 32) {
                    fcb[12] = 0;
                    fcb[14] +%= 1;
                }
            }
        }
    }
    return rc;
}

pub fn fWriteRand(drv: u8, fcb: *[36]u8, dma_in: *const [128]u8) Error!u8 {
    if (isDriveLockedByOther(drv)) return 0xFF;
    const vol = try ensureMountedMut(drv);
    prepareSessionMutate(drv, vol.dev_idx);
    const handle = lookupOpenHandle(drv, fcb) orelse return 0xFF;
    if (handle.damaged) return 0xFF;
    if (vol.read_only or !handle.writable or ((handle.acc & ACC_W) == 0 and (handle.mode & MODE_PERM) == 0)) return 0x02;

    const rec: u32 = @as(u32, fcb[33]) |
        (@as(u32, fcb[34]) << 8) |
        (@as(u32, fcb[35]) << 16);
    if (rec >= 0x100000) return 6;

    fcb[32] = @intCast(rec & 0x7F);
    const total_ext = rec >> 7;
    fcb[12] = @intCast(total_ext & 0x1F);
    fcb[14] = @intCast((total_ext >> 5) & 0xFF);

    return try writeRecordAt(vol, handle, rec, dma_in);
}

pub fn setLen(drv: u8, fcb: *[36]u8) Error!u8 {
    if (isDriveLockedByOther(drv)) return 0xFF;
    const vol = try ensureMountedMut(drv);
    prepareSessionMutate(drv, vol.dev_idx);
    const handle = lookupOpenHandle(drv, fcb) orelse return 0xFF;
    return setLength(vol, handle, std.mem.readInt(u32, fcb[32..36], .little));
}

fn setLength(vol: *FatVolume, handle: *OpenHandle, new_len: u32) Error!u8 {
    const drv = vol.drv_idx;
    if (handle.damaged) return 0xFF;
    if (!handle.writable or vol.read_only or ((handle.acc & ACC_W) == 0 and (handle.mode & MODE_PERM) == 0)) return 0xFF;
    if (writeBlocked(handle, 0, 0) != 0) return 8;
    if ((handle.mode & MODE_PERM) != 0) handle.wlock = true;
    const shared = &shared_files[handle.shared_idx];

    const bytes_per_clus: u64 = @as(u64, vol.sec_per_clus) * 512;
    const needed_clusters: u32 = if (new_len == 0)
        0
    else
        @intCast((@as(u64, new_len) + bytes_per_clus - 1) / bytes_per_clus);

    if (needed_clusters == 0) {
        if (shared.first_cluster >= 2) {
            const old_first = shared.first_cluster;
            try validateClusterChain(vol, old_first);
            shared.first_cluster = 0;
            shared.file_size = 0;
            shared.chain_gen +%= 1;
            shared.dirty_meta = true;
            shared.last_writer_session = handle.owner_session;
            handle.cur_cluster = 0;
            handle.cur_cluster_idx = 0;
            handle.seen_chain_gen = shared.chain_gen;
            try flushSharedFile(shared);
            try flushDevice(drv, vol.dev_idx);
            try freeClusterChain(vol, old_first);
            try flushDevice(drv, vol.dev_idx);
            return 0;
        }
    } else {
        var cur_clusters: u32 = 0;
        var last_clus: u32 = 0;
        if (shared.first_cluster >= 2) {
            var c: ?u32 = shared.first_cluster;
            while (c) |cl| {
                if (cur_clusters >= vol.cluster_count) return error.CorruptFat;
                cur_clusters += 1;
                last_clus = cl;
                if (cur_clusters == needed_clusters) break;
                c = try nextCluster(vol, cl);
            }
            if (cur_clusters == needed_clusters) {
                if (try nextCluster(vol, last_clus)) |tail_next| {
                    try validateClusterChain(vol, tail_next);
                    shared.file_size = new_len;
                    shared.dirty_meta = true;
                    shared.last_writer_session = handle.owner_session;
                    try flushSharedFile(shared);
                    try flushDevice(drv, vol.dev_idx);
                    shared.first_cluster = try truncateClusterChain(vol, shared.first_cluster, needed_clusters);
                    shared.chain_gen +%= 1;
                    handle.cur_cluster = shared.first_cluster;
                    handle.cur_cluster_idx = 0;
                    handle.seen_chain_gen = shared.chain_gen;
                    try flushDevice(drv, vol.dev_idx);
                    return 0;
                }
            }
        }
        if (cur_clusters < needed_clusters) {
            const ext = (try extendClusterChain(vol, shared.first_cluster, last_clus, cur_clusters, needed_clusters)) orelse return 0xFF;
            if (shared.first_cluster != ext.first) {
                shared.first_cluster = ext.first;
                shared.chain_gen +%= 1;
            }
        }
    }

    shared.file_size = new_len;
    handle.cur_cluster = shared.first_cluster;
    handle.cur_cluster_idx = 0;
    handle.seen_chain_gen = shared.chain_gen;
    shared.dirty_meta = true;
    shared.last_writer_session = handle.owner_session;
    try flushSharedFile(shared);
    try flushDevice(drv, vol.dev_idx);
    return 0;
}

pub fn fDelete(drv: u8, current_user: u8, fcb: *const [36]u8) Error!u8 {
    if (isDriveLockedByOther(drv)) return 0xFF;
    const vol = try ensureMountedMut(drv);
    if (current_user != 0 or vol.read_only) return 0xFF;
    prepareSessionMutate(drv, vol.dev_idx);
    try flushAllOpenFilesOnDrive(drv);
    try flushDevice(drv, vol.dev_idx);

    const parsed = extractFcbName11(fcb);
    const dir_cluster = currentFs().cwds[drv].cluster;
    var cur = (try DirCursor.initAt(vol, dir_cluster, 0)) orelse return 0xFF;
    var deleted_count: u32 = 0;
    while (try cur.next()) |item| {
        const ent = item.entry;
        if (ent.name[0] == 0x00) break;
        if (ent.name[0] == 0xE5 or ent.attr == ATTR_LONG_NAME) continue;
        if ((ent.attr & (ATTR_READ_ONLY | ATTR_DIRECTORY | ATTR_VOLUME_ID)) != 0) continue;
        if (!matchName83(&ent.name, &parsed.name11)) continue;
        if (isOpenByOtherSession(drv, dir_cluster, item.idx)) continue;

        try rememberName(vol, dir_cluster, item.idx, &ent);
        try removeFile(vol, dir_cluster, item.idx, &ent);
        deleted_count += 1;
    }

    if (deleted_count == 0) return 0xFF;
    return 0;
}

/// Closes it where this session has it open.
fn removeFile(vol: *FatVolume, dir_cluster: u32, idx: u32, ent: *const DirEntry) Error!void {
    const first = entryFirstCluster(vol, ent);
    if (first >= 2) try validateClusterChain(vol, first);

    invalidateOwnSessionOpenFilesForEntry(vol.drv_idx, dir_cluster, idx);
    try removeEntry(vol, dir_cluster, idx, &ent.name);
    try flushDevice(vol.drv_idx, vol.dev_idx);

    if (first >= 2) {
        try freeClusterChain(vol, first);
        try flushDevice(vol.drv_idx, vol.dev_idx);
    }
}

pub fn fRename(drv: u8, current_user: u8, fcb: *const [36]u8) Error!u8 {
    if (isDriveLockedByOther(drv)) return 0xFF;
    const vol = try ensureMountedMut(drv);
    if (current_user != 0 or vol.read_only) return 0xFF;
    prepareSessionMutate(drv, vol.dev_idx);

    const old_parsed = extractFcbName11(fcb);
    if (old_parsed.has_wild) return 0xFF;

    var new_name11: [11]u8 = undefined;
    for (0..11) |i| {
        const c = std.ascii.toUpper(fcb[17 + i] & 0x7F);
        if (c == '?') return 0xFF;
        new_name11[i] = c;
    }
    if (!validateShortName11(&new_name11)) return 0xFF;

    try flushAllOpenFilesOnDrive(drv);
    const dir_cluster = currentFs().cwds[drv].cluster;
    const old_found = (try findExactWithIdxInDir(vol, dir_cluster, &old_parsed.name11, false)) orelse return 0xFF;
    if (isOpenByOtherSession(drv, dir_cluster, old_found.idx)) return 0xFF;
    if ((try findExactWithIdxInDir(vol, dir_cluster, &new_name11, true)) != null) return 0xFF;

    try rememberName(vol, dir_cluster, old_found.idx, &old_found.entry);
    if (try recallName(vol, dir_cluster, &new_name11)) |new| {
        const found: Found = .{ .idx = old_found.idx, .entry = old_found.entry };
        if (try renameEntry(vol, dir_cluster, &found, dir_cluster, &new)) return 0;
    }

    try clearPrecedingLfnEntries(vol, dir_cluster, old_found.idx, &old_found.entry.name);
    const loc = (try getDirEntryMut(vol, dir_cluster, old_found.idx)) orelse return error.CorruptFat;
    @memcpy(loc.slot.data[loc.off .. loc.off + 11], &new_name11);
    loc.slot.data[loc.off + 12] &= ~LOWER_CASE;
    markDirty(loc.slot, .dir);

    try flushDevice(drv, vol.dev_idx);
    return 0;
}

pub fn fAttrib(drv: u8, current_user: u8, fcb: *const [36]u8) Error!u8 {
    if (isDriveLockedByOther(drv)) return 0xFF;
    const vol = try ensureMountedMut(drv);
    if (current_user != 0 or vol.read_only) return 0xFF;
    prepareSessionMutate(drv, vol.dev_idx);

    const parsed = extractFcbName11(fcb);
    if (parsed.has_wild) return 0xFF;

    const dir_cluster = currentFs().cwds[drv].cluster;
    const found = (try findExactWithIdxInDir(vol, dir_cluster, &parsed.name11, false)) orelse return 0xFF;
    if (isOpenByOtherSession(drv, dir_cluster, found.idx)) return 0xFF;

    var new_attr: u8 = found.entry.attr & ATTR_HIDDEN;
    if ((fcb[9] & 0x80) != 0) new_attr |= ATTR_READ_ONLY;
    if ((fcb[10] & 0x80) != 0) new_attr |= ATTR_SYSTEM;
    if ((fcb[11] & 0x80) != 0) new_attr |= ATTR_ARCHIVE;

    const loc = (try getDirEntryMut(vol, dir_cluster, found.idx)) orelse return error.CorruptFat;
    loc.slot.data[loc.off + 11] = new_attr;
    markDirty(loc.slot, .dir);
    updateOpenFilesAttr(drv, dir_cluster, found.idx, new_attr);

    try flushDevice(drv, vol.dev_idx);
    return 0;
}

pub fn driveStatus(drv: u8) netreq.Regs {
    const vol = ensureMountedInternal(drv, false) catch {
        return .{ .al = 0xFF, .bl = 0, .bh = 0 };
    };
    return .{ .al = 0, .bl = 1, .bh = if (vol.read_only) 1 else 0 };
}

pub fn fLock(drv: u8, compat: u8, fcb: *[36]u8, count_m1: u8, unlock: bool) u8 {
    if (isDriveLockedByOther(drv)) return 0xFF;
    const handle = lookupOpenHandle(drv, fcb) orelse return 0xFF;
    if (handle.damaged) return 0xFF;
    if ((handle.mode & MODE_SHARED) == 0) return 0;
    const handle_idx: u8 = handleIndex(handle);

    const rec: u32 = @as(u32, fcb[33]) | (@as(u32, fcb[34]) << 8) | (@as(u32, fcb[35]) << 16);
    const all_inclusive = (rec == 0xFF_FFFF);
    if (!all_inclusive and rec >= 0x100000) return 6;
    if (!all_inclusive and (compat & 0x08) == 0) {
        fcb[32] = @intCast(rec & 0x7F);
        const total_ext = rec >> 7;
        fcb[12] = @intCast(total_ext & 0x1F);
        fcb[14] = @intCast((total_ext >> 5) & 0xFF);
    }
    const a: u64 = if (all_inclusive) 0 else rec;
    const b: u64 = if (all_inclusive) 0x1_0000_0000 else @as(u64, rec) + @as(u64, count_m1) + 1;
    const lock_len: u32 = if (all_inclusive) 0xFFFF_FFFF else @intCast(@min(b - a, 0xFFFF_FFFF));

    if (unlock) {
        for (&record_locks) |*l| {
            if (!l.used or l.bytes or l.handle_idx != handle_idx) continue;
            const ls: u64 = l.start;
            const le: u64 = if (l.len == 0xFFFF_FFFF) 0x1_0000_0000 else ls + l.len;
            if (ls >= b or le <= a) continue;

            if (a <= ls and b >= le) {
                l.* = .{};
            } else if (a > ls and b < le) {
                l.len = @intCast(a - ls);
                if (b < 0x1_0000_0000) {
                    for (&record_locks) |*slot| {
                        if (!slot.used) {
                            slot.* = .{
                                .used = true,
                                .handle_idx = handle_idx,
                                .shared_idx = handle.shared_idx,
                                .owner_session = handle.owner_session,
                                .start = @intCast(b),
                                .len = @intCast(@min(le - b, 0xFFFF_FFFF)),
                            };
                            break;
                        }
                    }
                }
            } else if (a <= ls) {
                l.start = @intCast(b);
                l.len = @intCast(@min(le - b, 0xFFFF_FFFF));
            } else {
                l.len = @intCast(a - ls);
            }
        }
        return 0;
    }

    for (&record_locks) |l| {
        if (!l.used or l.bytes or l.shared_idx != handle.shared_idx or l.owner_session == handle.owner_session) continue;
        const ls: u64 = l.start;
        const le: u64 = if (l.len == 0xFFFF_FFFF) 0x1_0000_0000 else ls + l.len;
        if (ls < b and le > a) return 8;
    }

    const start32: u32 = @intCast(a);
    for (&record_locks) |l| {
        if (l.used and !l.bytes and l.handle_idx == handle_idx and l.start == start32 and l.len == lock_len) {
            return 0;
        }
    }
    for (&record_locks) |*slot| {
        if (!slot.used) {
            slot.* = .{
                .used = true,
                .handle_idx = handle_idx,
                .shared_idx = handle.shared_idx,
                .owner_session = handle.owner_session,
                .start = start32,
                .len = lock_len,
            };
            return 0;
        }
    }
    return 0xFF;
}

/// `T-46` (lock) and `T-47` (unlock) of `len` bytes from `start`. Unlocking
/// takes the range of an earlier lock, as in tdfsd.
pub fn lockRange(drv: u8, fcb: *[36]u8, start: u32, len: u32, unlock: bool) u8 {
    if (isDriveLockedByOther(drv)) return 0xFF;
    const handle = lookupOpenHandle(drv, fcb) orelse return 0xFF;
    if (handle.damaged) return 0xFF;
    const handle_idx: u8 = handleIndex(handle);
    const end = @as(u64, start) + len;

    var free: ?*RecordLock = null;
    for (&record_locks) |*l| {
        if (!l.used) {
            if (free == null) free = l;
        } else if (l.bytes and l.shared_idx == handle.shared_idx) {
            if (l.handle_idx == handle_idx and l.start == start and l.len == len) {
                if (unlock) l.* = .{};
                return 0;
            }
            const taken = l.start < end and @as(u64, l.start) + l.len > start;
            if (!unlock and taken and l.owner_session != handle.owner_session) return 0xFF;
        }
    }
    if (unlock) return 0xFF;
    const slot = free orelse return 0xFF;
    slot.* = .{
        .used = true,
        .bytes = true,
        .handle_idx = handle_idx,
        .shared_idx = handle.shared_idx,
        .owner_session = handle.owner_session,
        .start = start,
        .len = len,
    };
    return 0;
}

// --- Files and directories by path and handle ---
//
// A file that is open here and with an FCB is one open file: `openEntry`, `shared_files` and
// the sectors in memory are the same. Names go through `fat_names`.

pub const PathError = paths.PathError;
pub const PathEntry = paths.PathEntry;
pub const NameBuffer = paths.NameBuffer;
const MAX_SHORT_UTF8 = paths.MAX_SHORT_UTF8;
const MAX_NAME_UTF8 = paths.MAX_NAME_UTF8;

/// The index of a directory itself among the open files: its entries are in it, and as an
/// entry it has no index that `..` or the root could give.
const DIRECTORY_ITSELF: u32 = 0xFFFF_FFFF;

/// Only used while the file system is locked. Not on the stack, which is small.
var long_name: names.LongName = .{};
var component_units: [names.MAX_NAME]u16 = undefined;

const Found = struct { idx: u32, entry: DirEntry };

/// Goes through a directory, with the long name of each entry in `long_name`.
const NameCursor = struct {
    cur: ?DirCursor,

    fn init(vol: *const FatVolume, dir_cluster: u32, start_idx: u32) Error!NameCursor {
        long_name.reset();
        return .{ .cur = try DirCursor.initAt(vol, dir_cluster, start_idx) };
    }

    fn next(self: *NameCursor) Error!?Found {
        const cur = if (self.cur) |*c| c else return null;
        while (try cur.next()) |item| {
            const ent = item.entry;
            if (ent.name[0] == 0x00) return null;
            if (ent.name[0] != 0xE5 and names.isLongEntry(ent.attr)) {
                long_name.add(std.mem.asBytes(&ent));
            } else if (ent.name[0] == 0xE5 or ent.attr & ATTR_VOLUME_ID != 0) {
                long_name.reset();
            } else {
                return .{ .idx = item.idx, .entry = ent };
            }
        }
        return null;
    }
};

fn findName(vol: *const FatVolume, dir_cluster: u32, wanted: []const u16) Error!?Found {
    var best: ?Found = null;
    var best_match: names.Match = .none;
    var cur = try NameCursor.init(vol, dir_cluster, 0);
    while (try cur.next()) |found| {
        defer long_name.reset();
        if (found.entry.name[0] == '.') continue;
        const m = names.match(wanted, long_name.of(&found.entry.name), &found.entry.name, found.entry.nt_res);
        if (@intFromEnum(m) <= @intFromEnum(best_match)) continue;
        best = found;
        best_match = m;
        if (m == .exact) break;
    }
    return best;
}

const Target = struct {
    /// The entry and the directory in which it is. Null: a directory without one (the root,
    /// or the path ends with `.` or `..`).
    found: ?Found = null,
    parent: u32 = 0,
    /// The directory, if it is one.
    dir: ?u32 = null,
};

fn findPath(vol: *const FatVolume, drv: u8, path: []const u8) (Error || PathError)!Target {
    return followPath(vol, &currentFs().cwds[drv], path, null);
}

/// `trail`: a copy of `start`, which goes along to the directory where the path ends.
fn followPath(vol: *const FatVolume, start: *const DriveCwd, path: []const u8, trail: ?*DriveCwd) (Error || PathError)!Target {
    const from_root = path.len > 0 and path[0] == '/';
    if (trail) |tr| if (from_root) tr.reset();
    var target: Target = .{ .dir = if (from_root) 0 else start.cluster };
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |component| {
        const dir = target.dir orelse return error.NotDirectory;
        if (std.mem.eql(u8, component, ".")) continue;
        if (std.mem.eql(u8, component, "..")) {
            target = .{ .dir = 0 };
            if (dir != 0) {
                const up = (try findExactInDir(vol, dir, "..         ", true)) orelse return error.CorruptFat;
                target.dir = normalizeDirCluster(vol, entryFirstCluster(vol, &up));
                if (trail) |tr| tr.up(target.dir.?);
            }
            continue;
        }
        const found = (try findName(vol, dir, try names.fromPath(component, &component_units))) orelse return error.NotFound;
        target = .{ .found = found, .parent = dir };
        if (found.entry.attr & ATTR_DIRECTORY != 0) {
            const cluster = entryFirstCluster(vol, &found.entry);
            if (cluster < 2) return error.CorruptFat;
            target.dir = normalizeDirCluster(vol, cluster);
            if (trail) |tr| if (!tr.down(&found.entry.name, target.dir.?)) return error.NameTooLong;
        }
    }
    if (target.dir == null and path[path.len - 1] == '/') return error.NotDirectory;
    return target;
}

/// The entry as others see it: also what was written and isn't on the disk yet.
fn describe(drv: u8, dir_cluster: u32, found: *const Found, long: ?[]const u16, buf: NameBuffer) PathEntry {
    const ent = &found.entry;
    const le = std.mem.littleToNative;
    var units: [12]u16 = undefined;
    var out: PathEntry = .{
        .size = le(u32, ent.file_size),
        .attr = ent.attr,
        .write_date = le(u16, ent.wrt_date),
        .write_time = le(u16, ent.wrt_time),
        .create_date = le(u16, ent.crt_date),
        .create_time = le(u16, ent.crt_time),
        .access_date = le(u16, ent.lst_acc_date),
        .short_len = names.toUtf8(names.shortName(&ent.name, 0, &units), buf.short).len,
    };
    out.name_len = names.toUtf8(long orelse names.shortName(&ent.name, ent.nt_res, &units), buf.name).len;
    if (ent.attr & ATTR_DIRECTORY != 0) {
        out.size = 0;
    } else if (findSharedFileIdx(drv, dir_cluster, found.idx)) |i| {
        out.size = shared_files[i].file_size;
        out.attr = shared_files[i].attr;
    }
    return out;
}

/// The long name of an entry, if it has one.
fn longNameOf(vol: *const FatVolume, dir_cluster: u32, idx: u32, name11: *const [11]u8) Error!?[]const u16 {
    var cur = try NameCursor.init(vol, dir_cluster, idx -| @as(u32, names.MAX_ENTRIES));
    while (try cur.next()) |found| {
        if (found.idx == idx) return long_name.of(name11);
        if (found.idx > idx) break;
        long_name.reset();
    }
    return null;
}

fn mayRead(current_user: u8, compat: u8, attr: u8) bool {
    return current_user == 0 or (compat & 0x04 == 0 and attr & ATTR_SYSTEM != 0);
}

/// The long name of an entry that was found earlier.
fn describeAgain(vol: *const FatVolume, dir_cluster: u32, idx: u32, buf: NameBuffer) Error!?PathEntry {
    var cur = try NameCursor.init(vol, dir_cluster, idx -| @as(u32, names.MAX_ENTRIES));
    while (try cur.next()) |found| {
        defer long_name.reset();
        if (found.idx == idx) return describe(vol.drv_idx, dir_cluster, &found, long_name.of(&found.entry.name), buf);
        if (found.idx > idx) break;
    }
    return null;
}

pub fn stat(drv: u8, current_user: u8, compat: u8, path: []const u8, buf: NameBuffer) (Error || PathError)!PathEntry {
    if (isDriveLockedByOther(drv)) return error.InUse;
    const vol = try ensureMounted(drv);
    const target = try findPath(vol, drv, path);
    const found = target.found orelse return .{};
    const entry = (try describeAgain(vol, target.parent, found.idx, buf)) orelse return error.CorruptFat;
    if (target.dir == null and !mayRead(current_user, compat, entry.attr)) return error.NotFound;
    return entry;
}

/// `chdir` for a path with long names. The directory has a short path too, which is the one
/// that programs with FCBs and the prompt get, so that has to fit.
pub fn changeDirectory(drv: u8, path: []const u8) (Error || PathError)!void {
    if (isDriveLockedByOther(drv)) return error.InUse;
    const vol = try ensureMounted(drv);
    const cwd = &currentFs().cwds[drv];
    var new = cwd.*;
    const target = try followPath(vol, cwd, path, &new);
    if (target.dir == null) return error.NotDirectory;
    cwd.* = new;
}

/// The current directory with its long names, such as `/Letters/Very old ones`.
pub fn currentDirectory(drv: u8, out: []u8) (Error || PathError)![]const u8 {
    if (isDriveLockedByOther(drv)) return error.InUse;
    const vol = try ensureMounted(drv);
    const cwd = &currentFs().cwds[drv];
    if (out.len == 0) return error.NameTooLong;
    out[0] = '/';
    var n: usize = 0;
    var dir: u32 = 0;
    var it = std.mem.tokenizeScalar(u8, cwd.path[0..cwd.len], '\\');
    next: while (it.next()) |short| {
        var cur = try NameCursor.init(vol, dir, 0);
        while (try cur.next()) |found| {
            defer long_name.reset();
            var buf: [12]u8 = undefined;
            const ent = &found.entry;
            if (ent.attr & ATTR_DIRECTORY == 0 or !std.mem.eql(u8, formatTrimmed83(&ent.name, &buf), short)) continue;
            var units: [12]u16 = undefined;
            var utf8: [MAX_NAME_UTF8]u8 = undefined;
            const name = names.toUtf8(long_name.of(&ent.name) orelse names.shortName(&ent.name, ent.nt_res, &units), &utf8);
            if (n + 1 + name.len > out.len) return error.NameTooLong;
            out[n] = '/';
            @memcpy(out[n + 1 ..][0..name.len], name);
            n += 1 + name.len;
            dir = normalizeDirCluster(vol, entryFirstCluster(vol, ent));
            continue :next;
        }
        return error.NotFound;
    }
    return out[0..@max(n, 1)];
}

pub const OpenOptions = paths.OpenOptions;

/// Opens a file or a directory. `sharing` is the sharing vector of T-44. Returns the number
/// for the program.
pub fn openPath(drv: u8, current_user: u8, compat: u8, path: []const u8, sharing: u8, options: OpenOptions) (Error || PathError)!u31 {
    if (isDriveLockedByOther(drv)) return error.InUse;
    const mode = shareMode(sharing);
    const to_write = mode & ACC_W != 0;
    const vol = try ensureMountedMut(drv);
    if (options.directory) return openDirectory(vol, try findPath(vol, drv, path));

    if ((to_write or options.create) and vol.read_only) return error.ReadOnlyDisk;
    if (to_write or options.create) prepareSessionMutate(drv, vol.dev_idx);
    const target = if (options.create) blk: {
        const place = try findPlace(vol, drv, path);
        if (place.found == null) {
            if (path[path.len - 1] == '/') return error.IsDirectory;
            if (current_user != 0) return error.NoAccess;
            if (!hasFreeOpenSlot()) return error.TooManyOpen;
            const new = (try newEntryName(vol, place.dir, place.name, null)) orelse return error.DiskFull;
            const idx = (try createNamed(vol, place.dir, &new, ATTR_ARCHIVE, 0)) orelse return error.DiskFull;
            try flushDevice(drv, vol.dev_idx);
            var ent = std.mem.zeroes(DirEntry);
            ent.attr = ATTR_ARCHIVE;
            break :blk Target{ .found = .{ .idx = idx, .entry = ent }, .parent = place.dir };
        }
        if (options.exclusive) return error.Exists;
        const there = place.target(vol);
        if (there.dir == null and path[path.len - 1] == '/') return error.NotDirectory;
        break :blk there;
    } else try findPath(vol, drv, path);

    if (target.dir != null) return error.IsDirectory;
    const found = target.found.?;
    if (current_user != 0 and compat & 0x04 != 0) return error.NotFound;
    const handle = try openEntry(drv, vol, &found.entry, target.parent, found.idx, current_user, compat, mode);
    errdefer releaseHandle(handle);
    // With an FCB such a file opens for reading. Here the program asked for more.
    if (to_write and !handle.writable) return error.NoAccess;
    if (options.truncate) {
        if (!to_write) return error.NoAccess;
        if (shared_files[handle.shared_idx].file_size > 0) try writeResult(try setLength(vol, handle, 0));
    }
    handle.by_path = true;
    return handleNumber(handle);
}

fn openDirectory(vol: *const FatVolume, target: Target) PathError!u31 {
    const dir = target.dir orelse return error.NotDirectory;
    // With its own cluster as the directory it counts as in use for RMDIR, as a file in it does.
    const existing = findSharedFileIdx(vol.drv_idx, dir, DIRECTORY_ITSELF);
    var ent: DirEntry = std.mem.zeroes(DirEntry);
    ent.attr = ATTR_DIRECTORY;
    const h = allocateOpenHandle(vol.drv_idx, vol, &ent, dir, DIRECTORY_ITSELF, existing, false, ACC_R, 0, 0) orelse
        return error.TooManyOpen;
    h.is_dir = true;
    h.by_path = true;
    return handleNumber(h);
}

/// Includes the generation, so that the number of a closed file isn't that of the next one.
fn handleNumber(handle: *const OpenHandle) u31 {
    return @as(u31, handle.gen & 0x7FFF) << 8 | handleIndex(handle);
}

fn handleOf(number: u32) PathError!*OpenHandle {
    const idx = number & 0xFF;
    if (idx >= MAX_OPEN_FILES) return error.BadHandle;
    const h = &open_handles[idx];
    if (!h.used or !h.by_path or h.owner_session != currentFs().session_id or handleNumber(h) != number) return error.BadHandle;
    return h;
}

/// The drive of a handle of this session.
pub fn handleDrive(number: u32) PathError!u8 {
    return (try handleOf(number)).drv;
}

const Ready = struct { vol: *const FatVolume, handle: *OpenHandle };

/// A handle, to read with it.
fn readyHandle(number: u32, directory: bool) (Error || PathError)!Ready {
    const drv = (try handleOf(number)).drv;
    if (isDriveLockedByOther(drv)) return error.InUse;
    const vol = try ensureMounted(drv);
    // Mounting can wait for the user, and finds out that the medium is another one.
    const h = try handleOf(number);
    if (h.damaged) return error.IoError;
    if (h.is_dir != directory) return if (directory) error.NotDirectory else error.IsDirectory;
    return .{ .vol = vol, .handle = h };
}

/// Reads on from the position, up to the end of a sector. 0: the end of the file.
pub fn readHandle(number: u32, out: []u8) (Error || PathError)!usize {
    const r = try readyHandle(number, false);
    if (r.handle.acc & ACC_R == 0) return error.BadHandle;
    const n = try readBytesAt(r.vol, r.handle, r.handle.pos, out);
    r.handle.pos += n;
    return n;
}

pub const SeekFrom = paths.SeekFrom;

/// Moves the position, also past the end. With a directory only back to the start.
pub fn seekHandle(number: u32, offset: i64, from: SeekFrom) PathError!?u63 {
    const h = try handleOf(number);
    if (h.damaged) return null;
    const base: u64 = switch (from) {
        .start => 0,
        .position => h.pos,
        .end => shared_files[h.shared_idx].file_size,
    };
    const pos = std.math.add(i64, @intCast(base), offset) catch return null;
    if (pos < 0 or (h.is_dir and (from != .start or pos != 0))) return null;
    h.pos = @intCast(pos);
    return @intCast(pos);
}

pub fn statHandle(number: u32, buf: NameBuffer) (Error || PathError)!PathEntry {
    const is_dir = (try handleOf(number)).is_dir;
    const r = try readyHandle(number, is_dir);
    if (is_dir) return .{};
    const sf = &shared_files[r.handle.shared_idx];
    return (try describeAgain(r.vol, sf.dir_cluster, sf.dir_idx, buf)) orelse error.NotFound;
}

/// The next entry of a directory, without `.` and `..`. Null: there are no more.
pub fn readDirectory(number: u32, buf: NameBuffer) (Error || PathError)!?PathEntry {
    const r = try readyHandle(number, true);
    const dir = shared_files[r.handle.shared_idx].dir_cluster;
    var cur = try NameCursor.init(r.vol, dir, @intCast(r.handle.pos));
    while (try cur.next()) |found| {
        defer long_name.reset();
        r.handle.pos = found.idx + 1;
        if (found.entry.name[0] == '.') continue;
        return describe(r.vol.drv_idx, dir, &found, long_name.of(&found.entry.name), buf);
    }
    return null;
}

/// Writes what this session has written to the file, and its size, to the disk.
pub fn flushHandle(number: u32) (Error || PathError)!void {
    const h = try handleOf(number);
    const sf = &shared_files[h.shared_idx];
    const drv = h.drv;
    if (h.damaged) return error.IoError;
    if (sf.dirty_meta and (sf.last_writer_session == h.owner_session or sf.last_writer_session == 0 or sf.ref_count == 1)) {
        const vol = try ensureMounted(drv);
        try flushSharedFile(sf);
        try flushDevice(drv, vol.dev_idx);
    }
}

/// Another file, with an FCB, may have written what is flushed here, as with `fClose`.
pub fn closeHandle(number: u32) (Error || PathError)!void {
    _ = try handleOf(number);
    defer if (handleOf(number)) |h| releaseHandle(h) else |_| {};
    try flushHandle(number);
}

// --- Writing by path and handle ---

/// What the record calls answer.
fn writeResult(rc: u8) (Error || PathError)!void {
    return switch (rc) {
        0 => {},
        2 => error.DiskFull,
        8 => error.InUse,
        else => error.IoError,
    };
}

/// A handle, to change the file.
fn handleToWrite(number: u32) (Error || PathError)!struct { vol: *FatVolume, handle: *OpenHandle } {
    const r = try readyHandle(number, false);
    const vol = try ensureMountedMut(r.handle.drv);
    if (r.handle.acc & ACC_W == 0) return error.BadHandle;
    // Somebody has made the file or the disk read-only since.
    if (vol.read_only) return error.ReadOnlyDisk;
    if (!r.handle.writable) return error.NoAccess;
    prepareSessionMutate(vol.drv_idx, vol.dev_idx);
    return .{ .vol = vol, .handle = r.handle };
}

const MAX_FILE: u64 = std.math.maxInt(u32);

/// Writes zeros from the end of the file towards `to`, up to the end of a sector.
fn writeZeros(vol: *FatVolume, handle: *OpenHandle, to: u64) (Error || PathError)!void {
    const zeros: [512]u8 = @splat(0);
    const from: u64 = shared_files[handle.shared_idx].file_size;
    const n: usize = @intCast(@min(to - from, 512 - from % 512));
    try writeResult(try writeBytesAt(vol, handle, from, zeros[0..n]));
}

/// Writes from the position up to the end of a sector, and returns how much. If the file ends
/// before the position, a part of the gap is filled first: 0, and the caller goes on.
pub fn writeHandle(number: u32, data: []const u8) (Error || PathError)!usize {
    const w = try handleToWrite(number);
    if (data.len == 0) return 0;
    const pos = w.handle.pos;
    if (pos >= MAX_FILE) return error.TooBig;
    if (pos > shared_files[w.handle.shared_idx].file_size) {
        try writeZeros(w.vol, w.handle, pos);
        return 0;
    }
    const n: usize = @intCast(@min(data.len, 512 - pos % 512, MAX_FILE - pos));
    try writeResult(try writeBytesAt(w.vol, w.handle, pos, data[0..n]));
    w.handle.pos += n;
    return n;
}

/// False: the file grows, and isn't long enough yet. The caller goes on.
pub fn setHandleLength(number: u32, length: u64) (Error || PathError)!bool {
    const w = try handleToWrite(number);
    if (length > MAX_FILE) return error.TooBig;
    const size = shared_files[w.handle.shared_idx].file_size;
    if (length < size) {
        // Not 2 for a full disk, because it only gets shorter.
        try writeResult(try setLength(w.vol, w.handle, @intCast(length)));
    } else if (length > size) {
        try writeZeros(w.vol, w.handle, length);
    }
    return shared_files[w.handle.shared_idx].file_size == length;
}

/// The last name of a path, and the directory where it is or will be.
const Place = struct {
    dir: u32,
    /// In `component_units`.
    name: []const u16,
    found: ?Found,

    fn target(self: *const Place, vol: *const FatVolume) Target {
        const found = self.found.?;
        const is_dir = found.entry.attr & ATTR_DIRECTORY != 0;
        return .{ .found = found, .parent = self.dir, .dir = if (is_dir) normalizeDirCluster(vol, entryFirstCluster(vol, &found.entry)) else null };
    }
};

fn findPlace(vol: *const FatVolume, drv: u8, path: []const u8) (Error || PathError)!Place {
    const rest = std.mem.trimEnd(u8, path, "/");
    const start = if (std.mem.lastIndexOfScalar(u8, rest, '/')) |i| i + 1 else 0;
    const name = rest[start..];
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.BadName;
    const dir = (try findPath(vol, drv, rest[0..start])).dir orelse return error.NotDirectory;
    const units = names.trimmed(try names.fromPath(name, &component_units));
    return .{ .dir = dir, .name = units, .found = try findName(vol, dir, units) };
}

/// How a name is going to be on the disk.
const EntryName = struct {
    long: ?[]const u16,
    name11: [11]u8,
    flags: u8,
};

const LOWER_CASE: u8 = names.LOWER_NAME | names.LOWER_EXT;

/// Finds the short name. `own` is the entry that is renamed: its short name is free.
/// Null: all numbers are in use.
fn newEntryName(vol: *const FatVolume, dir_cluster: u32, name: []const u16, own: ?u32) Error!?EntryName {
    const new = names.newName(name);
    if (!new.numbered) {
        const taken = try findExactWithIdxInDir(vol, dir_cluster, &new.name11, true);
        if (taken == null or taken.?.idx == own) return .{ .long = if (new.long) name else null, .name11 = new.name11, .flags = new.flags };
        // Only where another system has given this short name to another long one.
    }
    const Used = std.bit_set.StaticBitSet(1024);
    var first: u32 = 1;
    while (first <= names.MAX_NUMBER) : (first += Used.bit_length) {
        var used: Used = .empty;
        var cur = (try DirCursor.initAt(vol, dir_cluster, 0)) orelse return null;
        while (try cur.next()) |item| {
            const ent = &item.entry;
            if (ent.name[0] == 0x00) break;
            if (ent.name[0] == 0xE5 or names.isLongEntry(ent.attr) or ent.attr & ATTR_VOLUME_ID != 0 or item.idx == own) continue;
            const n = names.numberOf(&new.name11, &ent.name) orelse continue;
            if (n >= first and n - first < Used.bit_length) used.set(n - first);
        }
        const free = used.complement().findFirstSet() orelse continue;
        const number = first + @as(u32, @intCast(free));
        if (number > names.MAX_NUMBER) return null;
        return .{ .long = name, .name11 = names.numberedName(&new.name11, number), .flags = 0 };
    }
    return null;
}

/// A directory has at most 65,536 entries.
const MAX_DIR_ENTRIES: u32 = 65_536;

/// Finds `need` free entries in a row, and makes the directory longer if there are none.
/// Returns the index of the first, or null if there is no room.
fn findFreeEntries(vol: *FatVolume, dir_cluster: u32, need: u32) Error!?u32 {
    var cur = (try DirCursor.initAt(vol, dir_cluster, 0)) orelse return null;
    var run: u32 = 0;
    var ended = false;
    while (try cur.next()) |item| {
        if (run == need) {
            // The entry that ended the directory gets used, so the next one has to end it.
            if (ended and item.entry.name[0] != 0) {
                const loc = (try getDirEntryMut(vol, dir_cluster, item.idx)) orelse return error.CorruptFat;
                loc.slot.data[loc.off] = 0;
                markDirty(loc.slot, .dir);
            }
            return item.idx - need;
        }
        if (item.entry.name[0] == 0x00) ended = true;
        run = if (ended or item.entry.name[0] == 0xE5) run + 1 else 0;
        if (run == need and !ended) return item.idx + 1 - need;
    }
    const start = cur.idx - run;
    if (run < need and cur.is_fixed_root) return null;
    const per_cluster = @as(u32, vol.sec_per_clus) * 16;
    while (run < need) : (run += per_cluster) {
        if (start + run + per_cluster > MAX_DIR_ENTRIES) return null;
        const new = (try allocCluster(vol, cur.cur_cluster)) orelse return null;
        try zeroCluster(vol, new);
        cur.cur_cluster = new;
    }
    return start;
}

/// Writes a long name and the entry `raw` from `first` on. Returns the index of `raw`.
fn putEntries(vol: *const FatVolume, dir_cluster: u32, first: u32, long: ?[]const u16, raw: *const [32]u8) Error!u32 {
    const count: u32 = if (long) |l| @intCast(names.entryCount(l)) else 0;
    const sum = names.shortChecksum(raw[0..11]);
    for (0..count + 1) |i| {
        const loc = (try getDirEntryMut(vol, dir_cluster, first + @as(u32, @intCast(i)))) orelse return error.CorruptFat;
        const to = loc.slot.data[loc.off..][0..32];
        if (i < count) names.longEntry(long.?, count - i, sum, to) else to.* = raw.*;
        markDirty(loc.slot, .dir);
    }
    return first + count;
}

/// Returns the index of the entry, or null if there is no room.
fn createNamed(vol: *FatVolume, dir_cluster: u32, new: *const EntryName, attr: u8, first_cluster: u32) Error!?u32 {
    const need: u32 = 1 + if (new.long) |l| @as(u32, @intCast(names.entryCount(l))) else 0;
    const first = (try findFreeEntries(vol, dir_cluster, need)) orelse return null;
    var raw: [32]u8 = undefined;
    writeDirEntryBytes(&raw, &new.name11, attr, first_cluster, 0, getDosDateTime(), vol.fat_type == .fat32);
    raw[12] = new.flags;
    return try putEntries(vol, dir_cluster, first, new.long, &raw);
}

/// How many entries before this one its long name can have: those of the present one and
/// free ones before them.
fn roomBefore(vol: *const FatVolume, dir_cluster: u32, idx: u32, name11: *const [11]u8) Error!u32 {
    const sum = names.shortChecksum(name11);
    var own = true;
    var n: u32 = 0;
    while (n < @min(idx, names.MAX_ENTRIES)) : (n += 1) {
        const loc = (try getDirEntryMut(vol, dir_cluster, idx - n - 1)) orelse break;
        const raw = loc.slot.data[loc.off..][0..32];
        if (raw[0] == 0xE5) {
            own = false;
        } else if (own and raw[11] == ATTR_LONG_NAME and raw[13] == sum and raw[0] != 0) {
            if (raw[0] & 0x40 != 0) own = false;
        } else break;
    }
    return n;
}

/// Gives a file or directory another name, also in another directory. False: no room.
fn renameEntry(vol: *FatVolume, src_dir: u32, src: *const Found, dst_dir: u32, new: *const EntryName) Error!bool {
    var raw: [32]u8 = std.mem.asBytes(&src.entry).*;
    raw[0..11].* = new.name11;
    raw[12] = raw[12] & ~LOWER_CASE | new.flags;
    const moved_dir: ?u32 = if (src.entry.attr & ATTR_DIRECTORY != 0) normalizeDirCluster(vol, entryFirstCluster(vol, &src.entry)) else null;
    const need: u32 = if (new.long) |l| @intCast(names.entryCount(l)) else 0;

    if (src_dir == dst_dir and try roomBefore(vol, src_dir, src.idx, &src.entry.name) >= need) {
        try clearPrecedingLfnEntries(vol, src_dir, src.idx, &src.entry.name);
        _ = try putEntries(vol, src_dir, src.idx - need, new.long, &raw);
    } else {
        const first = (try findFreeEntries(vol, dst_dir, need + 1)) orelse return false;
        const idx = try putEntries(vol, dst_dir, first, new.long, &raw);
        // The new entry is on the disk before the old one goes: if the machine stops in
        // between, the file has two names instead of none.
        try flushDevice(vol.drv_idx, vol.dev_idx);
        try removeEntry(vol, src_dir, src.idx, &src.entry.name);
        for (&shared_files) |*sf| {
            if (sf.ref_count > 0 and sf.drv == vol.drv_idx and sf.dir_cluster == src_dir and sf.dir_idx == src.idx) {
                sf.dir_cluster = dst_dir;
                sf.dir_idx = idx;
            }
        }
        if (moved_dir) |dir| if (src_dir != dst_dir) try setParent(vol, dir, dst_dir);
    }
    if (moved_dir) |dir| try resetMovedCwdAllSessions(vol, vol.drv_idx, dir);
    try flushDevice(vol.drv_idx, vol.dev_idx);
    return true;
}

/// The drive, to change names on it.
fn volumeToChange(drv: u8, current_user: u8) (Error || PathError)!*FatVolume {
    if (isDriveLockedByOther(drv)) return error.InUse;
    const vol = try ensureMountedMut(drv);
    if (vol.read_only) return error.ReadOnlyDisk;
    if (current_user != 0) return error.NoAccess;
    prepareSessionMutate(drv, vol.dev_idx);
    try flushAllOpenFilesOnDrive(drv);
    return vol;
}

pub fn deletePath(drv: u8, current_user: u8, path: []const u8) (Error || PathError)!void {
    const vol = try volumeToChange(drv, current_user);
    const target = try findPath(vol, drv, path);
    if (target.dir != null) return error.IsDirectory;
    const found = &target.found.?;
    if (found.entry.attr & ATTR_READ_ONLY != 0) return error.NoAccess;
    if (isOpenByOtherSession(drv, target.parent, found.idx) or isOpenByPath(drv, target.parent, found.idx)) return error.InUse;
    try removeFile(vol, target.parent, found.idx, &found.entry);
}

pub fn renamePath(drv: u8, current_user: u8, old: []const u8, new: []const u8) (Error || PathError)!void {
    const vol = try volumeToChange(drv, current_user);
    const source = try findPath(vol, drv, old);
    const found = source.found orelse return error.BadName;
    if (source.dir) |dir| {
        if (isDirOpenByOtherSession(drv, dir)) return error.InUse;
    } else if (isOpenByOtherSession(drv, source.parent, found.idx)) return error.InUse;

    const place = try findPlace(vol, drv, new);
    const same_dir = place.dir == source.parent;
    if (place.found) |there| {
        if (!same_dir or there.idx != found.idx) return error.Exists;
    }
    if (source.dir) |dir| {
        if (try isClusterInAncestry(vol, dir, place.dir)) return error.BadName;
    } else if (new[new.len - 1] == '/') return error.NotDirectory;
    const name = (try newEntryName(vol, place.dir, place.name, if (same_dir) found.idx else null)) orelse return error.DiskFull;
    if (!try renameEntry(vol, source.parent, &found, place.dir, &name)) return error.DiskFull;
}

pub fn makeDirectory(drv: u8, current_user: u8, path: []const u8) (Error || PathError)!void {
    const vol = try volumeToChange(drv, current_user);
    const place = try findPlace(vol, drv, path);
    if (place.found != null) return error.Exists;
    const name = (try newEntryName(vol, place.dir, place.name, null)) orelse return error.DiskFull;
    const cluster = (try newDirectoryCluster(vol, place.dir)) orelse return error.DiskFull;
    if (try createNamed(vol, place.dir, &name, ATTR_DIRECTORY, cluster) == null) {
        try freeClusterChain(vol, cluster);
        return error.DiskFull;
    }
    try flushDevice(drv, vol.dev_idx);
}

pub fn deleteDirectory(drv: u8, current_user: u8, path: []const u8) (Error || PathError)!void {
    const vol = try volumeToChange(drv, current_user);
    const target = try findPath(vol, drv, path);
    if (target.dir == null) return error.NotDirectory;
    const found = &(target.found orelse return error.BadName);
    if (found.entry.attr & ATTR_READ_ONLY != 0) return error.NoAccess;
    return switch (try removeDirectory(vol, target.parent, found.idx, &found.entry)) {
        .removed => {},
        .in_use => error.InUse,
        .not_empty => error.NotEmpty,
    };
}

pub const Change = paths.Change;

pub fn changePath(drv: u8, current_user: u8, path: []const u8, change: Change) (Error || PathError)!void {
    const vol = try volumeToChange(drv, current_user);
    const target = try findPath(vol, drv, path);
    const found = target.found orelse return error.BadName;
    if (isOpenByOtherSession(drv, target.parent, found.idx)) return error.InUse;
    const loc = (try getDirEntryMut(vol, target.parent, found.idx)) orelse return error.CorruptFat;
    const raw = loc.slot.data[loc.off..][0..32];
    if (change.attr) |attr| {
        raw[11] = raw[11] & ATTR_DIRECTORY | attr;
        updateOpenFilesAttr(drv, target.parent, found.idx, raw[11]);
    }
    if (change.created) |c| {
        raw[13] = 0; // tenths of a second
        std.mem.writeInt(u16, raw[14..16], c.time, .little);
        std.mem.writeInt(u16, raw[16..18], c.date, .little);
    }
    if (change.accessed) |date| std.mem.writeInt(u16, raw[18..20], date, .little);
    if (change.written) |w| {
        std.mem.writeInt(u16, raw[22..24], w.time, .little);
        std.mem.writeInt(u16, raw[24..26], w.date, .little);
    }
    markDirty(loc.slot, .dir);
    try flushDevice(drv, vol.dev_idx);
}

// --- Long names when an old program saves ---
//
// An editor with FCBs writes a new file, renames the old one to .BAK or deletes it, and gives
// the new file its name: the short one. As on Windows, a name that comes back in the same
// directory within 15 seconds gets its long name back.

const OldName = struct {
    used: bool = false,
    drv: u8 = 0,
    dir_cluster: u32 = 0,
    name11: [11]u8 = @splat(0),
    at: u64 = 0,
    len: u8 = 0,
    units: [names.MAX_NAME]u16 = undefined,

    fn isOf(self: *const OldName, drv: u8, dir_cluster: u32, name11: *const [11]u8) bool {
        return self.used and self.drv == drv and self.dir_cluster == dir_cluster and std.mem.eql(u8, &self.name11, name11);
    }
};

const OLD_NAME_SECONDS = 15;
var old_names: [4]OldName = @splat(.{});

/// An old program deletes or renames the entry.
fn rememberName(vol: *const FatVolume, dir_cluster: u32, idx: u32, ent: *const DirEntry) Error!void {
    var buf: [12]u16 = undefined;
    const name = (try longNameOf(vol, dir_cluster, idx, &ent.name)) orelse
        if (ent.nt_res & LOWER_CASE != 0) names.shortName(&ent.name, ent.nt_res, &buf) else return;
    const now = if (uptime_fn) |f| f() else return;
    var slot = &old_names[0];
    for (&old_names) |*o| {
        if (o.isOf(vol.drv_idx, dir_cluster, &ent.name)) {
            slot = o;
            break;
        }
        if (slot.used and (!o.used or o.at < slot.at)) slot = o;
    }
    slot.* = .{ .used = true, .drv = vol.drv_idx, .dir_cluster = dir_cluster, .name11 = ent.name, .at = now, .len = @intCast(name.len) };
    @memcpy(slot.units[0..name.len], name);
}

/// An old program makes a file with this short name, or renames one to it. Returns the name
/// that it had until now, unless that has been given to another file.
fn recallName(vol: *const FatVolume, dir_cluster: u32, name11: *const [11]u8) Error!?EntryName {
    for (&old_names) |*o| {
        if (!o.isOf(vol.drv_idx, dir_cluster, name11)) continue;
        const now = if (uptime_fn) |f| f() else return null;
        o.used = false;
        const name = o.units[0..o.len];
        if (now - o.at > OLD_NAME_SECONDS or try findName(vol, dir_cluster, name) != null) return null;
        const new = names.newName(name);
        return .{ .long = if (new.long) name else null, .name11 = name11.*, .flags = new.flags };
    }
    return null;
}

pub fn fcbCall(
    drv: u8,
    current_user: u8,
    compat: u8,
    fn_num: u8,
    regs: *netreq.Regs,
    fcb: *[36]u8,
    dma_in: ?*const [128]u8,
    dma_out: ?*[128]u8,
) Error!void {
    regs.al = switch (fn_num) {
        15 => try fOpen(drv, current_user, compat, fcb),
        16 => try fClose(drv, fcb),
        17 => blk: {
            const out = dma_out orelse return error.InvalidArgument;
            break :blk try fSearchAt(drv, current_user, fcb, out, true);
        },
        18 => blk: {
            const out = dma_out orelse return error.InvalidArgument;
            break :blk try fSearchAt(drv, current_user, fcb, out, false);
        },
        19 => try fDelete(drv, current_user, fcb),
        20 => blk: {
            const out = dma_out orelse return error.InvalidArgument;
            break :blk try fReadSeq(drv, fcb, out);
        },
        21 => blk: {
            const in_buf = dma_in orelse return error.InvalidArgument;
            break :blk try fWriteSeq(drv, fcb, in_buf);
        },
        22 => try fMake(drv, current_user, compat, fcb),
        23 => try fRename(drv, current_user, fcb),
        30 => try fAttrib(drv, current_user, fcb),
        33 => blk: {
            const out = dma_out orelse return error.InvalidArgument;
            break :blk try fReadRand(drv, fcb, out);
        },
        34, 40 => blk: {
            const in_buf = dma_in orelse return error.InvalidArgument;
            break :blk try fWriteRand(drv, fcb, in_buf);
        },
        35 => try fSize(drv, current_user, compat, fcb),
        36 => fRandRec(fcb),
        42 => fLock(drv, compat, fcb, regs.ch, false),
        43 => fLock(drv, compat, fcb, regs.ch, true),
        else => 0xFF,
    };
}

// ============================================================================
// Host Unit Tests
// ============================================================================

const WriteLog = struct {
    lbas: [128]u64 = @splat(0),
    len: usize = 0,

    fn reset(self: *WriteLog) void {
        self.len = 0;
    }

    fn record(self: *WriteLog, lba: u64) void {
        if (self.len < self.lbas.len) {
            self.lbas[self.len] = lba;
            self.len += 1;
        }
    }

    fn firstIndexOf(self: *const WriteLog, lba: u64) ?usize {
        for (self.lbas[0..self.len], 0..) |x, i| {
            if (x == lba) return i;
        }
        return null;
    }

    fn lastIndexOf(self: *const WriteLog, lba: u64) ?usize {
        var i = self.len;
        while (i > 0) {
            i -= 1;
            if (self.lbas[i] == lba) return i;
        }
        return null;
    }
};

const TestDisk = struct {
    data: []u8,
    sector_size: u32 = 512,
    read_only: bool = false,
    read_calls: usize = 0,
    write_calls: usize = 0,
    flush_calls: usize = 0,
    write_log: ?*WriteLog = null,
};

var test_disks: [blkdev.MAX_DEVICES]?*TestDisk = @splat(null);

fn mockReadSectors(dev_idx: usize, lba: u64, count: usize, buf: []u8) blkdev.Error!void {
    if (dev_idx >= test_disks.len) return error.InvalidDevice;
    const disk = test_disks[dev_idx] orelse return error.InvalidDevice;
    const sec_sz: usize = @intCast(disk.sector_size);
    const total_secs = disk.data.len / sec_sz;
    if (lba + count > total_secs) return error.OutOfBounds;
    if (buf.len != count * sec_sz) return error.InvalidBufferSize;
    disk.read_calls += 1;
    const off: usize = @intCast(lba * sec_sz);
    @memcpy(buf, disk.data[off .. off + buf.len]);
}

fn mockWriteSectors(dev_idx: usize, lba: u64, count: usize, buf: []const u8) blkdev.Error!void {
    if (dev_idx >= test_disks.len) return error.InvalidDevice;
    const disk = test_disks[dev_idx] orelse return error.InvalidDevice;
    if (disk.read_only) return error.ReadOnly;
    const sec_sz: usize = @intCast(disk.sector_size);
    const total_secs = disk.data.len / sec_sz;
    if (lba + count > total_secs) return error.OutOfBounds;
    if (buf.len != count * sec_sz) return error.InvalidBufferSize;
    disk.write_calls += 1;
    if (disk.write_log) |log| log.record(lba);
    const off: usize = @intCast(lba * sec_sz);
    @memcpy(disk.data[off .. off + buf.len], buf);
}

fn mockFlush(dev_idx: usize) blkdev.Error!void {
    if (dev_idx >= test_disks.len) return error.InvalidDevice;
    const disk = test_disks[dev_idx] orelse return error.InvalidDevice;
    disk.flush_calls += 1;
}

fn mockSectorCount(dev_idx: usize) u64 {
    if (dev_idx >= test_disks.len) return 0;
    const disk = test_disks[dev_idx] orelse return 0;
    return disk.data.len / disk.sector_size;
}

fn mockSectorSize(dev_idx: usize) u32 {
    if (dev_idx >= test_disks.len) return 0;
    const disk = test_disks[dev_idx] orelse return 0;
    return disk.sector_size;
}

fn mockIsReadOnly(dev_idx: usize) bool {
    if (dev_idx >= test_disks.len) return true;
    const disk = test_disks[dev_idx] orelse return true;
    return disk.read_only;
}

const test_block_ops: BlockOps = .{
    .readSectors = mockReadSectors,
    .writeSectors = mockWriteSectors,
    .flush = mockFlush,
    .sectorCount = mockSectorCount,
    .sectorSize = mockSectorSize,
    .isReadOnly = mockIsReadOnly,
};

fn writeBpb(
    sec: *[512]u8,
    spc: u8,
    rsvd: u16,
    num_fats: u8,
    root_ent_cnt: u16,
    tot_16: u16,
    fat_sz_16: u16,
    tot_32: u32,
    fat_sz_32: u32,
    root_clus: u32,
) void {
    @memset(sec, 0);
    sec[0] = 0xEB;
    sec[1] = 0x58;
    sec[2] = 0x90;
    @memcpy(sec[3..11], "TDOSFAT ");
    std.mem.writeInt(u16, sec[11..13], 512, .little);
    sec[13] = spc;
    std.mem.writeInt(u16, sec[14..16], rsvd, .little);
    sec[16] = num_fats;
    std.mem.writeInt(u16, sec[17..19], root_ent_cnt, .little);
    std.mem.writeInt(u16, sec[19..21], tot_16, .little);
    sec[21] = 0xF8;
    std.mem.writeInt(u16, sec[22..24], fat_sz_16, .little);
    std.mem.writeInt(u32, sec[32..36], tot_32, .little);
    if (fat_sz_16 == 0) {
        std.mem.writeInt(u32, sec[36..40], fat_sz_32, .little);
        std.mem.writeInt(u32, sec[44..48], root_clus, .little);
        std.mem.writeInt(u16, sec[48..50], 1, .little); // FSInfo at sector 1
    }
    sec[510] = 0x55;
    sec[511] = 0xAA;
}

fn setFat12(img: []u8, fat_lba: u64, clus: u32, val: u16) void {
    const off: usize = @intCast(fat_lba * 512 + clus + (clus >> 1));
    const v = val & 0x0FFF;
    if ((clus & 1) != 0) {
        img[off] = (img[off] & 0x0F) | @as(u8, @truncate((v << 4) & 0xF0));
        img[off + 1] = @truncate(v >> 4);
    } else {
        img[off] = @truncate(v & 0xFF);
        img[off + 1] = (img[off + 1] & 0xF0) | @as(u8, @truncate((v >> 8) & 0x0F));
    }
}

fn setFat16(img: []u8, fat_lba: u64, clus: u32, val: u16) void {
    const off: usize = @intCast(fat_lba * 512 + clus * 2);
    std.mem.writeInt(u16, img[off..][0..2], val, .little);
}

fn setFat32(img: []u8, fat_lba: u64, clus: u32, val: u32) void {
    const off: usize = @intCast(fat_lba * 512 + clus * 4);
    std.mem.writeInt(u32, img[off..][0..4], val & 0x0FFFFFFF, .little);
}

fn writeDirEnt(
    dst: []u8,
    name11: *const [11]u8,
    attr: u8,
    clus: u32,
    size: u32,
    time: u16,
    date: u16,
) void {
    @memset(dst[0..32], 0);
    @memcpy(dst[0..11], name11);
    dst[11] = attr;
    std.mem.writeInt(u16, dst[20..22], @truncate(clus >> 16), .little);
    std.mem.writeInt(u16, dst[22..24], time, .little);
    std.mem.writeInt(u16, dst[24..26], date, .little);
    std.mem.writeInt(u16, dst[26..28], @truncate(clus), .little);
    std.mem.writeInt(u32, dst[28..32], size, .little);
}

fn makeFcb(drv_1based: u8, name11: *const [11]u8) [36]u8 {
    var fcb: [36]u8 = @splat(0);
    fcb[0] = drv_1based;
    @memcpy(fcb[1..12], name11);
    return fcb;
}

test "FAT12 boundary-spanning cluster chain, sequential/random reads, and 0x1A padding" {
    const alloc = std.testing.allocator;
    // 2880 sectors (1.44 MB), spc=1, rsvd=1, nfats=2, fat_sz=9, root_ents=224 -> 2847 clusters (FAT12).
    const img = try alloc.alloc(u8, 2880 * 512);
    defer alloc.free(img);
    @memset(img, 0);

    writeBpb(img[0..512], 1, 1, 2, 224, 2880, 9, 0, 0, 0);
    // Cluster 341 spans byte offset 341 + 170 = 511..512 (across FAT sector 0 & 1!)
    // Cluster 342 starts at byte 513.
    const fat_lba: u64 = 1;
    setFat12(img, fat_lba, 0, 0xFF0);
    setFat12(img, fat_lba, 1, 0xFFF);
    setFat12(img, fat_lba, 340, 341);
    setFat12(img, fat_lba, 341, 342);
    setFat12(img, fat_lba, 342, 0xFFF); // EOC

    const data_start: usize = 1 + 2 * 9 + 14; // 33
    // Write 1100 bytes across clusters 340, 341, 342 (each cluster = 512 bytes).
    var payload: [1100]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @truncate((i *% 37) ^ 0x5A);
    @memcpy(img[(data_start + 340 - 2) * 512 ..][0..512], payload[0..512]);
    @memcpy(img[(data_start + 341 - 2) * 512 ..][0..512], payload[512..1024]);
    @memcpy(img[(data_start + 342 - 2) * 512 ..][0..76], payload[1024..1100]);

    const root_off: usize = (1 + 2 * 9) * 512;
    writeDirEnt(img[root_off..][0..32], "CROSS   BIN", ATTR_ARCHIVE, 340, 1100, 0x5020, 0x599E);

    var disk: TestDisk = .{ .data = img };
    test_disks = @splat(null);
    test_disks[0] = &disk;
    reset();
    setBlockOps(test_block_ops);
    configureDrive(0, 0, 0);

    var fcb = makeFcb(1, "CROSS   BIN");
    try std.testing.expectEqual(@as(u8, 0), try openLen(0, 0, 0x80, &fcb));
    try std.testing.expectEqual(@as(u32, 1100), std.mem.readInt(u32, fcb[32..36], .little));
    fcb[32] = 0;

    var got: [1152]u8 = undefined;
    var dma: [128]u8 = undefined;
    for (0..9) |r| {
        try std.testing.expectEqual(@as(u8, 0), try fReadSeq(0, &fcb, &dma));
        @memcpy(got[r * 128 ..][0..128], &dma);
    }
    // 10th record hits EOF
    try std.testing.expectEqual(@as(u8, 1), try fReadSeq(0, &fcb, &dma));
    try std.testing.expectEqualSlices(u8, &payload, got[0..1100]);
    // Trailing 52 bytes of 9th record (1100..1152) must be 0x1A padded
    for (got[1100..1152]) |b| try std.testing.expectEqual(@as(u8, 0x1A), b);

    // Random read backward to record 0 (exercises rewind of cached cluster cursor)
    fcb[33] = 0;
    fcb[34] = 0;
    fcb[35] = 0;
    try std.testing.expectEqual(@as(u8, 0), try fReadRand(0, &fcb, &dma));
    try std.testing.expectEqualSlices(u8, payload[0..128], &dma);
    try std.testing.expectEqual(@as(u8, 0), try fClose(0, &fcb));
}

test "FAT16 subdirectories, Global (+s) enforcement, DOFIND, DOATTR, and R/O refusal" {
    const alloc = std.testing.allocator;
    // 10000 sectors, spc=2, rsvd=1, nfats=2, root_ents=512, fat_sz=20 -> 4963 clusters (FAT16).
    const img = try alloc.alloc(u8, 10000 * 512);
    defer alloc.free(img);
    @memset(img, 0);

    writeBpb(img[0..512], 2, 1, 2, 512, 10000, 20, 0, 0, 0);
    const fat_lba: u64 = 1;
    setFat16(img, fat_lba, 0, 0xFFF8);
    setFat16(img, fat_lba, 1, 0xFFFF);
    setFat16(img, fat_lba, 2, 0xFFFF); // SUB dir cluster
    setFat16(img, fat_lba, 3, 0xFFFF); // SUB/DEEP dir cluster
    setFat16(img, fat_lba, 4, 0xFFFF); // PUBLIC.TXT (+s)
    setFat16(img, fat_lba, 5, 0xFFFF); // SECRET.TXT (normal)
    setFat16(img, fat_lba, 6, 0xFFFF); // SUB/DEEP/NESTED.TXT

    const root_off: usize = (1 + 2 * 20) * 512; // sector 41
    const data_start: usize = 41 + 32; // sector 73

    // Root entries: LFN entry (should be skipped), PUBLIC.TXT (+s), SECRET.TXT, SUB (<DIR>)
    writeDirEnt(img[root_off + 0 ..][0..32], "LFNENTRY   ", ATTR_LONG_NAME, 0, 0, 0, 0);
    writeDirEnt(img[root_off + 32 ..][0..32], "PUBLIC  TXT", ATTR_SYSTEM | ATTR_ARCHIVE, 4, 11, 0x5020, 0x599E);
    writeDirEnt(img[root_off + 64 ..][0..32], "SECRET  TXT", ATTR_ARCHIVE, 5, 11, 0x5020, 0x599E);
    writeDirEnt(img[root_off + 96 ..][0..32], "SUB        ", ATTR_DIRECTORY, 2, 0, 0x5020, 0x599E);

    // SUB (cluster 2)
    const sub_off = (data_start + (2 - 2) * 2) * 512;
    writeDirEnt(img[sub_off + 0 ..][0..32], ".          ", ATTR_DIRECTORY, 2, 0, 0, 0);
    writeDirEnt(img[sub_off + 32 ..][0..32], "..         ", ATTR_DIRECTORY, 0, 0, 0, 0);
    writeDirEnt(img[sub_off + 64 ..][0..32], "DEEP       ", ATTR_DIRECTORY, 3, 0, 0x5020, 0x599E);

    // SUB/DEEP (cluster 3)
    const deep_off = (data_start + (3 - 2) * 2) * 512;
    writeDirEnt(img[deep_off + 0 ..][0..32], ".          ", ATTR_DIRECTORY, 3, 0, 0, 0);
    writeDirEnt(img[deep_off + 32 ..][0..32], "..         ", ATTR_DIRECTORY, 2, 0, 0, 0);
    writeDirEnt(img[deep_off + 64 ..][0..32], "NESTED  TXT", ATTR_ARCHIVE | ATTR_READ_ONLY, 6, 7, 0x5020, 0x599E);

    @memcpy(img[(data_start + (4 - 2) * 2) * 512 ..][0..11], "GLOBAL_FILE");
    @memcpy(img[(data_start + (5 - 2) * 2) * 512 ..][0..11], "USER0_ONLY!");
    @memcpy(img[(data_start + (6 - 2) * 2) * 512 ..][0..7], "NEST_OK");

    var disk: TestDisk = .{ .data = img, .read_only = true };
    test_disks = @splat(null);
    test_disks[0] = &disk;
    reset();
    setBlockOps(test_block_ops);
    configureDrive(1, 0, 0); // B:

    // driveStatus reports ready + read-only
    const st = driveStatus(1);
    try std.testing.expectEqual(@as(u8, 0), st.al);
    try std.testing.expectEqual(@as(u8, 1), st.bl);
    try std.testing.expectEqual(@as(u8, 1), st.bh);

    // Strict Global rule under user 3 vs user 0
    var pub_fcb = makeFcb(2, "PUBLIC  TXT");
    var sec_fcb = makeFcb(2, "SECRET  TXT");
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &pub_fcb));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &pub_fcb));
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &sec_fcb));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &sec_fcb));

    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 3, 0x80, &pub_fcb));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &pub_fcb));
    try std.testing.expectEqual(@as(u8, 0xFF), try fOpen(1, 3, 0x80, &sec_fcb));
    try std.testing.expectEqual(@as(u8, 0xFF), try openLen(1, 3, 0x80, &sec_fcb));
    try std.testing.expectEqual(@as(u8, 0xFF), try fSize(1, 3, 0x80, &sec_fcb));

    // FATDIR BL=2 TEST/SPACE
    var sp_buf: [128]u8 = @splat(0);
    try std.testing.expectEqual(@as(u8, 0), try fatdirTest(1, 1, &sp_buf));
    const free_kb = std.mem.readInt(u32, sp_buf[0..4], .little);
    const total_kb = std.mem.readInt(u32, sp_buf[4..8], .little);
    try std.testing.expectEqual(@as(u32, 4963), total_kb);
    try std.testing.expectEqual(@as(u32, 4963 - 5), free_kb);

    // FATDIR BL=5 DOFIND: sattr=0x00 skips SYSTEM & DIR, sattr=0x10 shows DIR, sattr=0x04 shows SYSTEM
    var find_rec: [128]u8 = @splat(0);
    find_rec[2] = 0x00;
    @memset(find_rec[3..14], '?');
    std.mem.writeInt(u16, find_rec[22..24], 0xFFFF, .little);
    try std.testing.expectEqual(@as(u8, 0), try fatdirFind(1, &find_rec));
    try std.testing.expectEqualSlices(u8, "SECRET  TXT", find_rec[2..13]);
    try std.testing.expectEqual(@as(u8, 0xFF), try fatdirFind(1, &find_rec));

    // FATDIR CHDIR & GETCWD
    var cwd_buf: [124]u8 = undefined;
    try std.testing.expectEqual(@as(u8, 0), try chdir(1, "SUB/DEEP"));
    const cwd_info = try getcwdInfo(1, &cwd_buf);
    try std.testing.expect(cwd_info.is_fat);
    try std.testing.expectEqualStrings("\\SUB\\DEEP", std.mem.sliceTo(&cwd_buf, 0));

    // DOATTR get & set refusal
    var attr_rec: [128]u8 = @splat(0);
    @memcpy(attr_rec[0..11], "NESTED  TXT");
    try std.testing.expectEqual(@as(u8, 0), try fatdirAttr(1, 0, &attr_rec));
    try std.testing.expectEqual(@as(u8, ATTR_ARCHIVE | ATTR_READ_ONLY), attr_rec[13]);
    try std.testing.expectEqual(@as(u32, 7), std.mem.readInt(u32, attr_rec[18..22], .little));
    try std.testing.expectEqual(@as(u8, 5), try fatdirAttr(1, 1, &attr_rec));
    try std.testing.expectEqual(@as(u8, 5), try fatdirMkdir(1, "NEWDIR"));
    try std.testing.expectEqual(@as(u8, 5), try fatdirRmdir(1, "DEEP"));
    try std.testing.expectEqual(@as(u8, 5), try fatdirRename(1, "A", "B"));

    // Read NESTED.TXT & test closeAllOpenFiles
    var nest_fcb = makeFcb(2, "NESTED  TXT");
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &nest_fcb));
    try std.testing.expectEqual(@as(usize, 1), openFileCount());
    var dma: [128]u8 = undefined;
    try std.testing.expectEqual(@as(u8, 0), try fReadSeq(1, &nest_fcb, &dma));
    try std.testing.expectEqualStrings("NEST_OK", dma[0..7]);
    try std.testing.expectEqual(@as(u8, 0x1A), dma[7]);

    // Write FCB ops refused cleanly
    var regs: netreq.Regs = .{};
    for ([_]u8{ 19, 22, 23, 30 }) |wfn| {
        try fcbCall(1, 0, 0x80, wfn, &regs, &nest_fcb, null, null);
        try std.testing.expectEqual(@as(u8, 0xFF), regs.al);
    }
    for ([_]u8{ 21, 34, 40 }) |wfn| {
        try fcbCall(1, 0, 0x80, wfn, &regs, &nest_fcb, &dma, null);
        try std.testing.expectEqual(@as(u8, 0x02), regs.al);
    }

    closeAllOpenFiles();
    try std.testing.expectEqual(@as(usize, 0), openFileCount());
    try std.testing.expectEqual(@as(u8, 0xFF), try fReadSeq(1, &nest_fcb, &dma));

    // CD .. and CD /
    try std.testing.expectEqual(@as(u8, 0), try chdir(1, ".."));
    _ = try getcwdInfo(1, &cwd_buf);
    try std.testing.expectEqualStrings("\\SUB", std.mem.sliceTo(&cwd_buf, 0));
    try std.testing.expectEqual(@as(u8, 0), try chdir(1, "/"));
    _ = try getcwdInfo(1, &cwd_buf);
    try std.testing.expectEqualStrings("\\", std.mem.sliceTo(&cwd_buf, 0));
}

test "MBR-partitioned FAT32 mount, FSInfo, cyclic FAT guard, and corrupt BPB rejection" {
    const alloc = std.testing.allocator;
    // 66000 sectors (part at LBA 2048, 65600 sectors FAT32: ~65540 clusters).
    const part_lba: usize = 2048;
    const part_secs: usize = 66000;
    const img = try alloc.alloc(u8, (part_lba + part_secs) * 512);
    defer alloc.free(img);
    @memset(img, 0);

    // MBR at LBA 0
    img[446 + 4] = 0x0C; // FAT32 LBA
    std.mem.writeInt(u32, img[446 + 8 ..][0..4], part_lba, .little);
    std.mem.writeInt(u32, img[446 + 12 ..][0..4], part_secs, .little);
    img[510] = 0x55;
    img[511] = 0xAA;

    // FAT32 BPB at part_lba: rsvd=32, nfats=2, fat_sz_32=512 -> data_off=1056 -> 64544...
    // To get >= 65525 clusters with spc=1: need part_secs >= 65525 + 1056 = 66581!
    // Wait: let's adjust fat_sz_32=512? No, 65525 * 4 / 512 = 512, so use rsvd=8, nfats=1, fat_sz_32=515:
    // data_off = 523 -> 66000 - 523 = 65477 (< 65525!). So let's re-check or use a smaller fat_sz?
    // Wait: 65530 * 4 / 512 = 512! With rsvd=4, nfats=1, fat_sz_32=512 -> data_off=516 -> 66000 - 516 = 65484!
    // Easy: increase total_secs_32? We can't exceed img size, so allocate 67000 sectors!
    const img32 = try alloc.alloc(u8, (part_lba + 67000) * 512);
    defer alloc.free(img32);
    @memset(img32, 0);
    img32[446 + 4] = 0x0C;
    std.mem.writeInt(u32, img32[446 + 8 ..][0..4], part_lba, .little);
    std.mem.writeInt(u32, img32[446 + 12 ..][0..4], 67000, .little);
    img32[510] = 0x55;
    img32[511] = 0xAA;

    const pboot = img32[part_lba * 512 ..][0..512];
    writeBpb(pboot, 1, 32, 2, 0, 0, 0, 67000, 520, 2);
    // FSInfo at part_lba + 1
    const fsi = img32[(part_lba + 1) * 512 ..][0..512];
    std.mem.writeInt(u32, fsi[0..4], 0x41615252, .little);
    std.mem.writeInt(u32, fsi[484..488], 0x61417272, .little);
    std.mem.writeInt(u32, fsi[488..492], 65900, .little);
    std.mem.writeInt(u32, fsi[508..512], 0xAA550000, .little);

    const fat_lba: u64 = part_lba + 32;
    const data_lba: usize = part_lba + 32 + 2 * 520; // 2048 + 1072 = 3120
    setFat32(img32, fat_lba, 0, 0x0FFFFFF8);
    setFat32(img32, fat_lba, 1, 0x0FFFFFFF);
    setFat32(img32, fat_lba, 2, 0x0FFFFFFF); // root dir
    setFat32(img32, fat_lba, 3, 4); // cyclic chain: 3 -> 4 -> 3!
    setFat32(img32, fat_lba, 4, 3);
    setFat32(img32, fat_lba, 5, 0x0FFFFFFF); // normal file

    const root_off = (data_lba + (2 - 2)) * 512;
    writeDirEnt(img32[root_off + 0 ..][0..32], "LOOP    BIN", ATTR_ARCHIVE, 3, 2048, 0, 0);
    writeDirEnt(img32[root_off + 32 ..][0..32], "OK      TXT", ATTR_ARCHIVE, 5, 4, 0, 0);
    @memcpy(img32[(data_lba + (5 - 2)) * 512 ..][0..4], "GOOD");

    var disk: TestDisk = .{ .data = img32 };
    test_disks = @splat(null);
    test_disks[0] = &disk;
    reset();
    setBlockOps(test_block_ops);
    configureDrive(2, 0, 0); // auto
    configureDrive(3, 0, 1); // explicit partition 1
    configureDrive(4, 0, 2); // empty partition 2

    var sp_buf: [128]u8 = undefined;
    try std.testing.expectEqual(@as(u8, 0), try fatdirTest(2, 1, &sp_buf));
    try std.testing.expectEqual(@as(u32, 65900 / 2), std.mem.readInt(u32, sp_buf[0..4], .little));
    try std.testing.expectEqual(@as(u8, 0), try fatdirTest(3, 1, &sp_buf));
    try std.testing.expectError(error.NotReady, ensureMounted(4));

    // The drives with the volume of a boot sector (`SYSDSK`).
    var other = pboot.*;
    const id = volumeId(&other).?;
    try std.testing.expectEqual(@as(u32, 67000), id.sectors);
    try std.testing.expect(hasVolume(2, id) and hasVolume(3, id) and !hasVolume(4, id));
    other[67] ^= 1; // another serial number
    try std.testing.expect(!hasVolume(3, volumeId(&other).?));
    other[510] = 0;
    try std.testing.expectEqual(null, volumeId(&other));

    // Cyclic FAT chain is bounded and returns error.CorruptFat without hanging
    var loop_fcb = makeFcb(4, "LOOP    BIN");
    try std.testing.expectEqual(@as(u8, 0), try fOpen(3, 0, 0x80, &loop_fcb));
    var dma: [128]u8 = undefined;
    // Record 0 (cluster 3) works, record 8 (cluster 5 -> wait: step 2 wraps to 3, eventually step limit or loop?):
    // Wait: cluster 3 -> 4 -> 3 -> 4... step limit stops at cluster_count, OR wait:
    // Seeking to record 65928 * 4? No, file_size=2048 only has 16 records (clusters 0..3).
    // Let's test cyclic chain of size > cluster_count! Update LOOP.BIN size in img32?
    // Even simpler: test nextCluster loop guard directly or with large file_size:
    std.mem.writeInt(u32, img32[root_off + 28 ..][0..4], 67000 * 512, .little);
    unmountAll();
    try std.testing.expectEqual(@as(u8, 0), try fOpen(3, 0, 0x80, &loop_fcb));
    std.mem.writeInt(u24, loop_fcb[33..36], 66000 * 4, .little);
    try std.testing.expectError(error.CorruptFat, fReadRand(3, &loop_fcb, &dma));

    // Sector size != 512 rejected cleanly
    disk.sector_size = 4096;
    unmountAll();
    try std.testing.expectError(error.NotReady, ensureMounted(2));

    // Corrupt BPB (bad bytes_per_sec) rejected cleanly
    disk.sector_size = 512;
    std.mem.writeInt(u16, pboot[11..13], 1024, .little);
    unmountAll();
    try std.testing.expectError(error.NotReady, ensureMounted(2));
}

// Sparse synthetic FAT32 disk for testing files > 64 MiB (up to 128 MiB) without
// allocating 128 MiB of host RAM. Uses 32 KiB clusters (spc=64), 70000 clusters.
const SparseBigDisk = struct {
    const SPC: u8 = 64;
    const RSVD: u16 = 32;
    const FAT_SECS: u32 = 550; // 550 * 128 = 70400 FAT32 entries
    const CLUSTERS: u32 = 70000;
    const DATA_LBA: u64 = RSVD + 2 * FAT_SECS; // 1132
    const TOT_SECS: u64 = DATA_LBA + @as(u64, CLUSTERS) * SPC;
    const FILE_SIZE: u32 = 128 * 1024 * 1024; // full 128 MiB (0x100000 records)
    const FILE_START_CLUS: u32 = 3; // contiguous clusters 3..4098 (4096 * 32 KiB = 128 MiB)
    const FILE_CLUSTERS: u32 = FILE_SIZE / (@as(u32, SPC) * 512);

    fn readSectors(_: usize, lba: u64, count: usize, buf: []u8) blkdev.Error!void {
        if (count != 1 or buf.len != 512) return error.InvalidBufferSize;
        if (lba >= TOT_SECS) return error.OutOfBounds;
        @memset(buf, 0);
        if (lba == 0) {
            writeBpb(buf[0..512], SPC, RSVD, 2, 0, 0, 0, @intCast(TOT_SECS), FAT_SECS, 2);
            return;
        }
        if (lba == 1) {
            std.mem.writeInt(u32, buf[0..4], 0x41615252, .little);
            std.mem.writeInt(u32, buf[484..488], 0x61417272, .little);
            std.mem.writeInt(u32, buf[488..492], CLUSTERS - FILE_CLUSTERS - 1, .little);
            std.mem.writeInt(u32, buf[508..512], 0xAA550000, .little);
            return;
        }
        if (lba >= RSVD and lba < RSVD + FAT_SECS) {
            const base_clus: u32 = @intCast((lba - RSVD) * 128);
            for (0..128) |i| {
                const c = base_clus + @as(u32, @intCast(i));
                const val: u32 = if (c == 0)
                    0x0FFFFFF8
                else if (c == 1 or c == 2)
                    0x0FFFFFFF
                else if (c >= FILE_START_CLUS and c < FILE_START_CLUS + FILE_CLUSTERS - 1)
                    c + 1
                else if (c == FILE_START_CLUS + FILE_CLUSTERS - 1)
                    0x0FFFFFFF
                else
                    0;
                std.mem.writeInt(u32, buf[i * 4 ..][0..4], val, .little);
            }
            return;
        }
        if (lba == DATA_LBA) {
            writeDirEnt(buf[0..32], "HUGE    BIN", ATTR_ARCHIVE, FILE_START_CLUS, FILE_SIZE, 0, 0);
            return;
        }
        const file_data_lba = DATA_LBA + @as(u64, FILE_START_CLUS - 2) * SPC;
        if (lba >= file_data_lba and lba < file_data_lba + @as(u64, FILE_CLUSTERS) * SPC) {
            const rel_sec: u32 = @intCast(lba - file_data_lba);
            // Stamp each 128-byte record with its little-endian record index for verification.
            for (0..4) |r| {
                const rec_idx: u32 = rel_sec * 4 + @as(u32, @intCast(r));
                std.mem.writeInt(u32, buf[r * 128 ..][0..4], rec_idx, .little);
            }
        }
    }

    fn writeSectors(_: usize, _: u64, _: usize, _: []const u8) blkdev.Error!void {
        return error.ReadOnly;
    }
    fn flush(_: usize) blkdev.Error!void {
        return error.Unsupported;
    }
    fn sectorCount(_: usize) u64 {
        return TOT_SECS;
    }
    fn sectorSize(_: usize) u32 {
        return 512;
    }
    fn isReadOnly(_: usize) bool {
        return true;
    }
};

test "full 8-bit S2 reads files past 64 MiB up to 128 MiB and C-33 rejects >= 0x100000 with 6" {
    reset();
    setBlockOps(.{
        .readSectors = SparseBigDisk.readSectors,
        .writeSectors = SparseBigDisk.writeSectors,
        .flush = SparseBigDisk.flush,
        .sectorCount = SparseBigDisk.sectorCount,
        .sectorSize = SparseBigDisk.sectorSize,
        .isReadOnly = SparseBigDisk.isReadOnly,
    });
    defer resetBlockOps();
    configureDrive(1, 0, 0);

    var fcb = makeFcb(2, "HUGE    BIN");
    try std.testing.expectEqual(@as(u8, 0), try openLen(1, 0, 0x80, &fcb));
    try std.testing.expectEqual(@as(u32, SparseBigDisk.FILE_SIZE), std.mem.readInt(u32, fcb[32..36], .little));
    fcb[12] = 0;
    fcb[14] = 0;
    fcb[32] = 0;

    var dma: [128]u8 = undefined;

    // Seek via C-33 to record 0x7FFFF (128 bytes before 64 MiB), then read sequentially past 64 MiB.
    std.mem.writeInt(u24, fcb[33..36], 0x7FFFF, .little);
    try std.testing.expectEqual(@as(u8, 0), try fReadRand(1, &fcb, &dma));
    try std.testing.expectEqual(@as(u32, 0x7FFFF), std.mem.readInt(u32, dma[0..4], .little));
    try std.testing.expectEqual(@as(u8, 0x7F), fcb[14]);
    try std.testing.expectEqual(@as(u8, 31), fcb[12]);
    try std.testing.expectEqual(@as(u8, 127), fcb[32]);

    // Sequential read of 0x7FFFF advances S2 from 0x7F -> 0x80 (crossing 64 MiB!).
    try std.testing.expectEqual(@as(u8, 0), try fReadSeq(1, &fcb, &dma));
    try std.testing.expectEqual(@as(u32, 0x7FFFF), std.mem.readInt(u32, dma[0..4], .little));
    try std.testing.expectEqual(@as(u8, 0x80), fcb[14]);
    try std.testing.expectEqual(@as(u8, 0), fcb[12]);
    try std.testing.expectEqual(@as(u8, 0), fcb[32]);

    // Sequential read of 0x80000 and 0x80001 (past 64 MiB) succeeds!
    try std.testing.expectEqual(@as(u8, 0), try fReadSeq(1, &fcb, &dma));
    try std.testing.expectEqual(@as(u32, 0x80000), std.mem.readInt(u32, dma[0..4], .little));
    try std.testing.expectEqual(@as(u8, 0), fRandRec(&fcb));
    try std.testing.expectEqual(@as(u32, 0x80001), std.mem.readInt(u24, fcb[33..36], .little));

    // Read at 70 MiB (record 573440 = 0x8C000) and at final record 0xFFFFF (128 MiB - 128).
    std.mem.writeInt(u24, fcb[33..36], 0x8C000, .little);
    try std.testing.expectEqual(@as(u8, 0), try fReadRand(1, &fcb, &dma));
    try std.testing.expectEqual(@as(u32, 0x8C000), std.mem.readInt(u32, dma[0..4], .little));

    std.mem.writeInt(u24, fcb[33..36], 0xFFFFF, .little);
    try std.testing.expectEqual(@as(u8, 0), try fReadRand(1, &fcb, &dma));
    try std.testing.expectEqual(@as(u32, 0xFFFFF), std.mem.readInt(u32, dma[0..4], .little));
    try std.testing.expectEqual(@as(u8, 0), try fReadSeq(1, &fcb, &dma));
    try std.testing.expectEqual(@as(u32, 0xFFFFF), std.mem.readInt(u32, dma[0..4], .little));
    // Next sequential read at 128 MiB boundary returns 1 (EOF).
    try std.testing.expectEqual(@as(u8, 1), try fReadSeq(1, &fcb, &dma));
    try std.testing.expectEqual(@as(u8, 0), fRandRec(&fcb));
    try std.testing.expectEqual(@as(u32, 0x100000), std.mem.readInt(u24, fcb[33..36], .little));

    // C-33 with record >= 0x100000 returns 6 (FATMGR.A out-of-range seek).
    std.mem.writeInt(u24, fcb[33..36], 0x100000, .little);
    try std.testing.expectEqual(@as(u8, 6), try fReadRand(1, &fcb, &dma));
}

const FaultDiskState = struct {
    disk: *TestDisk = undefined,
    fail_dev: ?usize = null,
    fail_lba: ?u64 = null,
    fail_lba2: ?u64 = null,
    fail_remaining: usize = 0,
    write_fail_lba: ?u64 = null,
    write_fail_remaining: usize = 0,
    fail_all_writes_dev: ?usize = null,
    next_choice: u8 = 'A',
    prompt_calls: usize = 0,
    last_info: netreq.DiskErrorInfo = .{
        .err_type = 0xFF,
        .drive = 0xFF,
        .track = 0,
        .sector = 0,
        .count = 0,
    },
    last_node: u16 = 0,

    fn readSectors(dev_idx: usize, lba: u64, count: usize, buf: []u8) blkdev.Error!void {
        if (fault_state.fail_dev == null or fault_state.fail_dev.? == dev_idx) {
            const match1 = fault_state.fail_lba != null and fault_state.fail_lba.? == lba;
            const match2 = fault_state.fail_lba2 != null and fault_state.fail_lba2.? == lba;
            if ((match1 or match2) and fault_state.fail_remaining > 0) {
                fault_state.fail_remaining -= 1;
                return error.IoError;
            }
        }
        return mockReadSectors(dev_idx, lba, count, buf);
    }

    fn writeSectors(dev_idx: usize, lba: u64, count: usize, buf: []const u8) blkdev.Error!void {
        if (fault_state.fail_all_writes_dev) |fd| {
            if (fd == dev_idx) return error.IoError;
        }
        if (fault_state.write_fail_lba) |fl| {
            if (fl == lba and fault_state.write_fail_remaining > 0) {
                fault_state.write_fail_remaining -= 1;
                return error.IoError;
            }
        }
        return mockWriteSectors(dev_idx, lba, count, buf);
    }

    fn handler(info: *const netreq.DiskErrorInfo, server_node: u16) u8 {
        fault_state.prompt_calls += 1;
        fault_state.last_info = info.*;
        fault_state.last_node = server_node;
        return fault_state.next_choice;
    }
};

var fault_state: FaultDiskState = .{};

test "disk error handler: Retry/Ignore/Abort, Not Ready cache invalidation, write errors, and .unprobed recovery" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 600;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    writeBpb(img[0..512], 1, 1, 2, 64, total_secs, 2, 0, 0, 0);
    setFat12(img, 1, 0, 0xFF8);
    setFat12(img, 1, 1, 0xFFF);
    setFat12(img, 1, 2, 0xFFF);
    @memcpy(img[(1 + 2) * 512 ..][0..512], img[1 * 512 ..][0..512]);
    const root_lba: usize = 1 + 4;
    const data_lba: usize = root_lba + 4;
    writeDirEnt(img[root_lba * 512 ..][0..32], "DATA    TXT", ATTR_ARCHIVE, 2, 512, 0, 0);
    @memcpy(img[data_lba * 512 ..][0..12], "HELLO_RETRY!");

    const blank_img = try alloc.alloc(u8, 512 * 16);
    defer alloc.free(blank_img);
    @memset(blank_img, 0);

    var disk: TestDisk = .{ .data = img };
    var blank_disk: TestDisk = .{ .data = blank_img };

    test_disks = @splat(null);
    test_disks[0] = &disk;
    test_disks[1] = &blank_disk;
    fault_state = .{ .disk = &disk };

    reset();
    setBlockOps(.{
        .readSectors = FaultDiskState.readSectors,
        .writeSectors = FaultDiskState.writeSectors,
        .flush = mockFlush,
        .sectorCount = mockSectorCount,
        .sectorSize = mockSectorSize,
        .isReadOnly = mockIsReadOnly,
    });
    defer {
        netreq.setDiskErrorHandler(null);
        resetBlockOps();
    }
    netreq.setDiskErrorHandler(FaultDiskState.handler);

    configureDrive(1, 0, 0); // B: valid FAT12
    configureDrive(2, 1, 0); // C: initially blank, then formatted on Retry

    // 1. I/O error on first access (LBA 0) + Abort leaves B: .unprobed (not permanently failed!).
    fault_state.fail_lba = 0;
    fault_state.fail_remaining = 1;
    fault_state.next_choice = 'A';
    try std.testing.expectError(error.ServerAbort, allocInfo(1));
    try std.testing.expectEqual(@as(u8, 0), fault_state.last_info.err_type);
    try std.testing.expectEqual(@as(u8, 1), fault_state.last_info.drive);
    try std.testing.expectEqual(@as(u16, 0xFFFF), fault_state.last_node);

    // Next access after error clears mounts B: cleanly!
    const ai = try allocInfo(1);
    try std.testing.expect(ai.total_blks > 0);

    // 2. Unformatted C: reports err_type == 2 (Not Ready Error), aborts cleanly, and
    //    pressing 'R' invalidates cached sector 0 so newly inserted disk mounts!
    fault_state.next_choice = 'A';
    try std.testing.expectError(error.ServerAbort, allocInfo(2));
    try std.testing.expectEqual(@as(u8, 2), fault_state.last_info.err_type);
    try std.testing.expectEqual(@as(u8, 2), fault_state.last_info.drive);

    const SwapHandler = struct {
        fn onNotReady(info: *const netreq.DiskErrorInfo, _: u16) u8 {
            fault_state.prompt_calls += 1;
            fault_state.last_info = info.*;
            test_disks[1] = fault_state.disk;
            return 'R';
        }
    };
    netreq.setDiskErrorHandler(SwapHandler.onNotReady);
    const ai_swapped = try allocInfo(2);
    try std.testing.expect(ai_swapped.total_blks > 0);
    test_disks[1] = &blank_disk;
    netreq.setDiskErrorHandler(FaultDiskState.handler);

    // 3. Transient mid-file read error + 'R' Retry recovers full file bytes.
    var fcb = makeFcb(2, "DATA    TXT");
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &fcb));
    invalidateCache();
    fault_state.fail_lba = data_lba;
    fault_state.fail_remaining = 1;
    fault_state.next_choice = 'R';
    var dma: [128]u8 = undefined;
    try std.testing.expectEqual(@as(u8, 0), try fReadSeq(1, &fcb, &dma));
    try std.testing.expectEqualStrings("HELLO_RETRY!", dma[0..12]);

    // 4. PR #22 polish: Read error + 'I' Ignore caches zeroed sector so reading 4x 128-byte
    //    records in the same sector prompts ONLY ONCE rather than 4 times!
    invalidateCache();
    fcb[12] = 0;
    fcb[14] = 0;
    fcb[32] = 0;
    fault_state.prompt_calls = 0;
    fault_state.fail_lba = data_lba;
    fault_state.fail_remaining = 4; // would fail all 4 records if uncached
    fault_state.next_choice = 'I';
    for (0..4) |_| {
        try std.testing.expectEqual(@as(u8, 0), try fReadSeq(1, &fcb, &dma));
        try std.testing.expect(std.mem.allEqual(u8, &dma, 0));
    }
    try std.testing.expectEqual(@as(usize, 1), fault_state.prompt_calls);
    fault_state.fail_remaining = 0;

    // After cache invalidation, real disk data is read again.
    invalidateCache();
    fcb[12] = 0;
    fcb[14] = 0;
    fcb[32] = 0;
    try std.testing.expectEqual(@as(u8, 0), try fReadSeq(1, &fcb, &dma));
    try std.testing.expectEqualStrings("HELLO_RETRY!", dma[0..12]);

    // 5. Write error prompt (err_type == 1): 'R' Retry succeeds, 'A' Abort returns error.ServerAbort.
    var wfcb = makeFcb(2, "WERR    BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &wfcb));
    var wdata: [128]u8 = @splat(0x55);
    try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &wfcb, &wdata));

    fault_state.write_fail_lba = root_lba;
    fault_state.write_fail_remaining = 1;
    fault_state.next_choice = 'R';
    fault_state.prompt_calls = 0;
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &wfcb));
    try std.testing.expectEqual(@as(usize, 1), fault_state.prompt_calls);
    try std.testing.expectEqual(@as(u8, 1), fault_state.last_info.err_type);
    try std.testing.expectEqual(@as(u8, 1), fault_state.last_info.drive);

    // Abort on write error propagates error.ServerAbort.
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &wfcb));
    wdata[0] = 0xAA;
    try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &wfcb, &wdata));
    fault_state.write_fail_lba = root_lba;
    fault_state.write_fail_remaining = 1;
    fault_state.next_choice = 'A';
    try std.testing.expectError(error.ServerAbort, fClose(1, &wfcb));
}

fn readFat12Raw(img: []const u8, fat_lba: u64, clus: u32) u16 {
    const off: usize = @intCast(fat_lba * 512 + clus + (clus >> 1));
    const raw: u16 = @as(u16, img[off]) | (@as(u16, img[off + 1]) << 8);
    return if ((clus & 1) != 0) (raw >> 4) else (raw & 0x0FFF);
}

fn readFat32Raw(img: []const u8, fat_lba: u64, clus: u32) u32 {
    const off: usize = @intCast(fat_lba * 512 + clus * 4);
    return std.mem.readInt(u32, img[off..][0..4], .little);
}

test "FAT12 boundary write/allocate/free keeps both FAT copies identical across ent_off==511" {
    const alloc = std.testing.allocator;
    // 2880 sectors (1.44 MB), spc=1, rsvd=1, nfats=2, fat_sz=9, root_ents=224 -> 2847 clusters (FAT12).
    const img = try alloc.alloc(u8, 2880 * 512);
    defer alloc.free(img);
    @memset(img, 0);

    writeBpb(img[0..512], 1, 1, 2, 224, 2880, 9, 0, 0, 0);
    const fat0_lba: u64 = 1;
    const fat1_lba: u64 = 10;
    setFat12(img, fat0_lba, 0, 0xFF0);
    setFat12(img, fat0_lba, 1, 0xFFF);
    // Mark clusters 2..340 used so the next allocated clusters are 341 & 342
    // (cluster 341 spans byte offset 511..512 across FAT sector 0 & 1!).
    var c: u32 = 2;
    while (c <= 340) : (c += 1) {
        setFat12(img, fat0_lba, c, 0xFFF);
    }
    @memcpy(img[fat1_lba * 512 ..][0 .. 9 * 512], img[fat0_lba * 512 ..][0 .. 9 * 512]);

    var disk: TestDisk = .{ .data = img };
    test_disks = @splat(null);
    test_disks[0] = &disk;
    reset();
    setBlockOps(test_block_ops);
    configureDrive(0, 0, 0);

    const orig_free = (try ensureMounted(0)).free_clusters;
    try std.testing.expectEqual(@as(u32, 2847 - 339), orig_free);

    // Create file and write 1024 bytes (8 records = 2 clusters: 341 & 342).
    var fcb = makeFcb(1, "BOUND   BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(0, 0, 0x80, &fcb));
    var dma: [128]u8 = undefined;
    for (0..8) |r| {
        @memset(&dma, @truncate(0x10 + r));
        try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(0, &fcb, &dma));
    }
    try std.testing.expectEqual(@as(u8, 0), try fClose(0, &fcb));

    try std.testing.expectEqual(@as(u16, 342), readFat12Raw(img, fat0_lba, 341));
    try std.testing.expectEqual(@as(u16, 0xFFF), readFat12Raw(img, fat0_lba, 342));
    // Adjacent cluster 340 (0xFFF) and 343 (0x000) nibbles must remain uncorrupted!
    try std.testing.expectEqual(@as(u16, 0xFFF), readFat12Raw(img, fat0_lba, 340));
    try std.testing.expectEqual(@as(u16, 0x000), readFat12Raw(img, fat0_lba, 343));
    // Both FAT copies must match identically!
    try std.testing.expectEqualSlices(
        u8,
        img[fat0_lba * 512 ..][0 .. 9 * 512],
        img[fat1_lba * 512 ..][0 .. 9 * 512],
    );

    // Reopen and verify data.
    fcb = makeFcb(1, "BOUND   BIN");
    try std.testing.expectEqual(@as(u8, 0), try openLen(0, 0, 0x80, &fcb));
    try std.testing.expectEqual(@as(u32, 1024), std.mem.readInt(u32, fcb[32..36], .little));
    fcb[32] = 0;
    for (0..8) |r| {
        try std.testing.expectEqual(@as(u8, 0), try fReadSeq(0, &fcb, &dma));
        try std.testing.expect(std.mem.allEqual(u8, &dma, @truncate(0x10 + r)));
    }
    try std.testing.expectEqual(@as(u8, 0), try fClose(0, &fcb));

    // Delete file and verify chain freed back to original free_clusters and both FATs match.
    fcb = makeFcb(1, "BOUND   BIN");
    try std.testing.expectEqual(@as(u8, 0), try fDelete(0, 0, &fcb));
    try std.testing.expectEqual(orig_free, (try ensureMounted(0)).free_clusters);
    try std.testing.expectEqual(@as(u16, 0x000), readFat12Raw(img, fat0_lba, 341));
    try std.testing.expectEqual(@as(u16, 0x000), readFat12Raw(img, fat0_lba, 342));
    try std.testing.expectEqual(@as(u16, 0xFFF), readFat12Raw(img, fat0_lba, 340));
    try std.testing.expectEqualSlices(
        u8,
        img[fat0_lba * 512 ..][0 .. 9 * 512],
        img[fat1_lba * 512 ..][0 .. 9 * 512],
    );
}

test "FAT16 create, multi-cluster write, setLen shrink/zero, random write gap, wildcard delete, rename, and attrib" {
    const alloc = std.testing.allocator;
    // 10000 sectors, spc=2 (1 KiB clusters), rsvd=1, nfats=2, root_ents=512, fat_sz=20 -> 4963 clusters (FAT16).
    const img = try alloc.alloc(u8, 10000 * 512);
    defer alloc.free(img);
    @memset(img, 0);

    writeBpb(img[0..512], 2, 1, 2, 512, 10000, 20, 0, 0, 0);
    setFat16(img, 1, 0, 0xFFF8);
    setFat16(img, 1, 1, 0xFFFF);
    setFat16(img, 21, 0, 0xFFF8);
    setFat16(img, 21, 1, 0xFFFF);

    var disk: TestDisk = .{ .data = img };
    test_disks = @splat(null);
    test_disks[0] = &disk;
    reset();
    setBlockOps(test_block_ops);
    configureDrive(0, 0, 0);

    const orig_free = (try ensureMounted(0)).free_clusters;
    try std.testing.expectEqual(@as(u32, 4963), orig_free);

    // 1. 0-byte file via makeLen (T-45) has fst_clus == 0.
    var zfcb = makeFcb(1, "ZERO    TXT");
    try std.testing.expectEqual(@as(u8, 0), try makeLen(0, 0, 0x80, &zfcb));
    try std.testing.expectEqual(@as(u8, 0), try fClose(0, &zfcb));
    const root_off: usize = (1 + 2 * 20) * 512;
    const zent: *const DirEntry = @ptrCast(&img[root_off]);
    try std.testing.expectEqual(@as(u16, 0), std.mem.littleToNative(u16, zent.fst_clus_lo));
    try std.testing.expectEqual(@as(u32, 0), std.mem.littleToNative(u32, zent.file_size));

    // Duplicate create refused.
    try std.testing.expectEqual(@as(u8, 0xFF), try fMake(0, 0, 0x80, &zfcb));
    // Non-zero user refused on make.
    var ufcb = makeFcb(1, "NOUSER  TXT");
    try std.testing.expectEqual(@as(u8, 0xFF), try fMake(0, 1, 0x80, &ufcb));

    // 2. Multi-cluster sequential write (24 records = 3072 bytes = 3 clusters of 1 KiB).
    var mfcb = makeFcb(1, "MULTI   BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(0, 0, 0x80, &mfcb));
    var dma: [128]u8 = undefined;
    for (0..24) |r| {
        @memset(&dma, @truncate(0x20 + r));
        try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(0, &mfcb, &dma));
    }
    std.mem.writeInt(u32, mfcb[32..36], 0, .little);
    try std.testing.expectEqual(@as(u8, 0), try getLen(0, &mfcb));
    try std.testing.expectEqual(@as(u32, 3072), std.mem.readInt(u32, mfcb[32..36], .little));
    try std.testing.expectEqual(orig_free - 3, (try ensureMounted(0)).free_clusters);

    // setLen shrink from 3072 to 600 bytes -> frees 2 tail clusters!
    std.mem.writeInt(u32, mfcb[32..36], 600, .little);
    try std.testing.expectEqual(@as(u8, 0), try setLen(0, &mfcb));
    try std.testing.expectEqual(orig_free - 1, (try ensureMounted(0)).free_clusters);

    // setLen(0) -> frees remaining cluster and sets first_cluster == 0.
    std.mem.writeInt(u32, mfcb[32..36], 0, .little);
    try std.testing.expectEqual(@as(u8, 0), try setLen(0, &mfcb));
    try std.testing.expectEqual(orig_free, (try ensureMounted(0)).free_clusters);
    try std.testing.expectEqual(@as(u8, 0), try fClose(0, &mfcb));

    // 3. Random write (C-34 / C-40) with gap cluster zero-fill.
    var rfcb = makeFcb(1, "RAND    BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(0, 0, 0x80, &rfcb));
    std.mem.writeInt(u24, rfcb[33..36], 16, .little); // byte 2048 -> cluster 2 (gap at clusters 0, 1)
    @memset(&dma, 0xCC);
    try std.testing.expectEqual(@as(u8, 0), try fWriteRand(0, &rfcb, &dma));
    try std.testing.expectEqual(orig_free - 3, (try ensureMounted(0)).free_clusters);

    // Gap record 0 and record 8 must be all zeros; record 16 must be 0xCC.
    std.mem.writeInt(u24, rfcb[33..36], 0, .little);
    try std.testing.expectEqual(@as(u8, 0), try fReadRand(0, &rfcb, &dma));
    try std.testing.expect(std.mem.allEqual(u8, &dma, 0));
    std.mem.writeInt(u24, rfcb[33..36], 8, .little);
    try std.testing.expectEqual(@as(u8, 0), try fReadRand(0, &rfcb, &dma));
    try std.testing.expect(std.mem.allEqual(u8, &dma, 0));
    std.mem.writeInt(u24, rfcb[33..36], 16, .little);
    try std.testing.expectEqual(@as(u8, 0), try fReadRand(0, &rfcb, &dma));
    try std.testing.expect(std.mem.allEqual(u8, &dma, 0xCC));
    // Out-of-range random write returns 6.
    std.mem.writeInt(u24, rfcb[33..36], 0x100000, .little);
    try std.testing.expectEqual(@as(u8, 6), try fWriteRand(0, &rfcb, &dma));
    try std.testing.expectEqual(@as(u8, 0), try fClose(0, &rfcb));

    // 4. fAttrib + fatdirAttr + fRename + wildcard fDelete (skips ATTR_READ_ONLY).
    var afcb = makeFcb(1, "RAND    BIN");
    afcb[9] |= 0x80; // ATTR_READ_ONLY
    afcb[10] |= 0x80; // ATTR_SYSTEM
    afcb[11] |= 0x80; // ATTR_ARCHIVE
    try std.testing.expectEqual(@as(u8, 0), try fAttrib(0, 0, &afcb));

    var attr_rec: [128]u8 = @splat(0);
    @memcpy(attr_rec[0..11], "RAND    BIN");
    try std.testing.expectEqual(@as(u8, 0), try fatdirAttr(0, 0, &attr_rec));
    try std.testing.expectEqual(@as(u8, ATTR_READ_ONLY | ATTR_SYSTEM | ATTR_ARCHIVE), attr_rec[13]);

    // Wildcard delete skips RAND.BIN (R/O) and deletes ZERO.TXT and MULTI.BIN.
    var dfcb = makeFcb(1, "???????????");
    try std.testing.expectEqual(@as(u8, 0), try fDelete(0, 0, &dfcb));
    // RAND.BIN must still exist; clear R/O via fatdirAttr and rename it.
    attr_rec[11] = ATTR_ARCHIVE;
    try std.testing.expectEqual(@as(u8, 0), try fatdirAttr(0, 1, &attr_rec));

    var ren_fcb = makeFcb(1, "RAND    BIN");
    @memcpy(ren_fcb[17..28], "RENAMED BIN");
    try std.testing.expectEqual(@as(u8, 0), try fRename(0, 0, &ren_fcb));
    var check_fcb = makeFcb(1, "RENAMED BIN");
    try std.testing.expectEqual(@as(u8, 0), try fDelete(0, 0, &check_fcb));
    try std.testing.expectEqual(orig_free, (try ensureMounted(0)).free_clusters);
}

test "FAT32 MKDIR/RMDIR, cross-dir rename, dir growth, FSInfo sync, LFN orphan cleanup, and top-4-bit preserve" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 67000;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    // FAT32: spc=1 (16 dir entries per cluster), rsvd=32, nfats=2, fat_sz=520, root_clus=2
    writeBpb(img[0..512], 1, 32, 2, 0, 0, 0, total_secs, 520, 2);
    const fsi = img[512..1024];
    std.mem.writeInt(u32, fsi[0..4], 0x41615252, .little);
    std.mem.writeInt(u32, fsi[484..488], 0x61417272, .little);
    std.mem.writeInt(u32, fsi[488..492], 0xFFFFFFFF, .little);
    std.mem.writeInt(u32, fsi[492..496], 0xFFFFFFFF, .little);
    std.mem.writeInt(u32, fsi[508..512], 0xAA550000, .little);

    const fat0_lba: u64 = 32;
    const fat1_lba: u64 = 32 + 520;
    const data_lba: usize = 32 + 2 * 520; // 1072
    setFat32(img, fat0_lba, 0, 0x0FFFFFF8);
    setFat32(img, fat0_lba, 1, 0x0FFFFFFF);
    setFat32(img, fat0_lba, 2, 0x0FFFFFFF); // root dir
    // Set non-zero top 4 bits (0xA0000000) on cluster 3 (free entry) to verify preservation!
    std.mem.writeInt(u32, img[(fat0_lba * 512 + 3 * 4) ..][0..4], 0xA0000000, .little);
    @memcpy(img[fat1_lba * 512 ..][0 .. 520 * 512], img[fat0_lba * 512 ..][0 .. 520 * 512]);

    // Seed root with a file that has 2 preceding LFN entries (plus an earlier unrelated file).
    const root_off = data_lba * 512;
    writeDirEnt(img[root_off + 0 ..][0..32], "KEEP    TXT", ATTR_ARCHIVE, 0, 0, 0x1000, 0x599E);
    const lfn_target: [11]u8 = "LONGFI~1TXT".*;
    const chk = names.shortChecksum(&lfn_target);
    // LFN slot 1: ord=0x42 (top/last), slot 2: ord=0x01, slot 3: short entry
    @memset(img[root_off + 32 ..][0..32], 0xFF);
    img[root_off + 32 + 0] = 0x42;
    img[root_off + 32 + 11] = ATTR_LONG_NAME;
    img[root_off + 32 + 13] = chk;
    @memset(img[root_off + 64 ..][0..32], 0xFF);
    img[root_off + 64 + 0] = 0x01;
    img[root_off + 64 + 11] = ATTR_LONG_NAME;
    img[root_off + 64 + 13] = chk;
    writeDirEnt(img[root_off + 96 ..][0..32], &lfn_target, ATTR_ARCHIVE, 0, 0, 0x1000, 0x599E);

    var disk: TestDisk = .{ .data = img };
    test_disks = @splat(null);
    test_disks[0] = &disk;
    reset();
    setBlockOps(test_block_ops);
    configureDrive(0, 0, 0);

    const vol0 = try ensureMounted(0);
    const total_clusters = vol0.cluster_count;
    try std.testing.expectEqual(total_clusters - 1, vol0.free_clusters);

    // 1. Delete LONGFI~1.TXT -> marks BOTH LFN entries 0xE5 without touching KEEP.TXT!
    var lfcb = makeFcb(1, &lfn_target);
    try std.testing.expectEqual(@as(u8, 0), try fDelete(0, 0, &lfcb));
    try std.testing.expectEqual(@as(u8, 'K'), img[root_off + 0]);
    try std.testing.expectEqual(@as(u8, 0xE5), img[root_off + 32]);
    try std.testing.expectEqual(@as(u8, 0xE5), img[root_off + 64]);
    try std.testing.expectEqual(@as(u8, 0xE5), img[root_off + 96]);

    // 2. MKDIR top-level subdir (gets cluster 3, preserving top 4 bits 0xA0000000!).
    try std.testing.expectEqual(@as(u8, 0), try fatdirMkdir(0, "DIR1"));
    try std.testing.expectEqual(@as(u32, 0xAFFFFFFF), readFat32Raw(img, fat0_lba, 3));
    try std.testing.expectEqual(@as(u32, 0xAFFFFFFF), readFat32Raw(img, fat1_lba, 3));

    // Verify top-level FAT32 subdir has `..` cluster == 0 (CRITICAL for fsck.fat!).
    const dir1_off = (data_lba + (3 - 2)) * 512;
    const dot_ent: *const DirEntry = @ptrCast(&img[dir1_off + 0]);
    const dotdot_ent: *const DirEntry = @ptrCast(&img[dir1_off + 32]);
    try std.testing.expectEqual(@as(u16, 3), std.mem.littleToNative(u16, dot_ent.fst_clus_lo));
    try std.testing.expectEqual(@as(u16, 0), std.mem.littleToNative(u16, dotdot_ent.fst_clus_lo));
    try std.testing.expectEqual(@as(u16, 0), std.mem.littleToNative(u16, dotdot_ent.fst_clus_hi));

    // Nested MKDIR DIR1/SUB2 -> `..` cluster must be 3!
    try std.testing.expectEqual(@as(u8, 0), try fatdirMkdir(0, "DIR1/SUB2"));
    const sub2_off = (data_lba + (4 - 2)) * 512;
    const sub2_dd: *const DirEntry = @ptrCast(&img[sub2_off + 32]);
    try std.testing.expectEqual(@as(u16, 3), std.mem.littleToNative(u16, sub2_dd.fst_clus_lo));

    // RMDIR refuses non-empty DIR1 and refuses current CWD DIR1/SUB2.
    try std.testing.expectEqual(@as(u8, 5), try fatdirRmdir(0, "DIR1"));
    try std.testing.expectEqual(@as(u8, 0), try chdir(0, "DIR1/SUB2"));
    try std.testing.expectEqual(@as(u8, 5), try fatdirRmdir(0, "/DIR1/SUB2"));

    // Cross-dir rename: move /DIR1/SUB2 to /MOVED (while CWD is inside /DIR1/SUB2).
    try std.testing.expectEqual(@as(u8, 0), try fatdirRename(0, "/DIR1/SUB2", "/MOVED"));
    // CWD must have been reset to root so cwd_path doesn't go stale!
    var cwd_buf: [124]u8 = undefined;
    _ = try getcwdInfo(0, &cwd_buf);
    try std.testing.expectEqualStrings("\\", std.mem.sliceTo(&cwd_buf, 0));
    // Moved directory's `..` must now be 0 (root)!
    try std.testing.expectEqual(@as(u16, 0), std.mem.littleToNative(u16, sub2_dd.fst_clus_lo));

    // Moving a directory into its own subtree must be refused!
    try std.testing.expectEqual(@as(u8, 0), try fatdirMkdir(0, "MOVED/CHILD"));
    try std.testing.expectEqual(@as(u8, 5), try fatdirRename(0, "/MOVED", "/MOVED/CHILD/LOOP"));

    // Directory growth: create 18 files in /DIR1 (> 16 entries/cluster with spc=1) -> allocates 2nd cluster!
    try std.testing.expectEqual(@as(u8, 0), try chdir(0, "/DIR1"));
    var i: usize = 0;
    while (i < 18) : (i += 1) {
        var name11: [11]u8 = "F00     TXT".*;
        name11[1] = '0' + @as(u8, @intCast(i / 10));
        name11[2] = '0' + @as(u8, @intCast(i % 10));
        var ffcb = makeFcb(1, &name11);
        try std.testing.expectEqual(@as(u8, 0), try fMake(0, 0, 0x80, &ffcb));
        try std.testing.expectEqual(@as(u8, 0), try fClose(0, &ffcb));
    }
    // DIR1 cluster 3 must now link to a second cluster (not EOC).
    const dir1_link = readFat32Raw(img, fat0_lba, 3) & 0x0FFFFFFF;
    try std.testing.expect(dir1_link >= 2 and dir1_link < 0x0FFFFFF8);

    // fatdirAttr preserves ATTR_DIRECTORY when modifying attributes on a directory!
    try std.testing.expectEqual(@as(u8, 0), try chdir(0, "/"));
    var d_attr_rec: [128]u8 = @splat(0);
    @memcpy(d_attr_rec[0..11], "DIR1       ");
    d_attr_rec[11] = ATTR_READ_ONLY; // attempt to set R/O without ATTR_DIRECTORY
    try std.testing.expectEqual(@as(u8, 0), try fatdirAttr(0, 1, &d_attr_rec));
    try std.testing.expectEqual(@as(u8, 0), try fatdirAttr(0, 0, &d_attr_rec));
    try std.testing.expectEqual(@as(u8, ATTR_DIRECTORY | ATTR_READ_ONLY), d_attr_rec[13]);

    // Verify FSInfo free_count and nxt_free on disk match in-memory FatVolume after flushAll()!
    flushAll();
    const vol_now = try ensureMounted(0);
    try std.testing.expectEqual(vol_now.free_clusters, std.mem.readInt(u32, fsi[488..492], .little));
    try std.testing.expectEqual(vol_now.next_free_hint, std.mem.readInt(u32, fsi[492..496], .little));

    // RMDIR empty MOVED/CHILD and MOVED succeeds and restores free_clusters.
    const free_before_rmdir = vol_now.free_clusters;
    try std.testing.expectEqual(@as(u8, 0), try fatdirRmdir(0, "MOVED/CHILD"));
    try std.testing.expectEqual(@as(u8, 0), try fatdirRmdir(0, "MOVED"));
    try std.testing.expectEqual(free_before_rmdir + 2, (try ensureMounted(0)).free_clusters);
}

test "Ignore ('I') on read error: backup FAT fallback, alloc refusal on ignored FAT, and root dir mutation refusal" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 600;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    writeBpb(img[0..512], 1, 1, 2, 64, total_secs, 2, 0, 0, 0);
    const fat0_lba: u64 = 1;
    const fat1_lba: u64 = 3;
    const root_lba: u64 = 5;
    const data_lba: u64 = 9;

    setFat12(img, fat0_lba, 0, 0xFF8);
    setFat12(img, fat0_lba, 1, 0xFFF);
    setFat12(img, fat0_lba, 2, 3);
    setFat12(img, fat0_lba, 3, 0xFFF);
    @memcpy(img[fat1_lba * 512 ..][0 .. 2 * 512], img[fat0_lba * 512 ..][0 .. 2 * 512]);

    writeDirEnt(img[root_lba * 512 ..][0..32], "CHAIN   BIN", ATTR_ARCHIVE, 2, 1024, 0, 0);
    @memset(img[data_lba * 512 ..][0..512], 0x11);
    @memset(img[(data_lba + 1) * 512 ..][0..512], 0x22);

    var disk: TestDisk = .{ .data = img };
    test_disks = @splat(null);
    test_disks[0] = &disk;
    fault_state = .{ .disk = &disk };

    reset();
    setBlockOps(.{
        .readSectors = FaultDiskState.readSectors,
        .writeSectors = FaultDiskState.writeSectors,
        .flush = mockFlush,
        .sectorCount = mockSectorCount,
        .sectorSize = mockSectorSize,
        .isReadOnly = mockIsReadOnly,
    });
    defer {
        netreq.setDiskErrorHandler(null);
        resetBlockOps();
    }
    netreq.setDiskErrorHandler(FaultDiskState.handler);
    configureDrive(1, 0, 0);

    // Mount cleanly first, then invalidate cache and inject read error ONLY on FAT copy 0.
    _ = try ensureMounted(1);
    invalidateCache();
    fault_state.fail_lba = fat0_lba;
    fault_state.fail_remaining = 10;
    fault_state.prompt_calls = 0;
    fault_state.next_choice = 'A';

    var fcb = makeFcb(2, "CHAIN   BIN");
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &fcb));
    var dma: [128]u8 = undefined;
    // Reading across cluster 2 -> cluster 3 uses backup FAT copy 1 with ZERO prompts!
    for (0..4) |_| {
        try std.testing.expectEqual(@as(u8, 0), try fReadSeq(1, &fcb, &dma));
        try std.testing.expect(std.mem.allEqual(u8, &dma, 0x11));
    }
    for (0..4) |_| {
        try std.testing.expectEqual(@as(u8, 0), try fReadSeq(1, &fcb, &dma));
        try std.testing.expect(std.mem.allEqual(u8, &dma, 0x22));
    }
    try std.testing.expectEqual(@as(usize, 0), fault_state.prompt_calls);
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &fcb));

    // When ALL FAT copies fail and user presses 'I', allocCluster MUST refuse to allocate from ignored FAT!
    invalidateCache();
    fault_state.fail_lba = fat0_lba;
    fault_state.fail_lba2 = fat1_lba;
    fault_state.fail_remaining = 10;
    fault_state.prompt_calls = 0;
    fault_state.next_choice = 'I';

    var mfcb = makeFcb(2, "ALLOC   BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &mfcb));
    try std.testing.expectError(error.IoError, fWriteSeq(1, &mfcb, &dma));
    try std.testing.expectEqual(@as(usize, 1), fault_state.prompt_calls);
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &mfcb));
    fault_state.fail_lba2 = null;
    fault_state.fail_remaining = 0;

    // Delete ALLOC.BIN cleanly, then test 'I' on root directory sector refuses mutation and preserves CHAIN.BIN.
    var dfcb = makeFcb(2, "ALLOC   BIN");
    _ = try fDelete(1, 0, &dfcb);

    invalidateCache();
    fault_state.fail_lba = root_lba;
    fault_state.fail_remaining = 10;
    fault_state.prompt_calls = 0;
    fault_state.next_choice = 'I';

    var probe_fcb = makeFcb(2, "CHAIN   BIN");
    // Read error on root_lba with 'I' caches zeroed ignored sector (fOpen returns 0xFF).
    try std.testing.expectEqual(@as(u8, 0xFF), try fOpen(1, 0, 0x80, &probe_fcb));
    try std.testing.expectEqual(@as(usize, 1), fault_state.prompt_calls);

    // Mutating the ignored root directory sector via fMake MUST fail with error.IoError!
    var bad_fcb = makeFcb(2, "MUTATE  BIN");
    try std.testing.expectError(error.IoError, fMake(1, 0, 0x80, &bad_fcb));
    // Verify flushSlot on a forced-dirty ignored slot clears dirty and returns error.IoError.
    const slot_mut = try loadCacheSlot(1, 0, root_lba, true);
    try std.testing.expect(slot_mut.ignored);
    slot_mut.dirty = true;
    try std.testing.expectError(error.IoError, flushSlot(slot_mut));
    try std.testing.expect(!slot_mut.dirty);

    // Clear fault, invalidate cache, and confirm original CHAIN.BIN is completely intact!
    fault_state.fail_remaining = 0;
    invalidateCache();
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &probe_fcb));
    try std.testing.expectEqual(@as(u8, 0), try fReadSeq(1, &probe_fcb, &dma));
    try std.testing.expect(std.mem.allEqual(u8, &dma, 0x11));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &probe_fcb));
}

test "Abort ('A') on write error drops dirty slots on failed drive and leaves unrelated drive working" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 600;
    const img_b = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img_b);
    const img_c = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img_c);
    @memset(img_b, 0);
    writeBpb(img_b[0..512], 1, 1, 2, 64, total_secs, 2, 0, 0, 0);
    setFat12(img_b, 1, 0, 0xFF8);
    setFat12(img_b, 1, 1, 0xFFF);
    @memcpy(img_b[3 * 512 ..][0 .. 2 * 512], img_b[1 * 512 ..][0 .. 2 * 512]);
    @memcpy(img_c, img_b);

    var disk_b: TestDisk = .{ .data = img_b };
    var disk_c: TestDisk = .{ .data = img_c };
    test_disks = @splat(null);
    test_disks[0] = &disk_b;
    test_disks[1] = &disk_c;
    fault_state = .{ .disk = &disk_b };

    reset();
    setBlockOps(.{
        .readSectors = FaultDiskState.readSectors,
        .writeSectors = FaultDiskState.writeSectors,
        .flush = mockFlush,
        .sectorCount = mockSectorCount,
        .sectorSize = mockSectorSize,
        .isReadOnly = mockIsReadOnly,
    });
    defer {
        netreq.setDiskErrorHandler(null);
        resetBlockOps();
    }
    netreq.setDiskErrorHandler(FaultDiskState.handler);

    configureDrive(1, 0, 0); // B: dev 0
    configureDrive(2, 1, 0); // C: dev 1

    var bfcb = makeFcb(2, "ABORT   BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &bfcb));
    var dma: [128]u8 = @splat(0x77);
    try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &bfcb, &dma));

    // Arm permanent write failure on dev 0 with 'A' Abort.
    fault_state.fail_all_writes_dev = 0;
    fault_state.next_choice = 'A';
    fault_state.prompt_calls = 0;
    try std.testing.expectError(error.ServerAbort, fClose(1, &bfcb));
    try std.testing.expectEqual(@as(usize, 1), fault_state.prompt_calls);

    // Subsequent endProgramCleanup / flushAll MUST NOT re-prompt for aborted drive B:!
    fault_state.prompt_calls = 0;
    closeProgramOpenFiles();
    flushAll();
    try std.testing.expectEqual(@as(usize, 0), fault_state.prompt_calls);

    // Unrelated drive C: writes and flushes cleanly without being broken by B:'s abort!
    var cfcb = makeFcb(3, "GOOD    BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(2, 0, 0x80, &cfcb));
    try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(2, &cfcb, &dma));
    try std.testing.expectEqual(@as(u8, 0), try fClose(2, &cfcb));
    try std.testing.expectEqual(@as(usize, 0), fault_state.prompt_calls);

    // Verify foreign dirty eviction in loadCacheSlot: fill all 8 cache slots with dirty sectors on dev 0,
    // then read a sector on dev 1 -> foreign flush error drops dev 0 dirty slot without failing dev 1!
    invalidateCache();
    fault_state.fail_all_writes_dev = null;
    for (0..CACHE_SLOTS) |i| {
        const s = try getSectorMut(1, 0, 20 + i);
        s.data[0] = @intCast(i);
        s.dirty = true;
    }
    fault_state.fail_all_writes_dev = 0;
    fault_state.prompt_calls = 0;
    fault_state.next_choice = 'A';
    var rfcb = makeFcb(3, "GOOD    BIN");
    try std.testing.expectEqual(@as(u8, 0), try fOpen(2, 0, 0x80, &rfcb));
    var rdma: [128]u8 = undefined;
    try std.testing.expectEqual(@as(u8, 0), try fReadSeq(2, &rfcb, &rdma));
    try std.testing.expect(std.mem.allEqual(u8, &rdma, 0x77));
    try std.testing.expectEqual(@as(u8, 0), try fClose(2, &rfcb));
}

test "Shared open file state: openLen sees live size, interleaved 40-rec writes, and T-48 truncate isolation" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 600;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    writeBpb(img[0..512], 1, 1, 2, 64, total_secs, 2, 0, 0, 0);
    setFat12(img, 1, 0, 0xFF8);
    setFat12(img, 1, 1, 0xFFF);
    @memcpy(img[3 * 512 ..][0 .. 2 * 512], img[1 * 512 ..][0 .. 2 * 512]);

    var disk: TestDisk = .{ .data = img };
    test_disks = @splat(null);
    test_disks[0] = &disk;
    reset();
    setBlockOps(test_block_ops);
    configureDrive(1, 0, 0);

    // 1. DBL1.BIN: write 5 records (640 bytes) via FCB1, then openLen via FCB2 BEFORE closing FCB1.
    var fcb1 = makeFcb(2, "DBL1    BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &fcb1));
    var dma: [128]u8 = undefined;
    for (0..5) |r| {
        @memset(&dma, @truncate(0x10 + r));
        try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &fcb1, &dma));
    }

    var fcb2 = makeFcb(2, "DBL1    BIN");
    try std.testing.expectEqual(@as(u8, 0), try openLen(1, 0, 0x80, &fcb2));
    try std.testing.expectEqual(@as(u32, 640), std.mem.readInt(u32, fcb2[32..36], .little));
    fcb2[12] = 0;
    fcb2[14] = 0;
    fcb2[32] = 0;

    // Interleaved 40-record writes through FCB1 (even) and FCB2 (odd).
    for (0..40) |r| {
        for (&dma, 0..) |*b, j| b.* = @truncate((r * 13 + j) & 0xFF);
        if ((r & 1) == 0) {
            std.mem.writeInt(u24, fcb1[33..36], @intCast(r), .little);
            try std.testing.expectEqual(@as(u8, 0), try fWriteRand(1, &fcb1, &dma));
        } else {
            std.mem.writeInt(u24, fcb2[33..36], @intCast(r), .little);
            try std.testing.expectEqual(@as(u8, 0), try fWriteRand(1, &fcb2, &dma));
        }
    }
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &fcb1));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &fcb2));

    var chk_fcb = makeFcb(2, "DBL1    BIN");
    try std.testing.expectEqual(@as(u8, 0), try openLen(1, 0, 0x80, &chk_fcb));
    try std.testing.expectEqual(@as(u32, 40 * 128), std.mem.readInt(u32, chk_fcb[32..36], .little));
    chk_fcb[12] = 0;
    chk_fcb[14] = 0;
    chk_fcb[32] = 0;
    for (0..40) |r| {
        try std.testing.expectEqual(@as(u8, 0), try fReadSeq(1, &chk_fcb, &dma));
        for (dma, 0..) |b, j| {
            try std.testing.expectEqual(@as(u8, @truncate((r * 13 + j) & 0xFF)), b);
        }
    }
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &chk_fcb));

    // 2. DBL2.BIN: double-open, write 2 recs via FCB1, setLen(0) on FCB1, create NEW2.BIN, write via FCB2.
    var d1 = makeFcb(2, "DBL2    BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &d1));
    var d2 = makeFcb(2, "DBL2    BIN");
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &d2));

    @memset(&dma, 0xA1);
    try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &d1, &dma));
    try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &d1, &dma));
    std.mem.writeInt(u32, d1[32..36], 0, .little);
    try std.testing.expectEqual(@as(u8, 0), try setLen(1, &d1));

    var n2 = makeFcb(2, "NEW2    BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &n2));
    @memset(&dma, 0xB2);
    try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &n2, &dma));
    try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &n2, &dma));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &n2));

    @memset(&dma, 0xC3);
    try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &d2, &dma));
    try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &d2, &dma));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &d1));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &d2));

    // Verify NEW2.BIN was NOT overwritten!
    var n2_chk = makeFcb(2, "NEW2    BIN");
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &n2_chk));
    for (0..2) |_| {
        try std.testing.expectEqual(@as(u8, 0), try fReadSeq(1, &n2_chk, &dma));
        try std.testing.expect(std.mem.allEqual(u8, &dma, 0xB2));
    }
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &n2_chk));
}

test "C-16 partial close (f5 bit 7) flushes metadata and keeps handle open for subsequent writes" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 600;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    writeBpb(img[0..512], 1, 1, 2, 64, total_secs, 2, 0, 0, 0);
    setFat12(img, 1, 0, 0xFF8);
    setFat12(img, 1, 1, 0xFFF);
    @memcpy(img[3 * 512 ..][0 .. 2 * 512], img[1 * 512 ..][0 .. 2 * 512]);

    var disk: TestDisk = .{ .data = img };
    test_disks = @splat(null);
    test_disks[0] = &disk;
    reset();
    setBlockOps(test_block_ops);
    configureDrive(1, 0, 0);

    var fcb = makeFcb(2, "PART    BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &fcb));

    var dma: [128]u8 = undefined;
    for (0..3) |r| {
        @memset(&dma, @truncate(0x40 + r));
        try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &fcb, &dma));
    }

    // Partial close (f5 = bit 7 of fcb[5]).
    fcb[5] |= 0x80;
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &fcb));
    try std.testing.expectEqual(@as(usize, 1), openFileCount());
    try std.testing.expectEqual(HANDLE_MAGIC_0, fcb[16]);
    try std.testing.expectEqual(HANDLE_MAGIC_1, fcb[17]);

    // Write 3 more records on the same FCB, then full close.
    for (3..6) |r| {
        @memset(&dma, @truncate(0x40 + r));
        try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &fcb, &dma));
    }
    fcb[5] &= 0x7F;
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &fcb));
    try std.testing.expectEqual(@as(usize, 0), openFileCount());

    var chk = makeFcb(2, "PART    BIN");
    try std.testing.expectEqual(@as(u8, 0), try openLen(1, 0, 0x80, &chk));
    try std.testing.expectEqual(@as(u32, 768), std.mem.readInt(u32, chk[32..36], .little));
    chk[12] = 0;
    chk[14] = 0;
    chk[32] = 0;
    for (0..6) |r| {
        try std.testing.expectEqual(@as(u8, 0), try fReadSeq(1, &chk, &dma));
        try std.testing.expect(std.mem.allEqual(u8, &dma, @truncate(0x40 + r)));
    }
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &chk));
}

test "Non-zero user Global (+s) COMPAT enforcement and extendClusterChain fast free-space precheck" {
    const alloc = std.testing.allocator;
    // Small FAT12 disk: 64 sectors, spc=1, rsvd=1, nfats=2, root_ents=32 (2 secs), fat_sz=1 -> 59 clusters.
    const total_secs: usize = 64;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    writeBpb(img[0..512], 1, 1, 2, 32, total_secs, 1, 0, 0, 0);
    setFat12(img, 1, 0, 0xFF8);
    setFat12(img, 1, 1, 0xFFF);
    setFat12(img, 1, 2, 0xFFF); // GLOBRO.TXT
    @memcpy(img[2 * 512 ..][0..512], img[1 * 512 ..][0..512]);
    const root_off: usize = 3 * 512;
    const data_off: usize = 5 * 512;
    writeDirEnt(img[root_off..][0..32], "GLOBRO  TXT", ATTR_SYSTEM | ATTR_ARCHIVE, 2, 11, 0, 0);
    @memcpy(img[data_off..][0..11], "ORIG_GLOBAL");

    var disk: TestDisk = .{ .data = img };
    test_disks = @splat(null);
    test_disks[0] = &disk;
    reset();
    setBlockOps(test_block_ops);
    configureDrive(1, 0, 0);

    // 1. COMPAT = 0x80 under user 3: open succeeds, writes and setLen are refused!
    var fcb = makeFcb(2, "GLOBRO  TXT");
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 3, 0x80, &fcb));
    var dma: [128]u8 = @splat('X');
    try std.testing.expectEqual(@as(u8, 0x02), try fWriteSeq(1, &fcb, &dma));
    try std.testing.expectEqual(@as(u8, 0x02), try fWriteRand(1, &fcb, &dma));
    std.mem.writeInt(u32, fcb[32..36], 0, .little);
    try std.testing.expectEqual(@as(u8, 0xFF), try setLen(1, &fcb));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &fcb));
    try std.testing.expectEqualStrings("ORIG_GLOBAL", img[data_off..][0..11]);

    // 2. COMPAT = 0x84 (bit 2 global-inhibit) under user 3: open and openLen are refused!
    fcb = makeFcb(2, "GLOBRO  TXT");
    try std.testing.expectEqual(@as(u8, 0xFF), try fOpen(1, 3, 0x84, &fcb));
    try std.testing.expectEqual(@as(u8, 0xFF), try openLen(1, 3, 0x84, &fcb));

    // 3. COMPAT = 0xA0 (bit 5 global-write) under user 3: write succeeds!
    fcb = makeFcb(2, "GLOBRO  TXT");
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 3, 0xA0, &fcb));
    @memcpy(dma[0..11], "NEW_GLOBAL!");
    try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &fcb, &dma));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &fcb));
    try std.testing.expectEqualStrings("NEW_GLOBAL!", img[data_off..][0..11]);

    // 4. extendClusterChain precheck:
    //    - Requesting more clusters than free fails immediately without modifying FAT or zeroing data.
    const vol = try ensureMountedMut(1);
    const free_before = vol.free_clusters;
    try std.testing.expect(free_before < 59);
    const writes_before = disk.write_calls;
    var big_fcb = makeFcb(2, "TOOBIG  BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &big_fcb));
    std.mem.writeInt(u32, big_fcb[32..36], (free_before + 2) * 512, .little);
    try std.testing.expectEqual(@as(u8, 0xFF), try setLen(1, &big_fcb));
    try std.testing.expectEqual(free_before, vol.free_clusters);
    //    - Stale low free_clusters = 0 still succeeds when free clusters actually exist!
    vol.free_clusters = 0;
    std.mem.writeInt(u32, big_fcb[32..36], 512, .little);
    try std.testing.expectEqual(@as(u8, 0), try setLen(1, &big_fcb));
    _ = writes_before;
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &big_fcb));
}

test "Ordered flush: create/grow writes data -> FAT -> dir, delete/rmdir write dir -> FAT" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 4500;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    // FAT16: spc=1 (512B clusters), rsvd=1, nfats=2, root_ents=512 (32 secs), fat_sz=20
    // FAT0=1..20, FAT1=21..40, Root=41..72, Data=73..
    writeBpb(img[0..512], 1, 1, 2, 512, total_secs, 20, 0, 0, 0);
    setFat16(img, 1, 0, 0xFFF8);
    setFat16(img, 1, 1, 0xFFFF);
    setFat16(img, 21, 0, 0xFFF8);
    setFat16(img, 21, 1, 0xFFFF);

    var wlog: WriteLog = .{};
    var disk: TestDisk = .{ .data = img, .write_log = &wlog };
    test_disks = @splat(null);
    test_disks[0] = &disk;
    reset();
    setBlockOps(test_block_ops);
    defer resetBlockOps();
    configureDrive(0, 0, 0);

    // 1. Create & grow (fMake + fWriteSeq x 5 + fClose): data (73, 74) < FAT (1, 21) < dir (41).
    var fcb = makeFcb(1, "ORDERTSTBIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(0, 0, 0x80, &fcb));
    wlog.reset();

    var dma: [128]u8 = @splat(0x5A);
    for (0..5) |_| {
        try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(0, &fcb, &dma));
    }
    try std.testing.expectEqual(@as(u8, 0), try fClose(0, &fcb));

    const data_last = @max(wlog.lastIndexOf(73).?, wlog.lastIndexOf(74).?);
    const fat_first = @min(wlog.firstIndexOf(1).?, wlog.firstIndexOf(21).?);
    const fat_last = @max(wlog.lastIndexOf(1).?, wlog.lastIndexOf(21).?);
    const dir_first = wlog.firstIndexOf(41).?;
    try std.testing.expect(data_last < fat_first);
    try std.testing.expect(fat_last < dir_first);

    // 2. fDelete: dir (41) < FAT (1, 21).
    wlog.reset();
    var del_fcb = makeFcb(1, "ORDERTSTBIN");
    try std.testing.expectEqual(@as(u8, 0), try fDelete(0, 0, &del_fcb));
    const del_dir_last = wlog.lastIndexOf(41).?;
    const del_fat_first = @min(wlog.firstIndexOf(1).?, wlog.firstIndexOf(21).?);
    try std.testing.expect(del_dir_last < del_fat_first);
    try std.testing.expectEqual(@as(u8, 0xE5), img[41 * 512]);
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, img[1 * 512 + 2 * 2 ..][0..2], .little));
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, img[1 * 512 + 3 * 2 ..][0..2], .little));

    // 3. fatdirRmdir: dir (41) < FAT (1, 21).
    try std.testing.expectEqual(@as(u8, 0), try fatdirMkdir(0, "SUBORD"));
    wlog.reset();
    try std.testing.expectEqual(@as(u8, 0), try fatdirRmdir(0, "SUBORD"));
    const rm_dir_last = wlog.lastIndexOf(41).?;
    const rm_fat_first = @min(wlog.firstIndexOf(1).?, wlog.firstIndexOf(21).?);
    try std.testing.expect(rm_dir_last < rm_fat_first);
    try std.testing.expectEqual(@as(u8, 0xE5), img[41 * 512]);
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, img[1 * 512 + 2 * 2 ..][0..2], .little));
}

test "FAT write abort during fClose leaves dir entry at cluster 0/size 0 and avoids cross-linking" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 4500;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    // FAT16 with 512B clusters (spc=1): FAT0=1..20, FAT1=21..40, Root=41..72, Data=73..
    writeBpb(img[0..512], 1, 1, 2, 512, total_secs, 20, 0, 0, 0);
    setFat16(img, 1, 0, 0xFFF8);
    setFat16(img, 1, 1, 0xFFFF);
    setFat16(img, 21, 0, 0xFFF8);
    setFat16(img, 21, 1, 0xFFFF);

    var disk: TestDisk = .{ .data = img };
    test_disks = @splat(null);
    test_disks[0] = &disk;
    fault_state = .{ .disk = &disk };

    reset();
    setBlockOps(.{
        .readSectors = FaultDiskState.readSectors,
        .writeSectors = FaultDiskState.writeSectors,
        .flush = mockFlush,
        .sectorCount = mockSectorCount,
        .sectorSize = mockSectorSize,
        .isReadOnly = mockIsReadOnly,
    });
    defer {
        netreq.setDiskErrorHandler(null);
        resetBlockOps();
    }
    netreq.setDiskErrorHandler(FaultDiskState.handler);
    configureDrive(0, 0, 0);

    var f1 = makeFcb(1, "FILE1   BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(0, 0, 0x80, &f1));
    var dma: [128]u8 = @splat(0x33);
    // Write 5 records (640 bytes -> 2 clusters on 512B cluster size).
    for (0..5) |_| {
        try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(0, &f1, &dma));
    }

    // Arm permanent write failure on FAT0 LBA (1) + 'A' Abort during fClose.
    fault_state.write_fail_lba = 1;
    fault_state.write_fail_remaining = 100;
    fault_state.next_choice = 'A';
    fault_state.prompt_calls = 0;
    try std.testing.expectError(error.ServerAbort, fClose(0, &f1));
    try std.testing.expectEqual(@as(usize, 1), fault_state.prompt_calls);

    // On-disk directory entry for FILE1.BIN must still have first_cluster=0 and file_size=0.
    const root_off: usize = 41 * 512;
    try std.testing.expectEqualStrings("FILE1   BIN", img[root_off .. root_off + 11]);
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, img[root_off + 20 ..][0..2], .little));
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, img[root_off + 26 ..][0..2], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, img[root_off + 28 ..][0..4], .little));

    // Clear write fault, remount, and write FILE2.BIN -> allocates cluster 2 cleanly with no shared cluster.
    fault_state.write_fail_lba = null;
    fault_state.write_fail_remaining = 0;
    reset();
    configureDrive(0, 0, 0);

    var f2 = makeFcb(1, "FILE2   BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(0, 0, 0x80, &f2));
    @memset(&dma, 0x77);
    for (0..5) |_| {
        try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(0, &f2, &dma));
    }
    try std.testing.expectEqual(@as(u8, 0), try fClose(0, &f2));

    // FILE1.BIN remains cluster=0, size=0; FILE2.BIN owns cluster=2, size=640.
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, img[root_off + 26 ..][0..2], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, img[root_off + 28 ..][0..4], .little));
    const ent2_off = root_off + 32;
    try std.testing.expectEqualStrings("FILE2   BIN", img[ent2_off .. ent2_off + 11]);
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, img[ent2_off + 26 ..][0..2], .little));
    try std.testing.expectEqual(@as(u32, 640), std.mem.readInt(u32, img[ent2_off + 28 ..][0..4], .little));
}

test "fDelete fails cleanly and preserves directory entry when FAT sector read fails" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 4500;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    // FAT16: FAT0=1..20, FAT1=21..40, Root=41..72, Data=73..
    writeBpb(img[0..512], 1, 1, 2, 512, total_secs, 20, 0, 0, 0);
    setFat16(img, 1, 0, 0xFFF8);
    setFat16(img, 1, 1, 0xFFFF);
    setFat16(img, 21, 0, 0xFFF8);
    setFat16(img, 21, 1, 0xFFFF);

    var disk: TestDisk = .{ .data = img };
    test_disks = @splat(null);
    test_disks[0] = &disk;
    fault_state = .{ .disk = &disk };

    reset();
    setBlockOps(.{
        .readSectors = FaultDiskState.readSectors,
        .writeSectors = FaultDiskState.writeSectors,
        .flush = mockFlush,
        .sectorCount = mockSectorCount,
        .sectorSize = mockSectorSize,
        .isReadOnly = mockIsReadOnly,
    });
    defer {
        netreq.setDiskErrorHandler(null);
        resetBlockOps();
    }
    netreq.setDiskErrorHandler(FaultDiskState.handler);
    configureDrive(0, 0, 0);

    var fcb = makeFcb(1, "KEEPME  BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(0, 0, 0x80, &fcb));
    var dma: [128]u8 = @splat(0x42);
    try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(0, &fcb, &dma));
    try std.testing.expectEqual(@as(u8, 0), try fClose(0, &fcb));

    // Fail reads on both FAT0 (1) and FAT1 (21) with 'I' Ignore -> validateClusterChain rejects ignored FAT!
    invalidateCache();
    fault_state.fail_lba = 1;
    fault_state.fail_lba2 = 21;
    fault_state.fail_remaining = 10;
    fault_state.next_choice = 'I';
    fault_state.prompt_calls = 0;

    var del_fcb = makeFcb(1, "KEEPME  BIN");
    try std.testing.expectError(error.IoError, fDelete(0, 0, &del_fcb));

    // Directory entry on disk must still be intact (not 0xE5).
    const root_off: usize = 41 * 512;
    try std.testing.expectEqual(@as(u8, 'K'), img[root_off]);
    try std.testing.expectEqualStrings("KEEPME  BIN", img[root_off .. root_off + 11]);

    // Clear read fault, invalidate cache, and confirm KEEPME.BIN still opens and reads cleanly.
    fault_state.fail_remaining = 0;
    invalidateCache();
    var chk = makeFcb(1, "KEEPME  BIN");
    try std.testing.expectEqual(@as(u8, 0), try fOpen(0, 0, 0x80, &chk));
    var rdma: [128]u8 = undefined;
    try std.testing.expectEqual(@as(u8, 0), try fReadSeq(0, &chk, &rdma));
    try std.testing.expect(std.mem.allEqual(u8, &rdma, 0x42));
    try std.testing.expectEqual(@as(u8, 0), try fClose(0, &chk));
}

test "multi-session fat_fs isolation: CWDs, last_search, cross-session RMDIR/RENAME, and handle ownership" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 600;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    // Minimal FAT12 superfloppy on B: (drv = 1): spc=1, rsvd=1, nfats=2, root_ents=64, fat_sz=2
    writeBpb(img[0..512], 1, 1, 2, 64, total_secs, 2, 0, 0, 0);
    img[512 + 0] = 0xF8;
    img[512 + 1] = 0xFF;
    img[512 + 2] = 0xFF;
    @memcpy(img[3 * 512 ..][0..512], img[512..1024]);

    var disk: TestDisk = .{ .data = img };
    test_disks = @splat(null);
    test_disks[0] = &disk;

    const MultiSessEnv = struct {
        var s1: SessionFsState = .{ .session_id = 1 };
        var s2: SessionFsState = .{ .session_id = 2 };
        var cur: ?*SessionFsState = null;

        fn provide() ?*SessionFsState {
            return cur;
        }

        fn iter(ctx: *anyopaque, visit: SessionFsVisitor) void {
            if (visit(ctx, &s1)) return;
            _ = visit(ctx, &s2);
        }
    };
    MultiSessEnv.s1 = .{ .session_id = 1 };
    MultiSessEnv.s2 = .{ .session_id = 2 };
    MultiSessEnv.cur = &MultiSessEnv.s1;

    reset();
    setBlockOps(.{
        .readSectors = mockReadSectors,
        .writeSectors = mockWriteSectors,
        .flush = mockFlush,
        .sectorCount = mockSectorCount,
        .sectorSize = mockSectorSize,
        .isReadOnly = mockIsReadOnly,
    });
    setSessionFsProvider(MultiSessEnv.provide);
    setSessionFsIter(MultiSessEnv.iter);
    defer {
        setSessionFsProvider(null);
        setSessionFsIter(null);
        resetBlockOps();
    }

    configureDrive(1, 0, 0); // B:

    // Create shared file in root plus DIR1 (A1.TXT, A2.TXT) and DIR2 (B1.TXT, B2.TXT).
    var shared_fcb = makeFcb(2, "SHARED  TXT");
    try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &shared_fcb));
    var dma_init: [128]u8 = @splat('0');
    try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &shared_fcb, &dma_init));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &shared_fcb));

    try std.testing.expectEqual(@as(u8, 0), try fatdirMkdir(1, "DIR1"));
    try std.testing.expectEqual(@as(u8, 0), try fatdirMkdir(1, "DIR2"));

    try std.testing.expectEqual(@as(u8, 0), try chdir(1, "DIR1"));
    for ([_]*const [11]u8{ "A1      TXT", "A2      TXT" }) |nm| {
        var f = makeFcb(2, nm);
        try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &f));
        try std.testing.expectEqual(@as(u8, 0), try fClose(1, &f));
    }

    // Session 2 starts at root while Session 1 is in \DIR1.
    MultiSessEnv.cur = &MultiSessEnv.s2;
    var cwd_buf: [124]u8 = undefined;
    _ = try getcwdInfo(1, &cwd_buf);
    try std.testing.expectEqualStrings("\\", std.mem.sliceTo(&cwd_buf, 0));

    // Session 2 CDs into DIR2 and creates B1.TXT, B2.TXT.
    try std.testing.expectEqual(@as(u8, 0), try chdir(1, "DIR2"));
    _ = try getcwdInfo(1, &cwd_buf);
    try std.testing.expectEqualStrings("\\DIR2", std.mem.sliceTo(&cwd_buf, 0));
    for ([_]*const [11]u8{ "B1      TXT", "B2      TXT" }) |nm| {
        var f = makeFcb(2, nm);
        try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &f));
        try std.testing.expectEqual(@as(u8, 0), try fClose(1, &f));
    }

    // Session 1's CWD on B: is still \DIR1.
    MultiSessEnv.cur = &MultiSessEnv.s1;
    _ = try getcwdInfo(1, &cwd_buf);
    try std.testing.expectEqualStrings("\\DIR1", std.mem.sliceTo(&cwd_buf, 0));

    // Cross-session RMDIR refusal: Session 2 cannot RMDIR /DIR1 while Session 1 is in it.
    MultiSessEnv.cur = &MultiSessEnv.s2;
    try std.testing.expectEqual(@as(u8, 5), try fatdirRmdir(1, "/DIR1"));

    // Cross-session RENAME on directory resets Session 1's CWD to root.
    try std.testing.expectEqual(@as(u8, 0), try fatdirRename(1, "/DIR1", "/DIR1X"));
    MultiSessEnv.cur = &MultiSessEnv.s1;
    _ = try getcwdInfo(1, &cwd_buf);
    try std.testing.expectEqualStrings("\\", std.mem.sliceTo(&cwd_buf, 0));
    // Restore DIR1 and move Session 1 back into it for search & open-handle tests.
    try std.testing.expectEqual(@as(u8, 0), try fatdirRename(1, "/DIR1X", "/DIR1"));
    try std.testing.expectEqual(@as(u8, 0), try chdir(1, "/DIR1"));

    // Independent last_search across sessions (interleaved Search First / Search Next without magic FCB).
    var s1_srch = makeFcb(2, "????????TXT");
    var srch_dma: [128]u8 = undefined;
    try std.testing.expectEqual(@as(u8, 0), try fSearchAt(1, 0, &s1_srch, &srch_dma, true));
    try std.testing.expectEqualStrings("A1      ", srch_dma[1..9]);

    MultiSessEnv.cur = &MultiSessEnv.s2;
    var s2_srch = makeFcb(2, "????????TXT");
    try std.testing.expectEqual(@as(u8, 0), try fSearchAt(1, 0, &s2_srch, &srch_dma, true));
    try std.testing.expectEqualStrings("B1      ", srch_dma[1..9]);

    // Call fSearchAt next using a blank FCB (no SEARCH_MAGIC) so it relies strictly on per-session last_search.
    var blank_fcb: [36]u8 = @splat(0);
    MultiSessEnv.cur = &MultiSessEnv.s1;
    try std.testing.expectEqual(@as(u8, 0), try fSearchAt(1, 0, &blank_fcb, &srch_dma, false));
    try std.testing.expectEqualStrings("A2      ", srch_dma[1..9]);

    MultiSessEnv.cur = &MultiSessEnv.s2;
    blank_fcb = @splat(0);
    try std.testing.expectEqual(@as(u8, 0), try fSearchAt(1, 0, &blank_fcb, &srch_dma, false));
    try std.testing.expectEqualStrings("B2      ", srch_dma[1..9]);

    // Handle ownership isolation on the SAME shared file (\SHARED.TXT).
    MultiSessEnv.cur = &MultiSessEnv.s1;
    try std.testing.expectEqual(@as(u8, 0), try chdir(1, "/"));
    var fcb_s1 = makeFcb(2, "SHARED  TXT");
    fcb_s1[5] |= 0x80;
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &fcb_s1));
    var w1: [128]u8 = @splat('1');
    try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &fcb_s1, &w1));

    MultiSessEnv.cur = &MultiSessEnv.s2;
    try std.testing.expectEqual(@as(u8, 0), try chdir(1, "/"));
    var fcb_s2_prog = makeFcb(2, "SHARED  TXT");
    fcb_s2_prog[5] |= 0x80;
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &fcb_s2_prog));
    var w2: [128]u8 = @splat('2');
    fcb_s2_prog[33] = 1;
    fcb_s2_prog[34] = 0;
    fcb_s2_prog[35] = 0;
    try std.testing.expectEqual(@as(u8, 0), try fWriteRand(1, &fcb_s2_prog, &w2));

    // Also open a kernel-owned handle in Session 2.
    setKernelOpenMode(true);
    var fcb_s2_kern = makeFcb(2, "SHARED  TXT");
    fcb_s2_kern[5] |= 0x80;
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &fcb_s2_kern));
    setKernelOpenMode(false);

    try std.testing.expectEqual(@as(usize, 3), openFileCount());

    // Session 1 cannot use Session 2's handle token.
    MultiSessEnv.cur = &MultiSessEnv.s1;
    var rd: [128]u8 = undefined;
    try std.testing.expectEqual(@as(u8, 0xFF), try fReadSeq(1, &fcb_s2_prog, &rd));

    // closeProgramOpenFiles() as Session 2 closes ONLY Session 2's non-kernel handle.
    MultiSessEnv.cur = &MultiSessEnv.s2;
    closeProgramOpenFiles();
    try std.testing.expectEqual(@as(usize, 2), openFileCount());
    try std.testing.expectEqual(@as(u8, 0xFF), try fReadSeq(1, &fcb_s2_prog, &rd));
    try std.testing.expectEqual(@as(u8, 0), try fReadSeq(1, &fcb_s2_kern, &rd));
    try std.testing.expect(std.mem.allEqual(u8, &rd, '1'));

    // closeSessionOpenFiles(2) closes Session 2's remaining kernel handle, leaving Session 1 untouched.
    closeSessionOpenFiles(2);
    try std.testing.expectEqual(@as(usize, 1), openFileCount());
    try std.testing.expectEqual(@as(u8, 0xFF), try fReadSeq(1, &fcb_s2_kern, &rd));

    MultiSessEnv.cur = &MultiSessEnv.s1;
    fcb_s1[33] = 0;
    fcb_s1[34] = 0;
    fcb_s1[35] = 0;
    try std.testing.expectEqual(@as(u8, 0), try fReadRand(1, &fcb_s1, &rd));
    try std.testing.expect(std.mem.allEqual(u8, &rd, '1'));
    fcb_s1[33] = 1;
    try std.testing.expectEqual(@as(u8, 0), try fReadRand(1, &fcb_s1, &rd));
    try std.testing.expect(std.mem.allEqual(u8, &rd, '2'));
    var w3: [128]u8 = @splat('3');
    fcb_s1[33] = 2;
    try std.testing.expectEqual(@as(u8, 0), try fWriteRand(1, &fcb_s1, &w3));
    fcb_s1[5] &= 0x7F;
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &fcb_s1));
    try std.testing.expectEqual(@as(usize, 0), openFileCount());
}

test "fat_fs C-42/C-43 multi-session record locking, conflict code 8, unlock split, and session close" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 600;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    writeBpb(img[0..512], 1, 1, 2, 64, total_secs, 2, 0, 0, 0);
    img[512 + 0] = 0xF8;
    img[512 + 1] = 0xFF;
    img[512 + 2] = 0xFF;
    @memcpy(img[3 * 512 ..][0..512], img[512..1024]);

    var disk: TestDisk = .{ .data = img };
    test_disks = @splat(null);
    test_disks[0] = &disk;

    const LockEnv = struct {
        var s1: SessionFsState = .{ .session_id = 1 };
        var s2: SessionFsState = .{ .session_id = 2 };
        var s3: SessionFsState = .{ .session_id = 3 };
        var cur: ?*SessionFsState = null;

        fn provide() ?*SessionFsState {
            return cur;
        }

        fn iter(ctx: *anyopaque, visit: SessionFsVisitor) void {
            if (visit(ctx, &s1)) return;
            if (visit(ctx, &s2)) return;
            _ = visit(ctx, &s3);
        }
    };
    LockEnv.s1 = .{ .session_id = 1 };
    LockEnv.s2 = .{ .session_id = 2 };
    LockEnv.s3 = .{ .session_id = 3 };
    LockEnv.cur = &LockEnv.s1;

    reset();
    setBlockOps(.{
        .readSectors = mockReadSectors,
        .writeSectors = mockWriteSectors,
        .flush = mockFlush,
        .sectorCount = mockSectorCount,
        .sectorSize = mockSectorSize,
        .isReadOnly = mockIsReadOnly,
    });
    setSessionFsProvider(LockEnv.provide);
    setSessionFsIter(LockEnv.iter);
    defer {
        setSessionFsProvider(null);
        setSessionFsIter(null);
        resetBlockOps();
    }

    configureDrive(1, 0, 0); // B:

    var f1 = makeFcb(2, "LOCK    DAT");
    try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &f1));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &f1));

    // Session 1 opens LOCK.DAT in shared mode (f5) and locks record 0 (C-42 -> 0).
    f1 = makeFcb(2, "LOCK    DAT");
    f1[5] |= 0x80;
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &f1));
    f1[33] = 0;
    f1[34] = 0;
    f1[35] = 0;
    var regs: netreq.Regs = .{ .ch = 0 };
    try fcbCall(1, 0, 0x80, 42, &regs, &f1, null, null);
    try std.testing.expectEqual(@as(u8, 0), regs.al);

    // Session 2 opens LOCK.DAT in shared mode (f5), tries C-42 on record 0 -> gets 8, locks record 1 -> gets 0.
    LockEnv.cur = &LockEnv.s2;
    var f2 = makeFcb(2, "LOCK    DAT");
    f2[5] |= 0x80;
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &f2));
    f2[33] = 0;
    regs = .{ .ch = 0 };
    try fcbCall(1, 0, 0x80, 42, &regs, &f2, null, null);
    try std.testing.expectEqual(@as(u8, 8), regs.al);

    f2[33] = 1;
    regs = .{ .ch = 0 };
    try fcbCall(1, 0, 0x80, 42, &regs, &f2, null, null);
    try std.testing.expectEqual(@as(u8, 0), regs.al);

    // closeSessionOpenFiles(2) releases Session 2's lock on record 1 while Session 1's handle & lock stay active.
    closeSessionOpenFiles(2);

    LockEnv.cur = &LockEnv.s3;
    var f3 = makeFcb(2, "LOCK    DAT");
    f3[5] |= 0x80;
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &f3));
    f3[33] = 0;
    regs = .{ .ch = 0 };
    try fcbCall(1, 0, 0x80, 42, &regs, &f3, null, null);
    try std.testing.expectEqual(@as(u8, 8), regs.al);

    f3[33] = 1;
    regs = .{ .ch = 0 };
    try fcbCall(1, 0, 0x80, 42, &regs, &f3, null, null);
    try std.testing.expectEqual(@as(u8, 0), regs.al);
    regs = .{ .ch = 0 };
    try fcbCall(1, 0, 0x80, 43, &regs, &f3, null, null);
    try std.testing.expectEqual(@as(u8, 0), regs.al);

    // Session 1 unlocks record 0 (also test range split: lock 10..12, unlock 11).
    LockEnv.cur = &LockEnv.s1;
    f1[33] = 0;
    regs = .{ .ch = 0 };
    try fcbCall(1, 0, 0x80, 43, &regs, &f1, null, null);
    try std.testing.expectEqual(@as(u8, 0), regs.al);

    f1[33] = 10;
    regs = .{ .ch = 2 }; // records 10, 11, 12
    try fcbCall(1, 0, 0x80, 42, &regs, &f1, null, null);
    try std.testing.expectEqual(@as(u8, 0), regs.al);
    f1[33] = 11;
    regs = .{ .ch = 0 }; // unlock middle record 11 -> leaves 10 and 12 locked
    try fcbCall(1, 0, 0x80, 43, &regs, &f1, null, null);
    try std.testing.expectEqual(@as(u8, 0), regs.al);

    // Session 3 now gets 0 on record 0 and record 11, and 8 on record 10 and record 12.
    LockEnv.cur = &LockEnv.s3;
    f3[33] = 0;
    regs = .{ .ch = 0 };
    try fcbCall(1, 0, 0x80, 42, &regs, &f3, null, null);
    try std.testing.expectEqual(@as(u8, 0), regs.al);

    f3[33] = 11;
    regs = .{ .ch = 0 };
    try fcbCall(1, 0, 0x80, 42, &regs, &f3, null, null);
    try std.testing.expectEqual(@as(u8, 0), regs.al);

    f3[33] = 10;
    regs = .{ .ch = 0 };
    try fcbCall(1, 0, 0x80, 42, &regs, &f3, null, null);
    try std.testing.expectEqual(@as(u8, 8), regs.al);

    f3[33] = 12;
    regs = .{ .ch = 0 };
    try fcbCall(1, 0, 0x80, 42, &regs, &f3, null, null);
    try std.testing.expectEqual(@as(u8, 8), regs.al);

    f3[5] &= 0x7F;
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &f3));
    LockEnv.cur = &LockEnv.s1;
    f1[5] &= 0x7F;
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &f1));
}

test "Point 1: multi-session open modes, wlock, cross-session DELETE/RENAME/ATTRIB refusal, and C-42 shared/write enforcement" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 600;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    writeBpb(img[0..512], 1, 1, 2, 64, total_secs, 2, 0, 0, 0);
    setFat12(img, 1, 0, 0xFF8);
    setFat12(img, 1, 1, 0xFFF);
    @memcpy(img[3 * 512 ..][0..512], img[1 * 512 ..][0..512]);

    var disk: TestDisk = .{ .data = img };
    test_disks = @splat(null);
    test_disks[0] = &disk;

    const Env = struct {
        var s1: SessionFsState = .{ .session_id = 1 };
        var s2: SessionFsState = .{ .session_id = 2 };
        var cur: ?*SessionFsState = null;

        fn provide() ?*SessionFsState {
            return cur;
        }

        fn iter(ctx: *anyopaque, visit: SessionFsVisitor) void {
            if (visit(ctx, &s1)) return;
            _ = visit(ctx, &s2);
        }
    };
    Env.s1 = .{ .session_id = 1 };
    Env.s2 = .{ .session_id = 2 };
    Env.cur = &Env.s2;

    reset();
    setBlockOps(test_block_ops);
    setSessionFsProvider(Env.provide);
    setSessionFsIter(Env.iter);
    defer {
        setSessionFsProvider(null);
        setSessionFsIter(null);
        resetBlockOps();
    }

    configureDrive(1, 0, 0); // B:

    // 1. Session 2 creates H.DAT (default COMPAT = 0x80 permissive) and writes 4 records (acquires wlock).
    var h_s2 = makeFcb(2, "H       DAT");
    try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &h_s2));
    var dma: [128]u8 = undefined;
    for (0..4) |r| {
        @memset(&dma, @truncate(0x30 + r));
        try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &h_s2, &dma));
    }

    // 2. Session 1 cross-session DELETE / RENAME / ATTRIB / fMake refusals while Session 2 holds H.DAT open.
    Env.cur = &Env.s1;
    var del_fcb = makeFcb(2, "H       DAT");
    try std.testing.expectEqual(@as(u8, 0xFF), try fDelete(1, 0, &del_fcb));

    var ren_fcb = makeFcb(2, "H       DAT");
    @memcpy(ren_fcb[17..28], "X       DAT");
    try std.testing.expectEqual(@as(u8, 0xFF), try fRename(1, 0, &ren_fcb));
    try std.testing.expectEqual(@as(u8, 5), try fatdirRename(1, "H.DAT", "X.DAT"));

    var attr_fcb = makeFcb(2, "H       DAT");
    attr_fcb[9] |= 0x80;
    try std.testing.expectEqual(@as(u8, 0xFF), try fAttrib(1, 0, &attr_fcb));

    var attr_rec: [128]u8 = @splat(0);
    @memcpy(attr_rec[0..11], "H       DAT");
    attr_rec[11] = ATTR_READ_ONLY;
    try std.testing.expectEqual(@as(u8, 5), try fatdirAttr(1, 1, &attr_rec));
    // Querying attributes (dh=0) is still allowed.
    try std.testing.expectEqual(@as(u8, 0), try fatdirAttr(1, 0, &attr_rec));

    var dup_fcb = makeFcb(2, "H       DAT");
    try std.testing.expectEqual(@as(u8, 0xFF), try fMake(1, 0, 0x80, &dup_fcb));

    // 3. Session 1 opens H.DAT in default mode (COMPAT = 0x80) -> succeeds, writes blocked with 8!
    var h_s1 = makeFcb(2, "H       DAT");
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &h_s1));
    @memset(&dma, 0x99);
    try std.testing.expectEqual(@as(u8, 8), try fWriteSeq(1, &h_s1, &dma));
    h_s1[33] = 0;
    h_s1[34] = 0;
    h_s1[35] = 0;
    try std.testing.expectEqual(@as(u8, 8), try fWriteRand(1, &h_s1, &dma));
    std.mem.writeInt(u32, h_s1[32..36], 0, .little);
    try std.testing.expectEqual(@as(u8, 8), try setLen(1, &h_s1));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &h_s1));

    // 4. Session 1 opens H.DAT with f5+f6 (exclusive, COMPAT = 0x80) -> refused with 0xFF!
    var excl_fcb = makeFcb(2, "H       DAT");
    excl_fcb[5] |= 0x80;
    excl_fcb[6] |= 0x80;
    try std.testing.expectEqual(@as(u8, 0xFF), try fOpen(1, 0, 0x80, &excl_fcb));

    // 5. Session 1 opens H.DAT read-only (f6, non-mixed COMPAT = 0x80) while Session 2 holds wlock -> 0xFF!
    var ro_fcb = makeFcb(2, "H       DAT");
    ro_fcb[6] |= 0x80;
    try std.testing.expectEqual(@as(u8, 0xFF), try fOpen(1, 0, 0x80, &ro_fcb));

    // With mixed mode (COMPAT = 0x90, f6), read-only open succeeds and reads Session 2's records!
    ro_fcb = makeFcb(2, "H       DAT");
    ro_fcb[6] |= 0x80;
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x90, &ro_fcb));
    try std.testing.expectEqual(@as(u8, 0), try fReadSeq(1, &ro_fcb, &dma));
    try std.testing.expect(std.mem.allEqual(u8, &dma, 0x30));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &ro_fcb));

    // 6. Session 2 closes H.DAT -> Session 1 can now write and delete H.DAT cleanly.
    Env.cur = &Env.s2;
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &h_s2));

    Env.cur = &Env.s1;
    h_s1 = makeFcb(2, "H       DAT");
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &h_s1));
    @memset(&dma, 0x55);
    try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &h_s1, &dma));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &h_s1));
    del_fcb = makeFcb(2, "H       DAT");
    try std.testing.expectEqual(@as(u8, 0), try fDelete(1, 0, &del_fcb));

    // 7. C-42 on non-shared (M_PERM) open returns 0 without installing a record lock;
    //    on M_SHARED (f5) open installs a record lock blocking another session's C-42 and fWriteRand with 8!
    var l_s1 = makeFcb(2, "RLOCK   DAT");
    try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &l_s1)); // M_PERM
    l_s1[33] = 0;
    var regs: netreq.Regs = .{ .ch = 0 };
    try fcbCall(1, 0, 0x80, 42, &regs, &l_s1, null, null);
    try std.testing.expectEqual(@as(u8, 0), regs.al); // no-op on M_PERM

    // Session 2 opens shared (f5) and locks record 0 -> succeeds (proving Session 1's M_PERM C-42 did NOT lock).
    Env.cur = &Env.s2;
    var l_s2 = makeFcb(2, "RLOCK   DAT");
    l_s2[5] |= 0x80; // M_SHARED
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &l_s2));
    l_s2[33] = 2;
    l_s2[32] = 99;
    regs = .{ .ch = 0 };
    try fcbCall(1, 0, 0x88, 42, &regs, &l_s2, null, null); // COMPAT bit 3 logical: CR unchanged
    try std.testing.expectEqual(@as(u8, 0), regs.al);
    try std.testing.expectEqual(@as(u8, 99), l_s2[32]);

    l_s2[33] = 0;
    regs = .{ .ch = 0 };
    try fcbCall(1, 0, 0x80, 42, &regs, &l_s2, null, null); // non-logical: CR positioned to 0
    try std.testing.expectEqual(@as(u8, 0), regs.al);
    try std.testing.expectEqual(@as(u8, 0), l_s2[32]);

    // Session 1 reopens shared (f5): C-42 on record 0 returns 8, fWriteRand on record 0 returns 8,
    // while fWriteRand on unlocked record 1 succeeds!
    Env.cur = &Env.s1;
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &l_s1));
    l_s1 = makeFcb(2, "RLOCK   DAT");
    l_s1[5] |= 0x80;
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &l_s1));
    l_s1[33] = 0;
    regs = .{ .ch = 0 };
    try fcbCall(1, 0, 0x80, 42, &regs, &l_s1, null, null);
    try std.testing.expectEqual(@as(u8, 8), regs.al);
    @memset(&dma, 0x77);
    try std.testing.expectEqual(@as(u8, 8), try fWriteRand(1, &l_s1, &dma));

    l_s1[33] = 1;
    try std.testing.expectEqual(@as(u8, 0), try fWriteRand(1, &l_s1, &dma));

    l_s1[5] &= 0x7F;
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &l_s1));
    Env.cur = &Env.s2;
    l_s2[5] &= 0x7F;
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &l_s2));
    try std.testing.expectEqual(@as(usize, 0), openFileCount());
}

test "Point 2: multi-session disk-error abort isolation (Case A healthy session survives, Case B damaged session returns 0xFF)" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 600;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    // FAT12: rsvd=1, nfats=2, fat_sz=2, root_ents=64 (4 secs) -> data starts at LBA 9 (cluster 2 = LBA 9, cluster 3 = LBA 10).
    writeBpb(img[0..512], 1, 1, 2, 64, total_secs, 2, 0, 0, 0);
    setFat12(img, 1, 0, 0xFF8);
    setFat12(img, 1, 1, 0xFFF);
    @memcpy(img[3 * 512 ..][0..512], img[1 * 512 ..][0..512]);

    var disk: TestDisk = .{ .data = img };
    test_disks = @splat(null);
    test_disks[0] = &disk;
    fault_state = .{ .disk = &disk };

    const IsoEnv = struct {
        var s1: SessionFsState = .{ .session_id = 1 };
        var s2: SessionFsState = .{ .session_id = 2 };
        var cur: ?*SessionFsState = null;

        fn provide() ?*SessionFsState {
            return cur;
        }

        fn iter(ctx: *anyopaque, visit: SessionFsVisitor) void {
            if (visit(ctx, &s1)) return;
            _ = visit(ctx, &s2);
        }
    };
    IsoEnv.s1 = .{ .session_id = 1 };
    IsoEnv.s2 = .{ .session_id = 2 };
    IsoEnv.cur = &IsoEnv.s2;

    reset();
    setBlockOps(.{
        .readSectors = FaultDiskState.readSectors,
        .writeSectors = FaultDiskState.writeSectors,
        .flush = mockFlush,
        .sectorCount = mockSectorCount,
        .sectorSize = mockSectorSize,
        .isReadOnly = mockIsReadOnly,
    });
    netreq.setDiskErrorHandler(FaultDiskState.handler);
    setSessionFsProvider(IsoEnv.provide);
    setSessionFsIter(IsoEnv.iter);
    defer {
        setSessionFsProvider(null);
        setSessionFsIter(null);
        netreq.setDiskErrorHandler(null);
        resetBlockOps();
    }

    configureDrive(1, 0, 0); // B:

    // --- Case A: Session 1's sector fails, Session 2's sectors are healthy ---
    // Session 2 creates H.DAT (cluster 2 = LBA 9) and writes 4 records (dirty in cache).
    var h_fcb = makeFcb(2, "H       DAT");
    try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &h_fcb));
    var dma: [128]u8 = undefined;
    for (0..4) |r| {
        @memset(&dma, @truncate(0x10 + r));
        try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &h_fcb, &dma));
    }

    // Session 1 creates KEEP.BIN and writes 1 record (cluster 3 = LBA 10).
    IsoEnv.cur = &IsoEnv.s1;
    var k_fcb = makeFcb(2, "KEEP    BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &k_fcb));
    @memset(&dma, 0xAA);
    try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &k_fcb, &dma));

    // Fail writes on KEEP.BIN's data sector (LBA 10) and abort ('A') during Session 1's fClose.
    fault_state.write_fail_lba = 10;
    fault_state.write_fail_remaining = 100;
    fault_state.next_choice = 'A';
    fault_state.prompt_calls = 0;
    try std.testing.expectError(error.ServerAbort, fClose(1, &k_fcb));
    try std.testing.expectEqual(@as(usize, 1), fault_state.prompt_calls);
    closeProgramOpenFiles(); // cleanup Session 1's aborted handle without touching Session 2

    // Session 2's H.DAT must NOT be damaged: write 4 more records returning 0, close returning 0,
    // and verify all 8 records read back intact!
    fault_state.write_fail_lba = null;
    fault_state.write_fail_remaining = 0;
    IsoEnv.cur = &IsoEnv.s2;
    for (4..8) |r| {
        @memset(&dma, @truncate(0x10 + r));
        try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &h_fcb, &dma));
    }
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &h_fcb));

    var chk = makeFcb(2, "H       DAT");
    try std.testing.expectEqual(@as(u8, 0), try openLen(1, 0, 0x80, &chk));
    try std.testing.expectEqual(@as(u32, 8 * 128), std.mem.readInt(u32, chk[32..36], .little));
    chk[32] = 0;
    for (0..8) |r| {
        try std.testing.expectEqual(@as(u8, 0), try fReadSeq(1, &chk, &dma));
        try std.testing.expect(std.mem.allEqual(u8, &dma, @truncate(0x10 + r)));
    }
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &chk));

    // --- Case B: Session 2's own dirty sector fails when flushed on handoff ---
    var h2_fcb = makeFcb(2, "H2      DAT");
    try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &h2_fcb));
    for (0..4) |r| {
        @memset(&dma, @truncate(0x50 + r));
        try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &h2_fcb, &dma));
    }
    const h2_clus = shared_files[open_handles[h2_fcb[18]].shared_idx].first_cluster;
    const h2_lba: u64 = 9 + (h2_clus - 2);

    // Arm write failure on Session 2's dirty data sector, then switch to Session 1 and mutate.
    fault_state.write_fail_lba = h2_lba;
    fault_state.write_fail_remaining = 100;
    fault_state.prompt_calls = 0;
    IsoEnv.cur = &IsoEnv.s1;
    var s1_fcb = makeFcb(2, "S1OK    BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &s1_fcb));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &s1_fcb));
    // Non-interactive handoff flush must NOT prompt on Session 1's console!
    try std.testing.expectEqual(@as(usize, 0), fault_state.prompt_calls);

    fault_state.write_fail_lba = null;
    fault_state.write_fail_remaining = 0;

    // Session 2's damaged handle must return 0xFF on fWriteSeq, fReadSeq, fWriteRand, fReadRand, setLen, AND fClose!
    IsoEnv.cur = &IsoEnv.s2;
    try std.testing.expectEqual(@as(u8, 0xFF), try fWriteSeq(1, &h2_fcb, &dma));
    try std.testing.expectEqual(@as(u8, 0xFF), try fReadSeq(1, &h2_fcb, &dma));
    h2_fcb[33] = 0;
    h2_fcb[34] = 0;
    h2_fcb[35] = 0;
    try std.testing.expectEqual(@as(u8, 0xFF), try fWriteRand(1, &h2_fcb, &dma));
    try std.testing.expectEqual(@as(u8, 0xFF), try fReadRand(1, &h2_fcb, &dma));
    std.mem.writeInt(u32, h2_fcb[32..36], 0, .little);
    try std.testing.expectEqual(@as(u8, 0xFF), try setLen(1, &h2_fcb));
    try std.testing.expectEqual(@as(u8, 0xFF), try fClose(1, &h2_fcb));
    try std.testing.expectEqual(@as(usize, 0), openFileCount());
}

test "power-loss invariant: FAT16 >256-cluster writes never point to free clusters or flush dir early (1 and 2 sessions)" {
    const alloc = std.testing.allocator;
    const fat0_start: u64 = 1;
    const fat_size_sectors: u64 = 17;
    const num_fats: u8 = 2;
    const root_ent_cnt: u16 = 128;
    const root_start_lba: u64 = fat0_start + num_fats * fat_size_sectors; // 35
    const root_secs: u64 = (@as(u64, root_ent_cnt) * 32) / 512; // 8
    const data_start_lba: u64 = root_start_lba + root_secs; // 43
    const cluster_count: u32 = 4200;
    const total_secs: usize = @intCast(data_start_lba + cluster_count); // 4243

    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    writeBpb(img[0..512], 1, 1, num_fats, root_ent_cnt, @intCast(total_secs), @intCast(fat_size_sectors), 0, 0, 0);
    setFat16(img, fat0_start, 0, 0xFFF8);
    setFat16(img, fat0_start, 1, 0xFFFF);
    setFat16(img, fat0_start + fat_size_sectors, 0, 0xFFF8);
    setFat16(img, fat0_start + fat_size_sectors, 1, 0xFFFF);

    const Verifier = struct {
        var disk_img: []u8 = &.{};
        var root_writes: usize = 0;
        var fat0_writes: usize = 0;
        var link_to_free_violations: usize = 0;
        var fail_all_writes: bool = false;

        fn resetState(data: []u8) void {
            disk_img = data;
            root_writes = 0;
            fat0_writes = 0;
            link_to_free_violations = 0;
            fail_all_writes = false;
        }

        fn readSectors(dev_idx: usize, lba: u64, count: usize, buf: []u8) blkdev.Error!void {
            return mockReadSectors(dev_idx, lba, count, buf);
        }

        fn writeSectors(dev_idx: usize, lba: u64, count: usize, buf: []const u8) blkdev.Error!void {
            if (fail_all_writes) return error.IoError;
            try mockWriteSectors(dev_idx, lba, count, buf);
            for (0..count) |s| {
                const cur_lba = lba + s;
                if (cur_lba == root_start_lba) {
                    root_writes += 1;
                }
                if (cur_lba >= fat0_start and cur_lba < fat0_start + fat_size_sectors) {
                    fat0_writes += 1;
                    for (2..cluster_count + 2) |c| {
                        const off: usize = @intCast(fat0_start * 512 + @as(u64, c) * 2);
                        const val = std.mem.readInt(u16, disk_img[off..][0..2], .little);
                        if (val >= 2 and val < cluster_count + 2) {
                            const target_off: usize = @intCast(fat0_start * 512 + @as(u64, val) * 2);
                            const target_val = std.mem.readInt(u16, disk_img[target_off..][0..2], .little);
                            if (target_val == 0) {
                                link_to_free_violations += 1;
                            }
                        }
                    }
                }
            }
        }

        fn chainLength(start_cluster: u32) !u32 {
            var cur = start_cluster;
            var len: u32 = 0;
            while (true) {
                try std.testing.expect(cur >= 2 and cur < cluster_count + 2);
                len += 1;
                try std.testing.expect(len <= cluster_count);
                const off: usize = @intCast(fat0_start * 512 + @as(u64, cur) * 2);
                const next = std.mem.readInt(u16, disk_img[off..][0..2], .little);
                try std.testing.expect(next != 0);
                if (next >= 0xFFF8) return len;
                cur = next;
            }
        }
    };

    const PwrEnv = struct {
        var s1: SessionFsState = .{ .session_id = 1 };
        var s2: SessionFsState = .{ .session_id = 2 };
        var cur: ?*SessionFsState = null;

        fn provide() ?*SessionFsState {
            return cur;
        }

        fn iter(ctx: *anyopaque, visit: SessionFsVisitor) void {
            if (visit(ctx, &s1)) return;
            _ = visit(ctx, &s2);
        }
    };
    PwrEnv.s1 = .{ .session_id = 1 };
    PwrEnv.s2 = .{ .session_id = 2 };
    PwrEnv.cur = &PwrEnv.s1;

    var disk: TestDisk = .{ .data = img };
    test_disks = @splat(null);
    test_disks[0] = &disk;
    fault_state = .{ .disk = &disk };
    Verifier.resetState(img);

    reset();
    setBlockOps(.{
        .readSectors = Verifier.readSectors,
        .writeSectors = Verifier.writeSectors,
        .flush = mockFlush,
        .sectorCount = mockSectorCount,
        .sectorSize = mockSectorSize,
        .isReadOnly = mockIsReadOnly,
    });
    netreq.setDiskErrorHandler(FaultDiskState.handler);
    setSessionFsProvider(PwrEnv.provide);
    setSessionFsIter(PwrEnv.iter);
    defer {
        setSessionFsProvider(null);
        setSessionFsIter(null);
        netreq.setDiskErrorHandler(null);
        resetBlockOps();
    }

    configureDrive(0, 0, 0);

    // --- Part A: Single session >256-cluster write ---
    var big1 = makeFcb(1, "BIG     BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(0, 0, 0x80, &big1));

    const root_off: usize = @intCast(root_start_lba * 512);
    try std.testing.expectEqualStrings("BIG     BIN", img[root_off .. root_off + 11]);
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, img[root_off + 26 ..][0..2], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, img[root_off + 28 ..][0..4], .little));

    Verifier.root_writes = 0;
    Verifier.fat0_writes = 0;
    var dma: [128]u8 = undefined;
    for (0..1120) |r| {
        @memset(&dma, @truncate(r));
        try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(0, &big1, &dma));
    }

    // Before fClose, dir entry must NOT have been prematurely flushed during FAT sector eviction.
    try std.testing.expectEqual(@as(usize, 0), Verifier.root_writes);
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, img[root_off + 26 ..][0..2], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, img[root_off + 28 ..][0..4], .little));
    try std.testing.expect(Verifier.fat0_writes > 0);
    try std.testing.expectEqual(@as(usize, 0), Verifier.link_to_free_violations);

    try std.testing.expectEqual(@as(u8, 0), try fClose(0, &big1));
    const big1_clus = std.mem.readInt(u16, img[root_off + 26 ..][0..2], .little);
    const big1_size = std.mem.readInt(u32, img[root_off + 28 ..][0..4], .little);
    try std.testing.expect(big1_clus >= 2);
    try std.testing.expectEqual(@as(u32, 1120 * 128), big1_size);
    try std.testing.expectEqual(@as(u32, 280), try Verifier.chainLength(big1_clus));
    try std.testing.expectEqual(@as(usize, 0), Verifier.link_to_free_violations);

    // --- Part B: Two sessions (dir entry flushed on session handoff, then >256 more clusters written) ---
    PwrEnv.cur = &PwrEnv.s2;
    var big2 = makeFcb(1, "BIG2    BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(0, 0, 0x80, &big2));
    for (0..80) |r| {
        @memset(&dma, @truncate(0x40 + r));
        try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(0, &big2, &dma));
    }

    // Session 1 creates SMALL.TXT -> prepareSessionMutate flushes BIG2.BIN's dir entry to disk!
    PwrEnv.cur = &PwrEnv.s1;
    var small = makeFcb(1, "SMALL   TXT");
    try std.testing.expectEqual(@as(u8, 0), try fMake(0, 0, 0x80, &small));

    const ent2_off = root_off + 32;
    try std.testing.expectEqualStrings("BIG2    BIN", img[ent2_off .. ent2_off + 11]);
    const big2_clus_mid = std.mem.readInt(u16, img[ent2_off + 26 ..][0..2], .little);
    try std.testing.expect(big2_clus_mid >= 2);
    try std.testing.expectEqual(@as(u32, 80 * 128), std.mem.readInt(u32, img[ent2_off + 28 ..][0..4], .little));

    // Session 2 writes 280 more clusters crossing FAT sector boundaries with BIG2.BIN dir entry already on disk.
    PwrEnv.cur = &PwrEnv.s2;
    for (80..1200) |r| {
        @memset(&dma, @truncate(0x40 + r));
        try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(0, &big2, &dma));
    }
    try std.testing.expectEqual(@as(usize, 0), Verifier.link_to_free_violations);

    PwrEnv.cur = &PwrEnv.s1;
    try std.testing.expectEqual(@as(u8, 0), try fClose(0, &small));
    PwrEnv.cur = &PwrEnv.s2;
    try std.testing.expectEqual(@as(u8, 0), try fClose(0, &big2));

    const big2_clus = std.mem.readInt(u16, img[ent2_off + 26 ..][0..2], .little);
    const big2_size = std.mem.readInt(u32, img[ent2_off + 28 ..][0..4], .little);
    try std.testing.expectEqual(@as(u32, 1200 * 128), big2_size);
    try std.testing.expectEqual(@as(u32, 300), try Verifier.chainLength(big2_clus));
    const ent3_off = root_off + 64;
    try std.testing.expectEqualStrings("SMALL   TXT", img[ent3_off .. ent3_off + 11]);
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, img[ent3_off + 26 ..][0..2], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, img[ent3_off + 28 ..][0..4], .little));
    try std.testing.expectEqual(@as(usize, 0), Verifier.link_to_free_violations);

    // --- Part C: Interactive prompt preserved on own-session eviction during getFatSectorSlot(..., false) ---
    PwrEnv.cur = &PwrEnv.s1;
    invalidateCache();
    for (0..CACHE_SLOTS) |i| {
        const slot = try getSectorMut(0, 0, data_start_lba + 2000 + i);
        @memset(&slot.data, @truncate(0xA0 + i));
        markDirty(slot, .data);
    }
    for (&sector_cache) |slot| {
        try std.testing.expect(slot.valid and slot.dirty and slot.owner_session == 1);
    }

    const vol = switch (drives[0].mount) {
        .mounted => |v| v,
        .unprobed => unreachable,
    };
    Verifier.fail_all_writes = true;
    fault_state.next_choice = 'A';
    fault_state.prompt_calls = 0;
    try std.testing.expectError(error.ServerAbort, getFatSectorSlot(&vol, 15, false));
    try std.testing.expect(fault_state.prompt_calls > 0);
    Verifier.fail_all_writes = false;
    try std.testing.expectEqual(@as(usize, 0), openFileCount());
}

test "hasOpenFilesOnDrive/Device, invalidateDrive/Device, and localDriveGeom" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 600;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    img[0] = 0xEB;
    img[1] = 0x58;
    img[2] = 0x90;
    std.mem.writeInt(u16, img[11..13], 512, .little);
    img[13] = 1;
    std.mem.writeInt(u16, img[14..16], 1, .little);
    img[16] = 2;
    std.mem.writeInt(u16, img[17..19], 64, .little);
    std.mem.writeInt(u16, img[19..21], total_secs, .little);
    img[21] = 0xF8;
    std.mem.writeInt(u16, img[22..24], 2, .little);
    img[510] = 0x55;
    img[511] = 0xAA;
    img[512 + 0] = 0xF8;
    img[512 + 1] = 0xFF;
    img[512 + 2] = 0xFF;
    @memcpy(img[3 * 512 ..][0..512], img[512..1024]);

    const Mock = struct {
        var data: []u8 = &.{};
        fn read(_: usize, lba: u64, count: usize, buf: []u8) blkdev.Error!void {
            const off: usize = @intCast(lba * 512);
            @memcpy(buf, data[off .. off + count * 512]);
        }
        fn write(_: usize, lba: u64, count: usize, buf: []const u8) blkdev.Error!void {
            const off: usize = @intCast(lba * 512);
            @memcpy(data[off .. off + count * 512], buf);
        }
        fn flush(_: usize) blkdev.Error!void {}
        fn secCount(_: usize) u64 {
            return data.len / 512;
        }
        fn secSize(_: usize) u32 {
            return 512;
        }
        fn isRo(_: usize) bool {
            return false;
        }
    };
    Mock.data = img;

    reset();
    setBlockOps(.{
        .readSectors = Mock.read,
        .writeSectors = Mock.write,
        .flush = Mock.flush,
        .sectorCount = Mock.secCount,
        .sectorSize = Mock.secSize,
        .isReadOnly = Mock.isRo,
    });
    defer {
        reset();
        resetBlockOps();
    }

    configureDrive(0, 0, 0);
    configureDrive(1, 0, 0);
    try std.testing.expect(localDriveGeom(2) == null);

    const g0_unprobed = localDriveGeom(0).?;
    try std.testing.expect(!g0_unprobed.is_mounted);
    try std.testing.expect(!g0_unprobed.busy);

    try std.testing.expectEqual(@as(u8, 0), try fatdirMkdir(0, "SUB"));
    try std.testing.expectEqual(@as(u8, 0), try chdir(0, "SUB"));
    var cwd_buf: [124]u8 = @splat(0);
    try std.testing.expectEqual(@as(u8, 0), (try getcwdInfo(0, &cwd_buf)).al);
    try std.testing.expectEqualStrings("\\SUB", cwd_buf[0..4]);

    const g0_mounted = localDriveGeom(0).?;
    try std.testing.expect(g0_mounted.is_mounted);
    try std.testing.expectEqual(@as(u8, 12), g0_mounted.fat_type);
    try std.testing.expectEqual(@as(u64, total_secs), g0_mounted.part_sectors);

    var fcb: [36]u8 = @splat(0);
    fcb[0] = 1; // A:
    @memcpy(fcb[1..12], "TEST    BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(0, 0, 0x80, &fcb));

    try std.testing.expect(hasOpenFilesOnDrive(0));
    try std.testing.expect(!hasOpenFilesOnDrive(1));
    try std.testing.expect(hasOpenFilesOnDevice(0));
    try std.testing.expect(!hasOpenFilesOnDevice(1));
    try std.testing.expect(localDriveGeom(0).?.busy);

    // Refuses invalidation while open
    try std.testing.expect(!invalidateDrive(0));
    try std.testing.expect(!invalidateDevice(0));

    try std.testing.expectEqual(@as(u8, 0), try fClose(0, &fcb));
    try std.testing.expect(!hasOpenFilesOnDrive(0));
    try std.testing.expect(!hasOpenFilesOnDevice(0));

    // Succeeds after close and resets CWD to root
    try std.testing.expect(invalidateDrive(0));
    try std.testing.expect(!localDriveGeom(0).?.is_mounted);
    @memset(&cwd_buf, 0);
    try std.testing.expectEqual(@as(u8, 0), (try getcwdInfo(0, &cwd_buf)).al);
    try std.testing.expectEqualStrings("\\", cwd_buf[0..1]);

    // invalidateDevice resets both drives on dev 0
    _ = localDriveGeom(1);
    try std.testing.expectEqual(@as(u8, 0), try chdir(1, "SUB"));
    try std.testing.expect(invalidateDevice(0));
    try std.testing.expect(!localDriveGeom(0).?.is_mounted);
    try std.testing.expect(!localDriveGeom(1).?.is_mounted);
    @memset(&cwd_buf, 0);
    try std.testing.expectEqual(@as(u8, 0), (try getcwdInfo(1, &cwd_buf)).al);
    try std.testing.expectEqualStrings("\\", cwd_buf[0..1]);
}

test "partition-overlap detection across drive aliases, missing-disk hw_ro, and T-25 drive locking" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 1220;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    // MBR at LBA 0 with Partition 1 [2..602) and Partition 2 [602..1202)
    var mbr: MbrSector = std.mem.zeroes(MbrSector);
    mbr.partitions[0] = .{
        .boot_ind = 0x00,
        .chs_start = .{ 0, 0, 0 },
        .part_type = 0x01, // FAT12
        .chs_end = .{ 0, 0, 0 },
        .start_lba = std.mem.nativeToLittle(u32, 2),
        .sector_count = std.mem.nativeToLittle(u32, 600),
    };
    mbr.partitions[1] = .{
        .boot_ind = 0x00,
        .chs_start = .{ 0, 0, 0 },
        .part_type = 0x01, // FAT12
        .chs_end = .{ 0, 0, 0 },
        .start_lba = std.mem.nativeToLittle(u32, 602),
        .sector_count = std.mem.nativeToLittle(u32, 600),
    };
    mbr.signature = std.mem.nativeToLittle(u16, 0xAA55);
    @memcpy(img[0..512], std.mem.asBytes(&mbr));

    const formatFat12Part = struct {
        fn initPart(buf: []u8, base_lba: usize) void {
            const p = buf[base_lba * 512 ..];
            writeBpb(p[0..512], 1, 1, 2, 64, 600, 2, 0, 0, 0);
            p[512 + 0] = 0xF8;
            p[512 + 1] = 0xFF;
            p[512 + 2] = 0xFF;
            @memcpy(p[3 * 512 ..][0..512], p[512..1024]);
        }
    }.initPart;
    formatFat12Part(img, 2);
    formatFat12Part(img, 602);

    var disk: TestDisk = .{ .data = img };
    test_disks = @splat(null);
    test_disks[0] = &disk;

    const SessEnv = struct {
        var s1: SessionFsState = .{ .session_id = 1 };
        var s2: SessionFsState = .{ .session_id = 2 };
        var cur: *SessionFsState = undefined;
        fn get() ?*SessionFsState {
            return cur;
        }
    };
    SessEnv.s1 = .{ .session_id = 1 };
    SessEnv.s2 = .{ .session_id = 2 };
    SessEnv.cur = &SessEnv.s1;

    reset();
    setBlockOps(test_block_ops);
    setSessionFsProvider(SessEnv.get);
    defer {
        setSessionFsProvider(null);
        reset();
        resetBlockOps();
        test_disks = @splat(null);
    }

    // B: (1) = dev 0 part_sel 0 (auto -> Partition 1), C: (2) = dev 0 part_sel 2, D: (3) = dev 0 part_sel 1
    // E: (4) = missing dev 1
    configureDrive(1, 0, 0);
    configureDrive(2, 0, 2);
    configureDrive(3, 0, 1);
    configureDrive(4, 1, 0);

    // Missing disk must report hw_ro = false (not true)
    const g_missing = localDriveGeom(4).?;
    try std.testing.expect(!g_missing.is_mounted);
    try std.testing.expect(!g_missing.hw_ro);

    // Overlap checks: B: (1) overlaps D: (3), neither overlaps C: (2)
    try std.testing.expect(drivesOverlap(1, 3));
    try std.testing.expect(drivesOverlap(3, 1));
    try std.testing.expect(!drivesOverlap(1, 2));
    try std.testing.expect(!drivesOverlap(3, 2));

    // Open file on D: (3) -> B: (1) sees overlapping open file, refuses lock and invalidation
    var d_fcb = makeFcb(4, "HOLD    BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(3, 0, 0x80, &d_fcb));
    try std.testing.expect(hasOpenFilesOnOverlappingDrives(1));
    try std.testing.expect(!hasOpenFilesOnOverlappingDrives(2));
    try std.testing.expectEqual(@as(u8, 0xFF), lockDrive(1, true));
    try std.testing.expect(!invalidateDrive(1));

    // Close D: -> lockDrive(B, true) locks BOTH B: and D:
    try std.testing.expectEqual(@as(u8, 0), try fClose(3, &d_fcb));
    try std.testing.expectEqual(@as(u8, 0), lockDrive(1, true));

    // Session 2 is blocked on BOTH B: (1) and D: (3), but NOT C: (2)
    SessEnv.cur = &SessEnv.s2;
    try std.testing.expect(isDriveLockedByOther(1));
    try std.testing.expect(isDriveLockedByOther(3));
    try std.testing.expect(!isDriveLockedByOther(2));
    try std.testing.expect(localDriveGeom(1).?.busy);
    try std.testing.expect(localDriveGeom(3).?.busy);
    try std.testing.expect(!localDriveGeom(2).?.busy);

    var b_fcb = makeFcb(2, "FAIL    BIN");
    var d_fcb2 = makeFcb(4, "FAIL2   BIN");
    var dma: [128]u8 = @splat(0);
    var rec: [128]u8 = @splat(0);
    rec[2] = 0x17;
    @memset(rec[3..14], '?');
    try std.testing.expectEqual(@as(u8, 0xFF), try fOpen(1, 0, 0x80, &b_fcb));
    try std.testing.expectEqual(@as(u8, 0xFF), try fMake(1, 0, 0x80, &b_fcb));
    try std.testing.expectEqual(@as(u8, 0xFF), try fSearchAt(1, 0, &b_fcb, &dma, true));
    try std.testing.expectEqual(@as(u8, 5), try fatdirFind(1, &rec));
    try std.testing.expectEqual(@as(u8, 0xFF), try fOpen(3, 0, 0x80, &d_fcb2));
    try std.testing.expectEqual(@as(u8, 0xFF), try fMake(3, 0, 0x80, &d_fcb2));
    try std.testing.expectEqual(@as(u8, 0xFF), try fSearchAt(3, 0, &d_fcb2, &dma, true));
    try std.testing.expectEqual(@as(u8, 5), try fatdirFind(3, &rec));
    try std.testing.expectError(error.DriveLocked, allocInfo(1));
    try std.testing.expectError(error.DriveLocked, allocInfo(3));
    try std.testing.expectEqual(@as(u8, 0xFF), lockDrive(3, true));
    try std.testing.expectEqual(@as(u8, 0xFF), lockDrive(1, false));

    // Non-overlapping C: (2) works in Session 2 while B:/D: is locked by Session 1
    var c_fcb = makeFcb(3, "PART2   BIN");
    try std.testing.expectEqual(@as(u8, 0), try fMake(2, 0, 0x80, &c_fcb));
    try std.testing.expectEqual(@as(u8, 0), try fClose(2, &c_fcb));
    var rec_c: [128]u8 = @splat(0);
    rec_c[2] = 0x17;
    @memset(rec_c[3..14], '?');
    try std.testing.expectEqual(@as(u8, 0), try fatdirFind(2, &rec_c));

    // Session 1: invalidateDrive(B) unmounts BOTH B: and D:, leaving C: mounted
    SessEnv.cur = &SessEnv.s1;
    try std.testing.expectEqual(@as(u8, 0xFF), try fOpen(1, 0, 0x80, &b_fcb)); // mounts B:
    try std.testing.expectEqual(@as(u8, 0xFF), try fOpen(3, 0, 0x80, &d_fcb2)); // mounts D:
    try std.testing.expectEqual(@as(u8, 0), try fOpen(2, 0, 0x80, &c_fcb)); // mounts C:
    try std.testing.expectEqual(@as(u8, 0), try fClose(2, &c_fcb));
    try std.testing.expect(localDriveGeom(1).?.is_mounted);
    try std.testing.expect(localDriveGeom(3).?.is_mounted);
    try std.testing.expect(localDriveGeom(2).?.is_mounted);
    try std.testing.expect(invalidateDrive(1));
    try std.testing.expect(!localDriveGeom(1).?.is_mounted);
    try std.testing.expect(!localDriveGeom(3).?.is_mounted);
    try std.testing.expect(localDriveGeom(2).?.is_mounted);

    // unlockSessionDrives(1) releases both B: and D:
    unlockSessionDrives(1);
    SessEnv.cur = &SessEnv.s2;
    try std.testing.expect(!isDriveLockedByOther(1));
    try std.testing.expect(!isDriveLockedByOther(3));
    try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &b_fcb));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &b_fcb));
    var rec_d: [128]u8 = @splat(0);
    rec_d[2] = 0x17;
    @memset(rec_d[3..14], '?');
    try std.testing.expectEqual(@as(u8, 0), try fatdirFind(3, &rec_d));

    // T-26 flushBuffers(0x80) refuses when open file exists on drive or overlapping alias
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &b_fcb));
    try std.testing.expectEqual(@as(u8, 0xFF), flushBuffers(1, 0x80));
    try std.testing.expectEqual(@as(u8, 0), flushBuffers(1, 0x00)); // flush-only succeeds while open
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &b_fcb));

    // T-26 flushBuffers(0x80) succeeds when idle and unmounts both B: and overlapping alias D:
    try std.testing.expect(localDriveGeom(1).?.is_mounted);
    try std.testing.expectEqual(@as(u8, 0), flushBuffers(1, 0x80));
    try std.testing.expect(!localDriveGeom(1).?.is_mounted);
    try std.testing.expect(!localDriveGeom(3).?.is_mounted);
}

test "another medium: open files are damaged, nothing of the old one is written to it" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 600;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);
    writeBpb(img[0..512], 1, 1, 2, 64, total_secs, 2, 0, 0, 0);
    setFat12(img, 1, 0, 0xFF8);
    setFat12(img, 1, 1, 0xFFF);
    @memcpy(img[3 * 512 ..][0 .. 2 * 512], img[1 * 512 ..][0 .. 2 * 512]);
    const fresh = try alloc.dupe(u8, img);
    defer alloc.free(fresh);

    var old: TestDisk = .{ .data = img };
    var new: TestDisk = .{ .data = fresh };
    test_disks = @splat(null);
    test_disks[0] = &old;
    reset();
    setBlockOps(test_block_ops);
    defer {
        test_disks = @splat(null);
        reset();
        resetBlockOps();
    }
    configureDrive(1, 0, 0);

    var fcb = makeFcb(2, "OLD     DAT");
    try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &fcb));
    var dma: [128]u8 = @splat(0x5A);
    try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &fcb, &dma));

    // Out, and another one in. The file is the first on both.
    test_disks[0] = &new;
    mediaChanged(0);
    var fcb2 = makeFcb(2, "NEW     DAT");
    try std.testing.expectEqual(@as(u8, 0), try fMake(1, 0, 0x80, &fcb2));
    @memset(&dma, 0xC3);
    try std.testing.expectEqual(@as(u8, 0), try fWriteSeq(1, &fcb2, &dma));
    try std.testing.expectEqual(@as(u8, 0xFF), try fWriteSeq(1, &fcb, &dma));
    try std.testing.expectEqual(@as(u8, 0xFF), try fClose(1, &fcb));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &fcb2));
    try std.testing.expectEqual(@as(usize, 0), openFileCount());
    try std.testing.expect(std.mem.indexOf(u8, fresh, "OLD     DAT") == null);
    try std.testing.expect(std.mem.indexOf(u8, fresh, "NEW     DAT") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, fresh, 0x5A) == null);

    // Out, and nothing in: closing doesn't ask for the medium.
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, 0x80, &fcb2));
    test_disks[0] = null;
    mediaChanged(0);
    try std.testing.expectEqual(@as(u8, 0xFF), try fClose(1, &fcb2));
}

/// Two sessions and a FAT12 disk of 300 KB with clusters of one sector, for the tests by path.
const PathTest = struct {
    const SECTORS = 600;
    const ROOT_ENTRIES = 64;
    var s1: SessionFsState = undefined;
    var s2: SessionFsState = undefined;
    var cur: *SessionFsState = undefined;
    var seconds: u64 = 0;
    var short: [MAX_SHORT_UTF8]u8 = undefined;
    var name: [MAX_NAME_UTF8]u8 = undefined;
    const buf: NameBuffer = .{ .short = &short, .name = &name };

    fn provide() ?*SessionFsState {
        return cur;
    }
    fn iter(ctx: *anyopaque, visit: SessionFsVisitor) void {
        if (!visit(ctx, &s1)) _ = visit(ctx, &s2);
    }
    fn uptime() u64 {
        return seconds;
    }

    fn format(img: []u8) void {
        @memset(img, 0);
        writeBpb(img[0..512], 1, 1, 2, ROOT_ENTRIES, SECTORS, 2, 0, 0, 0);
        setFat12(img, 1, 0, 0xFF8);
        setFat12(img, 1, 1, 0xFFF);
        @memcpy(img[3 * 512 ..][0 .. 2 * 512], img[1 * 512 ..][0 .. 2 * 512]);
    }

    fn start(disk: *TestDisk) void {
        s1 = .{ .session_id = 1 };
        s2 = .{ .session_id = 2 };
        cur = &s1;
        test_disks = @splat(null);
        test_disks[0] = disk;
        reset();
        setBlockOps(test_block_ops);
        setSessionFsProvider(provide);
        setSessionFsIter(iter);
        setUptimeFn(uptime);
        configureDrive(1, 0, 0);
    }
    fn stop() void {
        test_disks = @splat(null);
        reset();
        setSessionFsProvider(null);
        setSessionFsIter(null);
        setUptimeFn(null);
        resetBlockOps();
    }

    fn make(path: []const u8) !void {
        const h = try openPath(1, 0, 0, path, 0x04, .{ .create = true, .exclusive = true });
        _ = try writeHandle(h, path);
        try closeHandle(h);
    }
    fn expectNames(path: []const u8, short_name: []const u8, long: []const u8) !void {
        const e = try stat(1, 0, 0, path, buf);
        try std.testing.expectEqualStrings(short_name, short[0..e.short_len]);
        try std.testing.expectEqualStrings(long, name[0..e.name_len]);
    }
};

test "by path: new names, their numbers, a full root directory, a directory that grows" {
    const t = std.testing;
    const P = PathTest;
    const img = try t.allocator.alloc(u8, P.SECTORS * 512);
    defer t.allocator.free(img);
    P.format(img);
    var disk: TestDisk = .{ .data = img };
    P.start(&disk);
    defer P.stop();

    // The root has 64 entries. One with a name of 255 characters takes 21.
    const longest: [256]u8 = "/".* ++ @as([255]u8, @splat('n'));
    var path: [300]u8 = undefined;
    for (0..3) |i| {
        @memcpy(path[0..256], &longest);
        path[1] = '0' + @as(u8, @intCast(i));
        try P.make(path[0..256]);
    }
    try t.expectError(error.DiskFull, P.make("/No room here.txt"));
    try t.expectError(error.DiskFull, makeDirectory(1, 0, "/No room here"));
    const free = drives[1].mount.mounted.free_clusters;
    try makeDirectory(1, 0, "/d");
    try t.expectEqual(free - 1, drives[1].mount.mounted.free_clusters);
    // In the old place, because there is no other.
    path[1] = '1';
    var new: [256]u8 = longest;
    new[255] = 'N';
    try renamePath(1, 0, path[0..256], &new);
    try t.expectError(error.DiskFull, renamePath(1, 0, "/d", "/With a long name"));
    try deletePath(1, 0, &new);
    try renamePath(1, 0, "/d", "/With a long name");
    try P.expectNames("/with A long name", "WITHAL~1", "With a long name");

    // A directory with clusters of 16 entries: a long name can need two new ones at once.
    try makeDirectory(1, 0, "/d");
    @memcpy(path[0..2], "/d");
    @memcpy(path[2..258], &longest);
    try P.make(path[0..258]);
    for (1..40) |i| try P.make(try std.fmt.bufPrint(&path, "/d/Number {d} of many.txt", .{i}));
    try P.expectNames("/d/number 9 of many.txt", "NUMBER~9.TXT", "Number 9 of many.txt");
    try P.expectNames("/d/NUMBE~10.TXT", "NUMBE~10.TXT", "Number 10 of many.txt");
    // A free number is used again, and a name that looks like a number isn't given twice.
    try deletePath(1, 0, "/d/Number 5 of many.txt");
    try P.make("/d/Number X of many.txt");
    try P.expectNames("/d/Number X of many.txt", "NUMBER~5.TXT", "Number X of many.txt");
    try P.make("/d/NUMBE~40.TXT");
    try P.make("/d/Number Y of many.txt");
    try P.expectNames("/d/Number Y of many.txt", "NUMBE~41.TXT", "Number Y of many.txt");
    try t.expectError(error.Exists, P.make("/d/number~1.txt"));

    // Periods and spaces at the end don't count, and "a" isn't "A" with a long name.
    try P.make("/d/trailing. .");
    try P.expectNames("/d/trailing", "TRAILING", "trailing");
    try renamePath(1, 0, "/d/trailing", "/d/Trailing");
    try P.expectNames("/d/trailing", "TRAILING", "Trailing");
    try renamePath(1, 0, "/d/Trailing", "/d/Trailing off");
    try P.expectNames("/d/trailing off", "TRAILI~1", "Trailing off");
    try renamePath(1, 0, "/d/Trailing off", "/d/trailing Off");
    try P.expectNames("/d/trailing off", "TRAILI~1", "trailing Off");

    for ([_][]const u8{ "/", "/d/..", "/d/.", "/d/a:b", "/d/a*", "/d/..." }) |bad| {
        try t.expectError(error.BadName, P.make(bad));
        try t.expectError(error.BadName, renamePath(1, 0, "/d/trailing off", bad));
    }
    try t.expectError(error.BadName, renamePath(1, 0, "/", "/x"));
    try t.expectError(error.BadName, deleteDirectory(1, 0, "/"));
    try t.expectError(error.IsDirectory, P.make("/d/x/"));
    try t.expectError(error.NotDirectory, P.make("/d/trailing off/x"));
    try t.expectError(error.NotFound, P.make("/nothing/x"));

    // Nothing is lost: with all files gone, all clusters are free again.
    const d = try openPath(1, 0, 0, "/d", 0, .{ .directory = true });
    while (try readDirectory(d, P.buf)) |e| try deletePath(1, 0, try std.fmt.bufPrint(&path, "/d/{s}", .{P.name[0..e.name_len]}));
    try t.expectError(error.InUse, deleteDirectory(1, 0, "/d"));
    try closeHandle(d);
    try deleteDirectory(1, 0, "/d");
    try deleteDirectory(1, 0, "/With a long name");
    path[0..256].* = longest;
    for ([_]u8{ '0', '2' }) |c| {
        path[1] = c;
        try deletePath(1, 0, path[0..256]);
    }
    const vol = &drives[1].mount.mounted;
    try t.expectEqual(vol.cluster_count, vol.free_clusters);
    for (2..vol.cluster_count + 2) |c| try t.expectEqual(0, readFat12Raw(img, 1, @intCast(c)));
    try t.expectEqualSlices(u8, img[1 * 512 ..][0 .. 2 * 512], img[3 * 512 ..][0 .. 2 * 512]);
}

test "by path: the current directory has a short path and a long one" {
    const t = std.testing;
    const P = PathTest;
    const img = try t.allocator.alloc(u8, P.SECTORS * 512);
    defer t.allocator.free(img);
    P.format(img);
    var disk: TestDisk = .{ .data = img };
    P.start(&disk);
    defer P.stop();
    var out: [1023]u8 = undefined;
    const cwd = &currentFs().cwds[1];

    try makeDirectory(1, 0, "/My letters");
    try makeDirectory(1, 0, "/My letters/lower");
    try P.make("/My letters/file");
    try t.expectEqualStrings("/", try currentDirectory(1, &out));
    try changeDirectory(1, "my LETTERS/./lower/../lower");
    try t.expectEqualStrings("\\MYLETT~1\\LOWER", cwd.path[0..cwd.len]);
    try t.expectEqualStrings("/My letters/lower", try currentDirectory(1, &out));
    try t.expectEqualStrings("/My letters/lower", try currentDirectory(1, out[0..17]));
    for ([_]usize{ 0, 1, 16 }) |room| try t.expectError(error.NameTooLong, currentDirectory(1, out[0..room]));

    // An error changes nothing.
    const before = cwd.*;
    try t.expectError(error.NotDirectory, changeDirectory(1, "/My letters/file"));
    try t.expectError(error.NotFound, changeDirectory(1, "/My letters/nothing"));
    try t.expectEqual(before, cwd.*);
    try changeDirectory(1, "");
    try t.expectEqual(before, cwd.*);

    // Both ways lead to the same place, and above the root there is nothing.
    try t.expectEqual(0, try chdir(1, "\\MYLETT~1\\lower"));
    try t.expectEqual(before, cwd.*);
    try changeDirectory(1, "../../..");
    try t.expectEqual(DriveCwd{}, cwd.*);
    try t.expectEqual(0, try chdir(1, "MYLETT~1/LOWER/../../.."));
    try t.expectEqual(DriveCwd{}, cwd.*);

    // The short path has room for 123 characters.
    var deepest: usize = 0;
    while (true) : (deepest += 1) {
        try makeDirectory(1, 0, "Directory with a name.ext");
        changeDirectory(1, "directory with a name.EXT") catch |err| {
            try t.expectEqual(error.NameTooLong, err);
            break;
        };
    }
    try t.expectEqual(123 / 13, deepest);
    try t.expectEqual(5, try chdir(1, "DIRECT~1.EXT"));
    try t.expectEqual(deepest * "/Directory with a name.ext".len, (try currentDirectory(1, &out)).len);
}

test "by path: writing with two sessions, a user who may only read, a disk that is full" {
    const t = std.testing;
    const P = PathTest;
    const img = try t.allocator.alloc(u8, P.SECTORS * 512);
    defer t.allocator.free(img);
    P.format(img);
    var disk: TestDisk = .{ .data = img };
    P.start(&disk);
    defer P.stop();
    var out: [512]u8 = undefined;

    try P.make("/Shared file.txt");
    try makeDirectory(1, 0, "/Some directory");
    const shared = try openPath(1, 0, 0, "/Shared file.txt", 0x05, .{});
    P.cur = &P.s2;
    const other = try openPath(1, 0, 0, "/shared FILE.txt", 0x05, .{});
    try t.expectEqual(5, try writeHandle(other, "other"));
    P.cur = &P.s1;
    // What one has written the other reads, before it is closed.
    try t.expectEqual(16, try readHandle(shared, &out));
    try t.expectEqualStrings("othered file.txt", out[0..16]);
    try t.expectError(error.InUse, deletePath(1, 0, "/Shared file.txt"));
    try t.expectError(error.InUse, renamePath(1, 0, "/Shared file.txt", "/x"));
    try t.expectError(error.InUse, changePath(1, 0, "/Shared file.txt", .{ .attr = 1 }));
    try t.expectError(error.InUse, openPath(1, 0, 0, "/Shared file.txt", 0x41, .{}));
    // A record that the other has locked with an FCB.
    P.cur = &P.s2;
    var fcb = makeFcb(2, "SHARED~1TXT");
    fcb[5] |= 0x80;
    try t.expectEqual(0, try fOpen(1, 0, 0, &fcb));
    fcb[33] = 1;
    try t.expectEqual(0, fLock(1, 0, &fcb, 0, false));
    P.cur = &P.s1;
    _ = try seekHandle(shared, 100, .start);
    try t.expectEqual(0, try writeHandle(shared, "gap"));
    try t.expectEqual(28, try writeHandle(shared, &@as([28]u8, @splat('1'))));
    try t.expectError(error.InUse, writeHandle(shared, "2"));
    P.cur = &P.s2;
    closeProgramOpenFiles();
    P.cur = &P.s1;
    try t.expectEqual(1, try writeHandle(shared, "2"));
    try closeHandle(shared);
    try t.expectEqual(129, (try stat(1, 0, 0, "/Shared file.txt", P.buf)).size);

    // An FCB of the same session is closed, as with function 19: a do-file deletes itself.
    try P.make("/Own.txt");
    fcb = makeFcb(2, "OWN     TXT");
    try t.expectEqual(0, try fOpen(1, 0, 0, &fcb));
    try deletePath(1, 0, "/Own.txt");
    try t.expectError(error.NotFound, deletePath(1, 0, "/Own.txt"));

    // User 3 may read what is Global, and change nothing.
    try changePath(1, 0, "/Shared file.txt", .{ .attr = ATTR_SYSTEM });
    try t.expectError(error.NoAccess, openPath(1, 3, 0, "/Shared file.txt", 0x05, .{}));
    try t.expectError(error.NoAccess, openPath(1, 3, 0, "/New file", 0x05, .{ .create = true }));
    try t.expectError(error.NoAccess, deletePath(1, 3, "/Shared file.txt"));
    try t.expectError(error.NoAccess, renamePath(1, 3, "/Shared file.txt", "/x"));
    try t.expectError(error.NoAccess, makeDirectory(1, 3, "/x"));
    try t.expectError(error.NoAccess, deleteDirectory(1, 3, "/Some directory"));
    try t.expectError(error.NoAccess, changePath(1, 3, "/Shared file.txt", .{ .attr = 0 }));
    try t.expectEqual(0, openFileCount());

    // Full, and everything that fitted is there.
    const big = try openPath(1, 0, 0, "/The rest of the disk", 0x05, .{ .create = true });
    @memset(&out, 'f');
    var size: u64 = 0;
    while (writeHandle(big, &out)) |n| size += n else |err| try t.expectEqual(error.DiskFull, err);
    try t.expectEqual(size, (try statHandle(big, P.buf)).size);
    try t.expectEqual(0, drives[1].mount.mounted.free_clusters);
    try t.expectError(error.DiskFull, makeDirectory(1, 0, "/Another one"));
    try t.expectError(error.DiskFull, setHandleLength(big, size + 1));
    try t.expect(try setHandleLength(big, 1));
    try makeDirectory(1, 0, "/Another one");
    // A directory that is moved knows where it is, and who was in it is in the root.
    try t.expectEqual(0, try chdir(1, "ANOTHE~1"));
    try renamePath(1, 0, "/Another one", "/Some directory/Moved here");
    try t.expectEqual(0, P.s1.cwds[1].cluster);
    _ = try stat(1, 0, 0, "/Some directory/moved HERE/../../the rest of the disk", P.buf);
    try t.expectError(error.BadName, renamePath(1, 0, "/Some directory", "/Some directory/Moved here/x"));
    // The file is open, and goes along.
    try renamePath(1, 0, "/The rest of the disk", "/Some directory/Moved here/Moved too.bin");
    _ = try seekHandle(big, 0, .start);
    try t.expectEqual(512, try writeHandle(big, &@as([512]u8, @splat('m'))));
    try closeHandle(big);
    try t.expectEqual(512, (try stat(1, 0, 0, "/Some directory/Moved here/Moved too.bin", P.buf)).size);

    disk.read_only = true;
    _ = invalidateDevice(0);
    try t.expectError(error.ReadOnlyDisk, openPath(1, 0, 0, "/x", 0, .{ .create = true }));
    try t.expectError(error.ReadOnlyDisk, openPath(1, 0, 0, "/Shared file.txt", 0x05, .{}));
    try t.expectError(error.ReadOnlyDisk, deletePath(1, 0, "/Shared file.txt"));
    try closeHandle(try openPath(1, 0, 0, "/Shared file.txt", 0, .{}));
}

test "long names come back when an old program saves, for 15 seconds" {
    const t = std.testing;
    const P = PathTest;
    const img = try t.allocator.alloc(u8, P.SECTORS * 512);
    defer t.allocator.free(img);
    P.format(img);
    var disk: TestDisk = .{ .data = img };
    P.start(&disk);
    defer P.stop();
    const Old = struct {
        fn make(name11: *const [11]u8) !void {
            var fcb = makeFcb(2, name11);
            try t.expectEqual(0, try fMake(1, 0, 0x80, &fcb));
            try t.expectEqual(0, try fClose(1, &fcb));
        }
        fn rename(from: *const [11]u8, to: *const [11]u8) !void {
            var fcb = makeFcb(2, from);
            fcb[17..28].* = to.*;
            try t.expectEqual(0, try fRename(1, 0, &fcb));
        }
        fn delete(name11: *const [11]u8) !void {
            try t.expectEqual(0, try fDelete(1, 0, &makeFcb(2, name11)));
        }
    };

    // To .BAK, and the new file gets the name.
    try P.make("/My letter to you.txt");
    try Old.make("MYLETT~1$$$");
    try Old.rename("MYLETT~1TXT", "MYLETT~1BAK");
    P.seconds += 15;
    try Old.rename("MYLETT~1$$$", "MYLETT~1TXT");
    try P.expectNames("/MYLETT~1.TXT", "MYLETT~1.TXT", "My letter to you.txt");
    try P.expectNames("/MYLETT~1.BAK", "MYLETT~1.BAK", "MYLETT~1.BAK");
    // Deleted and made again, once.
    try Old.delete("MYLETT~1TXT");
    try Old.make("MYLETT~1TXT");
    try P.expectNames("/MYLETT~1.TXT", "MYLETT~1.TXT", "My letter to you.txt");
    // FATDIR does the same.
    try t.expectEqual(0, try fatdirRename(1, "/MYLETT~1.TXT", "/X.TXT"));
    try P.expectNames("/X.TXT", "X.TXT", "X.TXT");
    try t.expectEqual(0, try fatdirRename(1, "/X.TXT", "/MYLETT~1.TXT"));
    try P.expectNames("/MYLETT~1.TXT", "MYLETT~1.TXT", "My letter to you.txt");
    // Small letters without a long name too.
    try P.make("/small.txt");
    try Old.rename("SMALL   TXT", "SMALL   BAK");
    try P.expectNames("/SMALL.BAK", "SMALL.BAK", "SMALL.BAK");
    try Old.make("SMALL   TXT");
    try P.expectNames("/SMALL.TXT", "SMALL.TXT", "small.txt");

    // Too late, in another directory, or when the long name is in use again.
    try Old.delete("MYLETT~1TXT");
    P.seconds += 16;
    try Old.make("MYLETT~1TXT");
    try P.expectNames("/MYLETT~1.TXT", "MYLETT~1.TXT", "MYLETT~1.TXT");
    try deletePath(1, 0, "/MYLETT~1.TXT");
    try P.make("/My letter to you.txt");
    try t.expectEqual(0, try fatdirMkdir(1, "SUB"));
    try Old.delete("MYLETT~1TXT");
    try t.expectEqual(0, try chdir(1, "SUB"));
    try Old.make("MYLETT~1TXT");
    try P.expectNames("MYLETT~1.TXT", "MYLETT~1.TXT", "MYLETT~1.TXT");
    try t.expectEqual(0, try chdir(1, "/"));
    try deletePath(1, 0, "/SUB/MYLETT~1.TXT");
    try P.make("/MYLETT~1.TXT");
    try P.make("/My letter to you.txt");
    try deletePath(1, 0, "/MYLETT~1.TXT");
    try Old.make("MYLETT~1TXT");
    try P.expectNames("/MYLETT~1.TXT", "MYLETT~1.TXT", "MYLETT~1.TXT");
    try P.expectNames("/My letter to you.txt", "MYLETT~2.TXT", "My letter to you.txt");
}

test "by path: two sessions, sharing, RMDIR of a directory that is read, program end, another medium" {
    const t = std.testing;
    const total_secs: usize = 600;
    const img = try t.allocator.alloc(u8, total_secs * 512);
    defer t.allocator.free(img);
    @memset(img, 0);
    writeBpb(img[0..512], 1, 1, 2, 64, total_secs, 2, 0, 0, 0);
    setFat12(img, 1, 0, 0xFF8);
    setFat12(img, 1, 1, 0xFFF);
    @memcpy(img[3 * 512 ..][0 .. 2 * 512], img[1 * 512 ..][0 .. 2 * 512]);
    const other = try t.allocator.dupe(u8, img);
    defer t.allocator.free(other);
    var disk: TestDisk = .{ .data = img };
    var other_disk: TestDisk = .{ .data = other };
    test_disks = @splat(null);
    test_disks[0] = &disk;

    const Env = struct {
        var s1: SessionFsState = .{ .session_id = 1 };
        var s2: SessionFsState = .{ .session_id = 2 };
        var cur: *SessionFsState = &s1;
        fn provide() ?*SessionFsState {
            return cur;
        }
        fn iter(ctx: *anyopaque, visit: SessionFsVisitor) void {
            if (!visit(ctx, &s1)) _ = visit(ctx, &s2);
        }
    };
    reset();
    setBlockOps(test_block_ops);
    setSessionFsProvider(Env.provide);
    setSessionFsIter(Env.iter);
    defer {
        test_disks = @splat(null);
        reset();
        setSessionFsProvider(null);
        setSessionFsIter(null);
        resetBlockOps();
    }
    configureDrive(1, 0, 0);

    var short: [MAX_SHORT_UTF8]u8 = undefined;
    var name: [MAX_NAME_UTF8]u8 = undefined;
    const buf: NameBuffer = .{ .short = &short, .name = &name };
    var out: [512]u8 = undefined;
    var dma: [128]u8 = @splat('s');

    // What the other session opens for itself only can't be read here, and the other way round.
    Env.cur = &Env.s2;
    try t.expectEqual(0, try fatdirMkdir(1, "SUB"));
    var fcb = makeFcb(2, "H       DAT");
    try t.expectEqual(0, try fMake(1, 0, 0, &fcb));
    try t.expectEqual(0, try fWriteSeq(1, &fcb, &dma));
    Env.cur = &Env.s1;
    try t.expectError(error.InUse, openPath(1, 0, 0, "/h.dat", 0, .{}));
    try t.expectEqual(128, (try stat(1, 0, 0, "/h.dat", buf)).size);
    Env.cur = &Env.s2;
    try t.expectEqual(0, try fClose(1, &fcb));
    Env.cur = &Env.s1;
    const h = try openPath(1, 0, 0, "/h.dat", 0x40, .{}); // nobody else writes
    Env.cur = &Env.s2;
    fcb = makeFcb(2, "H       DAT");
    try t.expectEqual(0xFF, try fOpen(1, 0, 0, &fcb)); // exclusive
    try t.expectEqual(0xFF, try fDelete(1, 0, &fcb));
    try t.expectEqual(5, try fatdirRename(1, "H.DAT", "I.DAT"));
    // A handle belongs to its session, and isn't an FCB.
    try t.expectError(error.BadHandle, readHandle(h, &out));
    try t.expectError(error.BadHandle, closeHandle(h));
    Env.cur = &Env.s1;
    putHandleInFcb(&open_handles[h & 0xFF], &fcb);
    try t.expectEqual(0xFF, try fReadSeq(1, &fcb, &dma));
    try t.expectEqual(128, try readHandle(h, &out));
    try t.expectEqual(0, try readHandle(h, &out));

    // User 3 has the Global files only.
    try t.expectError(error.NotFound, openPath(1, 3, 0, "/h.dat", 0, .{}));
    try t.expectError(error.NotFound, stat(1, 3, 0, "/h.dat", buf));
    var record: [128]u8 = @splat(0);
    @memcpy(record[0..11], "H       DAT");
    record[11] = ATTR_SYSTEM;
    try t.expectEqual(0, try fatdirAttr(1, 1, &record));
    try closeHandle(try openPath(1, 3, 0, "/h.dat", 0, .{}));
    try t.expectError(error.NotFound, openPath(1, 3, 0x04, "/h.dat", 0, .{})); // global-inhibit
    try t.expectError(error.NotFound, stat(1, 3, 0x04, "/h.dat", buf));

    // A directory that is read stays, and its drive can't be locked.
    const d = try openPath(1, 0, 0, "/sub", 0, .{ .directory = true });
    try t.expectEqual(null, try readDirectory(d, buf));
    try t.expectError(error.IsDirectory, readHandle(d, &out));
    try t.expectError(error.NotDirectory, readDirectory(h, buf));
    try t.expectEqual(5, try fatdirRmdir(1, "SUB"));
    Env.cur = &Env.s2;
    try t.expectEqual(5, try fatdirRmdir(1, "SUB"));
    try t.expectEqual(0xFF, lockDrive(1, true));
    Env.cur = &Env.s1;
    // The end of the program closes both.
    closeProgramOpenFiles();
    try t.expectEqual(0, openFileCount());
    try t.expectError(error.BadHandle, readDirectory(d, buf));

    // A locked drive.
    Env.cur = &Env.s2;
    try t.expectEqual(0, lockDrive(1, true));
    Env.cur = &Env.s1;
    try t.expectError(error.InUse, openPath(1, 0, 0, "/h.dat", 0, .{}));
    try t.expectError(error.InUse, stat(1, 0, 0, "/h.dat", buf));
    Env.cur = &Env.s2;
    try t.expectEqual(0, lockDrive(1, false));
    Env.cur = &Env.s1;

    // With another disk in the drive, neither goes on there.
    const f = try openPath(1, 0, 0, "/h.dat", 0, .{});
    const root = try openPath(1, 0, 0, "/", 0, .{ .directory = true });
    try t.expectEqual(0, try fatdirRmdir(1, "SUB"));
    test_disks[0] = &other_disk;
    mediaChanged(0);
    try t.expectError(error.IoError, readHandle(f, &out));
    try t.expectError(error.IoError, statHandle(f, buf));
    try t.expectError(error.IoError, readDirectory(root, buf));
    try t.expectEqual(null, try seekHandle(f, 0, .start));
    try t.expectError(error.IoError, closeHandle(f));
    try t.expectError(error.IoError, closeHandle(root));
    try t.expectEqual(0, openFileCount());
    const again = try openPath(1, 0, 0, "", 0, .{ .directory = true });
    try t.expectEqual(null, try readDirectory(again, buf));
    try closeHandle(again);
}
