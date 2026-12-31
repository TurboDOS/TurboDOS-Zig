//! Function 248: comm channels, T-functions 34 to 40 (8086 Programmer's Guide, 5).
//! Function 270 claims a channel and moves blocks.

const sys = @import("sys.zig");

/// Added to the number of a channel of the server.
pub const REMOTE: u8 = 0x80;

/// The options of a rate code. Its low four bits are the place in `bauds`;
/// the first three differ from the manual. A server's channel goes by the server's table.
pub const CTS_HANDSHAKE: u8 = 0x40;
pub const INPUT_DISABLED: u8 = 0x20;
pub const bauds = [16]u32{ 38400, 57600, 115200, 134, 150, 300, 600, 1200, 1800, 2000, 2400, 3600, 4800, 7200, 9600, 19200 };

pub const RTS: u8 = 0x80;
pub const DTR: u8 = 0x40;
pub const CTS: u8 = 0x80;
pub const DSR: u8 = 0x40;
pub const DCD: u8 = 0x20;
pub const RI: u8 = 0x10;
/// Among the signals: `write` doesn't wait now.
pub const ROOM: u8 = 0x01;

fn call(func: u8, channel: u8, value: u8) u8 {
    return @truncate(sys.ecall(248, @as(usize, func) << 16 | @as(usize, channel) << 8 | value, 0, 0));
}

pub fn hasInput(channel: u8) bool {
    return call(34, channel, 0) != 0;
}

/// Waits for a character. Without an adapter it returns 0 at once.
pub fn read(channel: u8) u8 {
    return call(35, channel, 0);
}

/// Waits for room, but ten seconds at most. After that the character is lost.
pub fn write(channel: u8, char: u8) void {
    _ = call(36, channel, char);
}

/// If the adapter can't do the rate, it keeps the old one: ask `rate`.
pub fn setRate(channel: u8, code: u8) void {
    _ = call(37, channel, code);
}

/// Null: there is no such channel, or no adapter on it.
pub fn rate(channel: u8) ?u8 {
    const code = call(38, channel, 0);
    return if (code == 0xFF) null else code;
}

/// `RTS` and `DTR`.
pub fn setControls(channel: u8, on: u8) void {
    _ = call(39, channel, on);
}

/// `CTS`, `DSR`, `DCD`, `RI` and `ROOM`.
pub fn signals(channel: u8) u8 {
    return call(40, channel, 0);
}

// Function 270: for a program that has a channel for itself, such as `SERIALD`.

pub const Error = error{
    /// The system has no `COMUART` or `COMUSB`.
    NoChannels,
    /// Another program has claimed it.
    Busy,
    NotOwner,
    BadParameter,
    /// There is no port, or its adapter has been taken out.
    Gone,
    NotPrivileged,
};

pub fn describe(err: Error) []const u8 {
    return switch (err) {
        error.NoChannels => "no module COMUART or COMUSB",
        error.Busy => "another program has this port",
        error.NotOwner => "not a port of this program",
        error.BadParameter => "bad parameter",
        error.Gone => "no such port",
        error.NotPrivileged => "privileged users only",
    };
}

fn control(op: u8, channel: u8, buf: usize, len: usize) Error!usize {
    const n: isize = @bitCast(sys.ecall(270, @as(usize, op) << 8 | channel, buf, len));
    return switch (n) {
        -1 => error.NoChannels,
        -2 => error.Busy,
        -3 => error.NotOwner,
        -6 => error.Gone,
        -13 => error.NotPrivileged,
        else => if (n < 0) error.BadParameter else @intCast(n),
    };
}

/// Until `release` or the end of the program, others find no such channel. For
/// privileged users. The port doesn't have to be there yet.
pub fn claim(channel: u8) Error!void {
    _ = try control(1, channel, 0, 0);
}

pub fn release(channel: u8) void {
    _ = control(0, channel, 0, 0) catch {};
}

/// What has come, without waiting. The channel is claimed.
pub fn readBlock(channel: u8, buf: []u8) Error!usize {
    return control(2, channel, @intFromPtr(buf.ptr), buf.len);
}

/// As much as there is room for, without waiting. The channel is claimed.
pub fn writeBlock(channel: u8, bytes: []const u8) Error!usize {
    return control(3, channel, @intFromPtr(bytes.ptr), bytes.len);
}

/// How many characters are not on the line yet. The channel is claimed.
pub fn unsent(channel: u8) Error!usize {
    return control(5, channel, 0, 0);
}

/// Milliseconds since the start of the system. They begin again after 49 days.
pub fn now() u32 {
    return @truncate(sys.ecall(270, 4 << 8, 0, 0));
}
