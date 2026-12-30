//! Virtual File System (VFS) seam between `osntry` and drive backends.
//!
//! Maintains the 16-slot drive table (`A:`..`P:`) populated from `DSKAST` in
//! `sysgen_par.readConfig()`:
//! - bit 7 set (`0x80..0x8F`) -> remote `tdfsd_fs`
//! - bit 7 clear (`0x00..0x7F`) -> local `fat_fs` (when `VFS_FAT32` is enabled
//!   in `.GEN`, else `error.LocalDriveNotImplemented` with zero footprint)
//! - `0xFF` -> unassigned (`error.InvalidDrive`)
//!
//! Phase 2 `VFS_*` syscalls (`256..261`) on `tdfsd` and Phase 2 Step 1 read-only
//! FAT drives return `-ENOTSUP` (`-95`) and never shorten filenames silently.

const std = @import("std");
const builtin = @import("builtin");
const sysgen_par = @import("sysgen_par.zig");
const netreq = @import("netreq.zig");
const tdfsd_fs = @import("fs/tdfsd_fs.zig");

pub const has_vfs_fat32: bool = if (builtin.is_test)
    true
else
    @import("build_options").has_vfs_fat32;

pub const fat_fs = if (has_vfs_fat32) @import("fs/fat_fs.zig") else struct {};
comptime {
    if (builtin.is_test) {
        _ = tdfsd_fs;
    }
}

pub const ENOTSUP: i32 = -95;

pub const DriveKind = union(enum) {
    unassigned,
    local: struct {
        unit: u8,
        partition: u16,
    },
    remote: struct {
        unit: u8,
        did: u16,
    },
};

pub const LocalError = if (has_vfs_fat32) fat_fs.Error else error{};

pub const Error = error{
    InvalidDrive,
    LocalDriveNotImplemented,
    NotSupported,
    InvalidArgument,
} || tdfsd_fs.Error || LocalError;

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

/// Returns `-ENOTSUP` (`-95`) for Phase 2 `VFS_*` (`256..261`) until Step 4 LFN.
pub fn vfsNotSupported() i32 {
    return ENOTSUP;
}

pub fn closeProgramHandles() void {
    if (comptime has_vfs_fat32) {
        fat_fs.closeProgramOpenFiles();
    }
}

pub fn setKernelOpenMode(enabled: bool) void {
    if (comptime has_vfs_fat32) {
        fat_fs.setKernelOpenMode(enabled);
    }
}

pub fn initFromConfig(cfg: sysgen_par.SysConfig) void {
    if (comptime has_vfs_fat32) {
        fat_fs.reset();
    }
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
            const unit = entry.flag & 0x7F;
            drive_table[i] = .{ .local = .{
                .unit = unit,
                .partition = entry.target,
            } };
            if (comptime has_vfs_fat32) {
                fat_fs.configureDrive(@intCast(i), unit, entry.target);
            }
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

pub fn isLocalDrive(drv_idx: u8) bool {
    return drv_idx < 16 and drive_table[drv_idx] == .local;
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
        switch (drive_table[i]) {
            .remote => {
                const regs = tdfsd_fs.driveStatus(@intCast(i)) catch |err| {
                    if (err == error.ServerAbort) return err;
                    continue;
                };
                if (regs.al == 0 and regs.bh != 0) {
                    mask |= @as(u16, 1) << @intCast(i);
                }
            },
            .local => {
                if (comptime has_vfs_fat32) {
                    const regs = fat_fs.driveStatus(@intCast(i));
                    if (regs.al == 0 and regs.bh != 0) {
                        mask |= @as(u16, 1) << @intCast(i);
                    }
                }
            },
            .unassigned => {},
        }
    }
    return mask;
}

pub fn resolveDriveIndex(drv_idx: u8) Error!u8 {
    if (drv_idx >= 16) return error.InvalidDrive;
    return switch (drive_table[drv_idx]) {
        .unassigned => error.InvalidDrive,
        .local => if (comptime has_vfs_fat32) drv_idx else error.LocalDriveNotImplemented,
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
    current_user: u8,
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
    if (drive_table[drv] == .local) {
        if (comptime has_vfs_fat32) {
            try fat_fs.fcbCall(drv, current_user, fn_num, regs, fcb, dma_in, dma_out);
            return;
        }
        return error.LocalDriveNotImplemented;
    }
    try tdfsd_fs.fcbCall(fn_num, regs, fcb, dma_in, dma_out);
}

pub fn openLen(current_drive: u8, current_user: u8, fcb: *[36]u8) Error!u8 {
    const drv = try resolveFcbDrive(fcb[0], current_drive);
    if (drive_table[drv] == .local) {
        if (comptime has_vfs_fat32) {
            return try fat_fs.openLen(drv, current_user, fcb);
        }
        return error.LocalDriveNotImplemented;
    }
    return try tdfsd_fs.openLen(fcb);
}

pub fn makeLen(current_drive: u8, fcb: *[36]u8) Error!u8 {
    const drv = try resolveFcbDrive(fcb[0], current_drive);
    if (isDriveRo(drv)) return 0xFF;
    if (drive_table[drv] == .local) {
        if (comptime has_vfs_fat32) return 0xFF; // Step 1 read-only
        return error.LocalDriveNotImplemented;
    }
    return try tdfsd_fs.makeLen(fcb);
}

pub fn setLen(current_drive: u8, fcb: *[36]u8) Error!u8 {
    const drv = try resolveFcbDrive(fcb[0], current_drive);
    if (isDriveRo(drv)) return 0xFF;
    if (drive_table[drv] == .local) {
        if (comptime has_vfs_fat32) return 0xFF; // Step 1 read-only
        return error.LocalDriveNotImplemented;
    }
    return try tdfsd_fs.setLen(fcb);
}

pub fn getLen(current_drive: u8, fcb: *[36]u8) Error!u8 {
    const drv = try resolveFcbDrive(fcb[0], current_drive);
    if (drive_table[drv] == .local) {
        if (comptime has_vfs_fat32) {
            return try fat_fs.getLen(drv, fcb);
        }
        return error.LocalDriveNotImplemented;
    }
    return try tdfsd_fs.getLen(fcb);
}

pub fn allocInfo(drv_idx: u8) Error!AllocInfo {
    const drv = try resolveDriveIndex(drv_idx);
    if (drive_table[drv] == .local) {
        if (comptime has_vfs_fat32) {
            return try fat_fs.allocInfo(drv);
        }
        return error.LocalDriveNotImplemented;
    }
    return try tdfsd_fs.allocInfo(drv);
}

pub fn chdir(current_drive: u8, path: []const u8) Error!u8 {
    const resolved = try checkPathDrive(path, current_drive);
    if (drive_table[resolved.drv] == .local) {
        if (comptime has_vfs_fat32) {
            return try fat_fs.chdir(resolved.drv, resolved.rel_path);
        }
        return error.LocalDriveNotImplemented;
    }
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
    if (drive_table[drv] == .local) {
        if (comptime has_vfs_fat32) {
            return try fat_fs.getcwdInfo(drv, out_path);
        }
        return error.LocalDriveNotImplemented;
    }
    return try tdfsd_fs.fatdirGetcwdInfo(drv, out_path);
}

pub fn getcwd(drv_one_based: u8, current_drive: u8, out_drv_one_based: *u8, out_path: *[124]u8) Error!u8 {
    return (try getcwdInfo(drv_one_based, current_drive, out_drv_one_based, out_path)).al;
}

pub fn fatdirFind(drv_idx: u8, rec: *[128]u8) Error!u8 {
    const drv = try resolveDriveIndex(drv_idx);
    if (drive_table[drv] == .local) {
        if (comptime has_vfs_fat32) {
            return try fat_fs.fatdirFind(drv, rec);
        }
        return error.LocalDriveNotImplemented;
    }
    return try tdfsd_fs.fatdirFind(drv, rec);
}

pub fn mkdir(current_drive: u8, path: []const u8) Error!u8 {
    const resolved = try checkPathDrive(path, current_drive);
    if (isDriveRo(resolved.drv)) return 0xFF;
    if (drive_table[resolved.drv] == .local) {
        if (comptime has_vfs_fat32) return 5; // Step 1 read-only
        return error.LocalDriveNotImplemented;
    }
    return try tdfsd_fs.fatdirPathOp(resolved.drv, 3, resolved.rel_path);
}

pub fn rmdir(current_drive: u8, path: []const u8) Error!u8 {
    const resolved = try checkPathDrive(path, current_drive);
    if (isDriveRo(resolved.drv)) return 0xFF;
    if (drive_table[resolved.drv] == .local) {
        if (comptime has_vfs_fat32) return 5; // Step 1 read-only
        return error.LocalDriveNotImplemented;
    }
    return try tdfsd_fs.fatdirPathOp(resolved.drv, 4, resolved.rel_path);
}

/// Handles `T-41` (`TDOS_USER_FUNC`) routed to a local drive (`route_ch = 0x10 | drv`).
/// Exposes `"FATDIR  "` at base function `1` (`BL=1..8` -> `FATDIR` subfunctions `0..7`).
pub fn localUserFunc(
    drv_idx: u8,
    func_bl: u8,
    dx: u16,
    buf: ?*[128]u8,
) Error!netreq.Regs {
    const drv = try resolveDriveIndex(drv_idx);
    if (drive_table[drv] != .local) return error.InvalidDrive;
    if (comptime !has_vfs_fat32) return error.LocalDriveNotImplemented;

    var regs: netreq.Regs = .{
        .al = 0xFF,
        .dl = drv,
        .dh = 0,
    };

    if (func_bl == 0) {
        if (buf) |b| {
            if (std.mem.eql(u8, b[0..8], "FATDIR  ")) {
                // Only advertise FATDIR if the local drive mounts as FAT.
                const st = fat_fs.driveStatus(drv);
                if (st.al == 0) {
                    regs.al = 1; // base function = 1
                    return regs;
                }
            }
        }
        regs.al = 0;
        return regs;
    }

    const sub = func_bl - 1;
    const dh: u8 = @truncate(dx >> 8);
    switch (sub) {
        0 => { // CHDIR
            const b = buf orelse return regs;
            const end = std.mem.indexOfScalar(u8, b, 0) orelse b.len;
            regs.al = fat_fs.chdir(drv, b[0..end]) catch |err| {
                if (err == error.ServerAbort) return err;
                return regs;
            };
        },
        1 => { // GETCWD
            const b = buf orelse return regs;
            var path_buf: [124]u8 = @splat(0);
            const info = fat_fs.getcwdInfo(drv, &path_buf) catch |err| {
                if (err == error.ServerAbort) return err;
                regs.al = 0xFF;
                return regs;
            };
            regs.al = info.al;
            if (info.al == 0) {
                @memset(b, 0);
                @memcpy(b[0..124], &path_buf);
                if (info.is_fat) regs.dh = 0xFA;
            }
        },
        2 => { // TEST / SPACE
            regs.al = fat_fs.fatdirTest(drv, dh, buf) catch |err| {
                if (err == error.ServerAbort) return err;
                return regs;
            };
        },
        3 => { // MKDIR (read-only in Step 1)
            regs.al = fat_fs.fatdirMkdir(drv, "");
        },
        4 => { // RMDIR (read-only in Step 1)
            regs.al = fat_fs.fatdirRmdir(drv, "");
        },
        5 => { // DOFIND
            const b = buf orelse return regs;
            regs.al = fat_fs.fatdirFind(drv, b) catch |err| {
                if (err == error.ServerAbort) return err;
                return regs;
            };
        },
        6 => { // DOATTR
            const b = buf orelse return regs;
            regs.al = fat_fs.fatdirAttr(drv, dh, b) catch |err| {
                if (err == error.ServerAbort) return err;
                return regs;
            };
        },
        7 => { // RENAME (read-only in Step 1)
            regs.al = fat_fs.fatdirRename(drv, "", "");
        },
        else => {
            regs.al = 0xFF;
        },
    }
    return regs;
}

comptime {
    if (builtin.is_test and has_vfs_fat32) {
        _ = fat_fs;
    }
}

// --- Host unit tests ---

test "vfs drive table population from DSKAST" {
    var cfg = sysgen_par.SysConfig.defaultConfig();
    cfg.dskast[0] = .{ .flag = 0x80, .target = 0x0101 }; // A: remote
    cfg.dskast[1] = .{ .flag = 0x00, .target = 0x0000 }; // B: local vd0
    cfg.dskast[2] = sysgen_par.DevAstEntry.invalid; // C: unassigned

    initFromConfig(cfg);

    try std.testing.expectEqual(@as(u16, 0b0011), loggedDriveMask());
    try std.testing.expectEqual(@as(u8, 0), try resolveDriveIndex(0));
    try std.testing.expectEqual(@as(u8, 1), try resolveDriveIndex(1));
    try std.testing.expect(isLocalDrive(1));
    try std.testing.expect(!isLocalDrive(0));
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
