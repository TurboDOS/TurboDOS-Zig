//! The file of users, `USERID.SYS`, as the User's Guide describes it under the
//! LOGON command:
//!
//!     userid,{password},uu{P},{d:},{cmdline}
//!
//! As there, capitals and spaces don't matter, except in the command line, and a
//! user without a password needs none. The first line with a user id counts. A line
//! that is wrong in any way is ignored, so a typing error keeps somebody out and
//! lets nobody in.

const std = @import("std");

pub const MAX_NAME = 8;

pub const User = struct {
    /// In capitals, filled up with spaces.
    name: [MAX_NAME]u8 = @splat(' '),
    number: u5 = 0,
    privileged: bool = false,
    drive: ?u4 = null,
    /// To run after the log-on. Part of the text of the file.
    command: []const u8 = "",
};

pub const Result = union(enum) {
    ok: User,
    unknown_user,
    wrong_password,
};

const Field = struct {
    buf: [MAX_NAME]u8 = @splat(' '),
    len: usize = 0,

    fn text(self: *const Field) []const u8 {
        return self.buf[0..self.len];
    }
};

/// In capitals and without spaces. Null: too long, or it has a character that no
/// keyboard sends.
fn field(raw: []const u8) ?Field {
    var f: Field = .{};
    for (raw) |c| {
        if (c == ' ' or c == '\t') continue;
        if (c < ' ' or c > '~' or f.len == f.buf.len) return null;
        f.buf[f.len] = std.ascii.toUpper(c);
        f.len += 1;
    }
    return f;
}

const Line = struct { user: User, password: Field };

fn parse(line: []const u8) ?Line {
    var rest = line;
    var fields: [4]Field = @splat(.{});
    for (&fields) |*f| {
        const comma = std.mem.indexOfScalar(u8, rest, ',') orelse rest.len;
        f.* = field(rest[0..comma]) orelse return null;
        rest = rest[@min(comma + 1, rest.len)..];
    }
    const name = &fields[0];
    if (name.len == 0 or name.buf[0] == ';') return null;
    var user: User = .{ .name = name.buf, .command = std.mem.trim(u8, rest, " \t") };
    for (user.command) |c| if (c < ' ' or c > '~') return null;

    var number = fields[2].text();
    if (std.mem.endsWith(u8, number, "P")) {
        user.privileged = true;
        number = number[0 .. number.len - 1];
    }
    if (number.len < 1 or number.len > 2) return null;
    for (number) |c| if (!std.ascii.isDigit(c)) return null;
    user.number = std.fmt.parseInt(u5, number, 10) catch return null;
    if (user.number == 31) return null; // nobody is logged on there

    const drive = fields[3].text();
    if (drive.len != 0) {
        if (drive[0] < 'A' or drive[0] > 'P' or drive.len > 2 or (drive.len == 2 and drive[1] != ':')) return null;
        user.drive = @intCast(drive[0] - 'A');
    }
    return .{ .user = user, .password = fields[1] };
}

/// Looks for `name` in the text of the file. `password` null: only if there is
/// such a user who needs none.
pub fn check(text: []const u8, name: []const u8, password: ?[]const u8) Result {
    var result: Result = .unknown_user;
    const wanted = field(name) orelse return result;
    // To the end, so that the time does not tell who is there.
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = parse(std.mem.trimEnd(u8, raw, "\r")) orelse continue;
        if (result != .unknown_user or !std.mem.eql(u8, &line.user.name, &wanted.buf)) continue;
        const typed: ?Field = if (password) |p| field(p) else null;
        const right = line.password.len == 0 or
            (typed != null and std.mem.eql(u8, &typed.?.buf, &line.password.buf));
        result = if (right) .{ .ok = line.user } else .wrong_password;
    }
    return result;
}

/// The user `name`, without asking for the password. For a program that knows in
/// another way who it is, and one that lets nobody in without a password.
pub fn find(text: []const u8, name: []const u8) ?struct { user: User, has_password: bool } {
    const wanted = field(name) orelse return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = parse(std.mem.trimEnd(u8, raw, "\r")) orelse continue;
        if (std.mem.eql(u8, &line.user.name, &wanted.buf)) return .{ .user = line.user, .has_password = line.password.len != 0 };
    }
    return null;
}

test "check finds users as LOGON does" {
    const t = std.testing;
    const text = "; users\r\nBarbara,Shazam,5,b:,DO MENU, now\r\nJOE,,0P\r\nbarbara,,0P\r\n" ++
        "bad1,x,31\r\nbad2,x,32\r\nbad3,x,\r\nbad4,x,5PP\r\nbad5,x,5,Q:\r\nbad6,x,5,AB\r\n" ++
        "toolongname,x,5\r\nbad7,toolongpass,5\r\n ann , p w , 07 P , c \r\nbad8,x,+5\r\nbad9,,1,,\x07\r\nlast,z,3";
    const barbara = check(text, "barBARA", "shazam").ok;
    try t.expectEqualStrings("BARBARA ", &barbara.name);
    try t.expectEqual(@as(u5, 5), barbara.number);
    try t.expect(!barbara.privileged);
    try t.expectEqual(@as(?u4, 1), barbara.drive);
    try t.expectEqualStrings("DO MENU, now", barbara.command);

    try t.expect(check(text, "barbara", "") == .wrong_password);
    try t.expect(check(text, "barbara", null) == .wrong_password);
    try t.expect(check(text, "barbara", "shazamshazam") == .wrong_password);
    try t.expect(check(text, "joe", null).ok.privileged);
    try t.expect(check(text, "joe", "anything") == .ok);
    const found = find(text, "joe").?;
    try t.expect(found.user.privileged and !found.has_password);
    try t.expect(find(text, "barbara").?.has_password);
    try t.expect(find(text, "nobody") == null and find(text, "bad1") == null and find(text, "") == null);
    const ann = check(text, "ann", "pw").ok;
    try t.expect(ann.privileged and ann.number == 7 and ann.drive == 2);
    try t.expectEqual(@as(u5, 3), check(text, "last", "z").ok.number);
    for ([_][]const u8{ "", "nobody", ";", "toolongname", "toolongn" }) |n| {
        try t.expect(check(text, n, "x") == .unknown_user);
    }
    for ("123456789") |d| {
        try t.expect(check(text, &.{ 'b', 'a', 'd', d }, "x") == .unknown_user);
    }
}
