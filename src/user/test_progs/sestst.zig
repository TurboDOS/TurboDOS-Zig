const std = @import("std");
const tdos = @import("libtdos");

const TEST_VA: usize = 0x0050_0000;

const LockMode = enum {
    hold,
    hold_fault,
    try_lock,
};

noinline fn expectedMemfp(tag: u32, step: u32) [4]f64 {
    const e0: f64 = @as(f64, @floatFromInt(@as(u64, 4001) + @as(u64, tag) * 54 + @as(u64, step))) / 4.0;
    const e1: f64 = -@as(f64, @floatFromInt(@as(u64, 3601) + @as(u64, tag) * 58 + @as(u64, step))) / 8.0;
    var e2: f64 = 3.141592653589793 * @as(f64, @floatFromInt(tag));
    var s: u32 = 0;
    while (s < step) : (s += 1) {
        e2 += 0.5;
    }
    const e3: f64 = e0 + e1 + e2;
    return .{ e0, e1, e2, e3 };
}

fn cmdMemfp(rest: *[]const u8) usize {
    const tag_tok = tdos.args.nextToken(rest) orelse {
        tdos.io.writeLine("Usage: SESTST MEMFP <tag> <ticks>");
        return 1;
    };
    const ticks_tok = tdos.args.nextToken(rest) orelse {
        tdos.io.writeLine("Usage: SESTST MEMFP <tag> <ticks>");
        return 1;
    };
    if (tdos.args.nextToken(rest) != null) {
        tdos.io.writeLine("Usage: SESTST MEMFP <tag> <ticks>");
        return 1;
    }

    const tag = std.fmt.parseInt(u32, tag_tok, 10) catch return 1;
    const ticks = std.fmt.parseInt(u32, ticks_tok, 10) catch return 1;

    const mem: [*]volatile u32 = @ptrFromInt(TEST_VA);
    for (0..64) |i| {
        mem[i] = 0xA500_0000 | (tag << 16) | @as(u32, @intCast(i));
    }

    var f0: f64 = 1000.25 + @as(f64, @floatFromInt(tag)) * 13.5;
    var f1: f64 = -450.125 - @as(f64, @floatFromInt(tag)) * 7.25;
    var f2: f64 = 3.141592653589793 * @as(f64, @floatFromInt(tag));
    var f3: f64 = (f0 + f1) * 0.5 + f2;

    const exp0 = expectedMemfp(tag, 0);
    if (@as(u64, @bitCast(f0)) != @as(u64, @bitCast(exp0[0])) or
        @as(u64, @bitCast(f1)) != @as(u64, @bitCast(exp0[1])) or
        @as(u64, @bitCast(f2)) != @as(u64, @bitCast(exp0[2])) or
        @as(u64, @bitCast(f3)) != @as(u64, @bitCast((exp0[0] + exp0[1]) * 0.5 + exp0[2])))
    {
        tdos.io.writeFmt("MEMFP {d} FAIL\r\n", .{tag});
        return 1;
    }

    tdos.io.writeFmt("MEMFP {d} READY\r\n", .{tag});

    var step: u32 = 0;
    while (step < ticks) : (step += 1) {
        _ = tdos.sys.pDelay(1);
        f0 += 0.25;
        f1 -= 0.125;
        f2 += 0.5;
        f3 = f0 + f1 + f2;

        for (0..64) |i| {
            const want: u32 = 0xA500_0000 | (tag << 16) | @as(u32, @intCast(i));
            if (mem[i] != want) {
                tdos.io.writeFmt("MEMFP {d} FAIL\r\n", .{tag});
                return 1;
            }
        }

        const exp = expectedMemfp(tag, step + 1);
        if (@as(u64, @bitCast(f0)) != @as(u64, @bitCast(exp[0])) or
            @as(u64, @bitCast(f1)) != @as(u64, @bitCast(exp[1])) or
            @as(u64, @bitCast(f2)) != @as(u64, @bitCast(exp[2])) or
            @as(u64, @bitCast(f3)) != @as(u64, @bitCast(exp[3])))
        {
            tdos.io.writeFmt("MEMFP {d} FAIL\r\n", .{tag});
            return 1;
        }
    }

    tdos.io.writeFmt("MEMFP {d} OK\r\n", .{tag});
    return 0;
}

fn openShared(fcb: *[36]u8) u8 {
    fcb[5] |= 0x80;
    fcb[6] &= 0x7F;
    return tdos.sys.fOpen(fcb);
}

fn closeFull(fcb: *[36]u8) u8 {
    fcb[5] &= 0x7F;
    return tdos.sys.fClose(fcb);
}

fn setFcbRec(fcb: *[36]u8, rec: u32) void {
    fcb[33] = @truncate(rec);
    fcb[34] = @truncate(rec >> 8);
    fcb[35] = @truncate(rec >> 16);
}

fn waitForRawChar(ch_lo: u8, ch_hi: u8) void {
    while (true) {
        const ch = tdos.sys.cRawIo(0xFF);
        if (ch == ch_lo or ch == ch_hi) return;
        _ = tdos.sys.pDelay(1);
    }
}

fn cmdLock(rest: *[]const u8) usize {
    const file_tok = tdos.args.nextToken(rest) orelse {
        tdos.io.writeLine("Usage: SESTST LOCK <drv:file> <rec> <HOLD | HOLDFAULT | TRY>");
        return 1;
    };
    const rec_tok = tdos.args.nextToken(rest) orelse {
        tdos.io.writeLine("Usage: SESTST LOCK <drv:file> <rec> <HOLD | HOLDFAULT | TRY>");
        return 1;
    };
    const mode_tok = tdos.args.nextToken(rest) orelse {
        tdos.io.writeLine("Usage: SESTST LOCK <drv:file> <rec> <HOLD | HOLDFAULT | TRY>");
        return 1;
    };
    if (tdos.args.nextToken(rest) != null) {
        tdos.io.writeLine("Usage: SESTST LOCK <drv:file> <rec> <HOLD | HOLDFAULT | TRY>");
        return 1;
    }

    const parsed = tdos.path.parseFcb(file_tok) catch {
        tdos.io.writeLine("LOCK INVALID FILE");
        return 1;
    };
    if (!parsed.has_name or parsed.has_wild) {
        tdos.io.writeLine("LOCK INVALID FILE");
        return 1;
    }
    const rec = std.fmt.parseInt(u32, rec_tok, 10) catch return 1;
    if (rec >= 0x00FF_FFFF) return 1;

    const mode: LockMode = if (std.ascii.eqlIgnoreCase(mode_tok, "HOLD"))
        .hold
    else if (std.ascii.eqlIgnoreCase(mode_tok, "HOLDFAULT"))
        .hold_fault
    else if (std.ascii.eqlIgnoreCase(mode_tok, "TRY"))
        .try_lock
    else {
        tdos.io.writeLine("Usage: SESTST LOCK <drv:file> <rec> <HOLD | HOLDFAULT | TRY>");
        return 1;
    };

    var fcb = parsed.fcb;
    var open_rc = openShared(&fcb);
    if (open_rc != 0) {
        if (mode == .try_lock) {
            tdos.io.writeFmt("LOCK OPEN FAIL {d}\r\n", .{open_rc});
            return 1;
        }
        @memset(fcb[12..36], 0);
        fcb[5] &= 0x7F;
        fcb[6] &= 0x7F;
        if (tdos.sys.fMake(&fcb) != 0) {
            tdos.io.writeLine("LOCK MAKE FAIL");
            return 1;
        }
        var init_dma: [128]u8 = @splat(0);
        if (tdos.sys.fDmaOff(&init_dma) != 0) return 1;
        if (tdos.sys.fWriteSeq(&fcb) != 0) return 1;
        if (tdos.sys.fWriteSeq(&fcb) != 0) return 1;
        if (closeFull(&fcb) != 0) return 1;

        @memset(fcb[12..36], 0);
        open_rc = openShared(&fcb);
        if (open_rc != 0) {
            tdos.io.writeFmt("LOCK REOPEN FAIL {d}\r\n", .{open_rc});
            return 1;
        }
    }

    setFcbRec(&fcb, rec);
    const lock_rc = tdos.sys.fLock(&fcb);

    switch (mode) {
        .try_lock => {
            tdos.io.writeFmt("LOCK TRY {d}\r\n", .{lock_rc});
            if (lock_rc == 0) {
                _ = tdos.sys.fUnlock(&fcb);
            }
            _ = closeFull(&fcb);
            return 0;
        },
        .hold_fault => {
            tdos.io.writeFmt("LOCK HELD {d}\r\n", .{lock_rc});
            if (lock_rc != 0) {
                _ = closeFull(&fcb);
                return 1;
            }
            _ = tdos.sys.pDelay(5);
            const bad: *allowzero volatile u32 = @ptrFromInt(0x0);
            _ = bad.*;
            return 1;
        },
        .hold => {
            tdos.io.writeFmt("LOCK HELD {d}\r\n", .{lock_rc});
            if (lock_rc != 0) {
                _ = closeFull(&fcb);
                return 1;
            }
            waitForRawChar('q', 'Q');

            var dma: [128]u8 = @splat(0x5A);
            if (tdos.sys.fDmaOff(&dma) != 0) return 1;
            setFcbRec(&fcb, rec);
            if (tdos.sys.fWriteRand(&fcb) != 0) return 1;

            @memset(&dma, 0);
            setFcbRec(&fcb, rec);
            if (tdos.sys.fReadRand(&fcb) != 0) return 1;
            for (dma) |b| {
                if (b != 0x5A) return 1;
            }

            if (tdos.sys.fUnlock(&fcb) != 0) return 1;
            if (closeFull(&fcb) != 0) return 1;
            tdos.io.writeLine("LOCK RELEASED OK");
            return 0;
        },
    }
}

fn cmdFatwrite(rest: *[]const u8) usize {
    const file_tok = tdos.args.nextToken(rest) orelse {
        tdos.io.writeLine("Usage: SESTST FATWRITE <drv:file>");
        return 1;
    };
    if (tdos.args.nextToken(rest) != null) {
        tdos.io.writeLine("Usage: SESTST FATWRITE <drv:file>");
        return 1;
    }

    const parsed = tdos.path.parseFcb(file_tok) catch return 1;
    if (!parsed.has_name or parsed.has_wild) return 1;

    var del_fcb = parsed.fcb;
    _ = tdos.sys.fDelete(&del_fcb);

    var fcb = parsed.fcb;
    fcb[5] &= 0x7F;
    fcb[6] &= 0x7F;
    if (tdos.sys.fMake(&fcb) != 0) return 1;

    var dma: [128]u8 = @splat(0);
    if (tdos.sys.fDmaOff(&dma) != 0) return 1;

    for (0..4) |i| {
        @memset(&dma, @as(u8, @truncate(0xA0 + i)));
        if (tdos.sys.fWriteSeq(&fcb) != 0) return 1;
    }

    tdos.io.writeLine("FATWRITE READY");
    waitForRawChar('g', 'G');

    for (4..8) |i| {
        @memset(&dma, @as(u8, @truncate(0xA0 + i)));
        if (tdos.sys.fWriteSeq(&fcb) != 0) return 1;
    }

    if (closeFull(&fcb) != 0) return 1;

    var rfcb = parsed.fcb;
    rfcb[5] &= 0x7F;
    rfcb[6] &= 0x7F;
    if (tdos.sys.fOpen(&rfcb) != 0) return 1;
    for (0..8) |i| {
        @memset(&dma, 0);
        if (tdos.sys.fReadSeq(&rfcb) != 0) return 1;
        const expected: u8 = @truncate(0xA0 + i);
        for (dma) |b| {
            if (b != expected) return 1;
        }
    }
    if (closeFull(&rfcb) != 0) return 1;

    tdos.io.writeLine("FATWRITE OK");
    return 0;
}

fn cmdOpenmode(rest: *[]const u8) usize {
    const file_tok = tdos.args.nextToken(rest) orelse {
        tdos.io.writeLine("Usage: SESTST OPENMODE <drv:file> <PERMWRITE | EXCL>");
        return 1;
    };
    const mode_tok = tdos.args.nextToken(rest) orelse {
        tdos.io.writeLine("Usage: SESTST OPENMODE <drv:file> <PERMWRITE | EXCL>");
        return 1;
    };
    if (tdos.args.nextToken(rest) != null) {
        tdos.io.writeLine("Usage: SESTST OPENMODE <drv:file> <PERMWRITE | EXCL>");
        return 1;
    }

    const parsed = tdos.path.parseFcb(file_tok) catch {
        tdos.io.writeLine("OPENMODE INVALID FILE");
        return 1;
    };
    if (!parsed.has_name or parsed.has_wild) {
        tdos.io.writeLine("OPENMODE INVALID FILE");
        return 1;
    }

    var fcb = parsed.fcb;
    if (std.ascii.eqlIgnoreCase(mode_tok, "EXCL")) {
        fcb[5] |= 0x80;
        fcb[6] |= 0x80;
        const rc = tdos.sys.fOpen(&fcb);
        tdos.io.writeFmt("OPENMODE EXCL {d}\r\n", .{rc});
        if (rc == 0) {
            _ = closeFull(&fcb);
        }
        return 0;
    }

    if (std.ascii.eqlIgnoreCase(mode_tok, "PERMWRITE")) {
        fcb[5] &= 0x7F;
        fcb[6] &= 0x7F;
        const open_rc = tdos.sys.fOpen(&fcb);
        if (open_rc != 0) {
            tdos.io.writeFmt("OPENMODE PERMWRITE {d} 255\r\n", .{open_rc});
            return 0;
        }
        var dma: [128]u8 = @splat(0xEE);
        if (tdos.sys.fDmaOff(&dma) != 0) {
            _ = closeFull(&fcb);
            return 1;
        }
        setFcbRec(&fcb, 0);
        const write_rc = tdos.sys.fWriteRand(&fcb);
        tdos.io.writeFmt("OPENMODE PERMWRITE 0 {d}\r\n", .{write_rc});
        _ = closeFull(&fcb);
        return 0;
    }

    tdos.io.writeLine("Usage: SESTST OPENMODE <drv:file> <PERMWRITE | EXCL>");
    return 1;
}

fn cmdHangraw(rest: *[]const u8) usize {
    if (tdos.args.nextToken(rest) != null) {
        tdos.io.writeLine("Usage: SESTST HANGRAW");
        return 1;
    }
    if (tdos.tdos.conctlSetProgramMode(.{ .atn_enable = false, .raw_8bit = true, .echo_ctl = false }) != 0) {
        return 1;
    }
    tdos.io.writeLine("HANGRAW READY");
    while (true) {
        _ = tdos.sys.cRawRead();
    }
}

fn parseSessionId(tok: []const u8) ?u16 {
    const id = std.fmt.parseInt(u16, tok, 10) catch return null;
    if (id == 0) return null;
    return id;
}

fn feedAll(id: u16, bytes: []const u8) bool {
    var pos: usize = 0;
    var retries: usize = 0;
    while (pos < bytes.len) {
        const sent = tdos.tdos.sesctlPtyFeedRx(id, bytes[pos..]) orelse return false;
        if (sent == 0) {
            retries += 1;
            if (retries > 200) return false;
            _ = tdos.sys.pDelay(1);
            continue;
        }
        pos += sent;
    }
    return true;
}

fn cmdPty(rest: *[]const u8, append_cr: bool) usize {
    const id_tok = tdos.args.nextToken(rest) orelse return 1;
    const id = parseSessionId(id_tok) orelse return 1;
    const payload = std.mem.trim(u8, rest.*, " \t\r\n");
    if (payload.len == 0 or payload.len > 127) return 1;

    var buf: [128]u8 = undefined;
    for (payload, 0..) |ch, i| {
        buf[i] = if (ch == '|') '\\' else ch;
    }
    var total = payload.len;
    if (append_cr) {
        buf[total] = '\r';
        total += 1;
    }

    if (!feedAll(id, buf[0..total])) {
        tdos.io.writeLine("PTY FEED FAIL");
        return 1;
    }
    tdos.io.writeLine("PTY SENT");
    return 0;
}

fn drainPtyTx(id: u16) bool {
    var buf: [127]u8 = undefined;
    while (true) {
        const got = tdos.tdos.sesctlPtyReadTx(id, &buf) orelse return false;
        if (got == 0) return true;
        tdos.io.writeStr(buf[0..got]);
    }
}

fn cmdPtyRead(rest: *[]const u8) usize {
    const id_tok = tdos.args.nextToken(rest) orelse return 1;
    const ticks_tok = tdos.args.nextToken(rest) orelse return 1;
    if (tdos.args.nextToken(rest) != null) return 1;

    const id = parseSessionId(id_tok) orelse return 1;
    const ticks = std.fmt.parseInt(u32, ticks_tok, 10) catch return 1;

    if (tdos.tdos.sesctlPtyReadTx(id, &.{}) == null) {
        tdos.io.writeLine("PTY READ FAIL");
        return 1;
    }

    tdos.io.writeFmt("[[PTY:{d}]]", .{id});
    if (drainPtyTx(id)) {
        var step: u32 = 0;
        while (step < ticks) : (step += 1) {
            _ = tdos.sys.pDelay(1);
            if (!drainPtyTx(id)) break;
        }
    }
    tdos.io.writeLine("[[/PTY]]");
    return 0;
}

fn cmdLockdrv(rest: *[]const u8) usize {
    const drv_tok = tdos.args.nextToken(rest) orelse {
        tdos.io.writeLine("Usage: SESTST LOCKDRV <drv:>");
        return 1;
    };
    if (tdos.args.nextToken(rest) != null) {
        tdos.io.writeLine("Usage: SESTST LOCKDRV <drv:>");
        return 1;
    }
    const split = tdos.path.splitDrive(drv_tok) catch {
        tdos.io.writeLine("LOCKDRV INVALID DRIVE");
        return 1;
    };
    const drv = split.drive orelse {
        tdos.io.writeLine("LOCKDRV INVALID DRIVE");
        return 1;
    };
    if (split.rest.len != 0) {
        tdos.io.writeLine("LOCKDRV INVALID DRIVE");
        return 1;
    }

    const lock_rc = tdos.tdos.tdosLockDrive(drv, true);
    tdos.io.writeFmt("LOCKDRV HELD {d}\r\n", .{lock_rc});
    if (lock_rc != 0) return 1;

    waitForRawChar('q', 'Q');

    const unlock_rc = tdos.tdos.tdosLockDrive(drv, false);
    tdos.io.writeFmt("LOCKDRV RELEASED {d}\r\n", .{unlock_rc});
    return if (unlock_rc == 0) 0 else 1;
}

export fn main() callconv(.c) usize {
    var tail_buf: tdos.args.TailBuffer = undefined;
    var rest = tdos.args.readTail(&tail_buf);

    const sub = tdos.args.nextToken(&rest) orelse {
        tdos.io.writeLine("Usage: SESTST <MEMFP|LOCK|LOCKDRV|FATWRITE|OPENMODE|HANGRAW|PTY|PTYRAW|PTYREAD> ...");
        return 1;
    };

    if (std.ascii.eqlIgnoreCase(sub, "MEMFP")) return cmdMemfp(&rest);
    if (std.ascii.eqlIgnoreCase(sub, "LOCK")) return cmdLock(&rest);
    if (std.ascii.eqlIgnoreCase(sub, "LOCKDRV")) return cmdLockdrv(&rest);
    if (std.ascii.eqlIgnoreCase(sub, "FATWRITE")) return cmdFatwrite(&rest);
    if (std.ascii.eqlIgnoreCase(sub, "OPENMODE")) return cmdOpenmode(&rest);
    if (std.ascii.eqlIgnoreCase(sub, "HANGRAW")) return cmdHangraw(&rest);
    if (std.ascii.eqlIgnoreCase(sub, "PTY")) return cmdPty(&rest, true);
    if (std.ascii.eqlIgnoreCase(sub, "PTYRAW")) return cmdPty(&rest, false);
    if (std.ascii.eqlIgnoreCase(sub, "PTYREAD")) return cmdPtyRead(&rest);

    tdos.io.writeLine("Unknown SESTST subcommand");
    return 1;
}
