//! Function 265: a program waits for several things at once, such as TCP
//! connections (`socmgr`), terminals (`ptymgr`) and calls of other machines (`usrsup`).

const std = @import("std");
const hal = @import("hal");
const dspchr = @import("dspchr.zig");
const osntry = @import("osntry.zig");
const ptymgr = @import("ptymgr.zig");
const socmgr = @import("socmgr.zig");
const svcmgr = @import("svcmgr.zig");
const usrsup = @import("usrsup.zig");

pub const enabled = socmgr.enabled or ptymgr.enabled;

pub const MAX_ITEMS: usize = 40;
pub const FOREVER = socmgr.FOREVER;
/// How often to look if the program should end.
const LOOK_TICKS: u64 = 50;

pub const Kind = enum(u8) {
    /// `handle` is one of function 263.
    socket = 1,
    /// `handle` is the number of a session whose terminal the caller holds.
    terminal = 2,
    /// The caller is a service that should stop. No handle.
    stop = 3,
    /// A call from another machine for the caller's module of function 268. No handle.
    call = 4,
    _,
};

/// One of the things to wait for.
pub const Item = extern struct {
    handle: u32,
    kind: Kind,
    want: u8,
    got: u8,
    reserved: u8,
};

comptime {
    if (@sizeOf(Item) != 8) @compileError("Item must be 8 bytes");
}

/// Data, the end of the data, a connection to accept, output of a session, or a
/// request to stop.
pub const READABLE: u8 = 1;
/// Room for data. A new connection is open.
pub const WRITABLE: u8 = 2;
/// The next call returns the reason. Always reported.
pub const FAILED: u8 = 4;
/// The user of the terminal wants to disconnect. Always reported.
pub const LEAVE: u8 = 8;

/// Negative results are those of `socmgr.Fail`.
fn ready(item: *const Item) ?u8 {
    return switch (item.kind) {
        .socket => if (socmgr.enabled) socmgr.ready(item.handle) else null,
        .terminal => if (ptymgr.enabled) ptymgr.ready(item.handle) else null,
        .stop => if (svcmgr.enabled and (svcmgr.ownStatus(false) orelse false)) READABLE else 0,
        .call => if (usrsup.enabled) (if (usrsup.ready() orelse return null) READABLE else 0) else null,
        _ => null,
    };
}

fn setWaited(items: []const Item, on: bool) void {
    for (items) |*item| switch (item.kind) {
        .socket => if (socmgr.enabled) socmgr.setWaited(item.handle, on),
        .terminal => if (ptymgr.enabled) ptymgr.setWaited(item.handle, on),
        .call => if (usrsup.enabled) usrsup.setWaited(on),
        else => {},
    };
}

/// Waits up to `ticks` until one of `count` things is ready. Returns how many are.
pub noinline fn call(block: usize, count: usize, ticks: usize, mem: anytype) osntry.Error!isize {
    const bad: isize = @backingInt(socmgr.Fail.bad_parameter);
    var buf: [MAX_ITEMS]Item = undefined;
    if (count == 0 or count > buf.len) return bad;
    const items = buf[0..count];
    if (!mem.copyFromUser(std.mem.sliceAsBytes(items), block)) return bad;
    for (items) |*item| switch (item.kind) {
        .socket, .terminal, .stop, .call => {},
        _ => return bad,
    };
    const deadline = socmgr.deadlineOf(@truncate(ticks));
    while (true) {
        var n: isize = 0;
        for (items) |*item| {
            const got = ready(item) orelse return @backingInt(socmgr.Fail.not_owner);
            item.got = got & (item.want | FAILED | LEAVE);
            if (item.got != 0) n += 1;
        }
        const now = hal.ticks50Hz();
        if (n > 0 or now >= deadline) {
            return if (mem.copyToUser(block, std.mem.sliceAsBytes(items))) n else bad;
        }
        setWaited(items, true);
        dspchr.delay(@min(deadline - now, LOOK_TICKS));
        setWaited(items, false);
        try osntry.checkAbort();
    }
}
