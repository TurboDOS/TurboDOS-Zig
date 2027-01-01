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
/// Where they are in an entry.
const UNIT_OFFSETS = [UNITS_PER_ENTRY]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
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
pub fn trimmed(name: []const u16) []const u16 {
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
        for (UNIT_OFFSETS) |off| {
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

// --- New names ---

/// How many entries a long name takes.
pub fn entryCount(name: []const u16) usize {
    return (name.len + UNITS_PER_ENTRY - 1) / UNITS_PER_ENTRY;
}

/// Makes one entry of a long name, `part` from 1. The highest part is the first on the disk.
pub fn longEntry(name: []const u16, part: usize, sum: u8, out: *[32]u8) void {
    out.* = @splat(0);
    out[0] = @intCast(part);
    if (part == entryCount(name)) out[0] |= LAST;
    out[11] = 0x0F;
    out[13] = sum;
    for (UNIT_OFFSETS, (part - 1) * UNITS_PER_ENTRY..) |off, i| {
        const u: u16 = if (i < name.len) name[i] else if (i == name.len) 0 else 0xFFFF;
        std.mem.writeInt(u16, out[off..][0..2], u, .little);
    }
}

pub fn isShortChar(c: u16) bool {
    return switch (c) {
        0...' ', '"', '*', '+', ',', '.', '/', ':', ';', '<', '=', '>', '?', '[', '\\', ']', '|' => false,
        else => c < 0x7F,
    };
}

/// What a new name becomes on the disk.
pub const NewName = struct {
    name11: [11]u8,
    /// Byte 12 of the short entry.
    flags: u8 = 0,
    /// The short entry can't hold it: it needs the long ones too.
    long: bool = true,
    /// `name11` isn't the name itself, and gets `~1`, `~2` and so on.
    numbered: bool = false,
};

/// A name of 8.3 characters is its own short name, and if each half has letters of one kind
/// only, also without a long one. Others get up to eight of their characters in capitals, and
/// `_` for each that can't be in one. That includes accented letters, although FAT allows
/// them: a program with FCBs has 7 bits for a character.
pub fn newName(name: []const u16) NewName {
    if (plainName(name)) |plain| return plain;
    var out: NewName = .{ .name11 = @splat(' '), .numbered = true };
    var start: usize = 0;
    while (start < name.len - 1 and (name[start] == '.' or name[start] == ' ')) start += 1;
    const rest = name[start..];
    const dot = std.mem.lastIndexOfScalar(u16, rest, '.');
    putShort(rest[0 .. dot orelse rest.len], out.name11[0..8]);
    if (dot) |d| putShort(rest[d + 1 ..], out.name11[8..11]);
    return out;
}

fn putShort(part: []const u16, out: []u8) void {
    var n: usize = 0;
    for (part) |u| {
        if (u == '.' or u == ' ') continue;
        if (n == out.len) return;
        out[n] = if (isShortChar(u)) std.ascii.toUpper(@intCast(u)) else '_';
        n += 1;
    }
}

fn plainName(name: []const u16) ?NewName {
    const dot = std.mem.indexOfScalar(u16, name, '.');
    const base = name[0 .. dot orelse name.len];
    const ext = if (dot) |d| name[d + 1 ..] else name[name.len..];
    if (base.len == 0 or base.len > 8 or ext.len > 3 or (dot != null and ext.len == 0)) return null;
    var out: NewName = .{ .name11 = @splat(' '), .long = false };
    for ([_][]const u16{ base, ext }, [_]usize{ 0, 8 }, [_]u8{ LOWER_NAME, LOWER_EXT }) |part, at, flag| {
        var lower = false;
        var upper = false;
        for (part, at..) |u, i| {
            if (!isShortChar(u)) return null;
            const c: u8 = @intCast(u);
            lower = lower or std.ascii.isLower(c);
            upper = upper or std.ascii.isUpper(c);
            out.name11[i] = std.ascii.toUpper(c);
        }
        if (lower and upper) out.long = true;
        if (lower) out.flags |= flag;
    }
    if (out.long) out.flags = 0;
    return out;
}

pub const MAX_NUMBER: u32 = 999_999;

/// `LONGNAMETXT` and 12 give `LONGN~12TXT`.
pub fn numberedName(base: *const [11]u8, number: u32) [11]u8 {
    var buf: [8]u8 = undefined;
    const tail = std.fmt.bufPrint(&buf, "~{d}", .{number}) catch unreachable;
    var out = base.*;
    const len = @min(std.mem.trimEnd(u8, base[0..8], " ").len, 8 - tail.len);
    @memset(out[len..8], ' ');
    @memcpy(out[len..][0..tail.len], tail);
    return out;
}

/// The number that `numberedName` has used for this name, or null if it isn't of `base`.
pub fn numberOf(base: *const [11]u8, name11: *const [11]u8) ?u32 {
    const tilde = std.mem.lastIndexOfScalar(u8, name11[0..8], '~') orelse return null;
    const digits = std.mem.trimEnd(u8, name11[tilde + 1 .. 8], " ");
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    const number = std.fmt.parseInt(u32, digits, 10) catch return null;
    if (number > MAX_NUMBER or !std.mem.eql(u8, name11, &numberedName(base, number))) return null;
    return number;
}

// --- Tests ---

const t = std.testing;

/// The entries of a long name, in the order of the disk.
fn testEntries(name: []const u8, name11: *const [11]u8, out: [][32]u8) ![][32]u8 {
    var units: [MAX_NAME]u16 = undefined;
    const long = units[0..try std.unicode.utf8ToUtf16Le(&units, name)];
    const count = entryCount(long);
    for (out[0..count], 0..) |*e, i| longEntry(long, count - i, shortChecksum(name11), e);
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

test "new names" {
    var w: [MAX_NAME]u16 = undefined;
    const Case = struct { []const u8, *const [11]u8, u8, bool, bool };
    for ([_]Case{
        .{ "README.TXT", "README  TXT", 0, false, false },
        .{ "readme.txt", "README  TXT", LOWER_NAME | LOWER_EXT, false, false },
        .{ "MAKE.txt", "MAKE    TXT", LOWER_EXT, false, false },
        .{ "a1-2", "A1-2       ", LOWER_NAME, false, false },
        .{ "Mixed.Txt", "MIXED   TXT", 0, true, false },
        .{ "Long name for it.text", "LONGNAMETEX", 0, true, true },
        .{ "a.b.c.d", "ABC     D  ", 0, true, true },
        .{ ".profile", "PROFILE    ", 0, true, true },
        .{ " x", "X          ", 0, true, true },
        .{ "a+b.c", "A_B     C  ", 0, true, true },
        .{ "Grün.txt", "GR_N    TXT", 0, true, true },
        .{ "世界 😀.txt", "____    TXT", 0, true, true },
        .{ "index.html", "INDEX   HTM", 0, true, true },
        .{ "ninechars", "NINECHAR   ", 0, true, true },
    }) |c| {
        const got = newName(try fromPath(c[0], &w));
        try t.expectEqualStrings(c[1], &got.name11);
        try t.expectEqual(c[2], got.flags);
        try t.expectEqual(c[3], got.long);
        try t.expectEqual(c[4], got.numbered);
    }
    for ([_]struct { *const [11]u8, u32, *const [11]u8 }{
        .{ "LONGNAMETXT", 1, "LONGNA~1TXT" },
        .{ "LONGNAMETXT", 12, "LONGN~12TXT" },
        .{ "LONGNAMETXT", 999_999, "L~999999TXT" },
        .{ "AB      C  ", 7, "AB~7    C  " },
    }) |c| {
        try t.expectEqualStrings(c[2], &numberedName(c[0], c[1]));
        try t.expectEqual(c[1], numberOf(c[0], c[2]).?);
    }
    for ([_]*const [11]u8{ "LONGNAM~TXT", "LONGNA~1TX ", "LONGN~01TXT", "LONGNB~1TXT", "LONGN~1 TXT", "LONGN~1XTXT" }) |other|
        try t.expectEqual(null, numberOf("LONGNAMETXT", other));
}
