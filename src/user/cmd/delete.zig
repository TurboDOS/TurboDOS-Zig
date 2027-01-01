const std = @import("std");
const tdos = @import("libtdos");

const BatchItem = struct {
    name11: [11]u8,
    is_ro: bool,
};

var cpm_batch: [256]BatchItem = undefined;
var cpm_skip: [2048][11]u8 = undefined;
var cpm_skip_len: usize = 0;

fn skipContains(name11: *const [11]u8) bool {
    for (cpm_skip[0..cpm_skip_len]) |*entry| {
        if (std.mem.eql(u8, entry, name11)) return true;
    }
    return false;
}

fn skipAdd(name11: *const [11]u8) bool {
    if (skipContains(name11)) return true;
    if (cpm_skip_len >= cpm_skip.len) return false;
    cpm_skip[cpm_skip_len] = name11.*;
    cpm_skip_len += 1;
    return true;
}

fn batchContainsName(items: []const BatchItem, name11: *const [11]u8) bool {
    for (items) |*it| {
        if (std.mem.eql(u8, &it.name11, name11)) return true;
    }
    return false;
}

fn askOkToDelete(name_str: []const u8) bool {
    var pbuf: [48]u8 = undefined;
    const p = std.fmt.bufPrint(&pbuf, "{s} Ok to delete (y/n)? ", .{name_str}) catch "Ok to delete (y/n)? ";
    return tdos.io.promptYesNo(p);
}

fn deleteSingle(drv: u8, use_fatdir: bool, parsed_fcb: *const tdos.path.ParsedFcb, opt_y: bool) usize {
    var name_buf: [12]u8 = undefined;
    const name_str = tdos.path.formatName83Trimmed(parsed_fcb.fcb[1..12], &name_buf);

    var is_ro = false;
    if (use_fatdir) {
        var entry: tdos.tdos.FatDirEntry = .{};
        if (tdos.tdos.fatdirFind(drv, 0, 0x06, parsed_fcb.fcb[1..12], 0xFFFF, &entry) != 0) {
            tdos.io.writeLine("File not found");
            return 1;
        }
        is_ro = (entry.attr & 0x01) != 0;
    } else {
        var dma: [128]u8 = @splat(0);
        _ = tdos.sys.fDmaOff(&dma);
        var srch_fcb = parsed_fcb.fcb;
        const al = tdos.sys.fSearchFirst(&srch_fcb);
        if (al > 3) {
            tdos.io.writeLine("File not found");
            return 1;
        }
        const off = @as(usize, al) * 32;
        is_ro = (dma[off + 9] & 0x80) != 0;
    }

    if (is_ro) {
        tdos.io.writeFmt("{s} read-only, not deleted\r\n", .{name_str});
        return 1;
    }

    if (opt_y and !askOkToDelete(name_str)) {
        return 0;
    }

    var del_fcb = parsed_fcb.fcb;
    const rc = tdos.sys.fDelete(&del_fcb);
    if (rc != 0) {
        tdos.io.writeFmt("{s} not deleted\r\n", .{name_str});
        return 1;
    }
    tdos.io.writeLine(name_str);
    return 0;
}

fn deleteWildcardFatdir(drv: u8, pat11: *const [11]u8, opt_n: bool, opt_y: bool) usize {
    var pos: u16 = 0;
    var any_found = false;
    var mode: tdos.prompt.ConfirmMode = .all;
    var entry: tdos.tdos.FatDirEntry = .{};

    while (tdos.tdos.fatdirFind(drv, pos, 0x06, pat11, 0xFFFF, &entry) == 0) {
        if ((entry.attr & 0x10) != 0) {
            pos = entry.pos;
            continue;
        }
        if (!any_found) {
            any_found = true;
            mode = tdos.prompt.confirmWildcardMode(true, opt_n, opt_y);
        }

        var name_buf: [12]u8 = undefined;
        const name_str = tdos.path.formatName83Trimmed(&entry.name11, &name_buf);

        if ((entry.attr & 0x01) != 0) {
            tdos.io.writeFmt("{s} read-only, not deleted\r\n", .{name_str});
            pos = entry.pos;
            continue;
        }

        if (mode == .ask_each and !askOkToDelete(name_str)) {
            pos = entry.pos;
            continue;
        }

        var del_fcb: [36]u8 = @splat(0);
        del_fcb[0] = drv + 1;
        @memcpy(del_fcb[1..12], &entry.name11);
        if (tdos.sys.fDelete(&del_fcb) == 0) {
            tdos.io.writeLine(name_str);
            // Deleting entry at index (entry.pos - 1) shifts subsequent sorted entries left by 1.
            pos = if (entry.pos > 0) entry.pos - 1 else 0;
        } else {
            pos = entry.pos;
        }
    }

    if (!any_found) {
        tdos.io.writeLine("File not found");
        return 1;
    }
    return 0;
}

fn deleteWildcardCpm(parsed_fcb: *const [36]u8, opt_n: bool, opt_y: bool) usize {
    cpm_skip_len = 0;
    var dma: [128]u8 = @splat(0);
    _ = tdos.sys.fDmaOff(&dma);

    var any_found = false;
    var mode: tdos.prompt.ConfirmMode = .all;

    while (true) {
        var srch_fcb = parsed_fcb.*;
        var count: usize = 0;
        var hit_full = false;

        var al = tdos.sys.fSearchFirst(&srch_fcb);
        while (al <= 3) {
            const off = @as(usize, al) * 32;
            const entry = dma[off .. off + 32];
            if (entry[0] != 0xE5) {
                var name11: [11]u8 = undefined;
                for (0..11) |i| {
                    name11[i] = entry[1 + i] & 0x7F;
                }
                if (!skipContains(&name11) and !batchContainsName(cpm_batch[0..count], &name11)) {
                    if (count == cpm_batch.len) {
                        hit_full = true;
                        break;
                    }
                    cpm_batch[count] = .{
                        .name11 = name11,
                        .is_ro = (entry[9] & 0x80) != 0,
                    };
                    count += 1;
                }
            }
            al = tdos.sys.fSearchNext(&srch_fcb);
        }

        if (count == 0) {
            if (!any_found) {
                tdos.io.writeLine("File not found");
                return 1;
            }
            break;
        }

        if (!any_found) {
            any_found = true;
            mode = tdos.prompt.confirmWildcardMode(true, opt_n, opt_y);
        }

        for (cpm_batch[0..count]) |*item| {
            var name_buf: [12]u8 = undefined;
            const name_str = tdos.path.formatName83Trimmed(&item.name11, &name_buf);

            if (item.is_ro) {
                tdos.io.writeFmt("{s} read-only, not deleted\r\n", .{name_str});
                if (!skipAdd(&item.name11)) {
                    tdos.io.writeLine("Too many skipped files");
                    return 1;
                }
                continue;
            }

            if (mode == .ask_each and !askOkToDelete(name_str)) {
                if (!skipAdd(&item.name11)) {
                    tdos.io.writeLine("Too many skipped files");
                    return 1;
                }
                continue;
            }

            var del_fcb: [36]u8 = @splat(0);
            del_fcb[0] = parsed_fcb[0];
            @memcpy(del_fcb[1..12], &item.name11);
            if (tdos.sys.fDelete(&del_fcb) == 0) {
                tdos.io.writeLine(name_str);
            } else {
                if (!skipAdd(&item.name11)) {
                    tdos.io.writeLine("Too many skipped files");
                    return 1;
                }
            }
        }

        if (!hit_full) break;
    }

    return 0;
}

const DeleteTarget = struct {
    drv: u8,
    user: u8,
    dir_path: []const u8,
    parsed_fcb: tdos.path.ParsedFcb,
};

const DeleteSpecError = error{
    InvalidDrive,
    InvalidUser,
    InvalidFilename,
};

fn parseDeleteTarget(spec: []const u8, cur_drv: u8, cur_user: u8) DeleteSpecError!DeleteTarget {
    const sp = tdos.path.splitUserDriveDirAndLeaf(spec) catch |err| switch (err) {
        error.InvalidDrive => return error.InvalidDrive,
        error.InvalidUser => return error.InvalidUser,
        error.InvalidPath, error.InvalidFilename => return error.InvalidFilename,
    };
    if (sp.leaf.len == 0) return error.InvalidFilename;

    var parsed_fcb = tdos.path.parseFcb(sp.leaf) catch return error.InvalidFilename;
    if (!parsed_fcb.has_name) return error.InvalidFilename;

    const drv = sp.drive orelse cur_drv;
    parsed_fcb.fcb[0] = drv + 1;
    return .{
        .drv = drv,
        .user = sp.user orelse cur_user,
        .dir_path = sp.dir_path,
        .parsed_fcb = parsed_fcb,
    };
}

fn runDelete(spec: []const u8, opt_n: bool, opt_y: bool) usize {
    const cur_drv = tdos.sys.drvGet();
    const orig_user: u8 = @truncate(tdos.sys.fUserNum(0xFF));
    const target = parseDeleteTarget(spec, cur_drv, orig_user) catch |err| {
        switch (err) {
            error.InvalidDrive => tdos.io.writeLine("Invalid drive"),
            error.InvalidUser => tdos.io.writeLine("Invalid user number"),
            error.InvalidFilename => tdos.io.writeLine("Invalid filename"),
        }
        return 1;
    };

    if (target.user != orig_user and tdos.sys.fUserNum(target.user) != target.user) {
        // Only privileged users can do that. Never go on with the wrong files.
        tdos.io.writeLine("Invalid user number");
        return 1;
    }
    defer if (target.user != orig_user) {
        _ = tdos.sys.fUserNum(orig_user);
    };

    const drv = target.drv;
    const caps = tdos.fs_cap.probeDrive(drv);
    const active_user: u8 = @truncate(tdos.sys.fUserNum(0xFF));
    const use_fatdir = caps.has_fatdir and (active_user == 0 or caps.kind == .fat);

    var saved_cwd_buf: [124]u8 = @splat(0);
    var saved_slash_buf: [124]u8 = undefined;
    var saved_cwd: []const u8 = "/";
    var cwd_changed = false;
    defer if (cwd_changed) {
        _ = tdos.tdos.fatdirChdir(drv, saved_cwd);
    };

    if (target.dir_path.len > 0) {
        if (!use_fatdir) {
            tdos.io.writeLine("No directories on this drive");
            return 1;
        }
        const cwd_info = tdos.tdos.fatdirGetcwd(drv, &saved_cwd_buf);
        if (cwd_info.al == 0) {
            saved_cwd = tdos.path.translateSlashes(tdos.path.trimNul(&saved_cwd_buf), &saved_slash_buf);
        }
        if (tdos.tdos.fatdirChdir(drv, target.dir_path) != 0) {
            tdos.io.writeLine("Directory not found");
            return 1;
        }
        cwd_changed = true;
    }

    if (!target.parsed_fcb.has_wild) {
        return deleteSingle(drv, use_fatdir, &target.parsed_fcb, opt_y);
    }

    if (use_fatdir) {
        return deleteWildcardFatdir(drv, target.parsed_fcb.fcb[1..12], opt_n, opt_y);
    }
    var wild_fcb = target.parsed_fcb.fcb;
    return deleteWildcardCpm(&wild_fcb, opt_n, opt_y);
}

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    const parsed_args = tdos.prompt.parseConfirmArgs(tail, 1) catch |err| {
        switch (err) {
            error.TooManyArgs => tdos.io.writeLine("Usage: DELETE {[u][d:][path/]filespec} {;N|;Y}"),
            error.InvalidOption => tdos.io.writeLine("Invalid option"),
            error.ConflictingOptions => tdos.io.writeLine("Conflicting options"),
        }
        return 1;
    };

    if (parsed_args.count == 1) {
        return runDelete(parsed_args.positional[0], parsed_args.flags.opt_n, parsed_args.flags.opt_y);
    }

    if (parsed_args.flags.opt_n or parsed_args.flags.opt_y) {
        tdos.io.writeLine("Usage: DELETE {[u][d:][path/]filespec} {;N|;Y}");
        return 1;
    }

    var line_buf: [130]u8 = undefined;
    while (tdos.prompt.readInteractiveSpec(&line_buf)) |line| {
        const line_args = tdos.prompt.parseConfirmArgs(line, 1) catch |err| {
            switch (err) {
                error.TooManyArgs => tdos.io.writeLine("Usage: [u][d:][path/]filespec {;N|;Y}"),
                error.InvalidOption => tdos.io.writeLine("Invalid option"),
                error.ConflictingOptions => tdos.io.writeLine("Conflicting options"),
            }
            continue;
        };
        if (line_args.count != 1) continue;
        _ = runDelete(line_args.positional[0], line_args.flags.opt_n, line_args.flags.opt_y);
    }
    return 0;
}

test "parseDeleteTarget handles user-prefixed drive specs, paths, and errors" {
    const t1 = try parseDeleteTarget("0B:BX.DO$", 0, 3);
    try std.testing.expectEqual(@as(u8, 1), t1.drv);
    try std.testing.expectEqual(@as(u8, 0), t1.user);
    try std.testing.expectEqual(@as(u8, 2), t1.parsed_fcb.fcb[0]);
    try std.testing.expectEqualSlices(u8, "BX      DO$", t1.parsed_fcb.fcb[1..12]);

    const t2 = try parseDeleteTarget("3A:FOO.TXT", 1, 0);
    try std.testing.expectEqual(@as(u8, 0), t2.drv);
    try std.testing.expectEqual(@as(u8, 3), t2.user);
    try std.testing.expectEqualSlices(u8, "FOO     TXT", t2.parsed_fcb.fcb[1..12]);

    const t3 = try parseDeleteTarget("B0:BX.DO$", 0, 5);
    try std.testing.expectEqual(@as(u8, 1), t3.drv);
    try std.testing.expectEqual(@as(u8, 0), t3.user);

    const t4 = try parseDeleteTarget("7:/SUB/*.TMP", 2, 0);
    try std.testing.expectEqual(@as(u8, 2), t4.drv);
    try std.testing.expectEqual(@as(u8, 7), t4.user);
    try std.testing.expectEqualStrings("/SUB", t4.dir_path);
    try std.testing.expect(t4.parsed_fcb.has_wild);

    const t5 = try parseDeleteTarget("BAR.DAT", 1, 4);
    try std.testing.expectEqual(@as(u8, 1), t5.drv);
    try std.testing.expectEqual(@as(u8, 4), t5.user);

    try std.testing.expectError(error.InvalidUser, parseDeleteTarget("32A:FOO.TXT", 0, 0));
    try std.testing.expectError(error.InvalidDrive, parseDeleteTarget("Q:FOO.TXT", 0, 0));
    try std.testing.expectError(error.InvalidFilename, parseDeleteTarget("A:\\FOO.TXT", 0, 0));
    try std.testing.expectError(error.InvalidFilename, parseDeleteTarget("0B:", 0, 0));
}
