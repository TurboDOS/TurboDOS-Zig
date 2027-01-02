//! Remote `tdfsd` file system backend over `netreq`.
//!
//! Wraps `netreq` for CP/M/TurboDOS FCB calls (`C-15..23`, `C-30`, `C-33..36`,
//! `C-40`, `C-42`, `C-43`), exact byte-length calls (`T-44, 45, 48, 49`),
//! allocation metadata (`T-19`), and `T-41` `FATDIR` directory operations
//! (`CHDIR`, `GETCWD`, `MKDIR`, `RMDIR`).

const std = @import("std");
const builtin = @import("builtin");
const netreq = @import("../netreq.zig");
const netdir = @import("../netdir.zig");

pub const Error = error{
    PathTooLong,
    NetworkError,
} || netreq.Error;

const CallTFn = *const fn (
    regs: *netreq.Regs,
    fcb: ?*[36]u8,
    dma_in: ?*const [128]u8,
    dma_out: ?*[128]u8,
) netreq.Error!void;

var test_call_t_fn: ?CallTFn = null;

fn invokeTFunction(
    regs: *netreq.Regs,
    fcb: ?*[36]u8,
    dma_in: ?*const [128]u8,
    dma_out: ?*[128]u8,
) netreq.Error!void {
    if (builtin.is_test) {
        if (test_call_t_fn) |f| return f(regs, fcb, dma_in, dma_out);
    }
    return netreq.callTFunction(regs, fcb, dma_in, dma_out);
}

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

/// Where a module for `T-41` begins on the server of each drive. `base` holds for drive
/// `unit` on node `did` only: each session has drives of its own.
const ModuleBase = struct { base: u8 = 0, unit: u8 = 0, did: u16 = 0 };
pub const ModuleBases = [16]ModuleBase;
var fatdir_base_cache: ModuleBases = @splat(.{});

pub fn resetCache() void {
    fatdir_base_cache = @splat(.{});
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

const OPEN_LEN_SENTINEL = [4]u8{ 0xFE, 0xFF, 0xFF, 0xFF };
const S1_SENTINEL: u8 = 0xFE;
const AL_SENTINEL: u8 = 0xFE;

/// `T-44` (`TDOS_OPEN_LEN`): `fcb[32] == 1` opens read-only, else shared RW.
/// On success (`AL == 0`), `fcb[32..36]` receives the 32-bit byte length.
///
/// Classic Z80/8086 TurboDOS 1.4x masters without `T-44` either skip `T-44` in
/// `NETSVC` `SVDISP` (leaving `AL` and the FCB untouched) or zero `AL = 0` in
/// `OSNTRY` `DECODE` without modifying the FCB. Both `tdfsd` (`c_open`) and
/// real TurboDOS `TPCSUP` (`TOFFCN`) clear `fcb[13]` (`S1`) to `0` and write
/// the 4-byte length into `fcb[32..36]`. Detect both no-op paths via sentinels
/// and return `error.NotImplemented` so callers fall back cleanly to `C-15`.
pub fn openLen(fcb: *[36]u8) netreq.Error!u8 {
    const ro = (fcb[32] == 1);
    @memset(fcb[12..32], 0);
    fcb[13] = S1_SENTINEL;
    @memcpy(fcb[32..36], &OPEN_LEN_SENTINEL);
    var regs: netreq.Regs = .{
        .al = AL_SENTINEL,
        .cl = 44,
        .ch = if (ro) 0x01 else 0x05,
        .bl = 0xFF,
    };
    try invokeTFunction(&regs, fcb, null, null);
    if (regs.al == AL_SENTINEL) {
        fcb[13] = 0;
        @memset(fcb[32..36], 0);
        return error.NotImplemented;
    }
    if (regs.al != 0) {
        fcb[13] = 0;
        @memset(fcb[32..36], 0);
        return regs.al;
    }
    if (fcb[13] == S1_SENTINEL and
        std.mem.eql(u8, fcb[32..36], &OPEN_LEN_SENTINEL) and
        std.mem.allEqual(u8, fcb[16..32], 0))
    {
        fcb[13] = 0;
        @memset(fcb[32..36], 0);
        return error.NotImplemented;
    }
    return 0;
}

/// `T-45` (`TDOS_MAKE_LEN`): creates a file in shared RW mode with 0 byte length.
///
/// Classic Z80/8086 TurboDOS 1.4x masters without `T-45` either echo `AL` in
/// `NETSVC` `SVDISP` or return `AL = 0` in `OSNTRY` `DECODE` without creating
/// the file or modifying the FCB. Both `tdfsd` (`c_make`) and real TurboDOS
/// `TPCSUP` (`TMFFCN`) clear `fcb[13]` (`S1`) to `0`. Detect both no-op paths
/// and return `error.NotImplemented` so callers fall back cleanly to `C-22`.
pub fn makeLen(fcb: *[36]u8) netreq.Error!u8 {
    @memset(fcb[12..36], 0);
    fcb[13] = S1_SENTINEL;
    var regs: netreq.Regs = .{
        .al = AL_SENTINEL,
        .cl = 45,
        .ch = 0x05,
        .bl = 0x00,
    };
    try invokeTFunction(&regs, fcb, null, null);
    if (regs.al == AL_SENTINEL) {
        fcb[13] = 0;
        return error.NotImplemented;
    }
    if (regs.al != 0) {
        fcb[13] = 0;
        return regs.al;
    }
    if (fcb[13] == S1_SENTINEL and std.mem.allEqual(u8, fcb[16..32], 0)) {
        fcb[13] = 0;
        return error.NotImplemented;
    }
    return 0;
}

/// `T-48` (`TDOS_SET_LEN`): sets exact 32-bit byte length from `fcb[32..36]`.
pub fn setLen(fcb: *[36]u8) netreq.Error!u8 {
    var dma: [128]u8 = @splat(0);
    @memcpy(dma[0..4], fcb[32..36]);
    var regs: netreq.Regs = .{
        .al = AL_SENTINEL,
        .cl = 48,
    };
    try invokeTFunction(&regs, fcb, &dma, null);
    if (regs.al == AL_SENTINEL) return error.NotImplemented;
    return regs.al;
}

/// `T-49` (`TDOS_GET_LEN`): reads exact 32-bit byte length into `fcb[32..36]`.
pub fn getLen(fcb: *[36]u8) netreq.Error!u8 {
    var dma: [128]u8 = @splat(0xEE);
    var regs: netreq.Regs = .{
        .al = AL_SENTINEL,
        .cl = 49,
    };
    try invokeTFunction(&regs, fcb, null, &dma);
    if (regs.al == AL_SENTINEL) return error.NotImplemented;
    if (regs.al == 0) {
        if (std.mem.allEqual(u8, &dma, 0xEE)) {
            return error.NotImplemented;
        }
        @memcpy(fcb[32..36], dma[0..4]);
    }
    return regs.al;
}

/// `T-46` (lock) or `T-47` (unlock): offset and length go in the record.
pub fn lockRange(fcb: *[36]u8, start: u32, len: u32, unlock: bool) netreq.Error!u8 {
    var region: [128]u8 = @splat(0);
    std.mem.writeInt(u32, region[0..4], start, .little);
    std.mem.writeInt(u32, region[4..8], len, .little);
    var regs: netreq.Regs = .{
        .al = AL_SENTINEL,
        .cl = if (unlock) 47 else 46,
    };
    try invokeTFunction(&regs, fcb, &region, null);
    if (regs.al == AL_SENTINEL) return error.NotImplemented;
    return regs.al;
}

/// `T-19` (`TDOS_ALLOC_INFO`): queries block size, total blocks, and free blocks.
/// A valid TurboDOS `T-19` reply has `AL` = block size `3..7` (optionally with
/// bits 6/7 set), never `0xFF`. `AL == 0xFF` is returned by `tdfsd` `no_service`
/// / `NETMGR NOSVC` when the target machine is offline or unreachable.
pub fn allocInfo(drv: u8) Error!AllocInfo {
    var regs: netreq.Regs = .{
        .cl = 19,
        .dl = drv & 0x0F,
    };
    try invokeTFunction(&regs, null, null, null);
    if (regs.al == 0xFF) return error.NetworkError;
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

/// `T-25` (`TDOS_LOCK_DRIVE`): locks (`DH = 0xFF`) or unlocks (`DH = 0x00`) remote drive `drv`.
pub fn lockDrive(drv: u8, lock: bool) netreq.Error!u8 {
    var regs: netreq.Regs = .{
        .cl = 25,
        .dl = drv & 0x0F,
        .dh = if (lock) 0xFF else 0x00,
    };
    try netreq.callTFunction(&regs, null, null, null);
    return regs.al;
}

/// IPG5 `T-11` (Rebuild Disk Map) forwarded to remote master.
pub fn rebuildMap(drv: u8) netreq.Error!u8 {
    var regs: netreq.Regs = .{
        .cl = 11,
        .dl = drv & 0x0F,
    };
    try netreq.callTFunction(&regs, null, null, null);
    return regs.al;
}

/// IPG5 `T-26` (Flush/Free Buffers) forwarded to remote master.
pub fn flushBuffers(drv: u8, flags: u8) netreq.Error!u8 {
    var regs: netreq.Regs = .{
        .cl = 26,
        .dl = drv & 0x0F,
        .dh = flags,
    };
    try netreq.callTFunction(&regs, null, null, null);
    return regs.al;
}

/// IPG5 `T-42` (Reorganize Disk Directory) forwarded to remote master.
pub fn reorgDir(drv: u8) netreq.Error!u8 {
    var regs: netreq.Regs = .{
        .cl = 42,
        .dl = drv & 0x0F,
    };
    try netreq.callTFunction(&regs, null, null, null);
    return regs.al;
}

/// Probes `"FATDIR  "` on remote drive `drv` via `T-41 BL=0` (caching base fn).
pub fn lookupFatdir(drv: u8) netreq.Error!u8 {
    return lookupModule(&fatdir_base_cache, "FATDIR  ", drv);
}

/// Asks the server of drive `drv` for the module `name`, unless `cache` knows.
pub fn lookupModule(cache: *ModuleBases, name: *const [8]u8, drv: u8) netreq.Error!u8 {
    const idx = drv & 0x0F;
    const entry = (try netreq.currentSession()).drives[idx];
    const known = cache[idx];
    if (known.base != 0 and known.unit == entry.flag and known.did == entry.target) return known.base;

    var dma_in: [128]u8 = @splat(0);
    @memcpy(dma_in[0..8], name);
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
    cache[idx] = .{ .base = regs.al, .unit = entry.flag, .did = entry.target };
    return regs.al;
}

/// `CHDIR` with this in `DH` is only for the process that asks, and the reply has
/// `OWN_DONE`. Without it, and in an older `tdfsd`, all sessions of this machine
/// share one directory on each drive.
const OWN_DIRECTORY = 1;
const OWN_DONE = 2;

/// A reply to `CHDIR path`, which was sent in the link epoch `epoch`.
fn noteChdir(drv: u8, regs: *const netreq.Regs, path: []const u8, epoch: u64) void {
    if (regs.al != 0 or regs.dh != OWN_DONE) return;
    const session = netreq.currentSession() catch return;
    netdir.note(session.pid, drv, session.drives[drv & 0x0F].target, path, epoch);
}

/// If this session, or an earlier process with its number, has left the root of a drive.
pub fn hasOwnDirectory(drv: u8) bool {
    const session = netreq.currentSession() catch return false;
    return netdir.isAway(session.pid, drv);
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
        .dh = if (sub == 0) OWN_DIRECTORY else 0,
    };
    const epoch = netreq.callTFunctionEpoch(&regs, null, &dma_in, &dma_out) catch |err| {
        if (err == error.PeerRestarted) fatdir_base_cache[idx] = .{};
        return err;
    };
    if (sub == 0) noteChdir(idx, &regs, path, epoch);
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
        if (err == error.PeerRestarted) fatdir_base_cache[idx] = .{};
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
        if (err == error.PeerRestarted) fatdir_base_cache[idx] = .{};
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
    // `FATDIR` has base 1 on every server, so this is `CHDIR`.
    const chdir = func_bl == 1 and regs.dh == 0;
    if (chdir) regs.dh = OWN_DIRECTORY;
    // The reply may go to the same buffer.
    const path = (dma_in orelse &empty_dma).*;
    const epoch = try netreq.callTFunctionEpoch(&regs, null, &path, dma_out);
    if (chdir) {
        const len = std.mem.indexOfScalar(u8, &path, 0) orelse path.len;
        noteChdir(if (route_ch & 0xF0 == 0x10) route_ch else regs.dl, &regs, path[0..len], epoch);
        regs.dh = 0;
    }
    return regs;
}

// --- Host unit tests ---

fn mockLegacyMasterNoop(
    regs: *netreq.Regs,
    _: ?*[36]u8,
    _: ?*const [128]u8,
    _: ?*[128]u8,
) netreq.Error!void {
    // Classic TurboDOS 1.4x OSNTRY DECODE without TPCSUP zeroes AL = 0
    // leaving the FCB and DMA buffer completely untouched.
    regs.al = 0;
}

fn mockLegacyMasterSvdispSkip(
    _: *netreq.Regs,
    _: ?*[36]u8,
    _: ?*const [128]u8,
    _: ?*[128]u8,
) netreq.Error!void {
    // Classic Z80 TurboDOS 1.4x NETSVC SVDISP skips out-of-range T-44..49,
    // leaving AL (= AL_SENTINEL) and the FCB untouched.
}

fn mockTpcsupZeroByteMaster(
    regs: *netreq.Regs,
    fcb: ?*[36]u8,
    _: ?*const [128]u8,
    dma_out: ?*[128]u8,
) netreq.Error!void {
    // Real TurboDOS 8086 TPCSUP: clears FCB.S1, leaves DM zero for 0-byte CP/M
    // file, writes 4-byte length in CR..R2 (T-44) or dma[0..4] only (T-49).
    switch (regs.cl) {
        44 => {
            const f = fcb.?;
            f[13] = 0;
            std.mem.writeInt(u32, f[32..36], 0, .little);
            regs.al = 0;
        },
        45 => {
            const f = fcb.?;
            f[13] = 0;
            regs.al = 0;
        },
        48 => regs.al = 0,
        49 => {
            const d = dma_out.?;
            std.mem.writeInt(u32, d[0..4], 123, .little);
            regs.al = 0;
        },
        else => regs.al = 0xFF,
    }
}

fn mockTdfsdLenSupport(
    regs: *netreq.Regs,
    fcb: ?*[36]u8,
    _: ?*const [128]u8,
    dma_out: ?*[128]u8,
) netreq.Error!void {
    switch (regs.cl) {
        44 => {
            const f = fcb.?;
            f[13] = 0;
            f[16] = 'T';
            f[17] = 'D';
            // Even a 1-byte or 0-byte file must succeed on a real T-44 server.
            const len: u32 = if (f[1] == 'Z') 0 else 1;
            std.mem.writeInt(u32, f[32..36], len, .little);
            regs.al = 0;
        },
        45 => {
            const f = fcb.?;
            f[13] = 0;
            f[16] = 'T';
            f[17] = 'D';
            regs.al = 0;
        },
        48 => regs.al = 0,
        49 => {
            const d = dma_out.?;
            @memset(d, 0);
            std.mem.writeInt(u32, d[0..4], 67, .little);
            regs.al = 0;
        },
        19 => {
            if (regs.dl == 10) { // offline routed node -> no_service AL = 0xFF
                regs.al = 0xFF;
            } else {
                regs.al = 0x84; // 2K blocks, fixed disk
                regs.cl = 8;
                regs.bl = 0x00;
                regs.bh = 0x10;
                regs.dl = 0x00;
                regs.dh = 0x08;
            }
        },
        else => regs.al = 0xFF,
    }
}

test "T-44/45/48/49 detect DECODE AL=0 no-op and SVDISP skip from TurboDOS 1.4x masters" {
    test_call_t_fn = mockLegacyMasterNoop;
    defer test_call_t_fn = null;

    var fcb: [36]u8 = @splat(0);
    fcb[0] = 11; // K:
    @memcpy(fcb[1..12], "TEST    TXT");
    fcb[32] = 1; // RO flag

    try std.testing.expectError(error.NotImplemented, openLen(&fcb));
    try std.testing.expectEqual(@as(u8, 0), fcb[13]);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, fcb[32..36], .little));

    try std.testing.expectError(error.NotImplemented, makeLen(&fcb));
    try std.testing.expectEqual(@as(u8, 0), fcb[13]);

    try std.testing.expectError(error.NotImplemented, getLen(&fcb));

    // Also test SVDISP skip where AL comes back untouched (= AL_SENTINEL).
    test_call_t_fn = mockLegacyMasterSvdispSkip;
    fcb[32] = 1;
    try std.testing.expectError(error.NotImplemented, openLen(&fcb));
    try std.testing.expectEqual(@as(u8, 0), fcb[13]);
    try std.testing.expectError(error.NotImplemented, makeLen(&fcb));
    try std.testing.expectError(error.NotImplemented, setLen(&fcb));
    try std.testing.expectError(error.NotImplemented, getLen(&fcb));
}

test "T-44/45/48/49 succeed on tdfsd and TPCSUP (including 0-byte/1-byte) and T-19 detects offline peer" {
    test_call_t_fn = mockTdfsdLenSupport;
    defer test_call_t_fn = null;

    var fcb1: [36]u8 = @splat(0);
    fcb1[0] = 1;
    @memcpy(fcb1[1..12], "ONE     TXT");
    fcb1[32] = 1;
    try std.testing.expectEqual(@as(u8, 0), try openLen(&fcb1));
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, fcb1[32..36], .little));

    var fcb0: [36]u8 = @splat(0);
    fcb0[0] = 1;
    @memcpy(fcb0[1..12], "ZERO    TXT");
    fcb0[32] = 1;
    try std.testing.expectEqual(@as(u8, 0), try openLen(&fcb0));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, fcb0[32..36], .little));

    var mfcb: [36]u8 = @splat(0);
    mfcb[0] = 1;
    @memcpy(mfcb[1..12], "NEW     TXT");
    try std.testing.expectEqual(@as(u8, 0), try makeLen(&mfcb));
    try std.testing.expectEqual(@as(u8, 0), try setLen(&mfcb));

    try std.testing.expectEqual(@as(u8, 0), try getLen(&fcb1));
    try std.testing.expectEqual(@as(u32, 67), std.mem.readInt(u32, fcb1[32..36], .little));

    // Online T-19 succeeds; offline routed node (AL=0xFF) returns error.NetworkError.
    const ai = try allocInfo(0);
    try std.testing.expectEqual(@as(u8, 0x84), ai.blksiz);
    try std.testing.expectEqual(@as(u16, 0x1000), ai.total_blks);
    try std.testing.expectEqual(@as(u16, 0x0800), ai.free_blks);
    try std.testing.expectError(error.NetworkError, allocInfo(10));

    // Real TurboDOS 8086 TPCSUP (clears S1, may leave DM zero on empty CP/M file,
    // and RFLFCN only writes 4 bytes to DMA[0..4]).
    test_call_t_fn = mockTpcsupZeroByteMaster;
    var tfcb: [36]u8 = @splat(0);
    tfcb[0] = 1;
    @memcpy(tfcb[1..12], "EMPTY   TXT");
    tfcb[32] = 1;
    try std.testing.expectEqual(@as(u8, 0), try openLen(&tfcb));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, tfcb[32..36], .little));
    try std.testing.expectEqual(@as(u8, 0), try makeLen(&tfcb));
    try std.testing.expectEqual(@as(u8, 0), try setLen(&tfcb));
    try std.testing.expectEqual(@as(u8, 0), try getLen(&tfcb));
    try std.testing.expectEqual(@as(u32, 123), std.mem.readInt(u32, tfcb[32..36], .little));
}
