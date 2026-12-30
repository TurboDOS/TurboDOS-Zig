const std = @import("std");
const tdos = @import("libtdos");

var wild_matches: [512][11]u8 = undefined;

fn askOkToRename(src_str: []const u8, dst_str: []const u8) bool {
    var pbuf: [64]u8 = undefined;
    const p = std.fmt.bufPrint(&pbuf, "{s} -> {s} Ok to rename (y/n)? ", .{ src_str, dst_str }) catch
        "Ok to rename (y/n)? ";
    return tdos.io.promptYesNo(p);
}

fn renameOne(
    drv: u8,
    use_fatdir: bool,
    old_dir: []const u8,
    new_dir: []const u8,
    src11: *const [11]u8,
    dst11: *const [11]u8,
    force_fatdir: bool,
) bool {
    var src_buf: [12]u8 = undefined;
    var dst_buf: [12]u8 = undefined;
    const src_str = tdos.path.formatName83Trimmed(src11, &src_buf);
    const dst_str = tdos.path.formatName83Trimmed(dst11, &dst_buf);

    if (old_dir.len == 0 and new_dir.len == 0 and !force_fatdir) {
        var ren_fcb: [36]u8 = @splat(0);
        ren_fcb[0] = drv + 1;
        @memcpy(ren_fcb[1..12], src11);
        @memcpy(ren_fcb[17..28], dst11);
        if (tdos.sys.fRename(&ren_fcb) == 0) {
            return true;
        }
        if (!use_fatdir) {
            return false;
        }
        // Fallback to FATDIR BL=7 when source is a directory in the same directory.
        var dir_check: tdos.tdos.FatDirEntry = .{};
        if (tdos.tdos.fatdirFind(drv, 0, 0x10, src11, 0xFFFF, &dir_check) != 0 or
            (dir_check.attr & 0x10) == 0)
        {
            return false;
        }
    }

    var old_path_buf: [128]u8 = undefined;
    var new_path_buf: [128]u8 = undefined;
    const old_path = tdos.path.joinDirLeaf(old_dir, src_str, &old_path_buf) orelse return false;
    const new_path = tdos.path.joinDirLeaf(new_dir, dst_str, &new_path_buf) orelse return false;
    return tdos.tdos.fatdirRename(drv, old_path, new_path) == 0;
}

fn collectWildcardFatdir(drv: u8, dir_path: []const u8, pat11: *const [11]u8) !usize {
    var saved_cwd_buf: [124]u8 = @splat(0);
    var saved_slash_buf: [124]u8 = undefined;
    var saved_cwd: []const u8 = "/";
    var cwd_changed = false;
    defer if (cwd_changed) {
        _ = tdos.tdos.fatdirChdir(drv, saved_cwd);
    };

    if (dir_path.len > 0) {
        const cwd_info = tdos.tdos.fatdirGetcwd(drv, &saved_cwd_buf);
        if (cwd_info.al == 0) {
            saved_cwd = tdos.path.translateSlashes(tdos.path.trimNul(&saved_cwd_buf), &saved_slash_buf);
        }
        if (tdos.tdos.fatdirChdir(drv, dir_path) != 0) {
            return error.DirectoryNotFound;
        }
        cwd_changed = true;
    }

    var count: usize = 0;
    var pos: u16 = 0;
    var entry: tdos.tdos.FatDirEntry = .{};
    while (tdos.tdos.fatdirFind(drv, pos, 0x00, pat11, 0xFFFF, &entry) == 0) {
        pos = entry.pos;
        if ((entry.attr & 0x10) != 0) continue;
        if (count >= wild_matches.len) break;
        wild_matches[count] = entry.name11;
        count += 1;
    }
    return count;
}

fn collectWildcardCpm(drv: u8, pat11: *const [11]u8) usize {
    var dma: [128]u8 = @splat(0);
    _ = tdos.sys.fDmaOff(&dma);
    var srch_fcb: [36]u8 = @splat(0);
    srch_fcb[0] = drv + 1;
    @memcpy(srch_fcb[1..12], pat11);

    var count: usize = 0;
    var al = tdos.sys.fSearchFirst(&srch_fcb);
    while (al <= 3) {
        const off = @as(usize, al) * 32;
        const entry = dma[off .. off + 32];
        if (entry[0] != 0xE5) {
            var name11: [11]u8 = undefined;
            for (0..11) |i| name11[i] = entry[1 + i] & 0x7F;
            var dup = false;
            for (wild_matches[0..count]) |*m| {
                if (std.mem.eql(u8, m, &name11)) {
                    dup = true;
                    break;
                }
            }
            if (!dup and count < wild_matches.len) {
                wild_matches[count] = name11;
                count += 1;
            }
        }
        al = tdos.sys.fSearchNext(&srch_fcb);
    }
    return count;
}

fn runRename(old_spec: []const u8, new_spec: []const u8, opt_n: bool, opt_y: bool) usize {
    const old_sp = tdos.path.splitDirAndLeaf(old_spec) catch |err| {
        switch (err) {
            error.InvalidDrive => tdos.io.writeLine("Invalid drive"),
            error.InvalidPath, error.InvalidFilename => tdos.io.writeLine("Invalid filename 1"),
        }
        return 1;
    };
    const new_sp = tdos.path.splitDirAndLeaf(new_spec) catch |err| {
        switch (err) {
            error.InvalidDrive => tdos.io.writeLine("Invalid drive"),
            error.InvalidPath, error.InvalidFilename => tdos.io.writeLine("Invalid filename 2"),
        }
        return 1;
    };

    if (old_sp.leaf.len == 0 or new_sp.leaf.len == 0) {
        tdos.io.writeLine("Invalid filename");
        return 1;
    }

    if (old_sp.drive != null and new_sp.drive != null and old_sp.drive.? != new_sp.drive.?) {
        tdos.io.writeLine("Invalid drive letter usage");
        return 1;
    }
    const cur_drv = tdos.sys.drvGet();
    if (old_sp.drive == null and new_sp.drive != null and new_sp.drive.? != cur_drv) {
        tdos.io.writeLine("Invalid drive letter usage");
        return 1;
    }
    const drv = old_sp.drive orelse new_sp.drive orelse cur_drv;

    const old_fcb = tdos.path.parseFcb(old_sp.leaf) catch {
        tdos.io.writeLine("Invalid filename 1");
        return 1;
    };
    const new_fcb = tdos.path.parseFcb(new_sp.leaf) catch {
        tdos.io.writeLine("Invalid filename 2");
        return 1;
    };
    if (!old_fcb.has_name or !new_fcb.has_name) {
        tdos.io.writeLine("Invalid filename");
        return 1;
    }

    const caps = tdos.fs_cap.probeDrive(drv);
    const user = tdos.sys.fUserNum(0xFF);
    const use_fatdir = caps.has_fatdir and (user == 0 or caps.kind == .fat);

    if ((old_sp.dir_path.len > 0 or new_sp.dir_path.len > 0) and !use_fatdir) {
        tdos.io.writeLine("No directories on this drive");
        return 1;
    }

    if (!old_fcb.has_wild) {
        const dst11 = tdos.path.expandWildTarget(old_fcb.fcb[1..12], new_fcb.fcb[1..12]);
        var src_buf: [12]u8 = undefined;
        var dst_buf: [12]u8 = undefined;
        const src_str = tdos.path.formatName83Trimmed(old_fcb.fcb[1..12], &src_buf);
        const dst_str = tdos.path.formatName83Trimmed(&dst11, &dst_buf);

        if (opt_y and !askOkToRename(src_str, dst_str)) {
            return 0;
        }
        if (!renameOne(drv, use_fatdir, old_sp.dir_path, new_sp.dir_path, old_fcb.fcb[1..12], &dst11, false)) {
            tdos.io.writeLine("File not found or rename failed");
            return 1;
        }
        tdos.io.writeFmt("{s} -> {s}\r\n", .{ src_str, dst_str });
        return 0;
    }

    const count: usize = if (use_fatdir)
        collectWildcardFatdir(drv, old_sp.dir_path, old_fcb.fcb[1..12]) catch {
            tdos.io.writeLine("Directory not found");
            return 1;
        }
    else
        collectWildcardCpm(drv, old_fcb.fcb[1..12]);

    if (count == 0) {
        tdos.io.writeLine("File not found");
        return 1;
    }

    const mode = tdos.prompt.confirmWildcardMode(true, opt_n, opt_y);
    var any_ok = false;
    for (wild_matches[0..count]) |*src11| {
        const dst11 = tdos.path.expandWildTarget(src11, new_fcb.fcb[1..12]);
        if (std.mem.eql(u8, src11, &dst11) and std.mem.eql(u8, old_sp.dir_path, new_sp.dir_path)) {
            continue;
        }

        var src_buf: [12]u8 = undefined;
        var dst_buf: [12]u8 = undefined;
        const src_str = tdos.path.formatName83Trimmed(src11, &src_buf);
        const dst_str = tdos.path.formatName83Trimmed(&dst11, &dst_buf);

        if (mode == .ask_each and !askOkToRename(src_str, dst_str)) {
            continue;
        }

        if (renameOne(drv, use_fatdir, old_sp.dir_path, new_sp.dir_path, src11, &dst11, false)) {
            tdos.io.writeFmt("{s} -> {s}\r\n", .{ src_str, dst_str });
            any_ok = true;
        } else {
            tdos.io.writeFmt("{s} -> {s} rename failed\r\n", .{ src_str, dst_str });
        }
    }
    return if (any_ok) 0 else 1;
}

export fn main() callconv(.c) usize {
    var tail_buf: [127]u8 = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    const parsed_args = tdos.prompt.parseConfirmArgs(tail, 2) catch |err| {
        switch (err) {
            error.TooManyArgs => tdos.io.writeLine("Usage: RENAME [d:][path/]oldname [path/]newname {;N|;Y}"),
            error.InvalidOption => tdos.io.writeLine("Invalid option"),
            error.ConflictingOptions => tdos.io.writeLine("Conflicting options"),
        }
        return 1;
    };

    if (parsed_args.count == 2) {
        return runRename(
            parsed_args.positional[0],
            parsed_args.positional[1],
            parsed_args.flags.opt_n,
            parsed_args.flags.opt_y,
        );
    }

    if (parsed_args.count == 1 or parsed_args.flags.opt_n or parsed_args.flags.opt_y) {
        tdos.io.writeLine("Usage: RENAME [d:][path/]oldname [path/]newname {;N|;Y}");
        return 1;
    }

    var line_buf: [130]u8 = undefined;
    while (tdos.prompt.readInteractiveSpec(&line_buf)) |line| {
        const line_args = tdos.prompt.parseConfirmArgs(line, 2) catch |err| {
            switch (err) {
                error.TooManyArgs => tdos.io.writeLine("Usage: [d:][path/]oldname [path/]newname {;N|;Y}"),
                error.InvalidOption => tdos.io.writeLine("Invalid option"),
                error.ConflictingOptions => tdos.io.writeLine("Conflicting options"),
            }
            continue;
        };
        if (line_args.count != 2) {
            tdos.io.writeLine("Usage: [d:][path/]oldname [path/]newname {;N|;Y}");
            continue;
        }
        _ = runRename(
            line_args.positional[0],
            line_args.positional[1],
            line_args.flags.opt_n,
            line_args.flags.opt_y,
        );
    }
    return 0;
}
