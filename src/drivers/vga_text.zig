//! Text screen of a PC (`CONVGA` with `PLAT_PC`): the 80 x 25 characters of VGA
//! mode 3, which the firmware or the boot loader has set. A PC that a UEFI has
//! started has no such mode: then `framebuffer.zig` draws them in its picture.
//! The terminal is `vt100.zig`. It has 24 lines, as a VT100 has: programs such as
//! WordStar clear the screen with 24 line feeds. The 25th line stays empty.
//! Callers hold interrupts disabled.

const framebuffer = @import("framebuffer.zig");
const vt100 = @import("vt100.zig");

/// One for each session of the console. Only the front one is shown.
pub const SCREENS = 4;
pub const COLS = 80;
pub const ROWS = 24;
const CELLS = ROWS * COLS;
/// What the VGA shows.
const VGA_CELLS = 25 * COLS;

pub const PortOps = struct {
    in8: *const fn (port: u16) u8,
    out8: *const fn (port: u16, val: u8) void,
};

const CRTC: u16 = 0x3D4;
const ATTRIBUTES: u16 = 0x3C0;
const STATUS: u16 = 0x3DA;
const CURSOR_START: u8 = 0x0A;
const CURSOR_HIGH: u8 = 0x0E;
const CURSOR_LOW: u8 = 0x0F;
const CURSOR_OFF: u8 = 1 << 5;

var video: ?*align(8) volatile [VGA_CELLS]u16 = null;
var ports: PortOps = undefined;
/// The screens as they are, because the video memory is slow to read and has one.
var shadow: [SCREENS][CELLS]u16 align(8) = @splat(@splat(0));
var cursor_start: u8 = 0;
var cursor_at: ?u16 = null;
var cursor_shown: bool = true;
var replies: ?*const fn (bytes: []const u8) void = null;
/// The picture, and if it is in use.
var picture: framebuffer.Screen(COLS, ROWS) = undefined;
var drawing = false;
pub const screens = vt100.Screens(Device, SCREENS);

/// Swaps red and blue in both colours: bit 0 is red for the terminal and blue
/// for the VGA. Doing it twice changes nothing.
fn swapColours(cell: u16) u16 {
    return (cell & 0xAAFF) | (cell & 0x1100) << 2 | (cell & 0x4400) >> 2;
}

fn crtc(index: u8, val: u8) void {
    ports.out8(CRTC, index);
    ports.out8(CRTC + 1, val);
}

const Device = struct {
    pub const cols = COLS;
    pub const rows = ROWS;

    pub fn isOn() bool {
        return drawing or video != null;
    }
    /// A picture is drawn by `show`.
    pub fn paint() void {
        cursor_at = null;
        if (drawing) return;
        // Four characters at a time: each access takes the same time.
        const from: *const [CELLS / 4]u64 = @ptrCast(&shadow[screens.front]);
        const to: *volatile [CELLS / 4]u64 = @ptrCast(video.?);
        for (from, to) |f, *t| t.* = f;
    }
    /// Not in each place that calls it, which would cost 4 KB.
    pub noinline fn put(row: u8, col: u8, cell: u16) void {
        const i = @as(usize, row) * COLS + col;
        const c = swapColours(cell);
        shadow[screens.selected][i] = c;
        if (!drawing and screens.selected == screens.front) video.?[i] = c;
    }
    pub fn get(row: u8, col: u8) u16 {
        return swapColours(shadow[screens.selected][@as(usize, row) * COLS + col]);
    }
    pub fn roll(up: bool) void {
        const kept = CELLS - COLS;
        const cells = &shadow[screens.selected];
        if (up) {
            @memmove(cells[0..kept], cells[COLS..]);
        } else {
            @memmove(cells[COLS..], cells[0..kept]);
        }
        if (screens.selected == screens.front) paint();
    }
    pub fn cursor(row: u8, col: u8, on: bool) void {
        if (screens.selected != screens.front) return;
        const at = @as(u16, row) * COLS + col;
        if (drawing) {
            cursor_at = at;
            cursor_shown = on;
            return;
        }
        if (cursor_at != at) {
            cursor_at = at;
            crtc(CURSOR_HIGH, @truncate(at >> 8));
            crtc(CURSOR_LOW, @truncate(at));
        }
        if (cursor_shown != on) {
            cursor_shown = on;
            crtc(CURSOR_START, if (on) cursor_start else cursor_start | CURSOR_OFF);
        }
    }
    pub fn reply(bytes: []const u8) void {
        if (!screens.replyBehind(bytes)) if (replies) |f| f(bytes);
    }
};

/// `memory` is the kernel address of the text at 0xB8000. `on_reply` gets the
/// terminal's answers to programs that ask for its state.
pub fn init(memory: usize, port_ops: PortOps, on_reply: *const fn (bytes: []const u8) void) void {
    ports = port_ops;
    video = @ptrFromInt(memory);
    replies = on_reply;
    // Bit 7 of the attribute is a bright background, not blinking. Reading the
    // status makes the next write to the attribute port an index.
    _ = ports.in8(STATUS);
    ports.out8(ATTRIBUTES, 0x30); // register 0x10; 0x20 keeps the picture on
    const mode = ports.in8(ATTRIBUTES + 1);
    ports.out8(ATTRIBUTES, mode & ~@as(u8, 1 << 3));
    ports.out8(CRTC, CURSOR_START);
    cursor_start = ports.in8(CRTC + 1) & ~CURSOR_OFF;
    crtc(CURSOR_START, cursor_start);
    cursor_shown = true;
    cursor_at = null;
    for (video.?[CELLS..]) |*cell| cell.* = 0x0720; // the loader may have written there
    screens.clear(screens.front);
}

/// The same in a picture. What is written is seen after `show`.
pub fn initPicture(cfg: framebuffer.Config, on_reply: *const fn (bytes: []const u8) void) void {
    replies = on_reply;
    picture.init(cfg) catch return;
    drawing = true;
    screens.clear(screens.front);
}

/// Draws the picture. Not for each character, because that takes long.
pub fn show() void {
    if (drawing) picture.show(&shadow[screens.front], if (cursor_shown) cursor_at else null);
}

/// In the top right corner until the program writes there.
pub fn corner(text: []const u8) void {
    for (text, COLS - text.len..) |c, i| {
        const cell = 0x1F00 | @as(u16, c);
        shadow[screens.front][i] = cell;
        if (!drawing) if (video) |v| {
            v[i] = cell;
        };
    }
}

// --- Host unit tests ---

const std = @import("std");

const write = screens.write;

const Fake = struct {
    var memory: [VGA_CELLS]u16 align(8) = undefined;
    var crtc_regs: [32]u8 = @splat(0);
    var index: u8 = 0;

    fn in8(port: u16) u8 {
        return if (port == CRTC + 1) crtc_regs[index] else 0;
    }
    fn out8(port: u16, val: u8) void {
        if (port == CRTC) index = val;
        if (port == CRTC + 1) crtc_regs[index] = val;
    }
    fn reply(_: []const u8) void {}
};

test "characters, colours, scrolling and the cursor reach the video memory" {
    Fake.memory = @splat(0xCDCD);
    init(@intFromPtr(&Fake.memory), .{ .in8 = Fake.in8, .out8 = Fake.out8 }, Fake.reply);
    write("one\r\n\x1b[31;44mred on blue\x1b[m\r\n\x1b[1;34;43mX\x1b[m");
    try std.testing.expectEqual(@as(u16, 0x0700 | 'o'), Fake.memory[0]);
    try std.testing.expectEqual(@as(u16, 0x1400 | 'r'), Fake.memory[80]);
    try std.testing.expectEqual(@as(u16, 0x6900 | 'X'), Fake.memory[160]);
    try std.testing.expectEqual(@as(u8, 161), Fake.crtc_regs[CURSOR_LOW]);
    write("\x1b[25;1Hlast\n"); // there is no line 25
    try std.testing.expectEqual(@as(u16, 0x1400 | 'r'), Fake.memory[0]);
    try std.testing.expectEqual(@as(u16, 'l'), Fake.memory[22 * 80] & 0xFF);
    for (Fake.memory[23 * 80 ..]) |cell| try std.testing.expectEqual(@as(u16, 0x0700 | ' '), cell);
    write("\x1b[H\x1bM\x1b[?25l");
    try std.testing.expectEqual(@as(u16, 0x1400 | 'r'), Fake.memory[80]);
    try std.testing.expect(Fake.crtc_regs[CURSOR_START] & CURSOR_OFF != 0);
}

test "a program that clears 24 lines as on a VT100, as WordStar does" {
    Fake.memory = @splat(0xCDCD);
    init(@intFromPtr(&Fake.memory), .{ .in8 = Fake.in8, .out8 = Fake.out8 }, Fake.reply);
    for (0..30) |_| write("text\r\n");
    write("0C}ws\r\n\x1b[24;01H\x1b[24;01H");
    for (0..24) |_| write("\r\n");
    for (Fake.memory) |cell| try std.testing.expectEqual(@as(u16, 0x0700 | ' '), cell);
}

test "a screen that isn't in front keeps its own text, colours and cursor" {
    Fake.memory = @splat(0xCDCD);
    init(@intFromPtr(&Fake.memory), .{ .in8 = Fake.in8, .out8 = Fake.out8 }, Fake.reply);
    const Behind = struct {
        var from: u8 = 0;
        var len: usize = 0;
        fn reply(n: u8, bytes: []const u8) void {
            from = n;
            len = bytes.len;
        }
    };
    screens.backReply = Behind.reply;
    defer screens.backReply = null;
    write("front\x1b[3");
    screens.clear(2);
    screens.writeTo(2, "\x1b[2J\x1b[5;10H\x1b[31mred\x1b[6n\x1b[?25l");
    try std.testing.expectEqual(@as(u8, 2), Behind.from);
    try std.testing.expectEqual(@as(usize, 7), Behind.len); // ESC [5;13R
    write("3myellow"); // its sequence goes on
    try std.testing.expectEqual(@as(u16, 0x0600 | 'y'), Fake.memory[5]);
    try std.testing.expectEqual(@as(u16, 0x0700 | ' '), Fake.memory[4 * 80 + 9]);
    const before = Fake.memory;
    screens.bringToFront(2);
    try std.testing.expectEqual(@as(u16, 0x0700 | ' '), Fake.memory[0]);
    try std.testing.expectEqual(@as(u16, 0x0400 | 'r'), Fake.memory[4 * 80 + 9]);
    try std.testing.expect(Fake.crtc_regs[CURSOR_START] & CURSOR_OFF != 0);
    // It scrolls behind another one.
    for (0..40) |_| screens.writeTo(0, "\x1b[m\r\n");
    screens.writeTo(0, "end");
    try std.testing.expectEqual(@as(u16, 0x0400 | 'r'), Fake.memory[4 * 80 + 9]);
    screens.bringToFront(0);
    try std.testing.expectEqual(@as(u16, 0x0700 | 'e'), Fake.memory[23 * 80]);
    try std.testing.expectEqual(@as(u8, @truncate(23 * 80 + 3)), Fake.crtc_regs[CURSOR_LOW]);
    try std.testing.expect(Fake.crtc_regs[CURSOR_START] & CURSOR_OFF == 0);
    try std.testing.expectEqual(before[24 * 80 ..].*, Fake.memory[24 * 80 ..].*);
}
