//! Function 248: comm channels, T-functions 34 to 40 (8086 Programmer's Guide, 5).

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
