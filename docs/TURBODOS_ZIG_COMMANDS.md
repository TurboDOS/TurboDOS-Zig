# TurboDOS-Zig Commands & Filesystem Feature Plan (`TURBODOS_ZIG_COMMANDS`)

**Repository:** `TurboDOS/TurboDOS-Zig`  
**Related Plans:** `TurboDOS86/docs/plans/PLAN_TURBODOS_ZIG.md`, `TurboDOS86/docs/manuals/users-guide/UG5-commands.md`, `TurboDOS86/docs/manuals/8086-programmers-guide/IPG5-t-functions.md` (`FATDIR` module)  
**Status:** Design plan for review (2026-12-29)

---

## 1. Guiding Decisions (John, 2026-12-29)

1. **Match classic TurboDOS — no internal commands in `CMDINT`.**
   - Just like `CMDINT.A` and `CMDINT38.A` in `TurboDOS86`, `src/kernel/cmdint.zig` has **zero built-in commands**. Every user command (`DIR`, `COPY`, `DELETE`, `TYPE`, `DATE`, `CD`, `MKDIR`, `RMDIR`, `RENAME`, `DRIVE`, `USER`, `SET`, `SHOW`, `DUMP`, `SHUTDOWN`, etc.) is a standalone executable on disk (`.R64`, `.R32`, `.X64`, `.A64`).
   - The temporary built-in commands added in Step 1.5 (before the ELF loader and user library existed) will be retired once their external Zig replacements are built and installed on `A:`. This also keeps the kernel image small and true to the slave-kernel size budget.
2. **Write utilities in portable Zig, with as little C as possible.**
   - All TurboDOS-Zig utilities live in a single architecture-independent Zig tree (`src/user/cmd/`) backed by a pure-Zig user library (`src/user/libtdos/`).
   - One codebase builds `.R64` (RV64), `.R32` (RV32), and later `.X64` (x86-64 `KER64`) and `.A64` (ARM64) with zero per-architecture logic inside any command.
   - C (`libcrv`) is kept minimal and reserved only for C compatibility tests (`STRESRV`) and external C ports (such as `TCC`).
3. **Design every command for FAT, `tdfsd`, CP/M, and future `VFS_*` / LFN from day one.**
   - Commands never assume a drive is flat 8.3 CP/M. Instead, they probe drive capabilities through `libtdos` and adapt cleanly across:
     - **Level 0 — CP/M drives:** flat 8.3 FCBs, user areas `0..31`, no subdirectories, no timestamps.
     - **Level 1 — `FATDIR` drives (`FATMGR` FAT12/16 & `tdfsd` today):** 8.3 names with subdirectories (`T-41 FATDIR BL=0..7`), exact byte lengths (`T-44/45/48/49`), modification timestamps (`C-102` & `FATDIR BL=5`), FAT no-user-area mode (`DH = 0xFA` → `A}` prompt), and `tdfsd` hybrid mode (user areas `0..31` + user-0 subdirectories).
     - **Level 2 — Native `VFS_*` drives (Phase 2 local FAT32 / exFAT & future `FT_MSG2`):** arbitrary-length UTF-8/LFN paths, 64-bit file sizes/offsets, handle-based bulk I/O (`ECALL 256..261`). Per `PLAN_TURBODOS_ZIG.md`, `VFS_*` returns `-ENOTSUP` (`-95`) on drives without LFN support and **never** silently shortens long filenames.

---

## 2. Kernel `CMDINT` Responsibilities (No Internal Commands)

Once the external Zig utilities replace the temporary Step 1.5 built-ins, `src/kernel/cmdint.zig` matches `TurboDOS86/pcsmp/CMDINT38.A` and does **only** shell plumbing:

| Responsibility | Behavior (matching `CMDINT.A` / `CMDINT38.A`) |
|---|---|
| **Prompt (`QRYDRV` + `PRPATH`)** | Queries the current drive via `FATDIR` (`T-41 BL=0` lookup + `BL=1 GETCWD`):<br>- **CP/M drive** (`AL != 0` or no `FATDIR`): `<user><D>}` (e.g. `0A}`, `5B}`)<br>- **FAT drive** (`DH == 0xFA`, no user areas): `<D>}` at root or `<D><path>}` in a subdir (e.g. `A}`, `A\SUB}`)<br>- **`tdfsd` drive** (`DH != 0xFA` with `FATDIR`): `<user><D>}` or `<0><D><path>}` when user 0 is in a subdir (e.g. `0A\SUB}`) |
| **Bare drive / user switch** | Empty command name with drive and/or user prefix (`B:`, `3:`, `3B:`) switches current drive (`C-14`) and/or user (`C-32`, clamped to `0` on FAT drives) without loading a program |
| **Command separator (`CLSCHR`)** | Multi-command lines separated by `CLSCHR` (default `\`), with `FIXPTH`-style preservation so path commands (`CD`, `MKDIR`, `RMDIR`, `DIR`, `COPY`, `DELETE`, `RENAME`, `TYPE`, `SET`, `DUMP`) can use `\` or `/` in path arguments without splitting the command line |
| **Program lookup & load** | Appends `hal.arch_ext` (`.R64`, `.R32`, `.X64`, `.A64`) if no extension given; opens read-only (`f6' = 0x80`) on current drive (current user, then user 0 global), falling back to `SRHDRV` from `.tdos_par` |
| **Base Page & tail** | Populates `0x105C` (`FCB1`), `0x106C` (`FCB2`), `0x1080` (`TAIL_LEN`), and `0x1081..0x10FF` (`TAIL`, preserving case or providing raw tail for LFN/path utilities) |
| **Program lifecycle** | Saves/restores `USRSAV` (`C-32`), preserves drive changes (`C-14`), handles `T-18` (Send Command Line), `C-47` (Chain), `DO` saved-line stack, and always runs `T-28` + `T-0` + `mmuDestroyUser()` on exit, fault, or `^C` abort |

> **Note on `SHUTDOWN` and `VER`:** Neither needs to stay a `cmdint.zig` built-in. `SHUTDOWN` becomes a tiny external utility calling a kernel `T-41` module (`PCPOWER `, matching `TurboDOS86` commit `528e340`), and `VER` becomes a small utility querying `C-12`, `C-163`, and `T-12` (`TDOS_NODE_INFO`).

---

## 3. Kernel VFS & Syscall Prerequisites

To let external Zig commands work identically over `tdfsd`, CP/M masters, and Phase 2 local FAT12/16/32 (and later exFAT) drives, three small kernel upgrades are needed:

### 3.1 Pluggable `FsBackend` in `src/kernel/vfs.zig`
Replace the hardcoded `tdfsd_fs` calls in `vfs.zig` with a per-drive `FsBackend` vtable selected from `DSKAST`:
- **Remote drives (`flag & 0x80 != 0`):** `tdfsd_fs` (via `netreq.zig`).
- **Local drives (`flag & 0x80 == 0`):** Phase 2 `fat_fs` (FAT12/16/32 via `virtio_blk` / platform block driver) and later `exfat_fs` / local CP/M.
- Every backend implements the same dispatch hooks:
  - FCB calls (`C-15..23`, `C-30`, `C-33..36`, `C-40`, `C-42`, `C-43`, `C-102`)
  - Exact byte-length calls (`T-44`, `T-45`, `T-48`, `T-49`) and `T-19` allocation info
  - Full `FATDIR` (`T-41`, `BL = 0..7`) — so `fat_fs` serves local `FATDIR` directly (setting `DH = 0xFA`) while `tdfsd_fs` forwards `T-41` to `tdfsd`
  - Optional Phase 2 `VFS_*` calls (`256..261`: `VFS_OPEN`, `VFS_READ`, `VFS_WRITE`, `VFS_SEEK`, `VFS_CLOSE`, `VFS_READDIR`/`STAT`) returning `-ENOTSUP` (`-95`) when unsupported.

### 3.2 Syscalls to Complete in `src/kernel/osntry.zig`
User programs already have `ECALL 0..241` (`C-1..43`, `C-104/105/108/141/142/163`, `T-12/19/232..241`). Add the remaining calls used by TurboDOS 1.45 utilities:

| Syscall | Purpose | Needed By |
|---|---|---|
| `C-102` (Read File Date Stamps) | Returns creation/modification date/time stamps for an FCB (from `FATMGR` / `tdfsd`) | `DIR ;D` |
| `C-104` / `T-11` (Set Date/Time) | Already wired as `tSet()` in `osntry.zig`; verify `C-104` user `ECALL` path and year range `1978..2077` | `DATE` |
| `C-152` (Parse Filename) | Standard TurboDOS `[u][d:]name[.ext]` parser | `CMDINT`, utilities |
| `C-30` (Set File Attributes) & `C-28`/`C-29` (Write Protect / R/O Vector) | File R/O, SYS, ARC attributes and read-only drive status | `SET`, `DIR`, `DRIVE` |
| `C-5` (List Output) & `T-28` (End Print) | Printer / spooler output for `;L` option | `DIR ;L`, `TYPE ;L`, `PRINT` |
| `T-18` (Send Command Line) & `C-47` (Chain) | Chained execution and `.DO` batch scripts | `DO`, `BATCH` |
| `T-41` local module registry (`PCPOWER `, `FATDIR  `) | Routes local `T-41` calls to kernel modules (`PCPOWER ` for shutdown/reboot, `FATDIR  ` for local FAT drives) while forwarding remote `CH = 0x10 + drv` calls over `netreq` | `SHUTDOWN`, `DIR`, `CD`, `MKDIR`, `RMDIR`, `SET`, `RENAME` |
| `256..261` (`VFS_*`) *(Phase 2)* | Native handle/LFN/bulk I/O syscalls (`VFS_OPEN`, `READ`, `WRITE`, `SEEK`, `CLOSE`, `READDIR`/`STAT`) | Phase 2 LFN & FAT32/exFAT utilities |

### 3.3 Full `FATDIR` (`T-41`) Subfunctions (`BL = base + 0..7`)
Match `TurboDOS86/docs/manuals/8086-programmers-guide/IPG5-t-functions.md` verbatim:
- `BL + 0`: **Change Directory** (`CHDIR`, path up to 127 bytes, `/` or `\`, `.` and `..`)
- `BL + 1`: **Get Current Directory** (`GETCWD`, returns `\...` NUL-terminated; `DH = 0xFA` on FAT drives)
- `BL + 2`: **Test for Directories** (`AL = 0` if drive has directories, `0xFF` on CP/M)
- `BL + 3`: **Make Directory** (`MKDIR`; `AL = 0/3/5`)
- `BL + 4`: **Remove Directory** (`RMDIR`; `AL = 0/3/5`, refuses in-use CWD on FAT)
- `BL + 5`: **Search Directory** (stateless cursor `pos` + `dir_id`, returns `<DIR>` entries, exact 32-bit byte size, FAT attributes, modification date/time — safe to interleave with other file calls!)
- `BL + 6`: **Get / Set Attributes** (`DH = 0` get, `DH = 1` set FAT R/O, HID, SYS, ARC bits)
- `BL + 7`: **Rename or Move** (two NUL-terminated 64-byte paths at DMA `+0` and `+64`, supports moving files across directories and renaming directories)

---

## 4. Portable Pure-Zig User Library (`src/user/libtdos/`)

Keep the architecture boundary identical to the kernel: **zero CPU-specific code outside `arch/<cpu>/`**.

```text
src/user/
├── libtdos/
│   ├── arch/
│   │   ├── riscv/syscall.zig      # ecall0..ecall3 + _start (shared RV64 & RV32)
│   │   ├── x86_64/syscall.zig     # Later: int 0x30 / syscall for KER64
│   │   └── aarch64/syscall.zig    # Later: svc #0
│   ├── start.zig                  # Portable Zig entry: zero BSS, invoke main(), call P_TERM
│   ├── tdos.zig                   # Typed Zig wrappers for C-fns, T-fns, FATDIR (0..7), VFS_*
│   ├── fs_cap.zig                 # Drive capability probe (CP/M vs tdfsd vs FAT vs VFS LFN)
│   ├── path.zig                   # [d:]path/wild parser, 8.3 FCB builder, LFN validation
│   ├── args.zig                   # Base-page tail reader, TurboDOS ;option parser
│   ├── io.zig                     # Buffered console/printer writer, Y/N prompt, paging
│   ├── date.zig                   # CP/M days <-> YYYY-MM-DD (1978..2077) & DOS FAT date/time
│   └── c/                         # Minimal C shim ONLY for libc / STRESRV / TCC (Step 1.7)
└── cmd/                           # Portable Zig utilities (one file or small subdir per command)
    ├── dir.zig
    ├── copy.zig
    ├── type.zig
    ├── delete.zig
    ├── rename.zig
    ├── date.zig
    ├── drive.zig
    ├── user.zig
    ├── cd.zig
    ├── mkdir.zig
    ├── rmdir.zig
    ├── set.zig
    ├── show.zig
    ├── dump.zig
    ├── label.zig
    ├── ver.zig
    ├── shutdown.zig
    └── ...
```

### Runtime Capability Probe (`libtdos/fs_cap.zig`)
Every file/directory utility calls `fs_cap.probeDrive(drv)` once per target drive to learn:
```zig
pub const DriveCaps = struct {
    kind: enum { cpm, tdfsd, fat, vfs_lfn },
    has_dirs: bool,       // FATDIR BL=2 == 0 or VFS_* supported
    has_user_areas: bool, // false when FATDIR BL=1 returns DH == 0xFA
    has_dates: bool,      // FAT / tdfsd user 0 / VFS_*
    has_exact_len: bool,  // T-44/45/48/49 or VFS_*
    has_lfn: bool,        // Phase 2 VFS_* (256..261) != -ENOTSUP
    fatdir_base: u8,      // Cached T-41 FATDIR base (0 if none)
};
```
Because `fs_cap` sits in `libtdos`, **adding local FAT32, exFAT, or `FT_MSG2` to the kernel requires zero rewrites in the commands**.

---

## 5. Command Roadmap & Feature Matrix

All names, prompts, and `;option` flags follow the **TurboDOS User's Guide (Chapter 5)** and the **TurboDOS86 1.44/1.45** additions.

### Wave 1 — Replace Step 1.5 Built-Ins + Unlock Full FAT/`tdfsd` Support
*Goal: Install these on `A:`, verify on RV64 & RV32, then remove all temporary built-ins from `src/kernel/cmdint.zig`.*

| Command | CP/M Behavior | FAT / `tdfsd` Behavior (Wave 1) | Phase 2 `VFS_*` / LFN Behavior |
|---|---|---|---|
| **`DIR`** | `C-17`/`C-18` 4-col listing, attributes (`:` R/O), file sizes, free space, `;L` | Uses `FATDIR BL=5` (+ `C-102` fallback): lists `<DIR>` first, shows directory header & subdir count, accepts paths (`DIR SUB`, `DIR B:/FOO/*.TXT`, `DIR ..`) without changing CWD, `;D` shows 4-digit modification date/time (`YYYY-MM-DD HH:MM`), `;L` prints | Uses `VFS_READDIR` to display full LFNs, 64-bit sizes (KB/MB/GB), and timestamps |
| **`CD`** | Prints `"No directories on this drive"` | `CD [d:]path` via `FATDIR BL=0`; `CD [d:]` displays target drive's CWD via `FATDIR BL=1`; handles `/` and `\`, `.` and `..` | Supports long directory names via `VFS_*` |
| **`MKDIR`** | Prints `"No directories on this drive"` | `MKDIR [d:]path` via `FATDIR BL=3`; distinct errors (`AL=3` path not found, `AL=5` exists/full/R-O) | Creates LFN directories via `VFS_*` |
| **`RMDIR`** | Prints `"No directories on this drive"` | `RMDIR [d:]path` via `FATDIR BL=4`; distinct errors (`AL=3` not found, `AL=5` not empty / in use / R-O) | Removes LFN directories via `VFS_*` |
| **`TYPE`** | `C-15`/`C-20` sequential read, stops at `0x1A` (`^Z`) on CP/M, `;P` paging | Supports `[d:]path/file` (temporarily navigates or resolves path), uses exact byte length (`T-44`/`T-49`) when available so binary/exact-length text files don't need `^Z` | Opens LFN paths directly via `VFS_OPEN`/`VFS_READ` |
| **`DELETE`** | Wildcard confirmation prompt (`Ambiguous filename...`), `;N` skip confirm, batched across >256 files (per Issue #9) | Supports path prefixes (`DELETE SUB/*.TMP`), uses `FATDIR BL=5` cursor where available (no 256-entry rescan needed!) | Supports LFN paths & wildcards via `VFS_*` |
| **`RENAME`** | `RENAME old new` and `RENAME new=old` via `C-23` | Uses `FATDIR BL=7` for cross-directory moves (`RENAME SUB/A.TXT OTHER/B.TXT`) and renaming subdirectories; falls back to `C-23` on CP/M | Supports LFN rename/move via `VFS_*` |
| **`DATE`** | Read (`T-10`/`C-105`) and set (`T-11`/`C-104`) with 4-digit years (`1978..2077`, matching 1.45 `DATE.A`) | Same; timestamps written by `FATMGR`/`tdfsd` reflect the updated clock | Same |
| **`DRIVE`** | `C-14`/`C-25` switch/query + `T-19` total/free KB & block size | Also reports drive type (`CP/M`, `tdfsd`, `FAT12/16/32`) and R/O status | Reports 64-bit capacities (MB/GB) for large FAT32/exFAT volumes |
| **`USER`** | `C-32` get/set user `0..31` | Warns clearly if current drive is FAT (`DH = 0xFA`: all files belong to user 0) | Same |
| **`VER`** | Shows TurboDOS-Zig version, arch (`RV64`/`RV32`/`X64`), OS version (`C-163`), node & peer (`T-12`) | Same | Same |
| **`SHUTDOWN`** | Calls `T-41 PCPOWER ` (clean `T-0` session close + `hal.shutdown()`) | Same | Same (flushes local FAT caches first) |

### Wave 2 — Everyday TurboDOS Utilities (Pure Zig)

| Command | Scope & FAT / LFN Support |
|---|---|
| **`COPY`** | Single & wildcard copy (`COPY src [dst]`), cross-drive & cross-directory, `;V` verify, `;A` archive bit, `;O` overwrite control. Preserves exact byte length via `T-44/45/48/49` (and uses `VFS_*` bulk buffers + LFN when both endpoints support `VFS_*`). Refuses silent LFN truncation if copying an LFN file onto an 8.3-only destination unless an explicit 8.3 target name is given |
| **`SET`** | File attributes (`;+R`/`-R` read-only, `;+S`/`-S` system, `;+G`/`-G` global on CP/M, `;+A`/`-A` archive, `;+H`/`-H` hidden on FAT via `FATDIR BL=6` + `C-30`), plus read-only drive (`SET C: ;+R` / `;-R`) |
| **`SHOW`** | Displays system/node/drive summary (logged drives, search drive, drive types, free space, network node/peer, memory/TPA size) |
| **`DUMP`** | Hex + ASCII dump of any file (exact byte length on FAT/`tdfsd`, path-aware, `;P` page pause) |
| **`LABEL`** | Displays or sets volume label (CP/M label entry or FAT volume label) |
| **`DO`** | Executes `.DO` batch command files (with `%1..%9` parameter substitution, `T-18` Send Command Line) |
| **`VERIFY`** | Toggle/query disk write verification flag |

### Wave 3 — Phase 2 Local Disk & FAT32/exFAT Utilities
*Lands alongside `virtio_blk.zig` and `src/kernel/fs/fat_fs.zig`.*

| Command | Scope |
|---|---|
| **`TDFDISK`** | Partition table inspection & creation (MBR / GPT) for local block devices |
| **`FORMAT`** | Formats local drives as FAT16 or FAT32 (and later exFAT), writing valid BPB/FSInfo and verifying cleanly with host `fsck.fat` |
| **`CHKDSK` / `FIXDIR` / `FIXMAP`** | Filesystem integrity check & repair for local FAT32 volumes (and CP/M allocation maps if local CP/M is added) |

### Wave 4 — Phase 2/3 Multi-User, Print & Network Utilities
*Lands alongside `NETSVC`, `USRSUP`, `SPOOLR`, `QUEMGR`, and `ATTACH`.*

| Command | Scope |
|---|---|
| **`PRINT`, `PRINTER`, `QUEUE`** | Print spooling, printer assignment, and queue management (`T-28`, `SPOOLR`/`QUEMGR`) |
| **`LOGON`, `LOGOFF`, `CHANGE`** | User authentication and password management (`USERID.SYS`) |
| **`FIFO`, `SEND`, `RECEIVE`** | Inter-process FIFO channels and cross-node file/message transfer |
| **`ATTACH`, `CAPTURE`, `RESET`** | Remote console attach (`CONRMU`), console file capture (`CONCCU`), and remote node reset (`RSTUSR`) via `T-41` and `NETID.SYS` |
| **`BATCH`, `AUTOLOAD`, `BUFFERS`, `BOOT`** | Spooling batch jobs, autoload startup lines, and server buffer/boot control |

---

## 6. Handling Cross-Drive & LFN Edge Cases

1. **Path separators (`\` vs `/`):** All utilities accept both `/` and `\`. `CMDINT` protects path arguments from `CLSCHR` (`\`) splitting (matching `CMDINT38.A`'s `FIXPTH` behavior, expanded to cover Wave 1/2 path-taking commands).
2. **No silent LFN truncation:** When a Phase 2 `VFS_*` utility copies or moves a long filename (`My Document.txt`) to a `tdfsd` or CP/M drive where `VFS_*` returns `-ENOTSUP`:
   - If the filename is already a valid uppercase 8.3 name, it falls back seamlessly to `FATDIR` / FCB.
   - If the filename is not valid 8.3 and the user did not supply an explicit 8.3 destination name, the command prints a clear error (`Destination drive does not support long filenames`) and skips/aborts without inventing a mangled `MYDOCU~1.TXT` name.
3. **Mixed user areas and FAT drives:**
   - Switching to a FAT drive (`DH = 0xFA`) displays `B}` (no user number) and runs file ops as user 0 without losing the user's saved CP/M/`tdfsd` user number (`USRSAV`), matching `CMDINT38.A`.
   - Switching back to a CP/M or `tdfsd` drive restores the `0A}` / `3A}` prompt.
4. **Binary size discipline:**
   - Compile utilities with `-OReleaseSmall` (or `-OReleaseSafe` where preferred) and zero `std.os`/POSIX bloat — each pure-Zig utility (`CD`, `MKDIR`, `RMDIR`, `TYPE`, `DATE`, `DIR`, `COPY`) should stay compact (typically a few KB to ~15 KB static ELF) so loading over Ethernet Link v3 is instant.

---

## 7. Build Integration & Verification Plan

### `build.zig` Targets
- `zig build -Dgen=sys/RV64SLV.GEN` builds the kernel + all enabled user utilities in `src/user/cmd/` into `zig-out/bin/*.R64` (and `*.R32` for `RV32SLV.GEN`).
- Optional `zig build cmds -Dgen=...` builds only the external utilities for fast iteration.
- `zig build test` runs host unit tests for `libtdos` (`args.zig`, `path.zig`, `date.zig`, `fs_cap.zig`) alongside kernel unit tests.

### Test Matrix (`tests/run_qemu.sh`)
- **Stage 10 / 11 (RV64 & RV32):**
  - Copy built `*.R64` / `*.R32` utilities into the private test `tdfsd` `A:` drive.
  - Verify `cmdint.zig` has **no built-in commands** (e.g., removing `DIR.R64` from `A:` causes `DIR` to print `DIR <-- Command not found`, proving true external dispatch!).
  - Test Wave 1 commands (`DIR`, `DIR SUB`, `DIR ;D`, `CD`, `MKDIR`, `RMDIR`, `TYPE`, `DELETE` including >256 files `;N` and interactive `Y`/`N`, `RENAME` including cross-dir move, `DATE` get/set, `DRIVE`, `USER`, `VER`, `SHUTDOWN`) and Wave 2 (`COPY`, `SET`, `SHOW`, `DUMP`) on both RV64 and RV32.
  - In Phase 2, run the exact same test matrix against a local FAT32 disk image (verifying `A}` prompt with `DH=0xFA`, `<DIR>`, `;D` timestamps, `COPY` between local FAT32 and remote `tdfsd`, LFN via `VFS_*`, and `fsck.fat` clean check on the image afterwards).

---

## 8. Phased PR Sequence

Each PR stays small, passes host tests + full RV64/RV32 QEMU tests, and waits for review before merge:

1. **Step 1.7 (from `PLAN_TURBODOS_ZIG.md`):** `src/user/libtdos/` (Zig syscall layer + minimal C `libcrv`), `STRESRV.R64`/`.R32`, and `zig build par`.
2. **PR A — Kernel syscall & `CMDINT` prep:** Add `C-102`, `C-152`, `C-30`, `T-41 PCPOWER `, full `FATDIR` (`BL=0..7`) routing, `QRYDRV`/`PRPATH` (`A}` vs `0A}` vs `0A\SUB}`) prompt, bare `d:`/`u:`/`uD:` switching, and `FIXPTH` in `cmdint.zig`.
3. **PR B — Wave 1 Zig utilities (Part 1):** `DIR`, `CD`, `MKDIR`, `RMDIR`, `DATE`, `DRIVE`, `USER`, `VER`, `SHUTDOWN` in `src/user/cmd/`.
4. **PR C — Wave 1 Zig utilities (Part 2) + retire built-ins:** `TYPE`, `DELETE` (batched >256 files + `FATDIR BL=5`), `RENAME` (`FATDIR BL=7` + `C-23`), install all Wave 1 utilities on test `A:`, and **remove all temporary built-ins from `src/kernel/cmdint.zig`**.
5. **PR D — Wave 2 Zig utilities:** `COPY`, `SET`, `SHOW`, `DUMP`, `LABEL`, `DO`, `VERIFY`.
6. **Phase 2 — `FsBackend` vtable + `virtio_blk` + `fat_fs` (FAT12/16/32) + `VFS_*` (`256..261`):** Wire local FAT into `vfs.zig`, add `TDFDISK`/`FORMAT`/`CHKDSK`, and enable LFN paths in Wave 1/2 utilities via `fs_cap`.
