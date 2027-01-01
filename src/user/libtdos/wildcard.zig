//! Wildcards for long names. Those of 8.3 names are in an FCB (`path.zig`).
//!
//! As in Windows: `*` stands for any characters, also none and also periods, and `?` for one.
//! Capitals don't matter. `*.*` means all files, and `*.` those without a period.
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
    if (pattern.len > 1 and isPattern(pattern) and pattern[pattern.len - 1] == '.') {
        return std.mem.indexOfScalar(u8, name, '.') == null and matches(pattern[0 .. pattern.len - 1], name);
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
    }, 0..) |case, i| if (matches(case[0], case[1]) != (i != 5)) return t.expectEqualStrings(case[0], case[1]);
    for ([_][2][]const u8{
        .{ "*.htm", "index.html" }, .{ "?", "" },           .{ "?", "ab" },    .{ "*.", "a.b" }, .{ "a*b", "abc" },
        .{ "a.*", "a" },            .{ "b??d", "b😀d" },    .{ "", "a" },      .{ "\xff", "\xfe" },
        .{ "*a*a*a*a*b", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" },
    }) |case| if (matches(case[0], case[1])) return t.expectEqualStrings(case[0], case[1]);
}
