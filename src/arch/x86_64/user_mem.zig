//! User memory validation and copy helpers (x86-64).
//! The address rules are the ones of `arch/riscv/user_mem.zig`.

const std = @import("std");
const cpu = @import("cpu.zig");

pub const BASE_PAGE_START: usize = 0x0000_1000;
pub const BASE_PAGE_END: usize = 0x0000_2000;
pub const TPA_START: usize = 0x0040_0000;

/// True iff `[user_addr, user_addr + len)` lies completely inside the base
/// page or the program area.
pub fn isValidUserRange(user_addr: usize, len: usize, tpa_size: usize) bool {
    if (tpa_size == 0) return false;
    const end = std.math.add(usize, user_addr, len) catch return false;
    const tpa_end = std.math.add(usize, TPA_START, tpa_size) catch return false;
    if (len == 0) {
        return (user_addr >= BASE_PAGE_START and user_addr < BASE_PAGE_END) or
            (user_addr >= TPA_START and user_addr < tpa_end);
    }
    return (user_addr >= BASE_PAGE_START and end <= BASE_PAGE_END) or
        (user_addr >= TPA_START and end <= tpa_end);
}

inline fn copyBytes(dst: usize, src: usize, len: usize) void {
    var d = dst;
    var s = src;
    var n = len;
    cpu.allowUserAccess();
    asm volatile ("rep movsb"
        : [d] "+{rdi}" (d),
          [s] "+{rsi}" (s),
          [n] "+{rcx}" (n),
        :
        : .{ .memory = true }
    );
    cpu.denyUserAccess();
}

pub fn copyFromUser(dst: []u8, user_addr: usize, tpa_size: usize) bool {
    if (!isValidUserRange(user_addr, dst.len, tpa_size)) return false;
    copyBytes(@intFromPtr(dst.ptr), user_addr, dst.len);
    return true;
}

pub fn copyToUser(user_addr: usize, src: []const u8, tpa_size: usize) bool {
    if (!isValidUserRange(user_addr, src.len, tpa_size)) return false;
    copyBytes(user_addr, @intFromPtr(src.ptr), src.len);
    return true;
}

test "isValidUserRange rejects NULL, kernel addresses, crosses, and wraparound" {
    const tpa = 16 * 1024 * 1024;
    try std.testing.expect(!isValidUserRange(0, 1, tpa));
    try std.testing.expect(!isValidUserRange(0x0FFF, 2, tpa));
    try std.testing.expect(isValidUserRange(0x1000, 4096, tpa));
    try std.testing.expect(!isValidUserRange(0x1000, 4097, tpa));
    try std.testing.expect(isValidUserRange(0x0040_0000 + tpa - 128, 128, tpa));
    try std.testing.expect(!isValidUserRange(0x0040_0000 + tpa - 127, 128, tpa));
    try std.testing.expect(!isValidUserRange(0xFFFF_FFFF_8010_0000, 16, tpa));
    try std.testing.expect(!isValidUserRange(std.math.maxInt(usize) - 4, 8, tpa));
    try std.testing.expect(!isValidUserRange(0x1000, 1, 0));
}
