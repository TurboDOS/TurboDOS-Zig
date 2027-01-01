//! Keyboard of a PC on its keyboard controller, the 8042 (`KBDPS2`): PS/2
//! keyboards and the built-in ones of most laptops. The controller turns the
//! keys into scan code set 1; `hid_keys.zig`, which USB keyboards use too,
//! makes characters of them. Callers hold interrupts disabled.

const std = @import("std");
const hid_keys = @import("hid_keys.zig");

pub const Ops = struct {
    in8: *const fn (port: u16) u8,
    out8: *const fn (port: u16, val: u8) void,
    delayUs: *const fn (us: u32) void,
    typed: *const fn (bytes: []const u8) void,
};

const DATA: u16 = 0x60;
const CONTROL: u16 = 0x64; // reads: status, writes: command

const STATUS_OUT_FULL: u8 = 1 << 0;
const STATUS_IN_FULL: u8 = 1 << 1;
const STATUS_AUX: u8 = 1 << 5;

const CMD_READ_CONFIG: u8 = 0x20;
const CMD_WRITE_CONFIG: u8 = 0x60;
const CMD_DISABLE_AUX: u8 = 0xA7;
const CMD_DISABLE_KEYBOARD: u8 = 0xAD;
const CMD_ENABLE_KEYBOARD: u8 = 0xAE;

const CONFIG_KEYBOARD_IRQ: u8 = 1 << 0;
const CONFIG_AUX_IRQ: u8 = 1 << 1;
const CONFIG_KEYBOARD_OFF: u8 = 1 << 4;
const CONFIG_AUX_OFF: u8 = 1 << 5;
const CONFIG_TRANSLATE: u8 = 1 << 6;

const KEYBOARD_SET_LEDS: u8 = 0xED;
const KEYBOARD_ENABLE: u8 = 0xF4;
const REPLY_ACK: u8 = 0xFA;
const REPLY_RESEND: u8 = 0xFE;

/// Scan codes 0x00 to 0x58 as USB key codes, 0 for none.
const plain_codes = [0x59]u8{
    0,    0x29, 0x1E, 0x1F, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2D, 0x2E, 0x2A, 0x2B,
    0x14, 0x1A, 0x08, 0x15, 0x17, 0x1C, 0x18, 0x0C, 0x12, 0x13, 0x2F, 0x30, 0x28, 0xE0, 0x04, 0x16,
    0x07, 0x09, 0x0A, 0x0B, 0x0D, 0x0E, 0x0F, 0x33, 0x34, 0x35, 0xE1, 0x31, 0x1D, 0x1B, 0x06, 0x19,
    0x05, 0x11, 0x10, 0x36, 0x37, 0x38, 0xE5, 0x55, 0xE2, 0x2C, 0x39, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E,
    0x3F, 0x40, 0x41, 0x42, 0x43, 0x53, 0x47, 0x5F, 0x60, 0x61, 0x56, 0x5C, 0x5D, 0x5E, 0x57, 0x59,
    0x5A, 0x5B, 0x62, 0x63, 0,    0,    0x64, 0x44, 0x45,
};

/// The codes after 0xE0.
fn extendedCode(scan: u8) u8 {
    return switch (scan) {
        0x1C => 0x58,
        0x1D => 0xE4,
        0x35 => 0x54,
        0x38 => 0xE6,
        0x47 => 0x4A,
        0x48 => 0x52,
        0x49 => 0x4B,
        0x4B => 0x50,
        0x4D => 0x4F,
        0x4F => 0x4D,
        0x50 => 0x51,
        0x51 => 0x4E,
        0x52 => 0x49,
        0x53 => 0x4C,
        // 0x2A and 0x36 come with the arrow keys and mean nothing.
        else => 0,
    };
}

var ops: Ops = undefined;
var present: bool = false;
var keys: hid_keys.Keys = .{};
/// The report that a USB keyboard would send: modifiers, 0, six keys.
var report: [8]u8 = @splat(0);
var extended: bool = false;
/// Bytes of the Pause key still to come. It has no other use here.
var skip: u8 = 0;
var leds_shown: u8 = 0;
/// The lights have been announced, and go out when the keyboard has agreed.
var leds_wait: bool = false;

/// Waits until the controller takes a byte, at most 20 ms.
fn send(port: u16, val: u8) void {
    for (0..2000) |_| {
        if (ops.in8(CONTROL) & STATUS_IN_FULL == 0) break;
        ops.delayUs(10);
    }
    ops.out8(port, val);
}

/// The next byte, if one comes within 50 ms.
fn receive() ?u8 {
    for (0..5000) |_| {
        if (ops.in8(CONTROL) & STATUS_OUT_FULL != 0) return ops.in8(DATA);
        ops.delayUs(10);
    }
    return null;
}

fn flush() void {
    for (0..64) |_| {
        if (ops.in8(CONTROL) & STATUS_OUT_FULL == 0) return;
        _ = ops.in8(DATA);
        ops.delayUs(10);
    }
}

/// Returns false if there is no keyboard controller.
pub fn init(o: Ops) bool {
    ops = o;
    present = false;
    keys = .{};
    report = @splat(0);
    extended = false;
    skip = 0;
    leds_wait = false;
    if (ops.in8(CONTROL) == 0xFF) return false; // nothing at this address
    // The mouse or TrackPoint shares the data register, and nobody reads it.
    send(CONTROL, CMD_DISABLE_KEYBOARD);
    send(CONTROL, CMD_DISABLE_AUX);
    flush();
    send(CONTROL, CMD_READ_CONFIG);
    var config = receive() orelse return false;
    config |= CONFIG_KEYBOARD_IRQ | CONFIG_TRANSLATE | CONFIG_AUX_OFF;
    config &= ~(CONFIG_AUX_IRQ | CONFIG_KEYBOARD_OFF);
    send(CONTROL, CMD_WRITE_CONFIG);
    send(DATA, config);
    send(CONTROL, CMD_ENABLE_KEYBOARD);
    send(DATA, KEYBOARD_ENABLE);
    _ = receive(); // its answer, if there is a keyboard
    flush();
    present = true;
    leds_shown = 0xFF;
    showLeds();
    return true;
}

fn showLeds() void {
    if (leds_shown == keys.leds() or leds_wait) return;
    leds_wait = true;
    send(DATA, KEYBOARD_SET_LEDS);
}

/// Returns true if there was a byte from the keyboard.
pub fn handleInterrupt() bool {
    if (!present) return false;
    var any = false;
    for (0..32) |_| { // never for ever, whatever the controller says
        const status = ops.in8(CONTROL);
        if (status & STATUS_OUT_FULL == 0) break;
        const b = ops.in8(DATA);
        if (status & STATUS_AUX != 0) continue;
        any = true;
        take(b);
    }
    return any;
}

fn take(b: u8) void {
    if (skip > 0) {
        skip -= 1;
        return;
    }
    switch (b) {
        REPLY_ACK => {
            if (!leds_wait) return;
            leds_wait = false;
            leds_shown = keys.leds();
            // Num Lock and Caps Lock are in other places than on USB.
            send(DATA, (leds_shown & 1) << 1 | (leds_shown & 2) << 1);
            return;
        },
        REPLY_RESEND => {
            // It has no lights. Try again when they change.
            leds_wait = false;
            leds_shown = keys.leds();
            return;
        },
        0xE0 => {
            extended = true;
            return;
        },
        0xE1 => {
            skip = 2; // Pause sends E1 1D 45 E1 9D C5
            return;
        },
        else => {},
    }
    const scan = b & 0x7F;
    const code = if (extended) extendedCode(scan) else if (scan < plain_codes.len) plain_codes[scan] else 0;
    extended = false;
    if (code != 0) key(code, b & 0x80 == 0);
}

fn key(code: u8, down: bool) void {
    if (code >= 0xE0) {
        const bit = @as(u8, 1) << @intCast(code - 0xE0);
        if (down) report[0] |= bit else report[0] &= ~bit;
        return pass();
    }
    if (std.mem.indexOfScalar(u8, report[2..], code)) |i| {
        // Down again: the keyboard repeats the key. Lift it first.
        report[2 + i] = 0;
        // Only the first press of these two counts.
        if (down and (code == 0x39 or code == 0x53)) {
            report[2 + i] = code;
            return;
        }
        pass();
    }
    if (!down) return;
    const free = std.mem.indexOfScalar(u8, report[2..], 0) orelse return;
    report[2 + free] = code;
    pass();
    showLeds();
}

fn pass() void {
    keys.report(&report, ops.typed);
}

// --- Host unit tests ---

const Fake = struct {
    var input: []const u8 = "";
    var out: [64]u8 = undefined;
    var out_len: usize = 0;
    var sent: [64]u8 = undefined;
    var sent_len: usize = 0;

    fn in8(port: u16) u8 {
        if (port == CONTROL) return if (input.len > 0) STATUS_OUT_FULL else 0;
        const b = input[0];
        input = input[1..];
        return b;
    }
    fn out8(port: u16, val: u8) void {
        if (port == CONTROL and val == CMD_READ_CONFIG) input = &.{0x47};
        if (port == DATA and val == KEYBOARD_ENABLE) input = &.{REPLY_ACK};
        sent[sent_len] = val;
        sent_len += 1;
    }
    fn delayUs(_: u32) void {}
    fn typed(bytes: []const u8) void {
        @memcpy(out[out_len..][0..bytes.len], bytes);
        out_len += bytes.len;
    }
    fn expect(scans: []const u8, want: []const u8) !void {
        input = scans;
        out_len = 0;
        _ = handleInterrupt();
        try std.testing.expectEqualStrings(want, out[0..out_len]);
    }
};

test "scan codes become characters" {
    try std.testing.expect(init(.{ .in8 = Fake.in8, .out8 = Fake.out8, .delayUs = Fake.delayUs, .typed = Fake.typed }));
    try Fake.expect(&.{REPLY_ACK}, ""); // to the lights
    try std.testing.expectEqualSlices(u8, &.{ KEYBOARD_SET_LEDS, 2 }, Fake.sent[Fake.sent_len - 2 .. Fake.sent_len]);
    try Fake.expect(&.{ 0x20, 0xA0, 0x17, 0x97, 0x13, 0x93, 0x1C, 0x9C }, "dir\r");
    try Fake.expect(&.{ 0x2A, 0x1E, 0x9E, 0xAA, 0x1E, 0x9E }, "Aa");
    try Fake.expect(&.{ 0x1D, 0x1F, 0x9F, 0x9D }, "\x13");
    // Held down, the keyboard sends the code again and again.
    try Fake.expect(&.{ 0x2D, 0x2D, 0x2D, 0xAD }, "xxx");
    // An arrow with the shifts around it, and Pause.
    try Fake.expect(&.{ 0xE0, 0x2A, 0xE0, 0x48, 0xE0, 0xC8, 0xE0, 0xAA }, "\x1b[A");
    try Fake.expect(&.{ 0xE1, 0x1D, 0x45, 0xE1, 0x9D, 0xC5, 0x30, 0xB0 }, "b");
    try Fake.expect(&.{ 0x4F, 0xCF, 0xE0, 0x35, 0xE0, 0xB5, 0x0E, 0x8E }, "1/\x08");
    // Caps Lock, held for a moment, and its light.
    try Fake.expect(&.{ 0x3A, 0x3A, 0x3A, 0xBA, REPLY_ACK, 0x1E, 0x9E }, "A");
    try std.testing.expectEqual(@as(u8, 6), Fake.sent[Fake.sent_len - 1]);
    // Two keys at once, and codes that mean nothing.
    try Fake.expect(&.{ 0x3A, 0xBA, REPLY_RESEND, 0x1E, 0x30, 0x9E, 0xB0, 0x7F, 0xFF, 0xE0, 0x63 }, "ab");
}
