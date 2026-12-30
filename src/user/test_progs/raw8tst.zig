const builtin = @import("builtin");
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

fn toUpper(ch: u8) u8 {
    return if (ch >= 'a' and ch <= 'z') ch - 32 else ch;
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (toUpper(ca) != toUpper(cb)) return false;
    }
    return true;
}

fn readCommandToken(buf: *[127]u8) []const u8 {
    const len_ptr: *const volatile u8 = @ptrFromInt(sys.BASE_PAGE_TAIL_LEN);
    const tail_ptr: [*]const volatile u8 = @ptrFromInt(sys.BASE_PAGE_TAIL_PTR);
    const raw_len: usize = @min(@as(usize, len_ptr.*), 127);

    var n: usize = 0;
    for (0..raw_len) |i| {
        const ch = tail_ptr[i];
        if (ch == 0) break;
        buf[i] = ch;
        n += 1;
    }

    var start: usize = 0;
    while (start < n and (buf[start] == ' ' or buf[start] == '\t' or buf[start] == '\r' or buf[start] == '\n')) : (start += 1) {}
    var end: usize = start;
    while (end < n and buf[end] != ' ' and buf[end] != '\t' and buf[end] != '\r' and buf[end] != '\n') : (end += 1) {}
    return buf[start..end];
}

fn fail(msg: []const u8, code: usize) usize {
    sys.writeStr("RAW8TST_FAIL: ");
    sys.writeStr(msg);
    sys.writeStr(" (");
    sys.writeHex(code);
    sys.writeStr(")\r\n");
    return 1;
}

fn conctlLookup() ?u8 {
    var buf: [128]u8 = @splat(0);
    buf[0..8].* = "CONCTL  ".*;
    var req: sys.TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = 0,
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc == 0 or rc >= 0xFF) return null;
    return @truncate(req.ax_out);
}

fn conctlGetStatus(base: u8, buf: *[128]u8) u8 {
    buf.* = @splat(0);
    var req: sys.TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = base,
        .buf_ptr = @intFromPtr(buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return 0xFF;
    return @truncate(req.ax_out);
}

fn conctlSetProgramMode(base: u8, flags: u32) u8 {
    var buf: [128]u8 = @splat(0);
    writeU32(buf[0..4], flags);
    var req: sys.TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = base +% 1,
        .arg_bh = 0,
        .buf_ptr = @intFromPtr(&buf),
    };
    const rc = sys.tdosUserFunc(&req);
    if (rc >= 0xFFFF) return 0xFF;
    return @truncate(req.ax_out);
}

fn runLoop() usize {
    const base = conctlLookup() orelse return fail("lookup", 0);

    var st_buf: [128]u8 = undefined;
    const rc0 = conctlGetStatus(base, &st_buf);
    if (rc0 != 0) return fail("status0", rc0);
    const eff0 = readU32(st_buf[0..4]);
    const ovr0 = st_buf[8];
    const atn0 = st_buf[9];
    if ((eff0 & 0x01) != 1 or (eff0 & 0x02) != 0 or ovr0 != 0 or atn0 != 0x13) {
        return fail("init_status", eff0);
    }

    // Set program_mode = atn_enable: false, raw_8bit: true (0x02).
    const rc_set = conctlSetProgramMode(base, 0x02);
    if (rc_set != 0) return fail("set_prog_mode", rc_set);

    const rc1 = conctlGetStatus(base, &st_buf);
    if (rc1 != 0) return fail("status1", rc1);
    const eff1 = readU32(st_buf[0..4]);
    const sess1 = readU32(st_buf[4..8]);
    const ovr1 = st_buf[8];
    if (eff1 != 0x02 or ovr1 != 1 or (sess1 & 0x01) != 1) {
        return fail("prog_status", eff1);
    }

    sys.writeStr("RAW8_READY\r\n");

    // Verify C-6 0xFE reports 0xFF once the first byte arrives.
    while (true) {
        const ready = sys.cRawIo(0xFE);
        if (ready == 0xFF) break;
        if (ready != 0) return fail("rawio_0xfe", ready);
        _ = sys.pDispatch();
    }
    if (sys.cStat() != 0xFF) return fail("cstat", 0);

    for (0..256) |i| {
        const expected: u8 = @truncate(i);
        const b = sys.cRawRead();
        sys.cRawWrite(b);
        if (b != expected) {
            return fail("mismatch", (@as(usize, b) << 8) | expected);
        }
    }

    sys.writeStr("\r\nRAW8_DONE\r\n");
    // Exit intentionally without clearing program_mode to verify endProgramCleanup() auto-restore.
    return 0;
}

fn runFault() usize {
    const base = conctlLookup() orelse return fail("lookup", 0);
    const rc_set = conctlSetProgramMode(base, 0x02);
    if (rc_set != 0) return fail("set_prog_mode", rc_set);

    sys.writeStr("RAW8_FAULTING\r\n");

    // Hardware store to VA 0x0 (bypassing Zig null-pointer runtime safety check).
    const zero_addr: usize = 0;
    asm volatile (if (builtin.cpu.arch == .x86_64) "movb $1, (%[addr])" else "sb zero, 0(%[addr])"
        :
        : [addr] "r" (zero_addr),
        : .{ .memory = true }
    );
    return 1;
}

fn runSession() usize {
    const base = conctlLookup() orelse return fail("lookup", 0);

    var st_buf: [128]u8 = undefined;
    const rc = conctlGetStatus(base, &st_buf);
    if (rc != 0) return fail("status", rc);
    const eff = readU32(st_buf[0..4]);
    const ovr = st_buf[8];
    if ((eff & 0x01) != 0 or ovr != 0) {
        return fail("sess_mode", eff);
    }

    sys.writeStr("SESS8_READY\r\n");
    const expected = [_]u8{ 0x13, 0x03, 0x00, 0xFF };
    for (expected, 0..) |exp, i| {
        const b = sys.cRawRead();
        sys.cRawWrite(b);
        if (b != exp) {
            return fail("sess_mismatch", (@as(usize, b) << 8) | i);
        }
    }

    sys.writeStr("\r\nSESS8_DONE\r\n");
    return 0;
}

fn runTx256() usize {
    const base = conctlLookup() orelse return fail("lookup", 0);
    const rc_set = conctlSetProgramMode(base, 0x02);
    if (rc_set != 0) return fail("set_prog_mode", rc_set);

    sys.writeStr("TX256:");
    for (0..256) |i| {
        sys.cRawWrite(@truncate(i));
    }
    sys.writeStr(":END\r\n");
    return 0;
}

fn runRecv() usize {
    const base = conctlLookup() orelse return fail("lookup", 0);
    const rc_set = conctlSetProgramMode(base, 0x02);
    if (rc_set != 0) return fail("set_prog_mode", rc_set);

    var dma: [128]u8 = @splat(0);
    if (sys.fDmaOff(&dma) != 0) return fail("recv_dma", 0);

    var fcb: [36]u8 = @splat(0);
    fcb[0] = 2; // B:
    fcb[1..12].* = "RECV    BIN".*;
    _ = sys.fDelete(&fcb);
    if (sys.fMake(&fcb) != 0) return fail("recv_make", 0);

    sys.writeStr("RECV_READY\r\n");
    for (0..4) |rec| {
        for (&dma) |*b| {
            b.* = sys.cRawRead();
        }
        const wrc = sys.fWriteSeq(&fcb);
        if (wrc != 0) return fail("recv_write", (rec << 8) | wrc);
    }
    if (sys.fClose(&fcb) != 0) return fail("recv_close", 0);
    sys.writeStr("RECV_DONE\r\n");
    return 0;
}

export fn main() callconv(.c) usize {
    var tail_buf: [127]u8 = undefined;
    const cmd = readCommandToken(&tail_buf);

    if (eqlIgnoreCase(cmd, "LOOP")) return runLoop();
    if (eqlIgnoreCase(cmd, "FAULT")) return runFault();
    if (eqlIgnoreCase(cmd, "SESSION")) return runSession();
    if (eqlIgnoreCase(cmd, "TX256")) return runTx256();
    if (eqlIgnoreCase(cmd, "RECV")) return runRecv();

    sys.writeStr("Usage: RAW8TST <LOOP | FAULT | SESSION | TX256 | RECV>\r\n");
    return 1;
}
