const sys = @import("sys");

export fn main() callconv(.c) usize {
    const arch_str = switch (@import("builtin").cpu.arch) {
        .riscv64 => "RV64",
        .riscv32 => "RV32",
        .x86_64 => "X64",
        else => @compileError("HELLO: unknown CPU"),
    };
    sys.writeStr("HELLO from U-mode ");
    sys.writeStr(arch_str);
    sys.writeStr("!\r\n");

    const tail_len = @as(*const volatile u8, @ptrFromInt(sys.BASE_PAGE_TAIL_LEN)).*;
    const tail_ptr: [*]const volatile u8 = @ptrFromInt(sys.BASE_PAGE_TAIL_PTR);
    sys.writeStr("TAIL[");
    sys.writeInt(tail_len);
    sys.writeStr("]:");
    const bounded_len: usize = if (tail_len > 127) 127 else tail_len;
    for (0..bounded_len) |i| {
        sys.cWrite(tail_ptr[i]);
    }
    sys.writeStr("\r\n");
    return 0;
}
