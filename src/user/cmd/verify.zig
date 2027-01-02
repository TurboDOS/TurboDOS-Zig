const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");
const mbr = tdos.mbr;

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

    pub fn badMark(self: FatKind) u32 {
        return switch (self) {
            .fat12 => 0xFF7,
            .fat16 => 0xFFF7,
            .fat32 => 0x0FFF_FFF7,
        };
    }
};

pub const FatBpb = struct {
    fat_type: FatKind,
    part_lba: u64,
    part_sectors: u64,
    sec_per_clus: u8,
    rsvd_sec_cnt: u16,
    num_fats: u8,
    root_ent_cnt: u16,
    root_dir_sectors: u32,
    fat_sz: u32,
    data_start_sec: u32,
    cluster_count: u32,
    root_clus: u32 = 0,
    fs_info_sec: u16 = 0,
    bk_boot_sec: u16 = 0,
};

pub const CliOpts = struct {
    drv: u8,
    opt_r: bool = false,
    opt_n: bool = false,
};

pub const CliError = error{
    Help,
    NoDrive,
    InvalidDrive,
    InvalidOption,
};

fn trimAscii(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn parseDriveToken(tok: []const u8) ?u8 {
    if (tok.len == 1 or (tok.len == 2 and tok[1] == ':')) {
        const ch = std.ascii.toUpper(tok[0]);
        if (ch >= 'A' and ch <= 'P') return ch - 'A';
    }
    return null;
}

pub fn parseCli(tail: []const u8) CliError!CliOpts {
    const trimmed = trimAscii(tail);
    if (trimmed.len == 0) return error.NoDrive;

    var drv: ?u8 = null;
    var opt_r = false;
    var opt_n = false;

    var it = std.mem.tokenizeAny(u8, trimmed, " \t");
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, "?") or std.mem.eql(u8, tok, ";?") or std.ascii.eqlIgnoreCase(tok, ";H")) {
            return error.Help;
        }
        if (tok[0] == ';') {
            if (tok.len < 2) return error.InvalidOption;
            var j: usize = 1;
            while (j < tok.len) : (j += 1) {
                switch (std.ascii.toUpper(tok[j])) {
                    'R' => opt_r = true,
                    'N' => opt_n = true,
                    ';' => {},
                    else => return error.InvalidOption,
                }
            }
            continue;
        }
        if (std.mem.indexOfScalar(u8, tok, ';')) |semi| {
            const left = tok[0..semi];
            if (left.len > 0) {
                if (drv != null) return error.InvalidDrive;
                drv = parseDriveToken(left) orelse return error.InvalidDrive;
            }
            const right = tok[semi + 1 ..];
            if (right.len == 0) return error.InvalidOption;
            for (right) |c| {
                switch (std.ascii.toUpper(c)) {
                    'R' => opt_r = true,
                    'N' => opt_n = true,
                    ';' => {},
                    else => return error.InvalidOption,
                }
            }
            continue;
        }
        if (drv != null) return error.InvalidDrive;
        drv = parseDriveToken(tok) orelse return error.InvalidDrive;
    }

    return .{
        .drv = drv orelse return error.NoDrive,
        .opt_r = opt_r,
        .opt_n = opt_n,
    };
}

/// Parses a Microsoft FAT12/16/32 BPB strictly per FATGEN103 cluster thresholds.
pub fn parseFatBpb(boot_sec: *const [512]u8, part_lba: u64, part_sectors: u64) ?FatBpb {
    if (boot_sec[510] != 0x55 or boot_sec[511] != 0xAA) return null;

    const bps = std.mem.readInt(u16, boot_sec[11..13], .little);
    if (bps != 512) return null;

    const spc = boot_sec[13];
    if (spc == 0 or spc > 128 or (spc & (spc - 1)) != 0) return null;

    const rsvd = std.mem.readInt(u16, boot_sec[14..16], .little);
    if (rsvd == 0) return null;

    const num_fats = boot_sec[16];
    if (num_fats == 0 or num_fats > 4) return null;

    const root_ent_cnt = std.mem.readInt(u16, boot_sec[17..19], .little);
    const tot_sec_16 = std.mem.readInt(u16, boot_sec[19..21], .little);
    const fat_sz_16 = std.mem.readInt(u16, boot_sec[22..24], .little);
    const tot_sec_32 = std.mem.readInt(u32, boot_sec[32..36], .little);
    const fat_sz_32 = std.mem.readInt(u32, boot_sec[36..40], .little);

    const tot_sec: u64 = if (tot_sec_16 != 0) tot_sec_16 else tot_sec_32;
    const fat_sz: u32 = if (fat_sz_16 != 0) fat_sz_16 else fat_sz_32;
    if (tot_sec == 0 or fat_sz == 0) return null;
    if (part_sectors > 0 and tot_sec > part_sectors) return null;

    const root_dir_sectors: u32 = (@as(u32, root_ent_cnt) * 32 + 511) / 512;
    const data_start_u64 = @as(u64, rsvd) + @as(u64, num_fats) * @as(u64, fat_sz) + @as(u64, root_dir_sectors);
    if (tot_sec <= data_start_u64 or data_start_u64 > 0xFFFF_FFFF) return null;

    const data_sectors = tot_sec - data_start_u64;
    const cluster_count_u64 = data_sectors / spc;
    if (cluster_count_u64 < 2 or cluster_count_u64 > 0x0FFF_FFF5) return null;
    const cluster_count: u32 = @intCast(cluster_count_u64);

    const fat_type: FatKind = if (cluster_count < 4085)
        .fat12
    else if (cluster_count < 65525)
        .fat16
    else
        .fat32;

    var bpb: FatBpb = .{
        .fat_type = fat_type,
        .part_lba = part_lba,
        .part_sectors = tot_sec,
        .sec_per_clus = spc,
        .rsvd_sec_cnt = rsvd,
        .num_fats = num_fats,
        .root_ent_cnt = root_ent_cnt,
        .root_dir_sectors = root_dir_sectors,
        .fat_sz = fat_sz,
        .data_start_sec = @intCast(data_start_u64),
        .cluster_count = cluster_count,
    };

    if (fat_type == .fat32) {
        if (root_ent_cnt != 0 or fat_sz_16 != 0) return null;
        const root_clus = std.mem.readInt(u32, boot_sec[44..48], .little) & 0x0FFF_FFFF;
        if (root_clus < 2 or root_clus >= 2 + cluster_count) return null;
        bpb.root_clus = root_clus;
        bpb.fs_info_sec = std.mem.readInt(u16, boot_sec[48..50], .little);
        bpb.bk_boot_sec = std.mem.readInt(u16, boot_sec[50..52], .little);
    }

    return bpb;
}

pub const SectorIo = struct {
    ctx: *anyopaque,
    readSec: *const fn (ctx: *anyopaque, lba: u64, buf: *[512]u8) bool,
    writeSec: *const fn (ctx: *anyopaque, lba: u64, buf: *const [512]u8) bool,
};

pub const MarkSummary = struct {
    marked: u32 = 0,
    already_bad: u32 = 0,
    in_use: u32 = 0,
    io_errors: u32 = 0,
};

fn readFatEntry(io: SectorIo, bpb: *const FatBpb, clus: u32) ?u32 {
    const fat0_lba = bpb.part_lba + bpb.rsvd_sec_cnt;
    var sec0: [512]u8 = undefined;
    switch (bpb.fat_type) {
        .fat12 => {
            const byte_off: u64 = @as(u64, clus) + (@as(u64, clus) / 2);
            const sec_off = byte_off / 512;
            const in_sec: usize = @intCast(byte_off % 512);
            if (sec_off >= bpb.fat_sz) return null;
            if (!io.readSec(io.ctx, fat0_lba + sec_off, &sec0)) return null;
            const lo: u16 = sec0[in_sec];
            var hi: u16 = 0;
            if (in_sec == 511) {
                if (sec_off + 1 >= bpb.fat_sz) return null;
                var sec1: [512]u8 = undefined;
                if (!io.readSec(io.ctx, fat0_lba + sec_off + 1, &sec1)) return null;
                hi = sec1[0];
            } else {
                hi = sec0[in_sec + 1];
            }
            const raw: u16 = lo | (hi << 8);
            return if ((clus & 1) == 0) @as(u32, raw & 0x0FFF) else @as(u32, raw >> 4);
        },
        .fat16 => {
            const byte_off: u64 = @as(u64, clus) * 2;
            const sec_off = byte_off / 512;
            const in_sec: usize = @intCast(byte_off % 512);
            if (sec_off >= bpb.fat_sz) return null;
            if (!io.readSec(io.ctx, fat0_lba + sec_off, &sec0)) return null;
            return std.mem.readInt(u16, sec0[in_sec..][0..2], .little);
        },
        .fat32 => {
            const byte_off: u64 = @as(u64, clus) * 4;
            const sec_off = byte_off / 512;
            const in_sec: usize = @intCast(byte_off % 512);
            if (sec_off >= bpb.fat_sz) return null;
            if (!io.readSec(io.ctx, fat0_lba + sec_off, &sec0)) return null;
            return std.mem.readInt(u32, sec0[in_sec..][0..4], .little) & 0x0FFF_FFFF;
        },
    }
}

fn writeFatBadAllCopies(io: SectorIo, bpb: *const FatBpb, clus: u32) bool {
    const bad = bpb.fat_type.badMark();
    var sec0: [512]u8 = undefined;
    var sec1: [512]u8 = undefined;

    for (0..bpb.num_fats) |f| {
        const fat_base = bpb.part_lba + bpb.rsvd_sec_cnt + @as(u64, f) * @as(u64, bpb.fat_sz);
        switch (bpb.fat_type) {
            .fat12 => {
                const byte_off: u64 = @as(u64, clus) + (@as(u64, clus) / 2);
                const sec_off = byte_off / 512;
                const in_sec: usize = @intCast(byte_off % 512);
                if (sec_off >= bpb.fat_sz) return false;
                if (!io.readSec(io.ctx, fat_base + sec_off, &sec0)) return false;
                if (in_sec == 511) {
                    if (sec_off + 1 >= bpb.fat_sz) return false;
                    if (!io.readSec(io.ctx, fat_base + sec_off + 1, &sec1)) return false;
                    if ((clus & 1) == 0) {
                        sec0[511] = @truncate(bad);
                        sec1[0] = (sec1[0] & 0xF0) | @as(u8, @truncate((bad >> 8) & 0x0F));
                    } else {
                        sec0[511] = (sec0[511] & 0x0F) | @as(u8, @truncate((bad << 4) & 0xF0));
                        sec1[0] = @truncate(bad >> 4);
                    }
                    if (!io.writeSec(io.ctx, fat_base + sec_off, &sec0)) return false;
                    if (!io.writeSec(io.ctx, fat_base + sec_off + 1, &sec1)) return false;
                } else {
                    if ((clus & 1) == 0) {
                        sec0[in_sec] = @truncate(bad);
                        sec0[in_sec + 1] = (sec0[in_sec + 1] & 0xF0) | @as(u8, @truncate((bad >> 8) & 0x0F));
                    } else {
                        sec0[in_sec] = (sec0[in_sec] & 0x0F) | @as(u8, @truncate((bad << 4) & 0xF0));
                        sec0[in_sec + 1] = @truncate(bad >> 4);
                    }
                    if (!io.writeSec(io.ctx, fat_base + sec_off, &sec0)) return false;
                }
            },
            .fat16 => {
                const byte_off: u64 = @as(u64, clus) * 2;
                const sec_off = byte_off / 512;
                const in_sec: usize = @intCast(byte_off % 512);
                if (sec_off >= bpb.fat_sz) return false;
                if (!io.readSec(io.ctx, fat_base + sec_off, &sec0)) return false;
                std.mem.writeInt(u16, sec0[in_sec..][0..2], @intCast(bad), .little);
                if (!io.writeSec(io.ctx, fat_base + sec_off, &sec0)) return false;
            },
            .fat32 => {
                const byte_off: u64 = @as(u64, clus) * 4;
                const sec_off = byte_off / 512;
                const in_sec: usize = @intCast(byte_off % 512);
                if (sec_off >= bpb.fat_sz) return false;
                if (!io.readSec(io.ctx, fat_base + sec_off, &sec0)) return false;
                const prev = std.mem.readInt(u32, sec0[in_sec..][0..4], .little);
                // Microsoft FAT32 spec: preserve top 4 reserved bits.
                const next = (prev & 0xF000_0000) | bad;
                std.mem.writeInt(u32, sec0[in_sec..][0..4], next, .little);
                if (!io.writeSec(io.ctx, fat_base + sec_off, &sec0)) return false;
            },
        }
    }
    return true;
}

fn updateFsInfoSector(io: SectorIo, lba: u64, decrement: u32) bool {
    var sec: [512]u8 = undefined;
    if (!io.readSec(io.ctx, lba, &sec)) return false;
    const lead = std.mem.readInt(u32, sec[0..4], .little);
    const struc = std.mem.readInt(u32, sec[484..488], .little);
    const trail = std.mem.readInt(u32, sec[508..512], .little);
    if (lead != 0x4161_5252 or struc != 0x6141_7272 or trail != 0xAA55_0000) return true;

    const free_cnt = std.mem.readInt(u32, sec[488..492], .little);
    if (free_cnt == 0xFFFF_FFFF) return true;

    const new_free = if (free_cnt >= decrement) free_cnt - decrement else 0;
    std.mem.writeInt(u32, sec[488..492], new_free, .little);
    return io.writeSec(io.ctx, lba, &sec);
}

pub fn markBadClusters(
    io: SectorIo,
    bpb: *const FatBpb,
    clusters: []const u32,
    on_in_use: ?*const fn (clus: u32) void,
) MarkSummary {
    var res: MarkSummary = .{};
    const bad = bpb.fat_type.badMark();

    for (clusters) |clus| {
        if (clus < 2 or clus >= 2 + bpb.cluster_count) continue;
        const val = readFatEntry(io, bpb, clus) orelse {
            res.io_errors += 1;
            continue;
        };
        if (val == 0) {
            if (writeFatBadAllCopies(io, bpb, clus)) {
                res.marked += 1;
            } else {
                res.io_errors += 1;
            }
        } else if (val == bad) {
            res.already_bad += 1;
        } else {
            res.in_use += 1;
            if (on_in_use) |cb| cb(clus);
        }
    }

    if (bpb.fat_type == .fat32 and res.marked > 0 and bpb.fs_info_sec != 0 and bpb.fs_info_sec < bpb.rsvd_sec_cnt) {
        if (!updateFsInfoSector(io, bpb.part_lba + bpb.fs_info_sec, res.marked)) {
            res.io_errors += 1;
        }
        if (bpb.bk_boot_sec != 0 and @as(u32, bpb.bk_boot_sec) + @as(u32, bpb.fs_info_sec) < bpb.rsvd_sec_cnt) {
            _ = updateFsInfoSector(io, bpb.part_lba + bpb.bk_boot_sec + bpb.fs_info_sec, res.marked);
        }
    }

    return res;
}

const DiskIoCtx = struct {
    dev_idx: u8,
    drv_idx: u8,

    fn readSec(raw: *anyopaque, lba: u64, buf: *[512]u8) bool {
        const self: *DiskIoCtx = @ptrCast(@alignCast(raw));
        return tdos.tdos.diskioReadSectors(self.dev_idx, lba, buf) == tdos.tdos.DISKIO_OK;
    }

    fn writeSec(raw: *anyopaque, lba: u64, buf: *const [512]u8) bool {
        const self: *DiskIoCtx = @ptrCast(@alignCast(raw));
        return tdos.tdos.diskioWriteSectors(self.dev_idx, self.drv_idx, lba, buf) == tdos.tdos.DISKIO_OK;
    }
};

fn hasPrivilege() bool {
    var ni: tdos.sys.TdosNodeInfo = .{};
    return tdos.sys.tdosNodeInfo(&ni) == 0 and (ni.priv & 0x80) != 0;
}

fn readLine(out: []u8) []const u8 {
    var rbuf: [128]u8 = @splat(0);
    rbuf[0] = @intCast(@min(out.len, 125));
    _ = tdos.sys.cReadStr(&rbuf);
    const n: usize = @min(@as(usize, rbuf[1]), out.len);
    @memcpy(out[0..n], rbuf[2 .. 2 + n]);
    tdos.io.writeScreen("\r\n");
    return trimAscii(out[0..n]);
}

fn promptYesNo(prompt: []const u8) bool {
    tdos.io.writeScreen(prompt);
    var buf: [32]u8 = undefined;
    const line = readLine(&buf);
    return line.len > 0 and (line[0] == 'Y' or line[0] == 'y');
}

fn reportInUseCluster(clus: u32) void {
    tdos.io.screenFmt("Cluster {d} is in use by a file or directory (left unchanged)\r\n", .{clus});
}

fn printUsage() void {
    tdos.io.screenLine("Usage: VERIFY d: {;R} {;N}");
    tdos.io.screenLine("  Scans every sector of local drive d: and optionally marks free bad");
    tdos.io.screenLine("  FAT clusters with the Microsoft BAD cluster marker.");
    tdos.io.screenLine("  ;R  Repeat continuously until Ctrl-C");
    tdos.io.screenLine("  ;N  Skip initial <CR> prompt");
}

const MAX_BAD_CLUSTERS: usize = 2048;

fn addBadCluster(list: *[MAX_BAD_CLUSTERS]u32, count: *usize, clus: u32) bool {
    for (list[0..count.*]) |existing| {
        if (existing == clus) return true;
    }
    if (count.* >= MAX_BAD_CLUSTERS) return false;
    list[count.*] = clus;
    count.* += 1;
    return true;
}

fn resolveDriveSpan(dinfo: *const tdos.tdos.LocalDriveInfo, lba0: *const [512]u8) ?struct { start: u64, sectors: u64 } {
    if (dinfo.part_sel >= 1 and dinfo.part_sel <= 4) {
        if (!mbr.isValidMbr(lba0)) return null;
        const table = mbr.parseEntries(lba0);
        const p = table[dinfo.part_sel - 1];
        if (p.part_type == mbr.TYPE_EMPTY or p.sector_count == 0) return null;
        const end = @as(u64, p.start_lba) + @as(u64, p.sector_count);
        if (p.start_lba == 0 or end > dinfo.dev_sectors) return null;
        return .{ .start = p.start_lba, .sectors = p.sector_count };
    }
    if (dinfo.part_sel == 0) {
        if (mbr.isValidMbr(lba0)) {
            const table = mbr.parseEntries(lba0);
            var chosen: ?mbr.PartitionEntry = null;
            for (table) |p| {
                if (p.part_type == mbr.TYPE_EMPTY or p.sector_count == 0) continue;
                if (mbr.isFatType(p.part_type)) {
                    if (chosen == null or p.status == 0x80) chosen = p;
                }
            }
            if (chosen) |p| {
                const end = @as(u64, p.start_lba) + @as(u64, p.sector_count);
                if (p.start_lba != 0 and end <= dinfo.dev_sectors) {
                    return .{ .start = p.start_lba, .sectors = p.sector_count };
                }
            }
        }
        return .{ .start = 0, .sectors = dinfo.dev_sectors };
    }
    return null;
}

fn diskGone(drv: u8, before: *const tdos.tdos.LocalDriveInfo) bool {
    var now: tdos.tdos.LocalDriveInfo = .{};
    return tdos.tdos.diskioDriveInfo(drv, &now) != tdos.tdos.DISKIO_OK or now.dev_sectors != before.dev_sectors;
}

fn verifyOnce(opts: *const CliOpts) usize {
    const drv_ch: u8 = 'A' + @as(u8, @intCast(opts.drv & 0x0F));

    var dinfo: tdos.tdos.LocalDriveInfo = .{};
    if (tdos.tdos.diskioDriveInfo(opts.drv, &dinfo) != tdos.tdos.DISKIO_OK) {
        tdos.io.screenFmt("Drive {c}: is not a local disk drive\r\n", .{drv_ch});
        return 1;
    }
    if (!opts.opt_n) {
        tdos.io.screenFmt("Insert disk to be verified in drive {c}\r\n", .{drv_ch});
        tdos.io.writeScreen("Enter <CR> to begin verifying: ");
        var dummy: [32]u8 = undefined;
        _ = readLine(&dummy);
    }

    if (tdos.tdos.tdosLockDrive(opts.drv, true) != 0) {
        tdos.io.screenLine("Unable to lockout verify drive");
        return 1;
    }
    defer _ = tdos.tdos.tdosLockDrive(opts.drv, false);

    // The disk that is in the drive now: another one can have been put in at the prompt.
    if (tdos.tdos.diskioDriveInfo(opts.drv, &dinfo) != tdos.tdos.DISKIO_OK) {
        tdos.io.screenLine("Verify drive not ready");
        return 1;
    }
    if (dinfo.dev_sectors == 0) {
        tdos.io.screenLine("Verify drive not ready");
        return 1;
    }
    if (dinfo.sector_size != 512) {
        tdos.io.screenFmt("Drive {c}: unsupported sector size ({d})\r\n", .{ drv_ch, dinfo.sector_size });
        return 1;
    }

    // Flush dirty kernel buffers before reading raw sectors.
    _ = tdos.tdos.tdosFlushBuffers(opts.drv, 0x00);

    var lba0: [512]u8 = undefined;
    if (tdos.tdos.diskioReadSectors(dinfo.dev_idx, 0, &lba0) != tdos.tdos.DISKIO_OK) {
        tdos.io.screenLine("Bad directory block");
        tdos.io.screenLine("Verify completed - unable to read sector 0");
        return 1;
    }
    if (mbr.isGptProtective(&lba0)) {
        tdos.io.screenLine("GPT partition table detected; only MBR and superfloppy volumes are supported");
        return 1;
    }

    const span = resolveDriveSpan(&dinfo, &lba0) orelse {
        tdos.io.screenLine("Verify drive not ready");
        return 1;
    };

    var boot_sec: [512]u8 = undefined;
    const boot_ok = (tdos.tdos.diskioReadSectors(dinfo.dev_idx, span.start, &boot_sec) == tdos.tdos.DISKIO_OK);
    const maybe_bpb: ?FatBpb = if (boot_ok) parseFatBpb(&boot_sec, span.start, span.sectors) else null;

    tdos.io.writeFmt("Verifying blocks on drive: {c}\r\n", .{drv_ch});

    var batch_buf: [8 * 512]u8 = undefined;
    var single_buf: [512]u8 = undefined;
    var bad_clusters: [MAX_BAD_CLUSTERS]u32 = undefined;
    var bad_cluster_count: usize = 0;
    var bad_sector_count: u64 = 0;
    var bad_system_sectors: u64 = 0;
    var excessive = false;

    const total_secs = span.sectors;
    var cur_lba = span.start;
    var rem = total_secs;
    var done: u64 = 0;
    var last_pct: u64 = 101;

    while (rem > 0 and !excessive) {
        const chunk_secs: usize = @intCast(@min(rem, 8));
        const rc = tdos.tdos.diskioReadSectors(dinfo.dev_idx, cur_lba, batch_buf[0 .. chunk_secs * 512]);
        if (rc != tdos.tdos.DISKIO_OK) {
            // A disk that was taken out has no bad blocks.
            if (diskGone(opts.drv, &dinfo)) {
                tdos.io.screenLine("\r\nVerify drive not ready");
                return 1;
            }
            // Isolate exact bad sector(s) inside the failed batch.
            for (0..chunk_secs) |i| {
                const sec_lba = cur_lba + i;
                if (tdos.tdos.diskioReadSectors(dinfo.dev_idx, sec_lba, &single_buf) != tdos.tdos.DISKIO_OK) {
                    bad_sector_count += 1;
                    if (maybe_bpb) |bpb| {
                        const data_lba = bpb.part_lba + bpb.data_start_sec;
                        if (sec_lba < data_lba) {
                            bad_system_sectors += 1;
                        } else {
                            const rel = sec_lba - data_lba;
                            const clus64 = (rel / bpb.sec_per_clus) + 2;
                            if (clus64 < 2 + bpb.cluster_count) {
                                const clus: u32 = @intCast(clus64);
                                if (!addBadCluster(&bad_clusters, &bad_cluster_count, clus)) {
                                    excessive = true;
                                    break;
                                }
                            }
                        }
                    } else if (bad_sector_count > MAX_BAD_CLUSTERS) {
                        excessive = true;
                        break;
                    }
                }
            }
        }
        cur_lba += chunk_secs;
        rem -= chunk_secs;
        done += chunk_secs;
        const pct: u64 = (done * 100) / total_secs;
        if (pct < 100 and (last_pct > 100 or pct >= last_pct + 5)) {
            tdos.io.screenFmt("\rVerifying... {d}%", .{pct});
            last_pct = pct;
        }
    }

    tdos.io.writeScreen("\rVerifying... 100%\r\n");

    if (excessive) {
        tdos.io.screenLine("Excessive bad blocks");
        return 1;
    }

    if (bad_sector_count == 0) {
        tdos.io.writeLine("Verify completed - 0 bad blocks found");
        return 0;
    }

    if (bad_system_sectors > 0) {
        tdos.io.writeLine("Bad directory block");
        tdos.io.writeFmt("  ({d} bad sector(s) in boot/FAT/system area)\r\n", .{bad_system_sectors});
    }

    const total_bad_blocks: u64 = if (maybe_bpb != null)
        @as(u64, bad_cluster_count) + bad_system_sectors
    else
        bad_sector_count;
    tdos.io.writeFmt("Verify completed - {d} bad block(s) found ({d} bad sector(s))\r\n", .{
        total_bad_blocks,
        bad_sector_count,
    });

    const bpb = maybe_bpb orelse {
        tdos.io.screenLine("Not a FAT volume; cannot mark bad clusters in FAT");
        return 1;
    };

    if (bad_cluster_count == 0) {
        return 1;
    }

    if (dinfo.hw_ro != 0 or dinfo.sw_ro != 0) {
        tdos.io.screenFmt("Drive {c}: is read-only; cannot mark bad clusters\r\n", .{drv_ch});
        return 1;
    }

    if (!promptYesNo("Mark bad blocks in directory (y/n)? ")) {
        return 0;
    }

    tdos.io.writeLine("Marking bad blocks in FAT");
    var io_ctx: DiskIoCtx = .{ .dev_idx = dinfo.dev_idx, .drv_idx = opts.drv };
    const sector_io: SectorIo = .{
        .ctx = @ptrCast(&io_ctx),
        .readSec = DiskIoCtx.readSec,
        .writeSec = DiskIoCtx.writeSec,
    };

    const summary = markBadClusters(sector_io, &bpb, bad_clusters[0..bad_cluster_count], reportInUseCluster);
    if (summary.marked > 0) {
        if (tdos.tdos.diskioFlushDrive(opts.drv) != tdos.tdos.DISKIO_OK) {
            tdos.io.screenLine("Error marking bad blocks");
            return 1;
        }
    }

    if (summary.io_errors > 0) {
        tdos.io.screenLine("Error marking bad blocks");
    }
    tdos.io.writeFmt("Marked {d} free bad cluster(s) as BAD in {s} FAT", .{
        summary.marked,
        bpb.fat_type.label(),
    });
    if (summary.already_bad > 0) {
        tdos.io.writeFmt(", {d} already marked", .{summary.already_bad});
    }
    if (summary.in_use > 0) {
        tdos.io.writeFmt(", {d} in use (unchanged)", .{summary.in_use});
    }
    tdos.io.writeStr("\r\n");
    return if (summary.io_errors > 0) 1 else 0;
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
            error.NoDrive => tdos.io.screenLine("No verify drive specified"),
            error.InvalidDrive => tdos.io.screenLine("Invalid drive"),
            error.InvalidOption => tdos.io.screenLine("Invalid option"),
        }
        return 1;
    };

    if (!hasPrivilege()) {
        tdos.io.screenLine("Non-privileged user");
        return 1;
    }

    if (tdos.tdos.diskioLookup() == null) {
        tdos.io.screenLine("Verify drive not ready");
        return 1;
    }

    while (true) {
        const rc = verifyOnce(&opts);
        if (!opts.opt_r) return rc;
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

test "verify parseCli" {
    try std.testing.expectError(error.NoDrive, parseCli(""));
    try std.testing.expectError(error.NoDrive, parseCli("   "));
    try std.testing.expectError(error.InvalidDrive, parseCli("Z:"));
    try std.testing.expectError(error.InvalidOption, parseCli("B: ;X"));
    try std.testing.expectError(error.Help, parseCli("?"));

    const o1 = try parseCli("b:");
    try std.testing.expectEqual(@as(u8, 1), o1.drv);
    try std.testing.expect(!o1.opt_r);
    try std.testing.expect(!o1.opt_n);

    const o2 = try parseCli("C:;R;N");
    try std.testing.expectEqual(@as(u8, 2), o2.drv);
    try std.testing.expect(o2.opt_r);
    try std.testing.expect(o2.opt_n);
}

const MockDisk = struct {
    data: []u8,

    fn readSec(raw: *anyopaque, lba: u64, buf: *[512]u8) bool {
        const self: *MockDisk = @ptrCast(@alignCast(raw));
        const off = std.math.mul(usize, @intCast(lba), 512) catch return false;
        if (off + 512 > self.data.len) return false;
        @memcpy(buf, self.data[off .. off + 512]);
        return true;
    }

    fn writeSec(raw: *anyopaque, lba: u64, buf: *const [512]u8) bool {
        const self: *MockDisk = @ptrCast(@alignCast(raw));
        const off = std.math.mul(usize, @intCast(lba), 512) catch return false;
        if (off + 512 > self.data.len) return false;
        @memcpy(self.data[off .. off + 512], buf);
        return true;
    }

    fn io(self: *MockDisk) SectorIo {
        return .{
            .ctx = @ptrCast(self),
            .readSec = readSec,
            .writeSec = writeSec,
        };
    }
};

test "verify Microsoft FAT12 bad cluster marking including cross-sector boundary" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 2880;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    // Minimal 1.44 MiB FAT12 BPB: rsvd=1, num_fats=2, root=224 (14 secs), fat_sz=9
    img[0] = 0xEB;
    img[1] = 0x3C;
    img[2] = 0x90;
    std.mem.writeInt(u16, img[11..13], 512, .little);
    img[13] = 1;
    std.mem.writeInt(u16, img[14..16], 1, .little);
    img[16] = 2;
    std.mem.writeInt(u16, img[17..19], 224, .little);
    std.mem.writeInt(u16, img[19..21], total_secs, .little);
    img[21] = 0xF0;
    std.mem.writeInt(u16, img[22..24], 9, .little);
    img[510] = 0x55;
    img[511] = 0xAA;

    // FAT0 at sec 1, FAT1 at sec 10; mark cluster 5 in-use (EOF 0xFFF), cluster 6 already BAD (0xFF7)
    // Cluster 341 starts at byte_off = 341 + 170 = 511 (straddles sector boundary 511/512!)
    // Cluster 340 is even (byte_off = 510): leave adjacent nibble intact (set cluster 340 = 0x123)
    const fat0 = img[512 .. 10 * 512];
    fat0[0] = 0xF0;
    fat0[1] = 0xFF;
    fat0[2] = 0xFF;
    // clus 5 (odd): byte_off = 7 -> high nibble of [7], all of [8]
    fat0[7] = 0xF0;
    fat0[8] = 0xFF;
    // clus 6 (even): byte_off = 9 -> [9] = 0xF7, low nibble [10] = 0x0F
    fat0[9] = 0xF7;
    fat0[10] = 0x0F;
    // clus 340 (even): byte_off = 510 -> [510] = 0x23, low nibble [511] = 0x01
    fat0[510] = 0x23;
    fat0[511] = 0x01;
    @memcpy(img[10 * 512 .. 19 * 512], fat0);

    const bpb = parseFatBpb(img[0..512], 0, total_secs).?;
    try std.testing.expectEqual(FatKind.fat12, bpb.fat_type);

    var md: MockDisk = .{ .data = img };
    const bads = [_]u32{ 5, 6, 341, 342 };
    const res = markBadClusters(md.io(), &bpb, &bads, null);
    try std.testing.expectEqual(@as(u32, 2), res.marked);
    try std.testing.expectEqual(@as(u32, 1), res.already_bad);
    try std.testing.expectEqual(@as(u32, 1), res.in_use);
    try std.testing.expectEqual(@as(u32, 0), res.io_errors);

    // Verify cluster 340 untouched (0x123), 341 == 0xFF7, 342 == 0xFF7, 5 == 0xFFF, and FAT0 == FAT1!
    try std.testing.expectEqual(@as(?u32, 0x123), readFatEntry(md.io(), &bpb, 340));
    try std.testing.expectEqual(@as(?u32, 0xFF7), readFatEntry(md.io(), &bpb, 341));
    try std.testing.expectEqual(@as(?u32, 0xFF7), readFatEntry(md.io(), &bpb, 342));
    try std.testing.expectEqual(@as(?u32, 0xFFF), readFatEntry(md.io(), &bpb, 5));
    try std.testing.expectEqualSlices(u8, img[512 .. 10 * 512], img[10 * 512 .. 19 * 512]);
}

test "verify Microsoft FAT32 bad cluster marking preserves top 4 bits and updates FSInfo" {
    const alloc = std.testing.allocator;
    // Small synthetic FAT32 metadata area (rsvd=32, 2 FATs of 513 secs each, plus mock part_sectors=70000)
    const meta_secs: usize = 32 + 2 * 513;
    const img = try alloc.alloc(u8, meta_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    const part_secs: u32 = 70000;
    img[0] = 0xEB;
    img[1] = 0x58;
    img[2] = 0x90;
    std.mem.writeInt(u16, img[11..13], 512, .little);
    img[13] = 1;
    std.mem.writeInt(u16, img[14..16], 32, .little);
    img[16] = 2;
    std.mem.writeInt(u32, img[32..36], part_secs, .little);
    std.mem.writeInt(u32, img[36..40], 513, .little);
    std.mem.writeInt(u32, img[44..48], 2, .little); // root_clus=2
    std.mem.writeInt(u16, img[48..50], 1, .little); // fs_info_sec=1
    std.mem.writeInt(u16, img[50..52], 6, .little); // bk_boot_sec=6
    img[510] = 0x55;
    img[511] = 0xAA;

    // Primary FSInfo at sec 1 and backup FSInfo at sec 7
    for ([_]usize{ 1, 7 }) |s| {
        const fsi = img[s * 512 ..][0..512];
        std.mem.writeInt(u32, fsi[0..4], 0x4161_5252, .little);
        std.mem.writeInt(u32, fsi[484..488], 0x6141_7272, .little);
        std.mem.writeInt(u32, fsi[488..492], 1000, .little);
        std.mem.writeInt(u32, fsi[492..496], 3, .little);
        std.mem.writeInt(u32, fsi[508..512], 0xAA55_0000, .little);
    }

    // FAT0 at sec 32, FAT1 at sec 545: cluster 2 = EOC, cluster 10 = free with top-4-bits = 0xA000_0000
    const fat0 = img[32 * 512 ..][0 .. 513 * 512];
    const fat1 = img[(32 + 513) * 512 ..][0 .. 513 * 512];
    std.mem.writeInt(u32, fat0[8..12], 0x0FFF_FFFF, .little);
    std.mem.writeInt(u32, fat0[40..44], 0xA000_0000, .little); // clus 10 free, high nibble 0xA
    @memcpy(fat1, fat0);

    const bpb = parseFatBpb(img[0..512], 0, part_secs).?;
    try std.testing.expectEqual(FatKind.fat32, bpb.fat_type);

    var md: MockDisk = .{ .data = img };
    const bads = [_]u32{ 2, 10 };
    const res = markBadClusters(md.io(), &bpb, &bads, null);
    try std.testing.expectEqual(@as(u32, 1), res.marked);
    try std.testing.expectEqual(@as(u32, 1), res.in_use);
    try std.testing.expectEqual(@as(u32, 0), res.io_errors);

    // Top 4 bits 0xA preserved in both FAT copies!
    try std.testing.expectEqual(@as(u32, 0xAFFF_FFF7), std.mem.readInt(u32, fat0[40..44], .little));
    try std.testing.expectEqual(@as(u32, 0xAFFF_FFF7), std.mem.readInt(u32, fat1[40..44], .little));
    // Root cluster 2 untouched
    try std.testing.expectEqual(@as(u32, 0x0FFF_FFFF), std.mem.readInt(u32, fat0[8..12], .little));
    // Primary and backup FSInfo free_count decremented from 1000 to 999
    try std.testing.expectEqual(@as(u32, 999), std.mem.readInt(u32, img[1 * 512 + 488 ..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 999), std.mem.readInt(u32, img[7 * 512 + 488 ..][0..4], .little));
}
