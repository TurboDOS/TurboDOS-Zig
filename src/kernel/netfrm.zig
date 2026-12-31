//! IPv4 and ARP frames for one program (`NETFRM`): functions 242 to 244.
//!
//! The calls, the blocks and the results are those of TurboDOS 86 PC SMP
//! (`pcsmp/PROGRAMMERS_GUIDE_386.md`, "Functions 242-244"). The program shares
//! the network card and its address with the tdfsd link, and sees no link
//! frames. The claim ends with the program, however it ends.
//!
//! The link's worker process hands in frames, and the kernel is not preempted,
//! so nothing here needs a lock.

const std = @import("std");
const builtin = @import("builtin");
const build_options = if (builtin.is_test) struct {
    pub const has_netfrm = true;
} else @import("build_options");
const hal = if (builtin.is_test) TestHal else @import("hal");
const dspchr = if (builtin.is_test) TestDspchr else @import("dspchr.zig");
const memmgr = if (builtin.is_test) TestMem else @import("memmgr.zig");

pub const enabled = build_options.has_netfrm;

/// The longest frame: 1500 bytes and the Ethernet header.
pub const MAX_FRAME: usize = 1514;
const MIN_FRAME: usize = 60;
const HEADER: usize = 14;
/// Frames that wait for the program. The next one is lost.
const SLOTS: usize = 64;
const RING_PAGES: usize = SLOTS * @sizeOf(Slot) / memmgr.PAGE_SIZE;
/// Transmit buffers of the card that are left to the tdfsd link.
const LINK_RESERVE: usize = 4;
/// The longest wait for a frame, in ticks of 20 ms.
const MAX_WAIT: u32 = 50;

pub const Result = enum(i32) {
    ok = 0,
    no_interface = -1,
    busy = -2,
    not_owner = -3,
    bad_parameter = -4,
    full = -5,
    /// Not in PC SMP: only privileged users may claim the card.
    not_privileged = -6,
    no_memory = -7,

    pub fn value(self: Result) isize {
        return @backingInt(self);
    }
};

pub const Operation = enum(u32) { status = 0, claim = 1, release = 2, _ };

/// `tdos_net_t`
pub const Control = extern struct {
    op: Operation = .status,
    ms: u32 = 0,
    mac: [6]u8 = @splat(0),
    /// The process that has the interface, or 0.
    owner: u16 = 0,
    received: u16 = 0,
    dropped: u16 = 0,
    sent: u16 = 0,
    reserved: [10]u8 = @splat(0),
};

/// `tdos_netio_t`
pub const Transfer = extern struct {
    buf: usize = 0,
    len: u32 = 0,
    /// 243 only: the most ticks to wait for a frame.
    wait: u32 = 0,
};

const Slot = extern struct {
    len: u16,
    reserved: u16 = 0,
    data: [2044]u8,
};

comptime {
    if (@sizeOf(Control) != 32) @compileError("Control must be 32 bytes");
    if (@offsetOf(Control, "received") != 16) @compileError("Control.received offset");
    if (@offsetOf(Transfer, "wait") != @sizeOf(usize) + 4) @compileError("Transfer.wait offset");
    if (@sizeOf(Slot) != 2048) @compileError("Slot must be 2048 bytes");
}

var owner: ?*dspchr.Process = null;
var waiting: bool = false;
/// `kick` was called since `clearKick`: the next wait ends at once.
var kicked: bool = false;
var ring: ?[*]Slot = null;
var head: usize = 0;
var count: usize = 0;
var received: u16 = 0;
var dropped: u16 = 0;
var sent: u16 = 0;

fn isIp(frame: []const u8) bool {
    return frame[12] == 0x08 and (frame[13] == 0x00 or frame[13] == 0x06);
}

/// Every frame that the card receives, from the link's worker process.
pub fn onFrame(frame: []const u8) void {
    const slots = ring orelse return;
    if (frame.len < HEADER or frame.len > MAX_FRAME or !isIp(frame)) return;
    const mac = hal.linkMac();
    const broadcast: [6]u8 = @splat(0xFF);
    if (!std.mem.eql(u8, frame[0..6], &mac) and !std.mem.eql(u8, frame[0..6], &broadcast)) return;
    if (count == SLOTS) {
        dropped +%= 1;
        return;
    }
    const slot = &slots[(head + count) % SLOTS];
    slot.len = @intCast(frame.len);
    @memcpy(slot.data[0..frame.len], frame);
    count += 1;
    received +%= 1;
    if (waiting) if (owner) |p| dspchr.wakeDelayed(p);
}

/// Function 242.
pub fn control(ctl: *Control, privileged: bool) Result {
    if (!hal.linkAvailable()) return .no_interface;
    const me = dspchr.currentProcess() orelse return .no_interface;
    var result: Result = .ok;
    switch (ctl.op) {
        .status => {},
        .claim => if (owner == null) {
            result = claim(me, privileged);
        } else if (owner != me) {
            result = .busy;
        },
        .release => release(),
        _ => return .bad_parameter,
    }
    ctl.* = .{
        .op = ctl.op,
        .ms = @truncate(hal.ticks50Hz() * 20),
        .mac = hal.linkMac(),
        .owner = if (owner) |p| p.id else 0,
        .received = received,
        .dropped = dropped,
        .sent = sent,
    };
    return result;
}

fn claim(me: *dspchr.Process, privileged: bool) Result {
    if (!privileged) return .not_privileged;
    const pages = memmgr.allocPages(RING_PAGES) orelse return .no_memory;
    ring = @ptrCast(@alignCast(pages));
    head = 0;
    count = 0;
    kicked = false;
    owner = me;
    return .ok;
}

/// Gives the interface back, if the current process has it. Also called at the
/// end of every program.
pub fn release() void {
    if (owner == null or owner != dspchr.currentProcess()) return;
    owner = null;
    waiting = false;
    if (ring) |r| memmgr.freePages(@ptrCast(@alignCast(r)), RING_PAGES);
    ring = null;
    count = 0;
}

pub fn isOwner() bool {
    return owner != null and owner == dspchr.currentProcess();
}

/// The owner has something else to do than to wait for frames (`socmgr`).
pub fn kick() void {
    kicked = true;
    if (waiting) if (owner) |p| dspchr.wakeDelayed(p);
}

pub fn clearKick() void {
    kicked = false;
}

/// Function 243: the next frame, or null. It is valid until `drop`. The caller
/// has checked `isOwner`, and has to look for an abort after a wait.
pub fn next(wait: u32) ?[]const u8 {
    if (count == 0 and wait > 0 and !kicked) {
        waiting = true;
        dspchr.delay(@min(wait, MAX_WAIT));
        waiting = false;
    }
    if (count == 0) return null;
    const slot = &ring.?[head];
    return slot.data[0..slot.len];
}

/// Takes the frame of `next` out of the ring.
pub fn drop() void {
    head = (head + 1) % SLOTS;
    count -= 1;
}

/// Function 244: sends `len` bytes of `frame`. It gets our own address as its
/// source, and zeros up to the shortest length.
pub fn send(frame: *[MAX_FRAME]u8, len: usize) Result {
    if (len < HEADER or len > MAX_FRAME or !isIp(frame)) return .bad_parameter;
    if (hal.linkTransmitRoom() <= LINK_RESERVE) return .full;
    frame[6..12].* = hal.linkMac();
    if (len < MIN_FRAME) @memset(frame[len..MIN_FRAME], 0);
    if (!hal.linkSend(frame[0..@max(len, MIN_FRAME)])) return .full;
    sent +%= 1;
    return .ok;
}

// --- Host unit tests ---

const TestHal = struct {
    const MAC: [6]u8 = .{ 0x52, 0x54, 0, 0, 0, 1 };
    var room: usize = 16;
    var last: [MAX_FRAME]u8 = undefined;
    var last_len: usize = 0;

    pub fn linkAvailable() bool {
        return true;
    }
    pub fn linkMac() [6]u8 {
        return MAC;
    }
    pub fn linkTransmitRoom() usize {
        return room;
    }
    pub fn linkSend(frame: []const u8) bool {
        @memcpy(last[0..frame.len], frame);
        last_len = frame.len;
        return true;
    }
    pub fn ticks50Hz() u64 {
        return 3;
    }
};

const TestDspchr = struct {
    pub const Process = struct { id: u8 };
    var procs = [_]Process{ .{ .id = 5 }, .{ .id = 6 } };
    var current: usize = 0;
    /// What the link worker does while the program waits.
    var arriving: ?[]const u8 = null;
    var woken: bool = false;

    pub fn currentProcess() ?*Process {
        return &procs[current];
    }
    pub fn wakeDelayed(p: *Process) void {
        woken = p == &procs[current];
    }
    pub fn delay(_: u64) void {
        if (arriving) |f| onFrame(f);
        arriving = null;
    }
};

const TestMem = struct {
    pub const PAGE_SIZE: usize = 4096;
    var mem: [SLOTS * @sizeOf(Slot)]u8 align(PAGE_SIZE) = undefined;
    var used: usize = 0;

    pub fn allocPages(n: usize) ?[*]align(PAGE_SIZE) u8 {
        used += n;
        return &mem;
    }
    pub fn freePages(_: [*]align(PAGE_SIZE) u8, n: usize) void {
        used -= n;
    }
};

fn testFrame(dst: [6]u8, kind: u8, comptime len: usize) [len]u8 {
    var f: [len]u8 = @splat(0xEE);
    f[0..6].* = dst;
    f[12] = 0x08;
    f[13] = kind;
    return f;
}

test "one program claims the card, and gets only its frames" {
    const expect = std.testing.expect;
    const mine = testFrame(TestHal.MAC, 0x00, 1514);
    var ctl: Control = .{ .op = .claim };
    onFrame(&mine); // nobody has claimed it
    try expect(control(&ctl, false) == .not_privileged);
    try expect(control(&ctl, true) == .ok and ctl.owner == 5 and ctl.ms == 60 and ctl.received == 0);
    try expect(control(&ctl, true) == .ok and TestMem.used == RING_PAGES); // twice is fine
    ctl.op = @fromBackingInt(@intCast(3));
    try expect(control(&ctl, true) == .bad_parameter);

    try expect(next(0) == null);
    onFrame(&testFrame(.{ 0x52, 0x54, 0, 0, 0, 2 }, 0x00, 60)); // for another machine
    onFrame(&testFrame(TestHal.MAC, 0xB5, 60)); // another protocol
    onFrame(mine[0..13]);
    try expect(next(0) == null);
    TestDspchr.arriving = &mine;
    try std.testing.expectEqualSlices(u8, &mine, next(1).?);
    try expect(TestDspchr.woken);
    drop();
    onFrame(&testFrame(@splat(0xFF), 0x06, 60));
    try expect(next(0).?.len == 60);
    drop();

    // A full ring loses the newest frames and keeps the order.
    for (0..SLOTS + 3) |i| {
        var f = testFrame(TestHal.MAC, 0x00, 60);
        f[20] = @intCast(i);
        onFrame(&f);
    }
    for (0..SLOTS) |i| {
        try expect(next(0).?[20] == i);
        drop();
    }
    try expect(next(0) == null);

    // Another program can neither claim nor end the claim.
    TestDspchr.current = 1;
    ctl.op = .claim;
    try expect(control(&ctl, true) == .busy and ctl.owner == 5 and ctl.dropped == 3);
    release();
    try expect(!isOwner() and owner != null);
    TestDspchr.current = 0;
    release();
    try expect(owner == null and TestMem.used == 0);
}

test "a sent frame gets our address and zeros at its end" {
    const expect = std.testing.expect;
    var f: [MAX_FRAME]u8 = @splat(0xEE);
    f[12..14].* = .{ 0x88, 0xB5 };
    try expect(send(&f, 60) == .bad_parameter); // no link frames
    f[12..14].* = .{ 0x08, 0x06 };
    try expect(send(&f, 13) == .bad_parameter and send(&f, MAX_FRAME + 1) == .bad_parameter);
    try expect(send(&f, 42) == .ok and TestHal.last_len == 60);
    try std.testing.expectEqualSlices(u8, &TestHal.MAC, TestHal.last[6..12]);
    try expect(TestHal.last[41] == 0xEE and TestHal.last[42] == 0 and TestHal.last[59] == 0);
    TestHal.room = LINK_RESERVE;
    try expect(send(&f, 42) == .full);
}
