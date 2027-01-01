//! Reads a PNG file row by row, as RGBA with 8 bits each. Without floating point, and
//! with memory for two rows only, unless the picture is interlaced.
//!
//! All colour types and depths of the PNG specification (third edition). Of the other
//! chunks only the palette and the transparent colour count: gamma and colour profiles
//! are left out.

const std = @import("std");
const flate = std.compress.flate;
const Reader = std.Io.Reader;

pub const Error = error{ NotPng, Damaged, TooLarge, OutOfMemory };

/// The largest width and height.
const MAX_SIDE = 32768;

const Color = enum(u8) { gray = 0, rgb = 2, palette = 3, gray_alpha = 4, rgba = 6 };

/// The seven passes of an interlaced picture: first column and row, and the steps.
const PASSES = [7][4]u5{
    .{ 0, 0, 8, 8 }, .{ 4, 0, 8, 8 }, .{ 0, 4, 4, 8 }, .{ 2, 0, 4, 4 },
    .{ 0, 2, 2, 4 }, .{ 1, 0, 2, 2 }, .{ 0, 1, 1, 2 },
};

pub const Png = struct {
    width: u32,
    height: u32,
    depth: u8,
    color: Color,
    interlaced: bool,
    palette: [256][4]u8 = @splat(.{ 0, 0, 0, 255 }),
    /// Gray or RGB, as in the file.
    transparent: ?[3]u16 = null,
    alpha: bool,

    data: Data,
    inflate: flate.Decompress = undefined,
    /// This row and the one above it, each with its filter in front.
    rows: [2][]u8 = undefined,
    rgba: []u8 = undefined,
    /// The whole picture, if it is interlaced.
    canvas: []u8 = &.{},
    y: u32 = 0,

    /// Reads everything in front of the pixels. `self` must stay where it is.
    pub fn init(self: *Png, file: *Reader, gpa: std.mem.Allocator) Error!void {
        const sign = file.takeArray(8) catch return error.NotPng;
        if (!std.mem.eql(u8, sign, "\x89PNG\r\n\x1a\n")) return error.NotPng;
        self.data = .{ .file = file, .reader = undefined };
        const d = &self.data;
        if (!std.mem.eql(u8, &try d.nextChunk(), "IHDR") or d.left != 13) return error.Damaged;
        var h: [13]u8 = undefined;
        try d.take(&h);
        const width = std.mem.readInt(u32, h[0..4], .big);
        const height = std.mem.readInt(u32, h[4..8], .big);
        const color = std.enums.fromInt(Color, h[9]) orelse return error.Damaged;
        const depths: []const u8 = switch (color) {
            .gray => &.{ 1, 2, 4, 8, 16 },
            .palette => &.{ 1, 2, 4, 8 },
            else => &.{ 8, 16 },
        };
        if (std.mem.indexOfScalar(u8, depths, h[8]) == null or width == 0 or height == 0 or
            h[10] != 0 or h[11] != 0 or h[12] > 1) return error.Damaged;
        if (width > MAX_SIDE or height > MAX_SIDE) return error.TooLarge;
        self.* = .{
            .width = width,
            .height = height,
            .depth = h[8],
            .color = color,
            .interlaced = h[12] == 1,
            .alpha = color == .gray_alpha or color == .rgba,
            .data = d.*,
        };
        var colors: usize = 0;
        while (true) {
            const kind = try d.nextChunk();
            if (std.mem.eql(u8, &kind, "IDAT")) break;
            if (std.mem.eql(u8, &kind, "IEND")) return error.Damaged;
            if (std.mem.eql(u8, &kind, "PLTE")) {
                if (d.left % 3 != 0 or d.left > 768) return error.Damaged;
                colors = d.left / 3;
                for (self.palette[0..colors]) |*c| try d.take(c[0..3]);
            } else if (std.mem.eql(u8, &kind, "tRNS")) switch (color) {
                .palette => {
                    if (d.left > 256) return error.Damaged;
                    for (self.palette[0..d.left]) |*c| try d.take(c[3..4]);
                    self.alpha = true;
                },
                .gray, .rgb => {
                    var t: [6]u8 = undefined;
                    const n: usize = if (color == .gray) 2 else 6;
                    if (d.left != n) return error.Damaged;
                    try d.take(t[0..n]);
                    var c: [3]u16 = undefined;
                    for (&c, 0..) |*v, i| v.* = std.mem.readInt(u16, t[i * 2 % n ..][0..2], .big);
                    self.transparent = c;
                    self.alpha = true;
                },
                else => return error.Damaged,
            } else if (kind[0] & 0x20 == 0) {
                // It has to be understood, and is not.
                return error.Damaged;
            }
            try d.skip();
        }
        if (color == .palette and colors == 0) return error.Damaged;

        for (&self.rows) |*r| {
            r.* = try gpa.alloc(u8, 1 + self.rowBytes(width));
            @memset(r.*, 0);
        }
        self.rgba = try gpa.alloc(u8, width * 4);
        if (self.interlaced) {
            const size = std.math.cast(usize, @as(u64, width) * height * 4) orelse return error.OutOfMemory;
            self.canvas = try gpa.alloc(u8, size);
        }
        d.reader = .{
            .vtable = &.{ .stream = Data.stream },
            .buffer = try gpa.alloc(u8, 512),
            .seek = 0,
            .end = 0,
        };
        self.inflate = .init(&d.reader, .zlib, try gpa.alloc(u8, flate.max_window_len));
    }

    /// The next row from the top, or null after the last one.
    pub fn next(self: *Png) Error!?[]const u8 {
        if (self.y == self.height) return null;
        if (self.interlaced) {
            if (self.y == 0) try self.readPasses();
            const n = self.rgba.len;
            self.y += 1;
            return self.canvas[(self.y - 1) * n ..][0..n];
        }
        try self.readRow(self.width);
        self.y += 1;
        if (self.y == self.height) try self.finish();
        return self.rgba;
    }

    fn finish(self: *Png) Error!void {
        // So that the checksums of the last part are looked at too.
        _ = self.inflate.reader.discardRemaining() catch return error.Damaged;
    }

    fn readPasses(self: *Png) Error!void {
        for (PASSES) |p| {
            const x0, const y0, const dx, const dy = p;
            if (x0 >= self.width or y0 >= self.height) continue;
            const n = (self.width - x0 + dx - 1) / dx;
            for (&self.rows) |r| @memset(r, 0);
            var y: usize = y0;
            while (y < self.height) : (y += dy) {
                try self.readRow(n);
                for (0..n) |i| {
                    const at = (y * self.width + x0 + i * dx) * 4;
                    self.canvas[at..][0..4].* = self.rgba[i * 4 ..][0..4].*;
                }
            }
        }
        try self.finish();
    }

    fn bitsPerPixel(self: *const Png) usize {
        const channels: usize = switch (self.color) {
            .gray, .palette => 1,
            .gray_alpha => 2,
            .rgb => 3,
            .rgba => 4,
        };
        return channels * self.depth;
    }

    fn rowBytes(self: *const Png, width: usize) usize {
        return (width * self.bitsPerPixel() + 7) / 8;
    }

    /// Reads `width` pixels into `rgba`.
    fn readRow(self: *Png, width: usize) Error!void {
        std.mem.swap([]u8, &self.rows[0], &self.rows[1]);
        const n = self.rowBytes(width);
        const row = self.rows[0][0 .. n + 1];
        self.inflate.reader.readSliceAll(row) catch return error.Damaged;
        try unfilter(row[0], row[1..], self.rows[1][1 .. n + 1], @max(1, self.bitsPerPixel() / 8));
        const s = row[1..];
        const wide = self.depth == 16;
        const step: usize = if (wide) 2 else 1;
        for (0..width) |x| {
            const out = self.rgba[x * 4 ..][0..4];
            switch (self.color) {
                .gray => {
                    const v = self.sample(s, x);
                    const g: u8 = if (wide) @intCast(v >> 8) else @intCast(@as(u32, v) * 255 / ((@as(u32, 1) << @intCast(self.depth)) - 1));
                    const clear = if (self.transparent) |t| t[0] == v else false;
                    out.* = .{ g, g, g, if (clear) 0 else 255 };
                },
                .palette => out.* = self.palette[self.sample(s, x)],
                .gray_alpha => {
                    const g = s[x * 2 * step];
                    out.* = .{ g, g, g, s[(x * 2 + 1) * step] };
                },
                .rgb => {
                    const clear = if (self.transparent) |t| for (t, 0..) |c, i| {
                        if (self.sample(s, x * 3 + i) != c) break false;
                    } else true else false;
                    for (out[0..3], 0..) |*c, i| c.* = s[(x * 3 + i) * step];
                    out[3] = if (clear) 0 else 255;
                },
                .rgba => for (out, 0..) |*c, i| {
                    c.* = s[(x * 4 + i) * step];
                },
            }
        }
    }

    /// The number `i` of a row whose numbers all have `depth` bits.
    fn sample(self: *const Png, row: []const u8, i: usize) u16 {
        if (self.depth == 16) return std.mem.readInt(u16, row[i * 2 ..][0..2], .big);
        const bit = i * self.depth;
        const shift: u3 = @intCast(8 - self.depth - bit % 8);
        return (row[bit / 8] >> shift) & @as(u8, @intCast((@as(u16, 1) << @intCast(self.depth)) - 1));
    }
};

fn unfilter(filter: u8, row: []u8, above: []const u8, pixel: usize) Error!void {
    for (row, above, 0..) |*b, up, i| {
        const left: u8 = if (i < pixel) 0 else row[i - pixel];
        b.* +%= switch (filter) {
            0 => return,
            1 => left,
            2 => up,
            3 => @intCast((@as(u16, left) + up) / 2),
            4 => paeth(left, up, if (i < pixel) 0 else above[i - pixel]),
            else => return error.Damaged,
        };
    }
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    return if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
}

/// The chunks of the file. As a `Reader` it gives the contents of all `IDAT` chunks as
/// one stream.
const Data = struct {
    file: *Reader,
    reader: Reader,
    /// Of the present chunk. Its checksum is read with its last byte.
    left: u32 = 0,
    crc: std.hash.Crc32 = .init(),
    ended: bool = false,

    fn nextChunk(d: *Data) Error![4]u8 {
        const head = (d.file.takeArray(8) catch return error.Damaged).*;
        d.left = std.mem.readInt(u32, head[0..4], .big);
        d.crc = .init();
        d.crc.update(head[4..8]);
        if (d.left == 0) try d.endChunk();
        return head[4..8].*;
    }

    fn take(d: *Data, out: []u8) Error!void {
        if (out.len > d.left) return error.Damaged;
        d.file.readSliceAll(out) catch return error.Damaged;
        d.crc.update(out);
        d.left -= @intCast(out.len);
        if (d.left == 0) try d.endChunk();
    }

    /// The rest of the chunk.
    fn skip(d: *Data) Error!void {
        if (d.left == 0) return;
        while (d.left > 0) {
            const part = d.file.peekGreedy(1) catch return error.Damaged;
            const n = @min(part.len, d.left);
            d.crc.update(part[0..n]);
            d.file.toss(n);
            d.left -= @intCast(n);
        }
        try d.endChunk();
    }

    fn endChunk(d: *Data) Error!void {
        const want = d.file.takeInt(u32, .big) catch return error.Damaged;
        if (d.crc.final() != want) return error.Damaged;
    }

    fn stream(r: *Reader, w: *std.Io.Writer, limit: std.Io.Limit) Reader.StreamError!usize {
        const d: *Data = @alignCast(@fieldParentPtr("reader", r));
        while (d.left == 0) {
            if (d.ended) return error.EndOfStream;
            const kind = d.nextChunk() catch return error.ReadFailed;
            if (!std.mem.eql(u8, &kind, "IDAT")) {
                d.ended = true;
                return error.EndOfStream;
            }
        }
        const part = limit.slice(d.file.peekGreedy(1) catch return error.ReadFailed);
        const n = try w.write(part[0..@min(part.len, d.left)]);
        d.crc.update(part[0..n]);
        d.file.toss(n);
        d.left -= @intCast(n);
        if (d.left == 0) d.endChunk() catch return error.ReadFailed;
        return n;
    }
};

test "the filters" {
    const above = [_]u8{ 10, 20, 30, 40 };
    const want = [_][4]u8{ .{ 1, 2, 3, 4 }, .{ 1, 2, 4, 6 }, .{ 11, 22, 33, 44 }, .{ 6, 12, 21, 30 }, .{ 11, 22, 33, 44 } };
    for (want, 0..) |w, filter| {
        var row = [_]u8{ 1, 2, 3, 4 };
        try unfilter(@intCast(filter), &row, &above, 2);
        try std.testing.expectEqualSlices(u8, &w, &row);
    }
    var row = [_]u8{1};
    try std.testing.expectError(error.Damaged, unfilter(5, &row, above[0..1], 1));
}
