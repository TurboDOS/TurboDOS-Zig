//! Long file names for `DIR`, whose C source is shared with the Z80 and the 8086: see
//! `longdir.h`. What `libtdos` has for the other commands does the work.

const std = @import("std");
const tdos = @import("libtdos");

const args = tdos.args;
const files = tdos.files;
const Folder = tdos.Folder;

/// `struct file` in `dir.c`.
const File = extern struct {
    /// 0: a directory, 1: a file. The short name behind it stays empty.
    kind: u8 align(1),
    short: [11]u8 align(1) = @splat(' '),
    read_only: u8 align(1),
    time: u16 align(1),
    date: u16 align(1),
    size: u32 align(1),
    full: [*:0]const u8 align(1),
};

var tail: args.TailBuffer = undefined;
var line: [@typeInfo(args.TailBuffer).array.len:0]u8 = undefined;
var line_len: usize = 0;
var folder: Folder = undefined;
var folder_dir: ?[:0]const u8 = null;
/// The name came with a user area, such as `3B:`.
var user: ?u8 = null;

export fn longsay(text: [*:0]const u8) u8 {
    tdos.io.screenLine(std.mem.span(text));
    return 1;
}

export fn longtail(arg: *[*:0]u8, d: *u8, l: *u8) ?[*:0]const u8 {
    var rest = args.readTail(&tail);
    var name: []const u8 = "";
    var options = false;
    while (args.nextToken(&rest)) |token| {
        const split = args.splitOption(token);
        if (split.main.len != 0) {
            if (name.len != 0) return "";
            // `DIR ;D L` gives two options, as `;DL` does.
            if (options) {
                if (option(split.main, d, l)) |message| return message;
            } else name = split.main;
        }
        if (split.opt) |opt| {
            options = true;
            if (option(opt, d, l)) |message| return message;
        }
    }
    const plain = args.unquote(name, &line) catch return "Invalid filename";
    line_len = plain.len;
    if (plain.ptr != &line) @memcpy(line[0..line_len], plain);
    line[line_len] = 0;
    // `dir.c` takes the drive apart, and knows capitals only.
    if (std.mem.indexOfScalar(u8, line[0..line_len], ':')) |colon| {
        for (line[0..colon]) |*ch| ch.* = std.ascii.toUpper(ch.*);
    }
    if (tdos.path.splitUser(line[0..line_len])) |s| user = s.user else |_| {}
    arg.* = &line;
    return null;
}

fn option(text: []const u8, d: *u8, l: *u8) ?[*:0]const u8 {
    for (text) |ch| switch (ch) {
        'd', 'D' => d.* = 1,
        'l', 'L' => l.* = 1,
        ';' => {},
        else => return "Invalid option",
    };
    return null;
}

export fn longdrive(drive: u8, yes: *u8) ?[*:0]const u8 {
    const can = files.testDrive(drive) catch 0;
    yes.* = @intFromBool(can & files.LONG_NAMES != 0);
    if (yes.* != 0) return if (user orelse 0 == 0 or can & files.USER_AREAS != 0) null else Folder.message(error.InvalidUser);
    // These calls have a record of 128 bytes for a path.
    if (line_len > 125) return Folder.message(error.InvalidFilename);
    for (line[0..line_len]) |*ch| ch.* = std.ascii.toUpper(ch.*);
    return null;
}

export fn longread(drive: u8, path: ?[*:0]const u8, leaf: *[*:0]const u8, ptr: *[*]*File, count: *u16, dirs: *u16) ?[*:0]const u8 {
    var fba: std.heap.FixedBufferAllocator = .init(tdos.tdos.tpaHeapSlice());
    read(fba.allocator(), drive, if (path) |p| std.mem.span(p) else "", leaf, ptr, count, dirs) catch |err| return Folder.message(err);
    return null;
}

fn read(gpa: std.mem.Allocator, drive: u8, path: []const u8, leaf: *[*:0]const u8, ptr: *[*]*File, count: *u16, dirs: *u16) (Folder.OpenError || Folder.ListError)!void {
    const typed = std.mem.span(leaf.*);
    try folder.openSplit(.{ .user = null, .drive = drive, .dir_path = path, .leaf = typed }, .target);
    if (folder.leaf.len == 0) leaf.* = "";
    const items = try folder.list(gpa, .all);
    const out = try gpa.alloc(File, items.len);
    const order = try gpa.alloc(*File, items.len);
    for (items, out, order) |*item, *file, *at| {
        file.* = .{
            .kind = @intFromBool(!item.directory),
            .read_only = @intFromBool(item.attr.read_only),
            .time = item.time,
            .date = item.date,
            .size = @intCast(item.size orelse 0),
            .full = try gpa.dupeSentinel(u8, item.name, 0),
        };
        at.* = file;
        dirs.* += @intFromBool(item.directory);
    }
    std.mem.sortUnstable(*File, order, {}, before);
    // `dir.c` looks at the second character.
    folder_dir = if (folder.dir.len == 0) "\x00" else try gpa.dupeSentinel(u8, folder.dir, 0);
    ptr.* = order.ptr;
    count.* = std.math.cast(u16, items.len) orelse return error.OutOfMemory;
}

fn before(_: void, a: *File, b: *File) bool {
    if (a.kind != b.kind) return a.kind < b.kind;
    return std.ascii.orderIgnoreCase(std.mem.span(a.full), std.mem.span(b.full)) == .lt;
}

export fn longcwd() ?[*:0]const u8 {
    return if (folder_dir) |dir| dir.ptr else null;
}

export fn longrows() u16 {
    return if (tdos.io.isRedirected()) std.math.maxInt(u16) else 19;
}
