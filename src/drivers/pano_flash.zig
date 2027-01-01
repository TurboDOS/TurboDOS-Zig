//! SPI flash of the Pano Logic G1 (`FLSPAN`), from which the FPGA gets its design
//! at power-on: an M25P80 type with 1 MB in blocks of 64 KB, which has to be erased
//! a block at a time and is written in pages of 256 bytes.
//!
//! The flash port of the FPGA makes the commands. It refuses to erase or to write
//! without a key, and always in the block at 0xE0000, which has the Pano's MAC
//! address. Registers: `docs/registers.md` of the FPGA project. Nothing here waits
//! for the chip, only for the bits of a command, a few microseconds.

pub const BLOCK = 0x10000;
pub const PAGE = 256;

const REG_ID: usize = 0x00;
const REG_STATUS: usize = 0x04;
const REG_KEY: usize = 0x08;
const REG_COMMAND: usize = 0x0C;
const REG_DATA: usize = 0x10;
const REG_END: usize = 0x14;

const ID_VALUE: u32 = 0x3153_4C46; // "FLS1"
const KEY: u32 = 0x5752_4954;
const STATUS_SHIFTING: u32 = 1 << 0;
const STATUS_REFUSED: u32 = 1 << 3;

const Command = enum(u32) { read_id = 1, read_status, write_enable, erase, program, read };
/// The manufacturer and type that the M25P80 and its copies say, in the order of the wire.
const CHIP_SIZE_1MB = 0x14;

var base: usize = 0;

inline fn reg(offset: usize) *volatile u32 {
    return @ptrFromInt(base + offset);
}

/// Returns false when the design in the FPGA has no flash port, or the chip isn't known.
pub fn init(base_addr: usize) bool {
    base = base_addr;
    if (reg(REG_ID).* == ID_VALUE) {
        _ = command(.read_id, 0);
        const id = word(0);
        end();
        if (id >> 16 & 0xFF == CHIP_SIZE_1MB) return true;
    }
    base = 0;
    return false;
}

pub fn isAvailable() bool {
    return base != 0;
}

fn wait() void {
    while (reg(REG_STATUS).* & STATUS_SHIFTING != 0) {}
}

fn command(what: Command, addr: u32) bool {
    reg(REG_COMMAND).* = @backingInt(what) << 28 | addr;
    wait();
    return reg(REG_STATUS).* & STATUS_REFUSED == 0;
}

/// Four bytes each way, the first one in the lowest bits.
fn word(out: u32) u32 {
    reg(REG_DATA).* = out;
    wait();
    return reg(REG_DATA).*;
}

fn end() void {
    reg(REG_END).* = 0;
    wait();
}

/// Allows erasing and writing. Meanwhile the Pano's button doesn't restart it.
pub fn allowChanges(on: bool) void {
    reg(REG_KEY).* = if (on) KEY else 0;
}

/// The chip is erasing or writing, and answers nothing else.
pub fn isBusy() bool {
    _ = command(.read_status, 0);
    defer end();
    return word(0) & 1 != 0;
}

pub fn read(addr: u32, buf: *align(4) [PAGE]u8) void {
    _ = command(.read, addr);
    for (@as(*[PAGE / 4]u32, @ptrCast(buf))) |*w| w.* = word(0);
    end();
}

/// Starts to erase the block. False: refused.
pub fn erase(addr: u32) bool {
    return command(.write_enable, 0) and command(.erase, addr);
}

/// Starts to write a page that is erased. False: refused.
pub fn program(addr: u32, buf: *align(4) const [PAGE]u8) bool {
    if (!command(.write_enable, 0) or !command(.program, addr)) return false;
    for (@as(*const [PAGE / 4]u32, @ptrCast(buf))) |w| _ = word(w);
    end();
    return true;
}
