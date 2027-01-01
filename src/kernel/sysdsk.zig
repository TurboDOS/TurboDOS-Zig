//! `SYSDSK`: the drive that the system was started from (8086 Implementor's Guide,
//! "Patch Points": what `SRHDRV = 0xFF` means).
//!
//! In the original the loader passes the drive's number to `SYSNIT`. Our loaders don't
//! know our drive letters, so they pass the boot sector of the volume that
//! OSMASTER.SYS came from, and the drive with that volume is the one. USB finds the
//! sticks only some seconds later, so the first who asks may have to wait.
//!
//! It is drive A when the loader passed nothing (QEMU's `-kernel`), or when the volume
//! is on no drive, such as a stick in a plug without a driver.

const builtin = @import("builtin");
const dspchr = if (builtin.is_test) struct {} else @import("dspchr.zig");
const hal = if (builtin.is_test) struct {} else @import("hal");
const vfs = @import("vfs.zig");

/// After the start of the system. The network takes about as long.
const LONGEST_WAIT = 10 * 50; // ticks

pub const Found = enum {
    /// There was nothing to look for.
    not_passed,
    found,
    /// As `found`, and another drive has a copy of the same volume.
    has_copy,
    missing,
};

var known: ?u8 = null;
pub var how: Found = .not_passed;

/// 0 is A. May wait, so only a process can call this.
pub fn drive() u8 {
    if (known) |d| return d;
    const sector = hal.bootSector() orelse return settle(0, .not_passed);
    while (true) {
        const last = hal.ticks50Hz() >= LONGEST_WAIT;
        if (vfs.drivesWithVolume(sector)) |mask| {
            if (mask != 0) return settle(@ctz(mask), if (@popCount(mask) > 1) .has_copy else .found);
        } else return settle(0, .missing);
        if (last) return settle(0, .missing);
        dspchr.delay(5);
    }
}

/// Two processes may have looked at the same time: the first one decides.
fn settle(d: u8, f: Found) u8 {
    if (known == null) {
        how = f;
        known = d;
    }
    return known.?;
}
