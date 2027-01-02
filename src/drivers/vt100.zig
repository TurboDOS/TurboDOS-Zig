//! A VT100 with ANSI colours on a screen of character cells.
//!
//! Turns the bytes that the kernel and programs print into cells. Knows no
//! hardware: `Dev` is a struct with these functions, row and column from 0:
//!
//!   cols, rows            the size, at most 255 each
//!   put(row, col, cell)   writes a cell: character in bits 0-7 (code page 437),
//!                         foreground 8-11, background 12-15 (bit 0 red, 1 green,
//!                         2 blue, 3 bright)
//!   get(row, col)         reads it back
//!   roll(up)              moves the whole picture one row; the row that comes
//!                         in may hold anything
//!   cursor(row, col, on)  shows or hides the cursor
//!   reply(bytes)          answers to the program, as if they were typed
//!
//! `Dev.pictures` is optional, for a screen that can show pictures too. It gets
//! what is in `ESC _` codes, and hears what happens to the text (`vga_text.zig`).
//!
//! Not there: 132 columns, double-size characters, smooth scrolling, the bell,
//! and blinking, which is ignored. Underlined text is cyan.

pub fn Vt100(comptime Dev: type) type {
    return struct {
        const Self = @This();
        const COLS = Dev.cols;
        const ROWS = Dev.rows;
        const MAX_PARAMS = 16;
        const DEFAULT_FG = 7;
        const DEFAULT_BG = 0;
        const pictures = if (@hasDecl(Dev, "pictures")) Dev.pictures else void;
        const has_pictures = pictures != void;

        const Look = struct {
            fg: u4 = DEFAULT_FG,
            bg: u4 = DEFAULT_BG,
            bold: bool = false,
            underline: bool = false,
            inverse: bool = false,
            hidden: bool = false,

            fn cell(self: Look, ch: u8) u16 {
                var fg = self.fg;
                var bg = self.bg;
                if (self.underline and fg == DEFAULT_FG) fg = 6;
                if (self.bold) fg |= 8;
                if (self.inverse) {
                    const t = fg;
                    fg = bg;
                    bg = t;
                }
                if (self.hidden) fg = bg;
                return @as(u16, ch) | @as(u16, fg) << 8 | @as(u16, bg) << 12;
            }
        };

        const Position = struct {
            row: u8 = 0,
            col: u8 = 0,
            /// The last column has been written: the next character goes to the
            /// next line.
            wrap: bool = false,
            look: Look = .{},
            /// G0 and G1 have the line-drawing characters.
            drawing: [2]bool = .{ false, false },
            shifted: bool = false,
            origin: bool = false,
        };

        const State = enum { ground, escape, charset0, charset1, skip_one, csi, string, string_escape };

        at: Position = .{},
        saved: Position = .{},
        /// The rows that scroll.
        first: u8 = 0,
        last: u8 = ROWS - 1,
        autowrap: bool = true,
        insert: bool = false,
        newline: bool = false,
        cursor_on: bool = true,
        tabs: [COLS]bool = defaultTabs(),
        state: State = .ground,
        params: [MAX_PARAMS]u16 = @splat(0),
        count: usize = 0,
        /// '?' or another mark at the start of a control sequence.
        mark: u8 = 0,
        intermediate: bool = false,
        /// The string is a code for `pictures`.
        picture: bool = false,

        fn defaultTabs() [COLS]bool {
            var t: [COLS]bool = undefined;
            for (&t, 0..) |*stop, i| stop.* = i % 8 == 0;
            return t;
        }

        /// Back to the state after power-on, with an empty screen.
        pub fn reset(self: *Self) void {
            self.* = .{};
            if (has_pictures) pictures.clear();
            self.eraseRows(0, ROWS);
            self.showCursor();
        }

        pub fn write(self: *Self, bytes: []const u8) void {
            for (bytes) |ch| self.step(ch);
            self.showCursor();
        }

        pub fn put(self: *Self, ch: u8) void {
            self.step(ch);
            self.showCursor();
        }

        pub fn showCursor(self: *const Self) void {
            Dev.cursor(self.at.row, self.at.col, self.cursor_on);
        }

        fn step(self: *Self, ch: u8) void {
            switch (self.state) {
                .string => {
                    if (ch == 0x07 or ch == 0x18 or ch == 0x1A) self.state = .ground;
                    if (ch == 0x1B) self.state = .string_escape;
                    if (has_pictures and self.picture) {
                        if (self.state == .string) pictures.byte(ch);
                        if (self.state == .ground) self.endPicture(false);
                    }
                    return;
                },
                // Anything but the end of the string starts a new sequence.
                .string_escape => {
                    self.state = .escape;
                    if (has_pictures and self.picture) self.endPicture(ch == '\\');
                    if (ch == '\\') {
                        self.state = .ground;
                        return;
                    }
                },
                else => {},
            }
            // Control characters work in the middle of a sequence too.
            if (ch < 0x20) return self.control(ch);
            switch (self.state) {
                .ground => if (ch != 0x7F) self.print(ch),
                .escape => self.escape(ch),
                .charset0, .charset1 => {
                    self.at.drawing[@intFromBool(self.state == .charset1)] = ch == '0' or ch == '2';
                    self.state = .ground;
                },
                .skip_one => self.state = .ground,
                .csi => self.csi(ch),
                .string, .string_escape => unreachable,
            }
        }

        /// The cursor goes to the last row of a new picture, right of it.
        noinline fn endPicture(self: *Self, whole: bool) void {
            self.picture = false;
            if (!whole) return pictures.abort();
            const move = pictures.end(self.at.row, self.at.col) orelse return;
            for (0..move.rows) |_| self.lineFeed();
            if (move.cols != 0) self.setColumn(@as(u16, self.at.col) + move.cols);
        }

        fn control(self: *Self, ch: u8) void {
            switch (ch) {
                0x08 => {
                    self.at.col -|= 1;
                    self.at.wrap = false;
                },
                0x09 => self.tab(),
                0x0A, 0x0B, 0x0C => {
                    if (self.newline) self.at.col = 0;
                    self.lineFeed();
                },
                0x0D => {
                    self.at.col = 0;
                    self.at.wrap = false;
                },
                0x0E => self.at.shifted = true,
                0x0F => self.at.shifted = false,
                0x18, 0x1A => self.state = .ground,
                0x1B => self.state = .escape,
                else => {},
            }
        }

        fn print(self: *Self, ch: u8) void {
            if (self.at.wrap and self.autowrap) {
                self.at.col = 0;
                self.lineFeed();
            }
            self.at.wrap = false;
            if (self.insert) self.insertCells(1);
            const drawing = self.at.drawing[@intFromBool(self.at.shifted)];
            const shown = if (drawing and ch >= 0x5F and ch < 0x7F) line_drawing[ch - 0x5F] else ch;
            Dev.put(self.at.row, self.at.col, self.at.look.cell(shown));
            if (self.at.col == COLS - 1) self.at.wrap = true else self.at.col += 1;
        }

        fn tab(self: *Self) void {
            self.at.wrap = false;
            while (self.at.col < COLS - 1) {
                self.at.col += 1;
                if (self.tabs[self.at.col]) return;
            }
        }

        fn lineFeed(self: *Self) void {
            self.at.wrap = false;
            if (self.at.row == self.last) {
                self.scroll(self.first, self.last, 1, true);
            } else if (self.at.row < ROWS - 1) self.at.row += 1;
        }

        fn reverseLineFeed(self: *Self) void {
            self.at.wrap = false;
            if (self.at.row == self.first) {
                self.scroll(self.first, self.last, 1, false);
            } else if (self.at.row > 0) self.at.row -= 1;
        }

        /// Erased cells keep the colour of the background, as on a PC.
        fn blank(self: *const Self) u16 {
            const look: Look = .{ .bg = self.at.look.bg };
            return look.cell(' ');
        }

        fn eraseCells(self: *Self, row: u8, from: u8, to: u8) void {
            const empty = self.blank();
            var col = from;
            while (col < to) : (col += 1) Dev.put(row, col, empty);
        }

        fn eraseRows(self: *Self, from: u8, to: u8) void {
            var row = from;
            while (row < to) : (row += 1) self.eraseCells(row, 0, COLS);
        }

        fn copyRow(to: u8, from: u8) void {
            var col: u8 = 0;
            while (col < COLS) : (col += 1) Dev.put(to, col, Dev.get(from, col));
        }

        fn scroll(self: *Self, first: u8, last: u8, by: u16, up: bool) void {
            const size = last - first + 1;
            const n: u8 = @intCast(@min(by, size));
            if (first == 0 and last == ROWS - 1 and n < size) {
                for (0..n) |_| Dev.roll(up);
            } else {
                var i: u8 = 0;
                while (i < size - n) : (i += 1) {
                    if (up) copyRow(first + i, first + i + n) else copyRow(last - i, last - i - n);
                }
            }
            if (has_pictures) pictures.scrolled(first, last, n, up);
            if (up) self.eraseRows(last + 1 - n, last + 1) else self.eraseRows(first, first + n);
        }

        fn insertCells(self: *Self, by: u16) void {
            const n: u8 = @intCast(@min(by, COLS - self.at.col));
            var col: u8 = COLS - 1;
            while (col >= self.at.col + n) : (col -= 1) Dev.put(self.at.row, col, Dev.get(self.at.row, col - n));
            self.eraseCells(self.at.row, self.at.col, self.at.col + n);
        }

        fn deleteCells(self: *Self, by: u16) void {
            const n: u8 = @intCast(@min(by, COLS - self.at.col));
            var col = self.at.col;
            while (col < COLS - n) : (col += 1) Dev.put(self.at.row, col, Dev.get(self.at.row, col + n));
            self.eraseCells(self.at.row, COLS - n, COLS);
        }

        fn escape(self: *Self, ch: u8) void {
            self.state = .ground;
            switch (ch) {
                '[' => {
                    self.state = .csi;
                    self.params = @splat(0);
                    self.count = 0;
                    self.mark = 0;
                    self.intermediate = false;
                },
                ']', 'P', 'X', '^', '_' => {
                    self.state = .string;
                    if (has_pictures and ch == '_' and pictures.on()) {
                        self.picture = true;
                        pictures.start();
                    }
                },
                '(' => self.state = .charset0,
                ')' => self.state = .charset1,
                ' ', '#', '%', '*', '+' => self.state = .skip_one,
                '7' => self.saved = self.at,
                '8' => self.at = self.saved,
                'D' => self.lineFeed(),
                'E' => {
                    self.at.col = 0;
                    self.lineFeed();
                },
                'H' => self.tabs[self.at.col] = true,
                'M' => self.reverseLineFeed(),
                'Z' => Dev.reply("\x1b[?1;2c"),
                'c' => self.reset(),
                else => {},
            }
        }

        fn csi(self: *Self, ch: u8) void {
            switch (ch) {
                '0'...'9' => if (self.count < MAX_PARAMS) {
                    self.params[self.count] = self.params[self.count] *| 10 +| (ch - '0');
                },
                ';', ':' => self.count += 1,
                '<'...'?' => self.mark = ch,
                0x20...0x2F => self.intermediate = true,
                0x40...0x7E => {
                    self.state = .ground;
                    self.count = @min(self.count + 1, MAX_PARAMS);
                    if (self.intermediate) return;
                    if (self.mark == 0) self.command(ch) else if (self.mark == '?') switch (ch) {
                        'h' => self.privateModes(true),
                        'l' => self.privateModes(false),
                        else => {},
                    };
                },
                else => self.state = .ground,
            }
        }

        /// A count, where 0 means 1.
        fn amount(self: *const Self, i: usize) u16 {
            return @max(1, self.params[i]);
        }

        /// Row and column from 1.
        fn moveTo(self: *Self, row: u16, col: u16) void {
            const low: u16 = if (self.at.origin) self.first else 0;
            const high: u16 = if (self.at.origin) self.last else ROWS - 1;
            self.at.row = @intCast(@min(low + @min(@max(1, row) - 1, ROWS), high));
            self.setColumn(@max(1, col) - 1);
        }

        fn setColumn(self: *Self, col: u16) void {
            self.at.col = @intCast(@min(col, COLS - 1));
            self.at.wrap = false;
        }

        fn moveUp(self: *Self) void {
            const stop = if (self.at.row >= self.first) self.first else 0;
            self.at.row = @intCast(@max(self.at.row -| self.amount(0), stop));
            self.at.wrap = false;
        }

        fn moveDown(self: *Self) void {
            const stop = if (self.at.row <= self.last) self.last else ROWS - 1;
            self.at.row = @intCast(@min(self.at.row +| self.amount(0), stop));
            self.at.wrap = false;
        }

        fn command(self: *Self, ch: u8) void {
            const p = self.params[0];
            switch (ch) {
                'A' => self.moveUp(),
                'B', 'e' => self.moveDown(),
                'C', 'a' => self.setColumn(self.at.col +| self.amount(0)),
                'D' => self.setColumn(self.at.col -| self.amount(0)),
                'E' => {
                    self.moveDown();
                    self.at.col = 0;
                },
                'F' => {
                    self.moveUp();
                    self.at.col = 0;
                },
                'G', '`' => self.setColumn(self.amount(0) - 1),
                'H', 'f' => self.moveTo(p, self.params[1]),
                'd' => self.moveTo(p, @as(u16, self.at.col) + 1),
                'J' => switch (p) {
                    0 => {
                        self.eraseCells(self.at.row, self.at.col, COLS);
                        self.eraseRows(self.at.row + 1, ROWS);
                    },
                    1 => {
                        self.eraseRows(0, self.at.row);
                        self.eraseCells(self.at.row, 0, self.at.col + 1);
                    },
                    2, 3 => {
                        if (has_pictures) pictures.erase();
                        self.eraseRows(0, ROWS);
                    },
                    else => {},
                },
                'K' => switch (p) {
                    0 => self.eraseCells(self.at.row, self.at.col, COLS),
                    1 => self.eraseCells(self.at.row, 0, self.at.col + 1),
                    2 => self.eraseCells(self.at.row, 0, COLS),
                    else => {},
                },
                'L', 'M' => if (self.at.row >= self.first and self.at.row <= self.last) {
                    self.scroll(self.at.row, self.last, self.amount(0), ch == 'M');
                    self.setColumn(0);
                },
                'S', 'T' => self.scroll(self.first, self.last, self.amount(0), ch == 'S'),
                '@' => self.insertCells(self.amount(0)),
                'P' => self.deleteCells(self.amount(0)),
                'X' => {
                    const n: u8 = @intCast(@min(self.amount(0), COLS - self.at.col));
                    self.eraseCells(self.at.row, self.at.col, self.at.col + n);
                },
                'c' => if (p == 0) Dev.reply("\x1b[?1;2c"),
                'g' => {
                    if (p == 0) self.tabs[self.at.col] = false;
                    if (p == 3) self.tabs = @splat(false);
                },
                'h', 'l' => {
                    if (p == 4) self.insert = ch == 'h';
                    if (p == 20) self.newline = ch == 'h';
                },
                'm' => self.looks(),
                'n' => {
                    if (p == 5) Dev.reply("\x1b[0n");
                    if (p == 6) self.reportPosition();
                },
                'r' => {
                    const top = self.amount(0);
                    const bottom = if (self.params[1] == 0) ROWS else @min(self.params[1], ROWS);
                    if (top < bottom) {
                        self.first = @intCast(top - 1);
                        self.last = @intCast(bottom - 1);
                        self.moveTo(1, 1);
                    }
                },
                's' => self.saved = self.at,
                'u' => self.at = self.saved,
                't' => if (has_pictures and pictures.on()) reportSize(p),
                else => {},
            }
        }

        /// In pixels: the screen, and one character. Or the screen in characters.
        fn reportSize(what: u16) void {
            const size = pictures.cellSize();
            const answer: [3]u32 = switch (what) {
                14 => .{ 4, size[1] * ROWS, size[0] * COLS },
                16 => .{ 6, size[1], size[0] },
                18 => .{ 8, ROWS, COLS },
                else => return,
            };
            var buf: [24]u8 = undefined;
            Dev.reply(std.fmt.bufPrint(&buf, "\x1b[{d};{d};{d}t", .{ answer[0], answer[1], answer[2] }) catch return);
        }

        fn privateModes(self: *Self, on: bool) void {
            for (self.params[0..self.count]) |p| switch (p) {
                6 => {
                    self.at.origin = on;
                    self.moveTo(1, 1);
                },
                7 => self.autowrap = on,
                25 => self.cursor_on = on,
                else => {},
            };
        }

        fn looks(self: *Self) void {
            const l = &self.at.look;
            var i: usize = 0;
            while (i < self.count) : (i += 1) {
                const p = self.params[i];
                switch (p) {
                    0 => l.* = .{},
                    1 => l.bold = true,
                    4 => l.underline = true,
                    7 => l.inverse = true,
                    8 => l.hidden = true,
                    22 => l.bold = false,
                    24 => l.underline = false,
                    27 => l.inverse = false,
                    28 => l.hidden = false,
                    30...37 => l.fg = @intCast(p - 30),
                    39 => l.fg = DEFAULT_FG,
                    40...47 => l.bg = @intCast(p - 40),
                    49 => l.bg = DEFAULT_BG,
                    90...97 => l.fg = @intCast(p - 90 + 8),
                    100...107 => l.bg = @intCast(p - 100 + 8),
                    // 256 colours and true colour: only the first 16 exist here.
                    38, 48 => {
                        if (i + 1 >= self.count) return;
                        if (self.params[i + 1] == 5 and i + 2 < self.count) {
                            const n = self.params[i + 2];
                            if (n < 16) {
                                if (p == 38) l.fg = @intCast(n) else l.bg = @intCast(n);
                            }
                            i += 2;
                        } else i += if (self.params[i + 1] == 2) 4 else 1;
                    },
                    else => {},
                }
            }
        }

        fn reportPosition(self: *const Self) void {
            var buf: [12]u8 = undefined;
            const row = if (self.at.origin) self.at.row -| self.first else self.at.row;
            const text = std.fmt.bufPrint(&buf, "\x1b[{d};{d}R", .{ @as(u16, row) + 1, @as(u16, self.at.col) + 1 }) catch return;
            Dev.reply(text);
        }
    };
}

/// `count` screens on one display, which shows the front one. `Dev` is the device
/// of a `Vt100`, and keeps the cells of all screens: its functions work on
/// `selected`, and reach the display only if that is the front one. It also has:
///
///   isOn()          there is a display
///   paint()         shows all cells of the front screen
///   status()        optional: draws the line that names the screens, from
///                   `in_use`, `front` and `news`
///
/// Callers hold interrupts disabled.
pub fn Screens(comptime Dev: type, comptime count: u8) type {
    return struct {
        var terminals: [count]Vt100(Dev) = @splat(.{});
        pub var front: u8 = 0;
        pub var selected: u8 = 0;
        /// A session has this screen.
        pub var in_use: [count]bool = @splat(false);
        /// Something was written there since it was last in front.
        pub var news: [count]bool = @splat(false);
        /// Gets what a screen that isn't in front answers to its program.
        pub var backReply: ?*const fn (screen: u8, bytes: []const u8) void = null;

        /// To the front screen. Never has to wait.
        pub fn write(bytes: []const u8) void {
            writeTo(front, bytes);
        }

        pub fn writeTo(screen: u8, bytes: []const u8) void {
            if (!Dev.isOn()) return;
            selected = screen;
            terminals[screen].write(bytes);
            selected = front;
            if (screen != front and !news[screen]) {
                news[screen] = true;
                showStatus();
            }
        }

        /// Empty, and as after power-on.
        pub fn clear(screen: u8) void {
            if (!Dev.isOn()) return;
            selected = screen;
            terminals[screen].reset();
            selected = front;
        }

        pub fn bringToFront(screen: u8) void {
            if (!Dev.isOn() or screen == front) return;
            front = screen;
            selected = screen;
            news[screen] = false;
            Dev.paint();
            terminals[screen].showCursor();
            showStatus();
        }

        pub fn setInUse(screen: u8, on: bool) void {
            in_use[screen] = on;
            news[screen] = false;
            showStatus();
        }

        pub fn showStatus() void {
            if (@hasDecl(Dev, "status") and Dev.isOn()) Dev.status();
        }

        /// True if the answer was for a screen that isn't in front.
        pub fn replyBehind(bytes: []const u8) bool {
            if (selected == front) return false;
            if (backReply) |f| f(selected, bytes);
            return true;
        }
    };
}

/// The VT100's line-drawing characters 5F to 7E, in code page 437.
const line_drawing = [_]u8{
    ' ',  0x04, 0xB1, 0x1A, 0x1A, 0x1A, 0x1A, 0xF8, 0xF1, 0x19, 0x19,
    0xD9, 0xBF, 0xDA, 0xC0, 0xC5, 0xC4, 0xC4, 0xC4, 0xC4, 0xC4, 0xC3,
    0xB4, 0xC1, 0xC2, 0xB3, 0xF3, 0xF2, 0xE3, 0xD8, 0x9C, 0xFA,
};

comptime {
    if (line_drawing.len != 0x7F - 0x5F) @compileError("line_drawing has the wrong size");
}

const std = @import("std");

// --- Host unit tests ---

const FakeScreen = struct {
    const cols = 80;
    const rows = 30;
    var cells: [rows][cols]u16 = undefined;
    var cur: struct { row: u8, col: u8, on: bool } = undefined;
    var typed: [32]u8 = undefined;
    var typed_len: usize = 0;

    fn put(row: u8, col: u8, cell: u16) void {
        cells[row][col] = cell;
    }
    fn get(row: u8, col: u8) u16 {
        return cells[row][col];
    }
    fn roll(up: bool) void {
        const junk: [cols]u16 = @splat(0xCDCD);
        if (up) {
            std.mem.copyForwards([cols]u16, cells[0 .. rows - 1], cells[1..]);
            cells[rows - 1] = junk;
        } else {
            std.mem.copyBackwards([cols]u16, cells[1..], cells[0 .. rows - 1]);
            cells[0] = junk;
        }
    }
    fn cursor(row: u8, col: u8, on: bool) void {
        cur = .{ .row = row, .col = col, .on = on };
    }
    fn reply(bytes: []const u8) void {
        @memcpy(typed[typed_len..][0..bytes.len], bytes);
        typed_len += bytes.len;
    }

    fn start() Vt100(FakeScreen) {
        cells = @splat(@splat(0xCDCD));
        typed_len = 0;
        var t: Vt100(FakeScreen) = .{};
        t.reset();
        return t;
    }
    /// The row without the spaces at its end.
    fn line(row: usize, buf: *[cols]u8) []const u8 {
        for (cells[row], buf) |cell, *b| b.* = @truncate(cell);
        return std.mem.trimEnd(u8, buf, " ");
    }
    fn expectLines(from: usize, wanted: []const []const u8) !void {
        var buf: [cols]u8 = undefined;
        for (wanted, from..) |w, row| try std.testing.expectEqualStrings(w, line(row, &buf));
    }
    fn expectCursor(row: u8, col: u8) !void {
        try std.testing.expectEqual(row, cur.row);
        try std.testing.expectEqual(col, cur.col);
    }
};

test "text, control characters and wrapping at the last column" {
    var t = FakeScreen.start();
    t.write("one\r\ntwo\x08X\ta\r\n");
    try FakeScreen.expectLines(0, &.{ "one", "twX     a", "" });
    const long: [80]u8 = @splat('-');
    t.write(&long);
    // The line is full, but nothing moves before the next character.
    try FakeScreen.expectCursor(2, 79);
    t.write("\r\nnext");
    try FakeScreen.expectLines(2, &.{ &long, "next" });
    t.write("\r");
    t.write(&long);
    t.write("Y");
    try FakeScreen.expectLines(3, &.{ &long, "Y" });
    t.write("\x1b[?7l\x1b[5;79HabcD");
    try FakeScreen.expectCursor(4, 79);
    try std.testing.expectEqual(@as(u8, 'D'), @as(u8, @truncate(FakeScreen.cells[4][79])));
}

test "scrolling: the screen, a region, and backwards" {
    var t = FakeScreen.start();
    for (0..31) |i| {
        var buf: [16]u8 = undefined;
        t.write(try std.fmt.bufPrint(&buf, "{s}L{d}", .{ if (i == 0) "" else "\r\n", i }));
    }
    try FakeScreen.expectLines(0, &.{ "L1", "L2" });
    try FakeScreen.expectLines(28, &.{ "L29", "L30" });
    t.write("\x1b[2;4r\x1b[4;1H\nnew");
    try FakeScreen.expectLines(0, &.{ "L1", "L3", "L4", "new", "L5" });
    t.write("\x1b[2;1H\x1bMtop");
    try FakeScreen.expectLines(0, &.{ "L1", "top", "L3", "L4", "L5" });
    // A line feed below the region doesn't scroll.
    t.write("\x1b[30;1H\n");
    try FakeScreen.expectLines(28, &.{ "L29", "L30" });
    t.write("\x1b[r\x1b[H\x1bM");
    try FakeScreen.expectLines(0, &.{ "", "L1", "top" });
}

test "insert and delete lines and characters, and erase" {
    var t = FakeScreen.start();
    t.write("abcdef\r\nsecond\r\nthird\x1b[1;3H\x1b[2P");
    try FakeScreen.expectLines(0, &.{ "abef", "second" });
    t.write("\x1b[3@");
    try FakeScreen.expectLines(0, &.{"ab   ef"});
    t.write("\x1b[4hXY\x1b[4l");
    try FakeScreen.expectLines(0, &.{"abXY   ef"});
    t.write("\x1b[2L");
    try FakeScreen.expectLines(0, &.{ "", "", "abXY   ef", "second", "third" });
    t.write("\x1b[M\x1b[99M");
    try FakeScreen.expectLines(0, &.{ "", "", "" });
    t.write("\x1b[Habcdef\x1b[1;3H\x1b[1K");
    try FakeScreen.expectLines(0, &.{"   def"});
    t.write("\x1b[X\x1b[2;1Hrest\x1b[1;5H\x1b[J");
    try FakeScreen.expectLines(0, &.{ "   d", "" });
    t.write("\x1b[1;80H\x1b[999@\x1b[999P\x1b[999X\x1b[999S\x1b[999T");
    try FakeScreen.expectCursor(0, 79);
}

test "moving stops at the edges and at the region" {
    var t = FakeScreen.start();
    t.write("\x1b[999;999H");
    try FakeScreen.expectCursor(29, 79);
    t.write("\x1b[65535A\x1b[99999999999D");
    try FakeScreen.expectCursor(0, 0);
    t.write("\x1b[65535B\x1b[65535C");
    try FakeScreen.expectCursor(29, 79);
    t.write("\x1b[5;10r\x1b[7;3H\x1b[99A");
    try FakeScreen.expectCursor(4, 2);
    t.write("\x1b[99B");
    try FakeScreen.expectCursor(9, 2);
    t.write("\x1b[?6h\x1b[2;2H");
    try FakeScreen.expectCursor(5, 1);
    t.write("\x1b[6n");
    try std.testing.expectEqualStrings("\x1b[2;2R", FakeScreen.typed[0..FakeScreen.typed_len]);
    t.write("\x1b[?6l\x1b7\x1b[H\x1b8\x1b[?25l");
    try FakeScreen.expectCursor(0, 0);
    try std.testing.expect(!FakeScreen.cur.on);
}

test "colours, line drawing, and sequences that mean nothing here" {
    var t = FakeScreen.start();
    t.write("a\x1b[1;31;44mb\x1b[7mc\x1b[0;4md\x1b[;38;5;12;48;2;1;2;3me\x1b[m");
    const row = FakeScreen.cells[0];
    try std.testing.expectEqual(@as(u16, 0x0700 | 'a'), row[0]);
    try std.testing.expectEqual(@as(u16, 0x4900 | 'b'), row[1]);
    try std.testing.expectEqual(@as(u16, 0x9400 | 'c'), row[2]);
    try std.testing.expectEqual(@as(u16, 0x0600 | 'd'), row[3]);
    try std.testing.expectEqual(@as(u16, 0x0C00 | 'e'), row[4]);
    t.write("\r\x1b(0lqk\x1b(Bq\x1b)0\x0Ex\x0Fx");
    try FakeScreen.expectLines(0, &.{"\xDA\xC4\xBFq\xB3x"});
    t.write("\r\x1b[K\x1b]0;title\x07A\x1b]2;x\x1b\\B\x1b[>1;2mC\x1b[ qD\x1b#8E\x1b[1;2\x18F\x1b[1\r2CG\x7F");
    try FakeScreen.expectLines(0, &.{"ABCDEF      G"});
}

test "any bytes leave the cursor on the screen" {
    var t = FakeScreen.start();
    var prng = std.Random.DefaultPrng.init(1);
    const r = prng.random();
    const likely = "\x1b[;0123456789?ABCDEFGHJKLMPSTXYZ@chlmnrsud78\r\n\t\x08#( ";
    for (0..200_000) |_| {
        t.put(if (r.uintLessThan(u8, 8) == 0) r.int(u8) else likely[r.uintLessThan(usize, likely.len)]);
        FakeScreen.typed_len = 0;
        try std.testing.expect(FakeScreen.cur.row < 30 and FakeScreen.cur.col < 80 and t.first < t.last);
    }
}
