//! Drive capability probing (`CP/M`, `tdfsd`, `FAT`, and long names with `files.zig`).

const files = @import("files.zig");
const tdos = @import("tdos.zig");

pub const DriveKind = enum {
    cpm,
    tdfsd,
    fat,
};

pub const DriveCaps = struct {
    kind: DriveKind = .cpm,
    has_fatdir: bool = false,
    has_subdirs: bool = false,
    has_dos_attrs: bool = false,
    has_timestamps: bool = false,
    has_users: bool = true,
    /// The calls of `files.zig` work.
    has_lfn: bool = false,
    fatdir_base: u8 = 0,
};

pub fn probeDrive(drv: u8) DriveCaps {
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
            .has_lfn = hasLongNames(drv),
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
        .has_lfn = hasLongNames(drv),
        .fatdir_base = base,
    };
}

/// The calls of `files.zig` work on this drive.
pub fn hasLongNames(drv: u8) bool {
    return (files.testDrive(drv) catch return false) & files.LONG_NAMES != 0;
}
