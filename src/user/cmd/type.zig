const std = @import("std");
const tdos = @import("libtdos");

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    const parsed_args = tdos.prompt.parseArgs(tail, 1, .{ .l = true }) catch |err| {
        switch (err) {
            error.TooManyArgs => tdos.io.writeLine("Usage: TYPE [d:][path/]filename {;L}"),
            error.InvalidOption, error.ConflictingOptions => tdos.io.writeLine("Invalid option"),
        }
        return 1;
    };
    if (parsed_args.count != 1) {
        tdos.io.writeLine("Usage: TYPE [d:][path/]filename {;L}");
        return 1;
    }

    const sp = tdos.path.splitDirAndLeaf(parsed_args.positional[0]) catch |err| {
        switch (err) {
            error.InvalidDrive => tdos.io.writeLine("Invalid drive"),
            error.InvalidPath, error.InvalidFilename => tdos.io.writeLine("Invalid filename"),
        }
        return 1;
    };
    if (sp.leaf.len == 0) {
        tdos.io.writeLine("Invalid filename");
        return 1;
    }

    var parsed_fcb = tdos.path.parseFcb(sp.leaf) catch {
        tdos.io.writeLine("Invalid filename");
        return 1;
    };
    if (!parsed_fcb.has_name or parsed_fcb.has_wild) {
        tdos.io.writeLine("Invalid filename");
        return 1;
    }

    const drv = sp.drive orelse tdos.sys.drvGet();
    parsed_fcb.fcb[0] = drv + 1;

    var saved_cwd_buf: [124]u8 = @splat(0);
    var saved_slash_buf: [124]u8 = undefined;
    var saved_cwd: []const u8 = "/";
    var cwd_changed = false;
    defer if (cwd_changed) {
        _ = tdos.tdos.fatdirChdir(drv, saved_cwd);
    };

    if (sp.dir_path.len > 0) {
        const caps = tdos.fs_cap.probeDrive(drv);
        const user = tdos.sys.fUserNum(0xFF);
        if (!caps.has_fatdir or (user != 0 and caps.kind != .fat)) {
            tdos.io.writeLine("No directories on this drive");
            return 1;
        }
        const cwd_info = tdos.tdos.fatdirGetcwd(drv, &saved_cwd_buf);
        if (cwd_info.al == 0) {
            saved_cwd = tdos.path.translateSlashes(tdos.path.trimNul(&saved_cwd_buf), &saved_slash_buf);
        }
        if (tdos.tdos.fatdirChdir(drv, sp.dir_path) != 0) {
            tdos.io.writeLine("Directory not found");
            return 1;
        }
        cwd_changed = true;
    }

    var dma: [128]u8 = @splat(0);
    _ = tdos.sys.fDmaOff(&dma);

    var exact_len: ?u32 = null;
    parsed_fcb.fcb[32] = 1; // T-44 open read-only
    if (tdos.sys.tdosOpenLen(&parsed_fcb.fcb) == 0) {
        exact_len = std.mem.readInt(u32, parsed_fcb.fcb[32..36], .little);
        parsed_fcb.fcb[12] = 0;
        parsed_fcb.fcb[14] = 0;
        parsed_fcb.fcb[32] = 0;
    } else {
        parsed_fcb.fcb[12] = 0;
        parsed_fcb.fcb[14] = 0;
        parsed_fcb.fcb[32] = 0;
        parsed_fcb.fcb[6] |= 0x80; // read-only open
        if (tdos.sys.fOpen(&parsed_fcb.fcb) != 0) {
            tdos.io.writeLine("File not found");
            return 1;
        }
    }
    defer _ = tdos.sys.fClose(&parsed_fcb.fcb);

    const to_list = parsed_args.flags.opt_l;
    var last_ch: u8 = '\n';

    if (exact_len) |total_bytes| {
        var remaining = total_bytes;
        while (remaining > 0) {
            if (tdos.sys.fReadSeq(&parsed_fcb.fcb) != 0) break;
            const n: usize = @intCast(@min(remaining, 128));
            for (dma[0..n]) |b| {
                tdos.io.outByte(to_list, b);
                last_ch = b;
            }
            remaining -= @intCast(n);
        }
    } else {
        while (true) {
            if (tdos.sys.fReadSeq(&parsed_fcb.fcb) != 0) break;
            var hit_eof = false;
            var end: usize = 128;
            for (dma, 0..) |b, idx| {
                if (b == 0x1A) {
                    hit_eof = true;
                    end = idx;
                    break;
                }
            }
            for (dma[0..end]) |b| {
                tdos.io.outByte(to_list, b);
                last_ch = b;
            }
            if (hit_eof) break;
        }
    }

    if (last_ch != '\n') {
        tdos.io.outStr(to_list, "\r\n");
    }
    return 0;
}
