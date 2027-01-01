//! `EMU86`: running 16-bit `.CMD` programs through the user program of the
//! same name, on every CPU.
//!
//! `EMU86.X64`, `.R64` and `.R32` are built from the emu2-cpm86-TurboDOS
//! repository. That program holds the 8086 and what a `.CMD` program sees of
//! TurboDOS. The kernel starts it for a command that is a `.CMD` file
//! (`cmdint`), and answers two calls that native programs don't need:
//!
//! - 31, disk parameter block of the current drive (16 bytes), as C-function 31
//! - 262, a T-function with its 8086 registers

const std = @import("std");
const builtin = @import("builtin");
const build_options = if (builtin.is_test) struct {
    pub const has_emu86 = true;
} else @import("build_options");
const hal = if (builtin.is_test) struct {
    pub fn ticks50Hz() u64 {
        return 7;
    }
} else @import("hal");
const commgr = @import("commgr.zig");
const cpmsup = @import("cpmsup.zig");
const logon = @import("logon.zig");
const netreq = @import("netreq.zig");
const osntry = @import("osntry.zig");
const session = @import("session.zig");
const vfs = @import("vfs.zig");

pub const enabled = build_options.has_emu86;

/// Where the base page of `EMU86` has the drive and name of the `.CMD` file,
/// the first 12 bytes of an FCB. All zero when `EMU86` itself was the command.
pub const BASE_PAGE_NAME: usize = 0x40;

const UNSUPPORTED: isize = 0xFFFF;

/// `tdos_tfcn_t` of function 262.
pub const TFunc = extern struct {
    cl: u8,
    ch: u8 = 0,
    dl: u8 = 0,
    dh: u8 = 0,
    bl: u8 = 0,
    bh: u8 = 0,
    al: u8 = 0,
    rsvd: u8 = 0,

    fn fromRegs(r: netreq.Regs) TFunc {
        return .{ .cl = r.cl, .ch = r.ch, .dl = r.dl, .dh = r.dh, .bl = r.bl, .bh = r.bh, .al = r.al };
    }

    fn toRegs(t: TFunc) netreq.Regs {
        return .{ .al = t.al, .cl = t.cl, .ch = t.ch, .bl = t.bl, .bh = t.bh, .dl = t.dl, .dh = t.dh };
    }
};

comptime {
    if (@sizeOf(TFunc) != 8) @compileError("tdos_tfcn_t must be 8 bytes");
}

/// Function 31: `a0` = 16-byte buffer.
pub fn diskParameterBlock(a0: usize, mem: osntry.UserMem) osntry.DispatchOutcome {
    const dpb = cpmsup.currentDpb() catch |err| return failed(err);
    return .{ .ok = if (mem.copyToUser(a0, std.mem.asBytes(&dpb))) 0 else UNSUPPORTED };
}

/// Function 262: `a0` = `TFunc`, `a1` = FCB or 0. The record of a T-function
/// that has one is at the DMA address. Returns 0 when the T-function was done,
/// with its result in the registers.
pub fn tFunction(a0: usize, a1: usize, mem: osntry.UserMem) osntry.DispatchOutcome {
    var t: TFunc = undefined;
    var fcb: [36]u8 = undefined;
    if (!mem.copyFromUser(std.mem.asBytes(&t), a0)) return .{ .ok = UNSUPPORTED };
    const has_fcb = t.cl >= 44 and t.cl <= 49;
    if (has_fcb and !mem.copyFromUser(&fcb, a1)) return .{ .ok = UNSUPPORTED };

    const s = osntry.activeState();
    const has_rec = t.cl >= 46 and t.cl <= 48;
    if (has_rec and !mem.copyFromUser(&s.dma_buf, s.user_dma_addr)) return .{ .ok = UNSUPPORTED };

    const done = call(&t, &fcb, &s.dma_buf) catch |err| return failed(err);
    if (!done) return .{ .ok = UNSUPPORTED };

    if (t.cl == 49 and t.al == 0 and !mem.copyToUser(s.user_dma_addr, &s.dma_buf)) return .{ .ok = UNSUPPORTED };
    if (has_fcb and !mem.copyToUser(a1, &fcb)) return .{ .ok = UNSUPPORTED };
    return .{ .ok = if (mem.copyToUser(a0, std.mem.asBytes(&t))) 0 else UNSUPPORTED };
}

fn failed(err: osntry.Error) osntry.DispatchOutcome {
    return if (osntry.isAbortError(err)) osntry.abortWithCleanup() else .{ .ok = UNSUPPORTED };
}

fn call(t: *TFunc, fcb: *[36]u8, rec: *[128]u8) osntry.Error!bool {
    try osntry.checkAbort();
    const func = t.cl;
    switch (func) {
        10 => { // date and time
            var now: osntry.TdosTime = .{};
            _ = try osntry.tGet(&now);
            const days = now.days +% osntry.TDOS_TO_CPM_DAYS;
            t.* = .{
                .cl = @truncate(hal.ticks50Hz()),
                .ch = now.sec,
                .dl = now.min,
                .dh = now.hour,
                .bl = @truncate(days),
                .bh = @truncate(days >> 8),
            };
        },
        13 => try netreq.setCompat(t.dl), // until the program ends
        14 => { // log-on and log-off
            const done = try logon.call(@as(u16, t.dh) << 8 | t.dl, &@splat(' '));
            t.al = if (done) 0 else 0xFF;
        },
        17 => if (session.current()) |s| { // disable or enable autoload
            s.warm = if (t.dl == 0) .off else .on;
        },
        20 => t.* = .fromRegs(try cpmsup.physicalInfo(t.dl & 0x0F)),
        21 => {
            const drv = try vfs.resolveDriveIndex(t.dl & 0x0F);
            // Like C-28, a change is for this machine, not for the server's others.
            switch (t.dh) {
                0 => vfs.clearRoMask(@as(u16, 1) << @intCast(drv)),
                1 => try vfs.setDriveRo(drv),
                else => {},
            }
            const status = try vfs.driveStatus(drv);
            t.al = status.al;
            t.bl = if (status.bl != 0) 0xFF else 0;
            t.bh = if (status.bh != 0) 0xFF else 0;
        },
        11, 25, 26, 42 => { // the maintenance commands
            const drv = try vfs.resolveDriveIndex(t.dl & 0x0F);
            if (vfs.isLocalDrive(drv)) {
                switch (func) {
                    25 => t.al = @truncate(try osntry.tdosLockDrive(t.dl & 0x0F, t.dh)),
                    26 => {
                        vfs.flushAll();
                        t.al = 0;
                    },
                    else => t.al = 0xFF,
                }
            } else if (func != 26 and vfs.isDriveRo(drv)) {
                t.al = 0xFF;
            } else {
                try remote(t, null, null, null);
            }
        },
        23, 24 => try remote(t, null, null, null), // the server's buffers
        34...40 => t.al = (try commgr.call(func, t.dh, t.dl)).?, // comm channels
        44...49 => {
            if (!logon.mayUseFile(func, fcb)) {
                t.al = 0xFF;
                return true;
            }
            const cur_drv = try osntry.currentDrive();
            const drv = try vfs.resolveFcbDrive(fcb[0], cur_drv);
            if ((func == 45 or func == 48) and vfs.isDriveRo(drv)) {
                t.al = 0xFF;
            } else if (vfs.isLocalDrive(drv)) {
                t.al = try localFile(func, cur_drv, t, fcb, rec);
            } else {
                try remote(t, fcb, if (func >= 46 and func <= 48) rec else null, if (func == 49) rec else null);
            }
        },
        else => return false,
    }
    return true;
}

fn remote(t: *TFunc, fcb: ?*[36]u8, rec_in: ?*const [128]u8, rec_out: ?*[128]u8) osntry.Error!void {
    var regs = t.toRegs();
    // The function number tells the caller which results there are.
    try netreq.callTFunction(&regs, fcb, rec_in, rec_out);
    const func = t.cl;
    t.* = .fromRegs(regs);
    if (fcb != null) t.cl = func;
}

/// T-44 to T-49 on a drive of this machine.
fn localFile(func: u8, cur_drv: u8, t: *const TFunc, fcb: *[36]u8, rec: *[128]u8) osntry.Error!u8 {
    const sess = try netreq.currentSession();
    switch (func) {
        44 => {
            const cr_r = fcb[32..36].*;
            fcb[32] = if (t.ch != 0) t.ch else 0x08; // sharing vector, read only when empty
            const al = try vfs.openLen(cur_drv, sess.user, sess.compat, fcb);
            const len = fcb[32..36].*;
            // BL = 0xFF returns the length in bytes, 1 what the last record holds
            if (t.bl != 0xFF or al != 0) fcb[32..36].* = cr_r;
            if (t.bl == 1 and al == 0) fcb[32] = len[0] & 0x7F;
            return al;
        },
        45 => {
            // Shared (attribute f5): it writes, and doesn't keep others from it.
            fcb[5] = (fcb[5] & 0x7F) | @as(u8, if (t.ch & 0x44 == 0x04) 0x80 else 0);
            return vfs.makeLen(cur_drv, sess.user, sess.compat, fcb);
        },
        46, 47 => return vfs.lockRange(
            cur_drv,
            fcb,
            std.mem.readInt(u32, rec[0..4], .little),
            std.mem.readInt(u32, rec[4..8], .little),
            func == 47,
        ),
        else => {
            const cr_r = fcb[32..36].*;
            defer fcb[32..36].* = cr_r;
            if (func == 48) {
                fcb[32..36].* = rec[0..4].*;
                return vfs.setLen(cur_drv, fcb);
            }
            const al = try vfs.getLen(cur_drv, fcb);
            @memset(rec, 0);
            rec[0..4].* = fcb[32..36].*;
            return al;
        },
    }
}

// --- Host unit tests ---

const TestMem = struct {
    const all: osntry.UserMem = .{ .isValidUserRange = valid, .copyFromUser = from, .copyToUser = to };
    fn valid(addr: usize, _: usize) bool {
        return addr != 0;
    }
    fn from(dst: []u8, addr: usize) bool {
        if (!valid(addr, dst.len)) return false;
        @memcpy(dst, @as([*]const u8, @ptrFromInt(addr))[0..dst.len]);
        return true;
    }
    fn to(addr: usize, src: []const u8) bool {
        if (!valid(addr, src.len)) return false;
        @memcpy(@as([*]u8, @ptrFromInt(addr))[0..src.len], src);
        return true;
    }
};

fn testCall(t: *TFunc, fcb: ?*[36]u8) isize {
    return tFunction(@intFromPtr(t), if (fcb) |f| @intFromPtr(f) else 0, TestMem.all).ok;
}

test "function 262 refuses bad pointers and functions it doesn't have" {
    osntry.init();
    try std.testing.expectEqual(UNSUPPORTED, tFunction(0, 0, TestMem.all).ok);
    var t: TFunc = .{ .cl = 44 };
    try std.testing.expectEqual(UNSUPPORTED, testCall(&t, null)); // needs an FCB
    for ([_]u8{ 0, 9, 12, 16, 22, 41, 43, 50, 255 }) |cl| {
        t = .{ .cl = cl, .bl = 0x55 };
        try std.testing.expectEqual(UNSUPPORTED, testCall(&t, null));
        try std.testing.expectEqual(TFunc{ .cl = cl, .bl = 0x55 }, t);
    }
    try std.testing.expectEqual(UNSUPPORTED, diskParameterBlock(0, TestMem.all).ok);
}

test "T-13 lasts until the program ends" {
    osntry.init();
    const sess = try netreq.currentSession();
    const usual = sess.compat;
    var t: TFunc = .{ .cl = 13, .dl = usual ^ 0x3C };
    try std.testing.expectEqual(@as(isize, 0), testCall(&t, null));
    try std.testing.expectEqual(usual ^ 0x3C, sess.compat);
    osntry.endProgramCleanup();
    try std.testing.expectEqual(usual, sess.compat);
}
