const sys = @import("sys");

noinline fn calcDouble(a: f64, b: f64, c: f64) i64 {
    var va: f64 = a;
    var vb: f64 = b;
    var vc: f64 = c;
    const pa: *const volatile f64 = &va;
    const pb: *const volatile f64 = &vb;
    const pc: *const volatile f64 = &vc;
    const y = pa.* * pb.* + pc.*;
    return @intFromFloat(y * 1_000_000.0);
}

export fn main() callconv(.c) noreturn {
    var init_f0_bits: u64 = 0xDEAD_BEEF_DEAD_BEEF;
    var init_fcsr: usize = 0xDEAD;

    // Inspect initial f0 and fcsr before executing any FP instructions in main.
    asm volatile (
        \\fsd f0, 0(%[ptr])
        \\frcsr %[fcsr]
        : [fcsr] "=r" (init_fcsr),
        : [ptr] "r" (&init_f0_bits),
        : .{ .memory = true }
    );

    if (init_f0_bits == 0 and init_fcsr == 0) {
        sys.writeStr("FP_INIT_OK\r\n");
    } else {
        sys.writeStr("FP_INIT_FAIL f0=");
        sys.writeHex(@truncate(init_f0_bits));
        sys.writeStr(" fcsr=");
        sys.writeHex(init_fcsr);
        sys.writeStr("\r\n");
    }

    const scaled = calcDouble(3.14159265, 2.0, 1.0);
    sys.writeStr("FP_CALC=");
    sys.writeInt(scaled);
    sys.writeStr("\r\n");

    // Deliberately leave f0 = 12345.6789 dirty right before ECALL 0 exit.
    var dirty: f64 = 12345.6789;
    const dirty_ptr: *const volatile f64 = &dirty;
    asm volatile (
        \\fld f0, 0(%[p])
        \\li a7, 0
        \\ecall
        :
        : [p] "r" (dirty_ptr),
        : .{ .memory = true }
    );
    while (true) {}
}
