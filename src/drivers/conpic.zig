//! Pictures on the screens of a PC (`CONPIC`): the part of the kitty graphics
//! protocol that `docs/TURBODOS_ZIG_PICTURES.md` names. Reads the codes, keeps the
//! pictures of each screen and where they are, and mixes them into the lines of
//! pixels that `framebuffer.zig` draws. The terminal is `vt100.zig`.
//! Callers hold interrupts disabled.
//!
//! The pixels are in pages that are taken when they arrive, never a large piece.
//! A screen has a limit: then the oldest pictures that aren't shown go first.

const std = @import("std");

const PAGE: usize = 4096;
const PAGE_PIXELS = PAGE / 4;
/// Pointers to pages, in a page.
const FAN = PAGE / @sizeOf(usize);
/// As in kitty.
const MAX_SIDE: u32 = 10_000;
/// Larger places than this many cells can't be meant.
const MAX_CELLS: u32 = 1000;
/// The widest character, in pixels of the screen.
pub const MAX_CELL_WIDTH = 128;
/// Below this, a picture is also under a background that isn't the usual one.
const UNDER_BACKGROUND: i32 = -(1 << 30);

pub const AllocFn = *const fn (count: usize) ?[*]align(PAGE) u8;
pub const FreeFn = *const fn (ptr: [*]align(PAGE) u8, count: usize) void;

const Page = *align(PAGE) [PAGE_PIXELS]u32;
const Table = *align(PAGE) [FAN]?Page;
const Root = *align(PAGE) [FAN]?Table;

/// The pixels of a picture: red in bits 0-7, green, blue, and how much it covers.
const Pixels = struct {
    root: ?Root = null,
    pages: u32 = 0,

    fn needed(count: usize) usize {
        const pages = std.math.divCeil(usize, count, PAGE_PIXELS) catch unreachable;
        return pages + (std.math.divCeil(usize, pages, FAN) catch unreachable) + 1;
    }
    fn at(self: *const Pixels, i: usize) u32 {
        const page = i / PAGE_PIXELS;
        return self.root.?[page / FAN].?[page % FAN].?[i % PAGE_PIXELS];
    }
};

const Image = struct {
    state: enum { free, loading, ready } = .free,
    /// 0: nobody can show it again, so it goes with its last place.
    id: u32 = 0,
    number: u32 = 0,
    /// Larger is newer.
    age: u32 = 0,
    w: u32 = 0,
    h: u32 = 0,
    pixels: Pixels = .{},
};

const Place = struct {
    used: bool = false,
    image: u8 = 0,
    id: u32 = 0,
    z: i32 = 0,
    age: u32 = 0,
    /// The top left cell. The row can be above the screen.
    row: i16 = 0,
    col: u8 = 0,
    cols: u16 = 0,
    /// The rows that are shown: fewer after scrolling a part of the screen.
    top: i16 = 0,
    bottom: i16 = 0,
    /// Where it starts in the first cell.
    off_x: u32 = 0,
    off_y: u32 = 0,
    /// The part of the picture, and its size on the screen.
    src_x: u32 = 0,
    src_y: u32 = 0,
    src_w: u32 = 0,
    src_h: u32 = 0,
    w: u32 = 0,
    h: u32 = 0,

    fn covers(self: *const Place, row: usize, col: usize) bool {
        return self.used and row >= self.top and row <= self.bottom and col >= self.col and col < @as(usize, self.col) + self.cols;
    }
};

const Error = error{ EINVAL, ENOENT, ENOSPC };

const Command = struct {
    action: u8 = 't',
    format: u32 = 32,
    medium: u8 = 'd',
    delete: u8 = 'a',
    id: u32 = 0,
    number: u32 = 0,
    place: u32 = 0,
    quiet: u32 = 0,
    more: bool = false,
    width: u32 = 0,
    height: u32 = 0,
    x: u32 = 0,
    y: u32 = 0,
    w: u32 = 0,
    h: u32 = 0,
    off_x: u32 = 0,
    off_y: u32 = 0,
    cols: u32 = 0,
    rows: u32 = 0,
    keep_cursor: bool = false,
    z: i32 = 0,
    /// It has a key that isn't known here, or a wrong value.
    wrong: bool = false,
    /// It has more than the keys that the next piece of a picture has.
    complete: bool = false,

    fn set(self: *Command, key: u8, text: []const u8) void {
        if (key != 'm' and key != 'q') self.complete = true;
        switch (key) {
            'a', 't', 'd', 'o' => {
                if (text.len != 1) return self.bad();
                switch (key) {
                    'a' => self.action = text[0],
                    't' => self.medium = text[0],
                    'd' => self.delete = text[0],
                    else => self.bad(), // compressed
                }
            },
            'z' => self.z = std.fmt.parseInt(i32, text, 10) catch return self.bad(),
            // Hints for the storage, and how to scale: always without blending.
            'N', 'k', 'S', 'O' => {},
            'H', 'V' => self.bad(),
            else => {
                const n = std.fmt.parseInt(u32, text, 10) catch return self.bad();
                switch (key) {
                    'f' => self.format = n,
                    'i' => self.id = n,
                    'I' => self.number = n,
                    'p' => self.place = n,
                    'q' => self.quiet = n,
                    'm' => self.more = n != 0,
                    's' => self.width = n,
                    'v' => self.height = n,
                    'x' => self.x = n,
                    'y' => self.y = n,
                    'w' => self.w = n,
                    'h' => self.h = n,
                    'X' => self.off_x = n,
                    'Y' => self.off_y = n,
                    'c' => self.cols = n,
                    'r' => self.rows = n,
                    'C' => self.keep_cursor = n == 1,
                    // Places for characters, and places next to others.
                    'U', 'P', 'Q' => if (n != 0) self.bad(),
                    else => self.bad(),
                }
            },
        }
    }

    fn bad(self: *Command) void {
        self.wrong = true;
    }
};

/// A code as its characters arrive.
const Parser = struct {
    state: enum { skip, start, key, equals, value, data } = .skip,
    key: u8 = 0,
    value: [12]u8 = @splat(0),
    len: usize = 0,
    /// Set by `start`. Zeros until then keep it out of the system file.
    cmd: Command = std.mem.zeroes(Command),
};

/// The characters that stand for 6 bits each, 4 of them for 3 bytes.
const Base64 = struct {
    bits: u24 = 0,
    count: u8 = 0,
    ended: bool = false,

    /// The next byte, if the character completes one.
    fn next(self: *Base64, ch: u8) error{Invalid}!?u8 {
        if (ch == '=') {
            self.ended = true;
            return null;
        }
        const six: u24 = switch (ch) {
            'A'...'Z' => ch - 'A',
            'a'...'z' => ch - 'a' + 26,
            '0'...'9' => ch - '0' + 52,
            '+' => 62,
            '/' => 63,
            else => return error.Invalid,
        };
        if (self.ended) return error.Invalid;
        self.bits = self.bits << 6 | six;
        self.count += 6;
        if (self.count < 8) return null;
        self.count -= 8;
        return @truncate(self.bits >> @intCast(self.count));
    }

    /// A piece ends after whole groups.
    fn endPiece(self: *Base64) void {
        self.* = .{};
    }
};

/// A picture that is arriving.
const Load = struct {
    image: ?u8 = null,
    cmd: Command = .{},
    code: Base64 = .{},
    pixel: u32 = 0,
    bytes: u8 = 0,
    at: usize = 0,
    failed: ?Error = null,
};

/// How far the cursor goes after a picture.
pub const Move = struct { rows: u16, cols: u16 };

pub fn Pictures(comptime SCREENS: usize, comptime ROWS: usize, comptime COLS: usize, comptime reply: fn (bytes: []const u8) void) type {
    return struct {
        pub const IMAGES = 64;
        pub const PLACES = 128;
        /// More pictures on one cell aren't drawn.
        const DEEP = 16;

        const Store = struct {
            images: [IMAGES]Image = @splat(.{}),
            places: [PLACES]Place = @splat(.{}),
            count: usize = 0, // of places
            pages: usize = 0,
            age: u32 = 0,
            next_id: u32 = 0,
            load: ?Load = null,
            parser: Parser = .{},
        };

        var stores: [SCREENS]Store = @splat(.{});
        /// The size of a character in pixels. 0: no pictures.
        var cell_w: u32 = 0;
        var cell_h: u32 = 0;
        var limit: usize = 0;
        var alloc: ?AllocFn = null;
        var free: FreeFn = undefined;
        /// The pictures on the screen in front have changed.
        pub var changed = false;

        pub fn setCell(w: usize, h: usize) void {
            if (w > MAX_CELL_WIDTH) return;
            cell_w = @intCast(w);
            cell_h = @intCast(h);
        }

        /// Before this there is no room for a picture. `pages` is for each screen.
        pub fn setMemory(alloc_fn: AllocFn, free_fn: FreeFn, pages: usize) void {
            alloc = alloc_fn;
            free = free_fn;
            limit = pages;
        }

        pub fn on() bool {
            return cell_w != 0 and limit != 0;
        }

        pub fn cellSize() [2]u32 {
            return .{ cell_w, cell_h };
        }

        // --- The codes ---

        pub fn start(screen: usize) void {
            stores[screen].parser = .{ .state = .start, .cmd = .{} };
        }

        pub fn byte(screen: usize, ch: u8) void {
            const s = &stores[screen];
            const p = &s.parser;
            switch (p.state) {
                .start => p.state = if (ch == 'G') .key else .skip,
                .key => switch (ch) {
                    ';' => startData(s),
                    ',' => {},
                    else => {
                        p.key = ch;
                        p.state = .equals;
                    },
                },
                .equals => {
                    p.state = if (ch == '=') .value else .skip;
                    p.len = 0;
                },
                .value => switch (ch) {
                    ',', ';' => {
                        p.cmd.set(p.key, p.value[0..p.len]);
                        p.state = .key;
                        if (ch == ';') startData(s);
                    },
                    else => if (p.len < p.value.len) {
                        p.value[p.len] = ch;
                        p.len += 1;
                    } else p.cmd.bad(),
                },
                .data => if (s.load) |*load| addData(s, load, ch),
                .skip => {},
            }
        }

        /// The code is whole. Tells where the cursor goes, if it moves.
        pub fn end(screen: usize, row: u8, col: u8) ?Move {
            const s = &stores[screen];
            const p = &s.parser;
            defer p.state = .skip;
            switch (p.state) {
                .start, .skip, .equals => return null,
                .value => {
                    p.cmd.set(p.key, p.value[0..p.len]);
                    startData(s);
                },
                .key => startData(s),
                .data => {},
            }
            const cmd = &p.cmd;
            switch (cmd.action) {
                't', 'T', 'q' => return endPiece(s, row, col),
                'p' => {
                    const i = find(s, cmd) orelse {
                        answer(cmd, cmd.id, error.ENOENT);
                        return null;
                    };
                    const move = if (cmd.wrong) error.EINVAL else put(s, i, cmd, row, col);
                    answer(cmd, s.images[i].id, if (move) |_| null else |err| err);
                    return move catch null;
                },
                'd' => if (!cmd.wrong) delete(s, cmd, row, col),
                else => answer(cmd, cmd.id, error.EINVAL),
            }
            return null;
        }

        /// The code was broken off.
        pub fn abort(screen: usize) void {
            const s = &stores[screen];
            if (s.parser.state == .data) dropLoad(s);
            s.parser.state = .skip;
        }

        /// The keys are complete.
        fn startData(s: *Store) void {
            const cmd = &s.parser.cmd;
            s.parser.state = .data;
            switch (cmd.action) {
                't', 'T', 'q' => {},
                'd' => return dropLoad(s),
                else => return,
            }
            if (s.load) |*load| if (!cmd.complete) {
                if (cmd.quiet != 0) load.cmd.quiet = cmd.quiet;
                return;
            };
            dropLoad(s);
            s.load = .{ .cmd = cmd.* };
            const load = &s.load.?;
            if (cmd.wrong or cmd.medium != 'd' or (cmd.format != 24 and cmd.format != 32) or
                cmd.width == 0 or cmd.height == 0 or cmd.width > MAX_SIDE or cmd.height > MAX_SIDE or
                (cmd.id != 0 and cmd.number != 0))
            {
                load.failed = error.EINVAL;
                return;
            }
            if (cmd.action != 'q' and cmd.id != 0) if (findId(s, cmd.id)) |old| dropImage(s, old);
            load.image = newImage(s, cmd) catch |err| {
                load.failed = err;
                return;
            };
        }

        fn newImage(s: *Store, cmd: *const Command) Error!u8 {
            const needed = Pixels.needed(@as(usize, cmd.width) * cmd.height);
            if (needed > limit) return error.ENOSPC;
            while (s.pages + needed > limit) if (!evict(s)) return error.ENOSPC;
            while (true) {
                for (&s.images, 0..) |*image, i| if (image.state == .free) {
                    s.age += 1;
                    image.* = .{ .state = .loading, .age = s.age, .w = cmd.width, .h = cmd.height };
                    return @intCast(i);
                };
                if (!evict(s)) return error.ENOSPC;
            }
        }

        fn addData(s: *Store, load: *Load, ch: u8) void {
            if (load.failed != null) return;
            const val = (load.code.next(ch) catch {
                load.failed = error.EINVAL;
                return;
            }) orelse return;
            load.pixel |= @as(u32, val) << @intCast(load.bytes * 8);
            load.bytes += 1;
            if (load.bytes * 8 < load.cmd.format) return;
            if (load.bytes == 3) load.pixel |= 0xFF00_0000;
            store(s, load, load.pixel) catch |err| {
                load.failed = err;
            };
            load.pixel = 0;
            load.bytes = 0;
        }

        fn store(s: *Store, load: *Load, pixel: u32) Error!void {
            const image = &s.images[load.image.?];
            if (load.at == @as(usize, image.w) * image.h) return error.EINVAL;
            const px = &image.pixels;
            const page = load.at / PAGE_PIXELS;
            if (load.at % PAGE_PIXELS == 0) {
                if (px.root == null) px.root = @ptrCast(try take(s, px));
                const root = px.root.?;
                if (root[page / FAN] == null) root[page / FAN] = @ptrCast(try take(s, px));
                root[page / FAN].?[page % FAN] = @ptrCast(try take(s, px));
            }
            px.root.?[page / FAN].?[page % FAN].?[load.at % PAGE_PIXELS] = pixel;
            load.at += 1;
        }

        fn take(s: *Store, px: *Pixels) Error![*]align(PAGE) u8 {
            while (true) {
                if (alloc.?(1)) |page| {
                    px.pages += 1;
                    s.pages += 1;
                    return page;
                }
                if (!evict(s)) return error.ENOSPC;
            }
        }

        fn endPiece(s: *Store, row: u8, col: u8) ?Move {
            const load = &(s.load orelse return null);
            load.code.endPiece();
            if (s.parser.cmd.more) return null;
            defer s.load = null;
            const cmd = &load.cmd;
            if (load.failed == null and (load.bytes != 0 or load.at != @as(usize, cmd.width) * cmd.height)) load.failed = error.EINVAL;
            const i = load.image orelse {
                answer(cmd, cmd.id, load.failed);
                return null;
            };
            if (load.failed != null or cmd.action == 'q') {
                dropImage(s, i);
                answer(cmd, cmd.id, load.failed);
                return null;
            }
            const image = &s.images[i];
            image.state = .ready;
            image.id = if (cmd.number != 0) freeId(s) else cmd.id;
            image.number = cmd.number;
            const id = image.id;
            var move: ?Move = null;
            var failed: ?Error = null;
            if (cmd.action == 'T') {
                if (put(s, i, cmd, row, col)) |m| move = m else |err| failed = err;
            }
            dropUnused(s, i);
            answer(cmd, id, failed);
            return move;
        }

        fn answer(cmd: *const Command, id: u32, failed: ?Error) void {
            if (cmd.id == 0 and cmd.number == 0) return;
            if (cmd.quiet >= 2 or (cmd.quiet == 1 and failed == null)) return;
            var buf: [96]u8 = undefined;
            var w = std.Io.Writer.fixed(&buf);
            w.print("\x1b_Gi={d}", .{id}) catch return;
            if (cmd.number != 0) w.print(",I={d}", .{cmd.number}) catch return;
            if (cmd.place != 0) w.print(",p={d}", .{cmd.place}) catch return;
            w.writeAll(if (failed) |err| switch (err) {
                error.EINVAL => ";EINVAL:bad or unknown value",
                error.ENOENT => ";ENOENT:no such picture",
                error.ENOSPC => ";ENOSPC:no room",
            } else ";OK") catch return;
            w.writeAll("\x1b\\") catch return;
            reply(w.buffered());
        }

        // --- The pictures ---

        fn findId(s: *const Store, id: u32) ?u8 {
            for (&s.images, 0..) |*image, i| if (image.state == .ready and image.id == id) return @intCast(i);
            return null;
        }

        /// By its id, or the newest one with a number.
        fn find(s: *const Store, cmd: *const Command) ?u8 {
            if (cmd.id != 0) return findId(s, cmd.id);
            if (cmd.number == 0) return null;
            var found: ?u8 = null;
            for (&s.images, 0..) |*image, i| {
                if (image.state != .ready or image.number != cmd.number) continue;
                if (found == null or image.age > s.images[found.?].age) found = @intCast(i);
            }
            return found;
        }

        fn freeId(s: *Store) u32 {
            while (s.next_id == 0 or findId(s, s.next_id) != null) s.next_id +%= 1;
            return s.next_id;
        }

        fn isShown(s: *const Store, i: u8) bool {
            for (&s.places) |*p| if (p.used and p.image == i) return true;
            return false;
        }

        /// The oldest picture that isn't shown goes.
        fn evict(s: *Store) bool {
            var oldest: ?u8 = null;
            for (&s.images, 0..) |*image, i| {
                if (image.state != .ready or isShown(s, @intCast(i))) continue;
                if (oldest == null or image.age < s.images[oldest.?].age) oldest = @intCast(i);
            }
            dropImage(s, oldest orelse return false);
            return true;
        }

        fn dropUnused(s: *Store, i: u8) void {
            if (s.images[i].state == .ready and s.images[i].id == 0 and !isShown(s, i)) dropImage(s, i);
        }

        fn dropLoad(s: *Store) void {
            if (s.load) |load| if (load.image) |i| dropImage(s, i);
            s.load = null;
        }

        fn dropImage(s: *Store, i: u8) void {
            for (&s.places) |*p| if (p.used and p.image == i) removePlace(s, p);
            const px = &s.images[i].pixels;
            if (px.root) |root| {
                for (root) |t| if (t) |table| {
                    for (table) |page| free(@ptrCast(page orelse break), 1);
                    free(@ptrCast(table), 1);
                } else break;
                free(@ptrCast(root), 1);
            }
            s.pages -= px.pages;
            s.images[i] = .{};
        }

        // --- Where they are ---

        /// A change that can be seen.
        fn note(s: *const Store) void {
            if (s == &stores[front]) changed = true;
        }
        var front: usize = 0;

        pub fn bringToFront(screen: usize) void {
            if (screen == front) return;
            note(&stores[front]);
            front = screen;
            note(&stores[front]);
        }

        fn removePlace(s: *Store, p: *Place) void {
            p.used = false;
            s.count -= 1;
            note(s);
        }

        fn put(s: *Store, i: u8, cmd: *const Command, row: u8, col: u8) Error!Move {
            const image = &s.images[i];
            if (cmd.x >= image.w or cmd.y >= image.h or cmd.off_x >= cell_w or cmd.off_y >= cell_h) return error.EINVAL;
            if (cmd.cols > MAX_CELLS or cmd.rows > MAX_CELLS) return error.EINVAL;
            const src_w = if (cmd.w == 0) image.w - cmd.x else @min(cmd.w, image.w - cmd.x);
            const src_h = if (cmd.h == 0) image.h - cmd.y else @min(cmd.h, image.h - cmd.y);
            var w = src_w;
            var h = src_h;
            if (cmd.cols != 0) w = cmd.cols * cell_w - cmd.off_x;
            if (cmd.rows != 0) h = cmd.rows * cell_h - cmd.off_y;
            if (cmd.cols != 0 and cmd.rows == 0) h = scaled(src_h, w, src_w);
            if (cmd.rows != 0 and cmd.cols == 0) w = scaled(src_w, h, src_h);
            if (w > MAX_CELLS * cell_w or h > MAX_CELLS * cell_h) return error.EINVAL;
            const cols = std.math.divCeil(u32, w + cmd.off_x, cell_w) catch unreachable;
            const rows = std.math.divCeil(u32, h + cmd.off_y, cell_h) catch unreachable;

            if (cmd.place != 0) for (&s.places) |*p| {
                if (p.used and p.image == i and p.id == cmd.place) removePlace(s, p);
            };
            const p = for (&s.places) |*p| {
                if (!p.used) break p;
            } else return error.ENOSPC;
            s.age += 1;
            p.* = .{
                .used = true,
                .image = i,
                .id = cmd.place,
                .z = cmd.z,
                .age = s.age,
                .row = row,
                .col = col,
                .cols = @intCast(cols),
                .top = row,
                .bottom = @intCast(row + rows - 1),
                .off_x = cmd.off_x,
                .off_y = cmd.off_y,
                .src_x = cmd.x,
                .src_y = cmd.y,
                .src_w = src_w,
                .src_h = src_h,
                .w = w,
                .h = h,
            };
            s.count += 1;
            note(s);
            return if (cmd.keep_cursor) .{ .rows = 0, .cols = 0 } else .{ .rows = @intCast(rows - 1), .cols = @intCast(cols) };
        }

        /// `n` x `to` / `from`, at least 1.
        fn scaled(n: u32, to: u32, from: u32) u32 {
            return @intCast(@min(std.math.maxInt(u32), @max(1, (@as(u64, n) * to + from / 2) / from)));
        }

        /// The rows `first` to `last` have moved by `by`, and what leaves them is gone.
        pub fn scrolled(screen: usize, first: u8, last: u8, by: u8, up: bool) void {
            const s = &stores[screen];
            if (s.count == 0) return;
            const all = first == 0 and last == ROWS - 1;
            const n: i16 = if (up) -@as(i16, by) else by;
            for (&s.places) |*p| {
                if (!p.used) continue;
                // A picture that is only partly in the region stays.
                if (!all and (p.top < first or @min(p.bottom, ROWS - 1) > last)) continue;
                p.row += n;
                p.top += n;
                p.bottom += n;
                if (!all) {
                    p.top = @max(p.top, first);
                    p.bottom = @min(p.bottom, last);
                }
                const gone = p.bottom < 0 or p.top >= ROWS or p.bottom < p.top;
                note(s);
                if (gone) {
                    removePlace(s, p);
                    dropUnused(s, p.image);
                }
            }
        }

        /// The screen was cleared: all places go, and the pictures that have no id.
        pub fn erase(screen: usize) void {
            const s = &stores[screen];
            if (s.count == 0) return;
            for (&s.places) |*p| if (p.used) {
                removePlace(s, p);
                dropUnused(s, p.image);
            };
        }

        /// As after power-on.
        pub fn clear(screen: usize) void {
            const s = &stores[screen];
            for (&s.images, 0..) |*image, i| if (image.state != .free) dropImage(s, @intCast(i));
            s.load = null;
            s.next_id = 0;
            s.parser.state = .skip;
        }

        fn delete(s: *Store, cmd: *const Command, row: u8, col: u8) void {
            const what = std.ascii.toLower(cmd.delete);
            const data = what != cmd.delete;
            switch (what) {
                'i', 'n', 'r' => {
                    const newest = if (what == 'n') find(s, &.{ .number = cmd.number }) else null;
                    for (&s.images, 0..) |*image, n| {
                        const i: u8 = @intCast(n);
                        if (image.state != .ready) continue;
                        const meant = switch (what) {
                            'i' => cmd.id != 0 and image.id == cmd.id,
                            'n' => newest == i,
                            else => image.id != 0 and image.id >= cmd.x and image.id <= cmd.y,
                        };
                        if (!meant) continue;
                        for (&s.places) |*p| {
                            if (p.used and p.image == i and (what == 'r' or cmd.place == 0 or p.id == cmd.place)) removePlace(s, p);
                        }
                        if (data and !isShown(s, i)) dropImage(s, i) else dropUnused(s, i);
                    }
                },
                'a', 'c', 'p', 'q', 'x', 'y', 'z' => for (&s.places) |*p| {
                    if (!p.used) continue;
                    const hit = switch (what) {
                        'a' => true,
                        'c' => p.covers(row, col),
                        'p' => cmd.x > 0 and cmd.y > 0 and p.covers(cmd.y - 1, cmd.x - 1),
                        'q' => cmd.x > 0 and cmd.y > 0 and p.covers(cmd.y - 1, cmd.x - 1) and p.z == cmd.z,
                        'x' => cmd.x > 0 and cmd.x - 1 >= p.col and cmd.x - 1 < @as(u32, p.col) + p.cols,
                        'y' => cmd.y > 0 and cmd.y - 1 >= p.top and cmd.y - 1 <= p.bottom,
                        else => p.z == cmd.z,
                    };
                    if (!hit) continue;
                    removePlace(s, p);
                    if (data and !isShown(s, p.image)) dropImage(s, p.image) else dropUnused(s, p.image);
                },
                else => {},
            }
        }

        // --- Drawing ---

        pub const Cover = std.StaticBitSet(ROWS * COLS);

        /// The cells of the front screen that have a picture.
        pub fn cover(set: *Cover) void {
            set.* = .empty;
            const s = &stores[front];
            if (s.count == 0) return;
            for (&s.places) |*p| {
                if (!p.used or p.col >= COLS) continue;
                const last: i16 = @min(p.bottom, ROWS - 1);
                var row: i16 = @max(p.top, 0);
                while (row <= last) : (row += 1) {
                    const from = @as(usize, @intCast(row)) * COLS;
                    set.setRangeValue(.{ .start = from + p.col, .end = from + @min(COLS, @as(usize, p.col) + p.cols) }, true);
                }
            }
        }

        /// What is on a cell, the lowest first.
        pub const Layers = struct {
            list: [DEEP]*const Place = undefined,
            len: usize = 0,
            row: u32,
            col: u32,

            /// Mixes the pictures into line `y` of the cell. First those under the
            /// text, then the others. `plain`: the background is the usual one.
            /// `swap`: blue is in bits 0-7 of a pixel, and not red.
            pub fn mix(self: *const Layers, y: usize, line: []u32, part: enum { under, over }, plain: bool, swap: bool) void {
                for (self.list[0..self.len]) |p| {
                    if ((p.z < 0) != (part == .under)) continue;
                    if (p.z < UNDER_BACKGROUND and !plain) continue;
                    self.mixOne(p, y, line, swap);
                }
            }

            fn mixOne(self: *const Layers, p: *const Place, y: usize, line: []u32, swap: bool) void {
                // Both are from the top left corner of the picture's first cell.
                const line_y: u32 = @as(u32, @intCast(@as(i32, @intCast(self.row)) - p.row)) * cell_h + @as(u32, @intCast(y));
                if (line_y < p.off_y or line_y - p.off_y >= p.h) return;
                const image = &stores[front].images[p.image];
                const from = @as(usize, p.src_y + place(line_y - p.off_y, p.src_h, p.h)) * image.w + p.src_x;
                const first = (self.col - p.col) * cell_w;
                for (line, first..) |*out, n| {
                    const x: u32 = @intCast(n);
                    if (x < p.off_x) continue;
                    if (x - p.off_x >= p.w) return;
                    const pixel = image.pixels.at(from + place(x - p.off_x, p.src_w, p.w));
                    out.* = blend(out.*, if (swap) swapped(pixel) else pixel);
                }
            }
        };

        /// Which one of `n` is at `at` of `of`. All are below 2^17 and 2^14.
        fn place(at: u32, n: u32, of: u32) u32 {
            return if (n == of) at else at * n / of;
        }

        pub fn layers(cell: usize) Layers {
            const s = &stores[front];
            var l: Layers = .{ .row = @intCast(cell / COLS), .col = @intCast(cell % COLS) };
            for (&s.places) |*p| {
                if (!p.covers(l.row, l.col)) continue;
                var at = l.len;
                while (at > 0 and isAbove(s, l.list[at - 1], p)) : (at -= 1) {}
                if (l.len == DEEP) continue;
                std.mem.copyBackwards(*const Place, l.list[at + 1 .. l.len + 1], l.list[at..l.len]);
                l.list[at] = p;
                l.len += 1;
            }
            return l;
        }

        fn isAbove(s: *const Store, a: *const Place, b: *const Place) bool {
            if (a.z != b.z) return a.z > b.z;
            const ids = [2]u32{ s.images[a.image].id, s.images[b.image].id };
            return if (ids[0] != ids[1]) ids[0] > ids[1] else a.age > b.age;
        }
    };
}

fn swapped(pixel: u32) u32 {
    return (pixel & 0xFF00_FF00) | (pixel & 0xFF) << 16 | (pixel >> 16 & 0xFF);
}

/// `over` covers `under` by its bits 24-31. The result has none there.
fn blend(under: u32, over: u32) u32 {
    const a = over >> 24;
    if (a == 255) return over & 0xFF_FFFF;
    if (a == 0) return under;
    var out: u32 = 0;
    inline for (.{ 0, 8, 16 }) |shift| {
        const sum = (over >> shift & 0xFF) * a + (under >> shift & 0xFF) * (255 - a) + 127;
        out |= sum / 255 << shift;
    }
    return out;
}

/// Keeps the picture codes (`ESC _` to `ESC \`) from a second terminal, such as the
/// serial port beside the screen that shows them.
pub const Filter = struct {
    state: enum { text, esc, code, code_esc } = .text,

    /// False, with nothing changed, if `send` had no room.
    pub fn write(self: *Filter, ch: u8, send: *const fn (ch: u8) bool) bool {
        switch (self.state) {
            .text => {
                if (ch != 0x1B) return send(ch);
                self.state = .esc;
            },
            .esc => {
                if (ch == '_') {
                    self.state = .code;
                    return true;
                }
                // It goes out in two steps: the second can wait.
                if (!send(0x1B)) return false;
                self.state = .text;
                return self.write(ch, send);
            },
            .code => self.state = switch (ch) {
                0x07, 0x18, 0x1A => .text,
                0x1B => .code_esc,
                else => .code,
            },
            .code_esc => {
                self.state = .text;
                if (ch == '\\') return true;
                self.state = .esc; // a new sequence, whose ESC was held back
                return self.write(ch, send);
            },
        }
        return true;
    }
};

// --- Host unit tests ---

const Test = struct {
    const P = Pictures(2, 4, 8, reply);
    var answers: [256]u8 = undefined;
    var answered: usize = 0;
    var taken: usize = 0;
    var available: usize = 0;

    fn reply(bytes: []const u8) void {
        @memcpy(answers[answered..][0..bytes.len], bytes);
        answered += bytes.len;
    }
    fn alloc(count: usize) ?[*]align(PAGE) u8 {
        if (taken + count > available) return null;
        taken += count;
        const mem = std.testing.allocator.alignedAlloc(u8, .fromByteUnits(PAGE), count * PAGE) catch return null;
        @memset(mem, 0);
        return mem.ptr;
    }
    fn free(ptr: [*]align(PAGE) u8, count: usize) void {
        taken -= count;
        std.testing.allocator.free(ptr[0 .. count * PAGE]);
    }
    /// Characters of 4 x 2 pixels.
    fn start(pages: usize) void {
        for (0..2) |s| P.clear(s);
        P.front = 0;
        answered = 0;
        available = 1000;
        P.setCell(4, 2);
        P.setMemory(alloc, free, pages);
    }
    fn sendTo(screen: usize, text: []const u8, row: u8, col: u8) ?Move {
        P.start(screen);
        for (text) |ch| P.byte(screen, ch);
        return P.end(screen, row, col);
    }
    fn send(text: []const u8, row: u8, col: u8) ?Move {
        return sendTo(0, text, row, col);
    }
    fn expectAnswer(wanted: []const u8) !void {
        defer answered = 0;
        try std.testing.expectEqualStrings(wanted, answers[0..answered]);
    }
    /// The pixels of a line of a cell with black behind them.
    fn line(row: usize, col: usize, y: usize) [4]u32 {
        var out: [4]u32 = @splat(0);
        const l = P.layers(row * 8 + col);
        l.mix(y, &out, .under, true, false);
        l.mix(y, &out, .over, true, false);
        return out;
    }
    /// The cells with a picture, a letter for each.
    fn covered(buf: *[32]u8) []const u8 {
        var set: P.Cover = undefined;
        P.cover(&set);
        for (buf, 0..) |*b, i| b.* = if (set.isSet(i)) 'x' else '.';
        return buf;
    }
};

// Red, green, blue and white: 2 x 2 pixels.
const FOUR = "/wAAAP8AAAD/////";

test "a picture arrives in pieces, is shown, and answers" {
    Test.start(100);
    defer for (0..2) |s| Test.P.clear(s);
    try std.testing.expectEqual(null, Test.send("Ga=t,f=24,s=2,v=2,i=7,m=1;/wAA", 0, 0));
    try Test.expectAnswer("");
    try std.testing.expectEqual(null, Test.send("Gm=1;AP8A", 0, 0));
    try std.testing.expectEqual(null, Test.send("Gm=0;AAD/////", 0, 0));
    try Test.expectAnswer("\x1b_Gi=7;OK\x1b\\");
    try std.testing.expectEqual(3, Test.taken);
    const move = Test.send("Ga=p,i=7,p=3,X=1", 1, 2).?;
    try std.testing.expectEqual(Move{ .rows = 0, .cols = 1 }, move);
    try Test.expectAnswer("\x1b_Gi=7,p=3;OK\x1b\\");
    try std.testing.expectEqual([4]u32{ 0, 0xFF, 0xFF00, 0 }, Test.line(1, 2, 0));
    try std.testing.expectEqual([4]u32{ 0, 0xFF0000, 0xFFFFFF, 0 }, Test.line(1, 2, 1));
    // The same place again moves it.
    _ = Test.send("Ga=p,i=7,p=3,q=1", 0, 0);
    try Test.expectAnswer("");
    try std.testing.expectEqual([4]u32{ 0, 0, 0, 0 }, Test.line(1, 2, 0));
    try std.testing.expectEqual([4]u32{ 0xFF, 0xFF00, 0, 0 }, Test.line(0, 0, 0));
    // Another picture with the id takes the place of the old one.
    _ = Test.send("Ga=T,f=32,s=1,v=1,i=7,q=2;AQIDgA==", 2, 0);
    try std.testing.expectEqual(0, Test.line(0, 0, 0)[0]);
    try std.testing.expectEqual(0x020101, Test.line(2, 0, 0)[0]); // half of it
    try std.testing.expectEqual(3, Test.taken);
}

test "scaled, a part of the picture, and its size in cells" {
    Test.start(100);
    defer Test.P.clear(0);
    var move = Test.send("Ga=T,f=24,s=2,v=2,c=2,r=2,i=1,q=1;" ++ FOUR, 0, 6).?;
    try std.testing.expectEqual(Move{ .rows = 1, .cols = 2 }, move);
    try std.testing.expectEqual(@as([4]u32, @splat(0xFF)), Test.line(0, 6, 1));
    try std.testing.expectEqual(@as([4]u32, @splat(0xFF00)), Test.line(0, 7, 0));
    try std.testing.expectEqual(@as([4]u32, @splat(0xFF0000)), Test.line(1, 6, 0));
    _ = Test.send("Ga=d", 0, 0);
    // Two columns are 8 pixels, and so are as many lines: 4 rows.
    move = Test.send("Ga=p,i=1,c=2,q=1", 0, 0).?;
    try std.testing.expectEqual(Move{ .rows = 3, .cols = 2 }, move);
    _ = Test.send("Ga=d", 0, 0);
    move = Test.send("Ga=p,i=1,x=1,w=5,C=1,q=1", 0, 0).?;
    try std.testing.expectEqual(Move{ .rows = 0, .cols = 0 }, move);
    try std.testing.expectEqual([4]u32{ 0xFF00, 0, 0, 0 }, Test.line(0, 0, 0));
    try std.testing.expectEqual([4]u32{ 0xFFFFFF, 0, 0, 0 }, Test.line(0, 0, 1));
}

test "wrong codes answer with an error and leave nothing behind" {
    Test.start(100);
    const wrong = [_][]const u8{
        "Ga=t,f=24,s=2,v=2,i=1;/wAA", // too short
        "Ga=t,f=24,s=1,v=1,i=1;" ++ FOUR, // too long
        "Ga=t,f=24,s=1,v=1,i=1;/w*A",
        "Ga=t,f=100,s=1,v=1,i=1;AAAA",
        "Ga=t,f=24,s=1,v=1,i=1,o=z;AAAA",
        "Ga=t,f=24,t=f,s=1,v=1,i=1;AAAA",
        "Ga=t,f=24,s=0,v=1,i=1;AAAA",
        "Ga=t,f=24,s=10001,v=1,i=1;AAAA",
        "Ga=T,U=1,f=24,s=1,v=1,i=1;AAAA",
        "Ga=f,i=1;AAAA",
        "Ga=t,f=24,s=99999999999,v=1,i=1;AAAA",
    };
    for (wrong) |text| {
        errdefer std.debug.print("{s}\n", .{text});
        try std.testing.expectEqual(null, Test.send(text, 0, 0));
        try Test.expectAnswer("\x1b_Gi=1;EINVAL:bad or unknown value\x1b\\");
        try std.testing.expectEqual(0, Test.taken);
    }
    _ = Test.send("Ga=p,i=9", 0, 0);
    try Test.expectAnswer("\x1b_Gi=9;ENOENT:no such picture\x1b\\");
    for ([_][]const u8{ "", "G", "X;abc", "Ga", "G=,=;", "Gm=1;AAAA", "Ga=T,f=24,s=1,v=1,c=5000;AAAA", "Ga=p", "Ga=d,d=?", "Gm=0;" }) |text| _ = Test.send(text, 0, 0);
    try Test.expectAnswer("");
    try std.testing.expectEqual(0, Test.taken);
    // A question isn't kept, and a broken code takes its picture with it.
    _ = Test.send("Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA", 0, 0);
    try Test.expectAnswer("\x1b_Gi=31;OK\x1b\\");
    _ = Test.send("Ga=t,f=24,s=2,v=2,i=1,m=1;/wAA", 0, 0);
    try std.testing.expectEqual(3, Test.taken);
    Test.P.start(0);
    for ("Gm=0;AP") |ch| Test.P.byte(0, ch);
    Test.P.abort(0);
    try std.testing.expectEqual(0, Test.taken);
}

test "deleting: by id, number, place, column, row, order, and all" {
    const Case = struct { []const u8, []const u8, usize };
    for ([_]Case{
        .{ "Ga=d", "................................", 9 },
        .{ "Ga=d,d=A", "................................", 0 },
        .{ "Ga=d,d=i,i=1", "...x...............xx......xx...", 9 },
        .{ "Ga=d,d=I,i=1", "...x...............xx......xx...", 6 },
        .{ "Ga=d,d=I,i=2,p=5", "xx......xx.........xx......xx...", 6 },
        .{ "Ga=d,d=N,I=4", "xx.x....xx......................", 6 },
        .{ "Ga=d,d=p,x=2,y=2", "...x...............xx......xx...", 9 },
        .{ "Ga=d,d=c", "...x...............xx......xx...", 9 },
        .{ "Ga=d,d=q,x=1,y=1,z=3", "xx.x....xx.........xx......xx...", 9 },
        .{ "Ga=d,d=X,x=4", "xx......xx......................", 3 },
        .{ "Ga=d,d=y,y=3", "xx.x....xx......................", 9 },
        .{ "Ga=d,d=Z,z=-2", "xx......xx.........xx......xx...", 6 },
        .{ "Ga=d,d=R,x=1,y=2", "...................xx......xx...", 3 },
    }, 0..) |case, n| {
        errdefer std.debug.print("case {d}: {s}\n", .{ n, case[0] });
        Test.start(100);
        defer Test.P.clear(0);
        _ = Test.send("Ga=T,f=24,s=2,v=2,c=2,r=2,i=1;" ++ FOUR, 0, 0);
        _ = Test.send("Ga=T,f=24,s=2,v=2,i=2,p=5,z=-2;" ++ FOUR, 0, 3);
        _ = Test.send("Ga=T,f=24,s=2,v=2,c=2,r=2,I=4;" ++ FOUR, 2, 3);
        try Test.expectAnswer("\x1b_Gi=1;OK\x1b\\\x1b_Gi=2,p=5;OK\x1b\\\x1b_Gi=3,I=4;OK\x1b\\");
        _ = Test.send(case[0], 0, 0);
        var buf: [32]u8 = undefined;
        try std.testing.expectEqualStrings(case[1], Test.covered(&buf));
        try std.testing.expectEqual(case[2], Test.taken);
    }
}

test "pictures scroll with the text and are cut at the edge of a region" {
    Test.start(100);
    defer Test.P.clear(0);
    var buf: [32]u8 = undefined;
    const P = Test.P;
    _ = Test.send("Ga=T,f=24,s=2,v=2,c=1,r=2;" ++ FOUR, 1, 0);
    P.scrolled(0, 0, 3, 2, true);
    try std.testing.expectEqualStrings("x...............................", Test.covered(&buf));
    try std.testing.expectEqual([4]u32{ 0xFF0000, 0xFF0000, 0xFFFFFF, 0xFFFFFF }, Test.line(0, 0, 0));
    P.scrolled(0, 0, 3, 1, false); // what was above the screen isn't lost
    try std.testing.expectEqualStrings("x.......x.......................", Test.covered(&buf));
    P.scrolled(0, 1, 3, 1, true); // only a part of it is in the region
    try std.testing.expectEqualStrings("x.......x.......................", Test.covered(&buf));
    P.scrolled(0, 0, 2, 2, false);
    try std.testing.expectEqualStrings("................x...............", Test.covered(&buf));
    try std.testing.expectEqual([4]u32{ 0xFF, 0xFF, 0xFF00, 0xFF00 }, Test.line(2, 0, 0));
    P.scrolled(0, 0, 2, 2, true); // and there it is
    try std.testing.expectEqualStrings("x...............................", Test.covered(&buf));
    try std.testing.expectEqual(3, Test.taken);
    P.scrolled(0, 0, 2, 1, true);
    try std.testing.expectEqual(0, Test.taken); // it had no id
}

test "the order of the pictures, and what a background hides" {
    Test.start(100);
    defer Test.P.clear(0);
    _ = Test.send("Ga=T,f=24,s=1,v=1,c=1,r=1,z=-2000000000;AQAA", 0, 0);
    try std.testing.expectEqual(1, Test.line(0, 0, 0)[0]);
    var out = [1]u32{0xAA};
    Test.P.layers(0).mix(0, &out, .under, false, false);
    try std.testing.expectEqual(0xAA, out[0]);
    _ = Test.send("Ga=T,f=24,s=1,v=1,c=1,r=1,z=5;BQAA", 0, 0);
    _ = Test.send("Ga=T,f=24,s=1,v=1,c=1,r=1;AgAA", 0, 0);
    try std.testing.expectEqual(5, Test.line(0, 0, 0)[0]);
    _ = Test.send("Ga=d,d=z,z=5", 0, 0);
    try std.testing.expectEqual(2, Test.line(0, 0, 0)[0]);
    Test.P.layers(0).mix(0, &out, .over, true, true); // red is elsewhere
    try std.testing.expectEqual(0x020000, out[0]);
}

test "the limit: old pictures go first, never one that is shown" {
    Test.start(9); // three small ones
    defer for (0..2) |s| Test.P.clear(s);
    _ = Test.send("Ga=T,f=24,s=1,v=1,i=1,q=1;AQAA", 0, 0);
    _ = Test.send("Ga=t,f=24,s=1,v=1,i=2,q=1;AgAA", 0, 0);
    _ = Test.send("Ga=t,f=24,s=1,v=1,i=3,q=1;AwAA", 0, 0);
    _ = Test.send("Ga=t,f=24,s=1,v=1,i=4,q=1;BAAA", 0, 0);
    try Test.expectAnswer("");
    try std.testing.expectEqual(9, Test.taken);
    _ = Test.send("Ga=p,i=2,q=1", 0, 0);
    try Test.expectAnswer("\x1b_Gi=2;ENOENT:no such picture\x1b\\");
    _ = Test.send("Ga=p,i=3,q=1", 0, 0);
    _ = Test.send("Ga=p,i=4,q=1", 0, 0);
    _ = Test.send("Ga=t,f=24,s=1,v=1,i=5,q=1;BQAA", 0, 0);
    try Test.expectAnswer("\x1b_Gi=5;ENOSPC:no room\x1b\\");
    _ = Test.send("Ga=t,f=24,s=5000,v=5000,i=6,q=1;BQAA", 0, 0);
    try Test.expectAnswer("\x1b_Gi=6;ENOSPC:no room\x1b\\");
    // The other screen has its own limit, but the memory can be at its end.
    _ = Test.sendTo(1, "Ga=t,f=24,s=1,v=1,i=5,q=1;BQAA", 0, 0);
    try std.testing.expectEqual(12, Test.taken);
    Test.available = 14;
    _ = Test.sendTo(1, "Ga=t,f=24,s=1,v=1,i=6;BQAA", 0, 0); // number 5 goes
    try Test.expectAnswer("\x1b_Gi=6;OK\x1b\\");
    try std.testing.expectEqual(12, Test.taken);
    Test.available = 11;
    _ = Test.sendTo(1, "Ga=T,f=24,s=1,v=1,i=7;BQAA", 0, 0);
    try Test.expectAnswer("\x1b_Gi=7;ENOSPC:no room\x1b\\");
    try std.testing.expectEqual(9, Test.taken);
}

test "a picture of more than one page, and its screen comes to the front" {
    Test.start(1000);
    defer for (0..2) |s| Test.P.clear(s);
    const P = Test.P;
    var pixels: [6000]u32 = undefined;
    for (&pixels, 0..) |*p, i| p.* = std.mem.nativeToLittle(u32, @as(u32, @intCast(i)) | 0xFF00_0000);
    var text: [32000]u8 = undefined;
    P.start(1);
    for ("Ga=T,s=3000,v=2,c=8,i=1;") |ch| P.byte(1, ch);
    for (std.base64.standard.Encoder.encode(&text, std.mem.sliceAsBytes(&pixels))) |ch| P.byte(1, ch);
    P.changed = false;
    _ = P.end(1, 0, 0);
    try std.testing.expect(!P.changed);
    try std.testing.expectEqual(0, Test.line(0, 0, 0)[1]);
    P.bringToFront(1);
    try std.testing.expect(P.changed);
    // 3000 x 2 on 32 x 1.
    try std.testing.expectEqual(1 * 3000 / 32, Test.line(0, 0, 0)[1]);
    try std.testing.expectEqual(31 * 3000 / 32, Test.line(0, 7, 0)[3]);
    try std.testing.expectEqual(8, Test.taken);
}

test "the filter for a second terminal" {
    const Out = struct {
        var buf: [64]u8 = undefined;
        var len: usize = 0;
        var room: usize = 0;
        fn send(ch: u8) bool {
            if (room == 0) return false;
            room -= 1;
            buf[len] = ch;
            len += 1;
            return true;
        }
    };
    var f: Filter = .{};
    for ("a\x1b[1mb\x1b_Ga=T;AAAA\x1b\\c\x1b\x1b]0;t\x07\x1b_x\x1b[H\x1b_y\x18d") |ch| while (!f.write(ch, Out.send)) {
        Out.room = 1;
    };
    try std.testing.expectEqualStrings("a\x1b[1mbc\x1b\x1b]0;t\x07\x1b[Hd", Out.buf[0..Out.len]);
}
