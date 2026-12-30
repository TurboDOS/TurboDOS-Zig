const sys = @import("sys");

fn readU32(bytes: *const [4]u8) u32 {
    return @as(u32, bytes[0]) |
        (@as(u32, bytes[1]) << 8) |
        (@as(u32, bytes[2]) << 16) |
        (@as(u32, bytes[3]) << 24);
}

fn writeU32(bytes: *[4]u8, val: u32) void {
    bytes[0] = @truncate(val);
    bytes[1] = @truncate(val >> 8);
    bytes[2] = @truncate(val >> 16);
    bytes[3] = @truncate(val >> 24);
}

fn writeU24(bytes: *[3]u8, val: u32) void {
    bytes[0] = @truncate(val);
    bytes[1] = @truncate(val >> 8);
    bytes[2] = @truncate(val >> 16);
}

fn parseDrive1Based() u8 {
    const tail_len = @as(*const volatile u8, @ptrFromInt(sys.BASE_PAGE_TAIL_LEN)).*;
    const tail_ptr: [*]const volatile u8 = @ptrFromInt(sys.BASE_PAGE_TAIL_PTR);
    const bounded_len: usize = if (tail_len > 127) 127 else tail_len;
    for (0..bounded_len) |i| {
        const c = tail_ptr[i];
        if (c == ' ' or c == '\t') continue;
        const up = if (c >= 'a' and c <= 'z') c - 32 else c;
        if (up >= 'A' and up <= 'P') {
            return (up - 'A') + 1;
        }
        break;
    }
    return 2; // Default B:
}

fn initFcb(drv_1based: u8, name11: *const [11]u8) [36]u8 {
    var fcb: [36]u8 = @splat(0);
    fcb[0] = drv_1based;
    @memcpy(fcb[1..12], name11);
    return fcb;
}

fn fail(msg: []const u8, code: usize) usize {
    sys.writeStr("FATTEST_FAIL: ");
    sys.writeStr(msg);
    sys.writeStr(" (");
    sys.writeHex(code);
    sys.writeStr(")\r\n");
    return 1;
}

fn deleteIfPresent(drv_1based: u8, name11: *const [11]u8) void {
    var fcb = initFcb(drv_1based, name11);
    _ = sys.fDelete(&fcb);
}

export fn main() callconv(.c) usize {
    const drv = parseDrive1Based();
    var dma: [128]u8 = @splat(0);
    if (sys.fDmaOff(&dma) != 0) return fail("dma", 0);

    // Clean any leftover test files from a previous run.
    deleteIfPresent(drv, "DBL1    BIN");
    deleteIfPresent(drv, "DBL2    BIN");
    deleteIfPresent(drv, "NEW2    BIN");
    deleteIfPresent(drv, "PART    BIN");

    // 1a. Double-open (DBL1.BIN): 5 records -> openLen == 640 before closing FCB 1,
    //     then 40 interleaved records via FCB 1 and FCB 2.
    var fcb1 = initFcb(drv, "DBL1    BIN");
    if (sys.fMake(&fcb1) != 0) return fail("dbl1 make", 1);
    for (0..5) |r| {
        @memset(&dma, @truncate(0x10 + r));
        if (sys.fWriteSeq(&fcb1) != 0) return fail("dbl1 write5", r);
    }

    var fcb2 = initFcb(drv, "DBL1    BIN");
    fcb2[32] = 0; // RW
    const olen_rc = sys.tdosOpenLen(&fcb2);
    if (olen_rc != 0) return fail("dbl1 openLen", olen_rc);
    const live_len = readU32(fcb2[32..36]);
    if (live_len != 640) return fail("dbl1 openLen size", live_len);
    fcb2[12] = 0;
    fcb2[14] = 0;
    fcb2[32] = 0;

    for (0..40) |r| {
        for (&dma, 0..) |*b, j| {
            b.* = @truncate((r * 13 + j) & 0xFF);
        }
        if ((r & 1) == 0) {
            writeU24(fcb1[33..36], @intCast(r));
            const wrc = sys.fWriteRand(&fcb1);
            if (wrc != 0) return fail("dbl1 write1", wrc);
        } else {
            writeU24(fcb2[33..36], @intCast(r));
            const wrc = sys.fWriteRand(&fcb2);
            if (wrc != 0) return fail("dbl1 write2", wrc);
        }
    }
    if (sys.fClose(&fcb1) != 0) return fail("dbl1 close1", 0);
    if (sys.fClose(&fcb2) != 0) return fail("dbl1 close2", 0);

    var chk1 = initFcb(drv, "DBL1    BIN");
    chk1[32] = 1; // RO
    if (sys.tdosOpenLen(&chk1) != 0) return fail("dbl1 reopen", 0);
    if (readU32(chk1[32..36]) != 40 * 128) return fail("dbl1 final size", readU32(chk1[32..36]));
    chk1[12] = 0;
    chk1[14] = 0;
    chk1[32] = 0;
    for (0..40) |r| {
        if (sys.fReadSeq(&chk1) != 0) return fail("dbl1 read", r);
        for (dma, 0..) |b, j| {
            const expected: u8 = @truncate((r * 13 + j) & 0xFF);
            if (b != expected) return fail("dbl1 data", r);
        }
    }
    if (sys.fClose(&chk1) != 0) return fail("dbl1 close chk", 0);

    // 1b. Double-open + T-48 setLen(0) + new file reuse + write on FCB 2.
    var d2_1 = initFcb(drv, "DBL2    BIN");
    if (sys.fMake(&d2_1) != 0) return fail("dbl2 make", 0);
    var d2_2 = initFcb(drv, "DBL2    BIN");
    if (sys.fOpen(&d2_2) != 0) return fail("dbl2 open2", 0);

    @memset(&dma, 0xA1);
    if (sys.fWriteSeq(&d2_1) != 0) return fail("dbl2 w1a", 0);
    if (sys.fWriteSeq(&d2_1) != 0) return fail("dbl2 w1b", 0);

    writeU32(d2_1[32..36], 0);
    const sl_rc = sys.tdosSetLen(&d2_1);
    if (sl_rc != 0) return fail("dbl2 setLen(0)", sl_rc);

    var n2 = initFcb(drv, "NEW2    BIN");
    if (sys.fMake(&n2) != 0) return fail("new2 make", 0);
    @memset(&dma, 0xB2);
    if (sys.fWriteSeq(&n2) != 0) return fail("new2 w1", 0);
    if (sys.fWriteSeq(&n2) != 0) return fail("new2 w2", 0);
    if (sys.fClose(&n2) != 0) return fail("new2 close", 0);

    @memset(&dma, 0xC3);
    if (sys.fWriteSeq(&d2_2) != 0) return fail("dbl2 w2a", 0);
    if (sys.fWriteSeq(&d2_2) != 0) return fail("dbl2 w2b", 0);
    if (sys.fClose(&d2_1) != 0) return fail("dbl2 close1", 0);
    if (sys.fClose(&d2_2) != 0) return fail("dbl2 close2", 0);

    var n2_chk = initFcb(drv, "NEW2    BIN");
    if (sys.fOpen(&n2_chk) != 0) return fail("new2 reopen", 0);
    for (0..2) |r| {
        if (sys.fReadSeq(&n2_chk) != 0) return fail("new2 read", r);
        for (dma) |b| {
            if (b != 0xB2) return fail("new2 overwritten", b);
        }
    }
    if (sys.fClose(&n2_chk) != 0) return fail("new2 close chk", 0);

    // 2. Partial close f5 (fcb[5] |= 0x80): 3 + 3 records = 768 bytes.
    var pfcb = initFcb(drv, "PART    BIN");
    if (sys.fMake(&pfcb) != 0) return fail("part make", 0);
    for (0..3) |r| {
        @memset(&dma, @truncate(0x40 + r));
        if (sys.fWriteSeq(&pfcb) != 0) return fail("part w1", r);
    }
    pfcb[5] |= 0x80;
    const pclose_rc = sys.fClose(&pfcb);
    if (pclose_rc != 0) return fail("part partial close", pclose_rc);
    for (3..6) |r| {
        @memset(&dma, @truncate(0x40 + r));
        if (sys.fWriteSeq(&pfcb) != 0) return fail("part w2", r);
    }
    pfcb[5] &= 0x7F;
    if (sys.fClose(&pfcb) != 0) return fail("part final close", 0);

    var pchk = initFcb(drv, "PART    BIN");
    pchk[32] = 1; // RO
    if (sys.tdosOpenLen(&pchk) != 0) return fail("part reopen", 0);
    if (readU32(pchk[32..36]) != 768) return fail("part size", readU32(pchk[32..36]));
    pchk[12] = 0;
    pchk[14] = 0;
    pchk[32] = 0;
    for (0..6) |r| {
        if (sys.fReadSeq(&pchk) != 0) return fail("part read", r);
        const expected: u8 = @truncate(0x40 + r);
        for (dma) |b| {
            if (b != expected) return fail("part data", r);
        }
    }
    if (sys.fClose(&pchk) != 0) return fail("part close chk", 0);

    // 3. Global file write refusal under non-zero user (GLOBRO.TXT with +s, "ORIG_GLOBAL").
    const saved_user: u8 = @truncate(sys.fUserNum(0xFF));
    _ = sys.fUserNum(3);

    var gfcb = initFcb(drv, "GLOBRO  TXT");
    if (sys.fOpen(&gfcb) != 0) {
        _ = sys.fUserNum(saved_user);
        return fail("globro u3 open", 0);
    }
    @memcpy(dma[0..11], "BAD_OVERWRT");
    const gw_rc = sys.fWriteSeq(&gfcb);
    if (gw_rc != 0x02) {
        _ = sys.fClose(&gfcb);
        _ = sys.fUserNum(saved_user);
        return fail("globro u3 write rc", gw_rc);
    }
    writeU32(gfcb[32..36], 0);
    const gsl_rc = sys.tdosSetLen(&gfcb);
    if (gsl_rc == 0) {
        _ = sys.fClose(&gfcb);
        _ = sys.fUserNum(saved_user);
        return fail("globro u3 setLen allowed", gsl_rc);
    }
    if (sys.fClose(&gfcb) != 0) {
        _ = sys.fUserNum(saved_user);
        return fail("globro u3 close", 0);
    }

    _ = sys.fUserNum(0);
    var gchk = initFcb(drv, "GLOBRO  TXT");
    if (sys.fOpen(&gchk) != 0) {
        _ = sys.fUserNum(saved_user);
        return fail("globro u0 open", 0);
    }
    if (sys.fReadSeq(&gchk) != 0) {
        _ = sys.fClose(&gchk);
        _ = sys.fUserNum(saved_user);
        return fail("globro u0 read", 0);
    }
    _ = sys.fClose(&gchk);
    _ = sys.fUserNum(saved_user);

    const orig = "ORIG_GLOBAL";
    for (orig, 0..) |ch, i| {
        if (dma[i] != ch) return fail("globro modified", i);
    }

    sys.writeStr("FATTEST_PASS\r\n");
    return 0;
}
