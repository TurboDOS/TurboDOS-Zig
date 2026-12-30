const sys = @import("sys");

export fn main() callconv(.c) usize {
    var fcb: [36]u8 = @splat(0);
    @memcpy(fcb[1..9], "LOCKME  ");
    @memcpy(fcb[9..12], "TXT");

    const open_rc = sys.fOpenAddr(@intFromPtr(&fcb));
    if (open_rc != 0) {
        sys.writeStr("OPENFILE_OPEN_FAIL rc=");
        sys.writeHex(open_rc);
        sys.writeStr("\r\n");
        return 1;
    }

    // Lock record 0 (C-42).
    fcb[33] = 0;
    fcb[34] = 0;
    fcb[35] = 0;
    const lock_rc = sys.fLockAddr(@intFromPtr(&fcb));
    if (lock_rc != 0) {
        sys.writeStr("OPENFILE_LOCK_FAIL rc=");
        sys.writeHex(lock_rc);
        sys.writeStr("\r\n");
        return 1;
    }

    sys.writeStr("OPEN_AND_LOCKED\r\n");
    _ = sys.cRead();
    return 0;
}
