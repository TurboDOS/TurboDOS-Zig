//! Draws the characters of a text screen in a picture of 32-bit pixels, for a PC
//! without a text mode. `vga_text.zig` has the characters and the terminal.
//! Callers hold interrupts disabled.

const std = @import("std");

pub const Config = struct {
    /// Kernel address of the first pixel, and the size. `stride` is the number of
    /// pixels from one line to the next.
    pixels: [*]volatile u32,
    width: usize,
    height: usize,
    stride: usize,
    /// Where red is in a pixel: bit 0 or 16. Blue has the other place.
    red_shift: u5,
    /// 256 characters of 8 x 16 or 16 x 32, one bit for a pixel.
    glyphs: []const u8,
    glyph_width: usize,
    glyph_height: usize,
};

const MAX_GLYPHS = 256 * 2 * 32;
/// The widest character that `drawPictures` can draw, in pixels of the screen.
pub const MAX_CELL_WIDTH = 128;

/// The colours of the VGA, as red, green and blue.
const colours = [16][3]u8{
    .{ 0x00, 0x00, 0x00 }, .{ 0x00, 0x00, 0xAA }, .{ 0x00, 0xAA, 0x00 }, .{ 0x00, 0xAA, 0xAA },
    .{ 0xAA, 0x00, 0x00 }, .{ 0xAA, 0x00, 0xAA }, .{ 0xAA, 0x55, 0x00 }, .{ 0xAA, 0xAA, 0xAA },
    .{ 0x55, 0x55, 0x55 }, .{ 0x55, 0x55, 0xFF }, .{ 0x55, 0xFF, 0x55 }, .{ 0x55, 0xFF, 0xFF },
    .{ 0xFF, 0x55, 0x55 }, .{ 0xFF, 0x55, 0xFF }, .{ 0xFF, 0xFF, 0x55 }, .{ 0xFF, 0xFF, 0xFF },
};

pub fn Screen(comptime cols: usize, comptime rows: usize) type {
    return struct {
        const Self = @This();
        const CELLS = cols * rows;
        /// No character is drawn like this one: the first `show` draws all.
        const UNKNOWN: u32 = 0xFFFF_FFFF;
        const CURSOR: u32 = 1 << 16;

        cfg: Config,
        scale: usize,
        /// The top left corner of the text.
        origin: usize,
        palette: [16]u32,
        drawn: [CELLS]u32,
        glyphs: [MAX_GLYPHS]u8,
        /// Cells that a picture touches, and those that `drawPictures` has to draw.
        covered: std.StaticBitSet(CELLS),
        waiting: std.StaticBitSet(CELLS),
        /// Where `drawPictures` goes on.
        next: usize,

        /// Null if the picture is too small for the text. Copies the characters.
        pub fn init(self: *Self, cfg: Config) error{Unusable}!void {
            const row_bytes = cfg.glyph_width / 8;
            if ((row_bytes != 1 and row_bytes != 2) or cfg.glyph_width % 8 != 0 or cfg.glyph_height == 0 or cfg.glyph_height > 32) return error.Unusable;
            const size = 256 * row_bytes * cfg.glyph_height;
            if (cfg.glyphs.len < size or cfg.stride < cfg.width) return error.Unusable;
            const text_width = cols * cfg.glyph_width;
            const text_height = rows * cfg.glyph_height;
            self.scale = @min(cfg.width / text_width, cfg.height / text_height);
            if (self.scale == 0) return error.Unusable;
            self.cfg = cfg;
            @memcpy(self.glyphs[0..size], cfg.glyphs[0..size]);
            self.origin = (cfg.height - text_height * self.scale) / 2 * cfg.stride + (cfg.width - text_width * self.scale) / 2;
            for (&self.palette, colours) |*p, c| {
                p.* = @as(u32, c[0]) << cfg.red_shift | @as(u32, c[1]) << 8 | @as(u32, c[2]) << (16 - cfg.red_shift);
            }
            self.drawn = @splat(UNKNOWN);
            self.covered = .empty;
            self.waiting = .empty;
            self.next = 0;
            for (0..cfg.height) |y| {
                for (cfg.pixels[y * cfg.stride ..][0..cfg.width]) |*p| p.* = 0;
            }
        }

        /// Draws what has changed. A cell is a character and, above it, the
        /// attribute as the VGA has it.
        pub fn show(self: *Self, cells: *const [CELLS]u16, cursor: ?u16) void {
            for (cells, &self.drawn, 0..) |cell, *drawn, i| {
                const want = @as(u32, cell) | if (cursor != null and cursor.? == i) CURSOR else 0;
                if (drawn.* == want) continue;
                drawn.* = want;
                if (self.covered.isSet(i)) self.waiting.set(i) else self.draw(i, want);
            }
        }

        /// The pictures have changed (`conpic.zig`): before `show`, which then draws
        /// the cells that have none any more.
        pub fn changePictures(self: *Self, Pictures: type) void {
            var now: std.StaticBitSet(CELLS) = undefined;
            Pictures.cover(&now);
            for (&self.drawn, 0..) |*drawn, i| {
                if (self.covered.isSet(i) and !now.isSet(i)) drawn.* = UNKNOWN;
            }
            self.covered = now;
            self.waiting = now;
        }

        /// Draws up to `count` of the cells with pictures. All of them take too long
        /// for one go.
        pub fn drawPictures(self: *Self, Pictures: type, count: usize) void {
            if (self.waiting.findFirstSet() == null) return;
            var left = count;
            for (0..CELLS) |_| {
                const i = self.next;
                self.next = if (i == CELLS - 1) 0 else i + 1;
                if (!self.waiting.isSet(i)) continue;
                self.waiting.unset(i);
                self.drawMixed(i, self.drawn[i], Pictures.layers(i));
                left -= 1;
                if (left == 0) return;
            }
        }

        /// The background, the pictures under the text, the character, the others.
        fn drawMixed(self: *const Self, at: usize, cell: u32, layers: anytype) void {
            const cfg = &self.cfg;
            const swap = cfg.red_shift != 0;
            const plain = cell >> 12 & 15 == 0;
            const width = cfg.glyph_width * self.scale;
            var buf: [MAX_CELL_WIDTH]u32 = undefined;
            const line = buf[0..width];
            var to = self.corner(at);
            for (0..cfg.glyph_height * self.scale) |y| {
                @memset(line, self.palette[cell >> 12 & 15]);
                layers.mix(y, line, .under, plain, swap);
                const bits = self.glyphLine(cell, y / self.scale);
                for (line, 0..) |*p, x| {
                    if (bits & @as(u16, 0x8000) >> @intCast(x / self.scale) != 0) p.* = self.palette[cell >> 8 & 15];
                }
                layers.mix(y, line, .over, plain, swap);
                for (cfg.pixels[to..][0..width], line) |*p, colour| p.* = colour;
                to += cfg.stride;
            }
        }

        fn corner(self: *const Self, at: usize) usize {
            const cfg = &self.cfg;
            return self.origin + at / cols * cfg.glyph_height * self.scale * cfg.stride + at % cols * cfg.glyph_width * self.scale;
        }

        /// A line of the character, the first pixel in bit 15.
        fn glyphLine(self: *const Self, cell: u32, y: usize) u16 {
            const cfg = &self.cfg;
            const row_bytes = cfg.glyph_width / 8;
            const glyph = self.glyphs[((cell & 0xFF) * cfg.glyph_height + y) * row_bytes ..];
            // A line at the foot, as on the VGA.
            if (cell & CURSOR != 0 and y >= cfg.glyph_height - cfg.glyph_height / 8) return 0xFFFF;
            return @as(u16, glyph[0]) << 8 | if (row_bytes == 2) glyph[1] else 0;
        }

        fn draw(self: *const Self, at: usize, cell: u32) void {
            const cfg = &self.cfg;
            const front = self.palette[cell >> 8 & 15];
            const back = self.palette[cell >> 12 & 15];
            var line = self.corner(at);
            for (0..cfg.glyph_height) |y| {
                const bits = self.glyphLine(cell, y);
                for (0..self.scale) |_| {
                    var p = cfg.pixels + line;
                    for (0..cfg.glyph_width) |x| {
                        const colour = if (bits & @as(u16, 0x8000) >> @intCast(x) != 0) front else back;
                        for (0..self.scale) |_| {
                            p[0] = colour;
                            p += 1;
                        }
                    }
                    line += cfg.stride;
                }
            }
        }
    };
}

// --- Host unit tests ---

test "characters, colours, cursor and the place in the middle" {
    const S = Screen(2, 2);
    const T = struct {
        var screen: S = undefined;
        var pixels: [70 * 40]u32 = undefined;
    };
    T.pixels = @splat(0xEEEE_EEEE);
    var glyphs: [256 * 16]u8 = @splat(0);
    glyphs['A' * 16] = 0x81; // the corners of the first row
    try T.screen.init(.{
        .pixels = &T.pixels,
        .width = 20,
        .height = 40,
        .stride = 70,
        .red_shift = 16,
        .glyphs = &glyphs,
        .glyph_width = 8,
        .glyph_height = 16,
    });
    try std.testing.expectEqual(1, T.screen.scale);
    const origin = 4 * 70 + 2;
    try std.testing.expectEqual(0, T.pixels[19]);
    try std.testing.expectEqual(0xEEEE_EEEE, T.pixels[20]); // not ours
    var cells = [4]u16{ 0x1C41, 0x0720, 0x0720, 0x0741 }; // light red on blue
    T.screen.show(&cells, 1);
    try std.testing.expectEqual(0xFF5555, T.pixels[origin]);
    try std.testing.expectEqual(0x0000AA, T.pixels[origin + 1]);
    try std.testing.expectEqual(0xFF5555, T.pixels[origin + 7]);
    try std.testing.expectEqual(0xAAAAAA, T.pixels[origin + 16 * 70 + 8]);
    try std.testing.expectEqual(0, T.pixels[origin + 13 * 70 + 8]);
    try std.testing.expectEqual(0xAAAAAA, T.pixels[origin + 14 * 70 + 8]); // the cursor
    // Only what has changed is drawn.
    T.pixels[origin] = 1;
    T.screen.show(&cells, null);
    try std.testing.expectEqual(1, T.pixels[origin]);
    try std.testing.expectEqual(0, T.pixels[origin + 14 * 70 + 8]);
    cells[0] = 0x0741;
    T.screen.show(&cells, null);
    try std.testing.expectEqual(0xAAAAAA, T.pixels[origin]);
    try std.testing.expectError(error.Unusable, T.screen.init(.{
        .pixels = &T.pixels,
        .width = 15,
        .height = 40,
        .stride = 70,
        .red_shift = 0,
        .glyphs = &glyphs,
        .glyph_width = 8,
        .glyph_height = 16,
    }));
}
