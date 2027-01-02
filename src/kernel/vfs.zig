//! Virtual File System (VFS) seam between `osntry` and drive backends.
//!
//! Maintains the 16-slot drive table (`A:`..`P:`) populated from `DSKAST` in
//! `sysgen_par.readConfig()`:
//! - bit 7 set (`0x80..0x8F`) -> remote `tdfsd_fs`
//! - bit 7 clear (`0x00..0x7F`) -> local `fat_fs` (when `VFS_FAT32` is enabled
//!   in `.GEN`, else `error.LocalDriveNotImplemented` with zero footprint)
//! - `0xFF` -> unassigned (`error.InvalidDrive`)
//!
//! The calls with paths and handles (functions 256 to 261, `filecall.zig`) work on FAT
//! drives, and on those of a `tdfsd` that has the module `LONGNAME`. On others they give
//! `error.NotSupported`, and never shorten a name.

const std = @import("std");
const builtin = @import("builtin");
const sysgen_par = @import("sysgen_par.zig");
const netreq = @import("netreq.zig");
const tdfsd_fs = @import("fs/tdfsd_fs.zig");
const longname = @import("fs/longname.zig");
pub const paths = @import("fs/paths.zig");

pub const has_disk: bool = if (builtin.is_test)
    true
else
    @import("build_options").has_disk;

pub const has_vfs_fat32: bool = if (builtin.is_test)
    true
else
    @import("build_options").has_vfs_fat32;

pub const blkdev = if (has_disk) @import("blkdev.zig") else struct {
    pub const Error = error{
        InvalidDevice,
        OutOfBounds,
        InvalidBufferSize,
        ReadOnly,
        IoError,
        NotReady,
        RegistryFull,
        Unsupported,
    };
    pub const DeviceInfo = struct {
        index: usize = 0,
        sector_count: u64 = 0,
        sector_size: u32 = 512,
        read_only: bool = false,
        name: [16]u8 = @splat(0),
        name_len: u8 = 0,
    };
};

pub const fat_fs = if (has_vfs_fat32) @import("fs/fat_fs.zig") else struct {};
const use_fat_mutex = !builtin.is_test and has_vfs_fat32;
const dspchr = if (use_fat_mutex) @import("dspchr.zig") else struct {};
var fat_fs_mutex = if (use_fat_mutex) dspchr.Semaphore.init(1) else struct {}{};

fn lockFatFs() void {
    if (comptime use_fat_mutex) {
        fat_fs_mutex.wait();
    }
    if (comptime has_disk and has_vfs_fat32) {
        for (0..blkdev.deviceCount()) |i| {
            if (blkdev.takeMediaChange(i)) fat_fs.mediaChanged(@intCast(i));
        }
    }
}

fn unlockFatFs() void {
    if (comptime use_fat_mutex) {
        fat_fs_mutex.signal();
    }
}
comptime {
    if (builtin.is_test) {
        _ = tdfsd_fs;
    }
}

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
pub const DosDateTime = paths.DosDateTime;
pub const ClockFn = *const fn () DosDateTime;

pub const LocalDriveGeom = if (has_vfs_fat32) fat_fs.LocalDriveGeom else struct {
    dev_idx: u8 = 0,
    part_sel: u16 = 0,
    is_mounted: bool = false,
    hw_ro: bool = false,
    busy: bool = false,
    fat_type: u8 = 0,
    sec_per_clus: u8 = 0,
    part_lba: u64 = 0,
    part_sectors: u64 = 0,
};

pub const RawDiskErr = error{
    Busy,
    ReadOnly,
    InvalidDevice,
    IoError,
    OutOfBounds,
    NotReady,
    Unsupported,
};

pub const SessionFsState = if (has_vfs_fat32) fat_fs.SessionFsState else struct {
    session_id: u16 = 0,
    pub fn reset(_: *@This()) void {}
};
pub const SessionFsProvider = *const fn () ?*SessionFsState;
pub const SessionFsVisitor = *const fn (ctx: *anyopaque, state: *SessionFsState) bool;
pub const SessionFsIter = *const fn (ctx: *anyopaque, visit: SessionFsVisitor) void;

pub fn setSessionFsProvider(p: ?SessionFsProvider) void {
    if (comptime has_vfs_fat32) {
        fat_fs.setSessionFsProvider(p);
    }
}

pub fn setSessionFsIter(it: ?SessionFsIter) void {
    if (comptime has_vfs_fat32) {
        fat_fs.setSessionFsIter(it);
    }
}

pub fn closeSessionHandles(session_id: u16) void {
    if (comptime has_vfs_fat32) {
        lockFatFs();
        defer unlockFatFs();
        fat_fs.closeSessionOpenFiles(session_id);
    }
}

pub fn unlockSessionDrives(session_id: u16) void {
    if (comptime has_vfs_fat32) {
        lockFatFs();
        defer unlockFatFs();
        fat_fs.unlockSessionDrives(session_id);
    }
}

pub fn unlockCurrentSessionDrives() void {
    if (comptime has_vfs_fat32) {
        lockFatFs();
        defer unlockFatFs();
        fat_fs.unlockSessionDrives(fat_fs.currentSessionId());
    }
    if (comptime has_disk) rawMedia().* = @splat(null);
}

pub fn setClockFn(f: ?ClockFn) void {
    if (comptime has_vfs_fat32) {
        fat_fs.setClockFn(f);
    }
}

pub fn setUptimeFn(f: ?*const fn () u64) void {
    if (comptime has_vfs_fat32) {
        fat_fs.setUptimeFn(f);
    }
}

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

// --- Files by path and handle (`filecall.zig`) ---

pub const has_handles = has_vfs_fat32 or netreq.has_network;
pub const PathError = Error || paths.PathError;

/// Who asks: the user number, or the user area that the path names, and the compatibility flags.
pub const Asker = longname.Asker;

/// Where a path is. Drives of a server that can't do this give `error.NotSupported` there.
const Place = struct { drv: u8, rel_path: []const u8, remote: bool };

fn isRemote(drv: u8) bool {
    return driveOf(drv) == .remote;
}

fn placeOf(path: []const u8) Error!Place {
    const p = try checkPathDrive(path, (try netreq.currentSession()).current_drive);
    return switch (driveOf(p.drv)) {
        .local => .{ .drv = p.drv, .rel_path = p.rel_path, .remote = false },
        .remote => .{ .drv = p.drv, .rel_path = if (p.rel_path.len == 0) "." else p.rel_path, .remote = true },
        .unassigned => error.InvalidDrive,
    };
}

/// Whether the drive of a path can have user areas.
pub fn hasUserAreas(path: []const u8) Error!bool {
    return (try placeOf(path)).remote;
}

/// A path of something that is going to change.
fn pathToChange(path: []const u8) PathError!Place {
    const p = try placeOf(path);
    return if (isDriveRo(p.drv)) error.ReadOnlyDisk else p;
}

/// The session can have taken the drive offline since it opened the file.
fn checkHandleDrive(number: u32) PathError!void {
    if (driveOf(try fat_fs.handleDrive(number)) != .local) return error.InvalidDrive;
}

/// Whether the calls work on this drive, and if it has user areas. Mounts a FAT drive.
pub fn testHandles(drv_idx: u8) Error!struct { user_areas: bool } {
    const drv = try resolveDriveIndex(drv_idx);
    if (isRemote(drv)) {
        try longname.testDrive(drv);
        return .{ .user_areas = true };
    }
    if (comptime !has_vfs_fat32) return error.NotSupported;
    lockFatFs();
    defer unlockFatFs();
    _ = try fat_fs.fatdirTest(drv, 0, null);
    return .{ .user_areas = false };
}

pub fn openPath(asker: Asker, path: []const u8, sharing: u8, options: paths.OpenOptions) PathError!u31 {
    const p = try placeOf(path);
    if (isDriveRo(p.drv) and (options.create or sharing & SHARING_WRITE != 0)) return error.ReadOnlyDisk;
    if (p.remote) return longname.openPath(p.drv, asker, p.rel_path, sharing, options);
    if (comptime !has_vfs_fat32) return error.NotSupported;
    lockFatFs();
    defer unlockFatFs();
    return fat_fs.openPath(p.drv, asker.user, asker.compat, p.rel_path, sharing, options);
}

/// In a sharing vector: the program wants to write.
const SHARING_WRITE = 0x04;

pub fn deletePath(asker: Asker, path: []const u8) PathError!void {
    const p = try pathToChange(path);
    if (p.remote) return longname.deletePath(p.drv, asker.user, p.rel_path);
    if (comptime !has_vfs_fat32) return error.NotSupported;
    lockFatFs();
    defer unlockFatFs();
    return fat_fs.deletePath(p.drv, asker.user, p.rel_path);
}

/// Both users need the right to change names, but on FAT drives there is only user 0.
pub fn renamePath(asker: Asker, old: []const u8, new_asker: Asker, new: []const u8) (PathError || error{OtherDrive})!void {
    const from = try pathToChange(old);
    const to = try pathToChange(new);
    if (from.drv != to.drv) return error.OtherDrive;
    if (from.remote) return longname.renamePath(from.drv, asker.user, from.rel_path, new_asker.user, to.rel_path);
    if (comptime !has_vfs_fat32) return error.NotSupported;
    lockFatFs();
    defer unlockFatFs();
    return fat_fs.renamePath(from.drv, asker.user, from.rel_path, to.rel_path);
}

pub fn makeDirectoryPath(asker: Asker, path: []const u8) PathError!void {
    const p = try pathToChange(path);
    if (p.remote) return longname.makeDirectory(p.drv, asker.user, p.rel_path);
    if (comptime !has_vfs_fat32) return error.NotSupported;
    lockFatFs();
    defer unlockFatFs();
    return fat_fs.makeDirectory(p.drv, asker.user, p.rel_path);
}

pub fn deleteDirectoryPath(asker: Asker, path: []const u8) PathError!void {
    const p = try pathToChange(path);
    if (p.remote) return longname.deleteDirectory(p.drv, asker.user, p.rel_path);
    if (comptime !has_vfs_fat32) return error.NotSupported;
    lockFatFs();
    defer unlockFatFs();
    return fat_fs.deleteDirectory(p.drv, asker.user, p.rel_path);
}

pub fn changePath(asker: Asker, path: []const u8, change: paths.Change) PathError!void {
    const p = try pathToChange(path);
    if (p.remote) return longname.changePath(p.drv, asker.user, p.rel_path, change);
    if ((change.attr orelse 0) & (paths.FIFO | paths.PC_DIRECTORY) != 0) return error.InvalidArgument;
    if (comptime !has_vfs_fat32) return error.NotSupported;
    lockFatFs();
    defer unlockFatFs();
    return fat_fs.changePath(p.drv, asker.user, p.rel_path, change);
}

pub fn changeDirectoryPath(path: []const u8) PathError!void {
    const p = try placeOf(path);
    if (p.remote) return longname.changeDirectory(p.drv, p.rel_path);
    if (comptime !has_vfs_fat32) return error.NotSupported;
    lockFatFs();
    defer unlockFatFs();
    return fat_fs.changeDirectory(p.drv, p.rel_path);
}

/// Without the drive.
pub fn currentDirectoryPath(drv_idx: u8, out: []u8) PathError![]const u8 {
    const drv = try resolveDriveIndex(drv_idx);
    if (isRemote(drv)) return longname.currentDirectory(drv, out);
    if (comptime !has_vfs_fat32) return error.NotSupported;
    lockFatFs();
    defer unlockFatFs();
    return fat_fs.currentDirectory(drv, out);
}

pub fn stat(asker: Asker, path: []const u8, buf: paths.NameBuffer) PathError!paths.PathEntry {
    const p = try placeOf(path);
    if (p.remote) return longname.stat(p.drv, asker, p.rel_path, buf);
    if (comptime !has_vfs_fat32) return error.NotSupported;
    lockFatFs();
    defer unlockFatFs();
    return fat_fs.stat(p.drv, asker.user, asker.compat, p.rel_path, buf);
}

/// 0: the end of the file.
pub fn readHandle(number: u32, out: []u8) PathError!usize {
    if (longname.isRemote(number)) return longname.readHandle(number, out);
    if (comptime !has_vfs_fat32) return error.NotSupported;
    lockFatFs();
    defer unlockFatFs();
    try checkHandleDrive(number);
    return fat_fs.readHandle(number, out);
}

fn checkHandleToWrite(number: u32) PathError!void {
    try checkHandleDrive(number);
    if (isDriveRo(try fat_fs.handleDrive(number))) return error.ReadOnlyDisk;
}

/// 0: a gap before the position is being filled, and the caller goes on.
pub fn writeHandle(number: u32, data: []const u8) PathError!usize {
    if (longname.isRemote(number)) {
        if (isDriveRo(try longname.handleDrive(number))) return error.ReadOnlyDisk;
        return longname.writeHandle(number, data);
    }
    if (comptime !has_vfs_fat32) return error.NotSupported;
    lockFatFs();
    defer unlockFatFs();
    try checkHandleToWrite(number);
    return fat_fs.writeHandle(number, data);
}

/// False: the file isn't long enough yet, and the caller goes on.
pub fn setHandleLength(number: u32, length: u64) PathError!bool {
    if (longname.isRemote(number)) {
        if (isDriveRo(try longname.handleDrive(number))) return error.ReadOnlyDisk;
        try longname.setHandleLength(number, length);
        return true;
    }
    if (comptime !has_vfs_fat32) return error.NotSupported;
    lockFatFs();
    defer unlockFatFs();
    try checkHandleToWrite(number);
    return fat_fs.setHandleLength(number, length);
}

pub fn flushHandle(number: u32) PathError!void {
    if (longname.isRemote(number)) return longname.flushHandle(number);
    if (comptime !has_vfs_fat32) return error.NotSupported;
    lockFatFs();
    defer unlockFatFs();
    return fat_fs.flushHandle(number);
}

pub fn seekHandle(number: u32, offset: i64, from: paths.SeekFrom) PathError!?u63 {
    if (longname.isRemote(number)) return longname.seekHandle(number, offset, from);
    if (comptime !has_vfs_fat32) return error.NotSupported;
    lockFatFs();
    defer unlockFatFs();
    return fat_fs.seekHandle(number, offset, from);
}

pub fn statHandle(number: u32, buf: paths.NameBuffer) PathError!paths.PathEntry {
    if (longname.isRemote(number)) return longname.statHandle(number, buf);
    if (comptime !has_vfs_fat32) return error.NotSupported;
    lockFatFs();
    defer unlockFatFs();
    try checkHandleDrive(number);
    return fat_fs.statHandle(number, buf);
}

pub fn readDirectory(number: u32, buf: paths.NameBuffer) PathError!?paths.PathEntry {
    if (longname.isRemote(number)) return longname.readDirectory(number, buf);
    if (comptime !has_vfs_fat32) return error.NotSupported;
    lockFatFs();
    defer unlockFatFs();
    try checkHandleDrive(number);
    return fat_fs.readDirectory(number, buf);
}

pub fn closeHandle(number: u32) PathError!void {
    if (longname.isRemote(number)) return longname.closeHandle(number);
    if (comptime !has_vfs_fat32) return error.NotSupported;
    lockFatFs();
    defer unlockFatFs();
    return fat_fs.closeHandle(number);
}

pub fn closeProgramHandles() void {
    if (comptime has_vfs_fat32) {
        lockFatFs();
        defer unlockFatFs();
        fat_fs.closeProgramOpenFiles();
    }
}

pub fn flushAll() void {
    if (comptime has_vfs_fat32) {
        lockFatFs();
        defer unlockFatFs();
        fat_fs.flushAll();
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
    // At the start no session has a copy yet; in a test there may be one.
    if (builtin.is_test) if (netreq.currentSession()) |session| {
        session.drives = cfg.dskast;
    } else |_| {};
    tdfsd_fs.resetCache();
}

/// A changed drive table of the machine (`drvtbl`), where the local drives stay as they are.
pub fn assignDrives(table: [16]sysgen_par.DevAstEntry) void {
    for (table, 0..) |entry, i| {
        drive_table[i] = switch (entry.flag) {
            0xFF => .unassigned,
            0x80...0xFE => .{ .remote = .{ .unit = entry.flag & 0x7F, .did = entry.target } },
            else => .{ .local = .{ .unit = entry.flag, .partition = entry.target } },
        };
    }
}

pub fn init() void {
    initFromConfig(sysgen_par.readConfig());
}

/// A drive as the current session sees it. The disks (buffers, raw access) go by `drive_table`.
/// A session can only take a local drive offline, so for the rest that is the machine's.
fn driveOf(drv_idx: usize) DriveKind {
    const session = netreq.currentSession() catch return drive_table[drv_idx];
    const entry = session.drives[drv_idx];
    return switch (entry.flag) {
        0xFF => .unassigned,
        0x80...0xFE => .{ .remote = .{ .unit = entry.flag & 0x7F, .did = entry.target } },
        else => drive_table[drv_idx],
    };
}

pub fn getDriveKind(drv_idx: u8) DriveKind {
    if (drv_idx >= 16) return .unassigned;
    return driveOf(drv_idx);
}

pub fn isLocalDrive(drv_idx: u8) bool {
    return drv_idx < 16 and driveOf(drv_idx) == .local;
}

/// Gives the current session other drives. A drive that goes elsewhere is left in the root
/// directory: the server keeps the directory, also for the next user of that drive.
pub fn setSessionDrives(session: *netreq.Session, drives: [16]sysgen_par.DevAstEntry) void {
    for (session.drives, drives, 0..) |old, new, i| {
        const drv: u8 = @intCast(i);
        if (old.flag & 0x80 == 0 or std.meta.eql(old, new) or !tdfsd_fs.hasOwnDirectory(drv)) continue;
        _ = tdfsd_fs.fatdirPathOp(drv, 0, "/") catch {};
    }
    session.drives = drives;
}

/// Takes this session back to the root directory of all drives. An older tdfsd has
/// one directory for all sessions of this machine: that one stays, others may be
/// working there.
pub fn resetDirectories() void {
    for (0..16) |i| {
        const drv: u8 = @intCast(i);
        if (isLocalDrive(drv)) {
            if (comptime has_vfs_fat32) fat_fs.resetDirectory(drv);
        } else if (tdfsd_fs.hasOwnDirectory(drv)) {
            _ = tdfsd_fs.fatdirPathOp(drv, 0, "/") catch {};
        }
    }
}

pub fn loggedDriveMask() u16 {
    var mask: u16 = 0;
    for (0..16) |i| {
        if (driveOf(i) != .unassigned) {
            mask |= @as(u16, 1) << @intCast(i);
        }
    }
    return mask;
}

/// `T-21` without a change: `bl` = ready, `bh` = write-protected.
pub fn driveStatus(drv_idx: u8) Error!netreq.Regs {
    const drv = try resolveDriveIndex(drv_idx);
    var regs = if (driveOf(drv) != .local) try tdfsd_fs.driveStatus(drv) else blk: {
        if (comptime !has_vfs_fat32) return error.LocalDriveNotImplemented;
        lockFatFs();
        defer unlockFatFs();
        break :blk fat_fs.driveStatus(drv);
    };
    if (isDriveRo(drv)) regs.bh = 0xFF;
    return regs;
}

pub fn roDriveMask() Error!u16 {
    var mask: u16 = ro_vector;
    for (0..16) |i| {
        switch (driveOf(i)) {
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
                    lockFatFs();
                    defer unlockFatFs();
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
    return switch (driveOf(drv_idx)) {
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
    compat: u8,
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
    if (driveOf(drv) == .local) {
        if (comptime has_vfs_fat32) {
            lockFatFs();
            defer unlockFatFs();
            try fat_fs.fcbCall(drv, current_user, compat, fn_num, regs, fcb, dma_in, dma_out);
            return;
        }
        return error.LocalDriveNotImplemented;
    }
    try tdfsd_fs.fcbCall(fn_num, regs, fcb, dma_in, dma_out);
}

pub fn openLen(current_drive: u8, current_user: u8, compat: u8, fcb: *[36]u8) Error!u8 {
    const drv = try resolveFcbDrive(fcb[0], current_drive);
    if (driveOf(drv) == .local) {
        if (comptime has_vfs_fat32) {
            lockFatFs();
            defer unlockFatFs();
            return try fat_fs.openLen(drv, current_user, compat, fcb);
        }
        return error.LocalDriveNotImplemented;
    }
    return try tdfsd_fs.openLen(fcb);
}

pub fn makeLen(current_drive: u8, current_user: u8, compat: u8, fcb: *[36]u8) Error!u8 {
    const drv = try resolveFcbDrive(fcb[0], current_drive);
    if (isDriveRo(drv)) return 0xFF;
    if (driveOf(drv) == .local) {
        if (comptime has_vfs_fat32) {
            lockFatFs();
            defer unlockFatFs();
            return try fat_fs.makeLen(drv, current_user, compat, fcb);
        }
        return error.LocalDriveNotImplemented;
    }
    return try tdfsd_fs.makeLen(fcb);
}

pub fn setLen(current_drive: u8, fcb: *[36]u8) Error!u8 {
    const drv = try resolveFcbDrive(fcb[0], current_drive);
    if (isDriveRo(drv)) return 0xFF;
    if (driveOf(drv) == .local) {
        if (comptime has_vfs_fat32) {
            lockFatFs();
            defer unlockFatFs();
            return try fat_fs.setLen(drv, fcb);
        }
        return error.LocalDriveNotImplemented;
    }
    return try tdfsd_fs.setLen(fcb);
}

/// `T-46` and `T-47`: locks or unlocks a range of bytes in an open file.
pub fn lockRange(current_drive: u8, fcb: *[36]u8, start: u32, len: u32, unlock: bool) Error!u8 {
    const drv = try resolveFcbDrive(fcb[0], current_drive);
    if (driveOf(drv) == .local) {
        if (comptime has_vfs_fat32) {
            lockFatFs();
            defer unlockFatFs();
            return fat_fs.lockRange(drv, fcb, start, len, unlock);
        }
        return error.LocalDriveNotImplemented;
    }
    return try tdfsd_fs.lockRange(fcb, start, len, unlock);
}

pub fn getLen(current_drive: u8, fcb: *[36]u8) Error!u8 {
    const drv = try resolveFcbDrive(fcb[0], current_drive);
    if (driveOf(drv) == .local) {
        if (comptime has_vfs_fat32) {
            lockFatFs();
            defer unlockFatFs();
            return try fat_fs.getLen(drv, fcb);
        }
        return error.LocalDriveNotImplemented;
    }
    return try tdfsd_fs.getLen(fcb);
}

pub fn allocInfo(drv_idx: u8) Error!AllocInfo {
    const drv = try resolveDriveIndex(drv_idx);
    if (driveOf(drv) == .local) {
        if (comptime has_vfs_fat32) {
            lockFatFs();
            defer unlockFatFs();
            return try fat_fs.allocInfo(drv);
        }
        return error.LocalDriveNotImplemented;
    }
    return try tdfsd_fs.allocInfo(drv);
}

pub fn lockDrive(drv_idx: u8, lock: bool) Error!u8 {
    const drv = try resolveDriveIndex(drv_idx);
    if (driveOf(drv) == .local) {
        if (comptime has_vfs_fat32) {
            lockFatFs();
            defer unlockFatFs();
            return fat_fs.lockDrive(drv, lock);
        }
        return error.LocalDriveNotImplemented;
    }
    return try tdfsd_fs.lockDrive(drv, lock);
}

/// IPG5 `T-11` (Rebuild Disk Map). Refused on non-CP/M local FAT drives.
pub fn rebuildMap(drv_idx: u8) Error!u8 {
    const drv = try resolveDriveIndex(drv_idx);
    if (driveOf(drv) == .local) return 0xFF;
    if (isDriveRo(drv)) return 0xFF;
    return try tdfsd_fs.rebuildMap(drv);
}

/// IPG5 `T-26` (Flush/Free Buffers).
pub fn flushBuffers(drv_idx: u8, flags: u8) Error!u8 {
    const drv = try resolveDriveIndex(drv_idx);
    if (driveOf(drv) == .local) {
        if (comptime has_vfs_fat32) {
            lockFatFs();
            defer unlockFatFs();
            const rc = fat_fs.flushBuffers(drv, flags);
            if (rc == 0 and (flags & 0x80) != 0) {
                clearRoMask(@as(u16, 1) << @intCast(drv));
            }
            return rc;
        }
        return error.LocalDriveNotImplemented;
    }
    return try tdfsd_fs.flushBuffers(drv, flags);
}

/// IPG5 `T-42` (Reorganize Disk Directory). Refused on non-CP/M local FAT drives.
pub fn reorgDir(drv_idx: u8) Error!u8 {
    const drv = try resolveDriveIndex(drv_idx);
    if (driveOf(drv) == .local) return 0xFF;
    if (isDriveRo(drv)) return 0xFF;
    return try tdfsd_fs.reorgDir(drv);
}

pub fn chdir(current_drive: u8, path: []const u8) Error!u8 {
    const resolved = try checkPathDrive(path, current_drive);
    if (driveOf(resolved.drv) == .local) {
        if (comptime has_vfs_fat32) {
            lockFatFs();
            defer unlockFatFs();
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
    if (driveOf(drv) == .local) {
        if (comptime has_vfs_fat32) {
            lockFatFs();
            defer unlockFatFs();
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
    if (driveOf(drv) == .local) {
        if (comptime has_vfs_fat32) {
            lockFatFs();
            defer unlockFatFs();
            return try fat_fs.fatdirFind(drv, rec);
        }
        return error.LocalDriveNotImplemented;
    }
    return try tdfsd_fs.fatdirFind(drv, rec);
}

pub fn mkdir(current_drive: u8, path: []const u8) Error!u8 {
    const resolved = try checkPathDrive(path, current_drive);
    if (isDriveRo(resolved.drv)) return 5;
    if (driveOf(resolved.drv) == .local) {
        if (comptime has_vfs_fat32) {
            lockFatFs();
            defer unlockFatFs();
            return try fat_fs.fatdirMkdir(resolved.drv, resolved.rel_path);
        }
        return error.LocalDriveNotImplemented;
    }
    return try tdfsd_fs.fatdirPathOp(resolved.drv, 3, resolved.rel_path);
}

pub fn rmdir(current_drive: u8, path: []const u8) Error!u8 {
    const resolved = try checkPathDrive(path, current_drive);
    if (isDriveRo(resolved.drv)) return 5;
    if (driveOf(resolved.drv) == .local) {
        if (comptime has_vfs_fat32) {
            lockFatFs();
            defer unlockFatFs();
            return try fat_fs.fatdirRmdir(resolved.drv, resolved.rel_path);
        }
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
    const loc = switch (driveOf(drv)) {
        .local => |l| l,
        else => return error.InvalidDrive,
    };
    if (comptime !has_vfs_fat32) return error.LocalDriveNotImplemented;
    // Who asks for a path's directory begins here, maybe before USB has found the stick.
    if (comptime has_disk) if (func_bl == 0) blkdev.waitForStart(loc.unit);

    lockFatFs();
    defer unlockFatFs();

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
        3 => { // MKDIR
            if (isDriveRo(drv)) {
                regs.al = 5;
                return regs;
            }
            const b = buf orelse return regs;
            const end = std.mem.indexOfScalar(u8, b, 0) orelse b.len;
            regs.al = fat_fs.fatdirMkdir(drv, b[0..end]) catch |err| {
                if (err == error.ServerAbort) return err;
                return regs;
            };
        },
        4 => { // RMDIR
            if (isDriveRo(drv)) {
                regs.al = 5;
                return regs;
            }
            const b = buf orelse return regs;
            const end = std.mem.indexOfScalar(u8, b, 0) orelse b.len;
            regs.al = fat_fs.fatdirRmdir(drv, b[0..end]) catch |err| {
                if (err == error.ServerAbort) return err;
                return regs;
            };
        },
        5 => { // DOFIND
            const b = buf orelse return regs;
            regs.al = fat_fs.fatdirFind(drv, b) catch |err| {
                if (err == error.ServerAbort) return err;
                return regs;
            };
        },
        6 => { // DOATTR
            if (dh != 0 and isDriveRo(drv)) {
                regs.al = 5;
                return regs;
            }
            const b = buf orelse return regs;
            regs.al = fat_fs.fatdirAttr(drv, dh, b) catch |err| {
                if (err == error.ServerAbort) return err;
                return regs;
            };
        },
        7 => { // RENAME
            if (isDriveRo(drv)) {
                regs.al = 5;
                return regs;
            }
            const b = buf orelse return regs;
            const end1 = std.mem.indexOfScalar(u8, b[0..64], 0) orelse 64;
            const end2 = std.mem.indexOfScalar(u8, b[64..128], 0) orelse 64;
            regs.al = fat_fs.fatdirRename(drv, b[0..end1], b[64 .. 64 + end2]) catch |err| {
                if (err == error.ServerAbort) return err;
                return regs;
            };
        },
        else => {
            regs.al = 0xFF;
        },
    }
    return regs;
}

pub fn diskCount() usize {
    if (comptime has_disk) return blkdev.deviceCount();
    return 0;
}

pub fn diskInfo(dev_idx: usize) ?blkdev.DeviceInfo {
    if (comptime !has_disk) return null;
    blkdev.waitForStart(dev_idx);
    return blkdev.deviceInfo(dev_idx);
}

pub fn diskHasOpenFiles(dev_idx: u8) bool {
    if (comptime has_vfs_fat32) {
        lockFatFs();
        defer unlockFatFs();
        return fat_fs.hasOpenFilesOnDevice(dev_idx);
    }
    return false;
}

pub fn driveHasOpenFiles(drv_idx: u8) bool {
    if (comptime has_vfs_fat32) {
        lockFatFs();
        defer unlockFatFs();
        return fat_fs.hasOpenFilesOnDrive(drv_idx);
    }
    return false;
}

pub fn localDriveGeom(drv_idx: u8) ?LocalDriveGeom {
    if (drv_idx >= 16) return null;
    return switch (driveOf(drv_idx)) {
        .local => |loc| blk: {
            if (comptime has_disk) blkdev.waitForStart(loc.unit);
            if (comptime has_vfs_fat32) {
                lockFatFs();
                defer unlockFatFs();
                break :blk fat_fs.localDriveGeom(drv_idx);
            }
            const hw_ro = if (comptime has_disk)
                (if (blkdev.deviceInfo(loc.unit)) |info| info.read_only else false)
            else
                false;
            break :blk .{
                .dev_idx = loc.unit,
                .part_sel = loc.partition,
                .hw_ro = hw_ro,
            };
        },
        else => null,
    };
}

pub fn isDeviceRo(dev_idx: u8) bool {
    if (comptime !has_disk) return false;
    if (blkdev.deviceInfo(dev_idx)) |info| {
        if (info.read_only) return true;
    }
    for (0..16) |drv| {
        switch (drive_table[drv]) {
            .local => |loc| {
                if (loc.unit == dev_idx and isDriveRo(@intCast(drv))) return true;
            },
            else => {},
        }
    }
    return false;
}

/// The local drives with the volume that begins with this sector, bit 0 for A. Null: there
/// can't be one.
pub fn drivesWithVolume(boot_sector: *const [512]u8) ?u16 {
    if (comptime !has_vfs_fat32) return null;
    const id = fat_fs.volumeId(boot_sector) orelse return null;
    var mask: u16 = 0;
    var any = false;
    for (drive_table, 0..) |kind, i| {
        if (kind != .local) continue;
        any = true;
        lockFatFs();
        defer unlockFatFs();
        if (fat_fs.hasVolume(@intCast(i), id)) mask |= @as(u16, 1) << @intCast(i);
    }
    return if (any) mask else null;
}

pub fn invalidateLocalDrive(drv_idx: u8) bool {
    if (comptime has_vfs_fat32) {
        lockFatFs();
        defer unlockFatFs();
        return fat_fs.invalidateDrive(drv_idx);
    }
    return drv_idx < 16 and isLocalDrive(drv_idx);
}

pub fn invalidateLocalDevice(dev_idx: u8) bool {
    if (comptime has_vfs_fat32) {
        lockFatFs();
        defer unlockFatFs();
        return fat_fs.invalidateDevice(dev_idx);
    }
    return true;
}

fn mapBlkErr(err: blkdev.Error) RawDiskErr {
    return switch (err) {
        error.InvalidDevice, error.InvalidBufferSize, error.RegistryFull => error.InvalidDevice,
        error.OutOfBounds => error.OutOfBounds,
        error.ReadOnly => error.ReadOnly,
        error.IoError => error.IoError,
        error.NotReady => error.NotReady,
        error.Unsupported => error.Unsupported,
    };
}

var raw_media_without_fat: if (has_disk and !has_vfs_fat32) [blkdev.MAX_DEVICES]?u32 else void = if (has_disk and !has_vfs_fat32) @splat(null) else {};

fn rawMedia() *[blkdev.MAX_DEVICES]?u32 {
    return if (comptime has_vfs_fat32) fat_fs.rawMedia() else &raw_media_without_fat;
}

/// What a program writes was made for the medium that it has read (or, if it has
/// read none, on which it began to write), and must not end up on another one.
/// When it reads again it knows the new one.
fn checkRawMedia(dev_idx: u8) error{ InvalidDevice, NotReady }!void {
    if (dev_idx >= blkdev.MAX_DEVICES) return error.InvalidDevice;
    if (comptime has_vfs_fat32) {
        if (fat_fs.hasLostLock(dev_idx)) return error.NotReady;
    }
    if (rawMedia()[dev_idx]) |media| {
        if (media != blkdev.knownMedia(dev_idx)) return error.NotReady;
    }
}

pub fn rawDiskRead(dev_idx: u8, lba: u64, count: usize, buf: []u8) blkdev.Error!void {
    if (comptime !has_disk) return error.Unsupported;
    if (comptime has_vfs_fat32) {
        lockFatFs();
        defer unlockFatFs();
        if (fat_fs.hasLostLock(dev_idx)) return error.NotReady;
        try blkdev.readSectors(dev_idx, lba, count, buf);
        rawMedia()[dev_idx] = blkdev.knownMedia(dev_idx);
        return;
    }
    _ = blkdev.takeMediaChange(dev_idx);
    try blkdev.readSectors(dev_idx, lba, count, buf);
    rawMedia()[dev_idx] = blkdev.knownMedia(dev_idx);
}

fn isOverlappingDriveRo(drv_idx: u8) bool {
    if (isDriveRo(drv_idx)) return true;
    if (comptime has_vfs_fat32) {
        for (0..16) |d| {
            if (fat_fs.drivesOverlap(drv_idx, @intCast(d)) and isDriveRo(@intCast(d))) {
                return true;
            }
        }
    }
    return false;
}

pub fn rawDiskWrite(dev_idx: u8, drv_idx: u8, lba: u64, count: usize, buf: []const u8) RawDiskErr!void {
    if (comptime !has_disk) return error.Unsupported;
    const info = blkdev.deviceInfo(dev_idx) orelse return error.InvalidDevice;
    if (comptime has_vfs_fat32) {
        lockFatFs();
        defer unlockFatFs();
        try checkRawMedia(dev_idx);
        if (drv_idx < 16) {
            if (drive_table[drv_idx] != .local or drive_table[drv_idx].local.unit != dev_idx) {
                return error.InvalidDevice;
            }
            if (info.read_only or isOverlappingDriveRo(drv_idx) or (lba == 0 and isDeviceRo(dev_idx))) return error.ReadOnly;
            if (fat_fs.isDriveLockedByOther(drv_idx) or fat_fs.isRangeLockedByOther(dev_idx, lba, count)) return error.Busy;
            if (fat_fs.hasOpenFilesOnOverlappingDrives(drv_idx) or fat_fs.hasOpenFilesOnRange(dev_idx, lba, count)) return error.Busy;
            if (!fat_fs.invalidateRange(dev_idx, lba, count)) return error.Busy;
            if (!fat_fs.invalidateDrive(drv_idx)) return error.Busy;
        } else if (drv_idx == 0xFF) {
            if (isDeviceRo(dev_idx)) return error.ReadOnly;
            if (fat_fs.isRangeLockedByOther(dev_idx, 0, 1)) return error.Busy;
            if (fat_fs.hasOpenFilesOnDevice(dev_idx)) return error.Busy;
            if (!fat_fs.invalidateDevice(dev_idx)) return error.Busy;
        } else {
            return error.InvalidDevice;
        }
        blkdev.writeSectors(dev_idx, lba, count, buf) catch |err| return mapBlkErr(err);
        rawMedia()[dev_idx] = blkdev.knownMedia(dev_idx);
        return;
    }
    if (drv_idx < 16) {
        if (drive_table[drv_idx] != .local or drive_table[drv_idx].local.unit != dev_idx) {
            return error.InvalidDevice;
        }
        if (isDriveRo(drv_idx) or info.read_only) return error.ReadOnly;
    } else if (drv_idx == 0xFF) {
        if (isDeviceRo(dev_idx)) return error.ReadOnly;
    } else {
        return error.InvalidDevice;
    }
    _ = blkdev.takeMediaChange(dev_idx);
    try checkRawMedia(dev_idx);
    blkdev.writeSectors(dev_idx, lba, count, buf) catch |err| return mapBlkErr(err);
    rawMedia()[dev_idx] = blkdev.knownMedia(dev_idx);
}

pub fn rawDiskFlushInvalidate(dev_idx: u8, drv_idx: u8) RawDiskErr!void {
    if (comptime !has_disk) return error.Unsupported;
    if (blkdev.deviceInfo(dev_idx) == null) return error.InvalidDevice;
    if (comptime has_vfs_fat32) {
        lockFatFs();
        defer unlockFatFs();
        try checkRawMedia(dev_idx);
        if (drv_idx < 16) {
            if (fat_fs.isDriveLockedByOther(drv_idx) or fat_fs.hasOpenFilesOnOverlappingDrives(drv_idx)) return error.Busy;
            blkdev.flush(dev_idx) catch |err| switch (err) {
                error.Unsupported => {},
                else => return mapBlkErr(err),
            };
            if (!fat_fs.invalidateDrive(drv_idx)) return error.Busy;
        } else {
            if (fat_fs.isRangeLockedByOther(dev_idx, 0, 1) or fat_fs.hasOpenFilesOnDevice(dev_idx)) return error.Busy;
            blkdev.flush(dev_idx) catch |err| switch (err) {
                error.Unsupported => {},
                else => return mapBlkErr(err),
            };
            if (!fat_fs.invalidateDevice(dev_idx)) return error.Busy;
        }
        return;
    }
    _ = blkdev.takeMediaChange(dev_idx);
    try checkRawMedia(dev_idx);
    blkdev.flush(dev_idx) catch |err| switch (err) {
        error.Unsupported => {},
        else => return mapBlkErr(err),
    };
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
    try std.testing.expect(try hasUserAreas("a:/LONG NAME.TXT"));
    try std.testing.expect(!try hasUserAreas("B:/LONG NAME.TXT"));
    try std.testing.expectError(error.InvalidDrive, openPath(.{ .user = 0, .compat = 0 }, "C:/X", 0, .{}));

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

test "vfs local FAT write routing (makeLen, setLen, mkdir, rmdir, T-41 BL=3,4,6,7) and RO mask" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 600;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    // Format minimal FAT12 superfloppy: spc=1, rsvd=1, nfats=2, root_ents=64, fat_sz=2
    img[0] = 0xEB;
    img[1] = 0x58;
    img[2] = 0x90;
    std.mem.writeInt(u16, img[11..13], 512, .little);
    img[13] = 1;
    std.mem.writeInt(u16, img[14..16], 1, .little);
    img[16] = 2;
    std.mem.writeInt(u16, img[17..19], 64, .little);
    std.mem.writeInt(u16, img[19..21], total_secs, .little);
    img[21] = 0xF8;
    std.mem.writeInt(u16, img[22..24], 2, .little);
    img[510] = 0x55;
    img[511] = 0xAA;
    img[512 + 0] = 0xF8;
    img[512 + 1] = 0xFF;
    img[512 + 2] = 0xFF;
    @memcpy(img[3 * 512 ..][0..512], img[512..1024]);

    const LocalMock = struct {
        const BlkError = @import("blkdev.zig").Error;
        var data: []u8 = &.{};
        fn readSectors(_: usize, lba: u64, count: usize, buf: []u8) BlkError!void {
            const off: usize = @intCast(lba * 512);
            @memcpy(buf, data[off .. off + count * 512]);
        }
        fn writeSectors(_: usize, lba: u64, count: usize, buf: []const u8) BlkError!void {
            const off: usize = @intCast(lba * 512);
            @memcpy(data[off .. off + count * 512], buf);
        }
        fn flush(_: usize) BlkError!void {}
        fn sectorCount(_: usize) u64 {
            return data.len / 512;
        }
        fn sectorSize(_: usize) u32 {
            return 512;
        }
        fn isReadOnly(_: usize) bool {
            return false;
        }
    };
    LocalMock.data = img;

    var cfg = sysgen_par.SysConfig.defaultConfig();
    cfg.dskast[1] = .{ .flag = 0x00, .target = 0x0000 }; // B: local vd0
    initFromConfig(cfg);
    resetRoVector();
    fat_fs.setBlockOps(.{
        .readSectors = LocalMock.readSectors,
        .writeSectors = LocalMock.writeSectors,
        .flush = LocalMock.flush,
        .sectorCount = LocalMock.sectorCount,
        .sectorSize = LocalMock.sectorSize,
        .isReadOnly = LocalMock.isReadOnly,
    });
    defer fat_fs.resetBlockOps();

    // Direct vfs.mkdir / vfs.rmdir
    try std.testing.expectEqual(@as(u8, 0), try mkdir(1, "B:SUBDIR"));
    try std.testing.expectEqual(@as(u8, 0), try rmdir(1, "B:SUBDIR"));

    // T-41 localUserFunc sub 3 (MKDIR), sub 6 (DOATTR), sub 7 (RENAME), sub 4 (RMDIR)
    var buf: [128]u8 = @splat(0);
    @memcpy(buf[0..4], "DIRA");
    try std.testing.expectEqual(@as(u8, 0), (try localUserFunc(1, 4, 1, &buf)).al); // sub=3 MKDIR
    @memset(&buf, 0);
    @memcpy(buf[0..4], "DIRA");
    @memcpy(buf[64..68], "DIRB");
    try std.testing.expectEqual(@as(u8, 0), (try localUserFunc(1, 8, 1, &buf)).al); // sub=7 RENAME
    @memset(&buf, 0);
    @memcpy(buf[0..11], "DIRB       ");
    buf[11] = fat_fs.ATTR_READ_ONLY;
    try std.testing.expectEqual(@as(u8, 0), (try localUserFunc(1, 7, 0x0101, &buf)).al); // sub=6 DOATTR set
    buf[11] = 0;
    try std.testing.expectEqual(@as(u8, 0), (try localUserFunc(1, 7, 0x0101, &buf)).al); // clear R/O
    @memset(&buf, 0);
    @memcpy(buf[0..4], "DIRB");
    try std.testing.expectEqual(@as(u8, 0), (try localUserFunc(1, 5, 1, &buf)).al); // sub=4 RMDIR

    // makeLen / setLen / flushAll
    var fcb: [36]u8 = @splat(0);
    fcb[0] = 2; // B:
    @memcpy(fcb[1..12], "VFS     BIN");
    try std.testing.expectEqual(@as(u8, 0), try makeLen(1, 0, 0x80, &fcb));
    std.mem.writeInt(u32, fcb[32..36], 512, .little);
    try std.testing.expectEqual(@as(u8, 0), try setLen(1, &fcb));
    flushAll();

    // Drive R/O vector refuses write ops
    try setDriveRo(1);
    defer resetRoVector();
    try std.testing.expectEqual(@as(u8, 5), try mkdir(1, "B:RODIR"));
    try std.testing.expectEqual(@as(u8, 5), (try localUserFunc(1, 4, 1, &buf)).al);
    try std.testing.expectEqual(@as(u8, 0xFF), try makeLen(1, 0, 0x80, &fcb));
}

test "vfs rawDiskWrite/FlushInvalidate overlap RO, open-file, and T-25 lock protection" {
    const alloc = std.testing.allocator;
    const total_secs: usize = 1220;
    const img = try alloc.alloc(u8, total_secs * 512);
    defer alloc.free(img);
    @memset(img, 0);

    var mbr: fat_fs.MbrSector = std.mem.zeroes(fat_fs.MbrSector);
    mbr.partitions[0] = .{
        .boot_ind = 0x00,
        .chs_start = .{ 0, 0, 0 },
        .part_type = 0x01,
        .chs_end = .{ 0, 0, 0 },
        .start_lba = std.mem.nativeToLittle(u32, 2),
        .sector_count = std.mem.nativeToLittle(u32, 600),
    };
    mbr.signature = std.mem.nativeToLittle(u16, 0xAA55);
    @memcpy(img[0..512], std.mem.asBytes(&mbr));

    const p = img[2 * 512 ..];
    p[0] = 0xEB;
    p[1] = 0x58;
    p[2] = 0x90;
    std.mem.writeInt(u16, p[11..13], 512, .little);
    p[13] = 1;
    std.mem.writeInt(u16, p[14..16], 1, .little);
    p[16] = 2;
    std.mem.writeInt(u16, p[17..19], 64, .little);
    std.mem.writeInt(u16, p[19..21], 600, .little);
    p[21] = 0xF8;
    std.mem.writeInt(u16, p[22..24], 2, .little);
    p[510] = 0x55;
    p[511] = 0xAA;
    p[512 + 0] = 0xF8;
    p[512 + 1] = 0xFF;
    p[512 + 2] = 0xFF;
    @memcpy(p[3 * 512 ..][0..512], p[512..1024]);

    const MockBlk = struct {
        var data: []u8 = &.{};
        fn readSectors(_: usize, lba: u64, count: usize, buf: []u8) blkdev.Error!void {
            const off: usize = @intCast(lba * 512);
            @memcpy(buf, data[off .. off + count * 512]);
        }
        fn writeSectors(_: usize, lba: u64, count: usize, buf: []const u8) blkdev.Error!void {
            const off: usize = @intCast(lba * 512);
            @memcpy(data[off .. off + count * 512], buf);
        }
        fn flush(_: usize) blkdev.Error!void {}
        fn sectorCount(_: usize) u64 {
            return data.len / 512;
        }
        fn sectorSize(_: usize) u32 {
            return 512;
        }
        fn isReadOnly(_: usize) bool {
            return false;
        }
        fn name(_: usize) []const u8 {
            return "vd0";
        }
        var medium: u32 = 1;
        fn media(_: usize) u32 {
            return medium;
        }
    };
    MockBlk.data = img;
    MockBlk.medium = 1;

    const SessEnv = struct {
        var s1: SessionFsState = .{ .session_id = 1 };
        var s2: SessionFsState = .{ .session_id = 2 };
        var cur: *SessionFsState = undefined;
        fn get() ?*SessionFsState {
            return cur;
        }
    };
    SessEnv.s1 = .{ .session_id = 1 };
    SessEnv.s2 = .{ .session_id = 2 };
    SessEnv.cur = &SessEnv.s1;

    var cfg = sysgen_par.SysConfig.defaultConfig();
    cfg.dskast[1] = .{ .flag = 0x00, .target = 0x0000 }; // B: auto -> Partition 1
    cfg.dskast[3] = .{ .flag = 0x00, .target = 0x0001 }; // D: explicit Partition 1
    blkdev.reset();
    _ = try blkdev.register(.{
        .readSectors = MockBlk.readSectors,
        .writeSectors = MockBlk.writeSectors,
        .flush = MockBlk.flush,
        .sectorCount = MockBlk.sectorCount,
        .sectorSize = MockBlk.sectorSize,
        .isReadOnly = MockBlk.isReadOnly,
        .name = MockBlk.name,
        .media = MockBlk.media,
    }, 0);
    fat_fs.resetBlockOps();
    initFromConfig(cfg);
    resetRoVector();
    setSessionFsProvider(SessEnv.get);
    defer {
        setSessionFsProvider(null);
        fat_fs.reset();
        blkdev.reset();
        resetRoVector();
    }

    var sec: [512]u8 = @splat(0xAB);

    // Software R/O on D: (3) blocks rawDiskWrite on overlapping alias B: (1)
    try setDriveRo(3);
    try std.testing.expectError(error.ReadOnly, rawDiskWrite(0, 1, 10, 1, &sec));
    resetRoVector();

    // Open file on D: (3) blocks rawDiskWrite and rawDiskFlushInvalidate on B: (1)
    var fcb: [36]u8 = @splat(0);
    fcb[0] = 4; // D:
    @memcpy(fcb[1..12], "OVERLAP BIN");
    try std.testing.expectEqual(@as(u8, 0), try makeLen(3, 0, 0x80, &fcb));
    try std.testing.expectError(error.Busy, rawDiskWrite(0, 1, 10, 1, &sec));
    try std.testing.expectError(error.Busy, rawDiskFlushInvalidate(0, 1));
    try std.testing.expectEqual(@as(u8, 0), try fat_fs.fClose(3, &fcb));

    // Session 1 locks B: (1) -> Session 2 rawDiskWrite/FlushInvalidate on D: (3) or 0xFF returns Busy
    try std.testing.expectEqual(@as(u8, 0), try lockDrive(1, true));
    SessEnv.cur = &SessEnv.s2;
    try std.testing.expectError(error.Busy, rawDiskWrite(0, 3, 10, 1, &sec));
    try std.testing.expectError(error.Busy, rawDiskWrite(0, 0xFF, 10, 1, &sec));
    try std.testing.expectError(error.Busy, rawDiskFlushInvalidate(0, 3));
    try std.testing.expectError(error.Busy, rawDiskFlushInvalidate(0, 0xFF));

    // Session 1 (lock owner) is allowed to write and flush/invalidate
    SessEnv.cur = &SessEnv.s1;
    try rawDiskWrite(0, 1, 10, 1, &sec);
    try rawDiskFlushInvalidate(0, 1);
    try std.testing.expectEqual(@as(u8, 0), try lockDrive(1, false));

    // Another medium. What the program read from the first isn't written to it,
    // also not after it has locked the drive on the new one (TDFDISK, FORMAT).
    const second = try alloc.dupe(u8, img);
    defer alloc.free(second);
    try rawDiskRead(0, 0, 1, &sec);
    MockBlk.data = second;
    MockBlk.medium = 2;
    try std.testing.expectError(error.NotReady, rawDiskWrite(0, 0xFF, 0, 1, &sec));
    try std.testing.expectEqual(@as(u8, 0), try lockDrive(1, true));
    try std.testing.expectError(error.NotReady, rawDiskWrite(0, 1, 10, 1, &sec));
    try std.testing.expectError(error.NotReady, rawDiskFlushInvalidate(0, 1));
    try std.testing.expectEqualSlices(u8, img, second);
    // After it has read the new one it can.
    try rawDiskRead(0, 0, 1, &sec);
    try rawDiskWrite(0, 1, 10, 1, &sec);

    // Changed under a lock: reading (FORMAT verifies) doesn't help either, and the
    // lock doesn't keep others out.
    const third = try alloc.dupe(u8, second);
    defer alloc.free(third);
    MockBlk.data = third;
    MockBlk.medium = 3;
    @memset(&sec, 0x77);
    try std.testing.expectError(error.NotReady, rawDiskRead(0, 0, 1, &sec));
    try std.testing.expectError(error.NotReady, rawDiskWrite(0, 1, 10, 1, &sec));
    try std.testing.expectError(error.NotReady, rawDiskFlushInvalidate(0, 0xFF));
    try std.testing.expectEqualSlices(u8, second, third);
    SessEnv.cur = &SessEnv.s2;
    try rawDiskRead(0, 0, 1, &sec);
    try rawDiskWrite(0, 1, 10, 1, &sec);
    SessEnv.cur = &SessEnv.s1;
    // The next program of the session starts afresh.
    unlockCurrentSessionDrives();
    try rawDiskWrite(0, 1, 10, 1, &sec);
    // T-11 rebuildMap and T-42 reorgDir are blocked on non-CP/M local FAT drives
    try std.testing.expectEqual(@as(u8, 0xFF), try rebuildMap(1));
    try std.testing.expectEqual(@as(u8, 0xFF), try reorgDir(1));

    // T-26 flushBuffers(0x80) flushes, unmounts, and clears software R/O
    try setDriveRo(1);
    try std.testing.expect(isDriveRo(1));
    try std.testing.expectEqual(@as(u8, 0), try flushBuffers(1, 0x80));
    try std.testing.expect(!isDriveRo(1));
}
