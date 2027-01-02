const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");
const unix = @import("unix.zig");
const texts = @import("text.zig");
const io = tdos.io;

const USAGE = "Usage: cat [name ...]";

const Cat = struct {
    pub fn text(_: Cat, from: *texts.Text, _: []const u8, _: []const u8, _: bool) error{ Unreadable, Never }!void {
        while (try from.next()) |ch| {
            if (ch == '\n') io.writeStr("\r\n") else io.writeByte(ch);
        }
    }
};

fn run(memory: *unix.Memory, tail: []const u8) usize {
    const line = unix.parse(memory.allocator(), "cat", USAGE, "", tail) orelse return 1;
    const right = texts.each(memory, "cat", line.names, Cat{}) catch unreachable;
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

fn cat(tail: []const u8) usize {
    var memory: unix.Memory = .init(&space);
    return run(&memory, tail);
}

test "cat: files with all ends of lines" {
    var fake: tdos.Fake = .{};
    defer fake.deinit();
    fake.start();
    _ = try fake.add(0, 0, "/", "ONE.TXT", "a\nb\r\n\r\nc\rd");
    _ = try fake.add(0, 0, "/", "TWO.TXT", "");
    const block: [511]u8 = @splat('x');
    // CR and LF in two different blocks of the file.
    _ = try fake.add(0, 0, "/", "LONG.TXT", &block ++ "\r\ny\r");
    try t.expectEqual(0, cat("one.txt two.txt ONE.TXT"));
    try fake.expectOut("a\r\nb\r\n\r\nc\rd\r\n" ++ "a\r\nb\r\n\r\nc\rd\r\n");
    try t.expectEqual(0, cat("LONG.TXT"));
    try fake.expectOut(&block ++ "\r\ny\r\r\n");
    fake.redirected = true;
    try t.expectEqual(1, cat("none TWO.TXT one.txt"));
    try t.expectEqualStrings("cat: none: File not found\r\n", fake.screen.items);
    try fake.expectOut("a\r\nb\r\n\r\nc\rd\r\n");
    try t.expect(fake.allClosed());
}

test "cat: input and keyboard" {
    var fake: tdos.Fake = .{ .redirected = true };
    defer fake.deinit();
    fake.start();
    fake.input = "one\r\rlast";
    try t.expectEqual(0, cat(""));
    try fake.expectOut("one\r\n\r\nlast\r\n");
    fake.input = null;
    fake.keys = "one\r\rlast\x1Anot this\rVER\r";
    try t.expectEqual(0, cat(""));
    try fake.expectOut("one\r\n\r\nlast\r\n");
    try t.expectEqualStrings("VER\r", fake.keys);
    try t.expectEqual(1, cat("-x"));
    try fake.expectOut("");
}
