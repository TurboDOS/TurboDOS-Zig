//! Drive capability probing (`CP/M`, `tdfsd`, `FAT`, `VFS LFN`).

const sys = @import("sys.zig");
const tdos = @import("tdos.zig");

pub const DriveKind = enum {
    cpm,
    tdfsd,
    fat,
    vfs_lfn,
};

pub const DriveCaps = struct {
    kind: DriveKind = .cpm,
    has_fatdir: bool = false,
    has_subdirs: bool = false,
    has_dos_attrs: bool = false,
    has_timestamps: bool = false,
    has_users: bool = true,
    has_lfn: bool = false,
    fatdir_base: u8 = 0,
};

pub fn probeDrive(drv: u8) DriveCaps {
    if (sys.vfsProbe(drv) >= 0) {
        return .{
            .kind = .vfs_lfn,
            .has_fatdir = true,
            .has_subdirs = true,
            .has_dos_attrs = true,
            .has_timestamps = true,
            .has_users = false,
            .has_lfn = true,
        };
    }

    const base = tdos.fatdirLookup(drv) orelse {
        return .{ .kind = .cpm };
    };

    var path_buf: [124]u8 = undefined;
    const cwd = tdos.fatdirGetcwd(drv, &path_buf);
    if (cwd.al != 0) {
        return .{ .kind = .cpm };
    }

    if (cwd.is_fat) {
        return .{
            .kind = .fat,
            .has_fatdir = true,
            .has_subdirs = true,
            .has_dos_attrs = true,
            .has_timestamps = true,
            .has_users = false,
            .fatdir_base = base,
        };
    }

    return .{
        .kind = .tdfsd,
        .has_fatdir = true,
        .has_subdirs = true,
        .has_dos_attrs = true,
        .has_timestamps = true,
        .has_users = true,
        .fatdir_base = base,
    };
}
