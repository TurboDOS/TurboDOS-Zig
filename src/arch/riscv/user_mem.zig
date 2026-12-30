//! Shared U-mode memory validation and SUM-guarded copy helpers.

const std = @import("std");
const csr = @import("csr.zig");

pub const BASE_PAGE_START: usize = 0x0000_1000;
pub const BASE_PAGE_END: usize = 0x0000_2000;
pub const TPA_START: usize = 0x0040_0000;

/// Returns true iff `[user_addr, user_addr + len)` lies completely inside
/// `[0x1000, 0x2000)` or `[0x400000, 0x400000 + tpa_size)` with no wraparound.
pub fn isValidUserRange(user_addr: usize, len: usize, tpa_size: usize) bool {
    if (tpa_size == 0) return false;
    const end = std.math.add(usize, user_addr, len) catch return false;
    const tpa_end = std.math.add(usize, TPA_START, tpa_size) catch return false;
    if (len == 0) {
        return (user_addr >= BASE_PAGE_START and user_addr < BASE_PAGE_END) or
            (user_addr >= TPA_START and user_addr < tpa_end);
    }
    const in_base = (user_addr >= BASE_PAGE_START and end <= BASE_PAGE_END);
    const in_tpa = (user_addr >= TPA_START and end <= tpa_end);
    return in_base or in_tpa;
}

pub fn copyFromUser(dst: []u8, user_addr: usize, tpa_size: usize) bool {
    if (!isValidUserRange(user_addr, dst.len, tpa_size)) return false;
    if (dst.len == 0) return true;

    const prev = csr.setSstatus(csr.SSTATUS_SUM);
    defer {
        if ((prev & csr.SSTATUS_SUM) == 0) {
            _ = csr.clearSstatus(csr.SSTATUS_SUM);
        }
    }

    const src: [*]const volatile u8 = @ptrFromInt(user_addr);
    for (dst, 0..) |*b, i| {
        b.* = src[i];
    }
    return true;
}

pub fn copyToUser(user_addr: usize, src: []const u8, tpa_size: usize) bool {
    if (!isValidUserRange(user_addr, src.len, tpa_size)) return false;
    if (src.len == 0) return true;

    const prev = csr.setSstatus(csr.SSTATUS_SUM);
    defer {
        if ((prev & csr.SSTATUS_SUM) == 0) {
            _ = csr.clearSstatus(csr.SSTATUS_SUM);
        }
    }

    const dst: [*]volatile u8 = @ptrFromInt(user_addr);
    for (src, 0..) |b, i| {
        dst[i] = b;
    }
    return true;
}

test "isValidUserRange rejects NULL, kernel addresses, crosses, and wraparound" {
    const tpa = 16 * 1024 * 1024;
    try std.testing.expect(!isValidUserRange(0, 1, tpa));
    try std.testing.expect(!isValidUserRange(0, 0, tpa));
    try std.testing.expect(!isValidUserRange(0x0FFF, 2, tpa));
    try std.testing.expect(isValidUserRange(0x1000, 256, tpa));
    try std.testing.expect(isValidUserRange(0x1000, 4096, tpa));
    try std.testing.expect(!isValidUserRange(0x1000, 4097, tpa));
    try std.testing.expect(!isValidUserRange(0x2000, 1, tpa));
    try std.testing.expect(isValidUserRange(0x0040_0000, 128, tpa));
    try std.testing.expect(isValidUserRange(0x0040_0000 + tpa - 128, 128, tpa));
    try std.testing.expect(!isValidUserRange(0x0040_0000 + tpa - 127, 128, tpa));
    try std.testing.expect(!isValidUserRange(0x8020_0000, 16, tpa));
    try std.testing.expect(!isValidUserRange(std.math.maxInt(usize) - 4, 8, tpa));
    try std.testing.expect(!isValidUserRange(0x1000, 1, 0));
}
