//! `[d:]path` and CP/M 8.3 FCB parsing (rejects overlong 8.3 names; never truncates).

const std = @import("std");

pub const PathError = error{
    InvalidDrive,
    InvalidFilename,
    InvalidPath,
};

pub const UserPathError = error{
    InvalidUser,
} || PathError;

pub const DriveSplit = struct {
    drive: ?u8,
    rest: []const u8,
};

pub const SplitDirLeaf = struct {
    drive: ?u8,
    dir_path: []const u8,
    leaf: []const u8,
};

pub const SplitUserDriveDirLeaf = struct {
    drive: ?u8,
    user: ?u8,
    dir_path: []const u8,
    leaf: []const u8,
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

/// Splits `[d:][dir/]leaf` using `/` as the sole path separator (rejecting `\`).
pub fn splitDirAndLeaf(raw_spec: []const u8) PathError!SplitDirLeaf {
    const spec = std.mem.trim(u8, raw_spec, " \t\r\n");
    if (spec.len == 0) return error.InvalidFilename;
    const ds = try splitDrive(spec);
    if (std.mem.indexOfScalar(u8, ds.rest, '\\') != null) {
        return error.InvalidPath;
    }
    if (std.mem.lastIndexOfScalar(u8, ds.rest, '/')) |slash| {
        const dir_path = if (slash == 0) "/" else ds.rest[0..slash];
        return .{
            .drive = ds.drive,
            .dir_path = dir_path,
            .leaf = ds.rest[slash + 1 ..],
        };
    }
    return .{
        .drive = ds.drive,
        .dir_path = "",
        .leaf = ds.rest,
    };
}

fn parseDecimalUser(s: []const u8) UserPathError!u8 {
    if (s.len == 0) return error.InvalidDrive;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return error.InvalidDrive;
    }
    const val = std.fmt.parseInt(u8, s, 10) catch return error.InvalidUser;
    if (val > 31) return error.InvalidUser;
    return val;
}

fn parseUserDrivePrefix(body: []const u8) UserPathError!struct { drive: ?u8, user: ?u8 } {
    if (body.len == 0) return error.InvalidDrive;

    if (body.len == 1 and std.ascii.isAlphabetic(body[0])) {
        const c = std.ascii.toUpper(body[0]);
        if (c < 'A' or c > 'P') return error.InvalidDrive;
        return .{ .drive = c - 'A', .user = null };
    }

    var all_digits = true;
    for (body) |c| {
        if (!std.ascii.isDigit(c)) {
            all_digits = false;
            break;
        }
    }
    if (all_digits) {
        return .{ .drive = null, .user = try parseDecimalUser(body) };
    }

    if (body.len >= 2 and std.ascii.isAlphabetic(body[0])) {
        const c = std.ascii.toUpper(body[0]);
        if (c < 'A' or c > 'P') return error.InvalidDrive;
        const u = try parseDecimalUser(body[1..]);
        return .{ .drive = c - 'A', .user = u };
    }

    if (body.len >= 2 and std.ascii.isAlphabetic(body[body.len - 1])) {
        const c = std.ascii.toUpper(body[body.len - 1]);
        if (c < 'A' or c > 'P') return error.InvalidDrive;
        const u = try parseDecimalUser(body[0 .. body.len - 1]);
        return .{ .drive = c - 'A', .user = u };
    }

    return error.InvalidDrive;
}

/// Splits `[user][drive:][dir/]leaf` or `[drive][user:][dir/]leaf` using `/` as sole path separator.
pub fn splitUserDriveDirAndLeaf(raw_spec: []const u8) UserPathError!SplitUserDriveDirLeaf {
    const spec = std.mem.trim(u8, raw_spec, " \t\r\n");
    if (spec.len == 0) return error.InvalidFilename;
    if (std.mem.indexOfScalar(u8, spec, '\\') != null) return error.InvalidPath;

    var drive: ?u8 = null;
    var user: ?u8 = null;
    var rest = spec;

    const first_slash = std.mem.indexOfScalar(u8, spec, '/');
    if (std.mem.indexOfScalar(u8, spec, ':')) |colon| {
        if (first_slash == null or colon < first_slash.?) {
            const p = try parseUserDrivePrefix(spec[0..colon]);
            drive = p.drive;
            user = p.user;
            rest = spec[colon + 1 ..];
            if (std.mem.indexOfScalar(u8, rest, ':') != null) {
                return error.InvalidDrive;
            }
        }
    }

    if (std.mem.lastIndexOfScalar(u8, rest, '/')) |slash| {
        const dir_path = if (slash == 0) "/" else rest[0..slash];
        return .{
            .drive = drive,
            .user = user,
            .dir_path = dir_path,
            .leaf = rest[slash + 1 ..],
        };
    }

    return .{
        .drive = drive,
        .user = user,
        .dir_path = "",
        .leaf = rest,
    };
}

pub const SplitUser = struct {
    /// Null: the current user area.
    user: ?u8,
    /// For the calls of `files.zig`.
    path: []const u8,
};

/// Takes the user area from the start of `1C:/X.TXT` or `1:X.TXT`.
pub fn splitUser(spec: []const u8) error{InvalidUser}!SplitUser {
    const digits = std.mem.indexOfNone(u8, spec, "0123456789") orelse spec.len;
    const rest = spec[digits..];
    const no_drive = rest.len > 0 and rest[0] == ':';
    const with_drive = rest.len > 1 and rest[1] == ':' and std.ascii.isAlphabetic(rest[0]);
    if (digits == 0 or !no_drive and !with_drive) return .{ .user = null, .path = spec };
    const user = std.fmt.parseInt(u8, spec[0..digits], 10) catch return error.InvalidUser;
    if (user > 31) return error.InvalidUser;
    return .{ .user = user, .path = rest[@intFromBool(no_drive)..] };
}

test "splitUser" {
    const t = std.testing;
    for ([_]struct { []const u8, ?u8, []const u8 }{
        .{ "1C:/X.TXT", 1, "C:/X.TXT" },
        .{ "31c:", 31, "c:" },
        .{ "0:X", 0, "X" },
        .{ "C:/1C:", null, "C:/1C:" },
        .{ "12 and more", null, "12 and more" },
        .{ "1984", null, "1984" },
        .{ "1ab:", null, "1ab:" },
        .{ "", null, "" },
    }) |case| {
        const got = try splitUser(case[0]);
        try t.expectEqual(case[1], got.user);
        try t.expectEqualStrings(case[2], got.path);
    }
    try t.expectError(error.InvalidUser, splitUser("32C:X"));
    try t.expectError(error.InvalidUser, splitUser("999:X"));
}

/// Joins an optional directory path and leaf with `/` without doubling slashes.
pub fn joinDirLeaf(dir_path: []const u8, leaf: []const u8, out: *[128]u8) ?[]const u8 {
    if (dir_path.len == 0) {
        if (leaf.len > out.len) return null;
        @memcpy(out[0..leaf.len], leaf);
        return out[0..leaf.len];
    }
    if (std.mem.eql(u8, dir_path, "/")) {
        if (1 + leaf.len > out.len) return null;
        out[0] = '/';
        @memcpy(out[1 .. 1 + leaf.len], leaf);
        return out[0 .. 1 + leaf.len];
    }
    if (dir_path.len + 1 + leaf.len > out.len) return null;
    @memcpy(out[0..dir_path.len], dir_path);
    out[dir_path.len] = '/';
    @memcpy(out[dir_path.len + 1 .. dir_path.len + 1 + leaf.len], leaf);
    return out[0 .. dir_path.len + 1 + leaf.len];
}
pub fn translateSlashes(src: []const u8, out: []u8) []const u8 {
    const n = @min(src.len, out.len);
    for (0..n) |i| {
        out[i] = if (src[i] == '\\') '/' else src[i];
    }
    return out[0..n];
}

pub fn matchName11(name11: *const [11]u8, pat11: *const [11]u8) bool {
    for (0..11) |i| {
        if (pat11[i] == '?') continue;
        const c = std.ascii.toUpper(name11[i] & 0x7F);
        if (c != std.ascii.toUpper(pat11[i])) return false;
    }
    return true;
}

/// Expands `?` wildcards in `pat11` from the corresponding characters of `src11`.
pub fn expandWildTarget(src11: *const [11]u8, pat11: *const [11]u8) [11]u8 {
    var out: [11]u8 = undefined;
    for (0..11) |i| {
        out[i] = if (pat11[i] == '?')
            std.ascii.toUpper(src11[i] & 0x7F)
        else
            std.ascii.toUpper(pat11[i]);
    }
    return out;
}

pub fn formatName12Padded(name11: *const [11]u8, is_ro: bool, out: *[12]u8) void {
    for (0..8) |i| out[i] = name11[i] & 0x7F;
    out[8] = if (is_ro) ':' else '.';
    for (0..3) |i| out[9 + i] = name11[8 + i] & 0x7F;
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

test "splitDirAndLeaf splits / paths and rejects backslashes" {
    const p1 = try splitDirAndLeaf("A:/SUB/FOO.TXT");
    try std.testing.expectEqual(@as(?u8, 0), p1.drive);
    try std.testing.expectEqualStrings("/SUB", p1.dir_path);
    try std.testing.expectEqualStrings("FOO.TXT", p1.leaf);

    const p2 = try splitDirAndLeaf("/FOO.TXT");
    try std.testing.expectEqual(@as(?u8, null), p2.drive);
    try std.testing.expectEqualStrings("/", p2.dir_path);
    try std.testing.expectEqualStrings("FOO.TXT", p2.leaf);

    const p3 = try splitDirAndLeaf("SUB/CHILD/*.TMP");
    try std.testing.expectEqual(@as(?u8, null), p3.drive);
    try std.testing.expectEqualStrings("SUB/CHILD", p3.dir_path);
    try std.testing.expectEqualStrings("*.TMP", p3.leaf);

    const p4 = try splitDirAndLeaf("B:/");
    try std.testing.expectEqual(@as(?u8, 1), p4.drive);
    try std.testing.expectEqualStrings("/", p4.dir_path);
    try std.testing.expectEqualStrings("", p4.leaf);

    const p5 = try splitDirAndLeaf("FOO.TXT");
    try std.testing.expectEqual(@as(?u8, null), p5.drive);
    try std.testing.expectEqualStrings("", p5.dir_path);
    try std.testing.expectEqualStrings("FOO.TXT", p5.leaf);

    try std.testing.expectError(error.InvalidPath, splitDirAndLeaf("A:\\SUB\\FOO.TXT"));
    try std.testing.expectError(error.InvalidPath, splitDirAndLeaf("SUB\\FOO"));
}

test "matchName11, expandWildTarget, joinDirLeaf, and translateSlashes" {
    try std.testing.expect(matchName11("HELLO   TXT", "HELLO   TXT"));
    try std.testing.expect(matchName11("TEST1   TMP", "????????TMP"));
    try std.testing.expect(!matchName11("TEST1   BAK", "????????TMP"));

    const expanded = expandWildTarget("TEST1   TMP", "????????BAK");
    try std.testing.expectEqualSlices(u8, "TEST1   BAK", &expanded);

    const expanded2 = expandWildTarget("AB12    TXT", "CD??????   ");
    try std.testing.expectEqualSlices(u8, "CD12       ", &expanded2);

    var jbuf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("FOO.TXT", joinDirLeaf("", "FOO.TXT", &jbuf).?);
    try std.testing.expectEqualStrings("/FOO.TXT", joinDirLeaf("/", "FOO.TXT", &jbuf).?);
    try std.testing.expectEqualStrings("SUB/FOO.TXT", joinDirLeaf("SUB", "FOO.TXT", &jbuf).?);

    var sbuf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("/SUB/DEEP", translateSlashes("\\SUB\\DEEP", &sbuf));
}

test "splitUserDriveDirAndLeaf parses [user][drive:] and [drive][user:] prefixes" {
    const ud1 = try splitUserDriveDirAndLeaf("0A:ONE.TXT");
    try std.testing.expectEqual(@as(?u8, 0), ud1.drive);
    try std.testing.expectEqual(@as(?u8, 0), ud1.user);
    try std.testing.expectEqualStrings("", ud1.dir_path);
    try std.testing.expectEqualStrings("ONE.TXT", ud1.leaf);

    const ud2 = try splitUserDriveDirAndLeaf("7B:");
    try std.testing.expectEqual(@as(?u8, 1), ud2.drive);
    try std.testing.expectEqual(@as(?u8, 7), ud2.user);
    try std.testing.expectEqualStrings("", ud2.leaf);

    const ud3 = try splitUserDriveDirAndLeaf("B7:/SUB/*.DAT");
    try std.testing.expectEqual(@as(?u8, 1), ud3.drive);
    try std.testing.expectEqual(@as(?u8, 7), ud3.user);
    try std.testing.expectEqualStrings("/SUB", ud3.dir_path);
    try std.testing.expectEqualStrings("*.DAT", ud3.leaf);

    const ud4 = try splitUserDriveDirAndLeaf("3:");
    try std.testing.expectEqual(@as(?u8, null), ud4.drive);
    try std.testing.expectEqual(@as(?u8, 3), ud4.user);
    try std.testing.expectEqualStrings("", ud4.leaf);

    try std.testing.expectError(error.InvalidUser, splitUserDriveDirAndLeaf("32B:FOO"));
    try std.testing.expectError(error.InvalidUser, splitUserDriveDirAndLeaf("A32:"));
    try std.testing.expectError(error.InvalidDrive, splitUserDriveDirAndLeaf("0Q:FOO"));
    try std.testing.expectError(error.InvalidDrive, splitUserDriveDirAndLeaf(":FOO"));
    try std.testing.expectError(error.InvalidDrive, splitUserDriveDirAndLeaf("A:B:FOO"));
    try std.testing.expectError(error.InvalidPath, splitUserDriveDirAndLeaf("0A:\\SUB\\FOO"));
}
