const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");
const unix = @import("unix.zig");
const Folder = tdos.Folder;
const io = tdos.io;

const USAGE = "Usage: ls [-l] [-a] [name ...]";
const WIDTH = 79;

fn before(_: void, a: Folder.Item, b: Folder.Item) bool {
    return switch (std.ascii.orderIgnoreCase(a.name, b.name)) {
        .eq => std.mem.lessThan(u8, a.name, b.name),
        else => |order| order == .lt,
    };
}

/// Places on the screen, with the `/` of a directory.
fn width(item: *const Folder.Item) usize {
    var n: usize = @intFromBool(item.directory);
    for (item.name) |ch| n += @intFromBool(ch & 0xC0 != 0x80);
    return n;
}

fn writeName(item: *const Folder.Item) void {
    io.writeStr(item.name);
    if (item.directory) io.writeByte('/');
}

/// In as many columns as fit, downwards.
fn showColumns(items: []const Folder.Item) void {
    if (items.len == 0) return;
    // One per line for a file, which a program can read.
    var rows: usize = if (io.isRedirected()) items.len else 1;
    while (rows < items.len) : (rows += 1) {
        var total: usize = 0;
        var at: usize = 0;
        while (at < items.len) : (at += rows) total += columnWidth(items, at, rows) + 2;
        if (total - 2 <= WIDTH) break;
    }
    for (0..rows) |row| {
        var at = row;
        while (at < items.len) : (at += rows) {
            writeName(&items[at]);
            if (at + rows < items.len) for (width(&items[at])..columnWidth(items, at - row, rows) + 2) |_| io.writeByte(' ');
        }
        io.writeStr("\r\n");
    }
}

fn columnWidth(items: []const Folder.Item, at: usize, rows: usize) usize {
    var widest: usize = 0;
    for (items[at..@min(at + rows, items.len)]) |*item| widest = @max(widest, width(item));
    return widest;
}

/// `-rw        18204  2026-12-28 09:14  Quarterly Report.txt`
fn showLong(item: *const Folder.Item, size: ?u64) void {
    io.writeFmt("{c}r{c}", .{ @as(u8, if (item.directory) 'd' else '-'), @as(u8, if (item.attr.read_only) '-' else 'w') });
    if (item.directory or size == null) io.writeFmt("{s:>13}  ", .{"-"}) else io.writeFmt("{d:>13}  ", .{size.?});
    const d = item.date;
    const month = d >> 5 & 15;
    if (d & 31 == 0 or month == 0 or month > 12) {
        io.writeStr("----------      ");
    } else {
        io.writeFmt("{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ 1980 + (d >> 9), month, d & 31, item.time >> 11, item.time >> 5 & 63 });
    }
    io.writeStr("  ");
    writeName(item);
    io.writeStr("\r\n");
}

fn show(memory: *unix.Memory, line: unix.Line, typed: []const u8, heading: bool) bool {
    const start = memory.end_index;
    defer memory.end_index = start;
    defer Folder.goHome();
    var folder: Folder = undefined;
    unix.open(&folder, typed, .target) catch |err| return unix.complainOf("ls", typed, Folder.message(err));
    const items = unix.list(memory.allocator(), &folder, line.has('a')) catch |err| return unix.complainOf("ls", typed, Folder.message(err));
    if (items.len == 0 and folder.leaf.len != 0) return unix.complainOf("ls", typed, "File not found");
    std.mem.sortUnstable(Folder.Item, items, {}, before);
    if (heading and folder.leaf.len == 0) io.writeFmt("{s}:\r\n", .{typed});
    if (!line.has('l')) {
        Folder.goHome();
        showColumns(items);
        return true;
    }
    for (items) |*item| {
        const size = item.size orelse folder.measure(item.name);
        Folder.goHome();
        showLong(item, size);
    }
    return true;
}

fn run(memory: *unix.Memory, tail: []const u8) usize {
    const line = unix.parse(memory.allocator(), "ls", USAGE, "la", tail) orelse return 1;
    if (line.names.len == 0) return @intFromBool(!show(memory, line, ".", false));
    var right = true;
    for (line.names, 0..) |name, i| {
        if (i != 0) io.writeStr("\r\n");
        right = show(memory, line, name, line.names.len > 1) and right;
    }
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

fn ls(tail: []const u8) usize {
    var memory: unix.Memory = .init(&space);
    return run(&memory, tail);
}

test "ls" {
    var fake: tdos.Fake = .{ .drive = 1 };
    defer fake.deinit();
    fake.kinds[1] = .tdfsd;
    fake.start();
    try t.expectEqual(0, ls(""));
    try fake.expectOut("");
    (try fake.add(1, 0, "/", "SUB", "")).dos = 0x10;
    (try fake.add(1, 0, "/", "7", "")).dos = 0x10;
    _ = try fake.add(1, 0, "/", "ZEBRA.TXT", "12345");
    (try fake.add(1, 0, "/", "HIDDEN.SYS", "")).dos = 2;
    _ = try fake.add(1, 0, "/SUB", "ONE.TXT", "");
    (try fake.add(0, 0, "/", "CPM.TXT", &@as([130]u8, @splat('x')))).high[8] = 0x80;
    try t.expectEqual(0, ls("."));
    try fake.expectOut("SUB/  ZEBRA.TXT\r\n");
    try t.expectEqual(0, ls("-a"));
    try fake.expectOut("HIDDEN.SYS  SUB/  ZEBRA.TXT\r\n");
    try t.expectEqual(1, ls("SUB *.txt none"));
    try fake.expectOut("SUB:\r\nONE.TXT\r\n\r\nZEBRA.TXT\r\n\r\nls: none: File not found\r\n");
    try t.expectEqual(0, ls("-l B:/ A:"));
    try fake.expectOut("B:/:\r\ndrw            -  ----------        SUB/\r\n-rw            5  ----------        ZEBRA.TXT\r\n" ++
        "\r\nA::\r\n-r-          130  ----------        CPM.TXT\r\n");
    try t.expectEqual(1, ls("> LIST.TXT"));
    try fake.expectOut("ls: this system has no > < and |\r\n");
    try t.expect(fake.allClosed());

    // Into a file: a name per line, and the errors are on the screen.
    fake.redirected = true;
    try t.expectEqual(1, ls("-a B:/ none"));
    try fake.expectOut("B:/:\r\nHIDDEN.SYS\r\nSUB/\r\nZEBRA.TXT\r\n\r\n");
    try t.expectEqualStrings("ls: none: File not found\r\n", fake.screen.items);
    fake.redirected = false;

    // Columns go downwards.
    for (0..20) |i| {
        var buf: [12]u8 = undefined;
        _ = try fake.add(0, 0, "/", try std.fmt.bufPrint(&buf, "FILE{d:0>2}.DAT", .{i}), "");
    }
    try t.expectEqual(0, ls("a:file*"));
    try t.expectStringStartsWith(fake.out.items, "FILE00.DAT  FILE04.DAT  FILE08.DAT  FILE12.DAT  FILE16.DAT\r\nFILE01");
    try t.expectEqual(4, std.mem.count(u8, fake.out.items, "\r\n"));
}
