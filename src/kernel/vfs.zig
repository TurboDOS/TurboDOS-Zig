//! Virtual File System (VFS) seam between `osntry` and drive backends.
//!
//! Maintains the 16-slot drive table (`A:`..`P:`) populated from `DSKAST` in
//! `sysgen_par.readConfig()`:
//! - bit 7 set (`0x80..0x8F`) -> remote `tdfsd_fs`
//! - bit 7 clear (`0x00..0x7F`) -> local drive (`error.LocalDriveNotImplemented` in Phase 1)
//! - `0xFF` -> unassigned (`error.InvalidDrive`)
//!
//! Phase 2 `VFS_*` syscalls (`256..261`) on `tdfsd` drives return `-ENOTSUP` (`-95`)
//! and never shorten filenames silently.

const std = @import("std");
const builtin = @import("builtin");
const sysgen_par = @import("sysgen_par.zig");
const netreq = @import("netreq.zig");
const tdfsd_fs = @import("fs/tdfsd_fs.zig");

comptime {
    if (builtin.is_test) {
        _ = tdfsd_fs;
    }
}

pub const ENOTSUP: i32 = -95;

pub const DriveKind = union(enum) {
    unassigned,
    local: u8,
    remote: struct {
        unit: u8,
        did: u16,
    },
};

pub const Error = error{
    InvalidDrive,
    LocalDriveNotImplemented,
    NotSupported,
    InvalidArgument,
} || tdfsd_fs.Error;

pub const AllocInfo = tdfsd_fs.AllocInfo;
pub const GetcwdInfo = tdfsd_fs.GetcwdInfo;

var drive_table: [16]DriveKind = @splat(.unassigned);
var ro_vector: u16 = 0;

pub fn resetRoVector() void {
    ro_vector = 0;
}

pub fn getRoVector() u16 {
    return ro_vector;
}

pub fn isDriveRo(drv_idx: u8) bool {
    return drv_idx < 16 and (ro_vector & (@as(u16, 1) << @intCast(drv_idx))) != 0;
}

pub fn setDriveRo(drv_idx: u8) Error!void {
    const idx = try resolveDriveIndex(drv_idx);
    ro_vector |= @as(u16, 1) << @intCast(idx);
}

pub fn clearRoMask(mask: u16) void {
    ro_vector &= ~mask;
}

/// Returns `-ENOTSUP` (`-95`) for Phase 2 `VFS_*` (`256..261`) on `tdfsd` drives.
pub fn vfsNotSupported() i32 {
    return ENOTSUP;
}

pub fn initFromConfig(cfg: sysgen_par.SysConfig) void {
    for (0..16) |i| {
        const entry = cfg.dskast[i];
        if (entry.flag == 0xFF) {
            drive_table[i] = .unassigned;
        } else if ((entry.flag & 0x80) != 0) {
            drive_table[i] = .{ .remote = .{
                .unit = entry.flag & 0x7F,
                .did = entry.target,
            } };
        } else {
            drive_table[i] = .{ .local = entry.flag & 0x7F };
        }
    }
    tdfsd_fs.resetCache();
}

pub fn init() void {
    initFromConfig(sysgen_par.readConfig());
}

pub fn getDriveKind(drv_idx: u8) DriveKind {
    if (drv_idx >= 16) return .unassigned;
    return drive_table[drv_idx];
}

pub fn loggedDriveMask() u16 {
    var mask: u16 = 0;
    for (0..16) |i| {
        if (drive_table[i] != .unassigned) {
            mask |= @as(u16, 1) << @intCast(i);
        }
    }
    return mask;
}

pub fn roDriveMask() Error!u16 {
    var mask: u16 = ro_vector;
    for (0..16) |i| {
        if (drive_table[i] == .remote) {
            const regs = tdfsd_fs.driveStatus(@intCast(i)) catch |err| {
                if (err == error.ServerAbort) return err;
                continue;
            };
            if (regs.al == 0 and regs.bh != 0) {
                mask |= @as(u16, 1) << @intCast(i);
            }
        }
    }
    return mask;
}

pub fn resolveDriveIndex(drv_idx: u8) Error!u8 {
    if (drv_idx >= 16) return error.InvalidDrive;
    return switch (drive_table[drv_idx]) {
        .unassigned => error.InvalidDrive,
        .local => error.LocalDriveNotImplemented,
        .remote => drv_idx,
    };
}

pub fn resolveFcbDrive(fcb_drive_byte: u8, current_drive: u8) Error!u8 {
    const raw = fcb_drive_byte & 0x7F;
    const drv_idx: u8 = if (raw == 0 or raw == '?')
        (current_drive & 0x0F)
    else if (raw <= 16)
        raw - 1
    else
        return error.InvalidDrive;
    return resolveDriveIndex(drv_idx);
}

fn checkPathDrive(path: []const u8, current_drive: u8) Error!struct { drv: u8, rel_path: []const u8 } {
    if (path.len >= 2 and path[1] == ':') {
        const c = std.ascii.toUpper(path[0]);
        if (c < 'A' or c > 'P') return error.InvalidDrive;
        const drv = try resolveDriveIndex(c - 'A');
        return .{ .drv = drv, .rel_path = path[2..] };
    }
    const drv = try resolveDriveIndex(current_drive & 0x0F);
    return .{ .drv = drv, .rel_path = path };
}

/// Dispatches FCB file operations (`C-15..23`, `C-30`, `C-33..36`, `C-40`, `C-42`, `C-43`).
pub fn fcbOp(
    fn_num: u8,
    current_drive: u8,
    regs: *netreq.Regs,
    fcb: *[36]u8,
    dma_in: ?*const [128]u8,
    dma_out: ?*[128]u8,
) Error!void {
    const drv = try resolveFcbDrive(fcb[0], current_drive);
    if (isDriveRo(drv)) {
        switch (fn_num) {
            19, 22, 23, 30 => {
                regs.al = 0xFF;
                return;
            },
            21, 34, 40 => {
                regs.al = 0x02;
                return;
            },
            else => {},
        }
    }
    try tdfsd_fs.fcbCall(fn_num, regs, fcb, dma_in, dma_out);
}

pub fn openLen(current_drive: u8, fcb: *[36]u8) Error!u8 {
    _ = try resolveFcbDrive(fcb[0], current_drive);
    return try tdfsd_fs.openLen(fcb);
}

pub fn makeLen(current_drive: u8, fcb: *[36]u8) Error!u8 {
    const drv = try resolveFcbDrive(fcb[0], current_drive);
    if (isDriveRo(drv)) return 0xFF;
    return try tdfsd_fs.makeLen(fcb);
}

pub fn setLen(current_drive: u8, fcb: *[36]u8) Error!u8 {
    const drv = try resolveFcbDrive(fcb[0], current_drive);
    if (isDriveRo(drv)) return 0xFF;
    return try tdfsd_fs.setLen(fcb);
}

pub fn getLen(current_drive: u8, fcb: *[36]u8) Error!u8 {
    _ = try resolveFcbDrive(fcb[0], current_drive);
    return try tdfsd_fs.getLen(fcb);
}

pub fn allocInfo(drv_idx: u8) Error!AllocInfo {
    const drv = try resolveDriveIndex(drv_idx);
    return try tdfsd_fs.allocInfo(drv);
}

pub fn chdir(current_drive: u8, path: []const u8) Error!u8 {
    const resolved = try checkPathDrive(path, current_drive);
    return try tdfsd_fs.fatdirPathOp(resolved.drv, 0, resolved.rel_path);
}

pub fn getcwdInfo(drv_one_based: u8, current_drive: u8, out_drv_one_based: *u8, out_path: *[124]u8) Error!GetcwdInfo {
    const drv_idx: u8 = if (drv_one_based == 0)
        (current_drive & 0x0F)
    else if (drv_one_based <= 16)
        drv_one_based - 1
    else
        return error.InvalidDrive;

    const drv = try resolveDriveIndex(drv_idx);
    out_drv_one_based.* = drv + 1;
    return try tdfsd_fs.fatdirGetcwdInfo(drv, out_path);
}

pub fn getcwd(drv_one_based: u8, current_drive: u8, out_drv_one_based: *u8, out_path: *[124]u8) Error!u8 {
    return (try getcwdInfo(drv_one_based, current_drive, out_drv_one_based, out_path)).al;
}

pub fn fatdirFind(drv_idx: u8, rec: *[128]u8) Error!u8 {
    const drv = try resolveDriveIndex(drv_idx);
    return try tdfsd_fs.fatdirFind(drv, rec);
}

pub fn mkdir(current_drive: u8, path: []const u8) Error!u8 {
    const resolved = try checkPathDrive(path, current_drive);
    if (isDriveRo(resolved.drv)) return 0xFF;
    return try tdfsd_fs.fatdirPathOp(resolved.drv, 3, resolved.rel_path);
}

pub fn rmdir(current_drive: u8, path: []const u8) Error!u8 {
    const resolved = try checkPathDrive(path, current_drive);
    if (isDriveRo(resolved.drv)) return 0xFF;
    return try tdfsd_fs.fatdirPathOp(resolved.drv, 4, resolved.rel_path);
}

// --- Host unit tests ---

test "vfs drive table population from DSKAST" {
    var cfg = sysgen_par.SysConfig.defaultConfig();
    cfg.dskast[0] = .{ .flag = 0x80, .target = 0x0101 }; // A: remote
    cfg.dskast[1] = .{ .flag = 0x00, .target = 0x0000 }; // B: local
    cfg.dskast[2] = sysgen_par.DevAstEntry.invalid; // C: unassigned

    initFromConfig(cfg);

    try std.testing.expectEqual(@as(u16, 0b0011), loggedDriveMask());
    try std.testing.expectEqual(@as(u8, 0), try resolveDriveIndex(0));
    try std.testing.expectError(error.LocalDriveNotImplemented, resolveDriveIndex(1));
    try std.testing.expectError(error.InvalidDrive, resolveDriveIndex(2));
    try std.testing.expectEqual(@as(i32, -95), vfsNotSupported());

    const long_path: [128]u8 = @splat('A');
    try std.testing.expectError(error.PathTooLong, tdfsd_fs.fatdirPathOp(0, 0, &long_path));

    resetRoVector();
    try std.testing.expectEqual(@as(u16, 0), getRoVector());
    try setDriveRo(0);
    try std.testing.expect(isDriveRo(0));
    try std.testing.expectEqual(@as(u16, 1), getRoVector());
    try std.testing.expectError(error.InvalidDrive, setDriveRo(2));
    clearRoMask(1);
    try std.testing.expect(!isDriveRo(0));
}
