const sys = @import("sys");

export fn main() callconv(.c) usize {
    var fcb: [36]u8 = @splat(0);
    @memcpy(fcb[1..9], "LOCKFL  ");
    @memcpy(fcb[9..12], "TXT");

    const open_rc = sys.fOpenAddr(@intFromPtr(&fcb));
    if (open_rc != 0) {
        sys.writeStr("OPENFLT_OPEN_FAIL rc=");
        sys.writeHex(open_rc);
        sys.writeStr("\r\n");
        return 1;
    }

    fcb[33] = 0;
    fcb[34] = 0;
    fcb[35] = 0;
    const lock_rc = sys.fLockAddr(@intFromPtr(&fcb));
    if (lock_rc != 0) {
        sys.writeStr("OPENFLT_LOCK_FAIL rc=");
        sys.writeHex(lock_rc);
        sys.writeStr("\r\n");
        return 1;
    }

    sys.writeStr("OPEN_FLT_OK\r\n");

    const zero_addr: usize = 0;
    var val: u32 = 0;
    asm volatile (if (@import("builtin").cpu.arch == .x86_64) "movl (%[addr]), %[val]" else "lw %[val], 0(%[addr])"
        : [val] "=r" (val),
        : [addr] "r" (zero_addr),
        : .{ .memory = true }
    );

    sys.writeStr("OPENFLT_UNEXPECTED val=");
    sys.writeHex(val);
    sys.writeStr("\r\n");
    return 1;
}
