//! T-41 module `"SECCPU  "`: a second core that runs a system of its own (`CPUPAN`), for
//! the command `CPU2`.
//!
//! Base + 0, what there is: `Info`. Base + 1, starts it, or starts it again. Base + 2,
//! stops it. Both are for privileged users. They don't ask its system, so files that are
//! open there are not closed: `SHUTDOWN` on that core comes first.

const std = @import("std");
const hal = @import("hal");
const netreq = @import("netreq.zig");
const sysgen_par = @import("sysgen_par.zig");

pub const enabled = hal.has_second_cpu;
pub const NAME = "SECCPU  ";
pub const MODULE_BASE: u8 = 88;

const DONE: u8 = 0;
const NORMAL_USER: u8 = 6;
const NO_FUNCTION: u8 = 0xFF;

pub const Info = extern struct {
    running: u8 = 0,
    /// The comm channel that is its console, or 0xFF.
    channel: u8 = 0xFF,
    /// 0 while its system runs, 0x5555 after `SHUTDOWN`, 0x3333 after a fault.
    power: u16 align(1) = 0,
    rsvd: [124]u8 = @splat(0),
};

comptime {
    if (@sizeOf(Info) != 128) @compileError("T-41 records have 128 bytes");
}

/// For the end of this system: nobody could reach its console any more.
pub fn stop() void {
    if (enabled) hal.second_cpu.run(false);
}

pub fn call(function: u8, record: *[128]u8) netreq.Error!u8 {
    if (!hal.second_cpu.isAvailable()) return NO_FUNCTION;
    if (function == 0) {
        const now = hal.second_cpu.state();
        var info: Info = .{ .running = @intFromBool(now.running), .power = now.power };
        for (sysgen_par.readConfig().comast, 0..) |entry, i| {
            if (hal.isSecondCpuConsole(entry)) info.channel = @intCast(i);
        }
        record.* = std.mem.asBytes(&info).*;
        return DONE;
    }
    if (function > 2) return NO_FUNCTION;
    if (!(try netreq.currentSession()).privileged) return NORMAL_USER;
    hal.second_cpu.run(function == 1);
    return DONE;
}
