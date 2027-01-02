//! Functions 256 to 261: files and directories by path, with long names, on FAT
//! drives and those of a `tdfsd` that knows them. See `docs/TURBODOS_ZIG_FILES.md`.
//!
//! A path is UTF-8, such as `B:/Letters/To the bank.txt`, with `/` only. What a program
//! leaves open is closed when it ends.

const std = @import("std");
const sys = @import("sys.zig");

pub const Error = error{
    NotFound,
    /// The drive can't be read, or its medium has changed.
    IoError,
    BadHandle,
    /// A read-only file, a user who may only read, or one who has logged off.
    NoAccess,
    BadAddress,
    /// Another session has the file open, or has locked the drive.
    InUse,
    Exists,
    /// A rename from one drive to another.
    OtherDrive,
    NoDrive,
    NotDirectory,
    IsDirectory,
    /// A bad name or option, or a position before the start.
    Invalid,
    TooManyOpen,
    /// Over 4 GB, less one byte.
    TooBig,
    /// Or a root directory is full.
    DiskFull,
    ReadOnlyDisk,
    NameTooLong,
    NotEmpty,
    /// On a server drive: the name fits two files that differ in capitals only.
    NotUnique,
    /// This drive doesn't have these calls: use the ones with an FCB, and short names.
    NotSupported,
};

/// Turns an answer into an error, if it is one.
fn check(answer: usize) Error!usize {
    const value: isize = @bitCast(answer);
    if (value >= 0) return answer;
    return switch (-value) {
        2 => error.NotFound,
        5 => error.IoError,
        9 => error.BadHandle,
        13 => error.NoAccess,
        14 => error.BadAddress,
        16 => error.InUse,
        17 => error.Exists,
        18 => error.OtherDrive,
        19 => error.NoDrive,
        20 => error.NotDirectory,
        21 => error.IsDirectory,
        23 => error.TooManyOpen,
        27 => error.TooBig,
        28 => error.DiskFull,
        30 => error.ReadOnlyDisk,
        36 => error.NameTooLong,
        39 => error.NotEmpty,
        76 => error.NotUnique,
        95 => error.NotSupported,
        else => error.Invalid,
    };
}

/// `Path` in `src/kernel/filecall.zig`.
const Path = extern struct {
    address: u64,
    len: u16,
    user: u8,
    reserved: [5]u8 = @splat(0),

    fn init(path: []const u8, user: ?u8) Error!Path {
        const len = std.math.cast(u16, path.len) orelse return error.NameTooLong;
        return .{ .address = @intFromPtr(path.ptr), .len = len, .user = user orelse 0xFF };
    }
};

/// `Entry` in `src/kernel/filecall.zig`.
pub const Entry = extern struct {
    size: u64 = 0,
    /// As FAT has them, and on a server drive `FIFO` and `PC_DIRECTORY`.
    attr: u8 = 0,
    short_len: u8 = 0,
    name_len: u16 = 0,
    write_date: u16 = 0,
    write_time: u16 = 0,
    create_date: u16 = 0,
    create_time: u16 = 0,
    access_date: u16 = 0,
    reserved: [10]u8 = @splat(0),
    short: [40]u8 = @splat(0),
    name: [768]u8 = @splat(0),

    pub const FIFO: u8 = 0x40;
    pub const PC_DIRECTORY: u8 = 0x80;

    /// Empty for a root directory.
    pub fn longName(self: *const Entry) []const u8 {
        return self.name[0..self.name_len];
    }

    /// The name for programs that know 8.3 names only.
    pub fn shortName(self: *const Entry) []const u8 {
        return self.short[0..self.short_len];
    }

    pub fn isDirectory(self: *const Entry) bool {
        return self.attr & 0x10 != 0;
    }
};

pub const LONG_NAMES: usize = 0x01;
pub const DIRECTORIES: usize = 0x02;
pub const DOS_ATTRIBUTES: usize = 0x04;
pub const WRITING: usize = 0x08;
/// The users 1 to 31 have files of their own, and no directories.
pub const USER_AREAS: usize = 0x10;

/// What these calls can do on drive 0 (A) to 15, in the bits above.
pub fn testDrive(drive: u8) Error!usize {
    return check(sys.ecall(261, 0, drive, 0));
}

/// `user`: the user area, null for the current one.
pub fn stat(path: []const u8, user: ?u8, entry: *Entry) Error!void {
    const p = try Path.init(path, user);
    _ = try check(sys.ecall(261, 1, @intFromPtr(&p), @intFromPtr(entry)));
}

/// Deletes a file that nobody has open.
pub fn delete(path: []const u8, user: ?u8) Error!void {
    const p = try Path.init(path, user);
    _ = try check(sys.ecall(261, 4, @intFromPtr(&p), 0));
}

/// Gives a file or directory another name, also in another directory of the drive. It doesn't
/// replace a file.
pub fn rename(old: []const u8, new: []const u8, user: ?u8) Error!void {
    const from = try Path.init(old, user);
    const to = try Path.init(new, user);
    _ = try check(sys.ecall(261, 5, @intFromPtr(&from), @intFromPtr(&to)));
}

/// The current directory of a drive is from now on this one.
pub fn changeDirectory(path: []const u8) Error!void {
    const p = try Path.init(path, null);
    _ = try check(sys.ecall(261, 11, @intFromPtr(&p), 0));
}

/// The current directory of drive 0 (A) to 15, such as `/Letters/Very old ones`.
pub fn currentDirectory(drive: u8, buf: []u8) Error![]const u8 {
    const p = try Path.init(buf[0..@min(buf.len, std.math.maxInt(u16))], null);
    return buf[0..try check(sys.ecall(261, 12, drive, @intFromPtr(&p)))];
}

pub fn makeDirectory(path: []const u8, user: ?u8) Error!void {
    const p = try Path.init(path, user);
    _ = try check(sys.ecall(261, 6, @intFromPtr(&p), 0));
}

pub fn removeDirectory(path: []const u8, user: ?u8) Error!void {
    const p = try Path.init(path, user);
    _ = try check(sys.ecall(261, 7, @intFromPtr(&p), 0));
}

/// `Change` in `src/kernel/filecall.zig`.
pub const Change = extern struct {
    what: u8 = 0,
    attr: u8 = 0,
    write_date: u16 = 0,
    write_time: u16 = 0,
    create_date: u16 = 0,
    create_time: u16 = 0,
    access_date: u16 = 0,
    reserved: [4]u8 = @splat(0),

    pub const ATTRIBUTES: u8 = 1;
    pub const WRITTEN: u8 = 2;
    pub const CREATED: u8 = 4;
    pub const ACCESSED: u8 = 8;
};

/// Sets attributes and dates, those that `change.what` names. Closing a file that was
/// written sets its date, so this comes afterwards.
pub fn changeEntry(path: []const u8, user: ?u8, change: Change) Error!void {
    const p = try Path.init(path, user);
    _ = try check(sys.ecall(261, 9, @intFromPtr(&p), @intFromPtr(&change)));
}

/// What others may do while a file is open, from the sharing vector of T-function 44.
pub const Sharing = struct {
    pub const ALLOW_ALL: u8 = 0;
    pub const DENY_WRITE: u8 = 0x40;
    pub const DENY_READ: u8 = 0x80;
};

pub const Create = enum(usize) {
    /// The file has to be there.
    no = 0,
    if_missing = 0x200,
    /// It must not be there.
    new = 0x600,
    /// An old one is emptied.
    empty = 0xA00,
};

pub const Whence = enum(usize) { start, position, end };

pub const File = struct {
    handle: usize,

    /// Opens a file for reading.
    pub fn open(path: []const u8, user: ?u8, sharing: u8) Error!File {
        const p = try Path.init(path, user);
        return .{ .handle = try check(sys.ecall(256, @intFromPtr(&p), sharing, 0)) };
    }

    /// Opens a file for reading and writing.
    pub fn openToWrite(path: []const u8, user: ?u8, sharing: u8, create: Create) Error!File {
        const p = try Path.init(path, user);
        const flags = @backingInt(create) | 0x05 | @as(usize, sharing);
        return .{ .handle = try check(sys.ecall(256, @intFromPtr(&p), flags, 0)) };
    }

    /// Writes all of it, or else this is an error. What fitted is in the file then.
    pub fn write(self: File, data: []const u8) Error!void {
        var done: usize = 0;
        while (done < data.len) done += try check(sys.ecall(258, self.handle, @intFromPtr(data.ptr) + done, data.len - done));
    }

    /// Cuts the file off, or fills it up with zeros.
    pub fn setLength(self: File, length: u64) Error!void {
        _ = try check(sys.ecall(261, 8, self.handle, @intFromPtr(&length)));
    }

    /// What was written is on the disk afterwards. Closing does that too.
    pub fn flush(self: File) Error!void {
        _ = try check(sys.ecall(261, 10, self.handle, 0));
    }

    /// Less than asked for, or 0, is the end of the file.
    pub fn read(self: File, buf: []u8) Error!usize {
        return check(sys.ecall(257, self.handle, @intFromPtr(buf.ptr), buf.len));
    }

    /// Returns the new position, which may be past the end.
    pub fn seek(self: File, offset: i64, from: Whence) Error!u64 {
        var position = offset;
        _ = try check(sys.ecall(259, self.handle, @intFromPtr(&position), @backingInt(from)));
        return @intCast(position);
    }

    pub fn stat(self: File, entry: *Entry) Error!void {
        _ = try check(sys.ecall(261, 2, self.handle, @intFromPtr(entry)));
    }

    pub fn close(self: File) Error!void {
        _ = try check(sys.ecall(260, self.handle, 0, 0));
    }
};

pub const Directory = struct {
    handle: usize,

    pub fn open(path: []const u8, user: ?u8) Error!Directory {
        const p = try Path.init(path, user);
        return .{ .handle = try check(sys.ecall(256, @intFromPtr(&p), 0x100, 0)) };
    }

    /// False: there are no more. In the order of the disk, without `.` and `..`.
    pub fn next(self: Directory, entry: *Entry) Error!bool {
        return try check(sys.ecall(261, 3, self.handle, @intFromPtr(entry))) != 0;
    }

    pub fn rewind(self: Directory) Error!void {
        _ = try (File{ .handle = self.handle }).seek(0, .start);
    }

    pub fn close(self: Directory) Error!void {
        try (File{ .handle = self.handle }).close();
    }
};

comptime {
    if (@sizeOf(Change) != 16 or @sizeOf(Path) != 16 or @sizeOf(Entry) != 840 or @offsetOf(Entry, "name") != 72)
        @compileError("the kernel knows these structures");
}
