//! Remote `tdfsd` file system backend over `netreq`.
//!
//! Wraps `netreq` for CP/M/TurboDOS FCB calls (`C-15..23`, `C-30`, `C-33..36`,
//! `C-40`, `C-42`, `C-43`), exact byte-length calls (`T-44, 45, 48, 49`),
//! allocation metadata (`T-19`), and `T-41` `FATDIR` directory operations
//! (`CHDIR`, `GETCWD`, `MKDIR`, `RMDIR`).

const std = @import("std");
const netreq = @import("../netreq.zig");

pub const Error = error{
    PathTooLong,
} || netreq.Error;

pub const AllocInfo = struct {
    blksiz: u8,
    dirblks: u8,
    total_blks: u16,
    free_blks: u16,
};

pub const GetcwdInfo = struct {
    al: u8,
    is_fat: bool,
};

var fatdir_base_cache: [16]u8 = @splat(0);

pub fn resetCache() void {
    fatdir_base_cache = @splat(0);
}

pub fn fcbCall(
    fn_num: u8,
    regs: *netreq.Regs,
    fcb: *[36]u8,
    dma_in: ?*const [128]u8,
    dma_out: ?*[128]u8,
) netreq.Error!void {
    regs.cl = fn_num;
    try netreq.callCFunction(regs, fcb, dma_in, dma_out);
}

/// `T-44` (`TDOS_OPEN_LEN`): `fcb[32] == 1` opens read-only, else shared RW.
/// On success (`AL == 0`), `fcb[32..36]` receives the 32-bit byte length.
pub fn openLen(fcb: *[36]u8) netreq.Error!u8 {
    const ro = (fcb[32] == 1);
    var regs: netreq.Regs = .{
        .cl = 44,
        .ch = if (ro) 0x01 else 0x05,
        .bl = 0xFF,
    };
    try netreq.callTFunction(&regs, fcb, null, null);
    return regs.al;
}

/// `T-45` (`TDOS_MAKE_LEN`): creates a file in shared RW mode with 0 byte length.
pub fn makeLen(fcb: *[36]u8) netreq.Error!u8 {
    var regs: netreq.Regs = .{
        .cl = 45,
        .ch = 0x05,
        .bl = 0x00,
    };
    try netreq.callTFunction(&regs, fcb, null, null);
    return regs.al;
}

/// `T-48` (`TDOS_SET_LEN`): sets exact 32-bit byte length from `fcb[32..36]`.
pub fn setLen(fcb: *[36]u8) netreq.Error!u8 {
    var dma: [128]u8 = @splat(0);
    @memcpy(dma[0..4], fcb[32..36]);
    var regs: netreq.Regs = .{ .cl = 48 };
    try netreq.callTFunction(&regs, fcb, &dma, null);
    return regs.al;
}

/// `T-49` (`TDOS_GET_LEN`): reads exact 32-bit byte length into `fcb[32..36]`.
pub fn getLen(fcb: *[36]u8) netreq.Error!u8 {
    var dma: [128]u8 = @splat(0);
    var regs: netreq.Regs = .{ .cl = 49 };
    try netreq.callTFunction(&regs, fcb, null, &dma);
    if (regs.al == 0) {
        @memcpy(fcb[32..36], dma[0..4]);
    }
    return regs.al;
}

/// `T-19` (`TDOS_ALLOC_INFO`): queries block size, total blocks, and free blocks.
pub fn allocInfo(drv: u8) netreq.Error!AllocInfo {
    var regs: netreq.Regs = .{
        .cl = 19,
        .dl = drv & 0x0F,
    };
    try netreq.callTFunction(&regs, null, null, null);
    return .{
        .blksiz = regs.al,
        .dirblks = regs.cl,
        .total_blks = @as(u16, regs.bl) | (@as(u16, regs.bh) << 8),
        .free_blks = @as(u16, regs.dl) | (@as(u16, regs.dh) << 8),
    };
}

/// `T-21` (`DH = 0xFF` query): queries drive ready (`BL != 0`) and read-only (`BH != 0`) flags.
pub fn driveStatus(drv: u8) netreq.Error!netreq.Regs {
    var regs: netreq.Regs = .{
        .cl = 21,
        .dl = drv & 0x0F,
        .dh = 0xFF,
    };
    try netreq.callTFunction(&regs, null, null, null);
    return regs;
}

/// Probes `"FATDIR  "` on remote drive `drv` via `T-41 BL=0` (caching base fn).
pub fn lookupFatdir(drv: u8) netreq.Error!u8 {
    const idx = drv & 0x0F;
    if (fatdir_base_cache[idx] != 0) return fatdir_base_cache[idx];

    var dma_in: [128]u8 = @splat(0);
    @memcpy(dma_in[0..8], "FATDIR  ");
    var dma_out: [128]u8 = @splat(0);

    var regs: netreq.Regs = .{
        .cl = 41,
        .ch = 0x10 | idx,
        .bl = 0,
        .dl = idx,
    };
    try netreq.callTFunction(&regs, null, &dma_in, &dma_out);
    if (regs.al == 0 or regs.al == 0xFF) {
        return error.NotRemoteFunction;
    }
    fatdir_base_cache[idx] = regs.al;
    return regs.al;
}

/// `T-41 FATDIR` subfunction with NUL-terminated path (`0=CHDIR`, `3=MKDIR`, `4=RMDIR`).
pub fn fatdirPathOp(drv: u8, sub: u8, path: []const u8) Error!u8 {
    if (path.len > 127) return error.PathTooLong;
    const idx = drv & 0x0F;
    const base = try lookupFatdir(idx);

    var dma_in: [128]u8 = @splat(0);
    @memcpy(dma_in[0..path.len], path);
    dma_in[path.len] = 0;

    var dma_out: [128]u8 = @splat(0);
    var regs: netreq.Regs = .{
        .cl = 41,
        .ch = 0x10 | idx,
        .bl = base +% sub,
        .dl = idx,
    };
    netreq.callTFunction(&regs, null, &dma_in, &dma_out) catch |err| {
        if (err == error.PeerRestarted) fatdir_base_cache[idx] = 0;
        return err;
    };
    return regs.al;
}

/// `T-41 FATDIR` subfunction `1` (`GETCWD`): retrieves NUL-terminated path into `out_path`
/// and reports whether the drive is FAT (`DH == 0xFA` on `AL == 0`).
pub fn fatdirGetcwdInfo(drv: u8, out_path: *[124]u8) Error!GetcwdInfo {
    const idx = drv & 0x0F;
    const base = try lookupFatdir(idx);

    var dma_in: [128]u8 = @splat(0);
    var dma_out: [128]u8 = @splat(0);
    var regs: netreq.Regs = .{
        .cl = 41,
        .ch = 0x10 | idx,
        .bl = base +% 1,
        .dl = idx,
    };
    netreq.callTFunction(&regs, null, &dma_in, &dma_out) catch |err| {
        if (err == error.PeerRestarted) fatdir_base_cache[idx] = 0;
        return err;
    };
    if (regs.al == 0) {
        @memset(out_path, 0);
        const end = std.mem.indexOfScalar(u8, dma_out[0..123], 0) orelse 123;
        @memcpy(out_path[0..end], dma_out[0..end]);
    }
    return .{
        .al = regs.al,
        .is_fat = (regs.al == 0 and regs.dh == 0xFA),
    };
}

/// `T-41 FATDIR` subfunction `1` (`GETCWD`): retrieves NUL-terminated path into `out_path`.
pub fn fatdirGetcwd(drv: u8, out_path: *[124]u8) Error!u8 {
    return (try fatdirGetcwdInfo(drv, out_path)).al;
}

/// `T-41 FATDIR` subfunction `5` (`DOFIND`): stateless directory search passing `rec` in and out.
pub fn fatdirFind(drv: u8, rec: *[128]u8) Error!u8 {
    const idx = drv & 0x0F;
    const base = try lookupFatdir(idx);

    var regs: netreq.Regs = .{
        .cl = 41,
        .ch = 0x10 | idx,
        .bl = base +% 5,
        .dl = idx,
    };
    netreq.callTFunction(&regs, null, rec, rec) catch |err| {
        if (err == error.PeerRestarted) fatdir_base_cache[idx] = 0;
        return err;
    };
    return regs.al;
}

/// Direct `T-41` pass-through (`241 TDOS_USER_FUNC`).
pub fn userFunc(
    route_ch: u8,
    func_bl: u8,
    arg_bh: u8,
    dx: u16,
    dma_in: ?*const [128]u8,
    dma_out: ?*[128]u8,
) netreq.Error!netreq.Regs {
    var empty_dma: [128]u8 = @splat(0);
    var regs: netreq.Regs = .{
        .cl = 41,
        .ch = route_ch,
        .bl = func_bl,
        .bh = arg_bh,
        .dl = @truncate(dx),
        .dh = @truncate(dx >> 8),
    };
    try netreq.callTFunction(&regs, null, dma_in orelse &empty_dma, dma_out);
    return regs;
}
