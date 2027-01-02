//! `UPDATE {d:} {d:/directory} {;N}`: renews the system, the drivers and the UEFI loader on
//! the stick that a PC starts from. They come from a directory on the server, `A:/STICK`,
//! which `zig build update` makes. Its file `STICK.LST` names them, with their checksums.
//!
//! Until all new files are on the stick, and have been read back, they have the type
//! `.NEW`, and nothing else has changed. Then each of them takes the place of the old
//! one, which stays as `.OLD`.
//!
//! `.OLD` has to be a system that works. So when the stick is renewed twice without a
//! start between them, the second time leaves `.OLD` alone and drops the file that it
//! replaces, which has never run. `UPDATE.LOG` on the stick remembers which files those are.

const std = @import("std");
const builtin = @import("builtin");
const tdos = @import("libtdos");
const io = tdos.io;
const sys = tdos.sys;

const SYSTEM = "OSMASTER.SYS";
const LISTING = "STICK.LST";
const LOG = "UPDATE.LOG";
const DEFAULT_SOURCE = "A:/STICK";
const FIRST_LINE = "TurboDOS-Zig stick 1";
const MAX_FILES = 24;
const MAX_TEXT = 4096;
const Sum = [32]u8;

const File = struct {
    /// With its directory, such as `DRIVERS/CKTRTL.DRV`.
    path: []const u8,
    size: u32,
    sum: Sum,
    state: enum { same, changed, missing } = .same,
    /// It was replaced since this PC started, so it has never run.
    never_ran: bool = false,

    fn dir(f: *const File) []const u8 {
        return f.path[0 .. std.mem.lastIndexOfScalar(u8, f.path, '/') orelse 0];
    }

    fn name(f: *const File) [11]u8 {
        const at = if (std.mem.lastIndexOfScalar(u8, f.path, '/')) |i| i + 1 else 0;
        return name11(f.path[at..]).?;
    }

    fn nameAs(f: *const File, kind: *const [3]u8) [11]u8 {
        return f.name()[0..8].* ++ kind.*;
    }
};

const Listing = struct {
    files: [MAX_FILES]File = undefined,
    count: usize = 0,

    fn all(l: *Listing) []File {
        return l.files[0..l.count];
    }
};

/// A plain name, as the listing has it.
fn name11(text: []const u8) ?[11]u8 {
    const parsed = tdos.path.parseFcb(text) catch return null;
    if (!parsed.has_name or parsed.has_wild) return null;
    // Nothing was cut off or changed.
    var buf: [12]u8 = undefined;
    const back = parsed.fcb[1..12].*;
    if (!std.mem.eql(u8, tdos.path.formatName83Trimmed(&back, &buf), text)) return null;
    return back;
}

/// A file of the stick: no drive, no `..`, and none of the types that are used here.
fn isGoodPath(path: []const u8) bool {
    if (path.len > 60) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        const n = name11(part) orelse return false;
        for ([_][]const u8{ "NEW", "OLD", "TMP" }) |kind| if (std.mem.eql(u8, n[8..], kind)) return false;
    }
    return true;
}

/// Lines of `size checksum path` after the first one.
fn parseListing(text: []const u8, out: *Listing) bool {
    var lines = std.mem.tokenizeAny(u8, text[0 .. std.mem.indexOfScalar(u8, text, 0x1A) orelse text.len], "\r\n");
    if (!std.mem.eql(u8, lines.next() orelse return false, FIRST_LINE)) return false;
    out.count = 0;
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const size = std.fmt.parseInt(u32, words.next() orelse return false, 10) catch return false;
        const hex = words.next() orelse return false;
        const path = words.next() orelse return false;
        if (words.next() != null or hex.len != 64 or size == 0 or !isGoodPath(path) or out.count == MAX_FILES) return false;
        var f: File = .{ .path = path, .size = size, .sum = undefined };
        _ = std.fmt.hexToBytes(&f.sum, hex) catch return false;
        for (out.all()) |*other| if (std.mem.eql(u8, other.path, path)) return false;
        out.files[out.count] = f;
        out.count += 1;
    }
    return out.count > 0;
}

/// Marks the files that the log names, if it is of this run of the system. Both times are
/// the seconds when a system started.
fn readLog(text: []const u8, started: u64, listing: *Listing) void {
    var lines = std.mem.tokenizeAny(u8, text[0 .. std.mem.indexOfScalar(u8, text, 0x1A) orelse text.len], "\r\n");
    const then = std.fmt.parseInt(u64, lines.next() orelse return, 10) catch return;
    // The clock and the count since the start are not read at the same moment.
    if (@max(then, started) - @min(then, started) > 5) return;
    while (lines.next()) |line| {
        for (listing.all()) |*f| if (std.mem.eql(u8, f.path, line)) {
            f.never_ran = true;
        };
    }
}

fn writeLog(buf: []u8, started: u64, listing: *Listing) ?[]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.print("{d}\r\n", .{started}) catch return null;
    for (listing.all()) |*f| if (f.never_ran) w.print("{s}\r\n", .{f.path}) catch return null;
    return w.buffered();
}

/// When this system started, by its own clock, or null if it can't say.
fn startedAt() ?u64 {
    var t: sys.TdosTime = .{};
    if (sys.tGet(&t) != 0) return null;
    const ms = tdos.calls.now();
    if (ms == 0 or t.days == 0) return null;
    const now = @as(u64, t.days) * 86400 + @as(u64, t.hour) * 3600 + @as(u64, t.min) * 60 + t.sec;
    return now -| ms / 1000;
}

/// A directory on a drive.
const Place = struct {
    drive: u8,
    dir: []const u8 = "",

    /// Goes to its subdirectory `sub`.
    fn enter(p: Place, sub: []const u8) bool {
        if (tdos.tdos.fatdirChdir(p.drive, "/") != 0) return false;
        for ([_][]const u8{ std.mem.trim(u8, p.dir, "/"), sub }) |d| {
            if (d.len > 0 and tdos.tdos.fatdirChdir(p.drive, d) != 0) return false;
        }
        return true;
    }

    fn make(p: Place, sub: []const u8) bool {
        if (p.enter(sub)) return true;
        if (!p.enter("")) return false;
        var parts = std.mem.tokenizeScalar(u8, sub, '/');
        while (parts.next()) |d| {
            if (tdos.tdos.fatdirChdir(p.drive, d) == 0) continue;
            if (tdos.tdos.fatdirMkdir(p.drive, d) != 0 or tdos.tdos.fatdirChdir(p.drive, d) != 0) return false;
        }
        return true;
    }

    fn fcb(p: Place, name: *const [11]u8) [36]u8 {
        var f: [36]u8 = @splat(0);
        f[0] = p.drive + 1;
        f[1..12].* = name.*;
        return f;
    }

    // The rest is about the directory that `enter` went to.

    fn has(p: Place, name: *const [11]u8) bool {
        var e: tdos.tdos.FatDirEntry = .{};
        return tdos.tdos.fatdirFind(p.drive, 0, 0x06, name, 0xFFFF, &e) == 0;
    }

    fn delete(p: Place, name: *const [11]u8) bool {
        if (!p.has(name)) return true;
        var f = p.fcb(name);
        return sys.fDelete(&f) <= 3 and !p.has(name);
    }

    fn rename(p: Place, from: *const [11]u8, to: *const [11]u8) bool {
        var f = p.fcb(from);
        f[17..28].* = to.*;
        return sys.fRename(&f) <= 3;
    }

    const Reader = struct {
        fcb: [36]u8,
        left: u32,
        size: u32,
        record: [128]u8 = undefined,

        fn next(r: *Reader) ?[]const u8 {
            _ = sys.fDmaOff(&r.record);
            if (r.left == 0 or sys.fReadSeq(&r.fcb) != 0) return null;
            const n = @min(r.left, r.record.len);
            r.left -= n;
            return r.record[0..n];
        }

        fn close(r: *Reader) void {
            _ = sys.fClose(&r.fcb);
        }
    };

    fn open(p: Place, name: *const [11]u8) ?Reader {
        var r: Reader = .{ .fcb = p.fcb(name), .left = 0, .size = 0 };
        r.fcb[32] = 1; // the length too
        if (sys.tdosOpenLen(&r.fcb) != 0) return null;
        r.size = std.mem.readInt(u32, r.fcb[32..36], .little);
        r.left = r.size;
        r.fcb[12] = 0;
        r.fcb[14] = 0;
        r.fcb[32..36].* = @splat(0);
        return r;
    }

    fn readText(p: Place, name: *const [11]u8, buf: []u8) ?[]const u8 {
        var r = p.open(name) orelse return null;
        defer r.close();
        if (r.size > buf.len) return null;
        var n: usize = 0;
        while (r.next()) |part| {
            @memcpy(buf[n..][0..part.len], part);
            n += part.len;
        }
        return if (n == r.size) buf[0..n] else null;
    }

    fn isFile(p: Place, name: *const [11]u8, f: *const File) bool {
        var r = p.open(name) orelse return false;
        defer r.close();
        if (r.size != f.size) return false;
        var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
        while (r.next()) |part| hash.update(part);
        return r.left == 0 and std.mem.eql(u8, &hash.finalResult(), &f.sum);
    }

    const Writer = struct {
        fcb: [36]u8,
        size: u32 = 0,

        /// Each part but the last one has 128 bytes.
        fn add(w: *Writer, part: []const u8) bool {
            var record: [128]u8 = @splat(0x1A);
            @memcpy(record[0..part.len], part);
            w.size += @intCast(part.len);
            _ = sys.fDmaOff(&record);
            return sys.fWriteSeq(&w.fcb) == 0;
        }

        fn finish(w: *Writer, good: bool) bool {
            std.mem.writeInt(u32, w.fcb[32..36], w.size, .little);
            const cut = good and sys.tdosSetLen(&w.fcb) == 0;
            return sys.fClose(&w.fcb) <= 3 and cut;
        }
    };

    fn create(p: Place, name: *const [11]u8) ?Writer {
        if (!p.delete(name)) return null;
        var w: Writer = .{ .fcb = p.fcb(name) };
        return if (sys.tdosMakeLen(&w.fcb) == 0) w else null;
    }

    fn writeText(p: Place, name: *const [11]u8, text: []const u8) bool {
        var w = p.create(name) orelse return false;
        var good = true;
        var rest = text;
        while (good and rest.len > 0) {
            const n = @min(rest.len, 128);
            good = w.add(rest[0..n]);
            rest = rest[n..];
        }
        return w.finish(good);
    }
};

fn copy(from: Place, to: Place, f: *const File) ?[]const u8 {
    const new = f.nameAs("NEW");
    const name = f.name();
    if (!from.enter(f.dir())) return "its directory is missing on the server";
    var r = from.open(&name) orelse return "it is missing on the server";
    defer r.close();
    if (r.size != f.size) return "it isn't the one in " ++ LISTING;
    if (!to.make(f.dir())) return "its directory can't be made";
    var w = to.create(&new) orelse return "it can't be created";
    var good = true;
    while (good) good = w.add(r.next() orelse break);
    if (!w.finish(good)) return "it can't be written: is the stick full?";
    if (r.left != 0) return "it can't be read";
    if (!to.isFile(&new, f)) return "the copy isn't the file in " ++ LISTING;
    return null;
}

/// Null, or what went wrong. Then the old file is in its place.
fn swap(to: Place, f: *const File) ?[]const u8 {
    const new = f.nameAs("NEW");
    const old = f.nameAs("OLD");
    const name = f.name();
    if (!to.enter(f.dir())) return "its directory is gone";
    if (to.has(&name)) {
        if (f.never_ran) {
            // Out of the way, but not gone before the new one is in its place.
            const between = f.nameAs("TMP");
            if (!to.delete(&between) or !to.rename(&name, &between)) return "the old one can't be renamed";
            if (to.rename(&new, &name)) {
                _ = to.delete(&between);
                return null;
            }
            return if (to.rename(&between, &name)) "the new one can't be renamed" else "it is now called .TMP";
        }
        if (!to.delete(&old)) return "the one with .OLD can't be deleted";
        if (!to.rename(&name, &old)) return "the old one can't be renamed";
        if (to.rename(&new, &name)) return null;
        return if (to.rename(&old, &name)) "the new one can't be renamed" else "it is now called .OLD";
    }
    return if (to.rename(&new, &name)) null else "the new one can't be renamed";
}

fn removeNew(to: Place, files: []const File) void {
    for (files) |*f| if (f.state != .same and to.enter(f.dir())) {
        const new = f.nameAs("NEW");
        _ = to.delete(&new);
    };
}

fn isStick(drive: u8) bool {
    if (tdos.fs_cap.probeDrive(drive).kind != .fat) return false;
    var cwd: [124]u8 = @splat(0);
    const before = tdos.tdos.SavedCwd.capture(drive, &cwd);
    const root: Place = .{ .drive = drive };
    defer _ = tdos.tdos.fatdirChdir(drive, before);
    return root.enter("") and (root.has("OSMASTERSYS") or root.has("OSMASTEROLD"));
}

fn isLocal(drive: u8) bool {
    var info: tdos.tdos.LocalDriveInfo = .{};
    return tdos.tdos.diskioDriveInfo(drive, &info) == 0 and info.dev_sectors != 0;
}

/// The only local drive with a system on it.
fn findStick() ?u8 {
    var found: ?u8 = null;
    for (0..16) |d| {
        const drive: u8 = @intCast(d);
        if (!isLocal(drive) or !isStick(drive)) continue;
        if (found) |first| {
            io.screenFmt("{c}: and {c}: both have " ++ SYSTEM ++ ". Say which one, as in UPDATE {c}:\r\n", .{ 'A' + first, 'A' + drive, 'A' + first });
            return null;
        }
        found = drive;
    }
    if (found == null) io.screenLine("No local drive has " ++ SYSTEM);
    return found;
}

fn usage() usize {
    io.screenLine("Usage: UPDATE {d:} {d:/directory} {;N}");
    return 1;
}

fn run() usize {
    var tail: tdos.args.TailBuffer = undefined;
    const args = tdos.prompt.parseArgs(tdos.args.readTail(&tail), 2, .{ .n = true }) catch return usage();
    var drive: ?u8 = null;
    var source: []const u8 = DEFAULT_SOURCE;
    for (args.positional[0..args.count], 0..) |arg, i| {
        const d = tdos.path.splitDrive(arg) catch return usage();
        if (d.rest.len == 0 and d.drive != null and i == 0) drive = d.drive else if (i + 1 == args.count) source = arg else return usage();
    }
    const split = tdos.path.splitDrive(source) catch return usage();
    const from: Place = .{ .drive = split.drive orelse sys.drvGet(), .dir = split.rest };

    var node: tdos.tdos.TdosNodeInfo = .{};
    if (sys.tdosNodeInfo(&node) != 0 or node.priv & 0x80 == 0) {
        io.screenLine("UPDATE requires privileged logon");
        return 1;
    }
    // Only user 0 has directories.
    const user = sys.fUserNum(0xFF);
    _ = sys.fUserNum(0);
    defer _ = sys.fUserNum(@truncate(user));

    const to: Place = .{ .drive = drive orelse findStick() orelse return 1 };
    if (drive != null and (!isLocal(to.drive) or !isStick(to.drive))) {
        io.screenFmt("{c}: is not a local drive with " ++ SYSTEM ++ "\r\n", .{'A' + to.drive});
        return 1;
    }

    var cwds: [2][124]u8 = @splat(@splat(0));
    const from_cwd = tdos.tdos.SavedCwd.capture(from.drive, &cwds[0]);
    const to_cwd = tdos.tdos.SavedCwd.capture(to.drive, &cwds[1]);
    defer _ = tdos.tdos.fatdirChdir(from.drive, from_cwd);
    defer _ = tdos.tdos.fatdirChdir(to.drive, to_cwd);
    return renew(from, to, source, args.flags.opt_n);
}

var wanted: Listing = .{};
var listing_text: [MAX_TEXT]u8 = undefined;
var log_text: [MAX_TEXT]u8 = undefined;

fn renew(from: Place, to: Place, source: []const u8, no_question: bool) usize {
    const letter = 'A' + to.drive;
    const text = if (from.enter("")) from.readText(&comptime name11(LISTING).?, &listing_text) else null;
    if (text == null or !parseListing(text.?, &wanted)) {
        io.screenFmt("No files for a stick in {s} (" ++ LISTING ++ " is missing or damaged)\r\n", .{source});
        return 1;
    }

    var todo: usize = 0;
    for (wanted.all()) |*f| {
        const name = f.name();
        const there = to.enter(f.dir()) and to.has(&name);
        f.state = if (!there) .missing else if (to.isFile(&name, f)) .same else .changed;
        if (f.state == .same) continue;
        todo += 1;
        io.writeFmt("{s:<24}{s:<9}{d:>9} bytes\r\n", .{ f.path, if (there) "changed" else "new", f.size });
    }
    if (todo == 0) {
        io.writeFmt("{c}: is up to date with {s}\r\n", .{ letter, source });
        return 0;
    }
    if (!no_question) {
        var buf: [64]u8 = undefined;
        if (!io.promptYesNo(std.fmt.bufPrint(&buf, "Ok to update {c}: (y/n)? ", .{letter}) catch "Ok to update (y/n)? ")) return 1;
    }

    for (wanted.all()) |*f| if (f.state != .same) {
        if (copy(from, to, f)) |why| {
            io.screenFmt("{s}: {s}\r\n", .{ f.path, why });
            removeNew(to, wanted.all());
            io.screenFmt("{c}: still has the old files\r\n", .{letter});
            return 1;
        }
        io.writeFmt("{s} copied and checked\r\n", .{f.path});
    };

    const started = startedAt();
    if (started != null and to.enter("")) {
        if (to.readText(&comptime name11(LOG).?, &log_text)) |t| readLog(t, started.?, &wanted);
    }
    var done: usize = 0;
    var failed = false;
    for (wanted.all()) |*f| if (f.state != .same) {
        if (swap(to, f)) |why| {
            io.screenFmt("{s}: {s}\r\n", .{ f.path, why });
            failed = true;
            break; // a new driver may need the new system
        }
        f.state = .same;
        f.never_ran = true;
        done += 1;
    };
    // After the files: without it, the next time only makes .OLD as usual.
    if (done > 0 and started != null and to.enter("")) {
        if (writeLog(&log_text, started.?, &wanted)) |t| _ = to.writeText(&comptime name11(LOG).?, t);
    }
    if (failed) {
        removeNew(to, wanted.all());
        io.screenFmt("{c}: has {d} of {d} new files\r\n", .{ letter, done, todo });
        return 1;
    }
    io.writeFmt("{c}: is updated, and counts from the next start (SHUTDOWN). Old files: .OLD\r\n", .{letter});
    return 0;
}

const Entry = struct {
    export fn main() callconv(.c) usize {
        return run();
    }
};

comptime {
    if (!builtin.is_test) _ = Entry;
}

const testing = std.testing;
const SUM = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

test "the listing" {
    var l: Listing = .{};
    try testing.expect(parseListing(FIRST_LINE ++ "\r\n544219 " ++ SUM ++ " OSMASTER.SYS\r\n7 " ++ SUM ++ " EFI/BOOT/BOOTX64.EFI\r\n\x1A\x1A", &l));
    try testing.expectEqual(2, l.count);
    try testing.expectEqualStrings("", l.files[0].dir());
    try testing.expectEqualStrings("OSMASTERNEW", &l.files[0].nameAs("NEW"));
    try testing.expectEqualStrings("EFI/BOOT", l.files[1].dir());
    try testing.expectEqualStrings("BOOTX64 EFI", &l.files[1].name());
    try testing.expectEqual(0x23, l.files[1].sum[1]);
    for ([_][]const u8{
        "",
        FIRST_LINE,
        "TurboDOS-Zig stick 2\r\n7 " ++ SUM ++ " A.SYS",
        FIRST_LINE ++ "\n0 " ++ SUM ++ " A.SYS",
        FIRST_LINE ++ "\n7 " ++ SUM[1..] ++ " A.SYS",
        FIRST_LINE ++ "\n7 " ++ SUM ++ " A.SYS B",
        FIRST_LINE ++ "\n7 " ++ SUM ++ " A.SYS\n7 " ++ SUM ++ " A.SYS",
        FIRST_LINE ++ "\n7 " ++ SUM,
    }) |bad| try testing.expect(!parseListing(bad, &l));
}

test "only plain paths on the stick itself" {
    for ([_][]const u8{ "A.SYS", "DRIVERS/CKTE1K.DRV", "EFI/BOOT/BOOTX64.EFI" }) |p| try testing.expect(isGoodPath(p));
    for ([_][]const u8{ "", "/A.SYS", "A:B.SYS", "../A.SYS", "A//B", "A/", "*.SYS", "A?", "osmaster.sys", "OSMASTER.NEW", "D/X.OLD", "MUCHTOOLONG.SYS", "A.LONG", "A\\B" }) |p| {
        try testing.expect(!isGoodPath(p));
    }
}

test "the log counts only for the same run of the system" {
    var l: Listing = .{};
    const text = FIRST_LINE ++ "\n7 " ++ SUM ++ " A.SYS\n7 " ++ SUM ++ " B.SYS";
    try testing.expect(parseListing(text, &l));
    l.files[1].never_ran = true;
    var buf: [100]u8 = undefined;
    const log = writeLog(&buf, 1000, &l).?;
    for ([_]struct { u64, bool }{ .{ 1000, true }, .{ 1005, true }, .{ 996, true }, .{ 1006, false }, .{ 1060, false } }) |c| {
        try testing.expect(parseListing(text, &l));
        readLog(log, c[0], &l);
        try testing.expect(!l.files[0].never_ran);
        try testing.expectEqual(c[1], l.files[1].never_ran);
    }
}
