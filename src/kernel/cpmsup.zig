//! CP/M support (`CPMSUP`): the disk parameter block of C-function 31, for the
//! kernel modules that run older programs (`LOD386`, `EMU86`).

const std = @import("std");
const netreq = @import("netreq.zig");
const osntry = @import("osntry.zig");
const vfs = @import("vfs.zig");

/// CP/M-86 disk parameter block, as `CPMSUP.A` `DPBFCN` builds it.
pub const Dpb = extern struct {
    spt: u16 align(1),
    bsh: u8,
    blm: u8,
    exm: u8,
    dsm: u16 align(1),
    drm: u16 align(1),
    al: u16 align(1),
    cks: u16 align(1) = 0,
    off: u16 align(1),
    pad: u8 = 0,
};

comptime {
    if (@sizeOf(Dpb) != 16) @compileError("DPB copy must be 16 bytes");
}

pub fn currentDpb() osntry.Error!Dpb {
    try osntry.checkAbort();
    const drv = try osntry.currentDrive();
    const alloc = try vfs.allocInfo(drv);
    const phys = try physicalInfo(drv);
    return buildDpb(
        alloc,
        phys.al,
        @as(u16, phys.bl) | (@as(u16, phys.bh) << 8),
        @as(u16, phys.cl) | (@as(u16, phys.ch) << 8),
    );
}

/// `T-20`, physical disk information. A local drive reports what tdfsd does:
/// 32 sectors of 512 bytes, no reserved tracks.
pub fn physicalInfo(drv: u8) osntry.Error!netreq.Regs {
    if (vfs.isLocalDrive(drv)) return .{ .cl = 0, .al = 2, .bl = 32 };
    var regs: netreq.Regs = .{ .cl = 20, .dl = drv };
    try netreq.callTFunction(&regs, null, null, null);
    return regs;
}

/// The arithmetic of `DPBFCN` in `CPMSUP.A`, except that EXM is halved with a
/// shift: its `ROR` sets bit 7 for 2 KB and larger blocks.
pub fn buildDpb(alloc: vfs.AllocInfo, sector_code: u8, sectors_per_track: u16, reserved_tracks: u16) Dpb {
    const bsh: u3 = @truncate(alloc.blksiz);
    const blm: u8 = @intCast((@as(u16, 1) << bsh) - 1);
    const dsm = alloc.total_blks -% 1;
    var exm = std.math.rotr(u8, blm, 3) & 0x0F;
    if (dsm > 0xFF) exm >>= 1;
    const dir_bits: u5 = @min(alloc.dirblks, 16);
    return .{
        .spt = @truncate(@as(u32, sectors_per_track) << @min(sector_code, 7)),
        .bsh = bsh,
        .blm = blm,
        .exm = exm,
        .dsm = dsm,
        .drm = @as(u16, @truncate(@as(u32, alloc.dirblks) << (@as(u5, bsh) + 2))) -% 1,
        .al = @truncate(@as(u32, 0xFFFF_0000) >> dir_bits),
        .off = reserved_tracks,
    };
}

// --- Host unit tests ---

test "buildDpb" {
    // 4 KB blocks, 1000 of them, 2 for the directory
    const dpb = buildDpb(.{ .blksiz = 5, .dirblks = 2, .total_blks = 1000, .free_blks = 0 }, 2, 32, 1);
    try std.testing.expectEqual(@as(u16, 128), dpb.spt);
    try std.testing.expectEqual(@as(u8, 5), dpb.bsh);
    try std.testing.expectEqual(@as(u8, 31), dpb.blm);
    try std.testing.expectEqual(@as(u8, 1), dpb.exm);
    try std.testing.expectEqual(@as(u16, 999), dpb.dsm);
    try std.testing.expectEqual(@as(u16, 255), dpb.drm);
    try std.testing.expectEqual(@as(u16, 0xC000), dpb.al);
    try std.testing.expectEqual(@as(u16, 1), dpb.off);
    // 1 KB blocks, 200 of them: EXM 0
    try std.testing.expectEqual(@as(u8, 0), buildDpb(.{ .blksiz = 3, .dirblks = 1, .total_blks = 200, .free_blks = 0 }, 0, 26, 2).exm);
}
