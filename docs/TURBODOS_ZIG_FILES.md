# Files and directories by path, with long names

Functions 256 to 261 open files and directories by their path, such as
`B:/Letters/To the bank.txt`, and work with a handle instead of an FCB. They are steps 3 to 7
of the plan for long file names. **They work on FAT drives** (`VFS_FAT32`), **and on the drives of a
`tdfsd`** that has the module `LONGNAME` (from January 2027 on): see "Drives of a server". On other
drives they answer -95. The commands use them, and C programs through the C library: see below.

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

const new = try files.File.openToWrite("B:/Letters/Reply.txt", null, 0, .new); // an error if there is one
try new.write("Dear bank\r\n");
try new.close();
try files.rename("B:/Letters/Reply.txt", "B:/Letters/Reply to the bank.txt", null);
```

The `null` is the user area: the current one. Where a user types a path, `path.splitUser` takes
the user area off: `1C:/X.TXT` is user area 1 of drive C, and `1:X.TXT` that of the current drive.
`args.unquote` takes the quotes off, and `wildcard` compares a name with `*.txt`: `*` stands for
any characters, `?` for one, `*.*` means all files, and only the long name counts.

## Paths

- UTF-8, with an optional drive, and `/` only. Without a drive it is the current one, and
  without a `/` at the start the current directory. `.` and `..` work.
- A path has at most 1,023 bytes, a name at most 255 characters (units of UTF-16).
- A name is first compared with the long names exactly, then without regard to capitals, then
  with the short names. So `LETTER~1` finds `Letters and more`. Spaces and periods at the end
  of a name don't count, as on Windows.
- `\`, `:`, `*`, `?`, `"`, `<`, `>`, `|` and control characters in a name are an error (-22).
- A name is never shortened. What doesn't exist isn't found.
- A new name keeps its capitals. Periods and spaces at its end are left out, and `.` and `..`
  are an error (-22).

## The calls

An answer below 0 is an error, the negative number of `errno.h`.

| Function | Arguments | Answer |
|---|---|---|
| 256 open | address of a *path*; sharing vector and flags, see below | the handle |
| 257 read | handle; address; length | bytes read, 0 at the end |
| 258 write | handle; address; length | bytes written; fewer if the disk is full or an error came after them |
| 259 seek | handle; address of a 64-bit offset; 0 from the start, 1 from here, 2 from the end | 0, and the new position is in place of the offset |
| 260 close | handle | 0 |
| 261 control | operation, and two more | see below |

| Operation of 261 | Arguments | Answer |
|---|---|---|
| 0 test a drive | drive, 0 is A | bits: 1 long names, 2 directories, 4 DOS attributes, 8 writing; -95: no such calls on this drive |
| 1 describe a path | address of a *path*; address of an *entry* | 0 |
| 2 describe a handle | handle; address of an *entry* | 0 |
| 3 next entry of a directory | handle; address of an *entry* | 1, or 0 when there are no more |
| 4 delete a file | address of a *path* | 0 |
| 5 rename or move a file or directory | address of the old *path*; address of the new *path* | 0 |
| 6 make a directory | address of a *path* | 0 |
| 7 remove an empty directory | address of a *path* | 0 |
| 8 set the length of a file | handle; address of the length, 64 bits | 0 |
| 9 change attributes, dates and times | address of a *path*; address of a *change* | 0 |
| 10 write what is in memory to the disk | handle | 0 |
| 11 change the current directory of a drive | address of a *path* | 0 |
| 12 get the current directory | drive, 0 is A; address of a *path*: where the text goes, and how much room there is | the length of the text, such as `/Letters/Very old ones`; -36: too little room |

A program should test the drive first, and use the calls with an FCB where it gets -95.

The sharing vector is that of T-function 44 (8086 Programmer's Guide, chapter 2, "File
Sharing"), in the low byte: 0x04 is write access, 0x40 doesn't let others write, 0x80 doesn't
let them read. The flags are added to it:

| Flag of 256 | |
|---|---|
| 0x100 | open a directory, to read its entries |
| 0x200 | make the file if there is none |
| 0x400 | with 0x200: an error (-17) if there is one |
| 0x800 | with write access: throw away what is in the file |

A directory gives its entries in the order of the disk, without `.`, `..` and the volume
label. Function 259 with offset 0 from the start begins again; other positions are an error.

### Writing

- **Delete** is refused (-16) for a file that another session has open, or that has a handle in
  the program's own session. An FCB of its own session is closed, as with function 19. So a
  do-file can delete itself.
- **Rename** never replaces a file (-17). It moves within a drive; to another drive it is -18,
  and the program copies. Changing capitals only is fine. A file that only this session has
  open can be renamed, and stays open.
- **The length** of a file on a FAT drive is at most 4 GB, less one byte. What lies between the old end and a
  position behind it, or a greater length, is filled with zeros. A long gap takes time, and
  Ctrl-C ends it.
- **The disk is right** after a close, a flush and each operation that changes a name. If the
  machine stops in the middle of a rename that needs a new place in the directory, the file can
  have both names, but not none.
- **The rights** are those of an FCB, and a little stricter than `FATDIR`: only a user who has
  the rights of user area 0 may make, delete, rename or change anything.
- A read-only file can't be written or deleted (-13). It can be renamed.

### A path, 16 bytes

| Offset | Size | |
|---|---|---|
| 0 | 8 | address of the text, also 8 bytes on RV32 |
| 8 | 2 | its length; no 0 is needed at the end |
| 10 | 1 | user area, or 0xFF for the current one |
| 11 | 5 | 0 |

FAT drives have no user areas: 1 to 31 are an error. With 0, a user who may go to user area 0
gets the rights of it, as `COPY` does with `0B:`. On a server drive it is the user area, and -13
if this user may not go there.

### An entry, 840 bytes

| Offset | Size | |
|---|---|---|
| 0 | 8 | size in bytes |
| 8 | 1 | attributes: 1 read-only, 2 hidden, 4 system (Global), 0x10 directory, 0x20 archive; on a server drive also 0x40 FIFO and 0x80 `f2`, a directory of TurboDOS/PC |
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

### A change, 16 bytes

| Offset | Size | |
|---|---|---|
| 0 | 1 | which of the others count: 1 attributes, 2 last change, 4 creation, 8 last access |
| 1 | 1 | attributes: 1 read-only, 2 hidden, 4 system (Global), 0x20 archive; on a server drive also 0x40 and 0x80 |
| 2 | 2, 2 | date and time of the last change, as FAT has them |
| 6 | 2, 2 | date and time of creation |
| 10 | 2 | date of the last access |
| 12 | 4 | 0 |

### Errors

| | |
|---|---|
| -2 | no such file or directory |
| -5 | disk error, or another medium is in the drive |
| -9 | no such handle, not in this session, or not opened for this |
| -13 | a read-only file, a user who may not change this, or nobody is logged on any more |
| -14 | a bad address |
| -16 | another session has the file, or has locked the drive or a record; to delete: it has a handle |
| -17 | there is one with this name |
| -18 | the new name is on another drive |
| -19 | no such drive |
| -20, -21 | not a directory; a directory |
| -22 | a bad name, option or position |
| -23 | too many open files |
| -27 | over 4 GB |
| -28 | the disk or the root directory of a FAT12 or FAT16 disk is full |
| -30 | the disk or the drive is read-only |
| -36 | the path or a name is too long |
| -39 | the directory isn't empty |
| -76 | on a server drive: the name fits two files that differ in capitals only |
| -95 | not on this drive |

## Together with the older calls

- The code that opens a file with an FCB also opens it here, so the same rules hold: what
  another session has opened for itself can't be read, `DELETE` and `RENAME` are refused for a
  file that is open, and a user other than 0 gets Global files only.
- Programs with FCBs still see every file, by its short name.
- **When an old program saves,** it deletes the file or renames it to `.BAK`, and gives a new one
  its short name. If a name that has just gone comes back in the same directory within 15
  seconds, the file gets its long name back, as on Windows. The last four names are kept.
- A directory that somebody reads can't be removed, and its drive can't be locked.
- Handles belong to the session, aren't reused quickly, and are closed when the program ends.
- There are 64 open files on all FAT drives together, FCBs and handles (before: 32). Server drives
  have 64 handles more.

## Drives of a server

The answer of operation 0 has the bit 0x10 there: the drive has user areas. What is different from
a FAT drive:

- **User area 0 has directories, 1 to 31 have none.** The path `X.TXT` of user area 3 is a file
  of that user. A file that isn't there is looked for in user area 0, to read it if it is Global.
  A user without the rights of user area 0 can't make or remove directories. The directories 1
  to 31, in which `tdfsd` keeps the user areas, aren't shown in the root.
- **Capitals count on Linux.** A file is found as the name is written, and then without regard to
  capitals. If that fits two files, the answer is -76.
- **Short names** are calculated by `tdfsd`, such as `TH~71T37.TXT`, and are never stored. A path may
  have them. Programs with FCBs find such files only if the drive has `long` in the settings of `tdfsd`.
- A file can be larger than 4 GB. Dates of creation and of the last access are 0, and a date of
  creation can't be set.
- Archive (0x20) is set for a file that is **not** archived, as on a FAT drive. In an FCB it is the
  other way round.
- After a restart of the server open files and directories that are being read go on.
- A listing shows the directory as it was when it was opened.
- When the server doesn't answer, the system asks the user ("Not Ready"), as with an FCB.

`src/kernel/fs/longname.zig` sends the messages, which `docs/link-protocol.md` of `tdfsd` describes.

## Long names on the disk

As in Microsoft's FAT specification, version 1.03: up to 20 entries of 13 characters before
the short one, with its checksum. A long name whose parts are missing, out of order or don't
fit the checksum is ignored, and the file has its short name. Such names are left by systems
that don't know them. Short names are read in code page 437.

A new file gets its short name as on Windows:

- A name that fits 8.3 in capitals has no long name. If all letters of the name, or of the
  extension, are small (`readme.txt`), two bits of the entry say so. `ReadMe.txt` has a long
  name as well, and the short name `README.TXT`.
- Others get the first six characters, `~` and the first free number: `LETTER~1.TXT`. With
  higher numbers fewer characters stay: `LETTE~10.TXT`. What a short name can't have becomes
  `_`, spaces and all periods but the last are left out.
- Letters such as `Ä` become `_` too. Windows writes them in its code page, but an FCB has only
  7 bits for a character, so old programs couldn't open such a file.

The current directory has a short path and a long one. Programs with `FATDIR` and the prompt get
the short one, which can have 63 characters. Operation 11 refuses a directory (-36) whose short
path doesn't fit.

Not there yet: locks by handle, and a rename that replaces the old file.

## The commands

`DIR`, `COPY`, `DELETE`, `RENAME`, `SET`, `SHOW`, `TYPE`, `DUMP`, `CD`, `MKDIR` and `RMDIR` take and
show long names on FAT drives and on those of a `tdfsd` that has them, and short ones elsewhere.

- Quotes around a name with spaces: `COPY "B:My Letters/Old one.txt" C:`, `CD B:"My Letters"`.
- `*` is any number of characters, `?` is one, and `*.*` is every file. `S*.*` also
  finds `SUB`, which has no extension. Only the long name counts.
  `RENAME *.txt *.old` changes what is behind the last period.
- The short name still finds a file or a directory: `TYPE LETTER~1.TXT`.
- `0B:` asks for the rights of user area 0, and on a FAT drive `1B:` to `31B:` are an error ("Invalid user
  number"). On a server drive they are the user areas: `COPY "My letter.txt" 3A:`.
- "Name fits two files: use the same capitals" comes from a server drive with, for example, `Notes.txt`
  and `notes.txt`. In a pattern both count.
- A new file gets its name as typed, or as the source has it, with its capitals.
- No command shortens a name. `COPY` to a drive with short names reports "My long one.txt not copied,
  drive A has only names of 8 and 3 characters", and goes on with the other files. Give a name then:
  `COPY "My long one.txt" A:LONGONE.TXT`.
- After `MOUNT`, two drive letters can be the same drive. `COPY` between two drives of the same kind
  therefore leaves a file alone that has the same contents already, and says so: deleting the old
  file first could delete the source. `;E` doesn't delete the source then.
- Two such letters have one current directory too. `folder.zig` therefore enters the directory again
  each time a command goes from one drive to the other.
- On drives with short names, the commands that change or read files refuse a directory whose path
  has 63 characters or more ("The path of the directory is too long"): `FATDIR` gives such a path
  without its end.
- `RENAME` never replaces a file. It changes only the capitals, too. A new name without a directory is
  one in the current directory, so `RENAME B:/Letters/a.txt b.txt` also moves the file.
- `DIR` has one line per file on drives with directories, also those of `tdfsd`, and an `R` in front
  of the name of a read-only file. Drives without directories keep the columns:

```
Directory of B:/Letters   FAT    local
2027-01-04 14:30
2027-01-01  12:05    <DIR>          Old ones
2026-12-28  09:14          18,204   Quarterly Report.txt
2026-12-20  16:40           1,024 R README.TXT
1 SUBDIRECTORY, 2 FILES 19K, 2,345K free
```

### `ls`, `cp` and `rm`

They work as in Unix, on every kind of drive and next to the commands above.

```
ls [-l] [-a] [name ...]
cp [-r] [-i] name ... name-or-directory
rm [-r] [-i] [-f] name ...
```

- `ls` shows the names in columns, a directory with a `/` behind it. `-l` shows one file per line with
  its size in bytes, date and time, and `-a` the hidden files too. A file is hidden if its name starts
  with a period or if it has the FAT attribute.
- Neither `cp` nor `rm` asks. With `-i` they do, before a file is replaced or deleted. `DELETE` and
  `COPY` ask as before.
- `-r` takes directories with all that is in them. Without it a directory is refused.
- `rm` leaves read-only files alone; `-f` deletes them too, and doesn't mind a name that isn't there.
  `rm` refuses a whole drive, `.` and `..`. Use `rm -r B:*` for what is on a drive.
- `cp` doesn't replace a read-only file, and doesn't copy a directory into itself. It says nothing
  about a file that has the same contents already. A copy has the present date and no attributes.
- Options can be together (`-rf`) and anywhere in the line; `--` ends them, for a name such as `-x`.
- `*` is every file on all drives, also on those with 8.3 names, where `DELETE *` takes only names
  without an extension. It leaves out hidden files, as in Unix.
- All is well if nothing is shown. An error starts with the command, and the program then ends with 1.
- `>`, `>>` and `<` are for every command, see `TURBODOS_ZIG_REDIRECTION.md`. `ls > X.TXT` writes one
  name per line. `|` is refused outside of quotes, until there are pipes; so are all three in a system
  without `CONRDR`. `;` is refused because the options start with `-`.
- On a `tdfsd` drive a symbolic link looks like the directory it leads to, so `rm -r` deletes what is
  in that one. The directories of the user areas 1 to 31 are left out; `1A:` leads to them.

The prompt still shows the short names of directories. `DO` takes short names only, and so does a
program name at the prompt. A line typed at the `*` of `COPY`, `DELETE` and the others has up to 127
characters.

`COPY` gives the copy the date and time of the file, where both drives have them. The present date
stays on a CP/M drive's file, which has none, and on a drive of an older `tdfsd` or of another
system, where a program can't set it. The time is kept in steps of two seconds, as on FAT. `cp` gives
the present date, as in Unix.

`Folder` in `libtdos` (`src/user/libtdos/folder.zig`) is what the commands share: the files of a
directory or a user area on any kind of drive, with these calls where the drive has them and FCBs
elsewhere.

```zig
var from: Folder = undefined;
try from.open("B:/Letters/*.txt", .files);
const items = try from.list(gpa, .files);
Folder.goHome(); // the current user area and directories, before waiting for the user
```

`fake.zig` is a kernel for the unit tests of the commands, with CP/M and `tdfsd` drives in memory.

## The C library

`open`, `fopen`, `rename`, `unlink`, `mkdir`, `rmdir`, `chdir` and `getcwd` take and give long
names on drives that have these calls. On other drives they use FCBs and short names, as before.

- `0B:/X.TXT` is drive B with the rights of user area 0. 1 to 31 are an error on FAT drives,
  which have no user areas, and where the library uses FCBs. On a server drive with long names they
  are the user areas. In a path `\` counts as `/`.
- A file opened for writing can't be written by another session at the same time.
- `rename` never replaces a file, other than in Unix (`EEXIST`).
- `main` gets the whole command line. Quotes keep spaces in an argument: `"My file"`, `B:"My file"`.
- There is no `opendir`, `readdir` or `stat` yet.

`src/kernel/fs/fat_names.zig` has the names, `src/kernel/fs/fat_fs.zig` the files of FAT drives,
`src/kernel/filecall.zig` the calls. The tables for capitals are those of Zig's standard
library (`std.os.windows.nls`).

## Test

```sh
TDFSD_BIN=/path/to/tdfsd python3 tests/run_files.py            # needs mtools and dosfstools
TDFSD_BIN=/path/to/tdfsd python3 tests/run_server_files.py     # the same on a server drive
```

It makes FAT32, FAT16 and FAT12 disks with long names, damages some, and runs `FILETST` on
them. Then it writes on all three, the commands work there with long names, and mtools and `fsck.fat` check the disks. `CLONG` does the same
through the C library, also on a `tdfsd` drive. `run_server_files.py` does it on a drive of the server,
with user areas and a restart, and with OLD_TDFSD_BIN on an old server too.
