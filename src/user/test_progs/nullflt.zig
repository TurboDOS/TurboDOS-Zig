const sys = @import("sys");

export fn main() callconv(.c) usize {
    sys.writeStr("NULLFLT_START\r\n");

    // Perform an actual hardware load from VA 0x0 (bypassing Zig's null safety panic).
    const zero_addr: usize = 0;
    var val: u32 = 0;
    asm volatile (if (@import("builtin").cpu.arch == .x86_64) "movl (%[addr]), %[val]" else "lw %[val], 0(%[addr])"
        : [val] "=r" (val),
        : [addr] "r" (zero_addr),
        : .{ .memory = true }
    );

    // Unreachable if NULL guard page is properly unmapped.
    sys.writeStr("NULLFLT_UNEXPECTED val=");
    sys.writeHex(val);
    sys.writeStr("\r\n");
    return 1;
}
