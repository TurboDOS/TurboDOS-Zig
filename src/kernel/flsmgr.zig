//! T-41 module `"FLASHIO "`: the flash that the hardware starts from (`FLSPAN`), for
//! the command `FPGAUPD`.
//!
//! Base + 0, what there is. Record: `Info`.
//! Base + 1, reads. Base + 2, writes an image from address 0 on, for privileged users.
//! Record of both: `Request`.
//!
//! The image is written by one call, because half of one doesn't start: the program
//! can't be stopped meanwhile, and `SHUTDOWN` waits for its end. Blocks that are the
//! same already are left alone, and each other one is read back.

const std = @import("std");
const hal = @import("hal");
const conmgr = @import("conmgr.zig");
const dspchr = @import("dspchr.zig");
const netreq = @import("netreq.zig");
const osntry = @import("osntry.zig");

pub const enabled = hal.has_flash;
pub const NAME = "FLASHIO ";
pub const MODULE_BASE: u8 = 80;

pub const DONE: u8 = 0;
/// The chip didn't take it. What is in the flash now doesn't start.
pub const FAILED: u8 = 5;
pub const NORMAL_USER: u8 = 6;
const NO_FUNCTION: u8 = 0xFF;

/// The size of the chip, and the part of it for the image.
const SIZE = 0x100000;
const IMAGE = 0xC0000;

pub const Info = extern struct {
    size: u32 align(1) = SIZE,
    image: u32 align(1) = IMAGE,
    block: u32 align(1) = hal.flash.BLOCK,
    rsvd: [116]u8 = @splat(0),
};

pub const Request = extern struct {
    addr: u32 align(1) = 0,
    len: u32 align(1) = 0,
    data_ptr: usize align(1) = 0,
    rsvd: [120 - @sizeOf(usize)]u8 = @splat(0),
};

comptime {
    if (@sizeOf(Info) != 128 or @sizeOf(Request) != 128) @compileError("T-41 records have 128 bytes");
}

var mutex: dspchr.Semaphore = .init(1);
/// The process that writes waits here until the chip is ready.
var ready: dspchr.Semaphore = .init(0);
var give_up: u64 = 0;
var page: [hal.flash.PAGE]u8 align(4) = undefined;
var there: [hal.flash.PAGE]u8 align(4) = undefined;

/// Until nobody writes, and nobody can start to. For the end of the system.
pub fn stop() void {
    if (enabled) mutex.wait();
}

pub fn call(function: u8, record: *[128]u8, mem: osntry.UserMem) netreq.Error!u8 {
    if (!hal.flash.isAvailable()) return NO_FUNCTION;
    if (function == 0) {
        record.* = std.mem.asBytes(&Info{}).*;
        return DONE;
    }
    const r = std.mem.bytesToValue(Request, record);
    if (r.len == 0 or r.len % hal.flash.PAGE != 0 or r.addr % hal.flash.PAGE != 0) return NO_FUNCTION;
    if (r.addr >= SIZE or r.len > SIZE - r.addr or !mem.isValidUserRange(r.data_ptr, r.len)) return NO_FUNCTION;
    if (function == 1) {
        mutex.wait();
        defer mutex.signal();
        var at: u32 = 0;
        while (at < r.len) : (at += hal.flash.PAGE) {
            hal.flash.read(r.addr + at, &page);
            if (!mem.copyToUser(r.data_ptr + at, &page)) return NO_FUNCTION;
        }
        return DONE;
    }
    if (function != 2 or r.addr != 0 or r.len != IMAGE) return NO_FUNCTION;
    if (!(try netreq.currentSession()).privileged) return NORMAL_USER;
    // At least the start of a design for an FPGA
    if (!mem.copyFromUser(&page, r.data_ptr) or std.mem.indexOf(u8, page[0..64], "\xAA\x99\x55\x66") == null) return NO_FUNCTION;
    mutex.wait();
    defer mutex.signal();
    hal.flash.allowChanges(true);
    defer hal.flash.allowChanges(false);
    var block: u32 = 0;
    while (block < IMAGE) : (block += hal.flash.BLOCK) {
        var tries: u8 = 0;
        while (!isSame(block, r.data_ptr, mem)) : (tries += 1) {
            if (tries == 3 or !writeBlock(block, r.data_ptr, mem)) return FAILED;
        }
        conmgr.writeByte('.');
    }
    return DONE;
}

fn isSame(block: u32, user: usize, mem: osntry.UserMem) bool {
    var at = block;
    while (at < block + hal.flash.BLOCK) : (at += hal.flash.PAGE) {
        if (at % 0x2000 == 0) dspchr.delay(0);
        hal.flash.read(at, &there);
        if (!mem.copyFromUser(&page, user + at) or !std.mem.eql(u8, &page, &there)) return false;
    }
    return true;
}

fn writeBlock(block: u32, user: usize, mem: osntry.UserMem) bool {
    if (!hal.flash.erase(block)) return false;
    // A second or so
    var ticks: u16 = 0;
    while (hal.flash.isBusy()) : (ticks += 1) {
        if (ticks > 10 * 50) return false;
        dspchr.delay(1);
    }
    var at = block;
    while (at < block + hal.flash.BLOCK) : (at += hal.flash.PAGE) {
        if (!mem.copyFromUser(&page, user + at)) return false;
        if (!hal.flash.program(at, &page)) return false;
        waitProgram() catch dspchr.delay(2);
    }
    return true;
}

/// A page takes a millisecond or two: less than a tick, so a poll routine looks.
fn waitProgram() !void {
    give_up = hal.ticks50Hz() + 50;
    try dspchr.linkPoll(poll, 0);
    ready.wait();
}

fn poll(_: usize) void {
    if (hal.flash.isBusy() and hal.ticks50Hz() < give_up) return;
    dspchr.unlinkPoll(poll, 0);
    ready.signal();
}
