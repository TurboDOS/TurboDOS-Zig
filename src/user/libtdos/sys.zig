//! Minimal TurboDOS-Zig U-mode syscall helpers (`ECALL`, or `INT 0x30` on x86-64).

const builtin = @import("builtin");

pub const BASE_PAGE_TAIL_LEN: usize = 0x1080;
pub const BASE_PAGE_TAIL_PTR: usize = 0x1081;

pub inline fn ecall(func: usize, a0: usize, a1: usize, a2: usize) usize {
    if (builtin.cpu.arch == .x86_64) {
        return asm volatile ("int $0x30"
            : [ret] "={rax}" (-> usize),
            : [num] "{rax}" (func),
              [arg0] "{rdi}" (a0),
              [arg1] "{rsi}" (a1),
              [arg2] "{rdx}" (a2),
            : .{ .memory = true }
        );
    }
    var ret: usize = undefined;
    asm volatile ("ecall"
        : [ret] "={x10}" (ret),
        : [arg0] "{x10}" (a0),
          [arg1] "{x11}" (a1),
          [arg2] "{x12}" (a2),
          [num] "{x17}" (func),
        : .{ .memory = true }
    );
    return ret;
}

pub fn exit() noreturn {
    _ = ecall(0, 0, 0, 0);
    while (true) {}
}

pub fn cRead() u8 {
    return @truncate(ecall(1, 0, 0, 0));
}

pub fn cWrite(ch: u8) void {
    _ = ecall(2, ch, 0, 0);
}

pub fn writeStr(s: []const u8) void {
    for (s) |ch| {
        cWrite(ch);
    }
}

pub fn writeHex(val: usize) void {
    const hex = "0123456789ABCDEF";
    writeStr("0x");
    var shift: i32 = @bitSizeOf(usize) - 4;
    while (shift >= 0) : (shift -= 4) {
        const nib: usize = (val >> @intCast(shift)) & 0xF;
        cWrite(hex[nib]);
    }
}

pub fn writeInt(val: i64) void {
    var v = val;
    if (v < 0) {
        cWrite('-');
        v = -v;
    }
    var buf: [24]u8 = undefined;
    var i: usize = 0;
    var uv: u64 = @intCast(v);
    if (uv == 0) {
        cWrite('0');
        return;
    }
    while (uv > 0) : (i += 1) {
        buf[i] = @intCast('0' + (uv % 10));
        uv /= 10;
    }
    while (i > 0) {
        i -= 1;
        cWrite(buf[i]);
    }
}

pub fn cWriteStrAddr(addr: usize) usize {
    return ecall(9, addr, 0, 0);
}

pub fn fOpenAddr(fcb_addr: usize) usize {
    return ecall(15, fcb_addr, 0, 0);
}

pub fn fReadSeqAddr(fcb_addr: usize) usize {
    return ecall(20, fcb_addr, 0, 0);
}

pub fn fDmaOffAddr(dma_addr: usize) usize {
    return ecall(26, dma_addr, 0, 0);
}

pub fn fUserNum(val: u8) usize {
    return ecall(32, val, 0, 0);
}

pub fn fLockAddr(fcb_addr: usize) usize {
    return ecall(42, fcb_addr, 0, 0);
}
