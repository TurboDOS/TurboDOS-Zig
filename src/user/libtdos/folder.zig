//! The files of one directory, or of one user area, on any drive.
//!
//! A `Folder` comes from what a user typed, such as `B:/Letters/*.txt` or `7C:*.DAT`. On a
//! drive that has the calls of `files.zig` the names are long ones, and elsewhere those of an
//! FCB, in capitals. The commands don't have to know which it is.
//!
//! The calls with an FCB only know the current user area and the current directory. Both are
//! changed for them when needed, and `goHome` puts them back: call it before the program ends,
//! and before it waits for the user, who can end it with Ctrl-C.

const std = @import("std");
const files = @import("files.zig");
const fs_cap = @import("fs_cap.zig");
const path = @import("path.zig");
const sys = @import("sys.zig");
const tdos = @import("tdos.zig");
const wildcard = @import("wildcard.zig");

const Folder = @This();

pub const MAX_PATH = 1023;
/// A name has up to 255 characters, and each up to 3 bytes.
pub const MAX_NAME = 765;

/// 0 (A) to 15.
drive: u8,
user: u8,
kind: Kind,
/// A FAT drive, here or on another machine.
fat: bool,
/// The directory from its root on, such as `/` or `/Letters/Old ones`. Empty without directories.
dir: []const u8 = "",
/// What is behind the last `/`: a name, a pattern, or nothing. In capitals on a drive with short names.
leaf: []const u8 = "",
/// For the calls of `files.zig`: the user area, or on a drive without them 0 for `0B:`, which asks
/// for the rights of user area 0.
rights: ?u8 = null,
/// The directory as the user typed it.
typed: []const u8 = "",
dir_buf: [MAX_PATH]u8 = undefined,
leaf_buf: [12]u8 = undefined,

pub const Kind = enum {
    /// The calls of `files.zig`.
    long,
    /// FCBs, and the directories of `FATDIR`.
    short,
    /// FCBs only: a CP/M drive, or a user area other than 0 of a `tdfsd` drive.
    flat,
};

pub const OpenError = error{ InvalidDrive, InvalidUser, InvalidFilename, NoDirectories, DirectoryNotFound, PathTooLong };

/// What a command says about an error of `open` or `list`.
pub fn message(err: (OpenError || ListError)) [:0]const u8 {
    return switch (err) {
        error.InvalidDrive => "Invalid drive",
        error.InvalidUser => "Invalid user number",
        error.InvalidFilename => "Invalid filename",
        error.NoDirectories => "No directories on this drive",
        error.DirectoryNotFound => "Directory not found",
        error.PathTooLong => "The path of the directory is too long",
        error.OutOfMemory => "Insufficient memory",
        error.ReadError => "Unable to read the directory",
        error.NotUnique => "Name fits two files: use the same capitals",
    };
}

pub const Use = enum {
    /// The leaf names files.
    files,
    /// Without a pattern the leaf may also be a directory, to put files into.
    target,
};

/// Fills in `self` from `[u][d:][dir/][leaf]`, which has to stay where it is. `self` may not move afterwards.
/// Without a drive or a user area it is the current one.
pub fn open(self: *Folder, spec: []const u8, use: Use) OpenError!void {
    const s = path.splitUserDriveDirAndLeaf(spec) catch |err| return switch (err) {
        error.InvalidPath => error.InvalidFilename,
        else => |e| e,
    };
    return self.openSplit(s, use);
}

pub fn openSplit(self: *Folder, s: path.SplitUserDriveDirLeaf, use: Use) OpenError!void {
    self.* = .{ .drive = s.drive orelse sys.drvGet(), .user = undefined, .kind = undefined, .fat = undefined, .leaf = s.leaf, .typed = s.dir_path };
    if (sys.drvLoginVec() >> @intCast(self.drive) & 1 == 0) return error.InvalidDrive;

    if (files.testDrive(self.drive)) |can| {
        if (can & files.LONG_NAMES != 0) return self.openLong(s.user, use, can & files.USER_AREAS != 0);
    } else |_| {}

    self.user = s.user orelse homeUser();
    if (!useUser(self.user)) return error.InvalidUser;
    const caps = fs_cap.probeDrive(self.drive);
    self.fat = caps.kind == .fat;
    self.kind = if (caps.has_fatdir and (self.user == 0 or self.fat)) .short else .flat;
    if (self.kind == .flat) {
        if (s.dir_path.len != 0) return error.NoDirectories;
    } else {
        try self.findShort(use);
    }
    if (self.leaf.len != 0) {
        const parsed = path.parseFcb(self.leaf) catch return error.InvalidFilename;
        if (!parsed.has_name) return error.InvalidFilename;
        // A pattern stays as it was typed: `*` is clearer than eight question marks.
        if (!parsed.has_wild) self.leaf = path.formatName83Trimmed(parsed.fcb[1..12], &self.leaf_buf);
    }
}

fn openLong(self: *Folder, user: ?u8, use: Use, user_areas: bool) OpenError!void {
    self.kind = .long;
    self.fat = !user_areas;
    if (user_areas) {
        self.user = user orelse homeUser();
        if (!useUser(self.user)) return error.InvalidUser;
        self.rights = self.user;
        if (self.user != 0) return if (self.typed.len != 0) error.NoDirectories;
    } else {
        if (user orelse 0 != 0) return error.InvalidUser;
        self.rights = user;
        self.user = 0;
    }

    var home_buf: [MAX_PATH + 2]u8 = undefined;
    const home = onDrive(self.drive, files.currentDirectory(self.drive, home_buf[2..]) catch return error.DirectoryNotFound, &home_buf);
    var changed = false;
    defer if (changed) files.changeDirectory(home) catch {};
    var buf: [MAX_PATH + 2]u8 = undefined;
    if (self.typed.len != 0) {
        files.changeDirectory(onDrive(self.drive, self.typed, &buf)) catch |err| return noDirectory(err);
        changed = true;
    }
    if (use == .target and self.leaf.len != 0 and !wildcard.isPattern(self.leaf)) {
        if (files.changeDirectory(onDrive(self.drive, self.leaf, &buf))) |_| {
            changed = true;
            self.leaf = "";
        } else |err| if (err == error.NameTooLong) {
            // A directory that can't be the current one, or only a name that is too long.
            var e: files.Entry = .{};
            if (files.stat(onDrive(self.drive, self.leaf, &buf), self.rights, &e)) |_| {
                if (e.isDirectory()) return error.PathTooLong;
            } else |_| {}
        }
    }
    self.dir = files.currentDirectory(self.drive, &self.dir_buf) catch return error.DirectoryNotFound;
}

/// A directory can be there, and have a path that is too long to be the current one.
fn noDirectory(err: files.Error) OpenError {
    return if (err == error.NameTooLong) error.PathTooLong else error.DirectoryNotFound;
}

fn onDrive(drive: u8, rest: []const u8, buf: *[MAX_PATH + 2]u8) []const u8 {
    buf[0..2].* = .{ 'A' + drive, ':' };
    const len = @min(rest.len, MAX_PATH);
    if (rest.ptr != buf[2..].ptr) @memcpy(buf[2..][0..len], rest[0..len]);
    return buf[0 .. 2 + len];
}

fn findShort(self: *Folder, use: Use) OpenError!void {
    // What was typed counts from the user's directories, and another letter may be this drive too.
    goHome();
    if (!useUser(self.user)) return error.InvalidUser;
    try remember(self.drive, self.user);
    last = self.drive;
    if (self.typed.len != 0 and tdos.fatdirChdir(self.drive, self.typed) != 0) return error.DirectoryNotFound;
    if (use == .target and self.leaf.len != 0 and !wildcard.isPattern(self.leaf) and tdos.fatdirChdir(self.drive, self.leaf) == 0) {
        self.leaf = "";
    }
    self.dir = tdos.SavedCwd.capture(self.drive, self.dir_buf[0..124]);
    if (self.dir.len >= CUT) {
        entered[self.drive] = "";
        return error.PathTooLong;
    }
    entered[self.drive] = self.dir;
}

/// `FATDIR` gives a longer path without its end, and that is another directory.
const CUT = 63;

/// Whether the leaf stands for more than one file.
pub fn isPattern(self: *const Folder) bool {
    return self.leaf.len == 0 or wildcard.isPattern(self.leaf);
}

/// Without: a CP/M drive, and the user areas 1 to 31 of a server.
pub fn hasDirectories(self: *const Folder) bool {
    return self.kind != .flat and (self.fat or self.user == 0);
}

pub fn same(a: *const Folder, b: *const Folder) bool {
    return a.drive == b.drive and a.user == b.user and std.mem.eql(u8, a.dir, b.dir);
}

// --- The current user area and directories ---

var home_user: ?u8 = null;
var user_now: u8 = 0;
var homes: [16]?Home = @splat(null);
/// Where the FCBs of a drive lead at the moment, if that isn't where they led at first.
var entered: [16]?[]const u8 = @splat(null);
/// The drive whose directory was changed last.
var last: ?u8 = null;

const Home = struct { user: u8, buf: [124]u8, len: usize };

fn homeUser() u8 {
    if (home_user == null) {
        user_now = @truncate(sys.fUserNum(0xFF));
        home_user = user_now;
    }
    return home_user.?;
}

/// False: this user may not go there.
fn useUser(user: u8) bool {
    _ = homeUser();
    if (user_now == user) return true;
    _ = sys.fUserNum(user);
    user_now = @truncate(sys.fUserNum(0xFF));
    return user_now == user;
}

fn remember(drive: u8, user: u8) error{PathTooLong}!void {
    if (homes[drive] != null) return;
    homes[drive] = .{ .user = user, .buf = undefined, .len = 0 };
    const home = &homes[drive].?;
    home.len = tdos.SavedCwd.capture(drive, &home.buf).len;
    if (home.len >= CUT) {
        homes[drive] = null;
        return error.PathTooLong;
    }
}

/// For a call with an FCB that has the name in this folder.
fn enter(self: *const Folder) error{Gone}!void {
    if (!useUser(self.user)) return error.Gone;
    if (self.kind != .short) return;
    // Two letters can be one drive, as after `MOUNT`, with one current directory. So what is known
    // about it holds only until another drive has been used.
    if (last == self.drive) if (entered[self.drive]) |now| if (std.mem.eql(u8, now, self.dir)) return;
    last = self.drive;
    // Somebody may have removed it. Then the current directory is still another one.
    if (tdos.fatdirChdir(self.drive, self.dir) != 0) return error.Gone;
    entered[self.drive] = self.dir;
}

/// Puts the user area and the current directories back. The folders can still be used.
pub fn goHome() void {
    for (&homes, &entered, 0..) |*h, *e, drive| {
        if (e.* == null) continue;
        const home = &h.*.?;
        _ = useUser(home.user);
        _ = tdos.fatdirChdir(@intCast(drive), home.buf[0..home.len]);
        e.* = null;
    }
    if (home_user) |user| _ = useUser(user);
}

/// For tests, which change them in other ways.
pub fn forget() void {
    home_user = null;
    homes = @splat(null);
    entered = @splat(null);
    last = null;
}

// --- Names ---

pub const Attributes = packed struct {
    read_only: bool = false,
    global: bool = false,
    archived: bool = false,
    directory: bool = false,
    fifo: bool = false,
};

pub const Item = struct {
    /// `My letter.txt`, or `LETTER.TXT`.
    name: []const u8,
    /// A real one. `attr.directory` can also be set for a file, for TurboDOS/PC.
    directory: bool = false,
    attr: Attributes = .{},
    /// Null where the directory doesn't say it: after `list` of files on a drive without `FATDIR`, or of `tdfsd`.
    size: ?u64 = null,
    /// As FAT has them; 0: unknown.
    date: u16 = 0,
    time: u16 = 0,
    /// Name and attributes as in an FCB. Null for a name that an FCB can't have.
    name11: ?[11]u8,
    /// The attributes of a FAT drive.
    dos: u8 = 0,
};

pub const Want = enum {
    /// The files only.
    files,
    /// Directories too.
    all,
};

/// `NotUnique`: on a server drive, where only capitals can make the difference.
pub const ListError = error{ OutOfMemory, InvalidFilename, ReadError, NotUnique };

/// What the leaf stands for, in the order of the disk. The names are in memory from `gpa`.
pub fn list(self: *const Folder, gpa: std.mem.Allocator, want: Want) ListError![]Item {
    var items: std.ArrayList(Item) = .empty;
    if (self.kind == .long) {
        try self.listLong(gpa, want, &items);
        return items.toOwnedSlice(gpa);
    }
    if (self.leaf.len == 0) return self.listShort(gpa, want, &@splat('?'));
    const parsed = path.parseFcb(self.leaf) catch return error.InvalidFilename;
    return self.listShort(gpa, want, parsed.fcb[1..12]);
}

fn listShort(self: *const Folder, gpa: std.mem.Allocator, want: Want, pattern: *const [11]u8) error{ OutOfMemory, ReadError }![]Item {
    var items: std.ArrayList(Item) = .empty;
    var seen: std.AutoHashMapUnmanaged([11]u8, usize) = .empty;
    defer seen.deinit(gpa);
    self.enter() catch return error.ReadError;
    const by_entry = self.kind == .short and (self.fat or want == .all);
    if (by_entry) {
        var pos: u16 = 0;
        var e: tdos.FatDirEntry = .{};
        const wanted: u8 = if (want == .all) 0x16 else 0x06;
        while (tdos.fatdirFind(self.drive, pos, wanted, pattern, 0xFFFF, &e) == 0) {
            pos = e.pos;
            if (e.name11[0] == '.' or want == .files and e.attr & 0x10 != 0) continue;
            const there = try seen.getOrPut(gpa, e.name11);
            if (there.found_existing) continue;
            there.value_ptr.* = items.items.len;
            var item = try newItem(gpa, &e.name11);
            item.directory = e.attr & 0x10 != 0;
            item.attr = fromDos(e.attr);
            item.dos = e.attr;
            item.size = e.size;
            item.date = e.fdate;
            item.time = e.ftime;
            try items.append(gpa, item);
        }
    }
    // Only here has `tdfsd` the attributes FIFO and Global.
    if (!self.fat) {
        var record: [128]u8 = undefined;
        _ = sys.fDmaOff(&record);
        var fcb = makeFcb(self.drive, pattern);
        var at = sys.fSearchFirst(&fcb);
        while (at <= 3) : (at = sys.fSearchNext(&fcb)) {
            const e = record[@as(usize, at) * 32 ..][0..32];
            if (e[0] == 0xE5) continue;
            const raw = e[1..12];
            var plain = raw.*;
            for (&plain) |*c| c.* &= 0x7F;
            const there = try seen.getOrPut(gpa, plain);
            if (!there.found_existing) {
                if (by_entry) continue;
                there.value_ptr.* = items.items.len;
                try items.append(gpa, try newItem(gpa, &plain));
            }
            const item = &items.items[there.value_ptr.*];
            item.name11 = raw.*;
            item.attr.fifo = raw[0] & 0x80 != 0;
            item.attr.directory = item.attr.directory or raw[1] & 0x80 != 0;
            item.attr.read_only = item.attr.read_only or raw[8] & 0x80 != 0;
            item.attr.global = item.attr.global or raw[9] & 0x80 != 0;
            item.attr.archived = item.attr.archived or raw[10] & 0x80 != 0;
        }
    }
    return items.toOwnedSlice(gpa);
}

fn listLong(self: *const Folder, gpa: std.mem.Allocator, want: Want, items: *std.ArrayList(Item)) ListError!void {
    if (!self.isPattern()) {
        const item = try self.find(gpa, self.leaf) orelse return;
        if (want == .all or !item.directory) try items.append(gpa, item);
        return;
    }
    var buf: PathBuffer = undefined;
    const dir = files.Directory.open(self.longPath("", &buf) catch return error.InvalidFilename, self.rights) catch return error.ReadError;
    defer dir.close() catch {};
    var e: files.Entry = .{};
    while (dir.next(&e) catch return error.ReadError) {
        if (want == .files and e.isDirectory()) continue;
        if (self.leaf.len == 0 or wildcard.matches(self.leaf, e.longName())) try items.append(gpa, try self.longItem(gpa, &e));
    }
}

fn newItem(gpa: std.mem.Allocator, name11: *const [11]u8) !Item {
    var buf: [12]u8 = undefined;
    return .{ .name = try gpa.dupe(u8, path.formatName83Trimmed(name11, &buf)), .name11 = name11.* };
}

fn longItem(self: *const Folder, gpa: std.mem.Allocator, e: *const files.Entry) !Item {
    const name = try gpa.dupe(u8, e.longName());
    const parsed: ?path.ParsedFcb = path.parseFcb(name) catch null;
    return .{
        .name = name,
        .directory = e.isDirectory(),
        .attr = self.fromLong(e.attr),
        .size = e.size,
        .date = e.write_date,
        .time = e.write_time,
        .name11 = if (parsed) |p| p.fcb[1..12].* else null,
        .dos = e.attr,
    };
}

fn fromDos(attr: u8) Attributes {
    return .{ .read_only = attr & 1 != 0, .global = attr & 4 != 0, .directory = attr & 0x10 != 0, .archived = attr & 0x20 != 0 };
}

/// The attributes as `Folder` has them on each kind of drive: on that of a server `archived` is
/// the bit in an FCB, which is clear when FAT's is set.
fn fromLong(self: *const Folder, attr: u8) Attributes {
    var out = fromDos(attr);
    if (self.fat) return out;
    out.archived = attr & 0x30 == 0;
    out.fifo = attr & files.Entry.FIFO != 0;
    out.directory = out.directory or attr & files.Entry.PC_DIRECTORY != 0;
    return out;
}

/// The file or directory with this name, also by its short name; null: there is none.
pub fn find(self: *const Folder, gpa: std.mem.Allocator, name: []const u8) ListError!?Item {
    if (self.kind == .long) {
        var buf: PathBuffer = undefined;
        var e: files.Entry = .{};
        files.stat(self.longPath(name, &buf) catch return error.InvalidFilename, self.rights, &e) catch |err| return switch (err) {
            error.NotFound, error.NotDirectory => null,
            error.Invalid, error.NameTooLong => error.InvalidFilename,
            error.NotUnique => error.NotUnique,
            else => error.ReadError,
        };
        return if (e.name_len == 0) null else try self.longItem(gpa, &e);
    }
    const found = try self.listShort(gpa, .all, &pack11(name));
    return if (found.len == 0) null else found[0];
}

/// A name as `SET` and `SHOW` print it: `LETTER  .TXT` on a drive with short names.
pub fn shownName(self: *const Folder, item: *const Item, buf: *[12]u8) []const u8 {
    if (self.kind == .long) return item.name;
    path.formatName12Padded(&pack11(item.name), false, buf);
    return buf;
}

/// The path of a file as `COPY` and `RENAME` print it behind the drive, without the first `/`. With the
/// name it makes `Letters/To the bank.txt`.
pub fn shownDir(self: *const Folder) struct { []const u8, []const u8 } {
    return if (self.dir.len <= 1) .{ "", "" } else .{ self.dir[1..], "/" };
}

const PathBuffer = [2 + MAX_PATH + 1 + MAX_NAME]u8;

/// A file of a `.long` folder for the calls of `files.zig`: `B:/Letters/To the bank.txt`. They go by
/// the current user area, which another folder may have changed.
pub fn longPath(self: *const Folder, name: []const u8, buf: *PathBuffer) error{NameTooLong}![]const u8 {
    _ = useUser(homeUser());
    return std.fmt.bufPrint(buf, "{c}:{s}{s}{s}", .{ 'A' + self.drive, self.dir, if (self.dir.len == 1) "" else "/", name }) catch error.NameTooLong;
}

fn makeFcb(drive: u8, name11: *const [11]u8) [36]u8 {
    var fcb: [36]u8 = @splat(0);
    fcb[0] = drive + 1;
    fcb[1..12].* = name11.*;
    return fcb;
}

/// The name of an `Item` or from `targetName`, as an FCB has it.
fn pack11(name: []const u8) [11]u8 {
    var out: [11]u8 = @splat(' ');
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len;
    const ext = name[@min(dot + 1, name.len)..];
    @memcpy(out[0..@min(dot, 8)], name[0..@min(dot, 8)]);
    @memcpy(out[8..][0..@min(ext.len, 3)], ext[0..@min(ext.len, 3)]);
    return out;
}

fn fcbFor(self: *const Folder, name: []const u8) [36]u8 {
    return makeFcb(self.drive, &pack11(name));
}

/// What a file from elsewhere is called here: the leaf, in which `*` and `?` take their
/// characters from the old name.
pub fn targetName(self: *const Folder, item: *const Item, buf: *[MAX_NAME]u8) error{ ShortNamesOnly, InvalidFilename }![]const u8 {
    if (self.kind == .long) {
        const name = if (self.leaf.len == 0) item.name else wildcard.expand(item.name, self.leaf, buf) orelse return error.InvalidFilename;
        return if (name.len == 0) error.InvalidFilename else name;
    }
    if (!self.isPattern()) return self.leaf;
    const old = item.name11 orelse return error.ShortNamesOnly;
    if (self.leaf.len == 0) return path.formatName83Trimmed(&old, buf[0..12]);
    const pattern = path.parseFcb(self.leaf) catch return error.InvalidFilename;
    return path.formatName83Trimmed(&path.expandWildTarget(&old, pattern.fcb[1..12]), buf[0..12]);
}

// --- Files ---

/// Deletes a file. One that is read-only or open stays.
pub fn delete(self: *const Folder, name: []const u8) error{NotDeleted}!void {
    if (self.kind == .long) {
        var buf: PathBuffer = undefined;
        const p = self.longPath(name, &buf) catch return error.NotDeleted;
        return files.delete(p, self.rights) catch error.NotDeleted;
    }
    self.enter() catch return error.NotDeleted;
    var fcb = self.fcbFor(name);
    if (sys.fDelete(&fcb) != 0) return error.NotDeleted;
}

/// Makes a directory in this one.
pub fn makeDirectory(self: *const Folder, name: []const u8) error{NotMade}!void {
    switch (self.kind) {
        .long => {
            var buf: PathBuffer = undefined;
            const p = self.longPath(name, &buf) catch return error.NotMade;
            files.makeDirectory(p, self.rights) catch return error.NotMade;
        },
        .short => {
            self.enter() catch return error.NotMade;
            if (tdos.fatdirMkdir(self.drive, name) != 0) return error.NotMade;
        },
        .flat => return error.NotMade,
    }
}

/// Removes an empty directory of this one.
pub fn removeDirectory(self: *const Folder, name: []const u8) error{NotRemoved}!void {
    switch (self.kind) {
        .long => {
            var buf: PathBuffer = undefined;
            const p = self.longPath(name, &buf) catch return error.NotRemoved;
            files.removeDirectory(p, self.rights) catch return error.NotRemoved;
        },
        .short => {
            self.enter() catch return error.NotRemoved;
            if (tdos.fatdirRmdir(self.drive, name) != 0) return error.NotRemoved;
        },
        .flat => return error.NotRemoved,
    }
}

/// Opens the directory `name` of this one. The memory from `gpa` has to stay as long as `sub` is used;
/// call `goHome` before it goes.
pub fn openSub(self: *const Folder, gpa: std.mem.Allocator, name: []const u8, sub: *Folder) (OpenError || error{OutOfMemory})!void {
    if (!self.hasDirectories()) return error.NoDirectories;
    const dir = try std.mem.concat(gpa, u8, &.{ self.dir, if (self.dir.len <= 1) "" else "/", name });
    try sub.openSplit(.{
        .drive = self.drive,
        .user = if (self.kind == .long) self.rights else self.user,
        .dir_path = dir,
        .leaf = "",
    }, .files);
    // Nothing may be changed in another directory, whatever the drive has made of the path.
    if (!std.ascii.eqlIgnoreCase(sub.dir, dir)) return error.DirectoryNotFound;
}

/// Gives a file, or with directories also a directory, a new name in `to`, a folder of the
/// same drive and user area. Look first whether there is one: an FCB could replace it.
pub fn rename(self: *const Folder, item: *const Item, to: *const Folder, name: []const u8) error{NotRenamed}!void {
    if (self.kind == .long) {
        var old: PathBuffer = undefined;
        var new: PathBuffer = undefined;
        const from = self.longPath(item.name, &old) catch return error.NotRenamed;
        const onto = to.longPath(name, &new) catch return error.NotRenamed;
        return files.rename(from, onto, self.rights) catch error.NotRenamed;
    }
    if (self.same(to) and !item.directory) {
        self.enter() catch return error.NotRenamed;
        var fcb = self.fcbFor(item.name);
        fcb[17..28].* = pack11(name);
        if (sys.fRename(&fcb) == 0) return;
    }
    if (self.kind == .flat) return error.NotRenamed;
    // This call has room for 63 characters, so the paths are those that were typed.
    goHome();
    _ = useUser(self.user);
    var old: [128]u8 = undefined;
    var new: [128]u8 = undefined;
    const from = path.joinDirLeaf(self.typed, item.name, &old) orelse return error.NotRenamed;
    const onto = path.joinDirLeaf(to.typed, name, &new) orelse return error.NotRenamed;
    if (tdos.fatdirRename(self.drive, from, onto) != 0) return error.NotRenamed;
}

/// Sets the attributes of `item` to `attr`. `item.attr` are those that the drive could store.
pub fn setAttributes(self: *const Folder, item: *Item, attr: Attributes) error{NotSet}!void {
    if (self.kind == .long and !self.fat) {
        var new = item.dos & 0x02;
        if (attr.read_only) new |= 1;
        if (attr.global) new |= 4;
        if (!attr.archived) new |= 0x20;
        if (attr.fifo) new |= files.Entry.FIFO;
        if (attr.directory) new |= files.Entry.PC_DIRECTORY;
        var buf: PathBuffer = undefined;
        const p = self.longPath(item.name, &buf) catch return error.NotSet;
        files.changeEntry(p, self.rights, .{ .what = files.Change.ATTRIBUTES, .attr = new }) catch return error.NotSet;
        item.dos = new;
        item.attr = attr;
        return;
    }
    if (self.fat) {
        var dos = item.dos & ~@as(u8, 0x25);
        if (attr.read_only) dos |= 1;
        if (attr.global) dos |= 4;
        if (attr.archived) dos |= 0x20;
        if (self.kind == .long) {
            var buf: PathBuffer = undefined;
            const p = self.longPath(item.name, &buf) catch return error.NotSet;
            files.changeEntry(p, self.rights, .{ .what = files.Change.ATTRIBUTES, .attr = dos & 0x27 }) catch return error.NotSet;
        } else {
            self.enter() catch return error.NotSet;
            if (tdos.fatdirAttr(self.drive, &pack11(item.name), true, dos, null) != 0) return error.NotSet;
        }
        item.dos = dos;
        item.attr = fromDos(dos);
        return;
    }
    self.enter() catch return error.NotSet;
    // The other attribute bits stay as they are.
    var name11 = item.name11.?;
    for ([_]struct { usize, bool }{
        .{ 0, attr.fifo }, .{ 1, attr.directory }, .{ 8, attr.read_only }, .{ 9, attr.global }, .{ 10, attr.archived },
    }) |bit| name11[bit[0]] = name11[bit[0]] & 0x7F | @as(u8, @intFromBool(bit[1])) << 7;
    var fcb = makeFcb(self.drive, &name11);
    if (sys.fAttrib(&fcb) != 0) return error.NotSet;
    item.name11 = name11;
    item.attr = attr;
}

/// An open file.
pub const File = struct {
    how: union(enum) { handle: files.File, fcb: [36]u8 },
    user: u8,
    /// For an FCB what there is still to read, or has been written. Null: only records are known,
    /// and the last one may have ^Z and more behind the text.
    length: ?u64,

    /// No length in bytes is known, only records.
    pub fn isRecords(self: *const File) bool {
        return self.how == .fcb and self.length == null;
    }

    /// Fills `buf` as far as the file goes; 0 is the end. At least 128 bytes.
    pub fn read(self: *File, buf: []u8) error{ReadError}!usize {
        switch (self.how) {
            .handle => |h| return h.read(buf) catch error.ReadError,
            .fcb => |*fcb| {
                _ = useUser(self.user);
                var n: usize = 0;
                while (buf.len - n >= 128) {
                    if (self.length == 0) break;
                    _ = sys.fDmaOff(buf[n..][0..128]);
                    const answer = sys.fReadSeq(fcb);
                    if (answer == 1 and self.length == null) break;
                    if (answer != 0) return error.ReadError;
                    if (self.length) |*left| {
                        const got = @min(left.*, 128);
                        left.* -= got;
                        n += @intCast(got);
                        if (got < 128) break;
                    } else n += 128;
                }
                return n;
            },
        }
    }

    /// Writes `data`, which is a number of full records, unless it is the last.
    fn write(self: *File, data: []const u8) error{WriteError}!void {
        switch (self.how) {
            .handle => |h| h.write(data) catch return error.WriteError,
            .fcb => |*fcb| {
                _ = useUser(self.user);
                var rest = data;
                while (rest.len != 0) {
                    var record: [128]u8 = @splat(0x1A);
                    const n = @min(rest.len, 128);
                    @memcpy(record[0..n], rest[0..n]);
                    _ = sys.fDmaOff(&record);
                    if (sys.fWriteSeq(fcb) != 0) return error.WriteError;
                    rest = rest[n..];
                }
                if (self.length) |*length| {
                    length.* += data.len;
                    if (data.len % 128 != 0) {
                        std.mem.writeInt(u32, fcb[32..36], std.math.cast(u32, length.*) orelse return error.WriteError, .little);
                        if (sys.tdosSetLen(fcb) != 0) return error.WriteError;
                    }
                }
            },
        }
    }

    pub fn close(self: *File) error{NotClosed}!void {
        switch (self.how) {
            .handle => |h| h.close() catch return error.NotClosed,
            .fcb => |*fcb| {
                _ = useUser(self.user);
                if (sys.fClose(fcb) != 0) return error.NotClosed;
            },
        }
    }
};

/// Opens a file for reading. Others may write it at the same time.
pub fn openFile(self: *const Folder, name: []const u8) error{ NotOpened, NotUnique }!File {
    if (self.kind == .long) {
        var buf: PathBuffer = undefined;
        const p = self.longPath(name, &buf) catch return error.NotOpened;
        const h = files.File.open(p, self.rights, files.Sharing.ALLOW_ALL) catch |err| return if (err == error.NotUnique) error.NotUnique else error.NotOpened;
        return .{ .how = .{ .handle = h }, .user = self.user, .length = null };
    }
    self.enter() catch return error.NotOpened;
    var fcb = self.fcbFor(name);
    fcb[32] = 1; // for reading only
    if (sys.tdosOpenLen(&fcb) == 0) {
        const length = std.mem.readInt(u32, fcb[32..36], .little);
        fcb[12] = 0;
        fcb[14] = 0;
        fcb[32] = 0;
        return .{ .how = .{ .fcb = fcb }, .user = self.user, .length = length };
    }
    fcb = self.fcbFor(name);
    fcb[6] |= 0x80; // for reading only
    if (sys.fOpen(&fcb) != 0) return error.NotOpened;
    return .{ .how = .{ .fcb = fcb }, .user = self.user, .length = null };
}

fn createFile(self: *const Folder, name: []const u8) error{NotCreated}!File {
    if (self.kind == .long) {
        var buf: PathBuffer = undefined;
        const p = self.longPath(name, &buf) catch return error.NotCreated;
        const h = files.File.openToWrite(p, self.rights, files.Sharing.DENY_WRITE, .new) catch return error.NotCreated;
        return .{ .how = .{ .handle = h }, .user = self.user, .length = 0 };
    }
    self.enter() catch return error.NotCreated;
    var fcb = self.fcbFor(name);
    if (sys.tdosMakeLen(&fcb) == 0) return .{ .how = .{ .fcb = fcb }, .user = self.user, .length = 0 };
    fcb = self.fcbFor(name);
    if (sys.fMake(&fcb) != 0) return error.NotCreated;
    return .{ .how = .{ .fcb = fcb }, .user = self.user, .length = null };
}

pub const CopyError = error{ NotCreated, ReadError, WriteError, NotClosed };

/// Copies `from`, which has just been opened, to a new file. There may not be one with this name.
/// `buf` has room for a number of records.
pub fn copyFrom(self: *const Folder, from: *File, name: []const u8, buf: []u8) CopyError!void {
    std.debug.assert(buf.len >= 128 and buf.len % 128 == 0);
    var to = try self.createFile(name);
    copyAll(from, &to, buf) catch |err| {
        to.close() catch {};
        return err;
    };
    return to.close();
}

fn copyAll(from: *File, to: *File, buf: []u8) CopyError!void {
    while (true) {
        const n = try from.read(buf);
        try to.write(buf[0..n]);
        if (n < buf.len) return;
    }
}

/// Looks up the date of a file where `list` didn't get one: on a drive of an older `tdfsd`.
pub fn findDate(self: *const Folder, item: *Item) void {
    if (self.kind != .short or item.date != 0) return;
    self.enter() catch return;
    var e: tdos.FatDirEntry = .{};
    if (tdos.fatdirAttr(self.drive, &pack11(item.name), false, 0, &e) != 0) return;
    item.date = e.fdate;
    item.time = e.ftime;
}

/// Gives the copy `name` the date and time of `item`, where both drives have them. `FATDIR` and the
/// calls with an FCB can't set one. Closing a file that was written sets its date, so this comes last.
pub fn keepDate(self: *const Folder, name: []const u8, item: *const Item) void {
    if (self.kind != .long or item.date == 0) return;
    var buf: PathBuffer = undefined;
    const p = self.longPath(name, &buf) catch return;
    // The copy is complete without it.
    files.changeEntry(p, self.rights, .{ .what = files.Change.WRITTEN, .write_date = item.date, .write_time = item.time }) catch {};
}

/// The length of a file that `list` didn't know: in bytes if the drive can say that, else in full records.
pub fn measure(self: *const Folder, name: []const u8) ?u64 {
    var file = self.openFile(name) catch return null;
    defer file.close() catch {};
    if (file.length) |length| return length;
    if (file.how != .fcb) return null;
    var fcb = self.fcbFor(name);
    if (sys.fSize(&fcb) != 0) return null;
    return @as(u64, std.mem.readInt(u24, fcb[33..36], .little)) * 128;
}

/// Whether files on two drives may be one file: they have the same contents. Two drives can be the
/// same one, as after `MOUNT`, and then deleting the old file before a copy would lose the
/// source. `buf` has room for two records or more.
pub fn maybeSameFile(a: *const Folder, a_item: *const Item, b: *const Folder, b_item: *const Item, buf: []u8) bool {
    if (a.drive == b.drive or a.fat != b.fat or (a.kind == .long) != (b.kind == .long)) return false;
    if (a_item.size != null and b_item.size != null and a_item.size.? != b_item.size.?) return false;
    var one = a.openFile(a_item.name) catch return false;
    defer one.close() catch {};
    var two = b.openFile(b_item.name) catch return false;
    defer two.close() catch {};
    const half = buf.len / 256 * 128;
    while (true) {
        const n = one.read(buf[0..half]) catch return false;
        const m = two.read(buf[half..][0..half]) catch return false;
        if (!std.mem.eql(u8, buf[0..n], buf[half..][0..m])) return false;
        if (n < half) return true;
    }
}
