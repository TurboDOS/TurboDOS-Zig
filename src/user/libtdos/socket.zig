//! Functions 263 and 265: TCP connections. `TCPIP` must run, on a system with
//! the module `SOCMGR`.
//!
//! All sockets of a program are closed when it ends. When `TCPIP` ends, every
//! call fails with `Reset` or `NoNetwork`: close the socket and start again.

const std = @import("std");
const sys = @import("sys.zig");

pub const Address = [4]u8;
pub const FOREVER: u32 = 0xFFFF_FFFF;
/// The longest list for `wait`.
pub const MAX_WAIT_ITEMS: usize = 40;

pub const Error = error{
    /// `TCPIP` does not run.
    NoNetwork,
    /// Not a socket of this program.
    NotOwner,
    BadParameter,
    /// Nothing within the time given.
    Again,
    NotPrivileged,
    NoMemory,
    PortInUse,
    /// The connection ended in the middle.
    Reset,
    Refused,
    TimedOut,
    TooMany,
};

pub fn describe(err: Error) []const u8 {
    return switch (err) {
        error.NoNetwork => "TCPIP does not run",
        error.NotOwner => "not a socket of this program",
        error.BadParameter => "bad parameter",
        error.Again => "nothing yet",
        error.NotPrivileged => "privileged users only",
        error.NoMemory => "not enough memory",
        error.PortInUse => "the port is in use",
        error.Reset => "the connection was reset",
        error.Refused => "connection refused",
        error.TimedOut => "no answer",
        error.TooMany => "too many connections",
    };
}

/// `Request` in `src/kernel/socmgr.zig`.
const Request = extern struct {
    op: u16,
    port: u16 = 0,
    addr: Address = @splat(0),
    handle: u32 = 0,
    len: u32 = 0,
    buf: usize = 0,
    wait: u32 = 0,
    reserved: u32 = 0,
};

/// A result of functions 263 to 265.
pub fn check(res: usize) Error!u31 {
    const n: i32 = @truncate(@as(isize, @bitCast(res)));
    return switch (n) {
        -1 => error.NoNetwork,
        -3 => error.NotOwner,
        -5 => error.Again,
        -6 => error.NotPrivileged,
        -7 => error.NoMemory,
        -8 => error.PortInUse,
        -9 => error.Reset,
        -10 => error.Refused,
        -11 => error.TimedOut,
        -12 => error.TooMany,
        else => if (n < 0) error.BadParameter else @intCast(n),
    };
}

fn call(req: *Request) Error!u31 {
    return check(sys.ecall(263, @intFromPtr(req), 0, 0));
}

/// This machine's address.
pub fn localAddress() Error!Address {
    var req: Request = .{ .op = 0x0300 };
    _ = try call(&req);
    return req.addr;
}

pub const Peer = struct { addr: Address, port: u16 };

pub const Socket = struct {
    handle: u32,

    /// Takes connections to `port`. Ports below 1024 are for privileged users. At
    /// most `backlog` (up to 16) connections wait for `accept`.
    pub fn listen(port: u16, backlog: u32) Error!Socket {
        var req: Request = .{ .op = 0x0301, .port = port, .len = backlog };
        return .{ .handle = try call(&req) };
    }

    /// Starts a connection and returns at once. It is open when `wait` reports
    /// `writable`. `send` and `receive` also wait for that.
    pub fn connect(addr: Address, port: u16) Error!Socket {
        var req: Request = .{ .op = 0x0303, .port = port, .addr = addr };
        return .{ .handle = try call(&req) };
    }

    /// The next connection of a listener. `ticks` of 20 ms is the longest wait.
    pub fn accept(self: Socket, ticks: u32, peer: ?*Peer) Error!Socket {
        var req: Request = .{ .op = 0x0302, .handle = self.handle, .wait = ticks };
        const handle = try call(&req);
        if (peer) |p| p.* = .{ .addr = req.addr, .port = req.port };
        return .{ .handle = handle };
    }

    /// Sends as much of `data` as there is room for, at least one byte.
    pub fn send(self: Socket, data: []const u8, ticks: u32) Error!usize {
        var req: Request = .{
            .op = 0x0304,
            .handle = self.handle,
            .buf = @intFromPtr(data.ptr),
            .len = std.math.lossyCast(u32, data.len),
            .wait = ticks,
        };
        return try call(&req);
    }

    /// What has come, at least one byte. 0 when the other side sends no more.
    pub fn receive(self: Socket, buf: []u8, ticks: u32) Error!usize {
        var req: Request = .{
            .op = 0x0305,
            .handle = self.handle,
            .buf = @intFromPtr(buf.ptr),
            .len = std.math.lossyCast(u32, buf.len),
            .wait = ticks,
        };
        return try call(&req);
    }

    /// Ends the connection after what was sent has arrived.
    pub fn close(self: Socket) void {
        var req: Request = .{ .op = 0x0306, .handle = self.handle };
        _ = call(&req) catch {};
    }

    /// Ends the connection at once: the other side sees an error.
    pub fn abort(self: Socket) void {
        var req: Request = .{ .op = 0x0307, .handle = self.handle };
        _ = call(&req) catch {};
    }
};

pub const Events = packed struct(u8) {
    /// Data, the end of the data, or a connection to accept.
    readable: bool = false,
    writable: bool = false,
    /// Reported also when it is not wanted. The next call says what it is.
    failed: bool = false,
    reserved: u5 = 0,

    pub fn any(self: Events) bool {
        return @as(u8, @bitCast(self)) != 0;
    }
};

/// `WaitItem` in `src/kernel/socmgr.zig`.
pub const WaitItem = extern struct {
    handle: u32,
    kind: u8 = 1,
    want: Events,
    got: Events = .{},
    reserved: u8 = 0,

    pub fn of(s: Socket, want: Events) WaitItem {
        return .{ .handle = s.handle, .want = want };
    }
};

/// Waits up to `ticks` until something in `items` is ready, and sets `got` in
/// each. Returns how many are.
pub fn wait(items: []WaitItem, ticks: u32) Error!usize {
    return try check(sys.ecall(265, @intFromPtr(items.ptr), items.len, ticks));
}

comptime {
    if (@sizeOf(WaitItem) != 8) @compileError("WaitItem must be 8 bytes");
}
