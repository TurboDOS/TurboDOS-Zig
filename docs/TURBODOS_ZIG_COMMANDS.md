# TurboDOS-Zig Commands & Filesystem Feature Plan (`TURBODOS_ZIG_COMMANDS`)

**Repository:** `TurboDOS/TurboDOS-Zig`  
**Related Plans:** `TurboDOS86/docs/plans/PLAN_TURBODOS_ZIG.md` *(note: updating the main plan to link here and note the retirement of built-ins requires a companion PR in `TurboDOS86`)*, `TurboDOS86/docs/manuals/users-guide/UG5-commands.md` (UG5), `TurboDOS86/docs/manuals/8086-programmers-guide/IPG5-t-functions.md` (IPG5 `FATDIR` & `PCPOWER`)  
**Status:** Updated 2026-12-30 after PR #12 review

---

## 1. Guiding Decisions (John, 2026-12-29 / 2026-12-30)

1. **Match classic TurboDOS — no internal commands in `CMDINT`.**
   - Just like `CMDINT.A` and `CMDINT38.A` in `TurboDOS86`, `src/kernel/cmdint.zig` has **zero built-in commands**. Every user command (`DIR`, `COPY`, `DELETE`, `TYPE`, `DATE`, `CD`, `MKDIR`, `RMDIR`, `RENAME`, `DRIVE`, `SET`, `SHOW`, `DUMP`, `SHUTDOWN`, etc.) is a standalone executable on disk (`.R64`, `.R32`, `.X64`, `.A64`).
   - The temporary built-in commands added in Step 1.5 (before the ELF loader and user library existed) are retired as soon as their external Zig replacements are built and installed on `A:`.
   - **Operational consequence (matching classic TurboDOS):** Once built-ins are gone, a slave whose `A:` lacks the utilities, or whose `tdfsd`/master is down, has no commands available — not even `SHUTDOWN`.
2. **`/` is the only path separator in `TurboDOS-Zig` (John, 2026-12-30).**
   - Every command — `CD`, `MKDIR`, `RMDIR`, `DIR`, `TYPE`, `DELETE`, `RENAME`, `COPY`, `SET`, `SHOW`, `DUMP` — uses `/` in paths (`CD /SUB`, `DIR A:/JRL/*.TXT ;D`, `COPY SUB/A.TXT B:/OUT`).
   - `\` **always** separates commands on a command line (`CLSCHR`), so `CMDINT` needs **no `FIXPTH`** special-casing. Only between quotes is it an ordinary character.
   - The prompt and `CD` display `/` (`A/SUB}`, `0A/SUB}`, `A:/SUB`); `FATDIR` function 1 returns paths with `\`, so `CMDINT` and `CD` translate `\` to `/` before displaying.
3. **Stay close to UG5 first, with FAT path handling built in from day one.**
   - Follow TurboDOS User's Guide Chapter 5 (UG5) syntax, options, prompts, and error messages strictly; leave out non-UG5 options (no `;P`, `;V`, `;O`, or CP/M `RENAME new=old`) in the initial implementation.
   - Build FAT/`tdfsd` path handling in from the start so no command has to be written twice.
4. **Write utilities in portable Zig, with as little C as possible.**
   - All TurboDOS-Zig utilities live in a single architecture-independent Zig tree (`src/user/cmd/`) backed by a pure-Zig user library (`src/user/libtdos/`).
   - One codebase builds and is tested across **RV64 (`.R64`), RV32 (`.R32`), and x86-64 (`.X64`)** from the start (and later `.A64`).
   - C (`libcrv`) is kept minimal and reserved only for C compatibility tests (`STRESRV`) and external C ports (such as `TCC`).
5. **Runtime filesystem capability probing (`CP/M` / `FATDIR` / `VFS_*`).**
   - Commands never assume a drive is flat 8.3 CP/M. They probe drive capabilities through `libtdos` and adapt cleanly across:
     - **Level 0 — CP/M drives:** flat 8.3 FCBs, user areas `0..31`, no subdirectories, no timestamps.
     - **Level 1 — `FATDIR` drives (`FATMGR` FAT12/16 & `tdfsd` today):** 8.3 names with subdirectories (`T-41 FATDIR BL=0..7`), exact byte lengths (`T-44/45/48/49`), modification timestamps (`C-102` & `FATDIR BL=5`), FAT no-user-area mode (`DH = 0xFA` → `A}` prompt), and `tdfsd` hybrid mode (user areas `0..31` + user-0 subdirectories).
     - **Level 2 — Native `VFS_*` drives (Phase 2 local FAT32 / exFAT & `tdfsd` with `LONGNAME`):** arbitrary-length UTF-8/LFN paths, 64-bit file sizes/offsets, handle-based bulk I/O (`ECALL 256..261`; works on FAT drives and on a `tdfsd` with the module `LONGNAME`, see `TURBODOS_ZIG_FILES.md`). Per `PLAN_TURBODOS_ZIG.md`, `VFS_*` returns `-ENOTSUP` (`-95`) on drives without LFN support and **never** silently shortens long filenames.

---

## 2. Kernel `CMDINT` Responsibilities (No Internal Commands)

Once the external Zig utilities replace the temporary Step 1.5 built-ins, `src/kernel/cmdint.zig` matches `CMDINT.A` / `CMDINT38.A` (with `/` paths) and does **only** shell plumbing:

| Responsibility | Behavior |
|---|---|
| **Prompt (`QRYDRV` + `PRPATH`)** | Queries the current drive via `FATDIR` (`T-41 BL=0` lookup + `BL=1 GETCWD`), converting `\` to `/` before display:<br>- **CP/M drive** (`AL != 0` or no `FATDIR`): `<user><D>}` (e.g. `0A}`, `5B}`)<br>- **FAT drive** (`DH == 0xFA`, no user areas): `<D>}` at root or `<D><path>}` in a subdir (e.g. `A}`, `A/SUB}`)<br>- **`tdfsd` drive** (`DH != 0xFA` with `FATDIR`): `<user><D>}` at root or user > 0, and `0<D><path>}` when user 0 is in a subdir (e.g. `0A/SUB}`) |
| **Bare drive / user switch** | Empty command name with drive and/or user prefix (`B:`, `3:`, `3B:`, `B3:`) switches current drive (`C-14`) and/or user (`C-32`, clamped to `0` on FAT drives) without loading a program |
| **Command separator (`CLSCHR`)** | Multi-command lines split on `\` (`CLSCHR`), except between quotes: see "Long lines and quotes" below. Because `/` is the sole path separator, no `FIXPTH` command-table exception is needed |
| **Program lookup & load** | Appends `hal.arch_ext` (`.R64`, `.R32`, `.X64`, `.A64`) if no extension given, and with `LOD386` (x86-64) `.386` and with `EMU86` `.CMD` after it, on each drive in turn; opens read-only (`f6' = 0x80`) on current drive (current user, then user 0 global), falling back to `SRHDRV` (`0xFF` is `SYSDSK`, the drive the system was started from: the stick of a PC, otherwise A:), or the search drive that a program has set for this session (and `SRHDRV` root when invoked from a subdirectory) |
| **Base Page & tail** | Populates `0x105C` (`FCB1`), `0x106C` (`FCB2`), `0x1080` (`TAIL_LEN`), and `0x1081..0x10FF` (`TAIL`) with the first 125 characters, and `0x1100` with the length (16 bits) and all characters |
| **Program lifecycle** | Resets loader session (`T-0`) after ELF load so the program's first server request sends `FCD_FIRST`; saves/restores `USRSAV` (`C-32`); preserves drive changes (`C-14`); executes `BDOS 150` (`P_CLI` / `T-18` Send Command Line) pending lines; always runs `T-28` + `T-0` + `mmuDestroyUser()` on exit, fault, or `^C` abort |

**Long lines and quotes.** A line can have 1,023 characters, also from `AUTOLOAD` and from a program (function 150). Between quotes `\`, `;` and spaces are ordinary characters, as in `TYPE "B:My;file"`. A quote without its partner goes on to the end of the line. A program for this CPU finds the whole line at `0x1100` (`args.readTail`, and `argv` in C). `.386` and `.CMD` programs have only the base page: with more than 125 characters after the command they are not started (`Command line too long for this program`), and the rest of the line is cancelled.

**Redirection.** With the module `CONRDR`, `>`, `>>` and `<` outside of quotes send the output of a command to a file, or its input from one, and `|` gives the output of one program to the next: see `TURBODOS_ZIG_REDIRECTION.md`. The program gets its line without them.

> **Note on `SHUTDOWN`:** `SHUTDOWN` is a tiny external utility calling the local `T-41` module `"PCPOWER "` (matching `TurboDOS86` `PWRPC.A` / IPG5).

---

## 3. Kernel VFS & Syscall Prerequisites

To let external Zig commands work identically over `tdfsd`, CP/M masters, and Phase 2 local FAT12/16/32 (and later exFAT) drives:

### 3.1 Pluggable `FsBackend` in `src/kernel/vfs.zig`
Replace the hardcoded `tdfsd_fs` calls in `vfs.zig` with a per-drive `FsBackend` vtable selected from `DSKAST`:
- **Remote drives (`flag & 0x80 != 0`):** `tdfsd_fs` (via `netreq.zig`).
- **Local drives (`flag & 0x80 == 0`):** Phase 2 `fat_fs` (FAT12/16/32 via `virtio_blk` / platform block driver) and later `exfat_fs` / local CP/M.
- Every backend implements the same dispatch hooks:
  - FCB calls (`C-15..23`, `C-30`, `C-33..36`, `C-40`, `C-42`, `C-43`, `C-102`)
  - Exact byte-length calls (`T-44`, `T-45`, `T-48`, `T-49`) and `T-19` allocation info
  - Full `FATDIR` (`T-41`, `BL = 0..7`) — so `fat_fs` serves local `FATDIR` directly (setting `DH = 0xFA`) while `tdfsd_fs` forwards `T-41` to `tdfsd`
  - Optional Phase 2 `VFS_*` calls (`256..261`: open, read, write, seek, close, control, see `TURBODOS_ZIG_FILES.md`) returning `-ENOTSUP` (`-95`) when unsupported.

### 3.2 Syscalls in `src/kernel/osntry.zig`
User programs have `ECALL`/`INT 0x30` `0..241`. Complete the remaining calls used by UG5 & TurboDOS 1.45 utilities:

| Syscall | Purpose | Needed By |
|---|---|---|
| `C-102` (Read File Date Stamps) | Returns creation/modification date/time stamps for an FCB (from `FATDIR` / `tdfsd`, matching `FILDAT.A`) | `DIR ;D` |
| `C-104` / `T-9` (Set Date/Time) | `tSet()` uses T-function **9** (`CL = 9`, per IPG5; note T-11 is Rebuild Disk Map for `FIXMAP`) | `DATE SET` |
| `C-105` / `T-10` (Get Date/Time) | Reads CP/M epoch date/time | `DATE` |
| `C-152` (Parse Filename) | Standard TurboDOS `[u][d:]name[.ext]` parser | `CMDINT`, utilities |
| `C-30` (Set File Attributes) & `C-28`/`C-29` (Write Protect / R/O Vector) | File attributes and read-only drive status | `SET`, `SHOW`, `DIR`, `DRIVE` |
| `C-5` (List Output) & `T-28` (End Print) | Printer / spooler output for `;L` option | `DIR ;L`, `TYPE ;L`, `DUMP ;L`, `DRIVE ;L`, `PRINT` |
| `BDOS 150` (`P_CLI` / `T-18` Send Command Line) & `C-47` (Chain) | Queues next command line after exit (and stacks pending lines in `CMDINT`, `MAX_SAVED_LINES = 16`) | `USER`, `BATCH` |
| `249` (`TDOS_ACTIVATE_DO` / `T-16` Activate Do-File) | Activates (or cancels when `a0 = 0`) a `.DO` file in `DOMGR` with nesting depth limit `MAX_DEPTH = 16` (`src/kernel/domgr.zig`) | `DO` |
| `250` (`TDOS_LOCK_DRIVE` / `T-25` Lock/Unlock Drive) | Locks (`DH = 0xFF`) or unlocks (`DH = 0x00`) a drive across overlapping partition aliases per IPG5 Chapter 5 (auto-unlocked on program exit, fault, abort, or session destroy; forwarded to remote masters for remote drives) | `FORMAT`, `TDFDISK`, `VERIFY`, `CHANGE`, `FIXDIR`, `FIXMAP` |
| `251` (`TDOS_REBUILD_MAP` / `T-11` Rebuild Disk Map) | Privileged CP/M map rebuild per IPG5 Chapter 5 (blocked on non-CP/M local FAT drives; forwarded to remote masters for remote CP/M drives) | `FIXMAP`, `EMU86` |
| `252` (`TDOS_FLUSH_BUFFERS` / `T-26` Flush/Free Buffers) | Flushes dirty disk buffers per IPG5 Chapter 5; with `DH` bit 7 (`0x80`, free unconditionally) invalidates cached sectors, drops local FAT mounts across overlapping aliases, and clears software R/O for media changes (forwarded to remote masters for remote drives) | `CHANGE`, `VERIFY`, `EMU86` |
| `253` (`TDOS_REORG_DIR` / `T-42` Reorganize Disk Directory) | Privileged CP/M directory reorganization per IPG5 Chapter 5 (blocked on non-CP/M local FAT drives; forwarded to remote masters for remote CP/M drives) | `FIXDIR`, `EMU86` |
| `T-41` local module registry (`PCPOWER `, `CONCTL  `, `SESCTL  `, `DISKIO  `, `SVCCTL  `, `DRVTBL  `, `FATDIR  `, `FLASHIO `, `SECCPU  `) | Routes local `T-41` calls to kernel modules (`PCPOWER ` shutdown, `CONCTL  ` 8-bit passthrough, `SESCTL  ` multi-session, `DISKIO  ` privileged raw block I/O, `SVCCTL  ` service manager, `DRVTBL  ` the drives of a session (`docs/TURBODOS_ZIG_DRIVES.md`), `FATDIR  ` local FAT drives, `FLASHIO ` the FPGA's flash of a Pano, `SECCPU  ` its second core) while forwarding remote `CH = 0x10 + drv` calls over `netreq`. **`DISKIO  ` vs `T-22`:** TurboDOS `T-22` (Physical Disk Access) operates per drive letter (so it cannot reach physical LBA 0 / MBR partition tables) and uses an 8086 16-bit `segment:offset` DMA packet; `TurboDOS-Zig` therefore keeps `T-25` (syscall `250`) per IPG5 for drive locking and exposes privileged whole-disk/partition raw sector read/write/flush through `T-41 "DISKIO  "` (base `48`, compiled out on diskless kernels) using a portable `usize` buffer pointer | `SHUTDOWN`, `SETATTN`, `SESSION`, `TDFDISK`, `FORMAT`, `SERVICE`, `DIR`, `CD`, `MKDIR`, `RMDIR`, `SET`, `RENAME` |
| `31` (`DRV_DPB`), `262` (`TDOS_TFCN`) *(module `EMU86`)* | Disk parameter block; a T-function with its 8086 registers (`src/kernel/emu86.zig`) | `EMU86`, for `.CMD` programs |
| `256..261` (`VFS_*`) *(Phase 2)* | Files and directories by path and handle, with long names: open, read, write, seek, close, control (`docs/TURBODOS_ZIG_FILES.md`) | Phase 2 LFN & FAT32/exFAT utilities |

### 3.3 Full `FATDIR` (`T-41`) Subfunctions (`BL = base + 0..7`)
Match IPG5 (`FATDIR Module`) verbatim:
- `BL + 0`: **Change Directory** (`CHDIR`, path up to 127 bytes, `/`, `.` and `..`)
- `BL + 1`: **Get Current Directory** (`GETCWD`, returns `\...` NUL-terminated; `DH = 0xFA` on FAT drives — convert `\` to `/` when displaying in `TurboDOS-Zig`)
- `BL + 2`: **Test for Directories** (`AL = 0` if drive has directories, `0xFF` on CP/M)
- `BL + 3`: **Make Directory** (`MKDIR`; `AL = 0/3/5`)
- `BL + 4`: **Remove Directory** (`RMDIR`; `AL = 0/3/5`, refuses in-use CWD on FAT)
- `BL + 5`: **Search Directory** (stateless cursor `pos` + `dir_id`, returns `<DIR>` entries, exact 32-bit byte size, FAT attributes, modification date/time — safe to interleave with other file calls)
- `BL + 6`: **Get / Set Attributes** (`DH = 0` get, `DH = 1` set FAT R/O, HID, SYS, ARC bits)
- `BL + 7`: **Rename or Move** (two NUL-terminated 64-byte paths at DMA `+0` and `+64`, supports moving files across directories and renaming directories)

---

## 4. Portable Pure-Zig User Library (`src/user/libtdos/`)

Keep the architecture boundary identical to the kernel: **zero CPU-specific code outside the thin syscall trampoline**.

```text
src/user/
├── libtdos/
│   ├── sys.zig                    # Thin syscall trampoline (RISC-V ecall, x86-64 int 0x30, later ARM64 svc)
│   ├── tdos.zig                   # Typed Zig wrappers for C-fns, T-fns, FATDIR (0..7), PCPOWER, VFS_*
│   ├── fs_cap.zig                 # Drive capability probe (CP/M vs tdfsd vs FAT vs VFS LFN)
│   ├── path.zig                   # [d:]path/wild parser ('/' separator), 8.3 FCB builder, LFN validation
│   ├── wildcard.zig               # * and ? in long names
│   ├── files.zig                  # Functions 256..261: files and directories by path
│   ├── folder.zig                 # Files of a directory or user area on any drive: what COPY, DELETE and the others share
│   ├── fake.zig                   # A kernel in memory for the unit tests of the commands
│   ├── args.zig                   # Command line reader, quotes, TurboDOS ;option parser
│   ├── prompt.zig                 # Shared UG5 prompt engine (;N, ;Y, "Ambiguous filename...", '*' prompt)
│   ├── io.zig                     # Console/printer writer (C-2 / C-5 for ;L), Y/N prompt
│   ├── date.zig                   # CP/M days <-> YYYY-MM-DD (1948..2099 / 2-digit 1978..2077) & DOS FAT dates
│   ├── libtdos.zig                # Umbrella module re-exporting all submodules
│   └── c/                         # Minimal C shim ONLY for libc / STRESRV / TCC (Step 1.7)
├── cmd/                           # Portable Zig utilities compiled to .R64, .R32, .X64 (and later .A64)
└── cmds/                          # DIR and MOUNT in C, one source with the Z80 and the 8086 (see its README.md)
```

### Shared UG5 Prompt & Wildcard Engine (`libtdos/prompt.zig`)
In UG5, `DELETE`, `COPY`, `RENAME`, `SET`, and `SHOW` all share the exact same interaction model:
- Options `;N` (no confirmation) and `;Y` (confirm each individual file).
- Without `;N` or `;Y` on a wildcard specification, prompt `"Ambiguous filename: confirm individual files (y/n)? "` (`N` means process all matching files without asking one by one; `Y` asks per file).
- When invoked with no filename argument on the command line, enter interactive `*` prompt mode (reading file specs until an empty line).
Putting this once in `libtdos/prompt.zig` keeps every utility small, consistent, and faithful to UG5.

---

## 5. Command Roadmap & Feature Matrix

All names, syntax, options, prompts, and error messages follow **TurboDOS User's Guide Chapter 5 (UG5)** and **TurboDOS86 1.44/1.45**. Commands not in UG5 are explicitly marked as **TurboDOS-Zig additions**.

### Wave 1 — Replace Step 1.5 Built-Ins + Unlock Full FAT/`tdfsd` Support
*Goal: Install these on `A:`, verify on RV64, RV32, and x86-64, then remove all temporary built-ins from `src/kernel/cmdint.zig`.*

| Command | UG5 Syntax & Options | CP/M & FAT/`tdfsd` Behavior (Wave 1, `/` paths) | On FAT drives, with long names (`TURBODOS_ZIG_FILES.md`, "The commands") |
|---|---|---|---|
| **`DIR`** | `DIR {[d:][path/]filespec} {;D} {;L}` | On CP/M: alphabetized listing, attributes, sizes, free space, `;L` to printer. On FAT/`tdfsd` (user 0): uses `FATDIR BL=5` (+ `C-102` fallback), lists `<DIR>` first, shows directory header & subdir count, accepts `/` paths (`DIR SUB`, `DIR B:/FOO/*.TXT`, `DIR ..`) without changing CWD, `;D` shows 4-digit modification date/time, `;L` prints. UG5 errors (`Directory not found`, `No directories on this drive`). Now in C, one source with the Z80 and the 8086 (`src/user/cmds/`), with the file system and local or remote in the heading | One line per file with the long name (also on `tdfsd`, with short names), through `longdir.zig` |
| **`CD`** | `CD {d:}path` / `CD {d:}` | Changes directory via `FATDIR BL=0` (accepts `/` paths, `.`, `..`) or displays `<D>:<path>` (with `/`) via `FATDIR BL=1`. CP/M drives print `"Not a FAT drive."` (matching UG5). | Long names |
| **`MKDIR`** | `MKDIR {d:}path` | Creates directory via `FATDIR BL=3` (`/` paths); distinct UG5/FATDIR errors (`AL=3` path not found, `AL=5` exists/full/R-O, `0xFF` no directories). | Long names |
| **`MOUNT`** | `MOUNT O: AS A: ON node {;M}`, `MOUNT O: OFFLINE`, `DISPLAY`, `RESTORE` | Changes the drives of the session through the T-41 module `DRVTBL` (`TURBODOS_ZIG_DRIVES.md`). One C source with the Z80 and the 8086 (`src/user/cmds/`) | Unchanged |
| **`RMDIR`** | `RMDIR {d:}path` | Removes empty directory via `FATDIR BL=4` (`/` paths); distinct errors (`AL=3` not found, `AL=5` not empty / in use / R-O, `0xFF` no directories). | Long names |
| **`TYPE`** | `TYPE [d:][path/]filename {;L}` | Displays file via `C-15`/`C-20` (stops at `^Z` on CP/M; exact byte length via `T-44`/`T-49` on FAT/`tdfsd`), supports `/` paths and `;L` (print to list device via `C-5`). | Long names |
| **`DELETE`** | `DELETE {[d:][path/]filespec} {;N\|;Y}` | Uses shared `libtdos/prompt.zig` (`;N`, `;Y`, `"Ambiguous filename..."`, `*` prompt when no name given). Per-file prompt is `"Ok to delete (y/n)? "`. Read-only files print `"<filename> read-only, not deleted"` (never `"File not found"` or silent skip). Supports `/` paths, `FATDIR BL=5` cursor on FAT/`tdfsd`, and >256-file batched scan on CP/M. | Long names and wildcards |
| **`RENAME`** | `RENAME [d:][path/]oldname [path/]newname {;N\|;Y}` | UG5 syntax only (no CP/M `new=old`). Supports wildcards in both names, `;N`/`;Y`, `"Ambiguous filename..."`, and `*` prompt when no args given. Uses `FATDIR BL=7` for cross-directory moves and renaming directories on FAT/`tdfsd`, falling back to `C-23` on CP/M. | Long names; changes only the capitals, too |
| **`DATE`** | `DATE` / `DATE SET` | Displays date/time via `C-105` (`T-10`). `DATE SET` prompts interactively for date and time and sets via `C-104` (**T-function 9**). Two-digit years map to `1978..2077`; four-digit years accept `1948..2099` (matching 1.45 `DATE.A`). | Same |
| **`DRIVE`** | `DRIVE {d:} {;L}` | UG5 disk format display (capacity, block size, directory entries, sectors/tracks, removable status, `;L` print). Does **not** switch drives (bare `B:` does that in `CMDINT`). | 64-bit capacities (MB/GB) for FAT32/exFAT |
| **`SHUTDOWN`** *(addition)* | `SHUTDOWN` | Calls local `T-41 PCPOWER ` module (clean `T-0` session close + `hal.shutdown()`). | Flushes local FAT caches first |
| **`USER`**, **`VER`** *(additions)* | `USER {n}`, `VER` | **TurboDOS-Zig additions** (not in UG5; bare `3:` changes user natively in `CMDINT`). `VER` prints arch/OS/node info. | Same |

### Wave 2 — Everyday TurboDOS Utilities (Pure Zig, UG5-Faithful)

| Command | UG5 Syntax & Options | Behavior & FAT / LFN Support |
|---|---|---|
| **`COPY`** | `COPY {[u][d:][path/]src} {[u][d:][path/]dst} {;A ;B ;C ;E ;N ;R ;X ;Y}` | Exact UG5 options (`;A` unarchived only + mark archived, `;B` copy a large file in sections across multiple disks, `;C` change destination disk when full, `;E` erase source, `;N`/`;Y` prompts, `;R` replace existing only, `;X` skip existing; `;B` and `;C` deferred until removable multi-disk support) + `*` interactive prompt + user-prefixed drive specs (`0A:`, `7B:`). Preserves exact byte length via `T-44/45/48/49`; long names on FAT and `tdfsd` drives, and refuses to shorten one for a drive with 8.3 names. |
| **`LS`**, **`CP`**, **`RM`** *(additions)* | `ls [-l] [-a] [name ...]`, `cp [-r] [-i] name ... name-or-directory`, `rm [-r] [-i] [-f] name ...` | List, copy and delete as in Unix, on every kind of drive, without questions unless `-i` is given. See `TURBODOS_ZIG_FILES.md`, "`ls`, `cp` and `rm`". |
| **`MORE`** *(addition)* | `more [name ...]`, `... \| more` | Shows a text a page at a time. See `TURBODOS_ZIG_REDIRECTION.md`. |
| **`CAT`**, **`GREP`**, **`SORT`** *(additions)* | `cat [name ...]`, `grep [-i] [-v] word [name ...]`, `sort [-r] [name ...]` | Join texts, find the lines with a word, and sort lines, of files or of a pipe. See `TURBODOS_ZIG_REDIRECTION.md`. |
| **`SET`** | `SET {[d:][path/]filespec} {;+A ;-A ;+F ;-F ;+G ;-G ;+R ;-R ;+D ;-D ;N ;Y}` / `SET d: {;+R ;-R}` | Exact UG5 attribute options (`A` archived, `F` FIFO, `G` global, `R` read-only, 1.43 `;+D`/`;-D` directory, `;N`/`;Y`, `*` prompt) via `C-30` and `FATDIR BL=6`, plus read-only drive toggle. *(Optional FAT `;+S`/`+H` deferred as marked additions only if needed later.)* |
| **`SHOW`** | `SHOW {[d:][path/]filespec} {;L ;N ;Y}` / `SHOW d:` | Counterpart to `SET` per UG5: displays file attributes (`A`, `F`, `G`, `R`), supports `;L` (print to list device), `;N`, `;Y`, or reports whether a drive is read-only. |
| **`DUMP`** | `DUMP [d:][path/]filename {;L}` | Combined hex + ASCII dump per UG5, `/` path-aware, exact byte length on FAT/`tdfsd`, `;L` print option. |
| **`LABEL`** | `LABEL filename` | Writes a disk volume label per UG5 (e.g. `LABEL B:PAYABLES.DAT`; write-only — volume labels are displayed via `DIR` or `DRIVE`). *(Note: `tdfsd` does not currently support disk labeling and returns `Unable to label disk`; local FAT volumes in Phase 2 will support it.)* |
| **`DO`** | `DO [d:]filename {arg1 arg2 ...}` | Executes `.DO` batch files per UG4/UG5 via the kernel `DOMGR` module (syscall **`249` / `T-16`** Activate Do-File, nesting depth limit **16 levels** via `MAX_DEPTH = 16` in `src/kernel/domgr.zig`; `BDOS 150` / `T-18` Send Command Line, and `CONMGR` `CNGET` console-input hook): `DO` performs `{1}`..`{n}` and `{n,default}` substitution (writing a temporary `.DO$` file on the source drive ending with `DELETE <uD>:<tmpname>` when arguments are given) and invokes syscall **`249` (`T-16`)**; `DOMGR` streams 128-byte records with a 16-level nesting stack (no size limit, interactive prompts read from the `.DO` file, Ctrl-C/errors unwind all active `.DO` files). |
| **`SETATTN`** *(addition)* | `SETATTN [ON \| OFF \| RAW \| 0xXX]` | Queries or sets session console attention (`ATNCHR`) and 8-bit passthrough mode via local `T-41 "CONCTL  "` (base `16`), matching MJW `SETATTN` semantics (`ON` restores normal attention/cooked mode, `OFF` disables attention, `RAW` enables 8-bit passthrough, `0xXX` sets the session attention byte). |
| **`SESSION`** *(addition)* | `SESSION [LIST \| NEW [SWITCH \| ;S] \| SWITCH <id> \| END <id>]` | Lists active sessions (`ID`, `PID`, `USR`, `DRV`, `FOCUS`, `MODE`, `STATE`), spawns new concurrent shell sessions, switches UART focus between sessions, or ends a session cleanly (including hung raw-mode sessions) via local `T-41 "SESCTL  "` (base `32`). A new session gets the lowest free number (1 to 4). Ctrl-S and that digit also switches, and Ctrl-S `L` lists, without the command. Sessions from 11 on belong to programs such as a Telnet server, see `docs/TURBODOS_ZIG_TERMINALS.md`. |
| **`SERVICE`** *(addition)* | `SERVICE [START name \| STOP name \| RESTART name \| LOG [name]]` | Lists, starts and stops the programs that the system started from the services file (`SVCFN`), and shows what they wrote. Lists the drivers that came from files, too. Via local `T-41 "SVCCTL  "` (base `64`). See `docs/TURBODOS_ZIG_SERVICES.md`. |
| **`TCPIP`** *(addition)* | `TCPIP [d:filename]` | Gives the machine an IPv4 address, from `A:TCPIP.CFG` or the file given, answers ping, and has the TCP connections of other programs. Made to run as a service. Syscalls `242..244` (module `NETFRM`), `263..265` (`SOCMGR`). See `docs/TURBODOS_ZIG_TCPIP.md`. |
| **`ECHOD`** *(addition)* | `ECHOD [port]` | Sends back what it receives on a TCP port. Example and test for network services. |
| **`ATTACHD`** *(addition)* | `ATTACHD` | The module `ATTACH` for other machines: `tdattach` on Linux gets a session that begins with `LOGON`, through tdfsd. Made to run as a service. Syscall `268` (module `USRSUP`). See `docs/TURBODOS_ZIG_ATTACH.md`. |
| **`SERIALD`** *(addition)* | `SERIALD port{=rate{/CTS}} ...` | Gives serial ports sessions that begin with `LOGON`. Made to run as a service. Syscall `270` (modules `COMUART`, `COMUSB`). See `docs/TURBODOS_ZIG_SERIAL.md`. |
| **`MEX`** *(addition)* | `MEX {channel} {commands}` | Modem Executive: terminal, Hayes dial, XMODEM, YMODEM, ZMODEM, Kermit, CIS, phone library, READ files. Uses TurboDOS comm channels as the MXH-TD overlay did. `CALL a.b.c.d:port` is TCP; port 23 is Telnet. `/` paths and exact lengths on FAT and tdfsd drives. The user's manual is `docs/TURBODOS_ZIG_MEX.md`. |
| **`RZ` `SZ` `RX` `SX` `RB` `SB`** *(addition)* | `RZ {-y}` / `SZ file ...` and the XMODEM and YMODEM names | File transfer on the session console, as GNU lrzsz uses stdin and stdout. ZMODEM, XMODEM and YMODEM from the MEX protocols. The user's manual is `docs/TURBODOS_ZIG_LRZSZ.md`. |

### Wave 3 — Phase 2 Local Disk & FAT32/exFAT Utilities
*Lands alongside `virtio_blk.zig` and `src/kernel/fs/fat_fs.zig`.*

| Command | Scope |
|---|---|
| **`TDFDISK`** *(implemented)* | Microsoft-compliant MBR partition table inspection & editing (`LIST`, `PRINT`, `INIT`, `ADD`, `DEL`, `TYPE`, `ACTIVE`, plus interactive menu) for local block devices via `T-41 "DISKIO  "` (base `48`) and `T-25` drive locking (syscall `250`); enforces 1 MiB (`2048`-sector) alignment on disks `>= 4 MiB` (`63`-sector on `< 4 MiB`), 255×63 CHS encoding/saturation, at most one active partition, strict non-overlap/bounds, privileged raw reads/writes, FAT superfloppy protection (`ADD` refuses, `INIT`/`W` warns), open-file busy & read-only checks, and GPT (`0xEE`) refusal |
| **`FORMAT`** *(implemented)* | Formats local MBR partitions or superfloppies as strict Microsoft-spec FAT12, FAT16, or FAT32 (`FORMAT d: {;N} {;V} {;R} {;Q} {;S} {;FAT12\|;FAT16\|;FAT32} {;L=label}`) via `T-25` drive locking (syscall `250`) and `T-41 "DISKIO  "` (base `48`) with backup boot sector/FSInfo sync, `BPB_HiddSec` matching MBR `start_lba`, MBR-type auto-selection, overlapping-alias protection & invalidation, batched 8-sector read-verify with progress, immediate remount, and `fsck.fat -n -v` validation *(note: `;S` selects superfloppy mode here rather than classic UG5 floppy single density, and is refused on fixed-partition drives)* |
| **`VERIFY`** *(implemented)* | `VERIFY d: {;R} {;N}` per UG5: privileged surface scan of a local drive via `T-25`, `T-26`, and batched 8-sector `T-41 "DISKIO  "` reads (with 1-sector isolation on error); on FAT12/16/32 volumes follows the Microsoft FAT specification by marking free bad clusters as `BAD` (`0xFF7` / `0xFFF7` / `0x0FFFFFF7` preserving FAT32 top 4 bits) across all FAT copies and updating FAT32 FSInfo, while reporting and preserving in-use clusters and reporting system-area hits (`Bad directory block`) |
| **`CHANGE`** *(implemented)* | `CHANGE {drivelist} {;N}` per UG5: locks requested drives (`A..P` or `*` for all logged drives) via `T-25`, flushes and frees buffers/mounts unconditionally via `T-26` (`DH = 0x80`) so removable/swapped media remounts cleanly on next access, pauses for `<CR>` unless `;N`, and reports busy drives (`Following drive(s) in use: ...`) without leaving partial locks |
| **`FIXDIR` / `FIXMAP`** *(implemented)* | `FIXDIR d:` (T-42, syscall `253`) and `FIXMAP d:` (T-11, syscall `251`) per UG5/IPG5: privileged CP/M directory reorganization and allocation map rebuild; explicitly blocked on non-CP/M drives (local FAT, `tdfsd`, and `VFS_LFN` drives — enforced in both the utilities and kernel `vfs.zig`) |

### Wave 4 — Phase 2/3 Multi-User, Print & Network Utilities
*Lands alongside `NETSVC`, `USRSUP`, `SPOOLR`, and `QUEMGR`.*

| Command | Scope |
|---|---|
| **`PRINT`, `PRINTER`, `QUEUE`** | Print spooling, printer assignment, and queue management (`T-28`, `SPOOLR`/`QUEMGR`) |
| **`LOGON`, `LOGOFF`** *(implemented)* | User authentication (`USERID.SYS`, `SYSLOG.SYS`) with T-14 (syscall `266`): `docs/TURBODOS_ZIG_LOGON.md` |
| **`FIFO`, `SEND`, `RECEIVE`** | Inter-process FIFO channels and cross-node file/message transfer |
| **`ATTACH`, `CAPTURE`, `RESET`** | Remote console attach (`CONRMU`), console output capture (`CONCCU`), and remote node reset (`RSTUSR`) via `T-41` and `NETID.SYS` |
| **`UPDATE`** *(addition)* | `UPDATE {d:} {d:/directory} {;N}`: renews the stick that the PC runs from with the files in `A:/STICK`, or in the directory given. Without `d:` it takes the local drive that has `OSMASTER.SYS`, and stops when there are several. It shows what differs and asks once (`;N`: no question). Old files stay as `.OLD`. For privileged users. See "A real PC" in `README.md` |
| **`CPU2`** *(addition)* | `CPU2 {START \| STOP \| STATUS}`: the second core of a Pano Logic G1, which runs a TurboDOS of its own. Without a word it starts the core, if it doesn't run, and shows its console. Alt-F5 does the same. Alt-F1 to Alt-F4, or Ctrl-] `D`, go back and leave the core running, and Ctrl-] twice sends Ctrl-]. What it prints meanwhile goes to its own screen. `START` on a running core and `STOP` are like a reset: files that are open there are not closed. For privileged users. See "Pano Logic G1" in `README.md` |
| **`FPGAUPD`** *(addition)* | `FPGAUPD {d:/path/file} {;N}`: writes a new FPGA design into the flash of a Pano Logic G1, from `A:/PANOG1.FPG` or the file given, which may be on a stick. It reads and checks the whole file first, shows the version in the flash and the new one, and asks once (`;N`: no question). Only blocks that differ are written, and each is read back. The design counts from the next time that the Pano is switched off and on. For privileged users. See "Pano Logic G1" in `README.md` |
| **`VIEW`** *(addition)* | `VIEW [d:][path/]file`: shows a PNG picture, on the screen of a PC that a UEFI has started (`docs/TURBODOS_ZIG_PICTURES.md`), or on a terminal that knows [kitty's graphics protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/) (kitty, Ghostty and others), over Telnet, `tdattach` or a serial line. It asks the terminal first, and says so if that can't show pictures. The screens of a Pano and of a PC that a BIOS has started can't. All kinds of PNG work, also interlaced ones, up to 32768 pixels a side; colour profiles are left out. A picture that is larger than the terminal is made smaller. Keys typed ahead get lost |
| **`AUTOLOAD`** *(implemented)* | Commands for the cold start and the warm start (`COLDSTRT.AUT`, `WARMSTRT.AUT`), with T-17 (syscall `269`): `docs/TURBODOS_ZIG_AUTOLOAD.md` |
| **`BATCH`, `BUFFERS`, `BOOT`** | Batch queue submission, disk buffer sizing, and boot-track access |

---

## 6. Handling Cross-Drive & LFN Edge Cases

1. **Path separator (`/` only):** Every command accepts `/` in paths; `\` always separates commands in `CMDINT` (no `FIXPTH`). `FATDIR` returns `\` internally, which `CMDINT` and `CD` convert to `/` on display.
2. **No silent LFN truncation:** When `COPY` copies a long filename (`My Document.txt`) to a CP/M drive, or one of a `tdfsd` without long names:
   - If the filename is a valid 8.3 name, it is used in capitals.
   - If not valid 8.3 and no explicit 8.3 destination name was given, the command prints a clear error (`My Document.txt not copied, drive A has only names of 8 and 3 characters`) without inventing a mangled `MYDOCU~1.TXT` name.
3. **Mixed user areas, Global (`t2`) files, and FAT drives:**
   - **Strict UG2 Global rule:** `CMDINT` has no user-0 fallback of its own — it simply opens commands via `C-15`. Under non-zero users (`1..31`), `C-15` (`FILMGR.A` `OPNFIL`/`GLOBTRY` and `tdfsd`) retries under user 0 and accepts only files marked **Global (`t2` / `;+G`)**. Phase 2 local disk backends must enforce the same Global open rule, and `SYSGEN` distribution images must mark system commands Global (`;+G`).
   - Switching to a FAT drive (`DH = 0xFA`) displays `B}` / `B/SUB}` (no user number) and runs file ops as user 0 without losing the user's saved CP/M/`tdfsd` user number (`USRSAV`), matching `CMDINT38.A`.
   - Switching back to a CP/M or `tdfsd` drive restores `0A}` / `3A}`.
4. **Binary size discipline:**
   - Compile utilities with `.optimize = .ReleaseSmall` and `.strip = true` so each utility stays compact (~5–15 KB static ELF) for fast loading over Ethernet Link v3.

---

## 7. Build Integration & Verification Plan

### `build.zig` Targets
- `zig build -Dgen=sys/RV64SLV.GEN`, `sys/RV32SLV.GEN`, and `sys/X64SLV.GEN` build the kernel and all external utilities in `src/user/cmd/` into `zig-out/bin/*.R64`, `*.R32`, and `*.X64`.
- `zig build cmds -Dgen=...` builds only the external utilities for fast iteration.
- `zig build test` runs host unit tests for `libtdos` (`args.zig`, `path.zig`, `wildcard.zig`, `date.zig`, `prompt.zig`) alongside kernel unit tests.

### Test Matrix (`tests/run_qemu.sh` + `tests/run_x64.py`)
- **All three architectures (RV64, RV32, and x86-64):**
  - Copy built `*.R64` / `*.R32` / `*.X64` utilities into the private test `tdfsd` `A:` drive.
  - Verify `cmdint.zig` has **zero built-in commands** (removing `DIR.<ext>` from `A:` causes `DIR` to print `DIR <-- Command not found`).
  - Test Wave 1 (`DIR`, `DIR SUB`, `DIR A:/SUB/*.TXT ;D`, `CD`, `MKDIR`, `RMDIR`, `TYPE`, `DELETE` including read-only refusal and >256 files `;N` / interactive `Y`/`N`, `RENAME` with wildcards & cross-dir move, `DATE` + `DATE SET`, `DRIVE`, `SHUTDOWN`) and Wave 2 (`COPY`, `SET`, `SHOW`, `DUMP`, `LABEL`, `DO`) in both `tests/run_qemu.sh` (RV64/RV32) and `tests/run_x64.py` (x86-64).
  - In Phase 2, run the same test matrix against a local FAT32 disk image (verifying `A}` / `A/SUB}` prompt with `DH=0xFA`, `<DIR>`, `;D` timestamps, `COPY` between local FAT32 and remote `tdfsd`, LFN via `VFS_*`, and `fsck.fat` clean check).

---

## 8. Phased PR Sequence

Each PR stays small, passes host tests + RV64, RV32 (`tests/run_qemu.sh`), and x86-64 (`tests/run_x64.py`), and waits for review before merge:

1. **Step 1.7 (PR #13):** `src/user/libtdos/` (Zig + minimal C `libcrv`), `STRESRV`, and `zig build par`.
2. **Wave 1 Part 1 (PR #15):** Kernel syscall & `CMDINT` prep (`C-102`, `C-5`, `BDOS 150`, `T-41 PCPOWER `, `QRYDRV`/`PRPATH` prompt with `/`, bare `d:`/`u:`/`uD:`, `FCD_FIRST` after `elf_load`), pure-Zig `libtdos`, and first 8 external Zig commands (`VER`, `SHUTDOWN`, `USER`, `DRIVE`, `CD`, `MKDIR`, `RMDIR`, `DATE`).
3. **Wave 1 Part 2 (PR #17):** Shared `libtdos/prompt.zig` + external Zig `DIR` (1.45 `<DIR>` / `/` paths / `;D` / `;L`), `TYPE` (`/` paths / `;L`), `DELETE` (UG5 prompts / read-only message / >256 batched / `FATDIR BL=5`), `RENAME` (UG5 `old new` / unbounded wildcards / `FATDIR BL=7`), strict UG2 Global open behavior, and **retire all temporary built-ins from `src/kernel/cmdint.zig`**.
4. **Wave 2 (PR #19):** External pure-Zig `COPY`, `SET`, `SHOW`, `DUMP`, `LABEL`.
5. **Do-File Manager (`DOMGR` + `DO`):** Dedicated kernel `DOMGR` module (syscall **`249` / `T-16`** Activate Do-File with **16-level** nesting depth `MAX_DEPTH = 16` in `src/kernel/domgr.zig`, `T-18` saved command-line stack, `CONMGR` `CNGET` hook) + external pure-Zig `DO` utility supporting nesting, interactive program input, and arbitrary file sizes.
6. **Phase 2:** `FsBackend` vtable + `virtio_blk` + `fat_fs` (FAT12/16/32 with Global open rule & SYSGEN Global command attributes) + `VFS_*` (`256..261`), Wave 3 local disk utilities (`TDFDISK`, `FORMAT`, `VERIFY`, `CHANGE`, `FIXDIR`/`FIXMAP`), and LFN support across Wave 1/2 utilities via `fs_cap`.
