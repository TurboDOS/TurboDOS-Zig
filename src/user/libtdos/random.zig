//! Function 267: random numbers that nobody can guess, for keys and the like. On a
//! system with `RNDMGR`.

const sys = @import("sys.zig");

pub const Error = error{
    /// The system has no source of random numbers, or its first ones have not come yet.
    NoRandomNumbers,
};

/// Fills `out` with random bytes.
pub fn fill(out: []u8) Error!void {
    var rest = out;
    while (rest.len > 0) {
        const n = @min(rest.len, 256);
        if (sys.ecall(267, @intFromPtr(rest.ptr), n, 0) != 0) return error.NoRandomNumbers;
        rest = rest[n..];
    }
}
