//! USB keyboard reports to characters: the boot protocol (HID 1.11, appendix
//! B.1), keys of a US keyboard, codes of a VT100. The first byte of a report
//! has Ctrl, Shift, Alt; the third to eighth are the keys that are down.

const std = @import("std");

const CTRL = 0x11;
const SHIFT = 0x22;
const ALT = 0x44;

const KEY_CAPS = 0x39;
const KEY_NUM = 0x53;
const KEY_F1 = 0x3A;
const KEY_F9 = 0x42;

/// 0x04 to 0x38, without and with Shift.
const plain = "abcdefghijklmnopqrstuvwxyz1234567890\r\x1b\x08\t -=[]\\#;'`,./";
const shifted = "ABCDEFGHIJKLMNOPQRSTUVWXYZ!@#$%^&*()\r\x1b\x08\t _+{}|~:\"~<>?";
/// 0x54 to 0x63: the keypad with Num Lock on.
const keypad = "/*-+\r1234567890.";

/// In ticks of 1/50 s.
const REPEAT_AFTER = 25;
const REPEAT_EVERY = 2;

/// Called for Alt-F1 to Alt-F9 with 1 to 9: the key of a session. It is no
/// character, so it also works while a program takes all of them. Interrupts are off.
pub var sessionKey: ?*const fn (number: u8) void = null;

fn sequence(code: u8) []const u8 {
    return switch (code) {
        0x3A => "\x1bOP", // F1 to F4
        0x3B => "\x1bOQ",
        0x3C => "\x1bOR",
        0x3D => "\x1bOS",
        0x49 => "\x1b[2~", // Insert
        0x4A => "\x1b[H", // Home
        0x4B => "\x1b[5~", // Page Up
        0x4C => "\x7f", // Delete
        0x4D => "\x1b[F", // End
        0x4E => "\x1b[6~", // Page Down
        0x4F => "\x1b[C",
        0x50 => "\x1b[D",
        0x51 => "\x1b[B",
        0x52 => "\x1b[A",
        else => "",
    };
}

/// The key of the keypad as it is without Num Lock.
fn keypadCursor(code: u8) u8 {
    return switch (code) {
        0x59 => 0x4D,
        0x5A => 0x51,
        0x5B => 0x4E,
        0x5C => 0x50,
        0x5E => 0x4F,
        0x5F => 0x4A,
        0x60 => 0x52,
        0x61 => 0x4B,
        0x62 => 0x49,
        0x63 => 0x4C,
        else => 0,
    };
}

pub const Keys = struct {
    down: [6]u8 = @splat(0),
    modifiers: u8 = 0,
    caps: bool = false,
    num: bool = true,
    repeat: u8 = 0,
    countdown: u8 = 0,
    one: [1]u8 = undefined,

    /// The lights: bit 0 Num Lock, bit 1 Caps Lock.
    pub fn leds(self: *const Keys) u8 {
        return @as(u8, @intFromBool(self.num)) | @as(u8, @intFromBool(self.caps)) << 1;
    }

    /// Calls `out` with the characters of each key that is newly down.
    pub fn report(self: *Keys, data: []const u8, out: *const fn (bytes: []const u8) void) void {
        if (data.len < 3) return;
        var now: [6]u8 = @splat(0);
        const n = @min(data.len - 2, now.len);
        @memcpy(now[0..n], data[2..][0..n]);
        self.modifiers = data[0];
        // Codes 1 to 3: too many keys at once, so the report says nothing.
        for (now) |code| if (code >= 1 and code <= 3) return;
        const before = self.down;
        self.down = now;
        if (std.mem.indexOfScalar(u8, &now, self.repeat) == null) self.repeat = 0;
        for (now) |code| {
            if (code == 0 or std.mem.indexOfScalar(u8, &before, code) != null) continue;
            if (code == KEY_CAPS) {
                self.caps = !self.caps;
            } else if (code == KEY_NUM) {
                self.num = !self.num;
            } else if (self.modifiers & ALT != 0 and code >= KEY_F1 and code <= KEY_F9) {
                if (sessionKey) |f| f(code - KEY_F1 + 1);
            } else {
                const bytes = self.translate(code);
                if (bytes.len == 0) continue;
                self.repeat = code;
                self.countdown = REPEAT_AFTER;
                out(bytes);
            }
        }
    }

    /// Fifty times a second: the last key that went down repeats.
    pub fn tick(self: *Keys, out: *const fn (bytes: []const u8) void) void {
        if (self.repeat == 0) return;
        self.countdown -= 1;
        if (self.countdown > 0) return;
        self.countdown = REPEAT_EVERY;
        out(self.translate(self.repeat));
    }

    fn translate(self: *Keys, pressed: u8) []const u8 {
        var code = pressed;
        if (code == 0x64) code = 0x31; // the extra key of European keyboards
        const shift = self.modifiers & SHIFT != 0;
        if (code >= 0x54 and code <= 0x63) {
            if (code < 0x59 or self.num != shift or keypadCursor(code) == 0) {
                self.one[0] = keypad[code - 0x54];
                return &self.one;
            }
            code = keypadCursor(code);
        }
        if (code < 0x04 or code > 0x38) return sequence(code);
        const letter = code <= 0x1D;
        var ch = if (shift != (letter and self.caps)) shifted[code - 0x04] else plain[code - 0x04];
        if (self.modifiers & CTRL != 0) ch = switch (ch) {
            'a'...'z', '@'...'_' => ch & 0x1F,
            ' ', '2' => 0,
            '6' => 0x1E,
            '-' => 0x1F,
            '/', '?' => 0x1F,
            else => ch,
        };
        self.one[0] = ch;
        return &self.one;
    }
};

var test_buf: [64]u8 = undefined;
var test_len: usize = 0;

fn testOut(bytes: []const u8) void {
    @memcpy(test_buf[test_len..][0..bytes.len], bytes);
    test_len += bytes.len;
}

fn expectTyped(want: []const u8) !void {
    defer test_len = 0;
    try std.testing.expectEqualStrings(want, test_buf[0..test_len]);
}

test "the tables have a character for each code" {
    try std.testing.expectEqual(@as(usize, 0x38 - 0x04 + 1), plain.len);
    try std.testing.expectEqual(plain.len, shifted.len);
    try std.testing.expectEqual(@as(usize, 0x63 - 0x54 + 1), keypad.len);
}

test "letters, Shift, Caps Lock and Ctrl" {
    var k: Keys = .{};
    k.report(&.{ 0, 0, 0x07, 0, 0, 0, 0, 0 }, testOut); // d
    k.report(&.{ 0, 0, 0x07, 0x0C, 0, 0, 0, 0 }, testOut); // i while d is down
    k.report(&.{ 2, 0, 0x15, 0, 0, 0, 0, 0 }, testOut); // R
    k.report(&.{ 2, 0, 0x1F, 0, 0, 0, 0, 0 }, testOut); // @
    try expectTyped("diR@");
    k.report(&.{ 0, 0, KEY_CAPS, 0, 0, 0, 0, 0 }, testOut);
    try std.testing.expectEqual(@as(u8, 3), k.leds());
    k.report(&.{ 0, 0, 0x04, 0x1E, 0, 0, 0, 0 }, testOut); // A1
    k.report(&.{ 0x20, 0, 0x05, 0, 0, 0, 0, 0 }, testOut); // Shift makes it small again
    k.report(&.{ 1, 0, 0x06, 0, 0, 0, 0, 0 }, testOut); // Ctrl-C
    try expectTyped("A1b\x03");
}

var test_session: u8 = 0;

fn testSession(number: u8) void {
    test_session = test_session * 10 + number;
}

test "Alt with a function key is the key of a session, not a character" {
    sessionKey = testSession;
    defer sessionKey = null;
    var k: Keys = .{};
    k.report(&.{ 4, 0, 0x3B, 0, 0, 0, 0, 0 }, testOut); // left Alt-F2
    for (0..100) |_| k.tick(testOut); // it doesn't repeat
    k.report(&.{ 0x40, 0, 0x3A, 0, 0, 0, 0, 0 }, testOut); // right Alt-F1
    k.report(&.{ 0x40, 0, 0x43, 0, 0, 0, 0, 0 }, testOut); // F10 is none
    try std.testing.expectEqual(@as(u8, 21), test_session);
    try expectTyped("");
    k.report(&.{ 0, 0, 0x3B, 0, 0, 0, 0, 0 }, testOut); // F2 alone
    try expectTyped("\x1bOQ");
}

test "arrows, keypad, and too many keys" {
    var k: Keys = .{};
    k.report(&.{ 0, 0, 0x52, 0, 0, 0, 0, 0 }, testOut);
    k.report(&.{ 0, 0, 0x60, 0, 0, 0, 0, 0 }, testOut); // 8
    k.report(&.{ 0, 0, 1, 1, 1, 1, 1, 1 }, testOut);
    k.report(&.{ 0, 0, 0x60, 0, 0, 0, 0, 0 }, testOut); // still down
    k.report(&.{ 0, 0, KEY_NUM, 0, 0, 0, 0, 0 }, testOut);
    k.report(&.{ 0, 0, 0x60, 0, 0, 0, 0, 0 }, testOut); // now an arrow
    try expectTyped("\x1b[A8\x1b[A");
}

test "a key that is held down repeats" {
    var k: Keys = .{};
    k.report(&.{ 0, 0, 0x04, 0, 0, 0, 0, 0 }, testOut);
    for (0..REPEAT_AFTER + 2 * REPEAT_EVERY) |_| k.tick(testOut);
    try expectTyped("aaaa");
    k.report(&.{ 0, 0, 0, 0, 0, 0, 0, 0 }, testOut);
    for (0..100) |_| k.tick(testOut);
    try expectTyped("");
}
