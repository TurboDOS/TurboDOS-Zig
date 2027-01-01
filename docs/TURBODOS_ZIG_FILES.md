# Files and directories by path, with long names

Functions 256 to 261 open files and directories by their path, such as
`B:/Letters/To the bank.txt`, and work with a handle instead of an FCB. They are step 3 of the
plan for long file names. **So far they read, on FAT drives** (`VFS_FAT32`). Writing, `tdfsd`
drives, user areas in the path and the commands (`DIR`, `COPY`, ...) come in later steps; until
then the commands show and take short names, as before.

Programs in Zig use `files` in `libtdos` (`src/user/libtdos/files.zig`):

```zig
const files = @import("libtdos").files;

const file = try files.File.open("B:/Letters/To the bank.txt", null, files.Sharing.ALLOW_ALL);
defer file.close() catch {};
const n = try file.read(&buf); // fewer bytes than asked for: the end

var entry: files.Entry = .{};
const dir = try files.Directory.open("B:/Letters", null);
while (try dir.next(&entry)) show(entry.longName(), entry.shortName(), entry.size);
try dir.close();
```

## Paths

- UTF-8, with an optional drive, and `/` only. Without a drive it is the current one, and
  without a `/` at the start the current directory. `.` and `..` work.
- A path has at most 1,023 bytes, a name at most 255 characters (units of UTF-16).
- A name is first compared with the long names exactly, then without regard to capitals, then
  with the short names. So `LETTER~1` finds `Letters and more`. Spaces and periods at the end
  of a name don't count, as on Windows.
- `\`, `:`, `*`, `?`, `"`, `<`, `>`, `|` and control characters in a name are an error (-22).
- A name is never shortened. What doesn't exist isn't found.

## The calls

An answer below 0 is an error, the negative number of `errno.h`.

| Function | Arguments | Answer |
|---|---|---|
| 256 open | address of a *path*; sharing vector, + 0x100 for a directory | the handle |
| 257 read | handle; address; length | bytes read, 0 at the end |
| 258 write | | -95, so far |
| 259 seek | handle; address of a 64-bit offset; 0 from the start, 1 from here, 2 from the end | 0, and the new position is in place of the offset |
| 260 close | handle | 0 |
| 261 control | operation, and two more | see below |

| Operation of 261 | Arguments | Answer |
|---|---|---|
| 0 test a drive | drive, 0 is A | bits: 1 long names, 2 directories, 4 DOS attributes; -95: no such calls on this drive |
| 1 describe a path | address of a *path*; address of an *entry* | 0 |
| 2 describe a handle | handle; address of an *entry* | 0 |
| 3 next entry of a directory | handle; address of an *entry* | 1, or 0 when there are no more |

A program should test the drive first, and use the calls with an FCB where it gets -95.

The sharing vector is that of T-function 44 (8086 Programmer's Guide, chapter 2, "File
Sharing"): 0x40 doesn't let others write, 0x80 doesn't let them read. Write access (0x04) is
refused so far.

A directory gives its entries in the order of the disk, without `.`, `..` and the volume
label. Function 259 with offset 0 from the start begins again; other positions are an error.

### A path, 16 bytes

| Offset | Size | |
|---|---|---|
| 0 | 8 | address of the text, also 8 bytes on RV32 |
| 8 | 2 | its length; no 0 is needed at the end |
| 10 | 1 | user area, or 0xFF for the current one |
| 11 | 5 | 0 |

FAT drives have no user areas: 1 to 31 are an error. With 0, a user who may go to user area 0
gets the rights of it, as `COPY` does with `0B:`.

### An entry, 840 bytes

| Offset | Size | |
|---|---|---|
| 0 | 8 | size in bytes |
| 8 | 1 | attributes: 1 read-only, 2 hidden, 4 system (Global), 0x10 directory, 0x20 archive |
| 9 | 1 | length of the short name |
| 10 | 2 | length of the name |
| 12 | 2, 2 | date and time of the last change, as FAT has them |
| 16 | 2, 2 | date and time of creation |
| 20 | 2 | date of the last access |
| 22 | 10 | 0 |
| 32 | 40 | short name, `LETTER~1.TXT`, in UTF-8 and with a 0 at the end |
| 72 | 768 | name, in UTF-8 and with a 0 at the end; empty for a root directory and a path that ends with `.` or `..` |

A file without a long name has the short one in both places. Lower case that Windows keeps in
two bits of the entry (`readme.txt`) is in the long name only.

### Errors

| | |
|---|---|
| -2 | no such file or directory |
| -5 | disk error, or another medium is in the drive |
| -9 | no such handle, or not in this session |
| -13 | nobody is logged on any more |
| -14 | a bad address |
| -16 | another session has the file, or has locked the drive |
| -19 | no such drive |
| -20, -21 | not a directory; a directory |
| -22 | a bad name, option or position |
| -23 | too many open files |
| -36 | the path or a name is too long |
| -95 | not on this drive, or not yet |

## Together with the older calls

- The code that opens a file with an FCB also opens it here, so the same rules hold: what
  another session has opened for itself can't be read, `DELETE` and `RENAME` are refused for a
  file that is open, and a user other than 0 gets Global files only.
- Programs with FCBs still see every file, by its short name.
- A directory that somebody reads can't be removed, and its drive can't be locked.
- Handles belong to the session, aren't reused quickly, and are closed when the program ends.
- There are 64 open files on all FAT drives together, FCBs and handles (before: 32).

## Long names on the disk

As in Microsoft's FAT specification, version 1.03: up to 20 entries of 13 characters before
the short one, with its checksum. A long name whose parts are missing, out of order or don't
fit the checksum is ignored, and the file has its short name. Such names are left by systems
that don't know them. Short names are read in code page 437.

`src/kernel/fs/fat_names.zig` has the names, `src/kernel/fs/fat_fs.zig` the files,
`src/kernel/filecall.zig` the calls. The tables for capitals are those of Zig's standard
library (`std.os.windows.nls`).

## Test

```sh
TDFSD_BIN=/path/to/tdfsd python3 tests/run_files.py            # needs mtools and dosfstools
```

It makes FAT32, FAT16 and FAT12 disks with long names, damages some, and runs `FILETST` on
them.
