//! Text screen of a PC (`CONVGA` with `PLAT_PC`): the 80 x 25 characters of VGA
//! mode 3, which the firmware or the boot loader has set. A PC that a UEFI has
//! started has no such mode: then `framebuffer.zig` draws them in its picture.
//! The terminal is `vt100.zig`. It has 24 lines, as a VT100 has: programs such as
//! WordStar clear the screen with 24 line feeds. The 25th line stays empty.
//! Callers hold interrupts disabled.

const build_options = @import("build_options");
const conpic = @import("conpic.zig");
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
/// Cells with pictures that are drawn in one go: under half a millisecond.
const CELLS_AT_ONCE = 40;
const has_pictures = build_options.has_conpic;
const Store = conpic.Pictures(SCREENS, ROWS, COLS, Device.reply);

/// Swaps red and blue in both colours: bit 0 is red for the terminal and blue
/// for the VGA. Doing it twice changes nothing.
fn swapColours(cell: u16) u16 {
    return (cell & 0xAAFF) | (cell & 0x1100) << 2 | (cell & 0x4400) >> 2;
}

fn crtc(index: u8, val: u8) void {
    ports.out8(CRTC, index);
    ports.out8(CRTC + 1, val);
}

/// What the terminal tells `conpic.zig` about the selected screen.
const Pictures = struct {
    pub fn on() bool {
        return drawing and Store.on();
    }
    pub const cellSize = Store.cellSize;
    pub fn start() void {
        Store.start(screens.selected);
    }
    pub fn byte(ch: u8) void {
        Store.byte(screens.selected, ch);
    }
    pub fn abort() void {
        Store.abort(screens.selected);
    }
    pub fn end(row: u8, col: u8) ?conpic.Move {
        return Store.end(screens.selected, row, col);
    }
    pub fn scrolled(first: u8, last: u8, by: u8, up: bool) void {
        Store.scrolled(screens.selected, first, last, by, up);
    }
    pub fn erase() void {
        Store.erase(screens.selected);
    }
    pub fn clear() void {
        Store.clear(screens.selected);
    }
};

const Device = struct {
    pub const cols = COLS;
    pub const rows = ROWS;
    pub const pictures = if (has_pictures) Pictures else void;

    pub fn isOn() bool {
        return drawing or video != null;
    }
    /// A picture is drawn by `show`.
    pub fn paint() void {
        cursor_at = null;
        if (has_pictures) Store.bringToFront(screens.front);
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
    if (has_pictures) Store.setCell(cfg.glyph_width * picture.scale, cfg.glyph_height * picture.scale);
    screens.clear(screens.front);
}

/// Draws the picture. Not for each character, because that takes long.
pub fn show() void {
    if (!drawing) return;
    if (has_pictures and Store.changed) {
        Store.changed = false;
        picture.changePictures(Store);
    }
    picture.show(&shadow[screens.front], if (cursor_shown) cursor_at else null);
    showPictures();
}

/// Draws the next part of the pictures. To be called often.
pub fn showPictures() void {
    if (has_pictures and drawing) picture.drawPictures(Store, CELLS_AT_ONCE);
}

/// The pictures of each screen may take this many pages of 4 KB.
pub fn setPictureMemory(alloc: conpic.AllocFn, free: conpic.FreeFn, pages: usize) void {
    if (has_pictures) Store.setMemory(alloc, free, pages);
}

/// Pictures are shown here, so a second terminal doesn't need them.
pub fn showsPictures() bool {
    return has_pictures and Pictures.on();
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

/// A UEFI PC's picture of 80 x 24 characters of 8 x 16, with a frame of 8 around it.
const Drawn = struct {
    const W = 656;
    const H = 400;
    var pixels: [W * H]u32 = undefined;
    var glyphs: [256 * 16]u8 = @splat(0);
    var answers: [200]u8 = undefined;
    var answered: usize = 0;
    var pages: [64][4096]u8 align(4096) = undefined;
    var used: [64]bool = @splat(false);

    fn reply(bytes: []const u8) void {
        @memcpy(answers[answered..][0..bytes.len], bytes);
        answered += bytes.len;
    }
    fn expectAnswer(wanted: []const u8) !void {
        defer answered = 0;
        try std.testing.expectEqualStrings(wanted, answers[0..answered]);
    }
    fn alloc(_: usize) ?[*]align(4096) u8 {
        for (&used, &pages) |*u, *page| if (!u.*) {
            u.* = true;
            page.* = @splat(0);
            return page;
        };
        return null;
    }
    fn free(ptr: [*]align(4096) u8, _: usize) void {
        used[(@intFromPtr(ptr) - @intFromPtr(&pages)) / 4096] = false;
    }
    fn start() void {
        glyphs['#' * 16 + 3] = 0xFF; // one line
        initPicture(.{
            .pixels = &pixels,
            .width = W,
            .height = H,
            .stride = W,
            .red_shift = 16,
            .glyphs = &glyphs,
            .glyph_width = 8,
            .glyph_height = 16,
        }, @This().reply);
        setPictureMemory(alloc, free, 32);
        answered = 0;
    }
    fn end() void {
        for (0..SCREENS) |n| screens.clear(@intCast(n));
        screens.bringToFront(0);
        drawing = false;
    }
    /// The first `show` draws the text, and the pictures take a few more.
    fn showAll() void {
        show();
        for (0..CELLS / CELLS_AT_ONCE) |_| showPictures();
    }
    fn at(row: usize, col: usize, y: usize) u32 {
        return pixels[(8 + row * 16 + y) * W + 8 + col * 8];
    }
};

test "pictures on a drawn screen: under and above the text, scrolling, clearing" {
    Drawn.start();
    defer Drawn.end();
    write("\x1b[14t\x1b[16t\x1b[18t");
    try Drawn.expectAnswer("\x1b[4;384;640t\x1b[6;16;8t\x1b[8;24;80t");
    write("\x1b[?25l\x1b[3;5H\x1b[44m##\x1b[m##\x1b[3;5H");
    // Red below the text, 4 columns and 2 rows.
    write("\x1b_Ga=T,f=24,s=1,v=1,c=4,r=2,z=-1,i=1;/wAA\x1b\\\x1b[6n");
    try Drawn.expectAnswer("\x1b_Gi=1;OK\x1b\\\x1b[4;9R");
    Drawn.showAll();
    try std.testing.expectEqual(0xFF0000, Drawn.at(2, 4, 0));
    try std.testing.expectEqual(0xAAAAAA, Drawn.at(2, 4, 3));
    try std.testing.expectEqual(0xFF0000, Drawn.at(3, 7, 15));
    try std.testing.expectEqual(0, Drawn.at(3, 8, 15));
    // Far below it, a background hides it.
    write("\x1b_Ga=d\x1b\\\x1b[3;5H\x1b_Ga=p,i=1,c=4,r=2,z=-2000000000,C=1,q=1\x1b\\");
    Drawn.showAll();
    try std.testing.expectEqual(0x0000AA, Drawn.at(2, 4, 0));
    try std.testing.expectEqual(0xFF0000, Drawn.at(2, 6, 0));
    // Above the text, half of it seen through.
    write("\x1b_Ga=d\x1b\\\x1b_Ga=T,f=32,s=1,v=1,c=4,r=2,C=1;AP8AgA==\x1b\\");
    Drawn.showAll();
    try std.testing.expectEqual(0x008055, Drawn.at(2, 4, 0));
    try std.testing.expectEqual(0x55D555, Drawn.at(2, 6, 3));
    // The cursor is at its place, and the text that comes later too.
    write("#");
    Drawn.showAll();
    try std.testing.expectEqual(0x008000, Drawn.at(2, 4, 0));
    write("\x1b[24;1H\r\n\r\n\r\n");
    Drawn.showAll();
    try std.testing.expectEqual(0x008000, Drawn.at(0, 4, 0));
    try std.testing.expectEqual(0, Drawn.at(1, 4, 0));
    try std.testing.expectEqual(0, Drawn.at(2, 4, 0));
    write("\x1b[2J");
    Drawn.showAll();
    try std.testing.expectEqual(0, Drawn.at(0, 4, 0));
    // A picture at the foot scrolls the text, and the cursor is right of it.
    write("\x1b[23;80H\x1b_Ga=T,f=24,s=1,v=1,c=1,r=4;/wAA\x1b\\\x1b[6n");
    try Drawn.expectAnswer("\x1b[24;80R");
    Drawn.showAll();
    try std.testing.expectEqual(0, Drawn.at(19, 79, 0));
    for (20..24) |row| try std.testing.expectEqual(0xFF0000, Drawn.at(row, 79, 0));
    write("\x1bc");
    for (Drawn.used) |u| try std.testing.expect(!u);
}

test "each screen has its own pictures" {
    Drawn.start();
    defer Drawn.end();
    write("\x1b[?25l\x1b_Ga=T,f=24,s=1,v=1,c=2,r=1,i=1,q=2;/wAA\x1b\\");
    const red = "\x1b[?25l\x1b_Ga=T,f=24,s=1,v=1,c=1,r=2,i=1,q=2;AAD/\x1b\\";
    // The bytes for two screens mix, and a picture in pieces goes on behind.
    for (red, 0..) |ch, i| {
        screens.writeTo(2, &.{ch});
        write(&.{"text"[i % 4]});
    }
    Drawn.showAll();
    try std.testing.expectEqual(0xFF0000, Drawn.at(0, 1, 0));
    try std.testing.expectEqual(0, Drawn.at(1, 0, 0));
    screens.bringToFront(2);
    Drawn.showAll();
    try std.testing.expectEqual(0x0000FF, Drawn.at(0, 0, 0));
    try std.testing.expectEqual(0, Drawn.at(0, 1, 0));
    try std.testing.expectEqual(0x0000FF, Drawn.at(1, 0, 0));
    screens.writeTo(0, "\x1b[2J");
    screens.bringToFront(0);
    Drawn.showAll();
    try std.testing.expectEqual(0, Drawn.at(0, 0, 0));
    try std.testing.expectEqual(0, Drawn.at(1, 0, 0));
}

test "the VGA has no pictures" {
    Fake.memory = @splat(0xCDCD);
    init(@intFromPtr(&Fake.memory), .{ .in8 = Fake.in8, .out8 = Fake.out8 }, Drawn.reply);
    Drawn.answered = 0;
    write("\x1b_Gi=1,a=q,f=24,s=1,v=1;AAAA\x1b\\\x1b[16tX");
    try Drawn.expectAnswer("");
    try std.testing.expectEqual(@as(u16, 0x0700 | 'X'), Fake.memory[0]);
    try std.testing.expect(!showsPictures());
}
