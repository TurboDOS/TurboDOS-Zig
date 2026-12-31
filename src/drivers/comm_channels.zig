//! The ports for comm channels of a board, with the drivers in the `.GEN` file. A port is
//! an entry of `COMAST` (`sysgen_par.zig`).

const build_options = @import("build_options");
const comm = @import("comm.zig");
const uart = @import("uart_comm.zig");
const usb = @import("usb_serial.zig");

pub const State = comm.State;

const Driver = enum(u4) { none = 0, comuart = 1, comusb = 2, _ };

fn driverOf(port: u8) Driver {
    const driver: Driver = @fromBackingInt(@as(u4, @truncate(port >> 4)));
    return switch (driver) {
        .comuart => if (build_options.has_comuart) driver else .none,
        .comusb => if (build_options.has_comusb) driver else .none,
        else => .none,
    };
}

pub fn state(port: u8) State {
    return switch (driverOf(port)) {
        .comuart => uart.state(port & 0x0F),
        .comusb => usb.state(port & 0x0F),
        else => .{},
    };
}

pub fn read(port: u8) ?u8 {
    return switch (driverOf(port)) {
        .comuart => uart.read(port & 0x0F),
        .comusb => usb.read(port & 0x0F),
        else => null,
    };
}

pub fn write(port: u8, byte: u8) bool {
    return switch (driverOf(port)) {
        .comuart => uart.write(port & 0x0F, byte),
        .comusb => usb.write(port & 0x0F, byte),
        else => false,
    };
}

pub fn setRate(port: u8, rate: u8) void {
    switch (driverOf(port)) {
        .comuart => uart.setRate(port & 0x0F, rate),
        .comusb => usb.setRate(port & 0x0F, rate),
        else => {},
    }
}

pub fn setControls(port: u8, controls: u8) void {
    switch (driverOf(port)) {
        .comuart => uart.setControls(port & 0x0F, controls),
        .comusb => usb.setControls(port & 0x0F, controls),
        else => {},
    }
}

/// `USBCOM`: only a system with `COMUSB` has use for it.
pub fn setPlaces(places: [usb.CHANNELS]u16) void {
    if (build_options.has_comusb) usb.setPlaces(places);
}
