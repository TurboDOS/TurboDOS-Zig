# AGENTS.md: working on TurboDOS-Zig

Portable multi-architecture TurboDOS kernel and slave OS in Zig (pinned to Zig 0.17.1).
The authoritative plan is `docs/plans/PLAN_TURBODOS_ZIG.md` in `TurboDOS/TurboDOS86`.

## Git workflow (required)

These rules apply to every agent and every change, including one-line and
documentation changes. Only John can waive one, for the change at hand.

1. **Never commit or push to `main`.** Check with `git status -sb` before editing and before committing.
2. **Start from the current default branch** (or stacked step branch when explicitly working on a multi-step sequence): `git fetch origin`, then `git switch -c TOPIC origin/main`.
3. **One subject per branch.** Split large work into clean, buildable commits.
4. **Stage files by name** and inspect `git diff --cached` before committing. Never commit build outputs (`.zig-cache/`, `zig-out/`, `.tools/`, `*.elf`, `*.bin`).
5. **Push the branch and open a pull request.**
6. **Don't merge until John says so for that pull request.**
7. **Don't rewrite shared history.**

## Read the TurboDOS manuals first (required)

Read the relevant manuals before planning or implementing a module, and name the chapters in the pull request:

- `TurboDOS86/docs/manuals/8086-implementors-guide/` (`IIG1`, `IIG2`, `IIG4`, `IIG5`)
- `TurboDOS86/docs/manuals/8086-programmers-guide/`
- `TurboDOS86/NETREQ.A`, `NETMGR.A`, `MSGFMT.A`, `DSPCHR.A`, `LCLUSR.A`, `OSNTRY.A`, `CONMGR.A`
- `tdfsd/docs/link-protocol.md`

## Look for existing Zig code before writing a driver or protocol (required)

John (2026-12-30): look there first, then decide. The TurboDOS manuals and
sources come first, because they define how a driver behaves in TurboDOS.
Existing Zig code helps with the hardware and with standard protocols.

1. **Look before you write** a new driver (device, bus, file system) or
   protocol: first in Zig's standard library, then in existing Zig projects.
   Say in the pull request what you found, and why you used it or not.
   "Nothing suitable" is a fine answer. Code that is already here and works
   doesn't need replacing.
2. **Use code only if all of these hold:**
   - Its licence is MIT, BSD, ISC, zlib, Apache-2.0 or CC0. Ask John about
     any other licence. Don't copy code that has no licence.
   - It builds with our pinned Zig, for RV64 and RV32.
   - It runs without an operating system, and allocates no memory unless we
     pass it the allocator.
   - It brings in no C code, unless John agrees.
3. **It must fit TurboDOS.** It waits through the dispatcher (`WAIT`,
   `SIGNAL`, `DELAY` or a poll routine), never in a loop of its own, and it
   keeps the HAL boundary below. If it can't be made to, use it only as a
   reference for the hardware.
4. **Copy a fixed version into the repository**, under `third_party/NAME/`,
   with its licence file and a `SOURCE.md` that gives the URL, the commit, the
   date and our changes. No `.url` dependencies in `build.zig.zon`: a build
   must not need a download, apart from the Zig compiler itself.
5. **These stay our own code:** the dispatcher, file sharing and locks, and
   the TurboDOS network messages and link protocol.

Places to start. The licences and Zig versions are from each project's own
files on 2026-12-30. None of them has been built or tested here, so check
again before use.

| For | Look at | Licence | Zig | Note |
|---|---|---|---|---|
| Cryptography (SSH, later) | `std.crypto` in Zig | MIT | ours | |
| Device tree | [zig-devicetree](https://github.com/CascadeOS/zig-devicetree) | BSD-3-Clause | 0.16.0 or later | Its README says that reading needs no allocation. We have a small parser of our own |
| FAT32 (Phase 2) | [zfat](https://github.com/ZigEmbeddedGroup/zfat) | MIT; FatFs has its own | a 0.17.0 development version or later | A wrapper around the C library FatFs: rule 2 applies |
| Real boards, such as the RP2350 | [MicroZig](https://github.com/ZigEmbeddedGroup/microzig) | zlib | 0.17.1 | Chip support in `port/`, device drivers in `drivers/` |

In use: [zmoltcp](https://github.com/hotschmoe/zmoltcp) (MIT) for TCP/IP, in
`third_party/zmoltcp/`; see its `SOURCE.md`. No clear choice was found for virtio.

## Rules for Zig 0.17.1 & Architecture

- **Pinned toolchain:** `./fetch-zig.sh` installs Zig `0.17.1` to `.tools/zig`.
- **HAL boundary:** No file under `src/kernel/` may contain inline assembly, CSR/MSR access, MMIO addresses, or board-name checks.
- **Driver interface:** `src/drivers/driver_abi.zig` is what driver files that exist already are built for. What is in a version that is on `main` never changes; new things go at the end of a structure or get a new number, and the minor version goes up. See `docs/TURBODOS_ZIG_DRIVERS.md`.
- **User memory:** Access U-mode memory ONLY through `hal.copyFromUser` / `hal.copyToUser` / `hal.zeroUser` (range-checked against `[0x1000, 0x2000)` and `[0x400000, 0x400000 + TPA)` with wraparound rejection and tight `sstatus.SUM`). A program's pages come when they are first touched (`src/arch/lazy_user.zig`): never assume that a user address is mapped, and take pages for programs with `memmgr.allocUserPages`, which keeps the last 1 MB for the kernel.
- **Structs:** Use `extern struct` + `comptime` size/offset checks for FCBs, wire frames, and headers (`u16 align(1)` in the 11-byte TurboDOS header). Use `packed struct` only for single-integer bitfields (e.g., PTEs).
- **Kernel build:** `-OReleaseSafe`, `.code_model = .medium` on RV64, `-d-f` (no FP in kernel; only the FP-clear routine uses `.option push`/`.option arch, +d`/`.option pop`).
- **Gating checks:** Build and test **both** RV64 (`-Dgen=sys/RV64SLV.GEN`) and RV32 (`-Dgen=sys/RV32SLV.GEN`) in every PR, reporting kernel binary sizes in the PR description.
- **x86-64 for comparison:** John (2026-12-30) keeps the PC port in the tree so that it can be compared as the work continues. Also build X64 (`-Dgen=sys/X64SLV.GEN`) and run `python3 tests/run_x64.py`, and report its size. That script reuses the checks in `tests/run_qemu.sh` and stops with a message when a changed check no longer fits. After a change to system calls, program loading, traps or FAT locks, also run `python3 tests/run_386.py` (`.386` programs) and `python3 tests/run_cmd.py` (`.CMD` programs, needs `EMU86_DIR`). After a change to `VERIFY`, `CHANGE`, `FIXDIR`, `FIXMAP` or T-functions 11, 25, 26 and 42, run `python3 tests/run_disk_maint.py`. After a change to the FAT code, functions 256 to 261, or the commands for files (`Folder` in `libtdos`), run `python3 tests/run_files.py` and `python3 tests/run_server_files.py`. After a change to sessions, the command interpreter, the console or the start of the system, run `python3 tests/run_sessions.py`, `python3 tests/run_services.py`, `python3 tests/run_terminals.py`, `python3 tests/run_logon.py`, `python3 tests/run_drives.py` and `python3 tests/run_autoload.py`. After a change to redirection and pipes (`CONRDR`), `MORE`, the command interpreter or the console functions, run `python3 tests/run_redirect.py`. After a change to `VIEW`, run `python3 tests/run_view.py`. After a change to the start of the system, its clock, the drive table or `STDSINGL`, run `python3 tests/run_single.py`. After a change to memory or program loading, run `python3 tests/run_memory.py`. After a change to the network card, the tdfsd link or `TCPIP`, run `python3 tests/run_tcpip.py`, `python3 tests/run_sockets.py` and `python3 tests/run_telnet.py`. After a change to the tdfsd link or to requests to servers (`netreq`, `netdir`), also run `python3 tests/run_server_gone.py`. After a change to serial ports, comm channels or `src/user/remote`, run `python3 tests/run_serial.py`. After a change to `MEX`, also run `python3 tests/run_mex.py`. After a change to `RZ`, `SZ`, `RX`, `SX`, `RB` or `SB`, also run `python3 tests/run_lrzsz.py`. After a change to the start of the PC, its screen, keyboard or Intel network card, run `python3 tests/run_pc.py` (`sys/PCSLV.GEN`, from a USB stick). After a change to USB, or to the boot stick, also run `python3 tests/run_usb.py`. After a change to `UPDATE`, or to the files on that stick, run `python3 tests/run_update.py`. After a change to the driver interface, `LODDRV` or `CKTE1K`, run `python3 tests/run_drivers.py`. After a change to the random numbers, run `python3 tests/run_random.py`. `tests/compare86/compare86.py` compares messages and times with a real 8086 slave.
- **Tests never use the running `turbodos-lab`:** `tests/run_qemu.sh` spawns its own temporary `tdfsd` with private directories and free ports.
