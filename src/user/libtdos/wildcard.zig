//! Wildcards for long names. Those of 8.3 names are in an FCB (`path.zig`).
//!
//! As in Windows: `*` stands for any characters, also none and also periods, and `?` for one.
//! Capitals don't matter. `*.*` means all files, and `*.` those without a period.
//! A name without a period also fits `S*.*` and `S*.???`.
//! Only the long name counts: `*.HTM` doesn't match `index.html`, whose short name is
//! `INDEX~1.HTM`.

const std = @import("std");
const upcase = std.os.windows.nls.upcaseW;

pub fn isPattern(name: []const u8) bool {
    return std.mem.indexOfAny(u8, name, "*?") != null;
}

/// Both are UTF-8, as `files.Entry` has the name.
pub fn matches(pattern: []const u8, name: []const u8) bool {
    if (std.mem.eql(u8, pattern, "*.*")) return true;
    if (std.mem.lastIndexOfScalar(u8, pattern, '.')) |dot| {
        const only_wild = std.mem.trimStart(u8, pattern[dot + 1 ..], "*?").len == 0;
        if (dot > 0 and only_wild and isPattern(pattern) and std.mem.indexOfScalar(u8, name, '.') == null) {
            return matches(pattern[0..dot], name);
        }
        if (dot > 0 and dot + 1 == pattern.len and isPattern(pattern)) return false;
    }
    // Behind the last `*`, and how far that one reaches at the moment.
    var star: ?struct { pattern: usize, name: usize } = null;
    var p: usize = 0;
    var n: usize = 0;
    while (n < name.len) {
        const c = next(name, n);
        if (p < pattern.len) {
            if (pattern[p] == '*') {
                p += 1;
                star = .{ .pattern = p, .name = n };
                continue;
            }
            const w = next(pattern, p);
            if (w.char == '?' or capital(w.char) == capital(c.char)) {
                p += w.len;
                n += c.len;
                continue;
            }
        }
        const s = if (star) |*s| s else return false;
        s.name += next(name, s.name).len;
        p = s.pattern;
        n = s.name;
    }
    return std.mem.trimStart(u8, pattern[p..], "*").len == 0;
}

/// The new name for `name`, as Windows makes it for `RENAME *.TXT *.BAK`; null if it doesn't fit.
/// In `pattern` a `?` takes one character of the old name, but no period. A `*` takes as much
/// as it can: up to the last one of the character behind it, or all the rest. Any other
/// character takes the place of one, and a period goes on behind the next period.
/// Periods and blanks at the end are left out.
pub fn expand(name: []const u8, pattern: []const u8, buf: []u8) ?[]const u8 {
    var out: std.ArrayList(u8) = .initBuffer(buf);
    var n: usize = 0;
    var p: usize = 0;
    while (p < pattern.len) {
        const c = next(pattern, p);
        const text = pattern[p..][0..c.len];
        p += c.len;
        switch (c.char) {
            '*' => {
                p = pattern.len - std.mem.trimStart(u8, pattern[p..], "*").len;
                var end = name.len;
                if (p < pattern.len and pattern[p] != '?') {
                    const stop = pattern[p..][0..next(pattern, p).len];
                    if (std.mem.lastIndexOf(u8, name[n..], stop)) |at| end = n + at;
                }
                out.appendSliceBounded(name[n..end]) catch return null;
                n = end;
            },
            '?' => if (n < name.len and name[n] != '.') {
                const len = next(name, n).len;
                out.appendSliceBounded(name[n..][0..len]) catch return null;
                n += len;
            },
            else => {
                out.appendSliceBounded(text) catch return null;
                if (c.char == '.') {
                    n = if (std.mem.indexOfScalarPos(u8, name, n, '.')) |dot| dot + 1 else name.len;
                } else if (n < name.len and name[n] != '.') n += next(name, n).len;
            },
        }
    }
    return std.mem.trimEnd(u8, out.items, ". ");
}

/// A byte that isn't UTF-8 counts as a character above all others.
fn next(text: []const u8, at: usize) struct { char: u32, len: usize } {
    const len = std.unicode.utf8ByteSequenceLength(text[at]) catch 1;
    const end = @min(at + len, text.len);
    if (std.unicode.wtf8Decode(text[at..end])) |c| return .{ .char = c, .len = len } else |_| {}
    return .{ .char = 0x110000 + @as(u32, text[at]), .len = 1 };
}

fn capital(c: u32) u32 {
    return if (c < 0x10000) upcase(@intCast(c)) else c;
}

test "wildcards in long names" {
    const t = std.testing;
    for ([_][2][]const u8{
        .{ "*", "anything" },           .{ "*.*", "no period" },       .{ "*.txt", "My Letters.TXT" },
        .{ "*.html", "a.b.html" },      .{ "my*to*.txt", "My letter to the to.do.txt" },
        .{ "?rüße*", "GRÜSSE GRÜßE" },  .{ "b?d", "bäd" },             .{ "b?d", "b😀d" },
        .{ "ПРИ*", "Привет.txt" },      .{ "*.", "Makefile" },         .{ "a**", "a" },
        .{ "plain.txt", "Plain.TXT" },  .{ "*a*a*a*a*b", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaab" }, .{ "", "" },
        .{ "S*.*", "SUB" },             .{ "a.*", "a" },              .{ "s??.???", "SUB" },
    }, 0..) |case, i| if (matches(case[0], case[1]) != (i != 5)) return t.expectEqualStrings(case[0], case[1]);
    for ([_][2][]const u8{
        .{ "*.htm", "index.html" }, .{ "?", "" },           .{ "?", "ab" },    .{ "*.", "a.b" }, .{ "a*b", "abc" },
        .{ "a.b", "a" },            .{ "b??d", "b😀d" },    .{ "", "a" },      .{ "\xff", "\xfe" },
        .{ "*a*a*a*a*b", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }, .{ "s?.*", "SUB" }, .{ "*.?", "a.html" },
    }) |case| if (matches(case[0], case[1])) return t.expectEqualStrings(case[0], case[1]);
}

test "new names from a pattern" {
    const t = std.testing;
    var buf: [40]u8 = undefined;
    for ([_][3][]const u8{
        .{ "My letter.txt", "*.bak", "My letter.bak" }, .{ "a.b.txt", "*.bak", "a.b.bak" },   .{ "Makefile", "*.*", "Makefile" },
        .{ "Makefile", "*.old", "Makefile.old" },       .{ "a.b.txt", "*", "a.b.txt" },       .{ "MAXIMUMS.COM", "OPT*.*", "OPTIMUMS.COM" },
        .{ "TEST1.TMP", "CD??????.???", "CDST1.TMP" },  .{ "Grüße.txt", "??ö*", "Größe.txt" }, .{ "a.txt", "new name", "new name" },
        .{ "a.txt", "b*.html", "b.html" },              .{ "one.two", "?-**.x", "o-e.x" },    .{ "index.html", "*l.bak", "index.html.bak" },
    }) |case| try t.expectEqualStrings(case[2], expand(case[0], case[1], &buf).?);
    try t.expect(expand("a long name.txt", "*", buf[0..5]) == null);
}
