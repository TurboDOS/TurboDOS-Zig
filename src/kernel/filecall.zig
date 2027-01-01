//! Functions 256 to 261 for programs: files and directories by path, with long names.
//!
//! They work on FAT drives, for reading. On other drives they answer -95 (not supported),
//! and a name is never shortened. `docs/TURBODOS_ZIG_FILES.md` describes them for programs,
//! and `src/user/libtdos/files.zig` has the same structures.
//!
//! The rules are those of the calls with an FCB, because the same code applies them: who may
//! open a file, sharing, drives of the session, the current directory. A path has `/` only.
//!
//! What goes to or comes from the program is copied here, when the file system isn't locked.

const std = @import("std");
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

/// What `TEST_DRIVE` answers. Writing and user areas get a bit when they come.
pub const LONG_NAMES = 0x01;
pub const DIRECTORIES = 0x02;
pub const DOS_ATTRIBUTES = 0x04;

/// With the sharing vector of `OPEN`.
pub const OPEN_DIRECTORY = 0x100;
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

comptime {
    if (@sizeOf(Path) != 16 or @sizeOf(Entry) != 840 or @offsetOf(Entry, "name") != 72)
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
    no_device = 19,
    not_directory = 20,
    is_directory = 21,
    invalid = 22,
    too_many_open = 23,
    name_too_long = 36,
    not_supported = 95,

    fn answer(self: Errno) isize {
        return -@as(isize, @backingInt(self));
    }
};

fn errnoOf(err: vfs.PathError) error{ServerAbort}!Errno {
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
        SEEK => seek(a0, a1, a2, mem),
        CLOSE => if (handleNumber(a0)) |h| if (vfs.closeHandle(h)) |_| @as(isize, 0) else |e| e else error.BadHandle,
        CONTROL => control(a0, a1, a2, mem),
        else => error.NotSupported,
    };
    return result catch |err| switch (err) {
        error.Fault => Errno.fault.answer(),
        else => |e| (try errnoOf(e)).answer(),
    };
}

const CallError = vfs.PathError || error{Fault};

fn handleNumber(value: usize) ?u32 {
    return std.math.cast(u32, value);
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
    const s = try netreq.currentSession();
    var asker: vfs.Asker = .{ .user = s.user, .compat = s.compat };
    switch (p.user) {
        CURRENT_USER => {},
        // As `COPY` with `0B:`, for those who may go to user 0. Others keep their own rights.
        0 => if (s.mayUseArea(0)) {
            asker.user = 0;
        },
        else => return error.InvalidArgument,
    }
    return .{ asker, path };
}

noinline fn open(a0: usize, flags: usize, mem: osntry.UserMem) CallError!isize {
    var buf: PathBuffer = undefined;
    const asker, const path = try getPath(a0, &buf, mem);
    if (flags & ~@as(usize, 0xFF | OPEN_DIRECTORY) != 0) return error.InvalidArgument;
    const directory = flags & OPEN_DIRECTORY != 0;
    if (flags & ACCESS_WRITE != 0) return if (directory) error.IsDirectory else error.NotSupported;
    return try vfs.openPath(asker, path, @truncate(flags), directory);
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
            try vfs.testHandles(std.math.cast(u8, a1) orelse return error.InvalidDrive);
            return LONG_NAMES | DIRECTORIES | DOS_ATTRIBUTES;
        },
        STAT, STAT_HANDLE, READ_DIRECTORY => {
            var entry: Entry = .{};
            if (!try describe(operation, a1, &entry, mem)) return 0;
            if (!mem.copyToUser(a2, std.mem.asBytes(&entry))) return error.Fault;
            return @intFromBool(operation == READ_DIRECTORY);
        },
        else => return error.InvalidArgument,
    }
}

/// False: there are no more entries.
noinline fn describe(operation: usize, a1: usize, out: *Entry, mem: osntry.UserMem) CallError!bool {
    const names: vfs.fat_fs.NameBuffer = .{ .short = out.short[0..vfs.fat_fs.MAX_SHORT_UTF8], .name = out.name[0..vfs.fat_fs.MAX_NAME_UTF8] };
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

noinline fn statPath(address: usize, names: vfs.fat_fs.NameBuffer, mem: osntry.UserMem) CallError!vfs.fat_fs.PathEntry {
    var buf: PathBuffer = undefined;
    const asker, const path = try getPath(address, &buf, mem);
    return try vfs.stat(asker, path, names);
}
