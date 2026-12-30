//! Base Page `0x1080` command tail reader, tokenizer, and `;option` parser.

const std = @import("std");
const sys = @import("sys.zig");

pub const SplitOpt = struct {
    main: []const u8,
    opt: ?[]const u8,
};

pub fn readTailFromBuf(raw: *const [128]u8) []const u8 {
    const raw_len: usize = raw[0];
    const bounded: usize = @min(raw_len, 127);
    const slice = raw[1 .. 1 + bounded];
    const nul = std.mem.indexOfScalar(u8, slice, 0) orelse slice.len;
    return std.mem.trim(u8, slice[0..nul], " \t\r\n");
}

pub fn tailSlice() []const u8 {
    const raw: *const volatile [128]u8 = @ptrFromInt(sys.BASE_PAGE_TAIL_LEN);
    var copy: [128]u8 = undefined;
    for (0..128) |i| {
        copy[i] = raw[i];
    }
    const raw_len: usize = copy[0];
    const bounded: usize = @min(raw_len, 127);
    const slice = copy[1 .. 1 + bounded];
    const nul = std.mem.indexOfScalar(u8, slice, 0) orelse slice.len;
    return std.mem.trim(u8, slice[0..nul], " \t\r\n");
}

/// Copies the Base Page tail into caller storage and returns the trimmed slice.
pub fn readTail(buf: *[127]u8) []const u8 {
    const len_ptr: *const volatile u8 = @ptrFromInt(sys.BASE_PAGE_TAIL_LEN);
    const ptr: [*]const volatile u8 = @ptrFromInt(sys.BASE_PAGE_TAIL_PTR);
    const raw_len: usize = @min(@as(usize, len_ptr.*), 127);
    var actual: usize = 0;
    for (0..raw_len) |i| {
        const ch = ptr[i];
        if (ch == 0) break;
        buf[i] = ch;
        actual += 1;
    }
    return std.mem.trim(u8, buf[0..actual], " \t\r\n");
}

pub fn nextToken(rest: *[]const u8) ?[]const u8 {
    const trimmed = std.mem.trimStart(u8, rest.*, " \t");
    if (trimmed.len == 0) {
        rest.* = "";
        return null;
    }
    var i: usize = 0;
    while (i < trimmed.len and trimmed[i] != ' ' and trimmed[i] != '\t') : (i += 1) {}
    rest.* = std.mem.trimStart(u8, trimmed[i..], " \t");
    return trimmed[0..i];
}

/// Splits an inline `;OPT` suffix (e.g. `"*.TMP;N"` -> `main="*.TMP", opt="N"`).
pub fn splitOption(tok: []const u8) SplitOpt {
    if (std.mem.indexOfScalar(u8, tok, ';')) |semi| {
        return .{ .main = tok[0..semi], .opt = tok[semi + 1 ..] };
    }
    return .{ .main = tok, .opt = null };
}

test "readTailFromBuf, nextToken, and splitOption" {
    var raw: [128]u8 = @splat(0);
    const text = " *.TMP;N  FOO ";
    raw[0] = @intCast(text.len);
    @memcpy(raw[1 .. 1 + text.len], text);

    var rest = readTailFromBuf(&raw);
    try std.testing.expectEqualStrings("*.TMP;N  FOO", rest);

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
