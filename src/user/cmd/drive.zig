const std = @import("std");
const tdos = @import("libtdos");

export fn main() callconv(.c) usize {
    var tail_buf: [127]u8 = undefined;
    var rest = tdos.args.readTail(&tail_buf);

    var drv = tdos.sys.drvGet();
    var have_drv = false;
    var to_list = false;

    while (tdos.args.nextToken(&rest)) |tok| {
        const sp = tdos.args.splitOption(tok);
        if (sp.opt) |opt_str| {
            if (opt_str.len == 0) {
                tdos.io.writeLine("Invalid option");
                return 1;
            }
            var parts = std.mem.splitScalar(u8, opt_str, ';');
            while (parts.next()) |part| {
                if (part.len == 0) {
                    tdos.io.writeLine("Invalid option");
                    return 1;
                }
                for (part) |raw_c| {
                    if (std.ascii.toUpper(raw_c) == 'L') {
                        to_list = true;
                    } else {
                        tdos.io.writeLine("Invalid option");
                        return 1;
                    }
                }
            }
        }
        if (sp.main.len > 0) {
            if (have_drv) {
                tdos.io.writeLine("Usage: DRIVE [d:] [;L]");
                return 1;
            }
            const clean = if (sp.main.len == 2 and sp.main[1] == ':') sp.main[0..1] else sp.main;
            if (clean.len != 1) {
                tdos.io.writeLine("Invalid drive");
                return 1;
            }
            const c = std.ascii.toUpper(clean[0]);
            if (c < 'A' or c > 'P') {
                tdos.io.writeLine("Invalid drive");
                return 1;
            }
            drv = c - 'A';
            have_drv = true;
        }
    }

    const drv_ch: u8 = 'A' + @as(u8, @intCast(drv & 0x0F));
    var ai: tdos.tdos.TdosAllocInfo = .{ .drv = drv };
    const rc = tdos.sys.tdosAllocInfo(&ai);
    if (rc != 0) {
        tdos.io.writeLine("Invalid drive");
        return 1;
    }

    const caps = tdos.fs_cap.probeDrive(drv);
    const fs_type: []const u8 = switch (caps.kind) {
        .cpm => "CP/M",
        .tdfsd => "tdfsd",
        .fat => "FAT",
        .vfs_lfn => "VFS",
    };

    const shift: u5 = @intCast(ai.blksiz & 0x07);
    const rec_per_blk: u32 = @as(u32, 1) << shift;
    const blk_kb: u32 = rec_per_blk / 8;
    var total_kb: u32 = @as(u32, ai.total_blks) * blk_kb;
    var free_kb: u32 = @as(u32, ai.free_blks) * blk_kb;
    const dir_entries: u32 = @as(u32, ai.dirblks) * blk_kb * 32;

    var space: tdos.tdos.FatSpaceInfo = .{};
    if (caps.has_fatdir and tdos.tdos.fatdirTest(drv, &space) == 0 and space.total_kb > 0) {
        total_kb = space.total_kb;
        free_kb = space.free_kb;
    }

    tdos.io.outFmt(
        to_list,
        "Drive {c}: {d}K total, {d}K free, {d}K blocks, {d} dir blocks ({d} entries) ({s})\r\n",
        .{
            drv_ch,
            total_kb,
            free_kb,
            blk_kb,
            ai.dirblks,
            dir_entries,
            fs_type,
        },
    );
    return 0;
}
