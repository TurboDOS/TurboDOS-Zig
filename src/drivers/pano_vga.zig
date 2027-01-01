//! Text screen of the Pano Logic G1 design (`CONVGA`): 80 x 30 cells in the
//! FPGA's own memory, which draws the picture by itself. Registers:
//! `docs/registers.md` of the FPGA project. The terminal is `vt100.zig`.
//! Callers hold interrupts disabled.

const vt100 = @import("vt100.zig");

pub const COLS = 80;
pub const ROWS = 30;
/// One for each session of the console. Only the front one is shown.
pub const SCREENS = 4;

const REG_ID: usize = 0x00;
const REG_SIZE: usize = 0x04;
const REG_CTRL: usize = 0x08;
const REG_TOP: usize = 0x0C;
const REG_CURSOR: usize = 0x10;
const CELLS: usize = 0x1000;

const ID_VALUE: u32 = 0x3141_4756; // "VGA1"
const SIZE_VALUE: u32 = ROWS << 16 | COLS;
const CURSOR_ON: u32 = 1 << 12;

var base: usize = 0;
/// The cells of each screen, in the order of the FPGA's memory, which has one.
var shadow: [SCREENS][ROWS * COLS]u16 = @splat(@splat(0));
/// The row of cells that is the first on each screen: scrolling the whole
/// screen only changes this.
var tops: [SCREENS]u8 = @splat(0);
var replies: ?*const fn (bytes: []const u8) void = null;
pub const screens = vt100.Screens(Device, SCREENS);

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
        if (r >= ROWS) r -= ROWS;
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
        top.* = if (up) (if (top.* == ROWS - 1) 0 else top.* + 1) else (if (top.* == 0) ROWS - 1 else top.* - 1);
        if (screens.selected == screens.front) reg(REG_TOP).* = top.*;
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
    reg(REG_CTRL).* = 1;
}

// --- Host unit tests ---

const std = @import("std");

const Fake = struct {
    var memory: [(CELLS + 4 * ROWS * COLS) / 4]u32 = undefined;

    fn reply(_: []const u8) void {}
    fn start() void {
        memory = @splat(0xCDCD_CDCD);
        memory[REG_ID / 4] = ID_VALUE;
        memory[REG_SIZE / 4] = SIZE_VALUE;
        init(@intFromPtr(&memory), reply);
    }
    /// What the FPGA shows.
    fn shown(row: usize, col: usize) u8 {
        const at = (memory[REG_TOP / 4] + row) % ROWS * COLS + col;
        return @truncate(memory[CELLS / 4 + at]);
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
    try std.testing.expectEqual(CURSOR_ON | (Fake.memory[REG_TOP / 4] + ROWS - 1) % ROWS * COLS + 1, Fake.memory[REG_CURSOR / 4]);
}
