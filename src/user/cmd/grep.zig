const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");
const unix = @import("unix.zig");
const texts = @import("text.zig");
const io = tdos.io;

const USAGE = "Usage: grep [-i] [-v] word [name ...]";
const MAX_LINE = 64 * 1024;

const Grep = struct {
    word: []const u8,
    any_case: bool,
    others: bool,
    line: []u8,
    found: bool = false,

    pub fn text(self: *Grep, from: *texts.Text, place: []const u8, name: []const u8, several: bool) error{ Unreadable, TooLong }!void {
        var n: usize = 0;
        while (try from.next()) |ch| {
            if (ch != '\n') {
                if (n == self.line.len) return error.TooLong;
                self.line[n] = ch;
                n += 1;
                continue;
            }
            const line = self.line[0..n];
            n = 0;
            if (self.has(line) == self.others) continue;
            self.found = true;
            if (several) for ([_][]const u8{ place, name, ":" }) |part| io.writeStr(part);
            io.writeLine(line);
        }
    }

    fn has(self: *const Grep, line: []const u8) bool {
        if (self.any_case) return std.ascii.findIgnoreCase(line, self.word) != null;
        return std.mem.indexOf(u8, line, self.word) != null;
    }
};

/// 1 also if there is no such line.
fn run(memory: *unix.Memory, tail: []const u8) usize {
    const gpa = memory.allocator();
    const line = unix.parse(gpa, "grep", USAGE, "iv", tail) orelse return 1;
    if (line.names.len == 0) {
        io.screenLine(USAGE);
        return 1;
    }
    var search: Grep = .{
        .word = line.names[0],
        .any_case = line.has('i'),
        .others = line.has('v'),
        .line = gpa.alloc(u8, MAX_LINE) catch {
            io.screenLine("grep: Insufficient memory");
            return 1;
        },
    };
    const right = texts.each(memory, "grep", line.names[1..], &search) catch |err| switch (err) {
        error.TooLong => {
            io.screenLine("grep: a line is longer than 64 KB");
            return 1;
        },
    };
    return @intFromBool(!right or !search.found);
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

fn grep(tail: []const u8) usize {
    var memory: unix.Memory = .init(&space);
    return run(&memory, tail);
}

test "grep: the input" {
    var fake: tdos.Fake = .{};
    defer fake.deinit();
    fake.start();
    const input = "The bank\rthe Bank\r\rno [a-z]*";
    inline for (.{
        .{ "bank", 0, "The bank\r\n" },
        .{ "-i BANK", 0, "The bank\r\nthe Bank\r\n" },
        .{ "-v bank", 0, "the Bank\r\n\r\nno [a-z]*\r\n" },
        .{ "-vi bank", 0, "\r\nno [a-z]*\r\n" },
        .{ "\"e b\" -i", 0, "The bank\r\nthe Bank\r\n" },
        .{ "[a-z]*", 0, "no [a-z]*\r\n" },
        .{ "banks", 1, "" },
        .{ "", 1, USAGE ++ "\r\n" },
    }) |case| {
        fake.input = input;
        try t.expectEqual(case[1], grep(case[0]));
        try fake.expectOut(case[2]);
    }
}

test "grep: files" {
    var fake: tdos.Fake = .{};
    defer fake.deinit();
    fake.start();
    _ = try fake.add(0, 0, "/", "ONE.TXT", "a\nb\r\nab");
    _ = try fake.add(0, 0, "/", "TWO.TXT", "b");
    const long: [MAX_LINE + 1]u8 = @splat('b');
    _ = try fake.add(0, 0, "/", "LONG.TXT", &long);
    try t.expectEqual(0, grep("b one.txt"));
    try fake.expectOut("b\r\nab\r\n");
    try t.expectEqual(0, grep("b A:two.* one.txt"));
    try fake.expectOut("A:TWO.TXT:b\r\nONE.TXT:b\r\nONE.TXT:ab\r\n");
    try t.expectEqual(1, grep("a one.txt none"));
    try fake.expectOut("ONE.TXT:a\r\nONE.TXT:ab\r\ngrep: none: File not found\r\n");
    try t.expectEqual(1, grep("a long.txt"));
    try fake.expectOut("grep: a line is longer than 64 KB\r\n");
    try t.expect(fake.allClosed());
}
