//! For `tests/run_files.py`: files and directories by path (functions 256 to 261).
//!
//! `FILETST L path` lists a directory, `S path` shows an entry, `C path` reads a file and
//! shows its length and CRC-32, and `X d:` tries the rest on a drive that can be written.
//! In a path `%41` is the character with that code, and names are shown the same way.

const std = @import("std");
const tdos = @import("libtdos");
const files = tdos.files;
const io = tdos.io;
const sys = tdos.sys;

var big: [70_000]u8 = undefined;
var entry: files.Entry = .{};

export fn main() callconv(.c) usize {
    const tail: [*]const u8 = @ptrFromInt(sys.BASE_PAGE_TAIL_PTR);
    const len = @as(*const u8, @ptrFromInt(sys.BASE_PAGE_TAIL_LEN)).*;
    const line = std.mem.trim(u8, tail[0..@min(len, 127)], " ");
    var buf: [128]u8 = undefined;
    const path = decode(if (line.len > 2) line[2..] else "", &buf);
    const result = switch (if (line.len > 0) line[0] else 0) {
        'L' => list(path),
        'S' => show(path),
        'C' => checksum(path),
        'D' => drive(path),
        'X' => tryOut(path[0]),
        else => error.Usage,
    };
    result catch |err| io.writeFmt("ERROR {s}\r\n", .{@errorName(err)});
    return 0;
}

fn decode(text: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (n += 1) {
        if (text[i] == '%') {
            buf[n] = std.fmt.parseInt(u8, text[i + 1 ..][0..2], 16) catch '?';
            i += 3;
        } else {
            buf[n] = text[i];
            i += 1;
        }
    }
    return buf[0..n];
}

fn writeName(name: []const u8) void {
    for (name) |c| {
        if (c > ' ' and c < 0x7F and c != '%' and c != '|') io.writeByte(c) else io.writeFmt("%{X:0>2}", .{c});
    }
}

fn writeEntry(what: u8) void {
    io.writeFmt("{c}|{X:0>2}|{d}|{X:0>4}|{X:0>4}|", .{ what, entry.attr, entry.size, entry.write_date, entry.write_time });
    writeName(entry.shortName());
    io.writeByte('|');
    writeName(entry.longName());
    io.writeStr("|\r\n");
}

fn drive(path: []const u8) !void {
    io.writeFmt("DRIVE {d}\r\n", .{try files.testDrive(path[0] - 'A')});
}

fn list(path: []const u8) !void {
    const dir = try files.Directory.open(path, null);
    var count: usize = 0;
    while (try dir.next(&entry)) : (count += 1) writeEntry('E');
    try dir.rewind();
    while (try dir.next(&entry)) count -= 1;
    if (count != 0) return error.OtherCount;
    try dir.close();
    io.writeStr("END\r\n");
}

fn show(path: []const u8) !void {
    try files.stat(path, null, &entry);
    writeEntry('S');
    if (entry.isDirectory()) return;
    const f = try files.File.open(path, null, 0);
    const first = entry;
    entry = .{};
    try f.stat(&entry);
    if (!std.mem.eql(u8, std.mem.asBytes(&first), std.mem.asBytes(&entry))) return error.OtherEntry;
    try f.close();
}

fn checksum(path: []const u8) !void {
    const f = try files.File.open(path, null, 0);
    // In pieces that don't fit sectors or records, then in one.
    for ([_]usize{ 1000, big.len }) |piece| {
        var crc = std.hash.Crc32.init();
        var total: usize = 0;
        while (true) {
            const n = try f.read(big[0..piece]);
            crc.update(big[0..n]);
            total += n;
            if (n < piece) break;
        }
        io.writeFmt("CRC {d} {X:0>8}\r\n", .{ total, crc.final() });
        _ = try f.seek(0, .start);
    }
    try f.close();
}

fn expect(ok: bool, what: []const u8) !void {
    if (ok) return;
    io.writeFmt("WRONG: {s}\r\n", .{what});
    return error.Failed;
}

fn expectError(wanted: anyerror, result: anytype, what: []const u8) !void {
    if (result) |_| {} else |err| if (err == wanted) return else io.writeFmt("{s}: ", .{@errorName(err)});
    try expect(false, what);
}

fn setRecord(fcb: *[36]u8, record: u8) void {
    fcb[33..36].* = .{ record, 0, 0 };
}

/// The drive has `Long name for the test.txt` with the text below, in 300 bytes.
fn tryOut(letter: u8) !void {
    const File = files.File;
    var buf: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&buf, "{c}:/", .{letter});
    var buf2: [64]u8 = undefined;
    const long = try std.fmt.bufPrint(&buf2, "{s}Long name for the test.txt", .{root});

    // Positions.
    const f = try File.open(long, null, 0);
    try expect(try f.read(big[0..10]) == 10 and std.mem.eql(u8, big[0..10], "0123456789"), "read");
    try expect(try f.seek(5, .position) == 15 and try f.read(big[0..3]) == 3 and std.mem.eql(u8, big[0..3], "567"), "seek on");
    try expect(try f.seek(-4, .end) == 296 and try f.read(&big) == 4 and std.mem.eql(u8, big[0..4], "6789"), "seek from the end");
    try expect(try f.seek(1 << 40, .start) == 1 << 40 and try f.read(&big) == 0, "past the end");
    try expectError(error.Invalid, f.seek(-1, .start), "before the start");
    try expect(try f.seek(0, .position) == 1 << 40, "a refused seek moves nothing");

    // What isn't allowed.
    const p = try std.fmt.bufPrint(big[100..], "{s}no such file", .{root});
    try expectError(error.NotFound, File.open(p, null, 0), "no such file");
    try expectError(error.NotSupported, File.open(long, null, 0x04), "open for writing");
    try expectError(error.Invalid, File.open(long, 1, 0), "user 1 on a FAT drive");
    try (try File.open(long, 0, 0)).close();
    try expectError(error.IsDirectory, File.open(root, null, 0), "the root as a file");
    try expectError(error.NotDirectory, files.Directory.open(long, null), "a file as a directory");
    try expectError(error.BadAddress, f.read(@as([*]u8, @ptrFromInt(0x10))[0..4]), "a bad address");
    try expectError(error.BadHandle, (File{ .handle = 77 }).read(&big), "a bad handle");
    try expectError(error.NotSupported, File.open("A:/HELLO", null, 0), "a drive without these calls");
    try expect(@as(isize, @bitCast(sys.ecall(256, 1, 0, 0))) < 0, "the test for long names of older programs");
    @memset(big[0..2000], 'x');
    @memcpy(big[0..root.len], root);
    try expectError(error.NameTooLong, File.open(big[0..1024], null, 0), "a path of 1024");
    try expectError(error.NameTooLong, File.open(big[0..1023], null, 0), "a name of 1023");

    // An old program's FCB and a handle on one file.
    var dma: [128]u8 = undefined;
    _ = sys.fDmaOff(&dma);
    var fcb: [36]u8 = @splat(0);
    fcb[0] = letter - 'A' + 1;
    fcb[1..12].* = "MIXED   BIN".*;
    _ = sys.fDelete(&fcb);
    fcb[12..].* = @splat(0);
    fcb[5] |= 0x80; // shared
    try expect(sys.fMake(&fcb) == 0, "make");
    @memset(&dma, 'a');
    try expect(sys.fWriteSeq(&fcb) == 0, "write 1");
    var buf3: [64]u8 = undefined;
    const mixed = try std.fmt.bufPrint(&buf3, "{s}mixed.bin", .{root});
    const m = try File.open(mixed, null, 0);
    try expect(try m.read(&big) == 128 and big[127] == 'a', "what the FCB has written");
    @memset(&dma, 'b');
    for (1..20) |_| try expect(sys.fWriteSeq(&fcb) == 0, "write on");
    try expect(try m.read(&big) == 19 * 128 and big[0] == 'b', "what the FCB has written since");
    try m.stat(&entry);
    try expect(entry.size == 20 * 128, "the size while it is open");
    @memset(&dma, 'c');
    setRecord(&fcb, 3);
    try expect(sys.fWriteRand(&fcb) == 0, "write record 3");
    _ = try m.seek(3 * 128 - 1, .start);
    try expect(try m.read(big[0..130]) == 130 and big[0] == 'b' and big[1] == 'c' and big[128] == 'c' and big[129] == 'b', "record 3");
    var length: [36]u8 = fcb;
    std.mem.writeInt(u32, length[32..36], 200, .little);
    try expect(sys.tdosSetLen(&length) == 0, "cut off");
    try expect(try m.read(&big) == 0, "behind the new end");
    try expect(try m.seek(0, .end) == 200, "the new end");
    fcb[5] &= 0x7F;
    try expect(sys.fClose(&fcb) == 0, "close");
    _ = try m.seek(0, .start);
    try expect(try m.read(&big) == 200, "after the FCB is closed");
    try m.close();
    try expectError(error.BadHandle, m.read(&big), "after the close");

    // Every handle there is. A closed one is not the next one.
    const again = try File.open(mixed, null, 0);
    try expect(again.handle != m.handle, "a new number");
    try again.close();
    var open: [64]File = undefined;
    var n: usize = 0;
    while (n < open.len) : (n += 1) open[n] = File.open(mixed, null, 0) catch |err| {
        try expect(err == error.TooManyOpen, "too many");
        break;
    };
    try expect(n == 63, "63 more files");
    fcb[1..12].* = "MIXED   BIN".*;
    fcb[12..].* = @splat(0);
    try expect(sys.fOpen(&fcb) == 0xFF, "no room for an FCB");
    for (open[0..n]) |o| try o.close();
    try expect(sys.fOpen(&fcb) == 0, "room again");
    _ = sys.fClose(&fcb);
    _ = sys.fDelete(&fcb);

    // Left open on purpose: the end of the program closes them.
    for (0..3) |_| _ = try File.open(long, null, 0);
    _ = try files.Directory.open(root, null);
    io.writeStr("ALL RIGHT\r\n");
}
