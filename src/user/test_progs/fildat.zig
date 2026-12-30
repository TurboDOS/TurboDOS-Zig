const sys = @import("sys");

fn isValidBcd(b: u8, max_val: u8) bool {
    const hi = b >> 4;
    const lo = b & 0x0F;
    if (hi > 9 or lo > 9) return false;
    return (hi * 10 + lo) <= max_val;
}

export fn main() callconv(.c) usize {
    // 1. Existing file in user 0 on tdfsd must succeed with non-zero CP/M day stamp and BCD time.
    var fcb: [36]u8 = @splat(0);
    @memcpy(fcb[1..9], "ONE     ");
    @memcpy(fcb[9..12], "TXT");
    fcb[12] = 0x55;
    fcb[28] = 0;
    fcb[29] = 0;

    const rc1 = sys.fTimeDate(&fcb);
    if (rc1 != 0) {
        sys.writeStr("FILDAT_FAIL existing rc=");
        sys.writeHex(rc1);
        sys.writeStr("\r\n");
        return 1;
    }
    const days: u16 = @as(u16, fcb[28]) | (@as(u16, fcb[29]) << 8);
    if (fcb[12] != 0 or days == 0 or !isValidBcd(fcb[30], 23) or !isValidBcd(fcb[31], 59)) {
        sys.writeStr("FILDAT_FAIL invalid stamp days=");
        sys.writeHex(days);
        sys.writeStr("\r\n");
        return 1;
    }

    // 2. Missing file must return 0xFF.
    var missing_fcb: [36]u8 = @splat(0);
    @memcpy(missing_fcb[1..9], "NOFILE  ");
    @memcpy(missing_fcb[9..12], "TXT");
    if (sys.fTimeDate(&missing_fcb) != 0xFF) {
        sys.writeStr("FILDAT_FAIL missing\r\n");
        return 1;
    }

    // 3. Wildcard filename must return 0xFF.
    var wild_fcb: [36]u8 = @splat(0);
    @memcpy(wild_fcb[1..9], "ONE     ");
    @memcpy(wild_fcb[9..12], "???");
    if (sys.fTimeDate(&wild_fcb) != 0xFF) {
        sys.writeStr("FILDAT_FAIL wildcard\r\n");
        return 1;
    }

    sys.writeStr("FILDAT_PASS\r\n");
    return 0;
}
