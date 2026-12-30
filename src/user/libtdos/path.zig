//! `[d:]path` and CP/M 8.3 FCB parsing (rejects overlong 8.3 names; never truncates).

const std = @import("std");

pub const PathError = error{
    InvalidDrive,
    InvalidFilename,
};

pub const DriveSplit = struct {
    drive: ?u8,
    rest: []const u8,
};

pub const ParsedFcb = struct {
    fcb: [36]u8 = @splat(0),
    has_drive: bool = false,
    has_name: bool = false,
    has_wild: bool = false,
};

/// Splits an optional leading `A:`..`P:` drive prefix.
pub fn splitDrive(spec: []const u8) error{InvalidDrive}!DriveSplit {
    if (spec.len >= 2 and spec[1] == ':') {
        const c = std.ascii.toUpper(spec[0]);
        if (c < 'A' or c > 'P') return error.InvalidDrive;
        return .{ .drive = c - 'A', .rest = spec[2..] };
    }
    if (std.mem.indexOfScalar(u8, spec, ':') != null) {
        return error.InvalidDrive;
    }
    return .{ .drive = null, .rest = spec };
}

fn isValidFcbChar(c: u8) bool {
    if (c <= ' ' or c >= 0x7F) return false;
    return switch (c) {
        '.', ':', ';', ',', '=', '<', '>', '[', ']', '|', '/', '\\', '"' => false,
        else => true,
    };
}

/// Parses `[D:]NAME[.EXT]` into a 36-byte CP/M/TurboDOS FCB.
/// Rejects overlong (>8 name, >3 ext) filenames instead of truncating.
pub fn parseFcb(raw_spec: []const u8) PathError!ParsedFcb {
    const spec = std.mem.trim(u8, raw_spec, " \t\r\n");
    if (spec.len == 0) return error.InvalidFilename;

    var out: ParsedFcb = .{};
    @memset(out.fcb[1..12], ' ');

    const drv_split = try splitDrive(spec);
    if (drv_split.drive) |d| {
        out.fcb[0] = d + 1;
        out.has_drive = true;
        if (drv_split.rest.len == 0) return out;
    }
    const rest = drv_split.rest;

    const dot_idx = std.mem.indexOfScalar(u8, rest, '.');
    const name_part = if (dot_idx) |idx| rest[0..idx] else rest;
    if (name_part.len == 0) return error.InvalidFilename;

    var ni: usize = 0;
    var saw_star = false;
    for (name_part) |raw_c| {
        if (raw_c == '*') {
            while (ni < 8) : (ni += 1) {
                out.fcb[1 + ni] = '?';
            }
            out.has_wild = true;
            saw_star = true;
            continue;
        }
        if (saw_star or ni >= 8 or !isValidFcbChar(raw_c)) {
            return error.InvalidFilename;
        }
        const c = std.ascii.toUpper(raw_c);
        if (c == '?') out.has_wild = true;
        out.fcb[1 + ni] = c;
        ni += 1;
    }
    out.has_name = true;

    if (dot_idx) |idx| {
        const ext_part = rest[idx + 1 ..];
        if (std.mem.indexOfScalar(u8, ext_part, '.') != null) {
            return error.InvalidFilename;
        }
        var ei: usize = 0;
        var ext_star = false;
        for (ext_part) |raw_c| {
            if (raw_c == '*') {
                while (ei < 3) : (ei += 1) {
                    out.fcb[9 + ei] = '?';
                }
                out.has_wild = true;
                ext_star = true;
                continue;
            }
            if (ext_star or ei >= 3 or !isValidFcbChar(raw_c)) {
                return error.InvalidFilename;
            }
            const c = std.ascii.toUpper(raw_c);
            if (c == '?') out.has_wild = true;
            out.fcb[9 + ei] = c;
            ei += 1;
        }
    }

    return out;
}

pub fn formatName83Trimmed(name11: *const [11]u8, out: *[12]u8) []const u8 {
    var clean: [11]u8 = undefined;
    for (0..11) |i| clean[i] = name11[i] & 0x7F;
    const name = std.mem.trimEnd(u8, clean[0..8], " ");
    const ext = std.mem.trimEnd(u8, clean[8..11], " ");
    @memcpy(out[0..name.len], name);
    if (ext.len > 0) {
        out[name.len] = '.';
        @memcpy(out[name.len + 1 .. name.len + 1 + ext.len], ext);
        return out[0 .. name.len + 1 + ext.len];
    }
    return out[0..name.len];
}

pub fn trimNul(buf: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
    return buf[0..end];
}

pub fn translateSlashes(src: []const u8, out: []u8) []const u8 {
    const n = @min(src.len, out.len);
    for (0..n) |i| {
        out[i] = if (src[i] == '\\') '/' else src[i];
    }
    return out[0..n];
}

test "splitDrive extracts A..P and rejects invalid drives" {
    const s1 = try splitDrive("b:\\SUB\\FOO");
    try std.testing.expectEqual(@as(?u8, 1), s1.drive);
    try std.testing.expectEqualStrings("\\SUB\\FOO", s1.rest);

    const s2 = try splitDrive("SUB\\FOO");
    try std.testing.expectEqual(@as(?u8, null), s2.drive);
    try std.testing.expectEqualStrings("SUB\\FOO", s2.rest);

    try std.testing.expectError(error.InvalidDrive, splitDrive("Q:FOO"));
    try std.testing.expectError(error.InvalidDrive, splitDrive("FOO:BAR"));
}

test "parseFcb handles 8.3 names and rejects overlong names without truncation" {
    const p1 = try parseFcb("c:hello.txt");
    try std.testing.expectEqual(@as(u8, 3), p1.fcb[0]);
    try std.testing.expect(p1.has_drive and p1.has_name and !p1.has_wild);
    try std.testing.expectEqualSlices(u8, "HELLO   TXT", p1.fcb[1..12]);

    const p2 = try parseFcb("*.tmp");
    try std.testing.expect(p2.has_wild);
    try std.testing.expectEqualSlices(u8, "????????TMP", p2.fcb[1..12]);

    try std.testing.expectError(error.InvalidFilename, parseFcb("123456789.TXT"));
    try std.testing.expectError(error.InvalidFilename, parseFcb("FOO.ABCD"));
    try std.testing.expectError(error.InvalidFilename, parseFcb(".TXT"));
    try std.testing.expectError(error.InvalidFilename, parseFcb("A\\B.TXT"));
}

test "formatName83Trimmed strips padding and attribute bits" {
    var out: [12]u8 = undefined;
    var raw = "HELLO   TXT".*;
    raw[8] |= 0x80;
    try std.testing.expectEqualStrings("HELLO.TXT", formatName83Trimmed(&raw, &out));
    try std.testing.expectEqualStrings("README", formatName83Trimmed("README     ", &out));
}
