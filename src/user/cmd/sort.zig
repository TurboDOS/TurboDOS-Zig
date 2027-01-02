const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");
const unix = @import("unix.zig");
const texts = @import("text.zig");
const io = tdos.io;

const USAGE = "Usage: sort [-r] [name ...]";

const Sort = struct {
    /// The lines one behind the other, and then a number for each at the end of the memory.
    space: []u8,
    used: usize = 0,
    lines: usize = 0,

    pub fn text(self: *Sort, from: *texts.Text, _: []const u8, _: []const u8, _: bool) error{ Unreadable, OutOfMemory }!void {
        // A file that breaks off leaves no half line.
        var whole = self.used;
        errdefer self.used = whole;
        while (try from.next()) |ch| {
            if (self.used == self.space.len) return error.OutOfMemory;
            self.space[self.used] = ch;
            self.used += 1;
            if (ch == '\n') {
                self.lines += 1;
                whole = self.used;
            }
        }
    }

    fn lineAt(self: *const Sort, start: u32) []const u8 {
        return std.mem.sliceTo(self.space[start..self.used], '\n');
    }

    /// In the order of `ls`.
    fn before(self: *const Sort, a: u32, b: u32) bool {
        const x = self.lineAt(a);
        const y = self.lineAt(b);
        return switch (std.ascii.orderIgnoreCase(x, y)) {
            .eq => std.mem.lessThan(u8, x, y),
            else => |order| order == .lt,
        };
    }

    fn write(self: *const Sort, backwards: bool) error{OutOfMemory}!void {
        var rest: std.heap.FixedBufferAllocator = .init(self.space[self.used..]);
        const starts = try rest.allocator().alloc(u32, self.lines);
        var at: usize = 0;
        for (starts) |*start| {
            start.* = @intCast(at);
            at += self.lineAt(start.*).len + 1;
        }
        std.sort.pdq(u32, starts, self, before);
        if (backwards) std.mem.reverse(u32, starts);
        for (starts) |start| io.writeLine(self.lineAt(start));
    }
};

fn run(memory: *unix.Memory, tail: []const u8) usize {
    const gpa = memory.allocator();
    const line = unix.parse(gpa, "sort", USAGE, "r", tail) orelse return 1;
    return sort(memory, line) catch {
        io.screenLine("sort: Insufficient memory");
        return 1;
    };
}

fn sort(memory: *unix.Memory, line: unix.Line) error{OutOfMemory}!usize {
    // The rest is for the names of the files.
    const room = (memory.buffer.len - memory.end_index) / 4 * 3;
    var all: Sort = .{ .space = try memory.allocator().alloc(u8, room) };
    const right = try texts.each(memory, "sort", line.names, &all);
    try all.write(line.has('r'));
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

fn sorted(size: usize, tail: []const u8) usize {
    var memory: unix.Memory = .init(space[0..size]);
    return run(&memory, tail);
}

test "sort: the input, both ways" {
    var fake: tdos.Fake = .{};
    defer fake.deinit();
    fake.start();
    fake.input = "pear\rApple\r\rbanana\rapple\rApple\rapples";
    try t.expectEqual(0, sorted(space.len, ""));
    try fake.expectOut("\r\nApple\r\nApple\r\napple\r\napples\r\nbanana\r\npear\r\n");
    fake.input = "b\rc\ra";
    try t.expectEqual(0, sorted(space.len, "-r"));
    try fake.expectOut("c\r\nb\r\na\r\n");
    fake.input = "";
    try t.expectEqual(0, sorted(space.len, ""));
    try fake.expectOut("");
}

test "sort: files, errors and the memory" {
    var fake: tdos.Fake = .{};
    defer fake.deinit();
    fake.start();
    _ = try fake.add(0, 0, "/", "ONE.TXT", "c\na");
    _ = try fake.add(0, 0, "/", "TWO.TXT", "b");
    const empty: [20_000]u8 = @splat('\n');
    _ = try fake.add(0, 0, "/", "MANY.TXT", &empty);
    try t.expectEqual(0, sorted(space.len, "one.txt two.txt"));
    try fake.expectOut("a\r\nb\r\nc\r\n");
    try t.expectEqual(1, sorted(space.len, "none two.txt"));
    try fake.expectOut("sort: none: File not found\r\nb\r\n");
    // No room for the text, or for its index: nothing is written.
    for ([_]usize{ 20_000, 100_000 }) |size| {
        try t.expectEqual(1, sorted(size, "many.txt"));
        try fake.expectOut("sort: Insufficient memory\r\n");
    }
    try t.expect(fake.allClosed());
}
