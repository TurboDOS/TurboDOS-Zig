const sys = @import("sys");

export fn main() callconv(.c) usize {
    const set_rc = sys.fUserNum(5);
    if (set_rc != 5) {
        sys.writeStr("USRCHK_FAIL user rc=");
        sys.writeHex(set_rc);
        sys.writeStr("\r\n");
        return 1;
    }

    var buf: [5001]u8 = undefined;
    const prefix = "USR5000:";
    const suffix = ":END5000";
    @memcpy(buf[0..prefix.len], prefix);
    var i: usize = prefix.len;
    while (i < 5000 - suffix.len) : (i += 1) {
        buf[i] = @intCast('A' + (i % 26));
    }
    @memcpy(buf[5000 - suffix.len .. 5000], suffix);
    buf[5000] = '$';

    const c9_rc = sys.cWriteStrAddr(@intFromPtr(&buf));
    if (c9_rc != 0) {
        sys.writeStr("\r\nUSRCHK_FAIL c9 rc=");
        sys.writeHex(c9_rc);
        sys.writeStr("\r\n");
        return 1;
    }

    sys.writeStr("\r\nUSRCHK_PASS\r\n");
    return 0;
}
