//! Functions 242 to 244: IPv4 and ARP frames over the machine's network card.
//!
//! One program at a time can claim the card. It needs a privileged user and a
//! system with the module `NETFRM`. The claim ends with the program.

const sys = @import("sys.zig");

pub const MAX_FRAME: usize = 1514;

pub const Error = error{ NoInterface, Busy, NotOwner, BadParameter, Full, NotPrivileged, NoMemory };

/// `tdos_net_t`, as `Control` in `src/kernel/netfrm.zig`.
pub const Status = extern struct {
    op: u32 = 0,
    /// Milliseconds since the start of the system, in steps of 20.
    ms: u32 = 0,
    mac: [6]u8 = @splat(0),
    owner: u16 = 0,
    received: u16 = 0,
    dropped: u16 = 0,
    sent: u16 = 0,
    reserved: [10]u8 = @splat(0),
};

const Transfer = extern struct {
    buf: usize,
    len: u32,
    wait: u32 = 0,
};

comptime {
    if (@sizeOf(Status) != 32) @compileError("Status must be 32 bytes");
}

fn call(func: usize, block: usize) Error!usize {
    const res: i32 = @truncate(@as(isize, @bitCast(sys.ecall(func, block, 0, 0))));
    return switch (res) {
        -1 => error.NoInterface,
        -2 => error.Busy,
        -3 => error.NotOwner,
        -5 => error.Full,
        -6 => error.NotPrivileged,
        -7 => error.NoMemory,
        else => if (res < 0) error.BadParameter else @intCast(res),
    };
}

fn control(op: u32) Error!Status {
    var st: Status = .{ .op = op };
    _ = try call(242, @intFromPtr(&st));
    return st;
}

pub fn status() Error!Status {
    return control(0);
}

pub fn claim() Error!Status {
    return control(1);
}

pub fn release() void {
    _ = control(2) catch {};
}

/// The next frame, or null when none comes within `wait` ticks of 20 ms (at
/// most 50).
pub fn receive(buf: *[MAX_FRAME]u8, wait: u32) Error!?[]u8 {
    var io: Transfer = .{ .buf = @intFromPtr(buf), .len = MAX_FRAME, .wait = wait };
    const len = try call(243, @intFromPtr(&io));
    return if (len == 0) null else buf[0..len];
}

/// The card's own address always replaces the source address of the frame.
pub fn send(frame: []const u8) Error!void {
    var io: Transfer = .{ .buf = @intFromPtr(frame.ptr), .len = @intCast(frame.len) };
    _ = try call(244, @intFromPtr(&io));
}
