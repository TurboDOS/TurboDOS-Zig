//! What all drivers for comm channels share (`COMUART`, `COMUSB`): the state that
//! the kernel sees, and the rate codes of T-37.

/// The codes of T-37. As is usual, 0 to 2 are fast rates; the manual has 50, 75
/// and 110 there. 134.5 baud is 134 here.
pub const bauds = [16]u32{ 38400, 57600, 115200, 134, 150, 300, 600, 1200, 1800, 2000, 2400, 3600, 4800, 7200, 9600, 19200 };
pub const RATE_9600 = 14;
/// Options of T-37. Attention is for consoles, and only kept here.
pub const RATE_CTS = 0x40;
pub const RATE_NO_INPUT = 0x20;
pub const RATE_UNUSED = 0x10;

pub const State = struct {
    present: bool = false,
    /// The rate and the signals are what was asked for last.
    settled: bool = true,
    input: bool = false,
    room: bool = false,
    /// Characters that aren't on the line yet.
    unsent: usize = 0,
    rate: u8 = RATE_9600,
    /// As T-40 has them.
    signals: u8 = 0,
};

pub fn Ring(comptime size: usize) type {
    return struct {
        data: [size]u8 = undefined,
        /// They count on; the place is the remainder.
        read: usize = 0,
        written: usize = 0,

        const Self = @This();

        pub fn len(r: *const Self) usize {
            return r.written -% r.read;
        }

        pub fn room(r: *const Self) usize {
            return size - r.len();
        }

        pub fn put(r: *Self, byte: u8) void {
            r.data[r.written % size] = byte;
            r.written +%= 1;
        }

        pub fn get(r: *Self) u8 {
            defer r.read +%= 1;
            return r.data[r.read % size];
        }
    };
}
