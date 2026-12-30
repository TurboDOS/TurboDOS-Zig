const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");

fn printColEntry(to_list: bool, col: *usize, text: []const u8) void {
    if (col.* > 0) tdos.io.outStr(to_list, "  ");
    tdos.io.outStr(to_list, text);
    col.* += 1;
    if (col.* == 4) {
        tdos.io.outStr(to_list, "\r\n");
        col.* = 0;
    }
}

pub fn formatDirEntryWide(name11: *const [11]u8, out: *[18]u8) []const u8 {
    var name_buf: [12]u8 = undefined;
    const name_str = tdos.path.formatName83Trimmed(name11, &name_buf);
    if (name_str.len <= 8) {
        @memset(out[0..8], ' ');
        @memcpy(out[0..name_str.len], name_str);
        @memcpy(out[8..14], " <DIR>");
        return out[0..14];
    }
    @memcpy(out[0..name_str.len], name_str);
    @memcpy(out[name_str.len .. name_str.len + 6], " <DIR>");
    return out[0 .. name_str.len + 6];
}

pub fn formatDetailedDirLine(
    name11: *const [11]u8,
    ts: []const u8,
    out: *[64]u8,
) []const u8 {
    var name_buf: [12]u8 = undefined;
    const name_str = tdos.path.formatName83Trimmed(name11, &name_buf);
    return std.fmt.bufPrint(out, "{s: <12}  <DIR>          {s}\r\n", .{ name_str, ts }) catch "";
}

fn formatDetailedTimestamp(fdate: u16, ftime: u16, out: *[16]u8) []const u8 {
    if (tdos.date.dosDateTimeToYmdHms(fdate, ftime)) |dt| {
        return std.fmt.bufPrint(out, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
            dt.ymd.year,
            dt.ymd.month,
            dt.ymd.day,
            dt.hms.hour,
            dt.hms.min,
        }) catch "----/--/-- --:--";
    }
    return "----/--/-- --:--";
}

fn getFreeKb(drv: u8, caps: tdos.fs_cap.DriveCaps) ?u32 {
    if (caps.has_fatdir) {
        var space: tdos.tdos.FatSpaceInfo = .{};
        if (tdos.tdos.fatdirTest(drv, &space) == 0 and space.total_kb > 0) {
            return space.free_kb;
        }
    }
    var ai: tdos.tdos.TdosAllocInfo = .{ .drv = drv };
    if (tdos.sys.tdosAllocInfo(&ai) == 0) {
        const shift: u5 = @intCast(ai.blksiz & 0x07);
        const rec_per_blk: u32 = @as(u32, 1) << shift;
        const blk_kb: u32 = rec_per_blk / 8;
        return @as(u32, ai.free_blks) * blk_kb;
    }
    return null;
}

fn dirFatdir(
    drv: u8,
    caps: tdos.fs_cap.DriveCaps,
    dir_path: []const u8,
    leaf: []const u8,
    opt_d: bool,
    opt_l: bool,
) usize {
    var saved_cwd_buf: [124]u8 = @splat(0);
    const cwd_info = tdos.tdos.fatdirGetcwd(drv, &saved_cwd_buf);
    var saved_slash_buf: [124]u8 = undefined;
    const saved_cwd: []const u8 = if (cwd_info.al == 0)
        tdos.path.translateSlashes(tdos.path.trimNul(&saved_cwd_buf), &saved_slash_buf)
    else
        "/";
    var cwd_changed = false;
    defer if (cwd_changed) {
        _ = tdos.tdos.fatdirChdir(drv, saved_cwd);
    };

    if (dir_path.len > 0) {
        if (tdos.tdos.fatdirChdir(drv, dir_path) != 0) {
            tdos.io.writeLine("Directory not found");
            return 1;
        }
        cwd_changed = true;
    }

    var pat11: [11]u8 = @splat('?');
    if (leaf.len > 0) {
        if (std.mem.eql(u8, leaf, ".") or std.mem.eql(u8, leaf, "..")) {
            if (tdos.tdos.fatdirChdir(drv, leaf) != 0) {
                tdos.io.writeLine("Directory not found");
                return 1;
            }
            cwd_changed = true;
        } else if (std.mem.indexOfAny(u8, leaf, "*?") == null and
            tdos.tdos.fatdirChdir(drv, leaf) == 0)
        {
            cwd_changed = true;
        } else {
            const parsed = tdos.path.parseFcb(leaf) catch {
                tdos.io.writeLine("Invalid filename");
                return 1;
            };
            if (!parsed.has_name) {
                @memset(&pat11, '?');
            } else {
                pat11 = parsed.fcb[1..12].*;
            }
        }
    }

    var hdr_buf: [124]u8 = @splat(0);
    const hdr_info = tdos.tdos.fatdirGetcwd(drv, &hdr_buf);
    var hdr_disp: [124]u8 = undefined;
    const hdr_path: []const u8 = if (hdr_info.al == 0)
        tdos.path.translateSlashes(tdos.path.trimNul(&hdr_buf), &hdr_disp)
    else
        "/";
    const drv_ch: u8 = 'A' + @as(u8, @intCast(drv & 0x0F));
    tdos.io.outFmt(opt_l, "Directory of {c}:{s}\r\n", .{ drv_ch, hdr_path });

    var col: usize = 0;
    var dir_count: usize = 0;
    var file_count: usize = 0;
    var entry: tdos.tdos.FatDirEntry = .{};

    // Pass 1: subdirectories (<DIR>) sorted first (0x16 includes Hidden/System/Dir, matching DIR.A).
    var pos: u16 = 0;
    while (tdos.tdos.fatdirFind(drv, pos, 0x16, &pat11, 0xFFFF, &entry) == 0) {
        pos = entry.pos;
        if ((entry.attr & 0x10) == 0) continue;
        if (entry.name11[0] == '.') continue;
        dir_count += 1;

        if (opt_d) {
            var ts_buf: [16]u8 = undefined;
            var line_buf: [64]u8 = undefined;
            const ts = formatDetailedTimestamp(entry.fdate, entry.ftime, &ts_buf);
            tdos.io.outStr(opt_l, formatDetailedDirLine(&entry.name11, ts, &line_buf));
        } else {
            var wide_buf: [18]u8 = undefined;
            printColEntry(opt_l, &col, formatDirEntryWide(&entry.name11, &wide_buf));
        }
    }

    // Pass 2: normal files (including System/Global + Hidden, matching DIR.A) sorted after directories.
    pos = 0;
    while (tdos.tdos.fatdirFind(drv, pos, 0x06, &pat11, 0xFFFF, &entry) == 0) {
        pos = entry.pos;
        if ((entry.attr & 0x10) != 0) continue;
        file_count += 1;
        const is_ro = (entry.attr & 0x01) != 0;
        var name12: [12]u8 = undefined;
        tdos.path.formatName12Padded(&entry.name11, is_ro, &name12);

        if (opt_d) {
            var ts_buf: [16]u8 = undefined;
            const ts = formatDetailedTimestamp(entry.fdate, entry.ftime, &ts_buf);
            const ro_str: []const u8 = if (is_ro) "R/O" else "   ";
            tdos.io.outFmt(opt_l, "{s}  {d: >10}  {s}  {s}\r\n", .{
                name12[0..],
                entry.size,
                ro_str,
                ts,
            });
        } else {
            var field: [14]u8 = @splat(' ');
            @memcpy(field[0..12], &name12);
            printColEntry(opt_l, &col, &field);
        }
    }

    if (!opt_d and col > 0) {
        tdos.io.outStr(opt_l, "\r\n");
    }

    if (cwd_changed) {
        _ = tdos.tdos.fatdirChdir(drv, saved_cwd);
        cwd_changed = false;
    }

    if (dir_count + file_count == 0) {
        tdos.io.outLine(opt_l, "No file");
    } else if (getFreeKb(drv, caps)) |free_kb| {
        tdos.io.outFmt(opt_l, "{d} Dir(s), {d} File(s), {d}K free\r\n", .{
            dir_count,
            file_count,
            free_kb,
        });
    } else {
        tdos.io.outFmt(opt_l, "{d} Dir(s), {d} File(s)\r\n", .{
            dir_count,
            file_count,
        });
    }
    return 0;
}

fn dirCpm(drv: u8, caps: tdos.fs_cap.DriveCaps, leaf: []const u8, opt_l: bool) usize {
    var fcb: [36]u8 = @splat(0);
    if (leaf.len > 0) {
        const parsed = tdos.path.parseFcb(leaf) catch {
            tdos.io.writeLine("Invalid filename");
            return 1;
        };
        fcb = parsed.fcb;
        if (!parsed.has_name) @memset(fcb[1..12], '?');
    } else {
        @memset(fcb[1..12], '?');
    }
    fcb[0] = drv + 1;

    var dma: [128]u8 = @splat(0);
    _ = tdos.sys.fDmaOff(&dma);

    var al = tdos.sys.fSearchFirst(&fcb);
    if (al == 0xFF) {
        tdos.io.outLine(opt_l, "No file");
        return 0;
    }

    var col: usize = 0;
    var count: usize = 0;
    while (al <= 3) {
        const off = @as(usize, al) * 32;
        const entry = dma[off .. off + 32];
        if (entry[0] != 0xE5) {
            const is_ro = (entry[9] & 0x80) != 0;
            var name12: [12]u8 = undefined;
            tdos.path.formatName12Padded(entry[1..12], is_ro, &name12);
            var field: [14]u8 = @splat(' ');
            @memcpy(field[0..12], &name12);
            printColEntry(opt_l, &col, &field);
            count += 1;
        }
        al = tdos.sys.fSearchNext(&fcb);
    }

    if (col > 0) tdos.io.outStr(opt_l, "\r\n");
    if (count == 0) {
        tdos.io.outLine(opt_l, "No file");
    } else if (getFreeKb(drv, caps)) |free_kb| {
        tdos.io.outFmt(opt_l, "{d} File(s), {d}K free\r\n", .{ count, free_kb });
    } else {
        tdos.io.outFmt(opt_l, "{d} File(s)\r\n", .{count});
    }
    return 0;
}

fn runMain() usize {
    var tail_buf: [127]u8 = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    const parsed = tdos.prompt.parseArgs(tail, 1, .{ .d = true, .l = true }) catch |err| {
        switch (err) {
            error.TooManyArgs => tdos.io.writeLine("Usage: DIR {[d:][path/]filespec} {;D} {;L}"),
            error.InvalidOption, error.ConflictingOptions => tdos.io.writeLine("Invalid option"),
        }
        return 1;
    };

    var drv = tdos.sys.drvGet();
    var dir_path: []const u8 = "";
    var leaf: []const u8 = "";

    if (parsed.count == 1) {
        const sp = tdos.path.splitDirAndLeaf(parsed.positional[0]) catch |err| {
            switch (err) {
                error.InvalidDrive => tdos.io.writeLine("Invalid drive"),
                error.InvalidPath, error.InvalidFilename => tdos.io.writeLine("Invalid filename"),
            }
            return 1;
        };
        if (sp.drive) |d| drv = d;
        dir_path = sp.dir_path;
        leaf = sp.leaf;
    }

    var ai: tdos.tdos.TdosAllocInfo = .{ .drv = drv };
    const ai_rc = tdos.sys.tdosAllocInfo(&ai);
    if (ai_rc == 0xFFFE) {
        tdos.io.writeLine("Network error");
        return 1;
    } else if (ai_rc != 0) {
        tdos.io.writeLine("Invalid drive");
        return 1;
    }

    const caps = tdos.fs_cap.probeDrive(drv);
    const user = tdos.sys.fUserNum(0xFF);
    const use_fatdir = caps.has_fatdir and (user == 0 or caps.kind == .fat);

    if (!use_fatdir) {
        if (dir_path.len > 0 or std.mem.eql(u8, leaf, ".") or std.mem.eql(u8, leaf, "..")) {
            tdos.io.writeLine("No directories on this drive");
            return 1;
        }
        return dirCpm(drv, caps, leaf, parsed.flags.opt_l);
    }

    return dirFatdir(drv, caps, dir_path, leaf, parsed.flags.opt_d, parsed.flags.opt_l);
}

const Entry = struct {
    export fn main() callconv(.c) usize {
        return runMain();
    }
};

comptime {
    if (!builtin.is_test) _ = Entry;
}

test "formatDirEntryWide and formatDetailedDirLine preserve directory extensions" {
    var wbuf: [18]u8 = undefined;
    try std.testing.expectEqualStrings("SUB      <DIR>", formatDirEntryWide("SUB        ", &wbuf));
    try std.testing.expectEqualStrings("SUB.OLD  <DIR>", formatDirEntryWide("SUB     OLD", &wbuf));
    try std.testing.expectEqualStrings("LONGNAME.OLD <DIR>", formatDirEntryWide("LONGNAMEOLD", &wbuf));

    var dbuf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "SUB           <DIR>          2026-12-30 14:30\r\n",
        formatDetailedDirLine("SUB        ", "2026-12-30 14:30", &dbuf),
    );
    try std.testing.expectEqualStrings(
        "SUB.OLD       <DIR>          2026-12-30 14:30\r\n",
        formatDetailedDirLine("SUB     OLD", "2026-12-30 14:30", &dbuf),
    );
    try std.testing.expectEqualStrings(
        "LONGNAME.OLD  <DIR>          2026-12-30 14:30\r\n",
        formatDetailedDirLine("LONGNAMEOLD", "2026-12-30 14:30", &dbuf),
    );
}
