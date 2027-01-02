//! Redirection of the console: `DIR > LIST.TXT`, `>>` and `<`. Module `CONRDR`.
//!
//! `cmdint` takes the files off the command line and opens them when the program is loaded.
//! From then on the console calls of the program (`osntry`) come here first. So it works
//! with every program, also with `.386` and `.CMD` files. What the kernel itself writes, such
//! as a question about a disk, goes to the screen with `conmgr` as always.
//!
//! The files belong to the session and not to the program, which can't close them: see
//! `isOwn`. They need handles, so a CP/M disk or a server without long names won't do.

const std = @import("std");
const builtin = @import("builtin");
const build_options = if (builtin.is_test) struct {
    pub const has_conrdr = true;
} else @import("build_options");
const conmgr = if (builtin.is_test) TestKernel else @import("conmgr.zig");
const filecall = if (builtin.is_test) TestKernel else @import("filecall.zig");
const memmgr = if (builtin.is_test) TestKernel else @import("memmgr.zig");
const session = if (builtin.is_test) TestKernel else @import("session.zig");
const vfs = if (builtin.is_test) TestKernel else @import("vfs.zig");

pub const enabled = build_options.has_conrdr and vfs.has_handles;

/// The longest command line.
pub const MAX_LINE = 1023;

/// Flags in the status of `CONCTL`.
pub const INPUT = 0x01;
pub const OUTPUT = 0x02;
pub const INPUT_ENDED = 0x04;

/// A program that asks for more after this many Ctrl-Z doesn't look at them.
const MAX_ENDS = 100;
const CTRL_Z = 0x1A;

/// In a sharing vector (T-44).
const READ = 0x01;
const WRITE = 0x04;
const DENY_WRITE = 0x40;

/// As the user typed them, in the buffer of the command line. Empty: none.
pub const Names = struct {
    input: []const u8 = "",
    output: []const u8 = "",
    append: bool = false,

    pub fn any(self: Names) bool {
        return self.input.len + self.output.len != 0;
    }
};

const Problem = struct { what: enum { input, output, no_more }, text: []const u8 };

/// In the session. The rest is there only while it is needed.
pub const State = struct {
    page: ?*Page = null,
};

const Page = struct {
    /// The arguments without the names of the files.
    args: [MAX_LINE]u8,
    names: Names,
    input: ?u32,
    output: ?u32,
    problem: ?Problem,
    ended: bool,
    /// How often the program got the end.
    ends: u8,
    after_cr: bool,
    in_pos: u16,
    in_len: u16,
    out_len: u16,
    in_buf: [1024]u8,
    /// Also for a name, before the file is open.
    out_buf: [1024]u8,
};

comptime {
    if (!builtin.is_test and @sizeOf(Page) > memmgr.PAGE_SIZE) @compileError("conrdr.Page is too large");
}

const Error = error{ Aborted, ServerAbort };

fn current() ?*Page {
    const s = session.current() orelse return null;
    return s.redirect.page;
}

/// Room for the arguments. Null: there is no memory. Afterwards comes `end`.
pub fn begin() ?*[MAX_LINE]u8 {
    const s = session.current() orelse return null;
    const mem = memmgr.allocPages(1) orelse return null; // zeros
    const p: *Page = @ptrCast(mem);
    p.names = .{};
    p.input = null;
    p.output = null;
    p.problem = null;
    s.redirect.page = p;
    return &p.args;
}

pub fn end() void {
    const s = session.current() orelse return;
    close();
    const p = s.redirect.page orelse return;
    s.redirect.page = null;
    memmgr.freePages(@ptrCast(@alignCast(p)), 1);
}

/// What `open` is going to open.
pub fn want(names: Names) void {
    if (current()) |p| p.names = names;
}

/// Opens the files of this command, if there are any. False: it can't, and the user knows why.
pub fn open() Error!bool {
    const p = current() orelse return true;
    openBoth(p) catch |err| {
        close();
        return if (err == error.Told) false else @as(Error, @errorCast(err));
    };
    return true;
}

fn openBoth(p: *Page) (Error || error{Told})!void {
    const names = p.names;
    if (names.input.len != 0) p.input = try openOne(p, names.input, READ, .{});
    if (names.output.len == 0) return;
    // With an input it is emptied only when it is another file.
    const h = try openOne(p, names.output, WRITE | DENY_WRITE, .{ .create = true, .truncate = !names.append and p.input == null });
    p.output = h;
    prepare(p, h) catch |err| {
        // Nothing may be written at `close`.
        try tell(names.output, err);
        return error.Told;
    };
}

fn prepare(p: *Page, h: u32) (vfs.PathError || error{SameFile})!void {
    if (p.input) |in| {
        if (try isSame(p, in, h)) return error.SameFile;
        if (!p.names.append) while (!try vfs.setHandleLength(h, 0)) {};
    }
    if (p.names.append) _ = try vfs.seekHandle(h, 0, .end);
}

/// Whether both are one file. The session may open it twice, and a handle doesn't tell which file it has.
noinline fn isSame(p: *Page, in: u32, out: u32) vfs.PathError!bool {
    const shorts = p.out_buf[0 .. 2 * SHORT];
    const long = p.out_buf[2 * SHORT ..][0..vfs.paths.MAX_NAME_UTF8];
    const a = try vfs.statHandle(in, .{ .short = shorts[0..SHORT], .name = long });
    const b = try vfs.statHandle(out, .{ .short = shorts[SHORT..], .name = long });
    if (a.size != b.size or !std.mem.eql(u8, shorts[0..a.short_len], shorts[SHORT..][0..b.short_len])) return false;
    // Or a copy in another directory: then only one of them grows.
    while (!try vfs.setHandleLength(out, b.size + 1)) {}
    const now = vfs.statHandle(in, .{ .short = shorts[0..SHORT], .name = long });
    while (!try vfs.setHandleLength(out, b.size)) {}
    return (try now).size != a.size;
}
const SHORT = vfs.paths.MAX_SHORT_UTF8;

noinline fn openOne(p: *Page, typed: []const u8, sharing: u8, options: vfs.paths.OpenOptions) (Error || error{Told})!u32 {
    return tryOpen(p, typed, sharing, options) catch |err| {
        // Only a directory can be missing where a file is made.
        try tell(typed, if (options.create and err == error.NotFound) error.NotDirectory else err);
        return error.Told;
    };
}

fn tryOpen(p: *Page, typed: []const u8, sharing: u8, options: vfs.paths.OpenOptions) (vfs.PathError || error{InvalidUser})!u32 {
    const name = try plainPath(typed, &p.out_buf);
    return try vfs.openPath(try filecall.askerFor(name.user, name.path), name.path, sharing, options);
}

fn tell(typed: []const u8, err: anyerror) Error!void {
    const text = try reason(err);
    conmgr.writeStr(typed);
    conmgr.writeStr(" <-- ");
    conmgr.writeStr(text);
    conmgr.writeStr("\r\n");
}

fn reason(err: anyerror) Error![]const u8 {
    return switch (err) {
        error.Aborted => error.Aborted,
        error.ServerAbort => error.ServerAbort,
        error.InvalidDrive => "Invalid drive",
        error.InvalidUser => "Invalid user number (0..31)",
        error.BadName, error.InvalidArgument, error.NameTooLong, error.NotUnique => "Invalid filename",
        error.NotFound => "File not found",
        error.NotDirectory => "Directory not found",
        error.IsDirectory => "Is a directory",
        error.InUse => "File in use",
        error.SameFile => "Is the input too",
        error.NoAccess => "Read-only, or not allowed",
        error.ReadOnlyDisk, error.ReadOnly => "Disk is read-only",
        error.DiskFull => "Disk full",
        error.TooBig => "File too large",
        error.TooManyOpen => "Too many open files",
        error.NotSupported, error.LocalDriveNotImplemented => "Not possible on this drive",
        else => "Disk error",
    };
}

const PlainPath = struct { user: ?u8, path: []const u8 };

/// `7B:"My files"/X.TXT` is user area 7 and `B:My files/X.TXT`. `buf` has room for `typed`.
fn plainPath(typed: []const u8, buf: []u8) error{ InvalidUser, NameTooLong }!PlainPath {
    var n: usize = 0;
    for (typed) |ch| {
        if (ch == '"') continue;
        if (n == buf.len) return error.NameTooLong;
        buf[n] = ch;
        n += 1;
    }
    const path = buf[0..n];
    const colon = std.mem.indexOfAny(u8, path, ":/") orelse return .{ .user = null, .path = path };
    if (path[colon] == '/') return .{ .user = null, .path = path };
    // `7B:`, `B7:` and `7:`, as at the prompt.
    const after_drive = @intFromBool(colon > 0 and std.ascii.isAlphabetic(path[0]));
    const before_drive = @intFromBool(after_drive == 0 and colon > 0 and std.ascii.isAlphabetic(path[colon - 1]));
    const digits = path[after_drive .. colon - before_drive];
    if (digits.len == 0 or std.mem.indexOfNone(u8, digits, "0123456789") != null) return .{ .user = null, .path = path };
    const user = std.fmt.parseInt(u8, digits, 10) catch return error.InvalidUser;
    if (user > 31) return error.InvalidUser;
    if (after_drive + before_drive == 0) return .{ .user = user, .path = path[colon + 1 ..] };
    if (before_drive == 1) return .{ .user = user, .path = path[colon - 1 ..] };
    path[colon - 1] = path[0];
    return .{ .user = user, .path = path[colon - 1 ..] };
}

/// Whether a program may not use this handle.
pub fn isOwn(handle: u32) bool {
    const p = current() orelse return false;
    return p.input == handle or p.output == handle;
}

/// The program has ended: writes the rest, and closes the files.
pub fn close() void {
    const p = current() orelse return;
    if (p.output) |h| {
        flush(p) catch |err| note(p, .output, err);
        vfs.closeHandle(h) catch |err| note(p, .output, err);
        p.output = null;
    }
    if (p.input) |h| {
        vfs.closeHandle(h) catch {};
        p.input = null;
    }
}

/// After `close`: says what went wrong, and answers whether something did.
pub fn tellProblem() bool {
    const p = current() orelse return false;
    const problem = p.problem orelse return false;
    conmgr.writeStr(switch (problem.what) {
        .input => "\r\nThe input can't be read: ",
        .output => "\r\nThe output is not complete: ",
        .no_more => "",
    });
    conmgr.writeStr(problem.text);
    conmgr.writeStr("\r\n");
    return true;
}

/// The first one counts.
fn note(p: *Page, what: @FieldType(Problem, "what"), err: anyerror) void {
    if (p.problem == null) p.problem = .{ .what = what, .text = reason(err) catch "The server has gone" };
}

pub fn flags() u8 {
    const p = current() orelse return 0;
    return (if (p.input != null) @as(u8, INPUT) else 0) | (if (p.output != null) @as(u8, OUTPUT) else 0) |
        (if (p.input != null and p.ended) @as(u8, INPUT_ENDED) else 0);
}

/// False: the output goes to the screen.
pub fn write(ch: u8) Error!bool {
    const p = current() orelse return false;
    if (p.output == null) return false;
    p.out_buf[p.out_len] = ch;
    p.out_len += 1;
    if (p.out_len == p.out_buf.len) try flush(p);
    return true;
}

/// After an error the program runs on, and the rest of its output is lost.
fn flush(p: *Page) Error!void {
    defer p.out_len = 0;
    if (p.problem != null and p.problem.?.what == .output) return;
    var done: usize = 0;
    while (done < p.out_len) {
        done += vfs.writeHandle(p.output.?, p.out_buf[done..p.out_len]) catch |err| {
            note(p, .output, err);
            return if (err == error.ServerAbort) error.ServerAbort;
        };
    }
}

/// The next character, with each line ended by CR only, as from the keyboard. Null: the end, which
/// is also at a Ctrl-Z.
fn next(p: *Page) Error!?u8 {
    while (!p.ended) {
        if (p.in_pos == p.in_len) {
            p.in_pos = 0;
            p.in_len = 0;
            p.in_len = @intCast(vfs.readHandle(p.input.?, &p.in_buf) catch |err| blk: {
                note(p, .input, err);
                if (err == error.ServerAbort) return error.ServerAbort;
                break :blk 0;
            });
        }
        if (p.in_len == 0 or p.in_buf[p.in_pos] == CTRL_Z) {
            p.ended = true;
            break;
        }
        const ch = p.in_buf[p.in_pos];
        p.in_pos += 1;
        const second = ch == '\n' and p.after_cr;
        p.after_cr = ch == '\r';
        if (!second) return if (ch == '\n') '\r' else ch;
    }
    return null;
}

fn countEnd(p: *Page) Error!void {
    p.ends += 1;
    if (p.ends <= MAX_ENDS) return;
    if (p.problem == null) p.problem = .{ .what = .no_more, .text = "\r\nProgram ended: it wants more input than there is" };
    return error.Aborted;
}

/// Waits for nothing: the file is there. Null: the input comes from the keyboard.
pub fn read() Error!?u8 {
    const p = inputPage() orelse return null;
    if (try next(p)) |ch| return ch;
    try countEnd(p);
    return CTRL_Z;
}

/// As `read` for a program that only looks: it gets the end once, and then 0 for nothing.
pub fn tryRead() Error!?u8 {
    const p = inputPage() orelse return null;
    if (try next(p)) |ch| return ch;
    if (p.ends != 0) return 0;
    p.ends = 1;
    return CTRL_Z;
}

/// Whether `tryRead` has something.
pub fn ready() ?bool {
    const p = inputPage() orelse return null;
    return !p.ended or p.ends == 0;
}

/// A line without its end. What doesn't fit is the next line. Empty at the end, see `INPUT_ENDED`.
pub fn readLine(buf: []u8) Error!?usize {
    const p = inputPage() orelse return null;
    for (buf, 0..) |*to, n| {
        const ch = try next(p) orelse {
            if (n == 0) try countEnd(p);
            return n;
        };
        if (ch == '\r') return n;
        to.* = ch;
    }
    return buf.len;
}

fn inputPage() ?*Page {
    const p = current() orelse return null;
    return if (p.input != null) p else null;
}

// --- Host unit tests ---

const TestKernel = struct {
    const PAGE_SIZE = 4096;
    const has_handles = true;
    const paths = struct {
        const MAX_SHORT_UTF8 = 40;
        const MAX_NAME_UTF8 = 768;
        const OpenOptions = struct { create: bool = false, truncate: bool = false };
    };
    const PathError = error{ NameTooLong, NotFound, NotDirectory, InUse, DiskFull, IoError, ServerAbort };
    const Asker = struct { user: u8 };

    var ctx: struct { redirect: State = .{} } = .{};
    var page: [PAGE_SIZE]u8 align(PAGE_SIZE) = undefined;
    var pages: usize = 0;
    var screen: std.ArrayList(u8) = .empty;
    var in_text: []const u8 = "";
    var out_text: std.ArrayList(u8) = .empty;
    var room: usize = 0;
    var opened: [2]bool = @splat(false);
    var missing = false;

    fn start(text: []const u8, space: usize) !void {
        in_text = text;
        room = space;
        screen.clearRetainingCapacity();
        out_text.clearRetainingCapacity();
        _ = begin().?;
        want(.{ .input = "IN", .output = "OUT", .append = true });
        try std.testing.expect(try open());
    }

    fn reset() void {
        screen.clearAndFree(std.testing.allocator);
        out_text.clearAndFree(std.testing.allocator);
    }

    fn finish() !void {
        end();
        try std.testing.expectEqual(0, pages);
        try std.testing.expectEqual([2]bool{ false, false }, opened);
        in_text = "";
    }

    fn current() ?*@TypeOf(ctx) {
        return &ctx;
    }
    fn allocPages(_: usize) ?[*]align(PAGE_SIZE) u8 {
        pages += 1;
        page = @splat(0);
        return &page;
    }
    fn freePages(_: [*]align(PAGE_SIZE) u8, _: usize) void {
        pages -= 1;
    }
    fn writeStr(s: []const u8) void {
        screen.appendSlice(std.testing.allocator, s) catch unreachable;
    }
    fn askerFor(user: ?u8, _: []const u8) PathError!Asker {
        return .{ .user = user orelse 0 };
    }
    fn openPath(_: Asker, path: []const u8, _: u8, options: paths.OpenOptions) PathError!u31 {
        if (missing) return error.NotFound;
        const i = @intFromBool(options.create);
        if (!std.mem.eql(u8, path, if (options.create) "OUT" else "IN")) return error.IoError;
        opened[i] = true;
        return i;
    }
    fn closeHandle(h: u32) PathError!void {
        opened[h] = false;
    }
    fn seekHandle(_: u32, _: i64, _: enum { end }) PathError!?u63 {
        return 0;
    }
    fn setHandleLength(_: u32, _: u64) PathError!bool {
        return true;
    }
    fn statHandle(h: u32, buf: struct { short: *[40]u8, name: *[768]u8 }) PathError!struct { size: u64 = 0, short_len: usize = 1 } {
        buf.short[0] = @intCast(h);
        return .{};
    }
    /// In small pieces.
    fn readHandle(_: u32, out: []u8) PathError!usize {
        const n = @min(out.len, in_text.len, 3);
        @memcpy(out[0..n], in_text[0..n]);
        in_text = in_text[n..];
        return n;
    }
    fn writeHandle(_: u32, data: []const u8) PathError!usize {
        const n = @min(data.len, 500);
        if (out_text.items.len + n > room) return error.DiskFull;
        out_text.appendSlice(std.testing.allocator, data[0..n]) catch unreachable;
        return n;
    }
};

const t = std.testing;

test "input: ends of lines, the end, and a program that never stops reading" {
    defer TestKernel.reset();
    try TestKernel.start("A\r\nB\n\nC\r", 0);
    for ("A\rB\r\rC\r\x1A\x1A") |ch| try t.expectEqual(ch, (try read()).?);
    try t.expectEqual(INPUT | OUTPUT | INPUT_ENDED, flags());
    for (2..MAX_ENDS) |_| _ = try read();
    try t.expectError(error.Aborted, read());
    close();
    try t.expect(tellProblem());
    try t.expect(std.mem.indexOf(u8, TestKernel.screen.items, "more input than there is") != null);
    try TestKernel.finish();
}

test "input: lines, and programs that only look" {
    defer TestKernel.reset();
    var buf: [4]u8 = undefined;
    try TestKernel.start("one\r\n\r\nlonger line\nno end\x1Alost", 0);
    for ([_][]const u8{ "one", "", "long", "er l", "ine", "no e", "nd", "" }) |want_line| {
        try t.expect(ready().?);
        try t.expectEqualStrings(want_line, buf[0..(try readLine(&buf)).?]);
    }
    try TestKernel.finish();

    try TestKernel.start("", 0);
    try t.expect(ready().?);
    try t.expectEqual(CTRL_Z, (try tryRead()).?);
    try t.expect(!ready().?);
    for (0..1000) |_| try t.expectEqual(0, (try tryRead()).?);
    try TestKernel.finish();
    try t.expectEqual(null, try read());
    try t.expect(!try write('x'));
}

test "output: all of it, a full disk, and a missing directory" {
    defer TestKernel.reset();
    try TestKernel.start("", 10_000);
    try t.expect(isOwn(0) and isOwn(1) and !isOwn(2));
    for (0..3000) |i| try t.expect(try write(@truncate(i)));
    close();
    try t.expect(!tellProblem());
    for (TestKernel.out_text.items, 0..) |ch, i| try t.expectEqual(@as(u8, @truncate(i)), ch);
    try t.expectEqual(3000, TestKernel.out_text.items.len);
    try TestKernel.finish();

    try TestKernel.start("", 1500);
    for (0..9000) |_| try t.expect(try write('x'));
    close();
    try t.expect(tellProblem());
    try t.expectEqualStrings("\r\nThe output is not complete: Disk full\r\n", TestKernel.screen.items);
    try TestKernel.finish();

    TestKernel.missing = true;
    defer TestKernel.missing = false;
    _ = begin().?;
    want(.{ .output = "NO/OUT" });
    TestKernel.screen.clearRetainingCapacity();
    try t.expect(!try open());
    try t.expectEqualStrings("NO/OUT <-- Directory not found\r\n", TestKernel.screen.items);
    try TestKernel.finish();
}

test "names with quotes and user areas" {
    var buf: [40]u8 = undefined;
    for ([_]struct { []const u8, ?u8, []const u8 }{
        .{ "LIST.TXT", null, "LIST.TXT" },
        .{ "7B:\"My files\"/X.TXT", 7, "B:My files/X.TXT" },
        .{ "\"B12:/X\"", 12, "B:/X" },
        .{ "0:X", 0, "X" },
        .{ "B:X", null, "B:X" },
        .{ ":X", null, ":X" },
        .{ "AB:X", null, "AB:X" },
        .{ "A/7B:X", null, "A/7B:X" },
    }) |case| {
        const got = try plainPath(case[0], &buf);
        try t.expectEqual(case[1], got.user);
        try t.expectEqualStrings(case[2], got.path);
    }
    try t.expectError(error.InvalidUser, plainPath("32B:X", &buf));
    try t.expectError(error.InvalidUser, plainPath("999:X", &buf));
    try t.expectError(error.NameTooLong, plainPath(&@as([41]u8, @splat('a')), &buf));
}
