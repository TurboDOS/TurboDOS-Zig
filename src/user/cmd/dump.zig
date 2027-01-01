const std = @import("std");
const tdos = @import("libtdos");

fn dumpRow(to_list: bool, addr: u32, bytes: []const u8) void {
    tdos.io.outFmt(to_list, "{X:0>4}: ", .{addr});
    for (0..16) |i| {
        if (i == 8) tdos.io.outByte(to_list, ' ');
        if (i < bytes.len) {
            tdos.io.outFmt(to_list, "{X:0>2} ", .{bytes[i]});
        } else {
            tdos.io.outStr(to_list, "   ");
        }
    }
    tdos.io.outStr(to_list, " |");
    for (bytes) |b| {
        tdos.io.outByte(to_list, if (b >= 0x20 and b < 0x7F) b else '.');
    }
    tdos.io.outLine(to_list, "|");
}

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    const tail = tdos.args.readTail(&tail_buf);

    const parsed_args = tdos.prompt.parseArgs(tail, 1, .{ .l = true }) catch |err| {
        switch (err) {
            error.TooManyArgs => tdos.io.writeLine("Usage: DUMP [d:][path/]filename {;L}"),
            error.InvalidOption, error.ConflictingOptions => tdos.io.writeLine("Invalid option"),
        }
        return 1;
    };
    if (parsed_args.count != 1) {
        tdos.io.writeLine("Usage: DUMP [d:][path/]filename {;L}");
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

    var saved: tdos.tdos.SavedCwd = .{};
    defer saved.restore();

    if (sp.dir_path.len > 0) {
        const caps = tdos.fs_cap.probeDrive(drv);
        const user = tdos.sys.fUserNum(0xFF);
        if (!caps.has_fatdir or (user != 0 and caps.kind != .fat)) {
            tdos.io.writeLine("No directories on this drive");
            return 1;
        }
        if (!saved.enter(drv, sp.dir_path)) {
            tdos.io.writeLine("Directory not found");
            return 1;
        }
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
    var offset: u32 = 0;

    if (exact_len) |total_bytes| {
        var remaining = total_bytes;
        while (remaining > 0) {
            if (tdos.sys.fReadSeq(&parsed_fcb.fcb) != 0) break;
            const n: usize = @intCast(@min(remaining, 128));
            var i: usize = 0;
            while (i < n) : (i += 16) {
                const row_len = @min(n - i, 16);
                dumpRow(to_list, offset, dma[i .. i + row_len]);
                offset += @intCast(row_len);
            }
            remaining -= @intCast(n);
        }
    } else {
        while (tdos.sys.fReadSeq(&parsed_fcb.fcb) == 0) {
            var i: usize = 0;
            while (i < 128) : (i += 16) {
                dumpRow(to_list, offset, dma[i .. i + 16]);
                offset += 16;
            }
        }
    }

    return 0;
}
