//! Function 268: serves calls that other machines make with T-function 41, as a module
//! of the operating system would. On a system with `USRSUP`. `wait.Item.call` waits
//! for one.

const std = @import("std");
const sys = @import("sys.zig");

pub const Error = error{
    /// The system can't do it.
    NoModule,
    /// Another program has this name, or this program has a module already.
    Busy,
    TooMany,
    NotPrivileged,
    Refused,
};

/// `Call` in `src/kernel/usrsup.zig`.
pub const Call = extern struct {
    id: u32 = 0,
    /// Who calls, according to the message: the machine, and the process there.
    /// Nothing on the way checks it.
    node: u16 = 0,
    process: u8 = 0,
    /// The function, from 0 on.
    function: u8 = 0,
    /// Register BH.
    argument: u8 = 0,
    /// Register AL of the answer.
    result: u8 = 0,
    reserved: [6]u8 = @splat(0),
    /// It goes back with the answer.
    record: [128]u8 = @splat(0),

    /// Each call needs one. When this program ends, the others get FF.
    pub fn answer(self: *Call, result: u8) void {
        self.result = result;
        _ = sys.ecall(268, 3, @intFromPtr(self), 0);
    }
};

/// This program is the module `name` now, until it ends.
pub fn provide(name: *const [8]u8, functions: u8) Error!void {
    var block: [9]u8 = undefined;
    block[0..8].* = name.*;
    block[8] = functions;
    return switch (@as(isize, @bitCast(sys.ecall(268, 1, @intFromPtr(&block), 0)))) {
        0 => {},
        -2 => error.Busy,
        -12 => error.TooMany,
        -13 => error.NotPrivileged,
        -1 => error.NoModule,
        else => error.Refused,
    };
}

/// The next call, if there is one.
pub fn next(call: *Call) bool {
    return sys.ecall(268, 2, @intFromPtr(call), 0) == 1;
}

/// Milliseconds since the start of the system. They begin again after 49 days.
pub fn now() u32 {
    var ms: u32 = 0;
    _ = sys.ecall(268, 4, @intFromPtr(&ms), 0);
    return ms;
}

pub fn describe(err: Error) []const u8 {
    return switch (err) {
        error.NoModule => "This system has no USRSUP",
        error.Busy => "It runs already",
        error.TooMany => "Too many programs serve other machines",
        error.NotPrivileged => "Privileged users only",
        error.Refused => "The system refuses",
    };
}

comptime {
    if (@sizeOf(Call) != 144) @compileError("Call must be 144 bytes");
}
