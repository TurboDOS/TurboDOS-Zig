//! For `tests/run_files.py`: files and directories by path (functions 256 to 261).
//!
//! `FILETST L path` lists a directory, `S path` shows an entry, `C path` reads a file and
//! shows its length and CRC-32. `N path` makes a file with its own path in it, `U path`
//! deletes one, `R old|new` renames, `M path` and `K path` make and remove a directory, and
//! `J d:old|new` renames in the current directory with an FCB, as an old program does, and
//! `F path` writes a file until the disk is full. `X d:` and `W d:` try the rest, with `W`
//! for what changes the disk.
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
        'W' => tryWriting(path[0]),
        'N' => make(path),
        'U' => files.delete(path, null),
        'R' => if (std.mem.indexOfScalar(u8, path, '|')) |i| files.rename(path[0..i], path[i + 1 ..], null) else error.Usage,
        'J' => renameFcb(path),
        'M' => files.makeDirectory(path, null),
        'K' => files.removeDirectory(path, null),
        'F' => fillDisk(path),
        else => error.Usage,
    };
    result catch |err| io.writeFmt("ERROR {s}\r\n", .{@errorName(err)});
    return 0;
}

fn renameFcb(text: []const u8) !void {
    const i = std.mem.indexOfScalar(u8, text, '|') orelse return error.Usage;
    var fcb = (try tdos.path.parseFcb(text[0..i])).fcb;
    fcb[17..28].* = (try tdos.path.parseFcb(text[i + 1 ..])).fcb[1..12].*;
    if (sys.fRename(&fcb) != 0) return error.NotRenamed;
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

/// The name that old programs see, for an FCB. It is calculated another way on each kind of drive.
fn setShortName(name: *[11]u8, path: []const u8) !void {
    try files.stat(path, null, &entry);
    var short = std.mem.splitScalar(u8, entry.shortName(), '.');
    name.* = @splat(' ');
    for ([_][]u8{ name[0..8], name[8..] }) |part| {
        const text = short.next() orelse "";
        @memcpy(part[0..text.len], text);
    }
}

fn setRecord(fcb: *[36]u8, record: u8) void {
    fcb[33..36].* = .{ record, 0, 0 };
}

/// For `tests/run_server_files.py` also on a server drive.
/// The drive has `Long name for the test.txt` with the text below, in 300 bytes.
fn tryOut(letter: u8) !void {
    const File = files.File;
    var buf: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&buf, "{c}:/", .{letter});
    const server = try files.testDrive(letter - 'A') & files.USER_AREAS != 0;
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
    try expectError(if (server) error.NotFound else error.Invalid, File.open(long, 1, 0), "user 1");
    try (try File.open(long, 0, 0)).close();
    try expectError(error.IsDirectory, File.open(root, null, 0), "the root as a file");
    try expectError(error.NotDirectory, files.Directory.open(long, null), "a file as a directory");
    try expectError(error.BadAddress, f.read(@as([*]u8, @ptrFromInt(0x10))[0..4]), "a bad address");
    try expectError(error.BadHandle, (File{ .handle = 77 }).read(&big), "a bad handle");
    const wanted: anyerror = if (files.testDrive(0)) |_| error.NotFound else |_| error.NotSupported;
    try expectError(wanted, File.open("A:/HELLO", null, 0), "drive A, without these calls on an old server");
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
    // On a FAT drive FCBs have their place in the same table.
    try expect((sys.fOpen(&fcb) == 0) == server, "room for an FCB");
    if (server) try expect(sys.fClose(&fcb) == 0, "close it");
    for (open[0..n]) |o| try o.close();
    try expect(sys.fOpen(&fcb) == 0, "room again");
    _ = sys.fClose(&fcb);
    _ = sys.fDelete(&fcb);

    // Left open on purpose: the end of the program closes them.
    for (0..3) |_| _ = try File.open(long, null, 0);
    _ = try files.Directory.open(root, null);
    io.writeStr("ALL RIGHT\r\n");
}

fn make(path: []const u8) !void {
    const f = try files.File.openToWrite(path, null, 0, .new);
    try f.write(path);
    try f.close();
}

fn fillDisk(path: []const u8) !void {
    const f = try files.File.openToWrite(path, null, 0, .new);
    @memset(&big, 'f');
    var full = false;
    while (!full) f.write(big[0..8192]) catch |err| {
        if (err != error.DiskFull) return err;
        full = true;
    };
    try f.stat(&entry);
    try f.close();
    io.writeFmt("FILLED {d}\r\n", .{entry.size});
}

/// The bytes 0 to 250 over and over, so that a wrong place shows.
fn pattern(out: []u8, from: usize) void {
    for (out, from..) |*b, i| b.* = @intCast(i % 251);
}

fn expectContent(path: []const u8, wanted: []const u8, what: []const u8) !void {
    const f = try files.File.open(path, null, 0);
    try expect(try f.read(&big) == wanted.len and std.mem.eql(u8, big[0..wanted.len], wanted), what);
    try f.close();
}

var data: [20_000]u8 = undefined;
/// The short name of "Inside it.txt" on a server, always.
const SERVER_NAME = "IN~7CSN3.TXT";

fn tryWriting(letter: u8) !void {
    const File = files.File;
    const server = try files.testDrive(letter - 'A') & files.USER_AREAS != 0;
    const names = [_][]const u8{ "/Written by handle.txt", "/Another name for it.text", "/Made for the test", "/Made for the test/Inside it.txt", "/short.txt", "/Made for the test/SHORT.TXT", "/Made for the test/itself" };
    var bufs: [names.len][64]u8 = undefined;
    var paths: [names.len][]const u8 = undefined;
    for (names, &bufs, &paths) |n, *b, *p| p.* = try std.fmt.bufPrint(b, "{c}:{s}", .{ letter, n });
    const file, const other, const dir, const inside, const short, const upper, const itself = paths;

    // What the last run has left.
    files.delete(other, null) catch |err| if (err != error.NotFound) return err;

    // Written in pieces that don't fit sectors.
    pattern(&data, 0);
    try expectError(error.NotFound, File.openToWrite(file, null, 0, .no), "no file yet");
    var f = try File.openToWrite(file, null, 0, .new);
    var at: usize = 0;
    while (at < data.len) : (at += 777) try f.write(data[at..@min(at + 777, data.len)]);
    try f.close();
    try expectContent(file, &data, "what was written");
    try expectError(error.Exists, File.openToWrite(file, null, 0, .new), "it is there");

    // In the middle, and behind the end: the gap is zeros, also where the file was longer.
    f = try File.openToWrite(file, null, 0, .if_missing);
    _ = try f.seek(510, .start);
    try f.write("middle");
    data[510..516].* = "middle".*;
    _ = try f.seek(510, .start);
    try expect(try f.read(big[0..6]) == 6 and std.mem.eql(u8, big[0..6], "middle"), "read back");
    try f.setLength(1000);
    _ = try f.seek(9000, .start);
    try f.write("end");
    @memset(data[1000..9000], 0);
    data[9000..9003].* = "end".*;
    try f.flush();
    try f.close();
    try expectContent(file, data[0..9003], "the gap");
    f = try File.openToWrite(file, null, 0, .no);
    try f.setLength(5);
    try f.setLength(7000);
    @memset(data[5..7000], 0);
    _ = try f.seek((1 << 32) - 1, .start);
    if (server) {
        try f.write("xy");
        try f.setLength((1 << 32) + 9);
        try expect(try f.seek(-10, .end) == (1 << 32) - 1, "9 bytes over 4 GB");
        try expect(try f.read(big[0..20]) == 10 and std.mem.eql(u8, big[0..3], "xy\x00"), "behind 4 GB");
        try f.setLength(7000);
    } else {
        try expectError(error.TooBig, f.write("x"), "4 GB");
        try expectError(error.TooBig, f.setLength(1 << 32), "a length of 4 GB");
    }
    try expectError(error.BadAddress, f.write(@as([*]const u8, @ptrFromInt(0x10))[0..4]), "a bad address");
    try f.close();
    try expectContent(file, data[0..7000], "longer again");
    f = try File.open(file, null, 0);
    try expectError(error.BadHandle, f.write("x"), "opened for reading");
    try expectError(error.InUse, files.delete(file, null), "delete an open file");
    try f.close();
    f = try File.openToWrite(file, null, 0, .empty);
    try f.stat(&entry);
    try expect(entry.size == 0, "emptied");
    try f.write("new");
    // A new name while it is open.
    try files.rename(file, other, null);
    try f.write(" text");
    try f.close();
    try expectContent(other, "new text", "renamed while open");
    try expectError(error.NotFound, files.stat(file, null, &entry), "the old name");

    // Directories.
    try files.makeDirectory(dir, null);
    try expectError(error.Exists, files.makeDirectory(dir, null), "the directory is there");
    try expectError(error.IsDirectory, File.openToWrite(dir, null, 0, .if_missing), "a directory as a file");
    try files.rename(other, inside, null);
    try expectContent(inside, "new text", "moved");
    try expectError(error.NotEmpty, files.removeDirectory(dir, null), "a directory with a file");
    try expectError(error.NotDirectory, files.removeDirectory(inside, null), "a file");
    try expectError(error.IsDirectory, files.delete(dir, null), "delete a directory");
    const d = try files.Directory.open(dir, null);
    try expect(try d.next(&entry) and std.mem.eql(u8, entry.longName(), "Inside it.txt"), "the long name");
    try expect(std.mem.eql(u8, entry.shortName(), if (server) SERVER_NAME else "INSIDE~1.TXT"), "the short name");
    try expect(!try d.next(&entry), "one file");
    try d.close();
    try expectError(error.Invalid, files.rename(dir, itself, null), "a directory into itself");
    try expectError(error.OtherDrive, files.rename(inside, if (letter == 'B') "C:/X" else "B:/X", null), "another drive");

    // Only the capitals change, and a name in small letters needs no long one.
    try files.rename(inside, upper, null);
    try files.rename(upper, short, null);
    try files.stat(short, null, &entry);
    try expect(std.mem.eql(u8, entry.longName(), "short.txt") and std.mem.eql(u8, entry.shortName(), "SHORT.TXT"), "small letters");

    // Attributes and dates.
    try files.changeEntry(short, null, .{ .what = 15, .attr = 0x21, .write_date = 0x3C21, .write_time = 0x6000, .create_date = 0x3C22, .create_time = 0x6001, .access_date = 0x3C23 });
    try files.stat(short, null, &entry);
    try expect(entry.attr == 0x21 and entry.write_date == 0x3C21 and entry.write_time == 0x6000, "attributes and date");
    try expect(server or entry.create_date == 0x3C22 and entry.create_time == 0x6001 and entry.access_date == 0x3C23, "the other dates");
    try expectError(error.NoAccess, File.openToWrite(short, null, 0, .no), "write a read-only file");
    try expectError(error.NoAccess, files.delete(short, null), "delete a read-only file");
    try expectError(error.Invalid, files.changeEntry(short, null, .{ .what = 1, .attr = 0x10 }), "make a directory of it");
    try expectError(error.Invalid, files.changeEntry(short, null, .{ .what = 2, .write_date = 0x3C20 }), "day 0");
    try files.changeEntry(short, null, .{ .what = 1, .attr = 0 });
    try files.stat(short, null, &entry);
    try expect(entry.attr == 0 and entry.write_date == 0x3C21, "only the attributes");

    try files.delete(short, null);
    try files.removeDirectory(dir, null);

    // An editor with FCBs saves a file: the long name comes back.
    f = try File.openToWrite(file, null, 0, .new);
    try f.close();
    var name: [11]u8 = undefined;
    try setShortName(&name, file);
    var fcb: [36]u8 = @splat(0);
    fcb[0] = letter - 'A' + 1;
    fcb[1..12].* = name[0..8].* ++ "$$$".*;
    var dma: [128]u8 = @splat('e');
    _ = sys.fDmaOff(&dma);
    try expect(sys.fMake(&fcb) == 0 and sys.fWriteSeq(&fcb) == 0 and sys.fClose(&fcb) == 0, "the new file");
    fcb[12..].* = @splat(0);
    fcb[1..12].* = name;
    fcb[17..28].* = name[0..8].* ++ "BAK".*;
    try expect(sys.fRename(&fcb) == 0, "to .BAK");
    fcb[1..12].* = name[0..8].* ++ "$$$".*;
    fcb[17..28].* = name;
    try expect(sys.fRename(&fcb) == 0, "to .TXT");
    try expectContent(file, &dma, "saved with the long name");
    try files.stat(file, null, &entry);
    try expect(std.mem.eql(u8, entry.longName(), "Written by handle.txt"), "its long name");
    // The same with a delete and a new file.
    fcb[12..].* = @splat(0);
    fcb[1..12].* = name;
    try expect(sys.fDelete(&fcb) == 0, "delete");
    fcb[12..].* = @splat(0);
    try expect(sys.fMake(&fcb) == 0 and sys.fClose(&fcb) == 0, "and new");
    try files.stat(file, null, &entry);
    try expect(std.mem.eql(u8, entry.longName(), "Written by handle.txt"), "the long name again");
    try files.delete(file, null);
    fcb[1..12].* = name[0..8].* ++ "BAK".*;
    try expect(sys.fDelete(&fcb) == 0, "the .BAK file");

    // Left open with text in it: the end of the program writes it.
    f = try File.openToWrite(other, null, 0, .empty);
    try f.write("left open");
    io.writeStr("ALL RIGHT\r\n");
}
