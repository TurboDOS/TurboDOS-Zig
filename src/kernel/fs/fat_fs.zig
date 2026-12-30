//! Pure-Zig Freestanding Read-Only FAT12 / FAT16 / FAT32 Filesystem (`VFS_FAT32`).
//!
//! Strictly architecture- and platform-independent: talks to block devices
//! exclusively through an injectable `BlockOps` interface (defaulting to
//! `blkdev.zig` in kernel builds and a RAM-disk mock in host unit tests).
//!
//! Implements TurboDOS `FATMGR.A` semantics (Phase 2 Step 1 read-only):
//! - MBR partition detection (`0` = auto superfloppy or first FAT MBR, `1..4` explicit)
//! - Strict Microsoft FAT specification BPB validation & FAT12/16/32 classification
//! - 8-slot 512-byte LRU sector cache
//! - Per-drive CWD & `FATDIR` (`T-41`) navigation (`CHDIR`, `GETCWD` `DH=0xFA`,
//!   `TEST`/`SPACE`, `DOFIND`, `DOATTR`)
//! - 32-slot open file table with `0xFA71` FCB handle tokens & cached cluster cursor
//! - Strict Global (`ATTR_SYSTEM = 0x04`) enforcement when `current_user != 0`
//! - Strict read-only refusal on all write/create/delete/rename/mkdir/rmdir/attr-set ops

const std = @import("std");
const blkdev = @import("../blkdev.zig");
const netreq = @import("../netreq.zig");
const tdfsd_fs = @import("tdfsd_fs.zig");

pub const MAX_DRIVES: usize = 16;
pub const MAX_OPEN_FILES: usize = 32;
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
} || blkdev.Error;

pub const FatType = enum {
    fat12,
    fat16,
    fat32,
};

pub const BlockOps = struct {
    readSectors: *const fn (dev_idx: usize, lba: u64, count: usize, buf: []u8) blkdev.Error!void,
    sectorCount: *const fn (dev_idx: usize) u64,
    sectorSize: *const fn (dev_idx: usize) u32,
};

fn defaultReadSectors(dev_idx: usize, lba: u64, count: usize, buf: []u8) blkdev.Error!void {
    return blkdev.readSectors(dev_idx, lba, count, buf);
}

fn defaultSectorCount(dev_idx: usize) u64 {
    return if (blkdev.deviceInfo(dev_idx)) |info| info.sector_count else 0;
}

fn defaultSectorSize(dev_idx: usize) u32 {
    return if (blkdev.deviceInfo(dev_idx)) |info| info.sector_size else 0;
}

pub const default_block_ops: BlockOps = .{
    .readSectors = defaultReadSectors,
    .sectorCount = defaultSectorCount,
    .sectorSize = defaultSectorSize,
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

// --- LRU Sector Cache ---

const CacheSlot = struct {
    valid: bool = false,
    dev_idx: u8 = 0,
    lba: u64 = 0,
    stamp: u64 = 0,
    data: [512]u8 = @splat(0),
};

var sector_cache: [CACHE_SLOTS]CacheSlot = @splat(.{});
var cache_clock: u64 = 0;

fn invalidateCache() void {
    sector_cache = @splat(.{});
    cache_clock = 0;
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

fn getSector(dev_idx: u8, lba: u64) Error!*const [512]u8 {
    for (&sector_cache) |*slot| {
        if (slot.valid and slot.dev_idx == dev_idx and slot.lba == lba) {
            slot.stamp = nextCacheStamp();
            return &slot.data;
        }
    }

    var victim_idx: usize = 0;
    var min_stamp: u64 = std.math.maxInt(u64);
    for (&sector_cache, 0..) |*slot, i| {
        if (!slot.valid) {
            victim_idx = i;
            break;
        }
        if (slot.stamp < min_stamp) {
            min_stamp = slot.stamp;
            victim_idx = i;
        }
    }

    const victim = &sector_cache[victim_idx];
    victim.valid = false;
    try block_ops.readSectors(dev_idx, lba, 1, &victim.data);
    victim.valid = true;
    victim.dev_idx = dev_idx;
    victim.lba = lba;
    victim.stamp = nextCacheStamp();
    return &victim.data;
}

// --- Volume & Drive State ---

pub const FatVolume = struct {
    dev_idx: u8 = 0,
    fat_type: FatType = .fat16,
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
    cluster_count: u32 = 0,
    free_clusters: u32 = 0,
};

const MountState = union(enum) {
    unprobed,
    mounted: FatVolume,
    failed,
};

const DriveState = struct {
    configured: bool = false,
    dev_idx: u8 = 0,
    part_sel: u16 = 0,
    mount: MountState = .unprobed,
    cwd_cluster: u32 = 0, // 0 = root (even on FAT32)
    cwd_path: [124]u8 = initRootPath(),
    cwd_len: usize = 1,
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

const OpenFile = struct {
    used: bool = false,
    kernel_owned: bool = false,
    drv: u8 = 0,
    gen: u16 = 0,
    attr: u8 = 0,
    first_cluster: u32 = 0,
    cur_cluster: u32 = 0,
    cur_cluster_idx: u32 = 0,
    file_size: u32 = 0,
};

const LastSearch = struct {
    active: bool = false,
    drv: u8 = 0,
    dir_cluster: u32 = 0,
    next_idx: u32 = 0,
    pat11: [11]u8 = @splat('?'),
    wild_user: bool = false,
};

var block_ops: BlockOps = default_block_ops;
var drives: [MAX_DRIVES]DriveState = @splat(.{});
var open_files: [MAX_OPEN_FILES]OpenFile = @splat(.{});
var last_search: LastSearch = .{};
var kernel_open_mode: bool = false;
var next_gen: u16 = 1;
var dir_ids: [MAX_DIR_IDS]DirIdEntry = @splat(.{});
var dir_id_rr: usize = 0;

pub fn setKernelOpenMode(enabled: bool) void {
    kernel_open_mode = enabled;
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
        .cwd_cluster = 0,
        .cwd_path = initRootPath(),
        .cwd_len = 1,
    };
}

pub fn closeAllOpenFiles() void {
    open_files = @splat(.{});
}

pub fn closeProgramOpenFiles() void {
    for (&open_files) |*slot| {
        if (slot.used and !slot.kernel_owned) {
            slot.* = .{};
        }
    }
}

pub fn openFileCount() usize {
    var n: usize = 0;
    for (&open_files) |*slot| {
        if (slot.used) n += 1;
    }
    return n;
}

pub fn unmountAll() void {
    for (&drives) |*d| {
        d.mount = .unprobed;
        d.cwd_cluster = 0;
        d.cwd_path = initRootPath();
        d.cwd_len = 1;
    }
    closeAllOpenFiles();
    last_search = .{};
    dir_ids = @splat(.{});
    dir_id_rr = 0;
    invalidateCache();
}

pub fn reset() void {
    drives = @splat(.{});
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
        .cluster_count = cluster_count,
        .free_clusters = 0,
    };
}

fn tryMountMbrPartition(
    entry: MbrPartEntry,
    dev_idx: u8,
    disk_sectors: u64,
) ?FatVolume {
    if (entry.boot_ind != 0x00 and entry.boot_ind != 0x80) return null;
    if (!isFatPartitionType(entry.part_type)) return null;
    const start_lba = std.mem.littleToNative(u32, entry.start_lba);
    const sec_cnt = std.mem.littleToNative(u32, entry.sector_count);
    if (start_lba == 0 or sec_cnt == 0) return null;
    const part_end = std.math.add(u64, start_lba, sec_cnt) catch return null;
    if (part_end > disk_sectors) return null;

    const psec = getSector(dev_idx, start_lba) catch return null;
    return validateFatBpb(psec, dev_idx, start_lba, sec_cnt, disk_sectors);
}

fn computeFreeClusters(vol: *FatVolume, bpb_sec: *const [512]u8) Error!void {
    if (vol.fat_type == .fat32) {
        const ext32: *const BpbFat32Ext = @ptrCast(bpb_sec[@sizeOf(BpbCommon) .. @sizeOf(BpbCommon) + @sizeOf(BpbFat32Ext)]);
        const fs_info_sec = std.mem.littleToNative(u16, ext32.fs_info);
        const rsvd_sec = std.mem.littleToNative(u16, @as(*const BpbCommon, @ptrCast(bpb_sec[0..@sizeOf(BpbCommon)])).rsvd_sec_cnt);
        if (fs_info_sec > 0 and fs_info_sec < rsvd_sec) {
            if (getSector(vol.dev_idx, vol.part_lba + fs_info_sec)) |fsec| {
                const fsi: *const FsInfoSector = @ptrCast(fsec);
                const lead = std.mem.littleToNative(u32, fsi.lead_sig);
                const struc = std.mem.littleToNative(u32, fsi.struc_sig);
                const trail = std.mem.littleToNative(u32, fsi.trail_sig);
                const free_cnt = std.mem.littleToNative(u32, fsi.free_count);
                if (lead == 0x41615252 and struc == 0x61417272 and trail == 0xAA550000 and
                    free_cnt != 0xFFFFFFFF and free_cnt <= vol.cluster_count)
                {
                    vol.free_clusters = free_cnt;
                    return;
                }
            } else |_| {}
        }
    }

    var free_cnt: u32 = 0;
    var c: u32 = 2;
    const end_c = vol.cluster_count + 2;
    while (c < end_c) : (c += 1) {
        const val = try readFatRaw(vol, c);
        if (val == 0) free_cnt += 1;
    }
    vol.free_clusters = free_cnt;
}

fn ensureMounted(drv_idx: u8) Error!*const FatVolume {
    if (drv_idx >= MAX_DRIVES) return error.InvalidDrive;
    const d = &drives[drv_idx];
    if (!d.configured) return error.InvalidDrive;

    switch (d.mount) {
        .mounted => |*vol| return vol,
        .failed => return error.NotReady,
        .unprobed => {},
    }

    d.mount = .failed;
    if (d.dev_idx >= blkdev.MAX_DEVICES or d.part_sel > 4) return error.NotReady;
    if (block_ops.sectorSize(d.dev_idx) != 512) return error.NotReady;
    const disk_sectors = block_ops.sectorCount(d.dev_idx);
    if (disk_sectors == 0) return error.NotReady;

    const sec0_copy: [512]u8 = (getSector(d.dev_idx, 0) catch return error.IoError).*;
    const sec0 = &sec0_copy;
    var mounted_vol: ?FatVolume = null;
    var bpb_lba: u64 = 0;

    if (d.part_sel >= 1 and d.part_sel <= 4) {
        const mbr: *const MbrSector = @ptrCast(sec0);
        if (std.mem.littleToNative(u16, mbr.signature) != 0xAA55) return error.NotReady;
        const entry = mbr.partitions[d.part_sel - 1];
        if (tryMountMbrPartition(entry, d.dev_idx, disk_sectors)) |v| {
            mounted_vol = v;
            bpb_lba = v.part_lba;
        }
    } else {
        // Auto mode: check MBR FAT partitions first if valid MBR signature present,
        // so an MBR over a previously superfloppy-formatted disk doesn't shadow MBR.
        const mbr: *const MbrSector = @ptrCast(sec0);
        if (std.mem.littleToNative(u16, mbr.signature) == 0xAA55) {
            for (mbr.partitions) |entry| {
                if (tryMountMbrPartition(entry, d.dev_idx, disk_sectors)) |v| {
                    mounted_vol = v;
                    bpb_lba = v.part_lba;
                    break;
                }
            }
        }
        if (mounted_vol == null) {
            if (validateFatBpb(sec0, d.dev_idx, 0, disk_sectors, disk_sectors)) |v| {
                mounted_vol = v;
                bpb_lba = 0;
            }
        }
    }

    var vol = mounted_vol orelse return error.NotReady;
    const bpb_copy: [512]u8 = (getSector(d.dev_idx, bpb_lba) catch return error.IoError).*;
    try computeFreeClusters(&vol, &bpb_copy);

    d.mount = .{ .mounted = vol };
    d.cwd_cluster = 0;
    d.cwd_path = initRootPath();
    d.cwd_len = 1;
    return switch (d.mount) {
        .mounted => |*v| v,
        else => unreachable,
    };
}

// --- FAT Cluster Chain Helpers ---

fn readFatRaw(vol: *const FatVolume, cluster: u32) Error!u32 {
    if (cluster < 2 or cluster >= vol.cluster_count + 2) return error.CorruptFat;

    switch (vol.fat_type) {
        .fat12 => {
            const fat_offset: u64 = @as(u64, cluster) + (@as(u64, cluster) >> 1);
            const sec_off = fat_offset / 512;
            const ent_off: usize = @intCast(fat_offset % 512);
            if (sec_off >= vol.fat_size_sectors) return error.CorruptFat;

            const sec0 = try getSector(vol.dev_idx, vol.fat_start_lba + sec_off);
            const b0: u16 = sec0[ent_off];
            const b1: u16 = if (ent_off == 511) blk: {
                if (sec_off + 1 >= vol.fat_size_sectors) return error.CorruptFat;
                const sec1 = try getSector(vol.dev_idx, vol.fat_start_lba + sec_off + 1);
                break :blk sec1[0];
            } else sec0[ent_off + 1];

            const raw: u16 = b0 | (b1 << 8);
            return if ((cluster & 1) != 0) (raw >> 4) else (raw & 0x0FFF);
        },
        .fat16 => {
            const fat_offset: u64 = @as(u64, cluster) * 2;
            const sec_off = fat_offset / 512;
            const ent_off: usize = @intCast(fat_offset % 512);
            if (sec_off >= vol.fat_size_sectors) return error.CorruptFat;
            const sec = try getSector(vol.dev_idx, vol.fat_start_lba + sec_off);
            return std.mem.readInt(u16, sec[ent_off..][0..2], .little);
        },
        .fat32 => {
            const fat_offset: u64 = @as(u64, cluster) * 4;
            const sec_off = fat_offset / 512;
            const ent_off: usize = @intCast(fat_offset % 512);
            if (sec_off >= vol.fat_size_sectors) return error.CorruptFat;
            const sec = try getSector(vol.dev_idx, vol.fat_start_lba + sec_off);
            return std.mem.readInt(u32, sec[ent_off..][0..4], .little) & 0x0FFFFFFF;
        },
    }
}

fn nextCluster(vol: *const FatVolume, cluster: u32) Error!?u32 {
    const val = try readFatRaw(vol, cluster);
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
            const sec = try getSector(self.vol.dev_idx, self.vol.root_start_lba + (self.idx / 16));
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
        const sec = try getSector(self.vol.dev_idx, lba);
        const off: usize = (ent_in_clus % 16) * 32;
        const ent: *const DirEntry = @ptrCast(&sec[off]);
        const cur_idx = self.idx;
        self.idx += 1;
        return .{ .idx = cur_idx, .entry = ent.* };
    }
};

// --- 8.3 Name Helpers ---

fn isValidFatNameChar(c: u8) bool {
    if (c <= ' ' or c >= 0x7F) return false;
    return switch (c) {
        '"', '*', '+', ',', '.', '/', ':', ';', '<', '=', '>', '?', '[', '\\', ']', '|' => false,
        else => true,
    };
}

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

fn findExactInDir(
    vol: *const FatVolume,
    dir_cluster: u32,
    name11: *const [11]u8,
    allow_dirs: bool,
) Error!?DirEntry {
    var cur = (try DirCursor.initAt(vol, dir_cluster, 0)) orelse return null;
    while (try cur.next()) |item| {
        const ent = item.entry;
        if (ent.name[0] == 0x00) return null;
        if (ent.name[0] == 0xE5) continue;
        if (ent.attr == ATTR_LONG_NAME or (ent.attr & ATTR_VOLUME_ID) != 0) continue;
        if (!allow_dirs and (ent.attr & ATTR_DIRECTORY) != 0) continue;
        if (std.mem.eql(u8, &ent.name, name11)) {
            return ent;
        }
    }
    return null;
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
    if (dir_id == 0xFFFF) return drives[drv].cwd_cluster;
    if (dir_id == 0) return 0;
    const idx: usize = dir_id - 1;
    if (idx >= MAX_DIR_IDS) return null;
    const e = dir_ids[idx];
    if (!e.used or e.drv != drv) return null;
    return e.cluster;
}

// --- Open File Table Helpers ---

fn allocateOpenSlot(
    drv: u8,
    vol: *const FatVolume,
    ent: *const DirEntry,
    fcb: *[36]u8,
) ?void {
    for (&open_files, 0..) |*slot, i| {
        if (!slot.used) {
            const gen = next_gen;
            next_gen +%= 1;
            if (next_gen == 0) next_gen = 1;

            const fst = entryFirstCluster(vol, ent);
            slot.* = .{
                .used = true,
                .kernel_owned = kernel_open_mode,
                .drv = drv,
                .gen = gen,
                .attr = ent.attr,
                .first_cluster = fst,
                .cur_cluster = fst,
                .cur_cluster_idx = 0,
                .file_size = std.mem.littleToNative(u32, ent.file_size),
            };

            fcb[16] = HANDLE_MAGIC_0;
            fcb[17] = HANDLE_MAGIC_1;
            fcb[18] = @intCast(i);
            fcb[19] = drv;
            std.mem.writeInt(u16, fcb[20..22], gen, .little);
            fcb[22] = 0;
            fcb[23] = 0;
            return;
        }
    }
    return null;
}

fn lookupOpenSlot(drv: u8, fcb: *const [36]u8) ?*OpenFile {
    if (fcb[16] != HANDLE_MAGIC_0 or fcb[17] != HANDLE_MAGIC_1) return null;
    const idx = fcb[18];
    if (idx >= MAX_OPEN_FILES) return null;
    if (fcb[19] != drv) return null;
    const gen = std.mem.readInt(u16, fcb[20..22], .little);
    const slot = &open_files[idx];
    if (!slot.used or slot.drv != drv or slot.gen != gen) return null;
    return slot;
}

// --- FATDIR (`T-41`) Operations ---

pub fn chdir(drv: u8, raw_path: []const u8) Error!u8 {
    const vol = try ensureMounted(drv);

    var path = raw_path;
    if (path.len >= 2 and path[1] == ':') {
        path = path[2..];
    }
    if (path.len == 0) return 0;

    var work_cl = drives[drv].cwd_cluster;
    var work_path = drives[drv].cwd_path;
    var work_len = drives[drv].cwd_len;

    if (path[0] == '/' or path[0] == '\\') {
        work_cl = 0;
        work_path = initRootPath();
        work_len = 1;
    }

    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, ".")) {
            continue;
        }
        if (std.mem.eql(u8, comp, "..")) {
            if (work_cl == 0) continue;
            var dotdot: [11]u8 = @splat(' ');
            dotdot[0] = '.';
            dotdot[1] = '.';
            const ent = (try findExactInDir(vol, work_cl, &dotdot, true)) orelse return 3;
            if ((ent.attr & ATTR_DIRECTORY) == 0) return 5;
            work_cl = normalizeDirCluster(vol, entryFirstCluster(vol, &ent));
            if (work_len > 1) {
                if (std.mem.lastIndexOfScalar(u8, work_path[0..work_len], '\\')) |slash| {
                    work_len = if (slash == 0) 1 else slash;
                } else {
                    work_len = 1;
                }
                work_path[work_len] = 0;
            }
            continue;
        }

        const name11 = parseComponent83(comp) orelse return 5;
        const ent = (try findExactInDir(vol, work_cl, &name11, true)) orelse return 3;
        if ((ent.attr & ATTR_DIRECTORY) == 0) return 5;

        const next_cl = normalizeDirCluster(vol, entryFirstCluster(vol, &ent));
        var name_buf: [12]u8 = undefined;
        const trimmed = formatTrimmed83(&ent.name, &name_buf);

        const need_sep: usize = if (work_len > 1) 1 else 0;
        if (work_len + need_sep + trimmed.len >= work_path.len) return 5;
        if (need_sep == 1) {
            work_path[work_len] = '\\';
            work_len += 1;
        }
        @memcpy(work_path[work_len .. work_len + trimmed.len], trimmed);
        work_len += trimmed.len;
        work_path[work_len] = 0;
        work_cl = next_cl;
    }

    drives[drv].cwd_cluster = work_cl;
    drives[drv].cwd_path = work_path;
    drives[drv].cwd_len = work_len;
    return 0;
}

pub fn getcwdInfo(drv: u8, out_path: *[124]u8) Error!tdfsd_fs.GetcwdInfo {
    _ = try ensureMounted(drv);
    @memset(out_path, 0);
    const len = @min(drives[drv].cwd_len, 123);
    @memcpy(out_path[0..len], drives[drv].cwd_path[0..len]);
    return .{
        .al = 0,
        .is_fat = true,
    };
}

pub fn fatdirTest(drv: u8, dh: u8, buf: ?*[128]u8) Error!u8 {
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
    const vol = try ensureMounted(drv);
    if (dh != 0) return 5; // read-only in Step 1

    var name11: [11]u8 = undefined;
    for (0..11) |i| name11[i] = std.ascii.toUpper(rec[i]);

    const dir_cluster = drives[drv].cwd_cluster;
    const ent = (try findExactInDir(vol, dir_cluster, &name11, true)) orelse return 2;

    rec[13] = ent.attr;
    std.mem.writeInt(u16, rec[14..16], std.mem.littleToNative(u16, ent.wrt_time), .little);
    std.mem.writeInt(u16, rec[16..18], std.mem.littleToNative(u16, ent.wrt_date), .little);
    const sz: u32 = if ((ent.attr & ATTR_DIRECTORY) != 0) 0 else std.mem.littleToNative(u32, ent.file_size);
    std.mem.writeInt(u32, rec[18..22], sz, .little);
    const out_dir_id = internDirId(drv, dir_cluster);
    std.mem.writeInt(u16, rec[22..24], out_dir_id, .little);
    return 0;
}

pub fn fatdirMkdir(_: u8, _: []const u8) u8 {
    return 5;
}

pub fn fatdirRmdir(_: u8, _: []const u8) u8 {
    return 5;
}

pub fn fatdirRename(_: u8, _: []const u8, _: []const u8) u8 {
    return 5;
}

// --- FCB & Extended Operations ---

fn fOpenCommon(drv: u8, current_user: u8, fcb: *[36]u8, write_len: bool) Error!u8 {
    const vol = try ensureMounted(drv);
    const parsed = extractFcbName11(fcb);
    if (parsed.has_wild) return 0xFF;

    const ent = (try findExactInDir(vol, drives[drv].cwd_cluster, &parsed.name11, false)) orelse return 0xFF;

    // Strict Global rule: non-zero users can only open files marked ATTR_SYSTEM (0x04).
    if (current_user != 0 and (ent.attr & ATTR_SYSTEM) == 0) return 0xFF;

    allocateOpenSlot(drv, vol, &ent, fcb) orelse return 0xFF;

    const file_size = std.mem.littleToNative(u32, ent.file_size);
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

pub fn fOpen(drv: u8, current_user: u8, fcb: *[36]u8) Error!u8 {
    return fOpenCommon(drv, current_user, fcb, false);
}

pub fn openLen(drv: u8, current_user: u8, fcb: *[36]u8) Error!u8 {
    return fOpenCommon(drv, current_user, fcb, true);
}

pub fn fClose(drv: u8, fcb: *[36]u8) Error!u8 {
    _ = try ensureMounted(drv);
    if (lookupOpenSlot(drv, fcb)) |slot| {
        slot.* = .{};
    }
    fcb[16] = 0;
    fcb[17] = 0;
    return 0;
}

fn fSearchAt(
    drv: u8,
    current_user: u8,
    fcb: *[36]u8,
    dma_out: *[128]u8,
    is_first: bool,
) Error!u8 {
    var target_drv = drv;
    var pat11: [11]u8 = undefined;
    var start_idx: u32 = 0;
    var dir_cluster: u32 = 0;

    if (is_first) {
        _ = try ensureMounted(target_drv);
        const wild_user = (fcb[0] & 0x7F) == '?';
        if (!wild_user and current_user != 0) {
            last_search = .{};
            return 0xFF;
        }
        const parsed = extractFcbName11(fcb);
        pat11 = parsed.name11;
        dir_cluster = drives[target_drv].cwd_cluster;
        start_idx = 0;
        last_search = .{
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
        } else if (last_search.active) {
            target_drv = last_search.drv;
            _ = try ensureMounted(target_drv);
            if (!last_search.wild_user and current_user != 0) return 0xFF;
            pat11 = last_search.pat11;
            dir_cluster = last_search.dir_cluster;
            start_idx = last_search.next_idx;
        } else {
            return 0xFF;
        }
    }

    const vol = try ensureMounted(target_drv);
    var cur = (try DirCursor.initAt(vol, dir_cluster, start_idx)) orelse {
        last_search.active = false;
        return 0xFF;
    };
    while (try cur.next()) |item| {
        const ent = item.entry;
        if (ent.name[0] == 0x00) {
            last_search.active = false;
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
        last_search.next_idx = next_idx32;
        fcb[16] = SEARCH_MAGIC_0;
        fcb[17] = SEARCH_MAGIC_1;
        fcb[18] = target_drv;
        const next_idx16: u16 = @intCast(@min(next_idx32, std.math.maxInt(u16)));
        std.mem.writeInt(u16, fcb[19..21], next_idx16, .little);
        std.mem.writeInt(u16, fcb[21..23], internDirId(target_drv, dir_cluster), .little);
        return 0;
    }
    last_search.active = false;
    return 0xFF;
}

fn readRecordAt(vol: *const FatVolume, slot: *OpenFile, rec: u32, dma_out: *[128]u8) Error!u8 {
    const byte_off: u64 = @as(u64, rec) * 128;
    if (byte_off >= slot.file_size) return 1; // EOF

    if (slot.first_cluster < 2) return error.CorruptFat;

    const bytes_per_clus: u64 = @as(u64, vol.sec_per_clus) * 512;
    const target_clus_idx: u32 = @intCast(byte_off / bytes_per_clus);
    const off_in_clus: usize = @intCast(byte_off % bytes_per_clus);
    const sec_in_clus: u32 = @intCast(off_in_clus / 512);
    const off_in_sec: usize = off_in_clus % 512;

    if (target_clus_idx < slot.cur_cluster_idx or slot.cur_cluster < 2) {
        slot.cur_cluster = slot.first_cluster;
        slot.cur_cluster_idx = 0;
    }

    while (slot.cur_cluster_idx < target_clus_idx) {
        if (slot.cur_cluster_idx >= vol.cluster_count) return error.CorruptFat;
        slot.cur_cluster = (try nextCluster(vol, slot.cur_cluster)) orelse return error.CorruptFat;
        slot.cur_cluster_idx += 1;
    }

    const lba = clusterToLba(vol, slot.cur_cluster) + sec_in_clus;
    const sec = try getSector(vol.dev_idx, lba);

    const to_read: usize = @intCast(@min(@as(u64, 128), @as(u64, slot.file_size) - byte_off));
    @memcpy(dma_out[0..to_read], sec[off_in_sec .. off_in_sec + to_read]);
    if (to_read < 128) {
        @memset(dma_out[to_read..128], 0x1A);
    }
    return 0;
}

pub fn fReadSeq(drv: u8, fcb: *[36]u8, dma_out: *[128]u8) Error!u8 {
    const vol = try ensureMounted(drv);
    const slot = lookupOpenSlot(drv, fcb) orelse return 0xFF;

    if (fcb[32] >= 128) return 1;
    const rec: u32 = (@as(u32, fcb[14] & 0x7F) << 12) |
        (@as(u32, fcb[12] & 0x1F) << 7) |
        @as(u32, fcb[32] & 0x7F);

    const rc = try readRecordAt(vol, slot, rec, dma_out);
    if (rc == 0) {
        fcb[32] += 1;
        if (fcb[32] >= 128) {
            if (!(fcb[14] == 0x7F and fcb[12] == 31)) {
                fcb[32] = 0;
                fcb[12] += 1;
                if (fcb[12] >= 32) {
                    fcb[12] = 0;
                    fcb[14] = (fcb[14] +% 1) & 0x7F;
                }
            }
        }
    }
    return rc;
}

pub fn fReadRand(drv: u8, fcb: *[36]u8, dma_out: *[128]u8) Error!u8 {
    const vol = try ensureMounted(drv);
    const slot = lookupOpenSlot(drv, fcb) orelse return 0xFF;

    const rec: u32 = @as(u32, fcb[33]) |
        (@as(u32, fcb[34]) << 8) |
        (@as(u32, fcb[35]) << 16);

    // Sync CR/EX/S2 from random record number.
    fcb[32] = @intCast(rec & 0x7F);
    const total_ext = rec >> 7;
    fcb[12] = @intCast(total_ext & 0x1F);
    fcb[14] = @intCast((total_ext >> 5) & 0x7F);

    return try readRecordAt(vol, slot, rec, dma_out);
}

pub fn fSize(drv: u8, current_user: u8, fcb: *[36]u8) Error!u8 {
    const vol = try ensureMounted(drv);
    const parsed = extractFcbName11(fcb);
    if (parsed.has_wild) return 0xFF;

    const ent = (try findExactInDir(vol, drives[drv].cwd_cluster, &parsed.name11, false)) orelse return 0xFF;
    if (current_user != 0 and (ent.attr & ATTR_SYSTEM) == 0) return 0xFF;

    const file_size = std.mem.littleToNative(u32, ent.file_size);
    const recs: u32 = @intCast(@min((@as(u64, file_size) + 127) / 128, 0x100000));
    fcb[33] = @truncate(recs);
    fcb[34] = @truncate(recs >> 8);
    fcb[35] = @truncate(recs >> 16);
    return 0;
}

pub fn fRandRec(fcb: *[36]u8) u8 {
    const rec: u32 = (@as(u32, fcb[14] & 0x7F) << 12) |
        (@as(u32, fcb[12] & 0x1F) << 7) |
        @as(u32, fcb[32]);
    fcb[33] = @truncate(rec);
    fcb[34] = @truncate(rec >> 8);
    fcb[35] = @truncate(rec >> 16);
    return 0;
}

pub fn getLen(drv: u8, fcb: *[36]u8) Error!u8 {
    _ = try ensureMounted(drv);
    const slot = lookupOpenSlot(drv, fcb) orelse return 0xFF;
    std.mem.writeInt(u32, fcb[32..36], slot.file_size, .little);
    return 0;
}

pub fn allocInfo(drv: u8) Error!tdfsd_fs.AllocInfo {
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

pub fn driveStatus(drv: u8) netreq.Regs {
    _ = ensureMounted(drv) catch {
        return .{ .al = 0xFF, .bl = 0, .bh = 0 };
    };
    return .{ .al = 0, .bl = 1, .bh = 1 };
}

pub fn fcbCall(
    drv: u8,
    current_user: u8,
    fn_num: u8,
    regs: *netreq.Regs,
    fcb: *[36]u8,
    _: ?*const [128]u8,
    dma_out: ?*[128]u8,
) Error!void {
    regs.al = switch (fn_num) {
        15 => try fOpen(drv, current_user, fcb),
        16 => try fClose(drv, fcb),
        17 => blk: {
            const out = dma_out orelse return error.InvalidArgument;
            break :blk try fSearchAt(drv, current_user, fcb, out, true);
        },
        18 => blk: {
            const out = dma_out orelse return error.InvalidArgument;
            break :blk try fSearchAt(drv, current_user, fcb, out, false);
        },
        19, 22, 23, 30 => 0xFF, // R/O: delete, make, rename, setattrib refused
        20 => blk: {
            const out = dma_out orelse return error.InvalidArgument;
            break :blk try fReadSeq(drv, fcb, out);
        },
        21, 34, 40 => 0x02, // R/O: write ops refused
        33 => blk: {
            const out = dma_out orelse return error.InvalidArgument;
            break :blk try fReadRand(drv, fcb, out);
        },
        35 => try fSize(drv, current_user, fcb),
        36 => fRandRec(fcb),
        42, 43 => 0, // R/O: record lock/unlock is a clean no-op
        else => 0xFF,
    };
}

// ============================================================================
// Host Unit Tests
// ============================================================================

const TestDisk = struct {
    data: []u8,
    sector_size: u32 = 512,
    read_calls: usize = 0,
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

const test_block_ops: BlockOps = .{
    .readSectors = mockReadSectors,
    .sectorCount = mockSectorCount,
    .sectorSize = mockSectorSize,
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
    try std.testing.expectEqual(@as(u8, 0), try openLen(0, 0, &fcb));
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

    var disk: TestDisk = .{ .data = img };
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
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, &pub_fcb));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &pub_fcb));
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, &sec_fcb));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &sec_fcb));

    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 3, &pub_fcb));
    try std.testing.expectEqual(@as(u8, 0), try fClose(1, &pub_fcb));
    try std.testing.expectEqual(@as(u8, 0xFF), try fOpen(1, 3, &sec_fcb));
    try std.testing.expectEqual(@as(u8, 0xFF), try openLen(1, 3, &sec_fcb));
    try std.testing.expectEqual(@as(u8, 0xFF), try fSize(1, 3, &sec_fcb));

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
    try std.testing.expectEqual(@as(u8, 5), fatdirMkdir(1, "NEWDIR"));
    try std.testing.expectEqual(@as(u8, 5), fatdirRmdir(1, "DEEP"));
    try std.testing.expectEqual(@as(u8, 5), fatdirRename(1, "A", "B"));

    // Read NESTED.TXT & test closeAllOpenFiles
    var nest_fcb = makeFcb(2, "NESTED  TXT");
    try std.testing.expectEqual(@as(u8, 0), try fOpen(1, 0, &nest_fcb));
    try std.testing.expectEqual(@as(usize, 1), openFileCount());
    var dma: [128]u8 = undefined;
    try std.testing.expectEqual(@as(u8, 0), try fReadSeq(1, &nest_fcb, &dma));
    try std.testing.expectEqualStrings("NEST_OK", dma[0..7]);
    try std.testing.expectEqual(@as(u8, 0x1A), dma[7]);

    // Write FCB ops refused cleanly
    var regs: netreq.Regs = .{};
    for ([_]u8{ 19, 22, 23, 30 }) |wfn| {
        try fcbCall(1, 0, wfn, &regs, &nest_fcb, null, null);
        try std.testing.expectEqual(@as(u8, 0xFF), regs.al);
    }
    for ([_]u8{ 21, 34, 40 }) |wfn| {
        try fcbCall(1, 0, wfn, &regs, &nest_fcb, &dma, null);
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

    // Cyclic FAT chain is bounded and returns error.CorruptFat without hanging
    var loop_fcb = makeFcb(4, "LOOP    BIN");
    try std.testing.expectEqual(@as(u8, 0), try fOpen(3, 0, &loop_fcb));
    var dma: [128]u8 = undefined;
    // Record 0 (cluster 3) works, record 8 (cluster 5 -> wait: step 2 wraps to 3, eventually step limit or loop?):
    // Wait: cluster 3 -> 4 -> 3 -> 4... step limit stops at cluster_count, OR wait:
    // Seeking to record 65928 * 4? No, file_size=2048 only has 16 records (clusters 0..3).
    // Let's test cyclic chain of size > cluster_count! Update LOOP.BIN size in img32?
    // Even simpler: test nextCluster loop guard directly or with large file_size:
    std.mem.writeInt(u32, img32[root_off + 28 ..][0..4], 67000 * 512, .little);
    unmountAll();
    try std.testing.expectEqual(@as(u8, 0), try fOpen(3, 0, &loop_fcb));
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
