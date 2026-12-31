//! Function 265: waits for several things at once: sockets, terminals, calls
//! from other machines, serial ports, and the request to stop a service.

const std = @import("std");
const sys = @import("sys.zig");
const socket = @import("socket.zig");
const terminal = @import("terminal.zig");

pub const FOREVER: u32 = 0xFFFF_FFFF;
/// The longest list.
pub const MAX_ITEMS: usize = 40;

pub const Events = packed struct(u8) {
    /// Data, the end of the data, a connection to accept, or output of a session.
    readable: bool = false,
    writable: bool = false,
    /// Reported also when it is not wanted. The next call says what it is.
    failed: bool = false,
    /// The user of the terminal wants to disconnect (Ctrl-S D). Always reported.
    leave: bool = false,
    reserved: u4 = 0,

    pub fn any(self: Events) bool {
        return @as(u8, @bitCast(self)) != 0;
    }
};

/// `Item` in `src/kernel/waitmgr.zig`.
pub const Item = extern struct {
    handle: u32 = 0,
    kind: u8,
    want: Events,
    got: Events = .{},
    reserved: u8 = 0,

    /// `readable` when this program is a service and should stop. After that,
    /// `service.shouldStop()` also says so.
    pub const stop: Item = .{ .kind = 3, .want = .{ .readable = true } };

    /// `readable` when another machine calls this program (`calls`).
    pub const call: Item = .{ .kind = 4, .want = .{ .readable = true } };

    /// Comm channels that this program has claimed: bit n of `mask` is channel n. One that
    /// is taken out is not reported.
    pub fn ofChannels(mask: u32, want: Events) Item {
        return .{ .handle = mask, .kind = 5, .want = want };
    }

    pub fn ofSocket(s: socket.Socket, want: Events) Item {
        return .{ .handle = s.handle, .kind = 1, .want = want };
    }

    pub fn ofTerminal(t: terminal.Terminal, want: Events) Item {
        return .{ .handle = t.number, .kind = 2, .want = want };
    }
};

/// Waits up to `ticks` of 20 ms until something in `items` is ready, and sets
/// `got` in each. Returns how many are.
pub fn wait(items: []Item, ticks: u32) socket.Error!usize {
    return try socket.check(sys.ecall(265, @intFromPtr(items.ptr), items.len, ticks));
}

comptime {
    if (@sizeOf(Item) != 8) @compileError("Item must be 8 bytes");
}
