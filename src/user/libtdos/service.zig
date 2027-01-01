//! `T-41 "SVCCTL  "`: the calls of the service manager (`src/kernel/svcmgr.zig`).
//!
//! A program that runs as a service uses two of them: `reportReady` when others
//! can start (option `READY`), and `shouldStop` from time to time, so that it
//! can end by itself when the service is stopped. Both do nothing in a program
//! that was started at the prompt.

const std = @import("std");
const sys = @import("sys.zig");

pub const State = enum(u8) {
    off = 0,
    waiting = 1,
    starting = 2,
    running = 3,
    stopping = 4,
    pausing = 5,
    ended = 6,
    stopped = 7,
    failed = 8,
    _,
};

pub const Entry = extern struct {
    name_buf: [8]u8 = @splat(' '),
    state: State = .off,
    reason: u8 = 0,
    code: u16 align(1) = 0,
    restarts: u8 = 0,
    after: u8 = 0xFF,
    mem_mb: u16 align(1) = 0,
    seconds: u32 align(1) = 0,
    why_buf: [24]u8 = @splat(0),
    command_buf: [84]u8 = @splat(0),

    pub fn name(self: *const Entry) []const u8 {
        return std.mem.trimEnd(u8, &self.name_buf, " ");
    }

    pub fn why(self: *const Entry) []const u8 {
        return std.mem.sliceTo(&self.why_buf, 0);
    }

    pub fn command(self: *const Entry) []const u8 {
        return std.mem.sliceTo(&self.command_buf, 0);
    }
};

comptime {
    if (@sizeOf(Entry) != 128) @compileError("Entry must be 128 bytes");
}

pub const Operation = enum(u8) { start = 0, stop = 1, restart = 2 };
pub const Result = enum(u8) { ok = 0, not_privileged = 1, timeout = 2, already = 3, no_device = 4, none = 0xFF, _ };

/// For `readLog`: the manager's own log.
pub const MANAGER_LOG: u8 = 0xFF;

fn call(func: u8, bh: u8, dx: u16, buf: ?*[128]u8) struct { al: u8, bx: u16 } {
    var req: sys.TdosUserFunc = .{
        .route_ch = 0x00,
        .func_bl = func,
        .arg_bh = bh,
        .dx = dx,
        .buf_ptr = if (buf) |b| @intFromPtr(b) else 0,
    };
    const rc = sys.tdosUserFunc(&req);
    return .{ .al = if (rc >= 0xFFFF) 0xFF else @truncate(req.ax_out), .bx = req.bx_out };
}

fn lookup() ?u8 {
    var buf: [128]u8 = @splat(0);
    @memcpy(buf[0..8], "SVCCTL  ");
    const base = call(0, 0, 0, &buf).al;
    return if (base == 0 or base == 0xFF) null else base;
}

/// The system has a service manager.
pub fn available() bool {
    return lookup() != null;
}

/// The service with this place in the services file, from 0.
pub fn get(index: usize, out: *Entry) bool {
    const base = lookup() orelse return false;
    return call(base, 0, @intCast(index), @ptrCast(out)).al == 0;
}

pub const DriverState = enum(u8) { not_needed = 0, running = 1, failed = 2, off = 3, _ };

/// A driver in a file.
pub const DriverEntry = extern struct {
    name: [8]u8 = @splat(' '),
    version: [8]u8 = @splat(0),
    state: DriverState = .not_needed,
    reserved: u8 = 0,
    vendor: u16 = 0,
    device: u16 = 0,
    reserved2: [2]u8 = @splat(0),
    text: [64]u8 = @splat(0),
    unused: [40]u8 = @splat(0),
};

comptime {
    if (@sizeOf(DriverEntry) != 128) @compileError("DriverEntry must be 128 bytes");
}

/// The driver with this place in the list, from 0.
pub fn getDriver(index: usize, out: *DriverEntry) bool {
    const base = lookup() orelse return false;
    return call(base + 4, 0, @intCast(index), @ptrCast(out)).al == 0;
}

/// The manager looks for a device for it. That can take some seconds.
pub fn startDriver(index: usize) Result {
    const base = lookup() orelse return .none;
    return @enumFromInt(call(base + 5, 0, @intCast(index), null).al);
}

pub fn control(op: Operation, index: usize) Result {
    const base = lookup() orelse return .none;
    return @enumFromInt(call(base + 1, @intFromEnum(op), @intCast(index), null).al);
}

/// Reads up to 123 bytes of a log. `pos` starts at 0 and moves on.
pub fn readLog(index: u8, pos: *u32, buf: *[128]u8) ?[]const u8 {
    const base = lookup() orelse return null;
    std.mem.writeInt(u32, buf[0..4], pos.*, .little);
    if (call(base + 2, index, 0, buf).al != 0) return null;
    pos.* = std.mem.readInt(u32, buf[0..4], .little);
    return buf[5..][0..@min(buf[4], 123)];
}

/// This program is ready for its work: services with `AFTER=` can start.
pub fn reportReady() void {
    const base = lookup() orelse return;
    _ = call(base + 3, 1, 0, null);
}

/// This program was started by the service manager. It has no keyboard then.
pub fn isService() bool {
    const base = lookup() orelse return false;
    return call(base + 3, 0, 0, null).al == 0;
}

/// True when this service is being stopped. A program that has asked once gets
/// five seconds to end by itself, so ask at least every second.
pub fn shouldStop() bool {
    const base = lookup() orelse return false;
    const res = call(base + 3, 0, 0, null);
    return res.al == 0 and res.bx == 1;
}
