const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");
const mbr = tdos.mbr;

pub const ReqFatType = enum {
    auto,
    fat12,
    fat16,
    fat32,
};

pub const FatKind = enum {
    fat12,
    fat16,
    fat32,

    pub fn label(self: FatKind) []const u8 {
        return switch (self) {
            .fat12 => "FAT12",
            .fat16 => "FAT16",
            .fat32 => "FAT32",
        };
    }
};

pub const FormatLayout = struct {
    fat_type: FatKind,
    part_lba: u64,
    part_sectors: u64,
    bytes_per_sec: u16 = 512,
    sec_per_clus: u8,
    rsvd_sec_cnt: u16,
    num_fats: u8 = 2,
    root_ent_cnt: u16,
    root_dir_sectors: u32,
    fat_sz: u32,
    data_start_sec: u32,
    cluster_count: u32,
    media: u8 = 0xF8,
    bk_boot_sec: u16 = 0,
    fs_info_sec: u16 = 0,
    root_clus: u32 = 0,
};

pub const FormatError = error{
    VolumeSizeIncompatible,
};

fn solveFatSectors(
    part_sectors: u64,
    rsvd: u16,
    num_fats: u8,
    root_dir_sectors: u32,
    spc: u8,
    kind: FatKind,
) ?struct { fat_sz: u32, clusters: u32 } {
    var fat_sz: u32 = 1;
    var prev_fat_sz: u32 = 0;

    for (0..32) |_| {
        const fat_total = @as(u64, num_fats) * @as(u64, fat_sz);
        const data_off = @as(u64, rsvd) + fat_total + @as(u64, root_dir_sectors);
        if (part_sectors <= data_off) return null;
        const data_sectors = part_sectors - data_off;
        const clusters64 = data_sectors / spc;
        if (clusters64 == 0 or clusters64 > 0x0FFF_FFF6) return null;

        const entries = clusters64 + 2;
        const needed_bytes: u64 = switch (kind) {
            .fat12 => (entries * 3 + 1) / 2,
            .fat16 => entries * 2,
            .fat32 => entries * 4,
        };
        const needed_sec64 = (needed_bytes + 511) / 512;
        if (needed_sec64 == 0 or needed_sec64 > 0xFFFF_FFFF) return null;
        const new_fat_sz: u32 = @intCast(needed_sec64);

        if (new_fat_sz == fat_sz) {
            return .{ .fat_sz = fat_sz, .clusters = @intCast(clusters64) };
        }
        if (new_fat_sz == prev_fat_sz) {
            // 2-cycle oscillation by 1 sector: return the larger value so fat_bytes >= needed_bytes.
            const best_fat_sz = @max(fat_sz, new_fat_sz);
            const best_off = @as(u64, rsvd) + @as(u64, num_fats) * @as(u64, best_fat_sz) + @as(u64, root_dir_sectors);
            if (part_sectors <= best_off) return null;
            const best_clusters = (part_sectors - best_off) / spc;
            if (best_clusters == 0 or best_clusters > 0x0FFF_FFF6) return null;
            return .{ .fat_sz = best_fat_sz, .clusters = @intCast(best_clusters) };
        }
        prev_fat_sz = fat_sz;
        fat_sz = new_fat_sz;
    }

    return null;
}

fn tryComputeFat12(part_sectors: u64, part_lba: u64) ?FormatLayout {
    const rsvd: u16 = 1;
    const num_fats: u8 = 2;
    const root_ent_cnt: u16 = if (part_sectors <= 2880) 224 else 512;
    const root_dir_sectors: u32 = (@as(u32, root_ent_cnt) * 32 + 511) / 512;

    const spc_choices = [_]u8{ 1, 2, 4, 8, 16, 32, 64 };
    for (spc_choices) |spc| {
        const solved = solveFatSectors(part_sectors, rsvd, num_fats, root_dir_sectors, spc, .fat12) orelse continue;
        if (solved.clusters >= 2 and solved.clusters <= 4084 and solved.fat_sz <= 0xFFFF) {
            const data_start: u32 = @intCast(@as(u64, rsvd) + @as(u64, num_fats) * solved.fat_sz + root_dir_sectors);
            return .{
                .fat_type = .fat12,
                .part_lba = part_lba,
                .part_sectors = part_sectors,
                .sec_per_clus = spc,
                .rsvd_sec_cnt = rsvd,
                .num_fats = num_fats,
                .root_ent_cnt = root_ent_cnt,
                .root_dir_sectors = root_dir_sectors,
                .fat_sz = solved.fat_sz,
                .data_start_sec = data_start,
                .cluster_count = solved.clusters,
            };
        }
    }
    return null;
}

fn tryComputeFat16(part_sectors: u64, part_lba: u64) ?FormatLayout {
    const rsvd: u16 = 1;
    const num_fats: u8 = 2;
    const root_ent_cnt: u16 = 512;
    const root_dir_sectors: u32 = 32;

    const spc_choices = [_]u8{ 1, 2, 4, 8, 16, 32, 64 };
    for (spc_choices) |spc| {
        const solved = solveFatSectors(part_sectors, rsvd, num_fats, root_dir_sectors, spc, .fat16) orelse continue;
        if (solved.clusters >= 4085 and solved.clusters <= 65524 and solved.fat_sz <= 0xFFFF) {
            const data_start: u32 = @intCast(@as(u64, rsvd) + @as(u64, num_fats) * solved.fat_sz + root_dir_sectors);
            return .{
                .fat_type = .fat16,
                .part_lba = part_lba,
                .part_sectors = part_sectors,
                .sec_per_clus = spc,
                .rsvd_sec_cnt = rsvd,
                .num_fats = num_fats,
                .root_ent_cnt = root_ent_cnt,
                .root_dir_sectors = root_dir_sectors,
                .fat_sz = solved.fat_sz,
                .data_start_sec = data_start,
                .cluster_count = solved.clusters,
            };
        }
    }
    return null;
}

fn tryComputeFat32(part_sectors: u64, part_lba: u64) ?FormatLayout {
    const rsvd: u16 = 32;
    const num_fats: u8 = 2;

    var spc: u8 = if (part_sectors >= 532_480)
        8
    else if (part_sectors >= 262_144)
        4
    else if (part_sectors >= 131_072)
        2
    else
        1;

    while (spc >= 1) {
        if (solveFatSectors(part_sectors, rsvd, num_fats, 0, spc, .fat32)) |solved| {
            if (solved.clusters >= 65525 and solved.clusters <= 0x0FFF_FFF6) {
                const data_start: u32 = @intCast(@as(u64, rsvd) + @as(u64, num_fats) * solved.fat_sz);
                return .{
                    .fat_type = .fat32,
                    .part_lba = part_lba,
                    .part_sectors = part_sectors,
                    .sec_per_clus = spc,
                    .rsvd_sec_cnt = rsvd,
                    .num_fats = num_fats,
                    .root_ent_cnt = 0,
                    .root_dir_sectors = 0,
                    .fat_sz = solved.fat_sz,
                    .data_start_sec = data_start,
                    .cluster_count = solved.clusters,
                    .bk_boot_sec = 6,
                    .fs_info_sec = 1,
                    .root_clus = 2,
                };
            }
        }
        if (spc == 1) break;
        spc /= 2;
    }

    // If volume is massive (> ~1 TiB), step up spc from 16..64 so clusters <= 0x0FFFFFF6.
    var big_spc: u8 = 16;
    while (big_spc <= 64) : (big_spc *= 2) {
        if (solveFatSectors(part_sectors, rsvd, num_fats, 0, big_spc, .fat32)) |solved| {
            if (solved.clusters >= 65525 and solved.clusters <= 0x0FFF_FFF6) {
                const data_start: u32 = @intCast(@as(u64, rsvd) + @as(u64, num_fats) * solved.fat_sz);
                return .{
                    .fat_type = .fat32,
                    .part_lba = part_lba,
                    .part_sectors = part_sectors,
                    .sec_per_clus = big_spc,
                    .rsvd_sec_cnt = rsvd,
                    .num_fats = num_fats,
                    .root_ent_cnt = 0,
                    .root_dir_sectors = 0,
                    .fat_sz = solved.fat_sz,
                    .data_start_sec = data_start,
                    .cluster_count = solved.clusters,
                    .bk_boot_sec = 6,
                    .fs_info_sec = 1,
                    .root_clus = 2,
                };
            }
        }
    }

    return null;
}

pub fn computeFormatLayout(
    part_sectors: u64,
    part_lba: u64,
    req_fat_type: ReqFatType,
    mbr_type: u8,
) FormatError!FormatLayout {
    if (part_sectors < 32 or part_sectors > 0xFFFF_FFFF) {
        return error.VolumeSizeIncompatible;
    }

    switch (req_fat_type) {
        .fat12 => return tryComputeFat12(part_sectors, part_lba) orelse error.VolumeSizeIncompatible,
        .fat16 => return tryComputeFat16(part_sectors, part_lba) orelse error.VolumeSizeIncompatible,
        .fat32 => return tryComputeFat32(part_sectors, part_lba) orelse error.VolumeSizeIncompatible,
        .auto => {},
    }

    if (mbr_type == mbr.TYPE_FAT12) {
        if (tryComputeFat12(part_sectors, part_lba)) |l| return l;
        if (tryComputeFat16(part_sectors, part_lba)) |l| return l;
        if (tryComputeFat32(part_sectors, part_lba)) |l| return l;
    } else if (mbr_type == mbr.TYPE_FAT16_LT32M or mbr_type == mbr.TYPE_FAT16B or mbr_type == mbr.TYPE_FAT16_LBA) {
        if (tryComputeFat16(part_sectors, part_lba)) |l| return l;
        if (tryComputeFat12(part_sectors, part_lba)) |l| return l;
        if (tryComputeFat32(part_sectors, part_lba)) |l| return l;
    } else if (mbr_type == mbr.TYPE_FAT32_CHS or mbr_type == mbr.TYPE_FAT32_LBA) {
        if (tryComputeFat32(part_sectors, part_lba)) |l| return l;
        if (tryComputeFat16(part_sectors, part_lba)) |l| return l;
        if (tryComputeFat12(part_sectors, part_lba)) |l| return l;
    } else {
        if (part_sectors >= 131_072) {
            if (tryComputeFat32(part_sectors, part_lba)) |l| return l;
            if (tryComputeFat16(part_sectors, part_lba)) |l| return l;
        } else if (part_sectors >= 4200) {
            if (tryComputeFat16(part_sectors, part_lba)) |l| return l;
            if (tryComputeFat12(part_sectors, part_lba)) |l| return l;
        } else {
            if (tryComputeFat12(part_sectors, part_lba)) |l| return l;
            if (tryComputeFat16(part_sectors, part_lba)) |l| return l;
        }
    }

    return error.VolumeSizeIncompatible;
}

pub fn buildBootSector(
    layout: *const FormatLayout,
    vol_id: u32,
    label11: *const [11]u8,
    out: *[512]u8,
) void {
    @memset(out, 0);

    // Jump instruction + OEM name
    if (layout.fat_type == .fat32) {
        out[0] = 0xEB;
        out[1] = 0x58;
        out[2] = 0x90;
    } else {
        out[0] = 0xEB;
        out[1] = 0x3C;
        out[2] = 0x90;
    }
    @memcpy(out[3..11], "TDOSZIG ");

    std.mem.writeInt(u16, out[11..13], layout.bytes_per_sec, .little);
    out[13] = layout.sec_per_clus;
    std.mem.writeInt(u16, out[14..16], layout.rsvd_sec_cnt, .little);
    out[16] = layout.num_fats;
    std.mem.writeInt(u16, out[17..19], layout.root_ent_cnt, .little);

    const tot16: u16 = if (layout.fat_type != .fat32 and layout.part_sectors < 65536)
        @intCast(layout.part_sectors)
    else
        0;
    const tot32: u32 = if (tot16 == 0)
        @intCast(@min(layout.part_sectors, 0xFFFF_FFFF))
    else
        0;

    std.mem.writeInt(u16, out[19..21], tot16, .little);
    out[21] = layout.media;
    std.mem.writeInt(u16, out[22..24], if (layout.fat_type == .fat32) 0 else @intCast(layout.fat_sz), .little);
    std.mem.writeInt(u16, out[24..26], 63, .little);
    std.mem.writeInt(u16, out[26..28], 255, .little);
    std.mem.writeInt(u32, out[28..32], @intCast(@min(layout.part_lba, 0xFFFF_FFFF)), .little);
    std.mem.writeInt(u32, out[32..36], tot32, .little);

    if (layout.fat_type == .fat32) {
        std.mem.writeInt(u32, out[36..40], layout.fat_sz, .little);
        std.mem.writeInt(u16, out[40..42], 0, .little); // BPB_ExtFlags
        std.mem.writeInt(u16, out[42..44], 0, .little); // BPB_FSVer
        std.mem.writeInt(u32, out[44..48], layout.root_clus, .little);
        std.mem.writeInt(u16, out[48..50], layout.fs_info_sec, .little);
        std.mem.writeInt(u16, out[50..52], layout.bk_boot_sec, .little);
        out[64] = 0x80; // BS_DrvNum
        out[65] = 0x00;
        out[66] = 0x29; // BS_BootSig
        std.mem.writeInt(u32, out[67..71], vol_id, .little);
        @memcpy(out[71..82], label11);
        @memcpy(out[82..90], "FAT32   ");
    } else {
        out[36] = 0x80; // BS_DrvNum
        out[37] = 0x00;
        out[38] = 0x29; // BS_BootSig
        std.mem.writeInt(u32, out[39..43], vol_id, .little);
        @memcpy(out[43..54], label11);
        @memcpy(out[54..62], if (layout.fat_type == .fat12) "FAT12   " else "FAT16   ");
    }

    out[510] = 0x55;
    out[511] = 0xAA;
}

pub fn buildFsInfoSector(layout: *const FormatLayout, out: *[512]u8) void {
    @memset(out, 0);
    std.mem.writeInt(u32, out[0..4], 0x4161_5252, .little);
    std.mem.writeInt(u32, out[484..488], 0x6141_7272, .little);
    const free_clusters: u32 = if (layout.cluster_count > 0) layout.cluster_count - 1 else 0;
    std.mem.writeInt(u32, out[488..492], free_clusters, .little);
    std.mem.writeInt(u32, out[492..496], 3, .little);
    std.mem.writeInt(u32, out[508..512], 0xAA55_0000, .little);
}

pub fn buildFirstFatSector(layout: *const FormatLayout, out: *[512]u8) void {
    @memset(out, 0);
    switch (layout.fat_type) {
        .fat12 => {
            out[0] = 0xF8;
            out[1] = 0xFF;
            out[2] = 0xFF;
        },
        .fat16 => {
            out[0] = 0xF8;
            out[1] = 0xFF;
            out[2] = 0xFF;
            out[3] = 0xFF;
        },
        .fat32 => {
            std.mem.writeInt(u32, out[0..4], 0x0FFF_FFF8, .little);
            std.mem.writeInt(u32, out[4..8], 0x0FFF_FFFF, .little);
            std.mem.writeInt(u32, out[8..12], 0x0FFF_FFFF, .little);
        },
    }
}

pub fn buildRootLabelSector(
    label11: *const [11]u8,
    dos_date: u16,
    dos_time: u16,
    out: *[512]u8,
) void {
    @memset(out, 0);
    @memcpy(out[0..11], label11);
    out[11] = 0x08; // ATTR_VOLUME_ID
    std.mem.writeInt(u16, out[22..24], dos_time, .little);
    std.mem.writeInt(u16, out[24..26], dos_date, .little);
}

// --- CLI Parsing & Target Execution ---

const CliOpts = struct {
    drv: u8 = 0,
    opt_n: bool = false,
    opt_v: bool = false,
    opt_r: bool = false,
    opt_q: bool = false,
    opt_s: bool = false,
    req_fat: ReqFatType = .auto,
    has_label: bool = false,
    label11: [11]u8 = "NO NAME    ".*,
};

const ParseCliError = error{
    Help,
    Usage,
    InvalidDrive,
    InvalidOption,
    ConflictingOptions,
    InvalidLabel,
};

fn isValidLabelChar(ch: u8) bool {
    if (ch < 0x20 or ch > 0x7E) return false;
    return switch (ch) {
        '"', '*', '+', ',', '.', '/', ':', ';', '<', '=', '>', '?', '[', '\\', ']', '|' => false,
        else => true,
    };
}

fn parseLabel(raw: []const u8, out: *[11]u8) bool {
    if (raw.len == 0 or raw.len > 11) return false;
    out.* = @splat(' ');
    for (raw, 0..) |ch, i| {
        if (!isValidLabelChar(ch)) return false;
        out[i] = std.ascii.toUpper(ch);
    }
    return true;
}

fn parseDriveTok(tok: []const u8) ?u8 {
    if (tok.len != 2 or tok[1] != ':') return null;
    const ch = std.ascii.toUpper(tok[0]);
    if (ch < 'A' or ch > 'P') return null;
    return ch - 'A';
}

fn applyFormatOptStr(opt_str: []const u8, opts: *CliOpts) ParseCliError!void {
    if (opt_str.len == 0) return error.InvalidOption;
    var parts = std.mem.splitScalar(u8, opt_str, ';');
    while (parts.next()) |part| {
        if (part.len == 0) return error.InvalidOption;
        if (std.ascii.eqlIgnoreCase(part, "FAT12")) {
            if (opts.req_fat != .auto and opts.req_fat != .fat12) return error.ConflictingOptions;
            opts.req_fat = .fat12;
        } else if (std.ascii.eqlIgnoreCase(part, "FAT16")) {
            if (opts.req_fat != .auto and opts.req_fat != .fat16) return error.ConflictingOptions;
            opts.req_fat = .fat16;
        } else if (std.ascii.eqlIgnoreCase(part, "FAT32")) {
            if (opts.req_fat != .auto and opts.req_fat != .fat32) return error.ConflictingOptions;
            opts.req_fat = .fat32;
        } else if (part.len >= 2 and std.ascii.toUpper(part[0]) == 'L' and part[1] == '=') {
            if (!parseLabel(part[2..], &opts.label11)) return error.InvalidLabel;
            opts.has_label = true;
        } else {
            for (part) |c| {
                switch (std.ascii.toUpper(c)) {
                    'N' => opts.opt_n = true,
                    'V' => opts.opt_v = true,
                    'R' => opts.opt_r = true,
                    'Q' => opts.opt_q = true,
                    'S' => opts.opt_s = true,
                    else => return error.InvalidOption,
                }
            }
        }
    }
}

fn parseCli(tail: []const u8) ParseCliError!CliOpts {
    var out: CliOpts = .{};
    var got_drv = false;
    var rest = tail;

    while (tdos.args.nextToken(&rest)) |tok| {
        if (std.mem.eql(u8, tok, "/?") or std.ascii.eqlIgnoreCase(tok, "HELP")) {
            return error.Help;
        }
        const sp = tdos.args.splitOption(tok);
        if (sp.opt) |opt_str| {
            try applyFormatOptStr(opt_str, &out);
        }
        if (sp.main.len > 0) {
            if (got_drv) return error.Usage;
            out.drv = parseDriveTok(sp.main) orelse return error.InvalidDrive;
            got_drv = true;
        }
    }
    if (!got_drv) return error.Usage;
    return out;
}

fn printUsage() void {
    tdos.io.screenLine("Usage: FORMAT d: [;N] [;V] [;R] [;Q] [;S] [;FAT12|;FAT16|;FAT32] [;L=label]");
    tdos.io.screenLine("  ;N       No confirmation prompt");
    tdos.io.screenLine("  ;V       Verify sectors only (no writes)");
    tdos.io.screenLine("  ;R       Repeat prompt for another disk");
    tdos.io.screenLine("  ;Q       Quick format (skip read-verify pass)");
    tdos.io.screenLine("  ;S       Superfloppy format at LBA 0 (ignore MBR)");
    tdos.io.screenLine("  ;L=name  Set 1..11 char volume label");
}

fn hasPrivilege() bool {
    var ni: tdos.tdos.TdosNodeInfo = .{};
    return tdos.sys.tdosNodeInfo(&ni) == 0 and (ni.priv & 0x80) != 0;
}

fn printDiskIoErr(rc: u8) void {
    switch (rc) {
        tdos.tdos.DISKIO_BUSY => tdos.io.screenLine("Disk is in use by an open file"),
        tdos.tdos.DISKIO_RO => tdos.io.screenLine("Disk is read-only"),
        tdos.tdos.DISKIO_NOPERM => tdos.io.screenLine("Privileged logon required"),
        tdos.tdos.DISKIO_IOERR => tdos.io.screenLine("Disk I/O error"),
        else => tdos.io.screenLine("Disk operation failed"),
    }
}

fn promptConfirm(msg: []const u8) bool {
    tdos.io.writeScreen(msg);
    while (true) {
        const ch: u8 = @truncate(tdos.sys.ecall(6, 0xFD, 0, 0));
        switch (ch) {
            'Y', 'y' => {
                tdos.io.writeScreen("Y\r\n");
                return true;
            },
            'N', 'n', '\r', '\n' => {
                tdos.io.writeScreen("N\r\n");
                return false;
            },
            0x03 => {
                tdos.io.writeScreen("^C\r\n");
                tdos.sys.exit();
            },
            else => tdos.io.writeScreen("\x07"),
        }
    }
}

fn currentDosDateTimeAndSerial(part_lba: u64) struct { date: u16, time: u16, vol_id: u32 } {
    var t: tdos.tdos.TdosTime = .{};
    _ = tdos.sys.tGet(&t);
    const ymd = tdos.date.cpmDaysToYmd(t.days);
    const dos_date: u16 = if (ymd.year >= 1980 and ymd.year <= 2107)
        (@as(u16, ymd.year - 1980) << 9) | (@as(u16, ymd.month) << 5) | @as(u16, ymd.day)
    else
        (1 << 5) | 1; // 1980-01-01
    const dos_time: u16 = (@as(u16, @min(t.hour, 23)) << 11) |
        (@as(u16, @min(t.min, 59)) << 5) |
        @as(u16, @min(t.sec, 59) / 2);

    var serial: u32 = (@as(u32, dos_date) << 16) ^
        (@as(u32, dos_time) *% 0x0001_0007) ^
        @as(u32, @truncate(part_lba)) ^
        (@as(u32, t.sec) << 24);
    if (serial == 0) serial = mbr.DEFAULT_DISK_SIG;
    return .{ .date = dos_date, .time = dos_time, .vol_id = serial };
}

fn writeZeroedRange(dev_idx: u8, drv: u8, start_lba: u64, sector_count: u64, buf: *[4096]u8) u8 {
    @memset(buf, 0);
    var rem = sector_count;
    var cur_lba = start_lba;
    while (rem > 0) {
        const chunk_secs: usize = @intCast(@min(rem, 8));
        const rc = tdos.tdos.diskioWriteSectors(dev_idx, drv, cur_lba, buf[0 .. chunk_secs * 512]);
        if (rc != tdos.tdos.DISKIO_OK) return rc;
        cur_lba += chunk_secs;
        rem -= chunk_secs;
    }
    return tdos.tdos.DISKIO_OK;
}

fn lockAllDeviceDrives(dev_idx: u8, locked_mask: *u16) bool {
    locked_mask.* = 0;
    var drv: u8 = 0;
    while (drv < 16) : (drv += 1) {
        var di: tdos.tdos.LocalDriveInfo = .{};
        if (tdos.tdos.diskioDriveInfo(drv, &di) == tdos.tdos.DISKIO_OK and di.dev_idx == dev_idx) {
            if (tdos.tdos.tdosLockDrive(drv, true) != 0) {
                unlockDriveMask(locked_mask.*);
                locked_mask.* = 0;
                return false;
            }
            locked_mask.* |= @as(u16, 1) << @intCast(drv);
        }
    }
    return true;
}

fn unlockDriveMask(locked_mask: u16) void {
    var drv: u8 = 0;
    while (drv < 16) : (drv += 1) {
        if ((locked_mask & (@as(u16, 1) << @intCast(drv))) != 0) {
            _ = tdos.tdos.tdosLockDrive(drv, false);
        }
    }
}

const FormatLock = struct {
    drv: u8 = 0,
    whole_device: bool = false,
    mask: u16 = 0,
    active: bool = false,

    fn acquire(drv: u8, dev_idx: u8, whole_device: bool) ?FormatLock {
        var lock: FormatLock = .{ .drv = drv, .whole_device = whole_device };
        if (whole_device) {
            if (!lockAllDeviceDrives(dev_idx, &lock.mask)) return null;
        } else {
            if (tdos.tdos.tdosLockDrive(drv, true) != 0) return null;
        }
        lock.active = true;
        return lock;
    }

    fn release(self: *FormatLock) void {
        if (!self.active) return;
        self.active = false;
        if (self.whole_device) {
            unlockDriveMask(self.mask);
            self.mask = 0;
        } else {
            _ = tdos.tdos.tdosLockDrive(self.drv, false);
        }
    }
};

fn verifyPartitionRange(dev_idx: u8, start_lba: u64, sector_count: u64, buf: *[4096]u8) u8 {
    var rem = sector_count;
    var cur_lba = start_lba;
    var done: u64 = 0;
    var last_pct: u64 = 101;
    while (rem > 0) {
        const chunk_secs: usize = @intCast(@min(rem, 8));
        const rc = tdos.tdos.diskioReadSectors(dev_idx, cur_lba, buf[0 .. chunk_secs * 512]);
        if (rc != tdos.tdos.DISKIO_OK) return rc;
        cur_lba += chunk_secs;
        rem -= chunk_secs;
        done += chunk_secs;
        const pct: u64 = (done * 100) / sector_count;
        if (pct < 100 and (last_pct > 100 or pct >= last_pct + 5)) {
            tdos.io.screenFmt("\rVerifying... {d}%", .{pct});
            last_pct = pct;
        }
    }
    tdos.io.writeScreen("\rVerifying... 100%\r\n");
    return tdos.tdos.DISKIO_OK;
}

fn formatOnce(opts: *const CliOpts) usize {
    const drv_ch: u8 = 'A' + @as(u8, @intCast(opts.drv & 0x0F));

    var dinfo: tdos.tdos.LocalDriveInfo = .{};
    if (tdos.tdos.diskioDriveInfo(opts.drv, &dinfo) != tdos.tdos.DISKIO_OK) {
        tdos.io.screenFmt("Drive {c}: is not a local disk drive\r\n", .{drv_ch});
        return 1;
    }
    if (dinfo.dev_sectors == 0) {
        tdos.io.screenFmt("Drive {c}: is not ready (disk not present)\r\n", .{drv_ch});
        return 1;
    }
    if (dinfo.hw_ro != 0 or dinfo.sw_ro != 0) {
        tdos.io.screenFmt("Drive {c}: is read-only\r\n", .{drv_ch});
        return 1;
    }
    if (dinfo.busy != 0) {
        tdos.io.screenFmt("Drive {c}: is in use by an open file or locked by another session\r\n", .{drv_ch});
        return 1;
    }
    if (dinfo.sector_size != 512) {
        tdos.io.screenFmt("Drive {c}: unsupported disk geometry\r\n", .{drv_ch});
        return 1;
    }
    if (opts.opt_s and dinfo.part_sel >= 1 and dinfo.part_sel <= 4) {
        tdos.io.screenFmt(
            "Cannot use ;S (superfloppy) on drive {c}: (assigned to fixed partition {d})\r\n",
            .{ drv_ch, dinfo.part_sel },
        );
        return 1;
    }

    var lba0: [512]u8 = undefined;
    const rrc = tdos.tdos.diskioReadSectors(dinfo.dev_idx, 0, &lba0);
    if (rrc != tdos.tdos.DISKIO_OK) {
        printDiskIoErr(rrc);
        return 1;
    }

    if (mbr.isGptProtective(&lba0)) {
        tdos.io.screenLine("GPT partition table detected; only MBR and superfloppy volumes are supported");
        return 1;
    }

    var part_lba: u64 = 0;
    var part_sectors: u64 = 0;
    var mbr_type: u8 = 0;

    if (dinfo.part_sel >= 1 and dinfo.part_sel <= 4) {
        if (!mbr.isValidMbr(&lba0)) {
            tdos.io.screenFmt("Drive {c}: expects MBR partition {d}, but no valid MBR found\r\n", .{ drv_ch, dinfo.part_sel });
            return 1;
        }
        const entries = mbr.parseEntries(&lba0);
        const e = entries[dinfo.part_sel - 1];
        if (e.part_type == mbr.TYPE_EMPTY or e.start_lba == 0 or e.sector_count == 0) {
            tdos.io.screenFmt("Drive {c}: MBR partition {d} is empty\r\n", .{ drv_ch, dinfo.part_sel });
            return 1;
        }
        part_lba = e.start_lba;
        part_sectors = e.sector_count;
        mbr_type = e.part_type;
    } else {
        if (opts.opt_s) {
            part_lba = 0;
            part_sectors = dinfo.dev_sectors;
            mbr_type = 0;
        } else if (mbr.isValidMbr(&lba0)) {
            const entries = mbr.parseEntries(&lba0);
            var found = false;
            for (entries) |e| {
                if (mbr.isFatType(e.part_type) and e.start_lba != 0 and e.sector_count != 0) {
                    part_lba = e.start_lba;
                    part_sectors = e.sector_count;
                    mbr_type = e.part_type;
                    found = true;
                    break;
                }
            }
            if (!found) {
                tdos.io.screenLine("No FAT partition found in MBR; run TDFDISK first or use ;S for superfloppy");
                return 1;
            }
        } else {
            part_lba = 0;
            part_sectors = dinfo.dev_sectors;
            mbr_type = 0;
        }
    }

    if (part_sectors == 0 or part_lba + part_sectors > dinfo.dev_sectors) {
        tdos.io.screenFmt("Drive {c}: partition exceeds device capacity\r\n", .{drv_ch});
        return 1;
    }

    var buf: [4096]u8 = @splat(0);

    if (opts.opt_v) {
        var lock = FormatLock.acquire(opts.drv, dinfo.dev_idx, part_lba == 0) orelse {
            tdos.io.screenFmt("Drive {c}: is in use or locked by another session\r\n", .{drv_ch});
            return 1;
        };
        defer lock.release();

        tdos.io.screenFmt("Verifying Drive {c}: ({d} sectors)...\r\n", .{ drv_ch, part_sectors });
        const vrc = verifyPartitionRange(dinfo.dev_idx, part_lba, part_sectors, &buf);
        if (vrc != tdos.tdos.DISKIO_OK) {
            printDiskIoErr(vrc);
            return 1;
        }
        tdos.io.writeFmt("Drive {c}: verified ({d} KB)\r\n", .{ drv_ch, part_sectors / 2 });
        return 0;
    }

    const layout = computeFormatLayout(part_sectors, part_lba, opts.req_fat, mbr_type) catch {
        tdos.io.screenFmt("Drive {c}: volume size ({d} sectors) incompatible with requested FAT format\r\n", .{ drv_ch, part_sectors });
        return 1;
    };

    if (!opts.opt_n) {
        if (opts.opt_s and dinfo.part_sel == 0 and mbr.isValidMbr(&lba0)) {
            tdos.io.screenFmt(
                "WARNING: Superfloppy mode (;S) will erase the MBR partition table and ALL partitions on Disk {d}!\r\n",
                .{dinfo.dev_idx},
            );
        }
        var msg_buf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(
            &msg_buf,
            "Format Drive {c}: as {s} ({d} KB)? All data will be lost (y/N)? ",
            .{ drv_ch, layout.fat_type.label(), part_sectors / 2 },
        ) catch "Confirm format (y/N)? ";
        if (!promptConfirm(msg)) {
            tdos.io.screenLine("Format cancelled");
            return 1;
        }
    }

    var lock = FormatLock.acquire(opts.drv, dinfo.dev_idx, layout.part_lba == 0) orelse {
        tdos.io.screenFmt("Drive {c}: is in use or locked by another session\r\n", .{drv_ch});
        return 1;
    };
    defer lock.release();

    const dt = currentDosDateTimeAndSerial(layout.part_lba);

    // 1. Write reserved area (boot sector + FAT32 FSInfo/backup + zero padding).
    if (layout.fat_type == .fat32) {
        @memset(&buf, 0);
        buildBootSector(&layout, dt.vol_id, &opts.label11, buf[0..512]);
        buildFsInfoSector(&layout, buf[512..1024]);
        @memcpy(buf[6 * 512 ..][0..512], buf[0..512]); // backup boot sector at 6
        @memcpy(buf[7 * 512 ..][0..512], buf[512..1024]); // backup FSInfo at 7
        var wrc = tdos.tdos.diskioWriteSectors(dinfo.dev_idx, opts.drv, layout.part_lba, &buf);
        if (wrc != tdos.tdos.DISKIO_OK) {
            printDiskIoErr(wrc);
            return 1;
        }
        if (layout.rsvd_sec_cnt > 8) {
            wrc = writeZeroedRange(dinfo.dev_idx, opts.drv, layout.part_lba + 8, layout.rsvd_sec_cnt - 8, &buf);
            if (wrc != tdos.tdos.DISKIO_OK) {
                printDiskIoErr(wrc);
                return 1;
            }
        }
    } else {
        buildBootSector(&layout, dt.vol_id, &opts.label11, buf[0..512]);
        var wrc = tdos.tdos.diskioWriteSectors(dinfo.dev_idx, opts.drv, layout.part_lba, buf[0..512]);
        if (wrc != tdos.tdos.DISKIO_OK) {
            printDiskIoErr(wrc);
            return 1;
        }
        if (layout.rsvd_sec_cnt > 1) {
            wrc = writeZeroedRange(dinfo.dev_idx, opts.drv, layout.part_lba + 1, layout.rsvd_sec_cnt - 1, &buf);
            if (wrc != tdos.tdos.DISKIO_OK) {
                printDiskIoErr(wrc);
                return 1;
            }
        }
    }

    // 2. Write FAT 0 and FAT 1.
    var fat_idx: u64 = 0;
    while (fat_idx < layout.num_fats) : (fat_idx += 1) {
        const fat_base = layout.part_lba + layout.rsvd_sec_cnt + fat_idx * layout.fat_sz;
        const first_chunk: usize = @intCast(@min(@as(u64, layout.fat_sz), 8));
        @memset(buf[0 .. first_chunk * 512], 0);
        buildFirstFatSector(&layout, buf[0..512]);
        var wrc = tdos.tdos.diskioWriteSectors(dinfo.dev_idx, opts.drv, fat_base, buf[0 .. first_chunk * 512]);
        if (wrc != tdos.tdos.DISKIO_OK) {
            printDiskIoErr(wrc);
            return 1;
        }
        if (layout.fat_sz > first_chunk) {
            wrc = writeZeroedRange(
                dinfo.dev_idx,
                opts.drv,
                fat_base + first_chunk,
                layout.fat_sz - first_chunk,
                &buf,
            );
            if (wrc != tdos.tdos.DISKIO_OK) {
                printDiskIoErr(wrc);
                return 1;
            }
        }
    }

    // 3. Write root directory (cluster 2 for FAT32, root_dir_sectors for FAT12/16).
    const root_base = layout.part_lba + layout.rsvd_sec_cnt + @as(u64, layout.num_fats) * layout.fat_sz;
    const root_secs: u64 = if (layout.fat_type == .fat32) layout.sec_per_clus else layout.root_dir_sectors;
    const first_root_chunk: usize = @intCast(@min(root_secs, 8));
    @memset(buf[0 .. first_root_chunk * 512], 0);
    if (opts.has_label) {
        buildRootLabelSector(&opts.label11, dt.date, dt.time, buf[0..512]);
    }
    var wrc = tdos.tdos.diskioWriteSectors(dinfo.dev_idx, opts.drv, root_base, buf[0 .. first_root_chunk * 512]);
    if (wrc != tdos.tdos.DISKIO_OK) {
        printDiskIoErr(wrc);
        return 1;
    }
    if (root_secs > first_root_chunk) {
        wrc = writeZeroedRange(
            dinfo.dev_idx,
            opts.drv,
            root_base + first_root_chunk,
            root_secs - first_root_chunk,
            &buf,
        );
        if (wrc != tdos.tdos.DISKIO_OK) {
            printDiskIoErr(wrc);
            return 1;
        }
    }

    // 4. Read-verify pass unless ;Q.
    if (!opts.opt_q) {
        const vrc = verifyPartitionRange(dinfo.dev_idx, layout.part_lba, layout.part_sectors, &buf);
        if (vrc != tdos.tdos.DISKIO_OK) {
            printDiskIoErr(vrc);
            return 1;
        }
    }

    // 5. Flush and invalidate kernel mount & sector cache.
    const frc = if (layout.part_lba == 0)
        tdos.tdos.diskioFlushDevice(dinfo.dev_idx)
    else
        tdos.tdos.diskioFlushDrive(opts.drv);
    if (frc != tdos.tdos.DISKIO_OK) {
        printDiskIoErr(frc);
        return 1;
    }

    const total_kb = (@as(u64, layout.cluster_count) * layout.sec_per_clus) / 2;
    const free_clusters: u64 = if (layout.fat_type == .fat32 and layout.cluster_count > 0)
        layout.cluster_count - 1
    else
        layout.cluster_count;
    const free_kb = (free_clusters * layout.sec_per_clus) / 2;

    tdos.io.writeFmt("Drive {c}: formatted as {s} ({d} KB total, {d} KB free)\r\n", .{
        drv_ch,
        layout.fat_type.label(),
        total_kb,
        free_kb,
    });
    return 0;
}

fn runMain() usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    const opts = parseCli(tail) catch |err| {
        switch (err) {
            error.Help => {
                printUsage();
                return 0;
            },
            error.Usage => printUsage(),
            error.InvalidDrive => tdos.io.screenLine("Invalid drive"),
            error.InvalidOption => tdos.io.screenLine("Invalid option"),
            error.ConflictingOptions => tdos.io.screenLine("Conflicting options"),
            error.InvalidLabel => tdos.io.screenLine("Invalid volume label"),
        }
        return 1;
    };

    if (tdos.tdos.diskioLookup() == null) {
        tdos.io.screenLine("No local disk driver (DISKIO unavailable)");
        return 1;
    }

    if (!hasPrivilege()) {
        tdos.io.screenLine("FORMAT requires privileged logon");
        return 1;
    }

    while (true) {
        const rc = formatOnce(&opts);
        if (!opts.opt_r) return rc;
        if (!promptConfirm("Format another disk (y/N)? ")) return rc;
    }
}

const Entry = struct {
    export fn main() callconv(.c) usize {
        return runMain();
    }
};

comptime {
    if (!builtin.is_test) _ = Entry;
}

// --- Host Unit Tests ---

test "computeFormatLayout: FAT12 1.44 MiB" {
    const l = try computeFormatLayout(2880, 0, .auto, 0);
    try std.testing.expectEqual(FatKind.fat12, l.fat_type);
    try std.testing.expectEqual(@as(u8, 1), l.sec_per_clus);
    try std.testing.expectEqual(@as(u16, 1), l.rsvd_sec_cnt);
    try std.testing.expectEqual(@as(u16, 224), l.root_ent_cnt);
    try std.testing.expectEqual(@as(u32, 9), l.fat_sz);
    try std.testing.expectEqual(@as(u32, 2847), l.cluster_count);
    try std.testing.expect(l.cluster_count <= 4084);
}

test "computeFormatLayout: FAT16 16 MiB and 64 MiB" {
    // 16 MiB = 32768 sectors
    const l16 = try computeFormatLayout(32768, 2048, .auto, mbr.TYPE_FAT16_LT32M);
    try std.testing.expectEqual(FatKind.fat16, l16.fat_type);
    try std.testing.expectEqual(@as(u8, 1), l16.sec_per_clus);
    try std.testing.expect(l16.cluster_count >= 4085 and l16.cluster_count <= 65524);
    try std.testing.expectEqual(@as(u64, 2048), l16.part_lba);

    // 64 MiB = 131072 sectors with ;FAT16 -> spc=2
    const l64 = try computeFormatLayout(131072, 2048, .fat16, 0);
    try std.testing.expectEqual(FatKind.fat16, l64.fat_type);
    try std.testing.expectEqual(@as(u8, 2), l64.sec_per_clus);
    try std.testing.expect(l64.cluster_count >= 4085 and l64.cluster_count <= 65524);
}

test "computeFormatLayout: FAT32 36 MiB, 64 MiB, and 256 MiB" {
    // 36 MiB = 73728 sectors
    const l36 = try computeFormatLayout(73728, 2048, .fat32, 0);
    try std.testing.expectEqual(FatKind.fat32, l36.fat_type);
    try std.testing.expectEqual(@as(u8, 1), l36.sec_per_clus);
    try std.testing.expectEqual(@as(u16, 32), l36.rsvd_sec_cnt);
    try std.testing.expect(l36.cluster_count >= 65525);

    // 64 MiB = 131072 sectors -> steps down from spc=2 to spc=1
    const l64 = try computeFormatLayout(131072, 2048, .auto, mbr.TYPE_FAT32_LBA);
    try std.testing.expectEqual(FatKind.fat32, l64.fat_type);
    try std.testing.expectEqual(@as(u8, 1), l64.sec_per_clus);
    try std.testing.expect(l64.cluster_count >= 65525);

    // 256 MiB = 524288 sectors -> spc=4
    const l256 = try computeFormatLayout(524288, 2048, .auto, 0);
    try std.testing.expectEqual(FatKind.fat32, l256.fat_type);
    try std.testing.expectEqual(@as(u8, 4), l256.sec_per_clus);
    try std.testing.expect(l256.cluster_count >= 65525);
}

test "computeFormatLayout: invalid size rejection and MBR-type preference" {
    // 8 MiB = 16384 sectors cannot satisfy FAT32 (>= 65525 clusters)
    try std.testing.expectError(error.VolumeSizeIncompatible, computeFormatLayout(16384, 2048, .fat32, 0));

    // 64 MiB with MBR type 0x0E (FAT16 LBA) picks FAT16; with 0x0C picks FAT32
    const pref16 = try computeFormatLayout(131072, 2048, .auto, mbr.TYPE_FAT16_LBA);
    try std.testing.expectEqual(FatKind.fat16, pref16.fat_type);

    const pref32 = try computeFormatLayout(131072, 2048, .auto, mbr.TYPE_FAT32_LBA);
    try std.testing.expectEqual(FatKind.fat32, pref32.fat_type);

    // 16 MiB with MBR type 0x0C (too small for FAT32) falls back to FAT16
    const fb16 = try computeFormatLayout(32768, 2048, .auto, mbr.TYPE_FAT32_LBA);
    try std.testing.expectEqual(FatKind.fat16, fb16.fat_type);
}

test "boot sector, backup boot sector, FSInfo, FAT0, and volume label builders" {
    const l32 = try computeFormatLayout(131072, 2048, .fat32, mbr.TYPE_FAT32_LBA);
    const label11: [11]u8 = "TURBODOS   ".*;

    var boot: [512]u8 = undefined;
    buildBootSector(&l32, 0x1234_5678, &label11, &boot);
    try std.testing.expectEqual(@as(u8, 0xEB), boot[0]);
    try std.testing.expectEqualSlices(u8, "TDOSZIG ", boot[3..11]);
    try std.testing.expectEqual(@as(u16, 512), std.mem.readInt(u16, boot[11..13], .little));
    try std.testing.expectEqual(@as(u32, 2048), std.mem.readInt(u32, boot[28..32], .little)); // BPB_HiddSec
    try std.testing.expectEqual(@as(u32, 131072), std.mem.readInt(u32, boot[32..36], .little));
    try std.testing.expectEqual(@as(u32, l32.fat_sz), std.mem.readInt(u32, boot[36..40], .little));
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, boot[48..50], .little));
    try std.testing.expectEqual(@as(u16, 6), std.mem.readInt(u16, boot[50..52], .little));
    try std.testing.expectEqual(@as(u32, 0x1234_5678), std.mem.readInt(u32, boot[67..71], .little));
    try std.testing.expectEqualSlices(u8, "TURBODOS   ", boot[71..82]);
    try std.testing.expectEqualSlices(u8, "FAT32   ", boot[82..90]);
    try std.testing.expectEqual(@as(u8, 0x55), boot[510]);
    try std.testing.expectEqual(@as(u8, 0xAA), boot[511]);
    try std.testing.expect(mbr.looksLikeFatVbr(&boot));

    // Backup boot sector equality check
    var backup: [512]u8 = boot;
    try std.testing.expectEqualSlices(u8, &boot, &backup);

    var fsi: [512]u8 = undefined;
    buildFsInfoSector(&l32, &fsi);
    try std.testing.expectEqual(@as(u32, 0x4161_5252), std.mem.readInt(u32, fsi[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0x6141_7272), std.mem.readInt(u32, fsi[484..488], .little));
    try std.testing.expectEqual(l32.cluster_count - 1, std.mem.readInt(u32, fsi[488..492], .little));
    try std.testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, fsi[492..496], .little));
    try std.testing.expectEqual(@as(u32, 0xAA55_0000), std.mem.readInt(u32, fsi[508..512], .little));

    var fat0: [512]u8 = undefined;
    buildFirstFatSector(&l32, &fat0);
    try std.testing.expectEqual(@as(u32, 0x0FFF_FFF8), std.mem.readInt(u32, fat0[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0x0FFF_FFFF), std.mem.readInt(u32, fat0[4..8], .little));
    try std.testing.expectEqual(@as(u32, 0x0FFF_FFFF), std.mem.readInt(u32, fat0[8..12], .little));

    var root: [512]u8 = undefined;
    buildRootLabelSector(&label11, 0x5821, 0x6000, &root);
    try std.testing.expectEqualSlices(u8, "TURBODOS   ", root[0..11]);
    try std.testing.expectEqual(@as(u8, 0x08), root[11]);
    try std.testing.expectEqual(@as(u16, 0x6000), std.mem.readInt(u16, root[22..24], .little));
    try std.testing.expectEqual(@as(u16, 0x5821), std.mem.readInt(u16, root[24..26], .little));

    // Also verify FAT12 & FAT16 first FAT sector and TotSec16/TotSec32
    const l12 = try computeFormatLayout(2880, 0, .fat12, 0);
    buildBootSector(&l12, 1, &label11, &boot);
    try std.testing.expectEqual(@as(u16, 2880), std.mem.readInt(u16, boot[19..21], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, boot[32..36], .little));
    try std.testing.expectEqualSlices(u8, "FAT12   ", boot[54..62]);
    buildFirstFatSector(&l12, &fat0);
    try std.testing.expectEqualSlices(u8, &.{ 0xF8, 0xFF, 0xFF }, fat0[0..3]);

    const l16 = try computeFormatLayout(131072, 2048, .fat16, 0);
    buildBootSector(&l16, 1, &label11, &boot);
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, boot[19..21], .little));
    try std.testing.expectEqual(@as(u32, 131072), std.mem.readInt(u32, boot[32..36], .little));
    try std.testing.expectEqualSlices(u8, "FAT16   ", boot[54..62]);
    buildFirstFatSector(&l16, &fat0);
    try std.testing.expectEqualSlices(u8, &.{ 0xF8, 0xFF, 0xFF, 0xFF }, fat0[0..4]);
}

test "parseCli accepts options in any order and validates labels" {
    const p1 = try parseCli("C:;N;Q;FAT32;L=MyDisk");
    try std.testing.expectEqual(@as(u8, 2), p1.drv);
    try std.testing.expect(p1.opt_n and p1.opt_q and !p1.opt_v and !p1.opt_r and !p1.opt_s);
    try std.testing.expectEqual(ReqFatType.fat32, p1.req_fat);
    try std.testing.expect(p1.has_label);
    try std.testing.expectEqualSlices(u8, "MYDISK     ", &p1.label11);

    const p2 = try parseCli("D: ;V ;S ;FAT16 ;R");
    try std.testing.expectEqual(@as(u8, 3), p2.drv);
    try std.testing.expect(p2.opt_v and p2.opt_s and p2.opt_r);
    try std.testing.expectEqual(ReqFatType.fat16, p2.req_fat);

    try std.testing.expectError(error.Help, parseCli("/?"));
    try std.testing.expectError(error.ConflictingOptions, parseCli("C: ;FAT12 ;FAT32"));
    try std.testing.expectError(error.InvalidLabel, parseCli("C: ;L=TOOLONGLABEL"));
    try std.testing.expectError(error.InvalidLabel, parseCli("C: ;L="));
    try std.testing.expectError(error.InvalidDrive, parseCli("Z:"));
}
