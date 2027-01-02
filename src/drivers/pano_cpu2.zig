//! The second core of the Pano Logic G1 design (`CPUPAN`). It has the upper half of the
//! memory, and a timer, a console and an Ethernet address of its own, so it is a slave
//! processor like any other: its start program in the FPGA gets `OSSLAVEI.SYS` from the
//! server. This core only starts and stops it. Its console is a serial port of this one
//! (`COMUART`, port 0). Registers: `docs/registers.md` of the FPGA project.

const PRESENT: u32 = 1 << 1;
const RUN: u32 = 1 << 2;
/// An entry of `COMAST`: port 0 of `COMUART`.
pub const CONSOLE_PORT: u8 = 0x10;

var reg: ?*volatile u32 = null;

pub const State = struct {
    running: bool = false,
    /// What it has written to its POWER register: 0x5555 after `SHUTDOWN`, 0x3333 after a fault.
    power: u16 = 0,
};

/// False: a design with one core, or this is the second one.
pub fn init(addr: usize) bool {
    const r: *volatile u32 = @ptrFromInt(addr);
    reg = if (r.* & (PRESENT | 1) == PRESENT) r else null;
    return reg != null;
}

pub fn isAvailable() bool {
    return reg != null;
}

pub fn state() State {
    const now = (reg orelse return .{}).*;
    return .{ .running = now & RUN != 0, .power = @truncate(now >> 16) };
}

/// On: it begins with its start program, also when it was running.
pub fn run(on: bool) void {
    const r = reg orelse return;
    r.* = 0;
    _ = r.*;
    if (on) r.* = RUN;
}

const testing = @import("std").testing;

test "only the first core of a design with two has it" {
    var fake: u32 = 0;
    try testing.expect(!init(@intFromPtr(&fake)) and !state().running);
    fake = PRESENT | 1;
    try testing.expect(!init(@intFromPtr(&fake)));
    fake = PRESENT;
    try testing.expect(init(@intFromPtr(&fake)));
    run(true);
    try testing.expect(state().running and state().power == 0);
    fake |= 0x5555_0000;
    try testing.expectEqual(0x5555, state().power);
    run(false);
    try testing.expect(!state().running);
    reg = null;
}
