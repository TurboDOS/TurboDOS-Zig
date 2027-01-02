const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");
const unix = @import("unix.zig");
const Folder = tdos.Folder;
const io = tdos.io;

const USAGE = "Usage: more [name ...], or ... | more";
const PROMPT = "--More--";
const CTRL_Z = 0x1A;

/// Counts the lines on the screen, and asks when it is full.
const Pager = struct {
    /// 0: never asks, for a file.
    page: usize,
    cols: usize,
    left: usize,
    col: usize = 0,
    escape: enum { no, start, codes } = .no,

    fn init() Pager {
        const status = io.consoleStatus();
        const rows: usize = if (status.rows < 2) 24 else status.rows;
        const page = if (io.isRedirected()) 0 else rows - 1;
        return .{ .page = page, .left = page, .cols = if (status.cols == 0) 80 else status.cols };
    }

    /// False: the user has seen enough.
    fn put(self: *Pager, text: []const u8) bool {
        if (self.page == 0) {
            io.writeStr(text);
            return true;
        }
        for (text) |ch| {
            const wide = self.isWide(ch);
            // The screen goes to the next line by itself. Only then it is known that the line is longer.
            if (wide and self.col == self.cols) {
                self.col = 0;
                self.left -= 1;
            }
            // Not before there is more.
            if (self.left == 0 and !self.ask()) return false;
            io.writeByte(ch);
            if (wide) self.col += 1;
            switch (ch) {
                '\r' => self.col = 0,
                '\n' => self.left -= 1,
                '\t' => self.col = @min((self.col | 7) + 1, self.cols),
                0x08 => self.col -|= 1,
                else => {},
            }
        }
        return true;
    }

    /// Whether it takes a place on the screen.
    fn isWide(self: *Pager, ch: u8) bool {
        switch (self.escape) {
            .no => {},
            .start => {
                self.escape = if (ch == '[') .codes else .no;
                return false;
            },
            .codes => {
                if (ch >= '@') self.escape = .no;
                return false;
            },
        }
        if (ch == 0x1B) self.escape = .start;
        return ch >= ' ' and ch != 0x7F and ch & 0xC0 != 0x80;
    }

    fn ask(self: *Pager) bool {
        io.writeStr(PROMPT);
        defer io.writeStr("\r        \r");
        while (true) {
            self.left = switch (io.readKey() orelse return false) {
                ' ' => self.page,
                '\r', '\n' => 1,
                'q', 'Q', 0x03 => return false,
                else => {
                    io.writeByte(0x07);
                    continue;
                },
            };
            return true;
        }
    }
};

/// The lines of the input end with CR.
fn showInput(pager: *Pager) void {
    while (true) {
        const ch = io.readInput();
        if (ch == CTRL_Z) return;
        if (!pager.put(if (ch == '\r') "\r\n" else &.{ch})) return;
    }
}

fn showFile(pager: *Pager, folder: *const Folder, name: []const u8) error{ Quit, Unreadable, NotFound }!void {
    var file = folder.openFile(name) catch return error.NotFound;
    defer file.close() catch {};
    var buf: [512]u8 = undefined;
    var last: u8 = '\n';
    while (true) {
        const got = file.read(&buf) catch return error.Unreadable;
        const text = if (file.isRecords()) std.mem.sliceTo(buf[0..got], CTRL_Z) else buf[0..got];
        for (text, 0..) |ch, i| {
            // A line can also end with LF alone.
            if (ch == '\n' and last != '\r' and !pager.put("\r")) return error.Quit;
            if (!pager.put(text[i..][0..1])) return error.Quit;
            last = ch;
        }
        if (text.len < buf.len) break;
    }
    if (last != '\n' and !pager.put("\r\n")) return error.Quit;
}

fn showNamed(memory: *unix.Memory, pager: *Pager, typed: []const u8, heading: bool, first: *bool) error{Quit}!bool {
    const start = memory.end_index;
    defer memory.end_index = start;
    defer Folder.goHome();
    var folder: Folder = undefined;
    unix.open(&folder, typed, .target) catch |err| return unix.complainOf("more", typed, Folder.message(err));
    if (folder.leaf.len == 0) return unix.complainOf("more", typed, "is a directory");
    const items = unix.list(memory.allocator(), &folder, false) catch |err| return unix.complainOf("more", typed, Folder.message(err));
    if (items.len == 0) return unix.complainOf("more", typed, "File not found");
    var right = true;
    for (items) |*item| {
        if (item.directory) {
            right = unix.complain("more", &folder, item.name, "is a directory");
            continue;
        }
        if (heading or items.len > 1) {
            if (!first.* and !pager.put("\r\n")) return error.Quit;
            for ([_][]const u8{ item.name, ":\r\n" }) |text| if (!pager.put(text)) return error.Quit;
        }
        first.* = false;
        showFile(pager, &folder, item.name) catch |err| switch (err) {
            error.Quit => return error.Quit,
            error.NotFound => right = unix.complain("more", &folder, item.name, "can't be opened"),
            error.Unreadable => right = unix.complain("more", &folder, item.name, "can't be read"),
        };
    }
    return right;
}

fn run(memory: *unix.Memory, tail: []const u8) usize {
    const line = unix.parse(memory.allocator(), "more", USAGE, "", tail) orelse return 1;
    var pager: Pager = .init();
    if (line.names.len == 0) {
        if (!io.isInputRedirected()) {
            io.writeScreen(USAGE ++ "\r\n");
            return 1;
        }
        showInput(&pager);
        return 0;
    }
    var right = true;
    var first = true;
    for (line.names) |name| right = (showNamed(memory, &pager, name, line.names.len > 1, &first) catch return 0) and right;
    return @intFromBool(!right);
}

const Entry = struct {
    export fn main() callconv(.c) usize {
        var tail: tdos.args.TailBuffer = undefined;
        var memory: unix.Memory = .init(tdos.tdos.tpaHeapSlice());
        return run(&memory, tdos.args.readTail(&tail));
    }
};

comptime {
    if (!builtin.is_test) _ = Entry;
}

// --- Host unit tests ---

const t = std.testing;
var space: [256 * 1024]u8 align(16) = undefined;

fn more(tail: []const u8) usize {
    var memory: unix.Memory = .init(&space);
    return run(&memory, tail);
}

const ERASE = PROMPT ++ "\r        \r";

test "more: pages, lines, quit, and the end" {
    var fake: tdos.Fake = .{ .rows = 4 };
    defer fake.deinit();
    fake.start();
    try t.expectEqual(1, more(""));
    try fake.expectOut(USAGE ++ "\r\n");

    fake.input = "1\r2\r3\r4\r5\r6\r7\r8";
    fake.keys = " x\r q";
    try t.expectEqual(0, more(""));
    try fake.expectOut("1\r\n2\r\n3\r\n" ++ ERASE ++ "4\r\n5\r\n6\r\n" ++ PROMPT ++ "\x07\r        \r7\r\n" ++ ERASE ++ "8");
    try t.expectEqualStrings("q", fake.keys);

    // A full screen and no more: no question.
    fake.input = "1\r2\r3\r";
    fake.keys = "";
    try t.expectEqual(0, more(""));
    try fake.expectOut("1\r\n2\r\n3\r\n");
    fake.input = "1\r2\r3\r\r4";
    fake.keys = "q";
    try t.expectEqual(0, more(""));
    try fake.expectOut("1\r\n2\r\n3\r\n" ++ ERASE);

    // Long lines, codes for colours, tabs and UTF-8.
    fake.cols = 10;
    fake.input = "\x1B[31m0123456789abcdefghij\x1B[0m\r\tx\xC3\xA4z\r";
    fake.keys = "q";
    try t.expectEqual(0, more(""));
    try fake.expectOut("\x1B[31m0123456789abcdefghij\x1B[0m\r\n\tx\xC3\xA4" ++ ERASE);

    // Into a file.
    fake.redirected = true;
    fake.input = "1\r2\r3\r4\r5\r";
    try t.expectEqual(0, more(""));
    try fake.expectOut("1\r\n2\r\n3\r\n4\r\n5\r\n");
}

test "more: files" {
    var fake: tdos.Fake = .{};
    defer fake.deinit();
    fake.start();
    _ = try fake.add(0, 0, "/", "ONE.TXT", "a\nb\r\nc");
    _ = try fake.add(0, 0, "/", "TWO.TXT", "");
    try t.expectEqual(0, more("one.txt"));
    try fake.expectOut("a\r\nb\r\nc\r\n");
    try t.expectEqual(1, more("*.TXT none"));
    try fake.expectOut("ONE.TXT:\r\na\r\nb\r\nc\r\n\r\nTWO.TXT:\r\nmore: none: File not found\r\n");
    try t.expect(fake.allClosed());
}
