//! Functions 256 to 261 for programs: files and directories by path, with long names.
//!
//! They work on FAT drives, and on those of a `tdfsd` that knows long names. On other drives
//! they answer -95 (not supported), and a name is never shortened. `docs/TURBODOS_ZIG_FILES.md` describes them for programs,
//! and `src/user/libtdos/files.zig` has the same structures.
//!
//! The rules are those of the calls with an FCB, because the same code applies them: who may
//! open a file, sharing, drives of the session, the current directory. A path has `/` only.
//!
//! What goes to or comes from the program is copied here, when the file system isn't locked.

const std = @import("std");
const builtin = @import("builtin");
const conrdr = if (builtin.is_test) struct {
    const enabled = false;
} else @import("conrdr.zig");
const logon = @import("logon.zig");
const netreq = @import("netreq.zig");
const osntry = @import("osntry.zig");
const vfs = @import("vfs.zig");

pub const OPEN = 256;
pub const READ = 257;
pub const WRITE = 258;
pub const SEEK = 259;
pub const CLOSE = 260;
pub const CONTROL = 261;

/// Operations of `CONTROL`.
pub const TEST_DRIVE = 0;
pub const STAT = 1;
pub const STAT_HANDLE = 2;
pub const READ_DIRECTORY = 3;
pub const DELETE = 4;
pub const RENAME = 5;
pub const MAKE_DIRECTORY = 6;
pub const REMOVE_DIRECTORY = 7;
pub const SET_LENGTH = 8;
pub const CHANGE_ENTRY = 9;
pub const FLUSH = 10;
pub const CHANGE_DIRECTORY = 11;
pub const CURRENT_DIRECTORY = 12;

/// What `TEST_DRIVE` answers.
pub const LONG_NAMES = 0x01;
pub const DIRECTORIES = 0x02;
pub const DOS_ATTRIBUTES = 0x04;
pub const WRITING = 0x08;
pub const USER_AREAS = 0x10;

/// With the sharing vector of `OPEN`.
pub const OPEN_DIRECTORY = 0x100;
pub const OPEN_CREATE = 0x200;
pub const OPEN_EXCLUSIVE = 0x400;
pub const OPEN_TRUNCATE = 0x800;
const ACCESS_WRITE = 0x04;

pub const MAX_PATH = 1023;
const CURRENT_USER = 0xFF;

/// A path of a program. The addresses are 64 bits on every machine.
pub const Path = extern struct {
    address: u64,
    len: u16,
    /// User area, 0xFF: the current one. A FAT drive has only 0.
    user: u8,
    reserved: [5]u8,
};

/// What `STAT`, `STAT_HANDLE` and `READ_DIRECTORY` give. Dates and times as FAT has them.
pub const Entry = extern struct {
    size: u64 = 0,
    /// As FAT has them: 1 read-only, 2 hidden, 4 system (Global), 0x10 directory, 0x20 archive.
    /// Only on server drives: 0x40 FIFO, 0x80 a directory of TurboDOS/PC (`f2`).
    attr: u8 = 0,
    short_len: u8 = 0,
    name_len: u16 = 0,
    write_date: u16 = 0,
    write_time: u16 = 0,
    create_date: u16 = 0,
    create_time: u16 = 0,
    access_date: u16 = 0,
    reserved: [10]u8 = @splat(0),
    /// UTF-8, with a 0 behind them. Empty for a root directory.
    short: [40]u8 = @splat(0),
    name: [768]u8 = @splat(0),
};

/// What `CHANGE_ENTRY` sets. Dates and times as FAT has them.
pub const Change = extern struct {
    /// Which of the others count: 1 the attributes, 2 the last change, 4 the creation,
    /// 8 the last access.
    what: u8,
    attr: u8,
    write_date: u16,
    write_time: u16,
    create_date: u16,
    create_time: u16,
    access_date: u16,
    reserved: [4]u8,
};

/// Read-only, hidden, system and archive, and two more that a FAT drive refuses.
const SETTABLE = 0x27 | vfs.paths.FIFO | vfs.paths.PC_DIRECTORY;

comptime {
    if (@sizeOf(Change) != 16 or @sizeOf(Path) != 16 or @sizeOf(Entry) != 840 or @offsetOf(Entry, "name") != 72)
        @compileError("programs know these structures");
}

/// The numbers of `errno.h`.
const Errno = enum(i32) {
    no_entry = 2,
    io = 5,
    bad_handle = 9,
    access = 13,
    fault = 14,
    busy = 16,
    exists = 17,
    other_device = 18,
    no_device = 19,
    not_directory = 20,
    is_directory = 21,
    invalid = 22,
    too_many_open = 23,
    too_big = 27,
    disk_full = 28,
    read_only_disk = 30,
    name_too_long = 36,
    not_empty = 39,
    not_unique = 76,
    not_supported = 95,

    fn answer(self: Errno) isize {
        return -@as(isize, @backingInt(self));
    }
};

/// `ReadOnly` comes from the FAT code, if there is any.
fn errnoOf(err: (vfs.PathError || error{ReadOnly})) error{ServerAbort}!Errno {
    return switch (err) {
        error.ServerAbort => error.ServerAbort,
        error.NotSupported, error.LocalDriveNotImplemented => .not_supported,
        error.InvalidDrive => .no_device,
        error.NotFound => .no_entry,
        error.NotDirectory => .not_directory,
        error.IsDirectory => .is_directory,
        error.InUse => .busy,
        error.TooManyOpen => .too_many_open,
        error.BadHandle => .bad_handle,
        error.NameTooLong => .name_too_long,
        error.Exists => .exists,
        error.NotEmpty => .not_empty,
        error.NotUnique => .not_unique,
        error.NoAccess => .access,
        error.ReadOnlyDisk, error.ReadOnly => .read_only_disk,
        error.DiskFull => .disk_full,
        error.TooBig => .too_big,
        error.BadName, error.InvalidArgument => .invalid,
        else => .io,
    };
}

/// Negative: what went wrong, as in `errno.h`. An error is the end of the program.
pub fn call(func: usize, a0: usize, a1: usize, a2: usize, mem: osntry.UserMem) error{ Aborted, ServerAbort }!isize {
    if (comptime !vfs.has_handles) return Errno.not_supported.answer();
    // Somebody who has logged off has the log only, and that isn't read with these.
    if (func != CLOSE and logon.hasLoggedOff()) return Errno.access.answer();
    const result = switch (func) {
        OPEN => open(a0, a1, mem),
        READ => return read(a0, a1, a2, mem),
        WRITE => return write(a0, a1, a2, mem),
        SEEK => seek(a0, a1, a2, mem),
        CLOSE => if (handleNumber(a0)) |h| if (vfs.closeHandle(h)) |_| @as(isize, 0) else |e| e else error.BadHandle,
        CONTROL => control(a0, a1, a2, mem),
        else => error.NotSupported,
    };
    return result catch |err| switch (err) {
        error.Fault => Errno.fault.answer(),
        error.Aborted => error.Aborted,
        error.OtherDrive => Errno.other_device.answer(),
        else => |e| (try errnoOf(e)).answer(),
    };
}

const CallError = vfs.PathError || error{ Fault, Aborted, OtherDrive };

/// Null also for a file of the command line (`conrdr`).
fn handleNumber(value: usize) ?u32 {
    const h = std.math.cast(u32, value) orelse return null;
    return if (conrdr.enabled and conrdr.isOwn(h)) null else h;
}

const PathBuffer = [MAX_PATH]u8;

/// Copies a path, and finds out with whose rights it is used.
fn getPath(address: usize, buf: *PathBuffer, mem: osntry.UserMem) CallError!struct { vfs.Asker, []const u8 } {
    var p: Path = undefined;
    if (!mem.copyFromUser(std.mem.asBytes(&p), address)) return error.Fault;
    if (p.len > buf.len) return error.NameTooLong;
    const path = buf[0..p.len];
    const from = std.math.cast(usize, p.address) orelse return error.Fault;
    if (path.len == 0) return error.InvalidArgument;
    if (!mem.copyFromUser(path, from)) return error.Fault;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidArgument;
    return .{ try askerFor(if (p.user == CURRENT_USER) null else p.user, path), path };
}

/// With whose rights a path is used. `area`: the user area that it names, if any.
pub fn askerFor(area: ?u8, path: []const u8) vfs.PathError!vfs.Asker {
    const s = try netreq.currentSession();
    var asker: vfs.Asker = .{ .user = s.user, .compat = s.compat };
    const user = area orelse return asker;
    if (user > 31) return error.InvalidArgument;
    if (try vfs.hasUserAreas(path)) {
        if (user != s.user and !s.mayUseArea(user)) return error.NoAccess;
        asker.user = user;
    } else if (user != 0) {
        return error.InvalidArgument;
    } else if (s.mayUseArea(0)) {
        // As `COPY` with `0B:`, for those who may go to user 0. Others keep their own rights.
        asker.user = 0;
    }
    return asker;
}

noinline fn open(a0: usize, flags: usize, mem: osntry.UserMem) CallError!isize {
    var buf: PathBuffer = undefined;
    const asker, const path = try getPath(a0, &buf, mem);
    if (flags & ~@as(usize, 0xFF | OPEN_DIRECTORY | OPEN_CREATE | OPEN_EXCLUSIVE | OPEN_TRUNCATE) != 0) return error.InvalidArgument;
    const options: vfs.paths.OpenOptions = .{
        .directory = flags & OPEN_DIRECTORY != 0,
        .create = flags & OPEN_CREATE != 0,
        .exclusive = flags & OPEN_EXCLUSIVE != 0,
        .truncate = flags & OPEN_TRUNCATE != 0,
    };
    const to_write = flags & ACCESS_WRITE != 0;
    if (options.directory and (to_write or options.create or options.truncate)) return error.IsDirectory;
    if (options.exclusive and !options.create or options.truncate and !to_write) return error.InvalidArgument;
    return try vfs.openPath(asker, path, @truncate(flags), options);
}

/// A sector at a time. What was read before an error counts; the next call finds the error.
noinline fn read(a0: usize, address: usize, len: usize, mem: osntry.UserMem) error{ Aborted, ServerAbort }!isize {
    const h = handleNumber(a0) orelse return Errno.bad_handle.answer();
    if (len > std.math.maxInt(isize)) return Errno.invalid.answer();
    if (len > 0 and !mem.isValidUserRange(address, len)) return Errno.fault.answer();
    var sector: [512]u8 = undefined;
    var done: usize = 0;
    while (true) {
        // With nothing to read this still checks the handle.
        const n = vfs.readHandle(h, sector[0..@min(sector.len, len - done)]) catch |err| {
            const errno = try errnoOf(err);
            return if (done > 0) @intCast(done) else errno.answer();
        };
        if (n == 0) return @intCast(done);
        if (!mem.copyToUser(address + done, sector[0..n])) return Errno.fault.answer();
        done += n;
        if (done == len) return @intCast(done);
        osntry.checkAbort() catch return error.Aborted;
    }
}

/// As `read`. A gap between the end of the file and the position becomes zeros.
noinline fn write(a0: usize, address: usize, len: usize, mem: osntry.UserMem) error{ Aborted, ServerAbort }!isize {
    const h = handleNumber(a0) orelse return Errno.bad_handle.answer();
    if (len > std.math.maxInt(isize)) return Errno.invalid.answer();
    if (len > 0 and !mem.isValidUserRange(address, len)) return Errno.fault.answer();
    var sector: [512]u8 = undefined;
    var done: usize = 0;
    while (true) {
        const piece = sector[0..@min(sector.len, len - done)];
        if (!mem.copyFromUser(piece, address + done)) return if (done > 0) @intCast(done) else Errno.fault.answer();
        done += vfs.writeHandle(h, piece) catch |err| {
            const errno = try errnoOf(err);
            return if (done > 0) @intCast(done) else errno.answer();
        };
        if (done == len) return @intCast(done);
        osntry.checkAbort() catch return error.Aborted;
    }
}

/// `address`: the offset (64 bits), and the new position goes back there.
fn seek(a0: usize, address: usize, from: usize, mem: osntry.UserMem) CallError!isize {
    const h = handleNumber(a0) orelse return error.BadHandle;
    if (from > 2) return error.InvalidArgument;
    var offset: i64 = undefined;
    if (!mem.copyFromUser(std.mem.asBytes(&offset), address)) return error.Fault;
    offset = (try vfs.seekHandle(h, offset, @fromBackingInt(@intCast(from)))) orelse return error.InvalidArgument;
    return if (mem.copyToUser(address, std.mem.asBytes(&offset))) 0 else error.Fault;
}

noinline fn control(operation: usize, a1: usize, a2: usize, mem: osntry.UserMem) CallError!isize {
    switch (operation) {
        TEST_DRIVE => {
            const drive = try vfs.testHandles(std.math.cast(u8, a1) orelse return error.InvalidDrive);
            return LONG_NAMES | DIRECTORIES | DOS_ATTRIBUTES | WRITING | @as(isize, if (drive.user_areas) USER_AREAS else 0);
        },
        DELETE, MAKE_DIRECTORY, REMOVE_DIRECTORY, CHANGE_ENTRY, CHANGE_DIRECTORY => try changeOne(operation, a1, a2, mem),
        RENAME => try rename(a1, a2, mem),
        SET_LENGTH => {
            const h = handleNumber(a1) orelse return error.BadHandle;
            var length: u64 = undefined;
            if (!mem.copyFromUser(std.mem.asBytes(&length), a2)) return error.Fault;
            while (!try vfs.setHandleLength(h, length)) osntry.checkAbort() catch return error.Aborted;
        },
        FLUSH => try vfs.flushHandle(handleNumber(a1) orelse return error.BadHandle),
        CURRENT_DIRECTORY => return currentDirectory(a1, a2, mem),
        STAT, STAT_HANDLE, READ_DIRECTORY => {
            var entry: Entry = .{};
            if (!try describe(operation, a1, &entry, mem)) return 0;
            if (!mem.copyToUser(a2, std.mem.asBytes(&entry))) return error.Fault;
            return @intFromBool(operation == READ_DIRECTORY);
        },
        else => return error.InvalidArgument,
    }
    return 0;
}

/// `address`: a *path* that says where the text goes, and how long it may be.
noinline fn currentDirectory(drive: usize, address: usize, mem: osntry.UserMem) CallError!isize {
    var p: Path = undefined;
    if (!mem.copyFromUser(std.mem.asBytes(&p), address)) return error.Fault;
    const to = std.math.cast(usize, p.address) orelse return error.Fault;
    var buf: PathBuffer = undefined;
    const room = buf[0..@min(p.len, buf.len)];
    const path = try vfs.currentDirectoryPath(std.math.cast(u8, drive) orelse return error.InvalidDrive, room);
    return if (mem.copyToUser(to, path)) @intCast(path.len) else error.Fault;
}

noinline fn changeOne(operation: usize, a1: usize, a2: usize, mem: osntry.UserMem) CallError!void {
    var buf: PathBuffer = undefined;
    const asker, const path = try getPath(a1, &buf, mem);
    switch (operation) {
        DELETE => try vfs.deletePath(asker, path),
        MAKE_DIRECTORY => try vfs.makeDirectoryPath(asker, path),
        REMOVE_DIRECTORY => try vfs.deleteDirectoryPath(asker, path),
        CHANGE_DIRECTORY => try vfs.changeDirectoryPath(path),
        else => {
            var c: Change = undefined;
            if (!mem.copyFromUser(std.mem.asBytes(&c), a2)) return error.Fault;
            if (c.what & ~@as(u8, 0x0F) != 0 or c.what & 1 != 0 and c.attr & ~@as(u8, SETTABLE) != 0) return error.InvalidArgument;
            try vfs.changePath(asker, path, .{
                .attr = if (c.what & 1 != 0) c.attr else null,
                .written = if (c.what & 2 != 0) try dateTime(c.write_date, c.write_time) else null,
                .created = if (c.what & 4 != 0) try dateTime(c.create_date, c.create_time) else null,
                .accessed = if (c.what & 8 != 0) (try dateTime(c.access_date, 0)).date else null,
            });
        },
    }
}

/// A date that FAT can have, or 0 for none.
fn dateTime(date: u16, time: u16) error{InvalidArgument}!vfs.paths.DosDateTime {
    const day = date & 0x1F;
    const month = date >> 5 & 0x0F;
    const date_ok = date == 0 or day >= 1 and month >= 1 and month <= 12;
    if (!date_ok or time >> 11 > 23 or time >> 5 & 0x3F > 59 or time & 0x1F > 29) return error.InvalidArgument;
    return .{ .date = date, .time = time };
}

noinline fn rename(a1: usize, a2: usize, mem: osntry.UserMem) CallError!void {
    var old_buf: PathBuffer = undefined;
    var new_buf: PathBuffer = undefined;
    const asker, const old = try getPath(a1, &old_buf, mem);
    const new_asker, const new = try getPath(a2, &new_buf, mem);
    try vfs.renamePath(asker, old, new_asker, new);
}

/// False: there are no more entries.
noinline fn describe(operation: usize, a1: usize, out: *Entry, mem: osntry.UserMem) CallError!bool {
    const names: vfs.paths.NameBuffer = .{ .short = out.short[0..vfs.paths.MAX_SHORT_UTF8], .name = out.name[0..vfs.paths.MAX_NAME_UTF8] };
    const e = if (operation == STAT)
        try statPath(a1, names, mem)
    else blk: {
        const h = handleNumber(a1) orelse return error.BadHandle;
        if (operation == STAT_HANDLE) break :blk try vfs.statHandle(h, names);
        break :blk (try vfs.readDirectory(h, names)) orelse return false;
    };
    out.size = e.size;
    out.attr = e.attr;
    out.short_len = @intCast(e.short_len);
    out.name_len = @intCast(e.name_len);
    out.write_date = e.write_date;
    out.write_time = e.write_time;
    out.create_date = e.create_date;
    out.create_time = e.create_time;
    out.access_date = e.access_date;
    return true;
}

noinline fn statPath(address: usize, names: vfs.paths.NameBuffer, mem: osntry.UserMem) CallError!vfs.paths.PathEntry {
    var buf: PathBuffer = undefined;
    const asker, const path = try getPath(address, &buf, mem);
    return try vfs.stat(asker, path, names);
}
