//! What the calls with paths and handles have in common on FAT drives (`fat_fs`) and on
//! those of a server (`longname`).

const names = @import("fat_names.zig");

/// As FAT has them.
pub const DosDateTime = struct {
    date: u16,
    time: u16,
};

/// The attribute of a directory.
const DIRECTORY = 0x10;

pub const PathError = error{
    NotFound,
    NotDirectory,
    IsDirectory,
    /// Another session has the file open, or has locked the drive.
    InUse,
    TooManyOpen,
    BadHandle,
    /// There is a file or directory with this name.
    Exists,
    NotEmpty,
    /// A read-only file, or a user who may only read here.
    NoAccess,
    ReadOnlyDisk,
    DiskFull,
    TooBig,
    /// On a server drive: the name fits two files that differ in capitals only.
    NotUnique,
} || names.PathError;

/// A file or a directory, as `stat`, `statHandle` and `readDirectory` give it.
pub const PathEntry = struct {
    size: u64 = 0,
    attr: u8 = DIRECTORY,
    write_date: u16 = 0,
    write_time: u16 = 0,
    create_date: u16 = 0,
    create_time: u16 = 0,
    access_date: u16 = 0,
    /// The lengths of the names, 0 for the root directory and where the path ends with
    /// `.` or `..`.
    short_len: usize = 0,
    name_len: usize = 0,
};

pub const MAX_SHORT_UTF8 = names.MAX_SHORT_UTF8;
pub const MAX_NAME_UTF8 = names.MAX_UTF8;

/// Where the names of a `PathEntry` go.
pub const NameBuffer = struct {
    short: *[MAX_SHORT_UTF8]u8,
    name: *[MAX_NAME_UTF8]u8,
};

pub const OpenOptions = struct {
    directory: bool = false,
    /// Make the file if there is none.
    create: bool = false,
    /// With `create`: it is an error if there is one.
    exclusive: bool = false,
    /// Throw away what is in the file.
    truncate: bool = false,
};

pub const SeekFrom = enum { start, position, end };

/// What `changePath` sets. Null: stays as it is.
pub const Change = struct {
    /// Read-only, hidden, system and archive; on a server drive also `FIFO` and `PC_DIRECTORY`.
    attr: ?u8 = null,
    written: ?DosDateTime = null,
    created: ?DosDateTime = null,
    accessed: ?u16 = null,
};

/// Attributes that FAT doesn't have: the file is a FIFO, or the entry of a directory of
/// TurboDOS/PC (`f2` in an FCB).
pub const FIFO = 0x40;
pub const PC_DIRECTORY = 0x80;
