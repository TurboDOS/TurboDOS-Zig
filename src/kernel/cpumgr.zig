//! T-41 module `"SECCPU  "`: a second core that runs a system of its own (`CPUPAN`), for
//! the command `CPU2`. Its console is the work of `cpucon.zig`.
//!
//! Base + 0, what there is: `Info`. Base + 1, starts it, or starts it again. Base + 2,
//! stops it. Both are for privileged users. Base + 3, shows its console in place of the
//! caller's, which has to be in front. Starting and stopping don't ask its system, so files that are
//! open there are not closed: `SHUTDOWN` on that core comes first.

const std = @import("std");
const hal = @import("hal");
const cpucon = @import("cpucon.zig");
const netreq = @import("netreq.zig");
const session = @import("session.zig");

pub const enabled = hal.has_second_cpu;
pub const NAME = "SECCPU  ";
pub const MODULE_BASE: u8 = 88;

const DONE: u8 = 0;
const NORMAL_USER: u8 = 6;
const NOT_IN_FRONT: u8 = 5;
const NO_FUNCTION: u8 = 0xFF;

pub const Info = extern struct {
    running: u8 = 0,
    /// Was the comm channel of its console, and is now always 0xFF: there is none.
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
        const info: Info = .{ .running = @intFromBool(now.running), .power = now.power };
        record.* = std.mem.asBytes(&info).*;
        return DONE;
    }
    if (function == 3) return if (session.goToSecondCpu()) DONE else NOT_IN_FRONT;
    if (function > 3) return NO_FUNCTION;
    if (!(try netreq.currentSession()).privileged) return NORMAL_USER;
    if (function == 1) cpucon.start() else hal.second_cpu.run(false);
    cpucon.wake();
    return DONE;
}
