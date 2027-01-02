//! What `LS`, `CP`, `RM`, `MORE`, `CAT`, `GREP` and `SORT` share: options with `-`, names, and messages.

const std = @import("std");
const tdos = @import("libtdos");
const Folder = tdos.Folder;
const io = tdos.io;

/// A directory in a directory and so on: the stack has room for these.
pub const MAX_DEPTH = 40;

pub const Line = struct {
    /// Bit 0 is `-a`.
    options: u32 = 0,
    names: []const []const u8 = &.{},

    pub fn has(self: Line, letter: u8) bool {
        return self.options >> @intCast(letter - 'a') & 1 != 0;
    }
};

/// Takes the command line apart. Null: there was something wrong, and the user has been told.
/// Options can also come behind the names, and `--` ends them. Of `-i` and `-f` the last one counts.
pub fn parse(gpa: std.mem.Allocator, command: []const u8, usage: []const u8, allowed: []const u8, tail: []const u8) ?Line {
    return parseLine(gpa, allowed, tail) catch |err| {
        io.screenFmt("{s}: {s}\r\n", .{ command, switch (err) {
            error.Redirection => "this system has no > < and |",
            error.Semicolon => "options start with - and not with ;",
            error.Option => usage,
            error.UnclosedQuote => "a quote is missing",
            error.NameTooLong, error.EmptyName => "Invalid filename",
            error.OutOfMemory => "Insufficient memory",
        } });
        return null;
    };
}

const ParseError = error{ Redirection, Semicolon, Option, EmptyName, OutOfMemory } || tdos.args.QuoteError;

fn parseLine(gpa: std.mem.Allocator, allowed: []const u8, tail: []const u8) ParseError!Line {
    var quoted = false;
    for (tail) |ch| switch (ch) {
        '"' => quoted = !quoted,
        '>', '<', '|' => if (!quoted) return error.Redirection,
        ';' => if (!quoted) return error.Semicolon,
        else => {},
    };
    if (quoted) return error.UnclosedQuote;

    var line: Line = .{};
    var names: std.ArrayList([]const u8) = .empty;
    var rest = tail;
    var options = true;
    while (tdos.args.nextToken(&rest)) |token| {
        if (options and token.len > 1 and token[0] == '-') {
            if (std.mem.eql(u8, token, "--")) {
                options = false;
                continue;
            }
            for (token[1..]) |ch| {
                const letter = std.ascii.toLower(ch);
                if (std.mem.indexOfScalar(u8, allowed, letter) == null) return error.Option;
                line.options |= bit(letter);
                if (letter == 'i') line.options &= ~bit('f');
                if (letter == 'f') line.options &= ~bit('i');
            }
            continue;
        }
        const buf = try gpa.alloc(u8, token.len);
        const name = try tdos.args.unquote(token, buf);
        if (name.len == 0) return error.EmptyName;
        try names.append(gpa, name);
    }
    line.names = names.items;
    return line;
}

fn bit(letter: u8) u32 {
    return @as(u32, 1) << @intCast(letter - 'a');
}

/// As `Folder.open`, for names as in Unix: `Letters/` is the directory `Letters`, and `.` the current one.
pub fn open(folder: *Folder, typed: []const u8, use: Folder.Use) Folder.OpenError!void {
    var spec = typed;
    while (spec.len > 1 and spec[spec.len - 1] == '/' and spec[spec.len - 2] != '/' and spec[spec.len - 2] != ':') spec.len -= 1;
    var s = tdos.path.splitUserDriveDirAndLeaf(spec) catch |err| return switch (err) {
        error.InvalidPath => error.InvalidFilename,
        else => |e| e,
    };
    if (std.mem.eql(u8, s.leaf, ".")) s.leaf = "";
    return folder.openSplit(s, if (std.mem.eql(u8, s.leaf, "..")) .target else use);
}

/// What the name stands for. A pattern leaves out hidden files, unless it starts with a period too
/// or `all` is set; so `rm *` doesn't take what `ls` doesn't show.
pub fn list(gpa: std.mem.Allocator, folder: *const Folder, all: bool) Folder.ListError![]Folder.Item {
    // With 8.3 names `*` would be the files without an extension; here it means the same on every drive.
    const filter = folder.kind != .long and tdos.wildcard.isPattern(folder.leaf);
    var whole = folder.*;
    if (filter) whole.leaf = "";
    const items = try whole.list(gpa, .all);
    const show_all = all or !folder.isPattern() or folder.leaf.len != 0 and folder.leaf[0] == '.';
    var n: usize = 0;
    for (items) |item| {
        if (filter and !tdos.wildcard.matches(folder.leaf, item.name)) continue;
        if (isUserArea(folder, &item) or !show_all and isHidden(&item)) continue;
        items[n] = item;
        n += 1;
    }
    return items[0..n];
}

fn isHidden(item: *const Folder.Item) bool {
    return item.name[0] == '.' or item.dos & 2 != 0;
}

/// `tdfsd` has the user areas 1 to 31 as directories, which can't be entered.
fn isUserArea(folder: *const Folder, item: *const Folder.Item) bool {
    if (folder.kind != .short or folder.fat or folder.dir.len > 1 or !item.directory) return false;
    const user = std.fmt.parseInt(u8, item.name, 10) catch return false;
    return user >= 1 and user <= 31 and item.name[0] != '0';
}

/// `B:/Letters/To the bank.txt`, or `7C:DATA.TXT`, to the screen.
pub fn writePath(folder: *const Folder, name: []const u8) void {
    if (folder.user != 0) io.screenFmt("{d}", .{folder.user});
    io.screenFmt("{c}:{s}{s}{s}", .{ 'A' + folder.drive, folder.dir, if (folder.dir.len <= 1) "" else "/", name });
}

/// `rm: B:/Letters: is a directory`. Always false.
pub fn complain(command: []const u8, folder: *const Folder, name: []const u8, text: []const u8) bool {
    io.screenFmt("{s}: ", .{command});
    writePath(folder, name);
    io.screenFmt(": {s}\r\n", .{text});
    return false;
}

/// The same with a name as the user typed it.
pub fn complainOf(command: []const u8, typed: []const u8, text: []const u8) bool {
    io.screenFmt("{s}: {s}: {s}\r\n", .{ command, typed, text });
    return false;
}

/// Y or N, with the user area and the directories as they were.
pub fn ask(folder: *const Folder, name: []const u8, question: []const u8) bool {
    Folder.goHome();
    writePath(folder, name);
    return io.askYesNo(" {s} (y/n)? ", .{question});
}

/// Memory that a directory gives back when it is done.
pub const Memory = std.heap.FixedBufferAllocator;

const t = std.testing;

test "options and names" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const line = try parseLine(gpa, "rif", "-Rf \"My Letters; a>b.txt\" B:\"old ones\"/x - -i -- -r");
    try t.expect(line.has('r') and line.has('i') and !line.has('f'));
    for ([_][]const u8{ "My Letters; a>b.txt", "B:old ones/x", "-", "-r" }, line.names) |wanted, got| try t.expectEqualStrings(wanted, got);
    for ([_]struct { []const u8, ParseError }{
        .{ "a >b", error.Redirection }, .{ "a|b", error.Redirection },     .{ "*.TMP;N", error.Semicolon },
        .{ "-x a", error.Option },      .{ "a \"b", error.UnclosedQuote }, .{ "a \"\"", error.EmptyName },
    }) |case| try t.expectError(case[1], parseLine(gpa, "rif", case[0]));
}
