//! Names in a FAT directory: long names (UTF-16 in entries before the short one), short
//! names with the lower-case flags, and how a name in a path is compared with them.
//!
//! From Microsoft's FAT specification 1.03 ("Long Directory Entries"). Two points are not
//! in it, and are done as Windows and Linux do: the lower-case flags in byte 12 of a short
//! entry, and the table for upper case (`std.os.windows.nls`). Characters of a short name
//! above 0x7F are in code page 437.

const std = @import("std");
const upcase = std.os.windows.nls.upcaseW;

pub const MAX_NAME: usize = 255;
/// Of a name of 255 units in UTF-8.
pub const MAX_UTF8: usize = MAX_NAME * 3;
/// Of a short name in UTF-8.
pub const MAX_SHORT_UTF8: usize = 12 * 3;
const UNITS_PER_ENTRY: usize = 13;
/// Entries that the longest name takes.
pub const MAX_ENTRIES: usize = (MAX_NAME + UNITS_PER_ENTRY - 1) / UNITS_PER_ENTRY;

/// In byte 12 of a short entry: the name or the extension is to be shown in lower case.
pub const LOWER_NAME: u8 = 0x08;
pub const LOWER_EXT: u8 = 0x10;

const LAST: u8 = 0x40;

pub fn isLongEntry(attr: u8) bool {
    return attr & 0x3F == 0x0F;
}

pub fn shortChecksum(name11: *const [11]u8) u8 {
    var sum: u8 = 0;
    for (name11) |b| sum = ((sum & 1) << 7) +% (sum >> 1) +% b;
    return sum;
}

fn isBadUnit(u: u16) bool {
    return switch (u) {
        0...0x1F, '"', '*', '/', ':', '<', '>', '?', '\\', '|' => true,
        else => false,
    };
}

/// Dots and spaces at the end of a name don't count.
fn trimmed(name: []const u16) []const u16 {
    var n = name.len;
    while (n > 0 and (name[n - 1] == '.' or name[n - 1] == ' ')) n -= 1;
    return name[0..n];
}

/// Collects the entries of a long name, which come before the short entry, last part first.
/// What doesn't fit together is left out: the file then has its short name only.
pub const LongName = struct {
    units: [MAX_ENTRIES * UNITS_PER_ENTRY]u16 = undefined,
    len: usize = 0,
    /// Number of the part that was read last. 0: there is no name.
    part: u8 = 0,
    sum: u8 = 0,

    pub fn reset(self: *LongName) void {
        self.part = 0;
    }

    pub fn add(self: *LongName, raw: *const [32]u8) void {
        const last = raw[0] & LAST != 0;
        const part = raw[0] & ~LAST;
        const in_turn = if (last) part >= 1 and part <= MAX_ENTRIES else self.part > 1 and part == self.part - 1 and raw[13] == self.sum;
        if (raw[0] == 0xE5 or raw[12] != 0 or !in_turn) return self.reset();

        const start = (@as(usize, part) - 1) * UNITS_PER_ENTRY;
        var n: usize = 0;
        for ([_]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 }) |off| {
            const u = std.mem.readInt(u16, raw[off..][0..2], .little);
            if (last and u == 0) break;
            if (isBadUnit(u)) return self.reset();
            self.units[start + n] = u;
            n += 1;
        }
        if (last) {
            self.len = start + n;
            self.sum = raw[13];
            if (n == 0 or self.len > MAX_NAME) return self.reset();
        }
        self.part = part;
    }

    /// The name that belongs to this short entry, if there is one.
    pub fn of(self: *const LongName, name11: *const [11]u8) ?[]const u16 {
        if (self.part != 1 or self.sum != shortChecksum(name11)) return null;
        const name = self.units[0..self.len];
        return if (trimmed(name).len == 0) null else name;
    }
};

/// Code page 437 from 0x80.
const cp437 = blk: {
    const text = "ÇüéâäàåçêëèïîìÄÅÉæÆôöòûùÿÖÜ¢£¥₧ƒáíóúñÑªº¿⌐¬½¼¡«»░▒▓│┤╡╢╖╕╣║╗╝╜╛┐└┴┬├─┼╞╟╚╔╩╦╠═╬╧╨╤╥╙╘╒╓╫╪┘┌█▄▌▐▀αßΓπΣσµτΦΘΩδ∞φε∩≡±≥≤⌠⌡÷≈°∙·√ⁿ²■\u{A0}";
    @setEvalBranchQuota(10000);
    break :blk std.unicode.utf8ToUtf16LeStringLiteral(text)[0..128].*;
};

fn shortUnit(byte: u8, lower: bool) u16 {
    if (byte >= 0x80) return cp437[byte - 0x80];
    return if (lower) std.ascii.toLower(byte) else byte;
}

/// A short name as it is shown, with `flags` (byte 12 of the entry) or 0 for upper case.
pub fn shortName(name11: *const [11]u8, flags: u8, out: *[12]u16) []const u16 {
    const name = std.mem.trimEnd(u8, name11[0..8], " ");
    const ext = std.mem.trimEnd(u8, name11[8..11], " ");
    var n: usize = 0;
    for (name, 0..) |b, i| {
        // 0xE5 at the start means a deleted entry, so that character is stored as 5
        out[n] = shortUnit(if (i == 0 and b == 0x05) 0xE5 else b, flags & LOWER_NAME != 0);
        n += 1;
    }
    if (ext.len > 0) {
        out[n] = '.';
        n += 1;
        for (ext) |b| {
            out[n] = shortUnit(b, flags & LOWER_EXT != 0);
            n += 1;
        }
    }
    return out[0..n];
}

pub const PathError = error{ NameTooLong, BadName };

/// One name of a path, from UTF-8.
pub fn fromPath(component: []const u8, buf: *[MAX_NAME]u16) PathError![]const u16 {
    const len = std.unicode.calcWtf16LeLen(component) catch return error.BadName;
    if (len > buf.len) return error.NameTooLong;
    const name = buf[0 .. std.unicode.wtf8ToWtf16Le(buf, component) catch return error.BadName];
    for (name) |*u| {
        u.* = std.mem.littleToNative(u16, u.*);
        if (isBadUnit(u.*)) return error.BadName;
    }
    return if (trimmed(name).len == 0) error.BadName else name;
}

pub fn toUtf8(name: []const u16, out: []u8) []const u8 {
    comptime std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
    return out[0..std.unicode.wtf16LeToWtf8(out, name)];
}

pub const Match = enum(u2) {
    none,
    /// The short name of a file that also has a long one.
    short,
    ignoring_case,
    exact,
};

fn sameIgnoringCase(a: []const u16, b: []const u16) bool {
    const x = trimmed(a);
    const y = trimmed(b);
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (p != q and upcase(p) != upcase(q)) return false;
    return true;
}

/// How well `wanted` fits the entry. A file without a long name has its short name for one.
pub fn match(wanted: []const u16, long: ?[]const u16, name11: *const [11]u8, flags: u8) Match {
    var buf: [12]u16 = undefined;
    const short = shortName(name11, if (long == null) flags else 0, &buf);
    const shown = long orelse short;
    if (std.mem.eql(u16, wanted, shown)) return .exact;
    if (sameIgnoringCase(wanted, shown)) return .ignoring_case;
    if (long != null and sameIgnoringCase(wanted, short)) return .short;
    return .none;
}

// --- Tests ---

const t = std.testing;

/// The entries of a long name, in the order of the disk.
pub fn testEntries(name: []const u8, name11: *const [11]u8, out: [][32]u8) ![][32]u8 {
    var units: [MAX_NAME + 14]u16 = @splat(0xFFFF);
    const n = try std.unicode.utf8ToUtf16Le(&units, name);
    const count = (n + 12) / 13;
    if (n % 13 != 0) units[n] = 0;
    for (0..count) |i| {
        const part = count - i;
        const e = &out[i];
        e.* = @splat(0);
        e[0] = @as(u8, @intCast(part)) | if (i == 0) LAST else 0;
        e[11] = 0x0F;
        e[13] = shortChecksum(name11);
        for ([_]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 }, 0..) |off, k|
            std.mem.writeInt(u16, e[off..][0..2], units[(part - 1) * 13 + k], .little);
    }
    return out[0..count];
}

test "long names: parts in order, checksum, damage" {
    var entries: [MAX_ENTRIES][32]u8 = undefined;
    const short = "MYDOCU~1TXT";
    var ln: LongName = .{};
    var utf8: [MAX_UTF8]u8 = undefined;
    const longest: [255]u8 = @splat('x');
    for ([_][]const u8{ "My Document with a long name.txt", "a", "exactly13char", "Grüße, 世界 😀.txt", &longest }) |name| {
        const e = try testEntries(name, short, &entries);
        for (e) |*raw| ln.add(raw);
        try t.expectEqualStrings(name, toUtf8(ln.of(short).?, &utf8));
        try t.expect(ln.of("MYDOCU~2TXT") == null);
        ln.reset();
        try t.expect(ln.of(short) == null);
    }
    const e = try testEntries("My Document with a long name.txt", short, &entries);
    try t.expectEqual(3, e.len);
    // The part in the middle is missing, the last is missing, or one is of another file.
    for ([_]usize{ 1, 0 }) |missing| {
        ln.reset();
        for (e, 0..) |*raw, i| if (i != missing) ln.add(raw);
        try t.expect(ln.of(short) == null);
    }
    ln.reset();
    e[1][13] +%= 1;
    for (e) |*raw| ln.add(raw);
    try t.expect(ln.of(short) == null);
    e[1][13] -%= 1;
    // A slash in the name would lead somewhere else.
    std.mem.writeInt(u16, e[1][5..7], '/', .little);
    for (e) |*raw| ln.add(raw);
    try t.expect(ln.of(short) == null);
}

test "short names and matching" {
    var buf: [12]u16 = undefined;
    var utf8: [MAX_SHORT_UTF8]u8 = undefined;
    try t.expectEqualStrings("README.TXT", toUtf8(shortName("README  TXT", 0, &buf), &utf8));
    try t.expectEqualStrings("readme.TXT", toUtf8(shortName("README  TXT", LOWER_NAME, &buf), &utf8));
    try t.expectEqualStrings("README.txt", toUtf8(shortName("README  TXT", LOWER_EXT, &buf), &utf8));
    try t.expectEqualStrings("MAKEFILE", toUtf8(shortName("MAKEFILE   ", 0, &buf), &utf8));
    try t.expectEqualStrings("GRÜN", toUtf8(shortName("GR\x9AN       ", 0, &buf), &utf8));
    try t.expectEqualStrings("σA", toUtf8(shortName("\x05A         ", 0, &buf), &utf8));
    try t.expectEqual(@as(u16, 0xA0), cp437[127]);

    var w: [MAX_NAME]u16 = undefined;
    var l: [MAX_NAME]u16 = undefined;
    const long = try fromPath("Grüße an Ärzte.txt", &l);
    const Case = struct { []const u8, Match };
    for ([_]Case{
        .{ "Grüße an Ärzte.txt", .exact },
        .{ "GRÜßE AN ärzte.TXT", .ignoring_case },
        .{ "Grüße an Ärzte.txt. .", .ignoring_case },
        .{ "gre~1.txt", .short },
        .{ "Gruße an Ärzte.txt", .none },
    }) |c| try t.expectEqual(c[1], match(try fromPath(c[0], &w), long, "GRE~1   TXT", 0));
    try t.expectEqual(Match.exact, match(try fromPath("readme.txt", &w), null, "README  TXT", LOWER_NAME | LOWER_EXT));
    try t.expectEqual(Match.ignoring_case, match(try fromPath("README.TXT", &w), null, "README  TXT", LOWER_NAME | LOWER_EXT));

    for ([_][]const u8{ "a:b", "a\\b", "a*", "a?", "a\x01", "...", " ", "\xFF" }) |bad|
        try t.expectError(error.BadName, fromPath(bad, &w));
    const long_ones: [256][2]u8 = @splat("ü".*);
    const text = std.mem.sliceAsBytes(&long_ones);
    try t.expectError(error.NameTooLong, fromPath(text, &w));
    try t.expectEqual(255, (try fromPath(text[2..], &w)).len);
}
