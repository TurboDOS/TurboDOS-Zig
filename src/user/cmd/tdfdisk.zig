const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");
const mbr = tdos.mbr;

const TypeSpec = union(enum) {
    auto,
    fat16_auto,
    fixed: u8,
};

fn printUsage() void {
    tdos.io.screenLine("Usage:");
    tdos.io.screenLine("  TDFDISK                         Interactive MBR partition manager");
    tdos.io.screenLine("  TDFDISK <dev>                   Interactive mode on disk <dev>");
    tdos.io.screenLine("  TDFDISK LIST                    List local block devices");
    tdos.io.screenLine("  TDFDISK PRINT <dev>             Print MBR partition table");
    tdos.io.screenLine("  TDFDISK INIT <dev> [;N]         Write empty Microsoft MBR");
    tdos.io.screenLine("  TDFDISK ADD <dev> <slot> <type> [size_mb] [;N]");
    tdos.io.screenLine("  TDFDISK DEL <dev> <slot> [;N]   Delete partition slot 1..4");
    tdos.io.screenLine("  TDFDISK TYPE <dev> <slot> <type> [;N]");
    tdos.io.screenLine("  TDFDISK ACTIVE <dev> <slot> [;N]");
    tdos.io.screenLine("Types: FAT12, FAT16, FAT32, AUTO, or 2-digit hex (01..FF, except EE)");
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

fn promptConfirm(msg: []const u8, skip_confirm: bool) bool {
    if (skip_confirm) return true;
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

fn generateDiskSig(dev: u8) u32 {
    var t: tdos.tdos.TdosTime = .{};
    _ = tdos.sys.tGet(&t);
    var sig: u32 = (@as(u32, t.days) << 16) ^
        (@as(u32, t.hour) << 12) ^
        (@as(u32, t.min) << 6) ^
        @as(u32, t.sec) ^
        (@as(u32, dev) *% 0x9E37_79B1) ^
        mbr.DEFAULT_DISK_SIG;
    if (sig == 0) sig = mbr.DEFAULT_DISK_SIG;
    return sig;
}

fn parseDevNum(tok: []const u8) ?u8 {
    return std.fmt.parseInt(u8, tok, 10) catch null;
}

fn parseSlotNum(tok: []const u8) ?usize {
    const s = std.fmt.parseInt(u8, tok, 10) catch return null;
    if (s < 1 or s > 4) return null;
    return s - 1;
}

fn parseTypeSpec(tok: []const u8) ?TypeSpec {
    if (std.ascii.eqlIgnoreCase(tok, "AUTO")) return .auto;
    if (std.ascii.eqlIgnoreCase(tok, "FAT12")) return .{ .fixed = mbr.TYPE_FAT12 };
    if (std.ascii.eqlIgnoreCase(tok, "FAT16")) return .fat16_auto;
    if (std.ascii.eqlIgnoreCase(tok, "FAT32")) return .{ .fixed = mbr.TYPE_FAT32_LBA };

    if (tok.len == 2) {
        const val = std.fmt.parseInt(u8, tok, 16) catch return null;
        if (val == mbr.TYPE_EMPTY or val == mbr.TYPE_GPT_PROTECTIVE) return null;
        return .{ .fixed = val };
    }
    return null;
}

fn resolveTypeSpec(spec: TypeSpec, sector_count: u64, start_lba: u64) u8 {
    return switch (spec) {
        .auto => mbr.suggestFatType(sector_count, start_lba),
        .fat16_auto => if (sector_count < 65536 and start_lba + sector_count < mbr.CHS_MAX_LBA)
            mbr.TYPE_FAT16_LT32M
        else
            mbr.TYPE_FAT16_LBA,
        .fixed => |t| t,
    };
}

fn printDiskHeader(info: *const tdos.tdos.DiskDevInfo) void {
    const name_len: usize = @min(@as(usize, info.name_len), info.name.len);
    const name = info.name[0..name_len];
    const mb = (info.sector_count * info.sector_size) / (1024 * 1024);
    const ro_str: []const u8 = if (info.read_only != 0) "RO" else "R/W";
    tdos.io.writeFmt("Disk {d}: {s}  {d} MB ({d} sectors) [{s}]\r\n", .{
        info.dev_idx,
        name,
        mb,
        info.sector_count,
        ro_str,
    });
}

fn cmdList() usize {
    var dinfo: tdos.tdos.DiskDevInfo = .{};
    var count: u16 = 0;
    const rc0 = tdos.tdos.diskioDevInfo(0, &dinfo, &count);
    if (count == 0 or rc0 != tdos.tdos.DISKIO_OK) {
        tdos.io.screenLine("No local disk devices found");
        return 0;
    }
    const max_devs: usize = @min(@as(usize, count), 32);
    for (0..max_devs) |i| {
        if (tdos.tdos.diskioDevInfo(@intCast(i), &dinfo, null) == tdos.tdos.DISKIO_OK) {
            printDiskHeader(&dinfo);
        }
    }
    return 0;
}

fn loadDeviceInfo(dev: u8, info: *tdos.tdos.DiskDevInfo) bool {
    var count: u16 = 0;
    const rc = tdos.tdos.diskioDevInfo(dev, info, &count);
    if (rc != tdos.tdos.DISKIO_OK) {
        tdos.io.screenFmt("Disk {d} not found\r\n", .{dev});
        return false;
    }
    if (info.sector_size != 512 or info.sector_count == 0) {
        tdos.io.screenFmt("Disk {d}: unsupported geometry\r\n", .{dev});
        return false;
    }
    return true;
}

fn checkWritable(info: *const tdos.tdos.DiskDevInfo) bool {
    if (info.read_only != 0) {
        tdos.io.screenLine("Disk is read-only");
        return false;
    }
    if (info.busy != 0) {
        tdos.io.screenLine("Disk is in use by an open file");
        return false;
    }
    return true;
}

fn printPartitionRows(entries: *const [4]mbr.PartitionEntry, disk_sig: u32, dirty: bool) void {
    tdos.io.writeFmt("Disk Signature: 0x{X:0>8}{s}\r\n", .{
        disk_sig,
        if (dirty) " (modified)" else "",
    });
    tdos.io.writeLine("# Boot Type               Start LBA     Sectors   Size MB");
    var any = false;
    for (entries, 0..) |e, idx| {
        if (e.part_type == mbr.TYPE_EMPTY) continue;
        any = true;
        const boot_ch: u8 = if (e.status == 0x80) '*' else ' ';
        const tname = mbr.typeName(e.part_type);
        const mb: u64 = @as(u64, e.sector_count) / 2048;
        tdos.io.writeFmt("{d}  {c}   0x{X:0>2} {s:<14} {d:>9} {d:>11} {d:>9}\r\n", .{
            idx + 1,
            boot_ch,
            e.part_type,
            tname,
            e.start_lba,
            e.sector_count,
            mb,
        });
    }
    if (!any) {
        tdos.io.writeLine("  (no partitions defined)");
    }
}

fn cmdPrint(dev: u8) usize {
    var dinfo: tdos.tdos.DiskDevInfo = .{};
    if (!loadDeviceInfo(dev, &dinfo)) return 1;
    printDiskHeader(&dinfo);

    var sec: [512]u8 = undefined;
    const rc = tdos.tdos.diskioReadSectors(dev, 0, &sec);
    if (rc != tdos.tdos.DISKIO_OK) {
        printDiskIoErr(rc);
        return 1;
    }

    if (mbr.isGptProtective(&sec)) {
        tdos.io.writeLine("GPT protective MBR (type 0xEE)");
        return 0;
    }
    if (!mbr.isValidMbr(&sec)) {
        tdos.io.writeLine("No MBR partition table");
        return 0;
    }

    const entries = mbr.parseEntries(&sec);
    const sig = mbr.readDiskSignature(&sec);
    printPartitionRows(&entries, sig, false);
    return 0;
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

fn writeAndFlushMbr(
    dev: u8,
    sec: *[512]u8,
    entries: *const [4]mbr.PartitionEntry,
    disk_sig: u32,
    preserve_boot: bool,
) bool {
    var mask: u16 = 0;
    if (!lockAllDeviceDrives(dev, &mask)) {
        tdos.io.screenLine("Disk is in use or locked by another session");
        return false;
    }
    defer unlockDriveMask(mask);

    mbr.writeTable(sec, entries, disk_sig, preserve_boot);
    const wrc = tdos.tdos.diskioWriteSectors(dev, 0xFF, 0, sec);
    if (wrc != tdos.tdos.DISKIO_OK) {
        printDiskIoErr(wrc);
        return false;
    }
    const frc = tdos.tdos.diskioFlushDevice(dev);
    if (frc != tdos.tdos.DISKIO_OK) {
        printDiskIoErr(frc);
        return false;
    }
    return true;
}

fn printValidateError(err: mbr.ValidateError) void {
    switch (err) {
        error.TooManyActive => tdos.io.screenLine("Error: multiple active partitions"),
        error.InvalidStatus => tdos.io.screenLine("Error: invalid partition status byte"),
        error.GptNotSupported => tdos.io.screenLine("GPT protective MBR (type 0xEE) not supported"),
        error.InvalidBounds => tdos.io.screenLine("Error: partition exceeds disk bounds"),
        error.OverlappingPartitions => tdos.io.screenLine("Error: partitions overlap"),
    }
}

fn cmdInit(dev: u8, opt_n: bool) usize {
    if (!hasPrivilege()) {
        tdos.io.screenLine("TDFDISK requires privileged logon");
        return 1;
    }
    var dinfo: tdos.tdos.DiskDevInfo = .{};
    if (!loadDeviceInfo(dev, &dinfo)) return 1;
    if (!checkWritable(&dinfo)) return 1;

    var sec: [512]u8 = undefined;
    const rc = tdos.tdos.diskioReadSectors(dev, 0, &sec);
    if (rc != tdos.tdos.DISKIO_OK) {
        printDiskIoErr(rc);
        return 1;
    }
    if (mbr.isGptProtective(&sec)) {
        tdos.io.screenLine("GPT protective MBR (type 0xEE) detected; refusing to overwrite");
        return 1;
    }

    if (!opt_n and mbr.looksLikeFatVbr(&sec)) {
        tdos.io.screenFmt("WARNING: Disk {d} holds a FAT volume; all its files will be lost!\r\n", .{dev});
    }

    var msg_buf: [80]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "Initialize empty MBR on Disk {d} (y/N)? ", .{dev}) catch "Initialize MBR (y/N)? ";
    if (!promptConfirm(msg, opt_n)) {
        tdos.io.screenLine("Cancelled");
        return 1;
    }

    const sig = generateDiskSig(dev);
    const empty_entries: [4]mbr.PartitionEntry = @splat(.{});
    if (!writeAndFlushMbr(dev, &sec, &empty_entries, sig, false)) return 1;
    tdos.io.writeFmt("MBR initialized on Disk {d}\r\n", .{dev});
    return 0;
}

fn cmdAdd(dev: u8, slot: usize, spec: TypeSpec, size_mb: u64, opt_n: bool) usize {
    if (!hasPrivilege()) {
        tdos.io.screenLine("TDFDISK requires privileged logon");
        return 1;
    }
    var dinfo: tdos.tdos.DiskDevInfo = .{};
    if (!loadDeviceInfo(dev, &dinfo)) return 1;
    if (!checkWritable(&dinfo)) return 1;

    var sec: [512]u8 = undefined;
    const rc = tdos.tdos.diskioReadSectors(dev, 0, &sec);
    if (rc != tdos.tdos.DISKIO_OK) {
        printDiskIoErr(rc);
        return 1;
    }
    if (mbr.isGptProtective(&sec)) {
        tdos.io.screenLine("GPT protective MBR (type 0xEE) detected; refusing to modify");
        return 1;
    }
    if (mbr.looksLikeFatVbr(&sec)) {
        tdos.io.screenFmt(
            "Disk {d} holds a FAT volume without a partition table. Run TDFDISK INIT {d} first to erase it.\r\n",
            .{ dev, dev },
        );
        return 1;
    }

    var entries: [4]mbr.PartitionEntry = @splat(.{});
    var preserve_boot = false;
    var sig: u32 = generateDiskSig(dev);
    if (mbr.isValidMbr(&sec)) {
        entries = mbr.parseEntries(&sec);
        preserve_boot = true;
        const cur_sig = mbr.readDiskSignature(&sec);
        if (cur_sig != 0) sig = cur_sig;
    }

    if (entries[slot].part_type != mbr.TYPE_EMPTY) {
        tdos.io.screenFmt("Partition slot {d} is already in use\r\n", .{slot + 1});
        return 1;
    }

    const req_sectors: u64 = std.math.mul(u64, size_mb, 2048) catch {
        tdos.io.screenLine("Requested size too large");
        return 1;
    };
    const gap = mbr.findFreeGap(&entries, dinfo.sector_count, req_sectors) orelse {
        tdos.io.screenLine("No contiguous free space available");
        return 1;
    };

    const ptype = resolveTypeSpec(spec, gap.sector_count, gap.start_lba);
    entries[slot] = .{
        .status = 0x00,
        .part_type = ptype,
        .start_lba = @intCast(gap.start_lba),
        .sector_count = @intCast(gap.sector_count),
    };

    mbr.validateTable(&entries, dinfo.sector_count) catch |err| {
        printValidateError(err);
        return 1;
    };

    var msg_buf: [128]u8 = undefined;
    const mb = gap.sector_count / 2048;
    const msg = std.fmt.bufPrint(
        &msg_buf,
        "Add slot {d} (0x{X:0>2} {s}, {d} MB at LBA {d}) on Disk {d} (y/N)? ",
        .{ slot + 1, ptype, mbr.typeName(ptype), mb, gap.start_lba, dev },
    ) catch "Add partition (y/N)? ";
    if (!promptConfirm(msg, opt_n)) {
        tdos.io.screenLine("Cancelled");
        return 1;
    }

    if (!writeAndFlushMbr(dev, &sec, &entries, sig, preserve_boot)) return 1;
    tdos.io.writeFmt("Partition {d} added on Disk {d}\r\n", .{ slot + 1, dev });
    return 0;
}

fn loadValidMbrForEdit(dev: u8, dinfo: *tdos.tdos.DiskDevInfo, sec: *[512]u8, entries: *[4]mbr.PartitionEntry, sig: *u32) bool {
    if (!loadDeviceInfo(dev, dinfo)) return false;
    if (!checkWritable(dinfo)) return false;

    const rc = tdos.tdos.diskioReadSectors(dev, 0, sec);
    if (rc != tdos.tdos.DISKIO_OK) {
        printDiskIoErr(rc);
        return false;
    }
    if (mbr.isGptProtective(sec)) {
        tdos.io.screenLine("GPT protective MBR (type 0xEE) detected; refusing to modify");
        return false;
    }
    if (!mbr.isValidMbr(sec)) {
        tdos.io.screenLine("No valid MBR partition table on disk");
        return false;
    }
    entries.* = mbr.parseEntries(sec);
    const cur_sig = mbr.readDiskSignature(sec);
    sig.* = if (cur_sig != 0) cur_sig else generateDiskSig(dev);
    return true;
}

fn cmdDel(dev: u8, slot: usize, opt_n: bool) usize {
    if (!hasPrivilege()) {
        tdos.io.screenLine("TDFDISK requires privileged logon");
        return 1;
    }
    var dinfo: tdos.tdos.DiskDevInfo = .{};
    var sec: [512]u8 = undefined;
    var entries: [4]mbr.PartitionEntry = undefined;
    var sig: u32 = 0;
    if (!loadValidMbrForEdit(dev, &dinfo, &sec, &entries, &sig)) return 1;

    if (entries[slot].part_type == mbr.TYPE_EMPTY) {
        tdos.io.screenFmt("Partition slot {d} is already empty\r\n", .{slot + 1});
        return 1;
    }

    var msg_buf: [80]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "Delete partition {d} on Disk {d} (y/N)? ", .{ slot + 1, dev }) catch "Delete partition (y/N)? ";
    if (!promptConfirm(msg, opt_n)) {
        tdos.io.screenLine("Cancelled");
        return 1;
    }

    entries[slot] = .{};
    if (!writeAndFlushMbr(dev, &sec, &entries, sig, true)) return 1;
    tdos.io.writeFmt("Partition {d} deleted on Disk {d}\r\n", .{ slot + 1, dev });
    return 0;
}

fn cmdType(dev: u8, slot: usize, spec: TypeSpec, opt_n: bool) usize {
    if (!hasPrivilege()) {
        tdos.io.screenLine("TDFDISK requires privileged logon");
        return 1;
    }
    var dinfo: tdos.tdos.DiskDevInfo = .{};
    var sec: [512]u8 = undefined;
    var entries: [4]mbr.PartitionEntry = undefined;
    var sig: u32 = 0;
    if (!loadValidMbrForEdit(dev, &dinfo, &sec, &entries, &sig)) return 1;

    if (entries[slot].part_type == mbr.TYPE_EMPTY) {
        tdos.io.screenFmt("Partition slot {d} is empty\r\n", .{slot + 1});
        return 1;
    }

    const new_type = resolveTypeSpec(spec, entries[slot].sector_count, entries[slot].start_lba);
    var msg_buf: [96]u8 = undefined;
    const msg = std.fmt.bufPrint(
        &msg_buf,
        "Change slot {d} type to 0x{X:0>2} {s} on Disk {d} (y/N)? ",
        .{ slot + 1, new_type, mbr.typeName(new_type), dev },
    ) catch "Change partition type (y/N)? ";
    if (!promptConfirm(msg, opt_n)) {
        tdos.io.screenLine("Cancelled");
        return 1;
    }

    entries[slot].part_type = new_type;
    mbr.validateTable(&entries, dinfo.sector_count) catch |err| {
        printValidateError(err);
        return 1;
    };
    if (!writeAndFlushMbr(dev, &sec, &entries, sig, true)) return 1;
    tdos.io.writeFmt("Partition {d} type updated on Disk {d}\r\n", .{ slot + 1, dev });
    return 0;
}

fn cmdActive(dev: u8, slot: usize, opt_n: bool) usize {
    if (!hasPrivilege()) {
        tdos.io.screenLine("TDFDISK requires privileged logon");
        return 1;
    }
    var dinfo: tdos.tdos.DiskDevInfo = .{};
    var sec: [512]u8 = undefined;
    var entries: [4]mbr.PartitionEntry = undefined;
    var sig: u32 = 0;
    if (!loadValidMbrForEdit(dev, &dinfo, &sec, &entries, &sig)) return 1;

    if (!mbr.setActive(&entries, slot)) {
        tdos.io.screenFmt("Partition slot {d} is empty\r\n", .{slot + 1});
        return 1;
    }

    var msg_buf: [80]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "Set partition {d} active on Disk {d} (y/N)? ", .{ slot + 1, dev }) catch "Set active (y/N)? ";
    if (!promptConfirm(msg, opt_n)) {
        tdos.io.screenLine("Cancelled");
        return 1;
    }

    if (!writeAndFlushMbr(dev, &sec, &entries, sig, true)) return 1;
    tdos.io.writeFmt("Partition {d} marked active on Disk {d}\r\n", .{ slot + 1, dev });
    return 0;
}

// --- Interactive Mode ---

const InteractiveState = struct {
    dev: u8 = 0,
    dinfo: tdos.tdos.DiskDevInfo = .{},
    sec: [512]u8 = @splat(0),
    entries: [4]mbr.PartitionEntry = @splat(.{}),
    sig: u32 = mbr.DEFAULT_DISK_SIG,
    preserve_boot: bool = false,
    holds_fat_vbr: bool = false,
    dirty: bool = false,
};

fn loadInteractiveDisk(dev: u8, st: *InteractiveState) bool {
    var dinfo: tdos.tdos.DiskDevInfo = .{};
    if (!loadDeviceInfo(dev, &dinfo)) return false;

    var sec: [512]u8 = undefined;
    const rc = tdos.tdos.diskioReadSectors(dev, 0, &sec);
    if (rc != tdos.tdos.DISKIO_OK) {
        printDiskIoErr(rc);
        return false;
    }
    if (mbr.isGptProtective(&sec)) {
        tdos.io.screenLine("GPT protective MBR (type 0xEE) detected; refusing to edit");
        return false;
    }

    st.dev = dev;
    st.dinfo = dinfo;
    st.sec = sec;
    st.holds_fat_vbr = mbr.looksLikeFatVbr(&sec);
    st.dirty = false;
    if (mbr.isValidMbr(&sec)) {
        st.entries = mbr.parseEntries(&sec);
        const cur_sig = mbr.readDiskSignature(&sec);
        st.sig = if (cur_sig != 0) cur_sig else generateDiskSig(dev);
        st.preserve_boot = true;
    } else {
        st.entries = @splat(.{});
        st.sig = generateDiskSig(dev);
        st.preserve_boot = false;
        if (st.holds_fat_vbr) {
            tdos.io.screenFmt(
                "WARNING: Disk {d} holds a FAT volume without a partition table.\r\nWriting a partition table will erase all its files!\r\n",
                .{dev},
            );
        } else {
            tdos.io.screenLine("No valid MBR found; editing empty MBR table in memory.");
        }
    }
    return true;
}

fn selectDiskInteractive(st: *InteractiveState) bool {
    var dinfo: tdos.tdos.DiskDevInfo = .{};
    var count: u16 = 0;
    const rc0 = tdos.tdos.diskioDevInfo(0, &dinfo, &count);
    if (count == 0 or rc0 != tdos.tdos.DISKIO_OK) {
        tdos.io.screenLine("No local disk devices found");
        return false;
    }
    const max_devs: usize = @min(@as(usize, count), 32);
    for (0..max_devs) |i| {
        if (tdos.tdos.diskioDevInfo(@intCast(i), &dinfo, null) == tdos.tdos.DISKIO_OK) {
            printDiskHeader(&dinfo);
        }
    }

    var line_buf: [130]u8 = undefined;
    while (true) {
        const line = tdos.io.readPromptLine("Select disk number (or Q to quit): ", &line_buf) orelse continue;
        if (std.ascii.eqlIgnoreCase(line, "Q") or std.ascii.eqlIgnoreCase(line, "QUIT")) return false;
        const dev = parseDevNum(line) orelse {
            tdos.io.screenLine("Invalid disk number");
            continue;
        };
        if (loadInteractiveDisk(dev, st)) return true;
    }
}

fn promptSlot(line_buf: *[130]u8) ?usize {
    const s = tdos.io.readPromptLine("Partition slot (1-4): ", line_buf) orelse return null;
    const slot = parseSlotNum(s) orelse {
        tdos.io.screenLine("Invalid slot (must be 1..4)");
        return null;
    };
    return slot;
}

fn runInteractive(initial_dev: ?u8) usize {
    var st: InteractiveState = .{};
    if (initial_dev) |dev| {
        if (!loadInteractiveDisk(dev, &st)) return 1;
    } else {
        if (!selectDiskInteractive(&st)) return 0;
    }

    printDiskHeader(&st.dinfo);
    printPartitionRows(&st.entries, st.sig, st.dirty);

    var line_buf: [130]u8 = undefined;
    while (true) {
        const raw = tdos.io.readPromptLine("N)ew D)elete T)ype A)ctive P)rint W)rite S)elect Q)uit: ", &line_buf) orelse continue;
        const cmd = std.mem.trim(u8, raw, " \t");
        if (cmd.len == 0) continue;

        const ch = std.ascii.toUpper(cmd[0]);
        switch (ch) {
            'P' => {
                printDiskHeader(&st.dinfo);
                printPartitionRows(&st.entries, st.sig, st.dirty);
            },
            'N' => {
                const slot = promptSlot(&line_buf) orelse continue;
                if (st.entries[slot].part_type != mbr.TYPE_EMPTY) {
                    tdos.io.screenFmt("Partition slot {d} is already in use\r\n", .{slot + 1});
                    continue;
                }
                const sz_str = tdos.io.readPromptLine("Size in MB (0 or Enter for max): ", &line_buf);
                const size_mb: u64 = if (sz_str) |s| (std.fmt.parseInt(u64, s, 10) catch {
                    tdos.io.screenLine("Invalid size");
                    continue;
                }) else 0;

                const req_sectors = std.math.mul(u64, size_mb, 2048) catch {
                    tdos.io.screenLine("Requested size too large");
                    continue;
                };
                const gap = mbr.findFreeGap(&st.entries, st.dinfo.sector_count, req_sectors) orelse {
                    tdos.io.screenLine("No contiguous free space available");
                    continue;
                };

                const t_str = tdos.io.readPromptLine("Type (AUTO, FAT12, FAT16, FAT32, or hex) [AUTO]: ", &line_buf) orelse "AUTO";
                const spec = parseTypeSpec(t_str) orelse {
                    tdos.io.screenLine("Invalid partition type");
                    continue;
                };
                const ptype = resolveTypeSpec(spec, gap.sector_count, gap.start_lba);

                var trial = st.entries;
                trial[slot] = .{
                    .status = 0x00,
                    .part_type = ptype,
                    .start_lba = @intCast(gap.start_lba),
                    .sector_count = @intCast(gap.sector_count),
                };
                mbr.validateTable(&trial, st.dinfo.sector_count) catch |err| {
                    printValidateError(err);
                    continue;
                };
                st.entries = trial;
                st.dirty = true;
                tdos.io.writeFmt("Slot {d}: 0x{X:0>2} {s}, LBA {d}, {d} MB (pending write)\r\n", .{
                    slot + 1,
                    ptype,
                    mbr.typeName(ptype),
                    gap.start_lba,
                    gap.sector_count / 2048,
                });
            },
            'D' => {
                const slot = promptSlot(&line_buf) orelse continue;
                if (st.entries[slot].part_type == mbr.TYPE_EMPTY) {
                    tdos.io.screenFmt("Partition slot {d} is already empty\r\n", .{slot + 1});
                    continue;
                }
                st.entries[slot] = .{};
                st.dirty = true;
                tdos.io.writeFmt("Slot {d} cleared (pending write)\r\n", .{slot + 1});
            },
            'T' => {
                const slot = promptSlot(&line_buf) orelse continue;
                if (st.entries[slot].part_type == mbr.TYPE_EMPTY) {
                    tdos.io.screenFmt("Partition slot {d} is empty\r\n", .{slot + 1});
                    continue;
                }
                const t_str = tdos.io.readPromptLine("Type (AUTO, FAT12, FAT16, FAT32, or hex): ", &line_buf) orelse continue;
                const spec = parseTypeSpec(t_str) orelse {
                    tdos.io.screenLine("Invalid partition type");
                    continue;
                };
                const new_type = resolveTypeSpec(spec, st.entries[slot].sector_count, st.entries[slot].start_lba);
                st.entries[slot].part_type = new_type;
                st.dirty = true;
                tdos.io.writeFmt("Slot {d} type set to 0x{X:0>2} {s} (pending write)\r\n", .{
                    slot + 1,
                    new_type,
                    mbr.typeName(new_type),
                });
            },
            'A' => {
                const slot = promptSlot(&line_buf) orelse continue;
                if (!mbr.setActive(&st.entries, slot)) {
                    tdos.io.screenFmt("Partition slot {d} is empty\r\n", .{slot + 1});
                    continue;
                }
                st.dirty = true;
                tdos.io.writeFmt("Slot {d} marked active (pending write)\r\n", .{slot + 1});
            },
            'W' => {
                if (!hasPrivilege()) {
                    tdos.io.screenLine("TDFDISK requires privileged logon");
                    continue;
                }
                if (!checkWritable(&st.dinfo)) continue;
                mbr.validateTable(&st.entries, st.dinfo.sector_count) catch |err| {
                    printValidateError(err);
                    continue;
                };
                if (st.holds_fat_vbr) {
                    tdos.io.screenFmt("WARNING: Disk {d} holds a FAT volume; all its files will be lost!\r\n", .{st.dev});
                }
                var msg_buf: [80]u8 = undefined;
                const msg = std.fmt.bufPrint(&msg_buf, "Write MBR to Disk {d} (y/N)? ", .{st.dev}) catch "Write MBR (y/N)? ";
                if (!promptConfirm(msg, false)) continue;
                if (writeAndFlushMbr(st.dev, &st.sec, &st.entries, st.sig, st.preserve_boot)) {
                    st.dirty = false;
                    st.preserve_boot = true;
                    st.holds_fat_vbr = false;
                    tdos.io.writeFmt("MBR written to Disk {d}\r\n", .{st.dev});
                }
            },
            'S' => {
                if (st.dirty) {
                    if (!promptConfirm("Discard unsaved changes (y/N)? ", false)) continue;
                }
                if (!selectDiskInteractive(&st)) return 0;
                printDiskHeader(&st.dinfo);
                printPartitionRows(&st.entries, st.sig, st.dirty);
            },
            'Q' => {
                if (st.dirty) {
                    if (!promptConfirm("Discard unsaved changes and quit (y/N)? ", false)) continue;
                }
                return 0;
            },
            else => {
                tdos.io.screenLine("Commands: N)ew D)elete T)ype A)ctive P)rint W)rite S)elect Q)uit");
            },
        }
    }
}

const ParsedTail = struct {
    args: [8][]const u8 = undefined,
    argc: usize = 0,
    opt_n: bool = false,
};

fn parseCliTail(tail: []const u8) !ParsedTail {
    var out: ParsedTail = .{};
    var rest = tail;
    while (tdos.args.nextToken(&rest)) |tok| {
        const sp = tdos.args.splitOption(tok);
        if (sp.opt) |opt_str| {
            var parts = std.mem.splitScalar(u8, opt_str, ';');
            while (parts.next()) |p| {
                if (p.len == 0) return error.InvalidOption;
                for (p) |c| {
                    if (std.ascii.toUpper(c) == 'N') {
                        out.opt_n = true;
                    } else {
                        return error.InvalidOption;
                    }
                }
            }
        }
        if (sp.main.len > 0) {
            if (out.argc >= out.args.len) return error.TooManyArgs;
            out.args[out.argc] = sp.main;
            out.argc += 1;
        }
    }
    return out;
}

fn runMain() usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    const parsed = parseCliTail(tail) catch |err| {
        switch (err) {
            error.InvalidOption => tdos.io.screenLine("Invalid option"),
            error.TooManyArgs => printUsage(),
        }
        return 1;
    };

    if (parsed.argc >= 1 and (std.mem.eql(u8, parsed.args[0], "/?") or std.ascii.eqlIgnoreCase(parsed.args[0], "HELP"))) {
        printUsage();
        return 0;
    }

    if (tdos.tdos.diskioLookup() == null) {
        tdos.io.screenLine("No local disk driver (DISKIO unavailable)");
        return 1;
    }

    if (parsed.argc == 0) {
        return runInteractive(null);
    }

    const cmd = parsed.args[0];
    if (std.ascii.eqlIgnoreCase(cmd, "LIST")) {
        if (parsed.argc != 1) {
            printUsage();
            return 1;
        }
        return cmdList();
    }

    if (std.ascii.eqlIgnoreCase(cmd, "PRINT")) {
        if (parsed.argc != 2) {
            printUsage();
            return 1;
        }
        const dev = parseDevNum(parsed.args[1]) orelse {
            tdos.io.screenLine("Invalid disk number");
            return 1;
        };
        return cmdPrint(dev);
    }

    if (std.ascii.eqlIgnoreCase(cmd, "INIT")) {
        if (parsed.argc != 2) {
            printUsage();
            return 1;
        }
        const dev = parseDevNum(parsed.args[1]) orelse {
            tdos.io.screenLine("Invalid disk number");
            return 1;
        };
        return cmdInit(dev, parsed.opt_n);
    }

    if (std.ascii.eqlIgnoreCase(cmd, "ADD")) {
        if (parsed.argc < 4 or parsed.argc > 5) {
            printUsage();
            return 1;
        }
        const dev = parseDevNum(parsed.args[1]) orelse {
            tdos.io.screenLine("Invalid disk number");
            return 1;
        };
        const slot = parseSlotNum(parsed.args[2]) orelse {
            tdos.io.screenLine("Invalid slot (must be 1..4)");
            return 1;
        };
        const spec = parseTypeSpec(parsed.args[3]) orelse {
            tdos.io.screenLine("Invalid partition type");
            return 1;
        };
        const size_mb: u64 = if (parsed.argc == 5) (std.fmt.parseInt(u64, parsed.args[4], 10) catch {
            tdos.io.screenLine("Invalid size_mb");
            return 1;
        }) else 0;
        return cmdAdd(dev, slot, spec, size_mb, parsed.opt_n);
    }

    if (std.ascii.eqlIgnoreCase(cmd, "DEL")) {
        if (parsed.argc != 3) {
            printUsage();
            return 1;
        }
        const dev = parseDevNum(parsed.args[1]) orelse {
            tdos.io.screenLine("Invalid disk number");
            return 1;
        };
        const slot = parseSlotNum(parsed.args[2]) orelse {
            tdos.io.screenLine("Invalid slot (must be 1..4)");
            return 1;
        };
        return cmdDel(dev, slot, parsed.opt_n);
    }

    if (std.ascii.eqlIgnoreCase(cmd, "TYPE")) {
        if (parsed.argc != 4) {
            printUsage();
            return 1;
        }
        const dev = parseDevNum(parsed.args[1]) orelse {
            tdos.io.screenLine("Invalid disk number");
            return 1;
        };
        const slot = parseSlotNum(parsed.args[2]) orelse {
            tdos.io.screenLine("Invalid slot (must be 1..4)");
            return 1;
        };
        const spec = parseTypeSpec(parsed.args[3]) orelse {
            tdos.io.screenLine("Invalid partition type");
            return 1;
        };
        return cmdType(dev, slot, spec, parsed.opt_n);
    }

    if (std.ascii.eqlIgnoreCase(cmd, "ACTIVE")) {
        if (parsed.argc != 3) {
            printUsage();
            return 1;
        }
        const dev = parseDevNum(parsed.args[1]) orelse {
            tdos.io.screenLine("Invalid disk number");
            return 1;
        };
        const slot = parseSlotNum(parsed.args[2]) orelse {
            tdos.io.screenLine("Invalid slot (must be 1..4)");
            return 1;
        };
        return cmdActive(dev, slot, parsed.opt_n);
    }

    if (parsed.argc == 1) {
        if (parseDevNum(cmd)) |dev| {
            return runInteractive(dev);
        }
    }

    printUsage();
    return 1;
}

const Entry = struct {
    export fn main() callconv(.c) usize {
        return runMain();
    }
};

comptime {
    if (!builtin.is_test) _ = Entry;
}
