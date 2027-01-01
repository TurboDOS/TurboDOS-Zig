//! Base Page `0x1080` command tail reader, tokenizer, and `;option` parser.

const std = @import("std");
const sys = @import("sys.zig");

pub const SplitOpt = struct {
    main: []const u8,
    opt: ?[]const u8,
};

/// Room for the longest command line.
pub const TailBuffer = [1023]u8;

/// Copies what follows the command on its line, and returns it without blanks around it.
/// The kernel has the whole line behind the base page, and CP/M's 127 characters in it.
pub fn readTail(buf: *TailBuffer) []const u8 {
    const long: [*]const volatile u8 = @ptrFromInt(sys.BASE_PAGE_LONG_TAIL);
    const short: [*]const volatile u8 = @ptrFromInt(sys.BASE_PAGE_TAIL_LEN);
    return copyTail(long, short, buf);
}

fn copyTail(long: [*]const volatile u8, short: [*]const volatile u8, buf: *TailBuffer) []const u8 {
    const long_len = long[0] | @as(usize, long[1]) << 8;
    // 0 also in a kernel from before there was this field.
    const len, const text = if (long_len != 0) .{ @min(long_len, buf.len), long + 2 } else .{ @min(short[0], 127), short + 1 };
    for (buf[0..len], text) |*to, ch| to.* = ch;
    return std.mem.trim(u8, std.mem.sliceTo(buf[0..len], 0), " \t\r\n");
}

/// Where the first of `stops` is that isn't between quotes, or the end.
fn endOf(text: []const u8, stops: []const u8) usize {
    var quoted = false;
    for (text, 0..) |ch, i| {
        if (ch == '"') quoted = !quoted else if (!quoted and std.mem.indexOfScalar(u8, stops, ch) != null) return i;
    }
    return text.len;
}

/// The next argument, with its quotes: between them a blank doesn't end it. `splitOption`
/// and then `unquote` come after this.
pub fn nextToken(rest: *[]const u8) ?[]const u8 {
    const trimmed = std.mem.trimStart(u8, rest.*, " \t");
    if (trimmed.len == 0) {
        rest.* = "";
        return null;
    }
    const i = endOf(trimmed, " \t");
    rest.* = std.mem.trimStart(u8, trimmed[i..], " \t");
    return trimmed[0..i];
}

/// Splits an inline `;OPT` suffix (e.g. `"*.TMP;N"` -> `main="*.TMP", opt="N"`).
pub fn splitOption(tok: []const u8) SplitOpt {
    const semi = endOf(tok, ";");
    return .{ .main = tok[0..semi], .opt = if (semi < tok.len) tok[semi + 1 ..] else null };
}

pub const QuoteError = error{
    /// A quote without its partner.
    UnclosedQuote,
    /// More than fits in the buffer.
    NameTooLong,
};

/// An argument without its quotes, which can also be around a part of it: `B:"My file"`.
/// Only such a one is put together in `buf`.
pub fn unquote(tok: []const u8, buf: []u8) QuoteError![]const u8 {
    const quotes = std.mem.countScalar(u8, tok, '"');
    if (quotes == 0) return tok;
    if (quotes % 2 != 0) return error.UnclosedQuote;
    if (quotes == 2 and tok[0] == '"' and tok[tok.len - 1] == '"') return tok[1 .. tok.len - 1];
    if (tok.len - quotes > buf.len) return error.NameTooLong;
    var n: usize = 0;
    for (tok) |ch| if (ch != '"') {
        buf[n] = ch;
        n += 1;
    };
    return buf[0..n];
}

test "readTail: a long line, a short one, and a kernel without long lines" {
    const t = std.testing;
    var buf: TailBuffer = undefined;
    var long: [1025]u8 = @splat('x');
    std.mem.writeInt(u16, long[0..2], 1023, .little);
    var short: [128]u8 = @splat('y');
    short[0] = 126;
    try t.expectEqualStrings(long[2..], copyTail(&long, &short, &buf));
    long[0..7].* = "\x05\x00 a b ".*;
    try t.expectEqualStrings("a b", copyTail(&long, &short, &buf));
    long[0] = 0;
    try t.expectEqualStrings(short[1..127], copyTail(&long, &short, &buf));
}

test "quotes" {
    const t = std.testing;
    var buf: [20]u8 = undefined;
    var rest: []const u8 = "\"My Letters; old.txt\";N B:\"a b\"/c\td \"\" \"no end;N x";
    const first = splitOption(nextToken(&rest).?);
    try t.expectEqualStrings("My Letters; old.txt", try unquote(first.main, &.{}));
    try t.expectEqualStrings("N", first.opt.?);
    const second = nextToken(&rest).?;
    try t.expectEqualStrings("B:a b/c", try unquote(second, &buf));
    try t.expectError(error.NameTooLong, unquote(second, buf[0..6]));
    try t.expectEqualStrings("d", try unquote(nextToken(&rest).?, &.{}));
    try t.expectEqualStrings("", try unquote(nextToken(&rest).?, &.{}));
    const last = splitOption(nextToken(&rest).?);
    try t.expect(last.opt == null and nextToken(&rest) == null);
    try t.expectError(error.UnclosedQuote, unquote(last.main, &buf));
}

test "nextToken, and splitOption" {
    var rest: []const u8 = "*.TMP;N  FOO";
    const t1 = nextToken(&rest).?;
    const s1 = splitOption(t1);
    try std.testing.expectEqualStrings("*.TMP", s1.main);
    try std.testing.expectEqualStrings("N", s1.opt.?);

    const t2 = nextToken(&rest).?;
    const s2 = splitOption(t2);
    try std.testing.expectEqualStrings("FOO", s2.main);
    try std.testing.expect(s2.opt == null);
    try std.testing.expect(nextToken(&rest) == null);
}
