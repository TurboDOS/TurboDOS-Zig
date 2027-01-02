//! The screens of the Pano's second core (`CONCPU`). It has none of its own: what its
//! sessions write goes to the first core, which has a screen for each (`cpucon.zig`),
//! through the registers of the console (`uart16550.zig`). The codes are those of
//! `con_link.zig`. Callers hold interrupts disabled.

const uart = @import("uart16550.zig");
const link = @import("con_link.zig");

/// This much room stays for what can't wait: codes, and a few characters.
const RESERVE = 64;

/// The screen that the first core has selected.
var target: u8 = 0;
var told_front: ?u8 = null;
var in_use: u8 = 0;
var told_in_use: ?u8 = null;
var reader: link.InputReader = .{};
/// Gets the number of a session, from 1.
pub var sessionKey: ?*const fn (number: u8) void = null;

/// As `vt100.Screens`, as far as the kernel uses it.
pub const screens = struct {
    pub var front: u8 = 0;
    pub var backReply: ?*const fn (screen: u8, bytes: []const u8) void = null;

    pub fn writeTo(screen: u8, bytes: []const u8) void {
        for (bytes) |ch| send(screen, ch);
    }

    pub fn clear(screen: u8) void {
        code(.{ .clear = screen });
    }

    pub fn bringToFront(screen: u8) void {
        front = screen;
        tell();
    }

    pub fn setInUse(screen: u8, on: bool) void {
        const bit = @as(u8, 1) << @intCast(screen);
        in_use = if (on) in_use | bit else in_use & ~bit;
        tell();
    }
};

pub fn init() void {
    target = 0;
    told_front = null;
    in_use = 0;
    told_in_use = null;
    reader = .{};
    screens.front = 0;
    uart.input_filter = received;
}

/// If not, a process waits before it writes.
pub fn ready() bool {
    return uart.txRoomLocked() > RESERVE;
}

pub fn tryWrite(ch: u8) bool {
    if (!ready()) return false;
    send(screens.front, ch);
    return true;
}

/// For messages without a process: the start, and the end.
pub fn writePolled(bytes: []const u8) void {
    for (bytes) |ch| send(screens.front, ch);
    uart.flushPolled();
}

fn put(b: u8) void {
    if (uart.tryWriteByteLocked(b)) return;
    uart.makeRoomLocked();
    _ = uart.tryWriteByteLocked(b);
}

fn code(what: link.Output) void {
    put(link.MARK);
    put(what.code());
}

fn tell() void {
    // Before the first session, all is plain text.
    if (in_use == 0) return;
    if (told_in_use != in_use) {
        told_in_use = in_use;
        code(.{ .sessions = in_use });
    }
    if (told_front != screens.front) {
        told_front = screens.front;
        code(.{ .front = screens.front });
    }
}

fn send(screen: u8, ch: u8) void {
    tell();
    if (target != screen) {
        target = screen;
        code(.{ .select = screen });
    }
    if (ch == link.MARK) code(.{ .byte = ch }) else put(ch);
}

/// From the interrupt. Null: the byte isn't a key.
fn received(b: u8) ?u8 {
    switch (reader.next(b) orelse return null) {
        .byte => |key| return key,
        .answer => |a| if (a.screen == screens.front) return a.byte else if (screens.backReply) |f| f(a.screen, &.{a.byte}),
        .session => |n| {
            // The first core shows that session already. If the kernel doesn't go there, it
            // has to hear where the keyboard is.
            told_front = null;
            if (sessionKey) |f| f(n + 1);
        },
    }
    return null;
}

const std = @import("std");

const Fake = struct {
    var sent: [64]u8 = undefined;
    var len: usize = 0;
    var key: u8 = 0;
    var busy: bool = false;
    var answered: [2]u8 = undefined;

    fn read(_: usize, offset: usize) u8 {
        return if (offset == 5 and !busy) 0x20 else 0; // room, and no input
    }
    fn write(_: usize, offset: usize, val: u8) void {
        if (offset != 0) return;
        sent[len] = val;
        len += 1;
    }
    fn onKey(n: u8) void {
        key = n;
    }
    fn onAnswer(screen: u8, bytes: []const u8) void {
        answered = .{ screen, bytes[0] };
    }
    fn expect(want: []const u8) !void {
        uart.flushPolled();
        try std.testing.expectEqualSlices(u8, want, sent[0..len]);
        len = 0;
    }
};

test "each session writes to its own screen of the first core" {
    uart.init(1, .{ .read = Fake.read, .write = Fake.write });
    Fake.len = 0;
    init();
    writePolled("start");
    try Fake.expect("start");
    screens.setInUse(0, true);
    try std.testing.expect(tryWrite('A'));
    try Fake.expect("\x10\x81\x10\x40A");
    screens.clear(1);
    screens.setInUse(1, true);
    screens.writeTo(1, "b\x10");
    try std.testing.expect(tryWrite('A'));
    try Fake.expect("\x10\x31\x10\x83\x10\x21b\x10\x10\x10\x20A");
    screens.bringToFront(1);
    screens.setInUse(0, false);
    try Fake.expect("\x10\x41\x10\x82");
}

test "the key of a session, and where the keyboard is if it doesn't go there" {
    uart.init(1, .{ .read = Fake.read, .write = Fake.write });
    Fake.len = 0;
    init();
    screens.setInUse(0, true);
    try Fake.expect("\x10\x81\x10\x40");
    sessionKey = Fake.onKey;
    screens.backReply = Fake.onAnswer;
    defer uart.input_filter = null;
    for ("\x10\x42\x10\x21") |b| try std.testing.expectEqual(null, received(b));
    try std.testing.expectEqual(null, received('R'));
    try std.testing.expectEqual(3, Fake.key);
    try std.testing.expectEqual([2]u8{ 1, 'R' }, Fake.answered);
    try std.testing.expectEqual('x', received('x').?);
    _ = tryWrite('!');
    try Fake.expect("\x10\x40!");
}

test "a process waits before the room for codes is used" {
    uart.init(1, .{ .read = Fake.read, .write = Fake.write });
    Fake.len = 0;
    init();
    Fake.busy = true; // all that is written waits
    defer Fake.busy = false;
    var n: usize = 0;
    while (tryWrite('x')) n += 1;
    try std.testing.expect(n > 256 and !ready());
    try std.testing.expect(uart.txRoomLocked() >= RESERVE);
    // Empty the queue without the fake, which is too small for it
    uart.init(1, .{ .read = Fake.read, .write = Fake.write });
}
