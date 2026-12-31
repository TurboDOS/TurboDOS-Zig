# TurboDOS-Zig

Portable multi-architecture TurboDOS kernel and slave operating system written in Zig (pinned to **Zig 0.17.1**), with minimal per-CPU assembly for boot, traps, and context switching.

## Plan & Architecture

See `docs/plans/PLAN_TURBODOS_ZIG.md` in [TurboDOS/TurboDOS86](https://github.com/TurboDOS/TurboDOS86) for the authoritative Phase 1–3 architecture, ABI, memory map, `.GEN`/`.PAR` system generation, and milestones.

- **Phase 1:** Diskless RISC-V slave OS targeting both `qemu-system-riscv64 -machine virt` (RV64) and `qemu-system-riscv32 -machine virt` (RV32) from one shared portable core (`src/kernel/`), talking to `tdfsd` over `virtio-net` (`EtherType 0x88B5`, Link Protocol v3).
- **Later Phases:** Local `FAT32`/`exFAT`, `NETSVC`/`ATTACH`, real RISC-V boards (VisionFive 2, Milk-V Duo S, RP2350), `TCC.R64`, and x86-64 `KER64` (TurboDOS 2.0).

## Quick Start

```sh
./fetch-zig.sh
.tools/zig build -Dgen=sys/RV64SLV.GEN
.tools/zig build -Dgen=sys/RV32SLV.GEN
TDFSD_BIN=/path/to/tdfsd ./tests/run_qemu.sh
```

`tests/run_qemu.sh` defaults `TDFSD_BIN` to `../tdfsd/tdfsd` (a `tdfsd` checkout beside `TurboDOS-Zig`) and accepts `SOAK_SECONDS` (default `15`) to control the keepalive soak duration.

## x86-64 PC (for comparison)

The same `src/kernel/` also runs on a 64-bit PC in QEMU (`-machine pc` or `q35`), with COM1 as the console and a virtio-net PCI card. Programs are static ELF files named `.X64`; system calls are `INT 0x30` with the function in `RAX` and the arguments in `RDI`, `RSI`, `RDX`.

```sh
.tools/zig build -Dgen=sys/X64SLV.GEN
TDFSD_BIN=/path/to/tdfsd python3 tests/run_x64.py          # the checks of run_qemu.sh, on the PC
TDFSD=/path/to/tdfsd-repo python3 tests/compare86/compare86.py SYSDIR86   # against a real 8086 slave (OSSLAVEV.SYS)
```

It boots only through QEMU's `-kernel` (PVH), uses one CPU and at most 1 GB of RAM, and has not been tried on a real PC. It starts as CPU 0 of its own machine: running beside the 16-bit master, as the plan for `KER64` has it, is not part of it.

### `.386` programs (`LOD386`)

With `LOD386` in the `.GEN` file, as in `sys/X64SLV.GEN`, the x64 kernel also runs the 32-bit `.386` programs of TurboDOS 86 PC SMP, unchanged. They are described in `pcsmp/PROGRAMMERS_GUIDE_386.md` of TurboDOS86. The CPU runs them in its 32-bit compatibility mode, with 2 MB each and the same `INT 0x30` calls (function in `EAX`, argument in `EDX`). A command without a file type runs the `.X64` program when there is one, otherwise the `.386`.

```sh
TDFSD_BIN=/path/to/tdfsd python3 tests/run_386.py    # T386_DIR=... also runs STRES386, FPU386 and TLINK86
```

What differs from TurboDOS 86:

- There is no network interface (functions 242-244), no console of another processor (245-247) and no comm channel (248) yet. Programs get the answer for a machine that has none, so those that need one, such as `TCPIP.386`, have nothing to work with.
- Only `.386` programs run, not 16-bit `.CMD` programs: a 64-bit kernel has no virtual 8086 mode.

## Local FAT Drives (`VFS_FAT32`)

Adding `DISK_VIRTIO` and `VFS_FAT32` to a `.GEN` file enables read-write FAT12/16/32 support on VirtIO block devices (with read-only enforcement on hardware `readonly=on` disks and software `SET d: ;+R` drives), along with `TDFDISK` (Microsoft-compliant MBR partitioning) and `FORMAT` (strict FAT12/16/32 formatting; `;S` selects superfloppy mode rather than classic UG5 floppy single density) backed by IPG5 `T-25` Lock/Unlock Drive (syscall `250`) and privileged local `T-41 "DISKIO  "` (base `48`, used instead of `T-22` because `T-22` is drive-letter-scoped and uses a 16-bit 8086 `segment:offset` packet rather than whole-disk LBA access with a `usize` pointer):

```sh
TDFSD_BIN=/path/to/tdfsd python3 tests/run_fat_ro.py
TDFSD_BIN=/path/to/tdfsd python3 tests/run_fat_rw.py
TDFSD_BIN=/path/to/tdfsd python3 tests/run_fdisk_format.py
```

- Partitioning: `TDFDISK` and `VFS_FAT32` follow Microsoft MBR rules (1 MiB / 2048-sector alignment on disks `>= 4 MiB`, 63-sector track alignment on `< 4 MiB`, 255×63 CHS with `FE FF FF` saturation, at most one active partition, strict non-overlap/32-bit LBA bounds) and unpartitioned superfloppy volumes; GPT protective disks (`0xEE`) are detected and refused without modification.
- Volume classification follows the Microsoft FAT specification strictly (`< 4085` clusters = FAT12, `< 65525` = FAT16, `>= 65525` = FAT32), so non-standard small images forced to FAT32 with fewer than 65525 clusters are refused.

## 8-Bit Console Passthrough & Concurrent Multi-Sessions (`SETATTN` / `SESSION`)

Programs can switch a session into 8-bit clean passthrough (`atn_enable = false, raw_8bit = true`) through local `T-41 "CONCTL  "` (using `C-3`/`C-4` for raw `0x00..0xFF` RX/TX while leaving `C-2` unchanged, with automatic restore on program exit, fault, or abort), or operators can toggle session mode manually with `SETATTN [ON | OFF | RAW | 0xXX]`. Multiple concurrent user sessions (up to 4) run with isolated `SessionCtx` state, per-process MMU/FP/SSE/stack switching, PTY buffering with runtime UART focus switching, and isolated remote (`tdfsd`) and local (`VFS_FAT32`) open files and `C-42` record locks, controlled via `SESSION [LIST | NEW [SWITCH | ;S] | SWITCH <id> | END <id>]` (`T-41 "SESCTL  "`):

```sh
TDFSD_BIN=/path/to/tdfsd python3 tests/run_raw8.py
TDFSD_BIN=/path/to/tdfsd python3 tests/run_sessions.py
```
