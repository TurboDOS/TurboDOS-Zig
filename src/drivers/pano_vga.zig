//! Text screen of the Pano Logic G1 design (`CONVGA`): 80 x 30 cells in the
//! FPGA's own memory, which draws the picture by itself. Registers:
//! `docs/registers.md` of the FPGA project. The terminal is `vt100.zig`.
//! Callers hold interrupts disabled.

const vt100 = @import("vt100.zig");

pub const COLS = 80;
pub const ROWS = 30;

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
/// The row of cells that is the first on the screen: scrolling the whole
/// screen only changes this.
var top: u8 = 0;
var replies: ?*const fn (bytes: []const u8) void = null;
var terminal: vt100.Vt100(Device) = .{};

inline fn reg(offset: usize) *volatile u32 {
    return @ptrFromInt(base + offset);
}

const Device = struct {
    pub const cols = COLS;
    pub const rows = ROWS;

    fn cellIndex(row: u8, col: u8) usize {
        var r: usize = @as(usize, top) + row;
        if (r >= ROWS) r -= ROWS;
        return r * COLS + col;
    }
    pub fn put(row: u8, col: u8, cell: u16) void {
        reg(CELLS + 4 * cellIndex(row, col)).* = cell;
    }
    pub fn get(row: u8, col: u8) u16 {
        return @truncate(reg(CELLS + 4 * cellIndex(row, col)).*);
    }
    pub fn roll(up: bool) void {
        top = if (up) (if (top == ROWS - 1) 0 else top + 1) else (if (top == 0) ROWS - 1 else top - 1);
        reg(REG_TOP).* = top;
    }
    pub fn cursor(row: u8, col: u8, on: bool) void {
        reg(REG_CURSOR).* = @as(u32, @intCast(cellIndex(row, col))) | if (on) CURSOR_ON else 0;
    }
    pub fn reply(bytes: []const u8) void {
        if (replies) |f| f(bytes);
    }
};

/// `on_reply` gets the terminal's answers to programs that ask for its state.
pub fn init(base_addr: usize, on_reply: *const fn (bytes: []const u8) void) void {
    base = base_addr;
    if (reg(REG_ID).* != ID_VALUE or reg(REG_SIZE).* != SIZE_VALUE) {
        base = 0;
        return;
    }
    top = 0;
    reg(REG_TOP).* = 0;
    replies = on_reply;
    terminal.reset();
    reg(REG_CTRL).* = 1;
}

/// Never has to wait.
pub fn write(bytes: []const u8) void {
    if (base != 0) terminal.write(bytes);
}
