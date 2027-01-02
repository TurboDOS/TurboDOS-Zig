//! What differs between USB serial adapters, for `usb_serial.zig`: how to tell a
//! chip, set its line, and read its modem signals. All functions with a `Port`
//! run in the process of the USB bus.
//!
//! Sources: USB CDC 1.2 and PSTN 1.2 for CDC-ACM; Silicon Labs AN571 for CP210x;
//! FTDI AN232B-05 for the divisors of FTDI's chips. The makers of the others
//! publish no description of their requests, so those (also the rest of FTDI's)
//! were looked up in FreeBSD's drivers uftdi, uchcom and uplcom (BSD licence).

const std = @import("std");
const usb = @import("usb_bus.zig");

/// As T-39 has them.
pub const RTS: u8 = 0x80;
pub const DTR: u8 = 0x40;
/// As T-40 has them.
pub const CTS: u8 = 0x80;
pub const DSR: u8 = 0x40;
pub const DCD: u8 = 0x20;
pub const RI: u8 = 0x10;

/// Always 8 data bits, no parity and 1 stop bit.
pub const Line = struct {
    baud: u32,
    /// Send only while CTS is on.
    cts: bool = false,
    /// RTS and DTR.
    controls: u8 = RTS | DTR,
};

pub const Endpoints = struct {
    /// Where the control requests go.
    interface: u8 = 0,
    in: u4 = 0,
    in_packet: u11 = 0,
    out: u4 = 0,
    out_packet: u11 = 0,
    /// Modem signals; 0 is none.
    status: u4 = 0,
    status_packet: u11 = 0,
    status_interval: u8 = 0,
};

pub const Port = struct {
    target: usb.Target,
    ends: Endpoints,
    /// The release number of the device, `bcdDevice`.
    release: u16 = 0,
    /// What `start` found out.
    variant: enum { first, hx, hxn } = .first,

    fn write(p: *const Port, kind: u8, req: u8, value: u16, index: u16) usb.Error!void {
        _ = try usb.request(p.target, kind, req, value, index, &.{});
    }
};

pub const Chip = struct {
    /// Bytes with signals at the start of each packet from the device.
    header: u8 = 0,
    /// It can stop sending by itself when CTS goes off.
    cts: bool,
    start: *const fn (p: *Port) usb.Error!void,
    /// `Stalled`: it can't do that.
    set: *const fn (p: *const Port, line: Line) usb.Error!void,
    setControls: *const fn (p: *const Port, line: Line) usb.Error!void,
    /// The signals now, for a chip that doesn't report them.
    signals: ?*const fn (p: *const Port) usb.Error!u8 = null,
    /// From the header, or from what came by interrupt. Null: not in there.
    report: *const fn (data: []const u8) ?u8,
};

/// The chip of a device. `config` has all its descriptors.
pub fn find(vendor: u16, product: u16, config: []const u8) ?struct { *const Chip, Endpoints } {
    const chip: ?*const Chip = switch (vendor) {
        0x0403 => switch (product) {
            // FT232B/R, FT2232, FT4232H, FT232H, FT230X
            0x6001, 0x6010, 0x6011, 0x6014, 0x6015 => &ftdi,
            else => null,
        },
        0x10C4 => switch (product) {
            // CP2101 to CP2104 and CP2102N, CP2105, CP2108
            0xEA60, 0xEA61, 0xEA70, 0xEA71 => &cp210x,
            else => null,
        },
        0x1A86 => switch (product) {
            // CH340, CH341. The newer ones (CH342 to CH344, CH9101 to CH9104) are CDC-ACM.
            0x7523, 0x7522, 0x5523 => &ch341,
            else => null,
        },
        0x4348 => if (product == 0x5523) &ch341 else null,
        0x067B => switch (product) {
            // PL2303, and the types GC, GB, GT, GL, GE and GS
            0x2303, 0x2304, 0x23A3, 0x23B3, 0x23C3, 0x23D3, 0x23E3, 0x23F3 => &pl2303,
            else => null,
        },
        0x0557 => if (product == 0x2008) &pl2303 else null, // ATEN
        else => null,
    };
    if (chip) |c| return .{ c, findPort(config, false) orelse return null };
    return .{ &cdc, findPort(config, true) orelse return null };
}

/// The first port. CDC-ACM has one interface for requests and signals (class 2,
/// subclass 2), and the next one (class 10) for data.
fn findPort(config: []const u8, is_cdc: bool) ?Endpoints {
    var e: Endpoints = .{};
    var here = false;
    var have_control = false;
    var have_in = false;
    var have_out = false;
    var it: usb.Descriptors = .{ .rest = config };
    while (it.next()) |d| {
        if (d[1] == 4 and d.len >= 9) {
            if (have_in and have_out) break;
            const control = d[5] == 2 and d[6] == 2;
            have_in = false;
            have_out = false;
            here = !is_cdc or control or (have_control and d[5] == 10 and d[3] == 0);
            if (control) have_control = true;
            if (if (is_cdc) control else true) e.interface = d[2];
        } else if (here and d[1] == 5 and d.len >= 7) {
            const size = std.mem.readInt(u16, d[4..6], .little) & 0x7FF;
            if (size < 1 or size > 512) continue;
            const number: u4 = @truncate(d[2]);
            const in = d[2] & 0x80 != 0;
            if (d[3] & 3 == 2 and in and !have_in) {
                e.in = number;
                e.in_packet = @intCast(size);
                have_in = true;
            } else if (d[3] & 3 == 2 and !in and !have_out) {
                e.out = number;
                e.out_packet = @intCast(size);
                have_out = true;
            } else if (d[3] & 3 == 3 and in and e.status == 0) {
                e.status = number;
                e.status_packet = @intCast(size);
                e.status_interval = d[6];
            }
        }
    }
    return if (have_in and have_out) e else null;
}

/// In the places of the modem status register of a 16550: CTS, DSR, RI, DCD from
/// bit 4 on. FTDI, CP210x and CH340 have them there too.
fn fromMsr(msr: u8) u8 {
    return (if (msr & 0x10 != 0) CTS else 0) | (if (msr & 0x20 != 0) DSR else 0) |
        (if (msr & 0x40 != 0) RI else 0) | (if (msr & 0x80 != 0) DCD else 0);
}

// CDC-ACM

const cdc: Chip = .{ .cts = false, .start = cdcStart, .set = cdcSet, .setControls = cdcControls, .report = cdcReport };

fn cdcStart(_: *Port) usb.Error!void {}

fn setLineCoding(p: *const Port, baud: u32) usb.Error!void {
    var coding: [7]u8 = .{ 0, 0, 0, 0, 0, 0, 8 };
    std.mem.writeInt(u32, coding[0..4], baud, .little);
    _ = try usb.request(p.target, 0x21, 0x20, 0, p.ends.interface, &coding);
}

fn cdcSet(p: *const Port, line: Line) usb.Error!void {
    try setLineCoding(p, line.baud);
}

fn cdcControls(p: *const Port, line: Line) usb.Error!void {
    p.write(0x21, 0x22, cdcBits(line), p.ends.interface) catch |err| {
        // A device without these signals may refuse.
        if (err != error.Stalled) return err;
    };
}

fn cdcBits(line: Line) u16 {
    return @as(u16, @intFromBool(line.controls & DTR != 0)) | @as(u16, @intFromBool(line.controls & RTS != 0)) << 1;
}

/// SERIAL_STATE: 8 bytes, then 2 with the signals, which come alone when the
/// packets have 8. There is no CTS; it is on, so that programs don't wait for it.
fn cdcReport(data: []const u8) ?u8 {
    const state = if (data.len >= 10 and data[0] == 0xA1 and data[1] == 0x20) data[8] else if (data.len == 2) data[0] else return null;
    return CTS | (if (state & 1 != 0) DCD else 0) | (if (state & 2 != 0) DSR else 0) | (if (state & 8 != 0) RI else 0);
}

// Silicon Labs CP210x

const cp210x: Chip = .{ .cts = true, .start = cpStart, .set = cpSet, .setControls = cpControls, .signals = cpSignals, .report = noReport };

fn noReport(_: []const u8) ?u8 {
    return null;
}

fn cpStart(p: *Port) usb.Error!void {
    try p.write(0x41, 0x00, 1, p.ends.interface); // IFC_ENABLE
}

fn cpSet(p: *const Port, line: Line) usb.Error!void {
    var baud: [4]u8 = undefined;
    std.mem.writeInt(u32, &baud, line.baud, .little);
    _ = try usb.request(p.target, 0x41, 0x1E, 0, p.ends.interface, &baud);
    try p.write(0x41, 0x03, 0x0800, p.ends.interface); // SET_LINE_CTL
    try cpControls(p, line);
}

fn cpControls(p: *const Port, line: Line) usb.Error!void {
    var flow: [16]u8 = @splat(0);
    flow[0] = (if (line.controls & DTR != 0) @as(u8, 0x01) else 0) | (if (line.cts) @as(u8, 0x08) else 0);
    flow[4] = if (line.controls & RTS != 0) 0x40 else 0;
    _ = try usb.request(p.target, 0x41, 0x13, 0, p.ends.interface, &flow);
    try p.write(0x41, 0x07, 0x0300 | cdcBits(line), p.ends.interface); // SET_MHS
}

fn cpSignals(p: *const Port) usb.Error!u8 {
    var s: [1]u8 = undefined;
    if (try usb.request(p.target, 0xC1, 0x08, 0, p.ends.interface, &s) != 1) return error.Failed;
    return fromMsr(s[0]);
}

// FTDI

const ftdi: Chip = .{ .header = 2, .cts = true, .start = ftdiStart, .set = ftdiSet, .setControls = ftdiControls, .report = ftdiReport };

/// The chips with more than one port number them from 1.
fn ftdiPort(p: *const Port) u16 {
    return if (ftdiHighIndex(p)) @as(u16, p.ends.interface) + 1 else 0;
}

fn ftdiHighIndex(p: *const Port) bool {
    return switch (p.release) {
        0x500, 0x700, 0x800, 0x900, 0x1000 => true, // FT2232D, FT2232H, FT4232H, FT232H, FT230X
        else => false,
    };
}

fn ftdiStart(p: *Port) usb.Error!void {
    try p.write(0x40, 0, 0, ftdiPort(p));
}

/// The divisor is a number of 14 bits and eighths, which the chip numbers in an
/// order of its own (AN232B-05). Null: too slow, or too fast.
fn ftdiDivisor(clock: u32, baud: u32) ?u32 {
    const eighths = (clock * 8 + baud / 2) / baud;
    if (eighths < 16 or eighths >> 3 > 0x3FFF) return null;
    const order = [8]u32{ 0, 3, 2, 4, 1, 5, 6, 7 };
    return eighths >> 3 | order[eighths & 7] << 14;
}

fn ftdiSet(p: *const Port, line: Line) usb.Error!void {
    const fast = (p.release == 0x700 or p.release == 0x800 or p.release == 0x900) and line.baud >= 1200;
    const divisor = if (fast)
        (ftdiDivisor(12_000_000, line.baud) orelse return error.Stalled) | 1 << 17
    else
        ftdiDivisor(3_000_000, line.baud) orelse return error.Stalled;
    const port = ftdiPort(p);
    const high: u16 = @intCast(divisor >> 16);
    try p.write(0x40, 3, @truncate(divisor), if (ftdiHighIndex(p)) high << 8 | port else high);
    try p.write(0x40, 4, 8, port); // 8 bits, no parity, 1 stop bit
    try p.write(0x40, 2, 0, @as(u16, @intFromBool(line.cts)) << 8 | port);
    try ftdiControls(p, line);
}

fn ftdiControls(p: *const Port, line: Line) usb.Error!void {
    // Not both at once.
    try p.write(0x40, 1, 0x0100 | (cdcBits(line) & 1), ftdiPort(p));
    try p.write(0x40, 1, 0x0200 | (cdcBits(line) & 2), ftdiPort(p));
}

fn ftdiReport(data: []const u8) ?u8 {
    return fromMsr(data[0]);
}

// WCH CH340 and CH341

const ch341: Chip = .{ .cts = false, .start = chStart, .set = chSet, .setControls = chControls, .signals = chSignals, .report = noReport };

fn chStart(p: *Port) usb.Error!void {
    var version: [2]u8 = .{ 0, 0 };
    _ = try usb.request(p.target, 0xC0, 0x5F, 0, 0, &version);
    p.release = version[0];
    try p.write(0x40, 0xA1, 0, 0);
}

fn chSet(p: *const Port, line: Line) usb.Error!void {
    const divisor, const clock: u32 = if (line.baud > 23529)
        .{ @as(u16, 3), 6_000_000 }
    else if (line.baud > 2941)
        .{ @as(u16, 2), 750_000 }
    else if (line.baud > 367)
        .{ @as(u16, 1), 93_750 }
    else
        .{ @as(u16, 0), 11_719 };
    const factor = 256 - clock / line.baud;
    // Receive and send, 8 bits, no parity, 1 stop bit.
    try p.write(0x40, 0xA1, 0xC39C, @as(u16, @intCast(factor)) << 8 | 0x80 | divisor);
    try chControls(p, line);
}

fn chControls(p: *const Port, line: Line) usb.Error!void {
    // On is 0.
    const off: u16 = ~((if (line.controls & DTR != 0) @as(u8, 0x20) else 0) | (if (line.controls & RTS != 0) @as(u8, 0x40) else 0));
    if (p.release >= 0x20) return p.write(0x40, 0xA4, off, 0);
    try p.write(0x40, 0x9A, 0x0606, off << 8 | off);
}

/// It also reports changes by interrupt, but not how the signals are at first.
fn chSignals(p: *const Port) usb.Error!u8 {
    var s: [2]u8 = undefined;
    if (try usb.request(p.target, 0xC0, 0x95, 0x0706, 0, &s) == 0) return error.Failed;
    return fromMsr(~s[0] << 4);
}

// Prolific PL2303

const pl2303: Chip = .{ .cts = true, .start = plStart, .set = plSet, .setControls = plControls, .report = plReport };

fn plStart(p: *Port) usb.Error!void {
    var b: [1]u8 = undefined;
    p.variant = if (p.release == 0x300 or p.release == 0x400 or p.release == 0x500 or p.target.max_packet == 64) .hx else .first;
    if (p.variant == .hx) {
        // The types with a G don't know the old requests.
        _ = usb.request(p.target, 0xC0, 0x01, 0x8080, p.ends.interface, &b) catch |err| {
            if (err != error.Stalled) return err;
            p.variant = .hxn;
        };
    }
    if (p.variant == .hxn) return p.write(0x40, 0x80, 0x07, 0x03);
    try p.write(0x40, 0x01, 0, p.ends.interface);
    if (p.variant == .hx) {
        try p.write(0x40, 0x01, 8, 0);
        try p.write(0x40, 0x01, 9, 0);
    }
    // The meaning of these isn't known. A read is one with an address from 0x8000.
    for ([_][2]u16{
        .{ 0x8484, 0 }, .{ 0x0404, 0 }, .{ 0x8484, 0 }, .{ 0x8383, 0 }, .{ 0x8484, 0 },
        .{ 0x0404, 1 }, .{ 0x8484, 0 }, .{ 0x8383, 0 }, .{ 0, 1 },      .{ 1, 0 },
    }) |step| {
        if (step[0] >= 0x8000) {
            _ = try usb.request(p.target, 0xC0, 0x01, step[0], step[1], &b);
        } else try p.write(0x40, 0x01, step[0], step[1]);
    }
    try p.write(0x40, 0x01, 2, if (p.variant == .hx) 0x44 else 0x24);
}

fn plSet(p: *const Port, line: Line) usb.Error!void {
    // For another rate the older types silently take 9600.
    if (p.variant != .hxn) switch (line.baud) {
        75, 150, 300, 600, 1200, 1800, 2400, 3600, 4800, 7200, 9600, 14400, 19200, 38400, 57600, 115200 => {},
        else => return error.Stalled,
    };
    try setLineCoding(p, line.baud);
    switch (p.variant) {
        .hxn => try p.write(0x40, 0x80, 0x0A, if (line.cts) 0xFA else 0xFF),
        .hx => try p.write(0x40, 0x01, 0, if (line.cts) 0x61 else 0),
        .first => try p.write(0x40, 0x01, 0, if (line.cts) 0x41 else 0),
    }
    try plControls(p, line);
}

fn plControls(p: *const Port, line: Line) usb.Error!void {
    try p.write(0x21, 0x22, cdcBits(line), p.ends.interface);
}

fn plReport(data: []const u8) ?u8 {
    if (data.len < 9) return null;
    const s = data[8];
    return (if (s & 0x80 != 0) CTS else 0) | (if (s & 0x02 != 0) DSR else 0) |
        (if (s & 0x01 != 0) DCD else 0) | (if (s & 0x08 != 0) RI else 0);
}

test "the ports of a CDC-ACM device and of an FTDI chip" {
    const acm = [_]u8{
        9, 2, 67, 0, 2, 1, 0, 0x80, 50,
        9, 4, 0, 0, 1, 2, 2, 1, 0, //
        5, 0x24, 0,    0x10, 1,  4, 0x24, 2, 2, 5, 0x24, 6, 0, 1, //
        7, 5,    0x83, 3,    10, 0, 16,
        9,    4, 1,    0, 2,  10, 0, 0, 0, //
        7,    5, 0x81, 2, 64, 0,  0, 7, 5,
        0x02, 2, 64,   0, 0,
    };
    const chip, const e = find(0x1234, 0x5678, &acm).?;
    try std.testing.expectEqual(&cdc, chip);
    try std.testing.expectEqual(Endpoints{ .interface = 0, .in = 1, .in_packet = 64, .out = 2, .out_packet = 64, .status = 3, .status_packet = 10, .status_interval = 16 }, e);

    const two = [_]u8{
        9,  2,    55,   0,    2,  1,    0,    0x80, 50,
        9,  4,    0,    0,    2,  0xFF, 0xFF, 0xFF, 2,
        7,  5,    0x81, 2,    64, 0,    0,    7,    5,
        2,  2,    64,   0,    0,  9,    4,    1,    0,
        2,  0xFF, 0xFF, 0xFF, 2,  7,    5,    0x83, 2,
        64, 0,    0,    7,    5,  4,    2,    64,   0,
        0,
    };
    const chip2, const e2 = find(0x0403, 0x6010, &two).?;
    try std.testing.expectEqual(&ftdi, chip2);
    try std.testing.expectEqual(Endpoints{ .interface = 0, .in = 1, .in_packet = 64, .out = 2, .out_packet = 64 }, e2);
    // Not a serial adapter.
    try std.testing.expectEqual(null, find(0x1234, 0x5678, &two));
}

test "a CDC-ACM device with two ports, as WCH's CH342" {
    const config = comptime blk: {
        var c: []const u8 = &.{ 9, 2, 141, 0, 4, 1, 0, 0x80, 50 };
        for (0..2) |p| {
            const i = p * 2;
            const e = p * 3;
            c = c ++ [_]u8{ 8, 11, i, 2, 2, 2, 1, 0 } ++ [_]u8{ 9, 4, i, 0, 1, 2, 2, 1, 0 } ++
                [_]u8{ 5, 0x24, 0, 0x10, 1, 5, 0x24, 1, 0, i + 1, 4, 0x24, 2, 2, 5, 0x24, 6, i, i + 1 } ++
                [_]u8{ 7, 5, 0x83 + e, 3, 16, 0, 1 } ++ [_]u8{ 9, 4, i + 1, 0, 2, 10, 0, 0, 0 } ++
                [_]u8{ 7, 5, 2 + e, 2, 64, 0, 0 } ++ [_]u8{ 7, 5, 0x81 + e, 2, 64, 0, 0 };
        }
        break :blk c[0..c.len].*;
    };
    try std.testing.expectEqual(config[2], config.len);
    try std.testing.expect(config.len <= usb.MAX_CONTROL);
    const chip, const e = find(0x1A86, 0x55D2, &config).?;
    try std.testing.expectEqual(&cdc, chip);
    try std.testing.expectEqual(Endpoints{ .interface = 0, .in = 1, .in_packet = 64, .out = 2, .out_packet = 64, .status = 3, .status_packet = 16, .status_interval = 1 }, e);
}

test "FTDI divisors" {
    // From AN232B-05: 9600 is 312.5, 19200 is 156.25, 300 is 10000.
    try std.testing.expectEqual(0x4138, ftdiDivisor(3_000_000, 9600).?);
    try std.testing.expectEqual(0x809C, ftdiDivisor(3_000_000, 19200).?);
    try std.testing.expectEqual(0x2710, ftdiDivisor(3_000_000, 300).?);
    try std.testing.expectEqual(null, ftdiDivisor(3_000_000, 150));
}

test "modem signals" {
    try std.testing.expectEqual(CTS | DCD, ftdiReport(&.{ 0x91, 0x60 }).?);
    try std.testing.expectEqual(DSR | RI, plReport(&.{ 0xA1, 0x20, 0, 0, 0, 0, 2, 0, 0x0A, 0 }).?);
    try std.testing.expectEqual(CTS | DCD | DSR, cdcReport(&.{ 0xA1, 0x20, 0, 0, 0, 0, 2, 0, 3, 0 }).?);
    try std.testing.expectEqual(null, cdcReport(&.{ 0xA1, 0x20, 0, 0, 0, 0, 2, 0 }));
}
