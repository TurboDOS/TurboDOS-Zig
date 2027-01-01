//! What the UEFI loader (`uefiboot.zig`) tells the kernel beyond the PVH block:
//! the first module of that block is this structure.

const MAGIC: u64 = 0x4946_455A_4F44_5154; // "TQDOZEFI"

pub const Picture = extern struct {
    /// Physical address. 0: there is no picture that can be drawn in.
    address: u64 = 0,
    width: u32 = 0,
    height: u32 = 0,
    /// Pixels from one line to the next. A pixel has 32 bits.
    stride: u32 = 0,
    /// Where the eight bits of red are: 0 or 16. Blue is the other, green at 8.
    red_shift: u32 = 0,
    /// Physical address of 256 characters, one bit for a pixel, whole bytes for a
    /// row, in the order of code page 437.
    glyphs: u64 = 0,
    glyph_width: u32 = 0,
    glyph_height: u32 = 0,
};

pub const EfiInfo = extern struct {
    magic: u64 = MAGIC,
    /// Steps of the time stamp counter in a second.
    tsc_hz: u64 = 0,
    picture: Picture = .{},

    pub fn isValid(info: *const EfiInfo) bool {
        return info.magic == MAGIC;
    }
};

comptime {
    if (@sizeOf(EfiInfo) != 56) @compileError("the loader and the kernel must agree");
}
