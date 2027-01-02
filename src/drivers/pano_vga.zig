//! Text screen of the Pano Logic G1 design (`CONVGA`): 80 x 30 cells in the
//! FPGA's own memory, which draws the picture by itself. Registers:
//! `docs/registers.md` of the FPGA project. The terminal is `vt100.zig`.
//! Callers hold interrupts disabled.
//!
//! The last line isn't the terminal's: it names the sessions of both cores with their keys,
//! as the console of TurboDOS 86 PC SMP does (`CONVC.A`). The one on the screen is
//! highlighted, and a `*` marks those with new output.

const std = @import("std");
const vt100 = @import("vt100.zig");

pub const COLS = 80;
/// Of the terminal.
pub const ROWS = 29;
/// Of the FPGA.
const LINES = ROWS + 1;
/// One for each session of the console, then those of the second core (`cpucon.zig`).
/// Only the front one is shown.
pub const SCREENS = 2 * EACH;
const EACH = 4;

const REG_ID: usize = 0x00;
const REG_SIZE: usize = 0x04;
const REG_CTRL: usize = 0x08;
const REG_TOP: usize = 0x0C;
const REG_CURSOR: usize = 0x10;
const CELLS: usize = 0x1000;

const ID_VALUE: u32 = 0x3141_4756; // "VGA1"
const SIZE_VALUE: u32 = LINES << 16 | COLS;
const CURSOR_ON: u32 = 1 << 12;

var base: usize = 0;
/// The cells of each screen, in the order of the FPGA's memory, which has one.
var shadow: [SCREENS][LINES * COLS]u16 = @splat(@splat(0));
/// The row of cells that is the first on each screen: scrolling the whole
/// screen only changes this.
var tops: [SCREENS]u8 = @splat(0);
var status_line: [COLS]u16 = @splat(ON_BLUE | ' ');
var replies: ?*const fn (bytes: []const u8) void = null;
pub const screens = vt100.Screens(Device, SCREENS);

pub const Second = enum { none, off, on };
/// There is a second core, and it runs.
var second: Second = .none;

pub fn setSecond(now: Second) void {
    if (second == now) return;
    second = now;
    screens.showStatus();
}

// Of the last line: colours as in `vt100.zig`
const ON_BLUE: u16 = 0x4F00;
const NEW: u16 = 0x4B00;
const HERE: u16 = 0x7000;

const Line = struct {
    cells: [COLS]u16 = @splat(ON_BLUE | ' '),
    len: usize = 0,

    fn add(self: *Line, look: u16, comptime fmt: []const u8, args: anytype) void {
        var buf: [COLS]u8 = undefined;
        for (std.fmt.bufPrint(&buf, fmt, args) catch return) |ch| {
            if (self.len == COLS) return;
            self.cells[self.len] = look | ch;
            self.len += 1;
        }
    }
    fn sessions(self: *Line, first: usize) void {
        for (first..first + EACH) |i| if (screens.in_use[i] or i == screens.front) {
            const look = if (i == screens.front) HERE else if (screens.news[i]) NEW else ON_BLUE;
            self.add(look, " F{d}{c}", .{ i + 1, @as(u8, if (screens.news[i]) '*' else ' ') });
        };
    }
};

inline fn reg(offset: usize) *volatile u32 {
    return @ptrFromInt(base + offset);
}

const Device = struct {
    pub const cols = COLS;
    pub const rows = ROWS;

    pub fn isOn() bool {
        return base != 0;
    }
    pub fn paint() void {
        for (shadow[screens.front], 0..) |cell, i| reg(CELLS + 4 * i).* = cell;
        reg(REG_TOP).* = tops[screens.front];
    }
    fn cellIndex(row: u8, col: u8) usize {
        var r: usize = @as(usize, tops[screens.selected]) + row;
        if (r >= LINES) r -= LINES;
        return r * COLS + col;
    }
    pub fn put(row: u8, col: u8, cell: u16) void {
        const i = cellIndex(row, col);
        shadow[screens.selected][i] = cell;
        if (screens.selected == screens.front) reg(CELLS + 4 * i).* = cell;
    }
    pub fn get(row: u8, col: u8) u16 {
        return shadow[screens.selected][cellIndex(row, col)];
    }
    pub fn roll(up: bool) void {
        const top = &tops[screens.selected];
        top.* = if (up) (if (top.* == LINES - 1) 0 else top.* + 1) else (if (top.* == 0) LINES - 1 else top.* - 1);
        if (screens.selected != screens.front) return;
        // The last line of the picture is another row of cells now.
        drawStatus();
        reg(REG_TOP).* = top.*;
    }
    /// " TurboDOS  CPU 1  F1  F2*  CPU 2  F5 ", and at the right where the keyboard is.
    pub fn status() void {
        var line: Line = .{};
        line.add(ON_BLUE, " TurboDOS ", .{});
        if (second != .none) line.add(ON_BLUE, " CPU 1 ", .{});
        line.sessions(0);
        if (second != .none) line.add(ON_BLUE, "  CPU 2 ", .{});
        if (second == .on or screens.front >= EACH) line.sessions(EACH);
        if (second == .off) line.add(ON_BLUE, "{s} off", .{if (screens.front < EACH) " F5" else ""});
        line.len = if (second == .none) COLS - 11 else COLS - 18;
        if (second != .none) line.add(HERE, " CPU {d},", .{screens.front / EACH + 1});
        line.add(HERE, " Session {d} ", .{screens.front % EACH + 1});
        status_line = line.cells;
        drawStatus();
    }
    fn drawStatus() void {
        const first = cellIndex(ROWS, 0);
        for (status_line, first..) |cell, i| reg(CELLS + 4 * i).* = cell;
    }
    pub fn cursor(row: u8, col: u8, on: bool) void {
        if (screens.selected != screens.front) return;
        reg(REG_CURSOR).* = @as(u32, @intCast(cellIndex(row, col))) | if (on) CURSOR_ON else 0;
    }
    pub fn reply(bytes: []const u8) void {
        if (!screens.replyBehind(bytes)) if (replies) |f| f(bytes);
    }
};

/// `on_reply` gets the terminal's answers to programs that ask for its state.
pub fn init(base_addr: usize, on_reply: *const fn (bytes: []const u8) void) void {
    base = base_addr;
    if (reg(REG_ID).* != ID_VALUE or reg(REG_SIZE).* != SIZE_VALUE) {
        base = 0;
        return;
    }
    tops = @splat(0);
    reg(REG_TOP).* = 0;
    replies = on_reply;
    screens.clear(screens.front);
    screens.showStatus();
    reg(REG_CTRL).* = 1;
}

// --- Host unit tests ---

const Fake = struct {
    var memory: [(CELLS + 4 * LINES * COLS) / 4]u32 = undefined;

    fn reply(_: []const u8) void {}
    fn start() void {
        memory = @splat(0xCDCD_CDCD);
        memory[REG_ID / 4] = ID_VALUE;
        memory[REG_SIZE / 4] = SIZE_VALUE;
        init(@intFromPtr(&memory), reply);
    }
    /// What the FPGA shows.
    fn shown(row: usize, col: usize) u8 {
        const at = (memory[REG_TOP / 4] + row) % LINES * COLS + col;
        return @truncate(memory[CELLS / 4 + at]);
    }
    fn expectStatus(left: []const u8, right: []const u8) !void {
        var buf: [COLS]u8 = undefined;
        for (&buf, 0..) |*b, col| b.* = shown(ROWS, col);
        try std.testing.expectEqualStrings(left, std.mem.trimEnd(u8, buf[0 .. COLS - right.len], " "));
        try std.testing.expectEqualStrings(right, buf[COLS - right.len ..]);
    }
};

test "each screen has its own cells, scrolling and cursor" {
    Fake.start();
    for (0..ROWS + 4) |_| screens.write("a\r\n");
    screens.write("A");
    screens.clear(1);
    for (0..ROWS + 9) |_| screens.writeTo(1, "b\r\n");
    screens.writeTo(1, "BB\x1b[?25l");
    try std.testing.expectEqual('a', Fake.shown(ROWS - 2, 0));
    try std.testing.expectEqual('A', Fake.shown(ROWS - 1, 0));
    try std.testing.expect(Fake.memory[REG_CURSOR / 4] & CURSOR_ON != 0);
    screens.bringToFront(1);
    try std.testing.expectEqual('b', Fake.shown(0, 0));
    try std.testing.expectEqual('B', Fake.shown(ROWS - 1, 1));
    try std.testing.expectEqual(0, Fake.memory[REG_CURSOR / 4] & CURSOR_ON);
    screens.writeTo(0, "\r\nZ");
    try std.testing.expectEqual('B', Fake.shown(ROWS - 1, 1));
    screens.bringToFront(0);
    try std.testing.expectEqual('A', Fake.shown(ROWS - 2, 0));
    try std.testing.expectEqual('Z', Fake.shown(ROWS - 1, 0));
    try std.testing.expectEqual(CURSOR_ON | (Fake.memory[REG_TOP / 4] + ROWS - 1) % LINES * COLS + 1, Fake.memory[REG_CURSOR / 4]);
}

test "the last line names the sessions, and stays while the screen scrolls" {
    Fake.start();
    screens.setInUse(0, true);
    try Fake.expectStatus(" TurboDOS  F1", " Session 1 ");
    setSecond(.off);
    defer second = .none;
    screens.setInUse(1, true);
    try Fake.expectStatus(" TurboDOS  CPU 1  F1  F2   CPU 2  F5 off", " CPU 1, Session 1 ");
    setSecond(.on);
    screens.setInUse(4, true);
    screens.setInUse(5, true);
    screens.writeTo(1, "new");
    screens.writeTo(5, "new");
    for (0..LINES + 2) |_| screens.write("\r\n\x1b[H\x1bM\x1b[29H\n");
    try Fake.expectStatus(" TurboDOS  CPU 1  F1  F2*  CPU 2  F5  F6*", " CPU 1, Session 1 ");
    screens.bringToFront(5);
    try Fake.expectStatus(" TurboDOS  CPU 1  F1  F2*  CPU 2  F5  F6", " CPU 2, Session 2 ");
    // A program can't write there.
    screens.write("\x1b[30;1Hlow\x1b[2J\x1b[99;99H\n");
    try Fake.expectStatus(" TurboDOS  CPU 1  F1  F2*  CPU 2  F5  F6", " CPU 2, Session 2 ");
    screens.bringToFront(0);
    for (1..SCREENS) |i| screens.setInUse(@intCast(i), false);
}
